from __future__ import annotations

from concurrent.futures import Future, ThreadPoolExecutor
import json
import os
import queue
import signal
import subprocess
import threading
import time
from typing import Any, Callable, Mapping

import listener_core as core
from avatars import (
    SenderAvatars,
    avatar_url,
    lookup_gitlab_avatar,
    lookup_sender_avatar,
    resolve_sender_contact,
)
from lifecycle import startup_decision
from persistence import StateStore
from protocol import Events, EventConsole, EventNotifier


class PolicyGate(core.ScreenLockGuard):
    def __init__(self, console: EventConsole, settings: Callable[[], dict[str, Any]]):
        super().__init__(console)
        self.settings = settings
        self.paused = threading.Event()
        self._cv = threading.Condition()
        self._locked = False

    @property
    def locked(self) -> bool:
        with self._cv:
            return self._locked

    @locked.setter
    def locked(self, value: bool) -> None:
        with self._cv:
            changed = self._locked != bool(value)
            self._locked = bool(value)
            if changed:
                self._cv.notify_all()

    def wake(self) -> None:
        with self._cv:
            self._cv.notify_all()

    def refresh(self) -> bool:
        locked = super().is_locked_or_unknown()
        with self._cv:
            if locked != self._locked:
                self._locked = locked
                self._cv.notify_all()
            return self._locked

    def reason(self) -> str:
        if self.paused.is_set():
            return "paused"
        if self.locked and not self.settings()["process_while_locked"]:
            return "locked"
        return ""

    def disposition(self) -> str:
        reason = self.reason()
        return self.settings()[f"{reason}_message_policy"] if reason else "queue"

    def wait_until_unlocked(self, stop_event: threading.Event, action: str) -> bool:
        announced = False
        while not stop_event.is_set():
            self.refresh()
            reason = self.reason()
            if not reason:
                return True
            if not announced:
                self.console.info(f"{'已手动暂停' if reason == 'paused' else '电脑已锁屏'}，等待恢复后{action}")
                announced = True
            with self._cv:
                if stop_event.is_set():
                    return False
                if not self.reason():
                    return True
                # Condition.notify_all() wakes every waiting MR thread cleanly
                # without an Event.clear() race between sibling waiters.
                self._cv.wait(timeout=0.5)
        return False


class ApplicationEngine(core.ApprovalEngine):
    def __init__(self, *args: Any, settings: dict[str, Any], events: Events, **kwargs: Any):
        super().__init__(
            *args,
            max_concurrent_mrs=settings["max_concurrent_mrs"],
            merge_verify_timeout_seconds=settings["merge_timeout_seconds"],
            merge_verify_interval_seconds=settings["merge_poll_seconds"],
            retry_attempts=settings["max_attempts"],
            retry_delays=settings["retry_delays"],
            **kwargs,
        )
        self._settings_lock = threading.Lock()
        self.settings = settings
        self.events = events
        self.task_id = ""
        self.configured_leader = self.leader_identity
        self.progress: Callable[[], None] = lambda: None
        self.active_mrs = 0
        self._active_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._stages: dict[str, str] = {}
        self._approved_refs: set[str] = set()
        self._merged_refs: set[str] = set()
        self._approval_cv = threading.Condition()
        self._approval_active = 0
        self._closed = False
        # Persistent MR worker pool avoids tearing down threads per multi-MR
        # task, while _approval_cv enforces live max_concurrent_mrs limits.
        self._mr_pool = ThreadPoolExecutor(
            max_workers=16,
            thread_name_prefix="approval-mr",
        )
        self._approval_prefetch_pool = ThreadPoolExecutor(
            max_workers=4,
            thread_name_prefix="approval-prefetch",
        )
        self._approval_prefetch_lock = threading.Lock()
        self._approval_prefetch: dict[str, Future[core.ApprovalInfo]] = {}
        self._metadata_pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="mr-metadata")
        # Commit count is display-only and may paginate. Keep it away from the
        # approver refresh so the attribution update cannot be delayed by it.
        self._commit_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mr-commit-count")
        self._metadata_lock = threading.Lock()
        self._metadata_pending: set[tuple[str, str]] = set()
        self._approval_refresh_pending: set[tuple[str, str]] = set()

    def apply_settings(self, settings: dict[str, Any]) -> None:
        """Apply the latest task snapshot without mutating listener globals."""
        snapshot = dict(settings)
        with self._settings_lock:
            self.settings = snapshot
            self.max_concurrent_mrs = snapshot["max_concurrent_mrs"]
            self.merge_verify_timeout_seconds = snapshot["merge_timeout_seconds"]
            self.merge_verify_interval_seconds = snapshot["merge_poll_seconds"]
            self.retry_attempts = snapshot["max_attempts"]
            self.retry_delays = tuple(snapshot["retry_delays"])
            for client in (getattr(self, "glab", None), getattr(self, "dws", None)):
                if client is not None:
                    client.command_timeout = snapshot["command_timeout_seconds"]
                    client.retry_attempts = snapshot["max_attempts"]
                    client.retry_delays = tuple(snapshot["retry_delays"])
        # A raised limit should start waiting MRs immediately.
        self.wake_waiters()

    def wake_waiters(self) -> None:
        with self._approval_cv:
            self._approval_cv.notify_all()

    def reset_network_state(self) -> None:
        reset = getattr(self.glab, "reset_network_state", None)
        if callable(reset):
            reset()

    def close(self) -> None:
        with self._approval_cv:
            if self._closed:
                return
            self._closed = True
            self._approval_cv.notify_all()
        with self._metadata_lock:
            self._metadata_pending.clear()
            self._approval_refresh_pending.clear()
        self._mr_pool.shutdown(wait=False, cancel_futures=True)
        self._approval_prefetch_pool.shutdown(wait=False, cancel_futures=True)
        self._metadata_pool.shutdown(wait=False, cancel_futures=True)
        self._commit_pool.shutdown(wait=False, cancel_futures=True)
        close_glab = getattr(self.glab, "close", None)
        if callable(close_glab):
            close_glab()

    def _is_closed(self) -> bool:
        with self._approval_cv:
            return self._closed

    def _run_limited(self, ref: core.MRRef, index: int, total: int):
        """Run one MR while allowing live concurrency changes to take effect."""
        with self._approval_cv:
            while (
                not self._closed
                and not self.stop_event.is_set()
                and self._approval_active >= max(1, self.max_concurrent_mrs)
            ):
                self._approval_cv.wait()
            if self._closed or self.stop_event.is_set():
                self._mr(ref, status="stopped", stage="", error="",
                         summary="监听已停止，未继续处理")
                raise core.ProcessingStopped("监听正在停止，未继续执行 MR")
            self._approval_active += 1
        try:
            return self._process_one(ref, index, total)
        finally:
            with self._approval_cv:
                self._approval_active = max(0, self._approval_active - 1)
                self._approval_cv.notify_all()

    def _mr(self, ref: core.MRRef, **fields: Any) -> None:
        self.events.send("mr", task_id=self.task_id, key=ref.key, **fields)

    def _set_stage(self, ref: core.MRRef, stage: str) -> None:
        with self._state_lock:
            self._stages[ref.key] = stage

    def _stage_for(self, ref: core.MRRef) -> str:
        with self._state_lock:
            return self._stages.get(ref.key, "preflight")

    def _mark_approved(self, ref: core.MRRef) -> None:
        with self._state_lock:
            self._approved_refs.add(ref.key)

    def _mark_merged(self, ref: core.MRRef) -> None:
        with self._state_lock:
            self._merged_refs.add(ref.key)

    def _clear_state(self, ref: core.MRRef) -> None:
        with self._state_lock:
            self._stages.pop(ref.key, None)
            self._approved_refs.discard(ref.key)
            self._merged_refs.discard(ref.key)

    def _preflight_one(self, ref: core.MRRef, index: int, total: int) -> core.MRPlan:
        self._set_stage(ref, "preflight")
        self._mr(ref, status="preflight", stage="preflight")
        try:
            plan = super()._preflight_one(ref, index, total)
        except core.AutomationError:
            details = self._cached_details(ref)
            if details is not None:
                self._publish_details(details)
            raise
        self._publish_details(plan.details, actor=plan.actor.name)
        self._publish_approvals(ref, plan.approvals, plan.approvals_known)
        return plan

    def _cached_details(self, ref: core.MRRef):
        lookup = getattr(self.glab, "cached_details", None)
        if callable(lookup):
            return lookup(ref)
        cache = getattr(self.glab, "details_cache", {})
        return cache.get(ref.key) if isinstance(cache, dict) else None

    def _cached_commit_count(self, ref: core.MRRef):
        lookup = getattr(self.glab, "cached_commit_count", None)
        if callable(lookup):
            return lookup(ref)
        counts = getattr(self.glab, "commit_counts", {})
        return counts.get(ref.key) if isinstance(counts, dict) else None

    def _publish_details(self, details: core.MRDetails, actor: str | None = None) -> None:
        ref = details.ref
        self._mr(ref, url=details.web_url or ref.url, title=details.title, source_branch=details.source_branch,
                 target_branch=details.target_branch, changes_count=details.changes_count,
                 commit_count=self._cached_commit_count(ref), author=details.author_name,
                 sha=details.sha, created_at=details.created_at, updated_at=details.updated_at,
                 merged_by=details.merged_by_name, **({"actor": actor} if actor is not None else {}))

    def _details_loaded(self, details: core.MRDetails) -> None:
        # Publish the merge request as soon as its metadata is available. The
        # approval lookup may still be in flight, but the user can already see
        # the title, author, SHA and (for an existing merge) the actual merger.
        self._publish_details(details)

    def _publish_approvals(
        self,
        ref: core.MRRef,
        approvals: core.ApprovalInfo | None,
        known: bool,
    ) -> None:
        self._mr(
            ref,
            approvers=list(self._approver_names(approvals)),
            approvals_known=known,
            approved_by_own=self._approved_by_own(approvals),
        )

    def _preload_approvals(self, ref: core.MRRef) -> None:
        if not getattr(self.glab, "supports_parallel_approval_prefetch", False):
            return
        if self._is_closed():
            return
        with self._approval_prefetch_lock:
            if ref.key in self._approval_prefetch:
                return
        try:
            future = self._approval_prefetch_pool.submit(self.glab.approvals, ref, False)
        except RuntimeError:
            return
        with self._approval_prefetch_lock:
            if self._is_closed():
                future.cancel()
                return
            self._approval_prefetch[ref.key] = future

    def _load_preflight_approvals(self, ref: core.MRRef, use_leader: bool) -> core.ApprovalInfo:
        with self._approval_prefetch_lock:
            future = self._approval_prefetch.pop(ref.key, None)
        if future is not None:
            if use_leader:
                future.cancel()
            else:
                try:
                    return future.result()
                except core.ProcessingStopped:
                    raise
                except Exception as error:
                    self.console.debug(f"{ref.key} 并行审批状态读取失败，改为重新读取：{error!r}")
        return self.glab.approvals(ref, use_leader)

    def _discard_preloaded_approvals(self, ref: core.MRRef) -> None:
        with self._approval_prefetch_lock:
            future = self._approval_prefetch.pop(ref.key, None)
        if future is not None:
            future.cancel()

    def _on_merge_confirmed(self, details: core.MRDetails) -> None:
        super()._on_merge_confirmed(details)
        self._mark_merged(details.ref)
        self._publish_details(details)

    def _approve_and_verify(self, plan: core.MRPlan) -> core.ApprovalInfo:
        self._set_stage(plan.ref, "approval")
        self._mr(plan.ref, status="approving", stage="approval")
        result = super()._approve_and_verify(plan)
        if result.actor_wrote:
            self._mark_approved(plan.ref)
        self._mr(plan.ref, approved=True, actor=plan.actor.name)
        self._publish_approvals(plan.ref, result, True)
        return result

    def _merge_attempt(
        self,
        plan: core.MRPlan,
        *,
        verify_before_write: bool = False,
    ) -> core.MRDetails:
        self._set_stage(plan.ref, "merge")
        self._mr(plan.ref, status="merging", stage="merge")
        return super()._merge_attempt(
            plan,
            verify_before_write=verify_before_write,
        )

    def _ensure_commit_count(self, ref: core.MRRef) -> None:
        if self._cached_commit_count(ref) is not None or self._is_closed():
            return
        task_id = self.task_id
        pending_key = (task_id, ref.key)

        def load() -> None:
            self.console.local.task_id = task_id
            self.console.local.mr_key = ref.key
            try:
                try:
                    count = self.glab.commit_count(ref)
                except core.AutomationError as error:
                    self.console.warning(f"{ref.key} 无法读取提交数，不影响审批结果：{error}")
                    self.console.debug(error.detail)
                    return
                self.events.send(
                    "mr",
                    task_id=task_id,
                    key=ref.key,
                    commit_count=count,
                )
            finally:
                with self._metadata_lock:
                    self._metadata_pending.discard(pending_key)
                self.console.local.task_id = ""
                self.console.local.mr_key = ""

        with self._metadata_lock:
            if pending_key in self._metadata_pending or self._is_closed():
                return
            self._metadata_pending.add(pending_key)
        try:
            self._commit_pool.submit(load)
        except RuntimeError:
            with self._metadata_lock:
                self._metadata_pending.discard(pending_key)

    def _finalize_approvals(
        self,
        ref: core.MRRef,
        plan: core.MRPlan,
        approvals: core.ApprovalInfo | None,
        approval_count: int,
        prefix: str,
    ) -> core.ApprovalInfo | None:
        # The merge result is already authoritative. Do not hold the visible
        # completion state behind one more GitLab read; refresh approvers in
        # the background and publish the delta when it arrives.
        self._schedule_approval_refresh(
            ref,
            plan,
            approvals,
            approval_count,
            prefix,
        )
        return approvals

    def _schedule_approval_refresh(
        self,
        ref: core.MRRef,
        plan: core.MRPlan,
        previous_approvals: core.ApprovalInfo | None,
        approval_count: int,
        prefix: str,
    ) -> None:
        task_id = self.task_id
        refresh_key = (task_id, ref.key)
        with self._metadata_lock:
            if self._is_closed() or refresh_key in self._approval_refresh_pending:
                return
            self._approval_refresh_pending.add(refresh_key)

        def load() -> None:
            self.console.local.task_id = task_id
            self.console.local.mr_key = ref.key
            try:
                fresh = self.glab.approvals(ref, plan.use_leader)
                if previous_approvals is not None:
                    for user_id, name in previous_approvals.approved_by.items():
                        fresh.approved_by.setdefault(user_id, name)
                if approval_count or fresh.user_has_approved:
                    fresh.approved_by.setdefault(plan.actor.user_id, plan.actor.name)
                self.events.send(
                    "mr",
                    task_id=task_id,
                    key=ref.key,
                    approvers=list(self._approver_names(fresh)),
                    approvals_known=True,
                    approved_by_own=self._approved_by_own(fresh),
                )
            except core.ProcessingStopped:
                pass
            except core.AutomationError as error:
                self.console.warning(
                    f"{prefix} 合并已完成，但读取最终审批人失败，"
                    f"保留处理中的审批记录：{error}"
                )
                self.console.debug(error.detail)
            except Exception as error:
                self.console.debug(f"{prefix} 后台刷新审批人异常：{error!r}")
            finally:
                with self._metadata_lock:
                    self._approval_refresh_pending.discard(refresh_key)
                self.console.local.task_id = ""
                self.console.local.mr_key = ""

        try:
            self._metadata_pool.submit(load)
        except RuntimeError:
            with self._metadata_lock:
                self._approval_refresh_pending.discard(refresh_key)

    def _process_one(self, ref: core.MRRef, index: int, total: int):
        started = time.monotonic()
        self.console.local.task_id = self.task_id
        self.console.local.mr_key = ref.key
        with self._active_lock:
            self.active_mrs += 1
        self.progress()
        try:
            self._wait_until_unlocked("处理 MR")
            result = super()._process_one(ref, index, total)
            result.stage = self._stage_for(ref)
            if result.merged_count:
                self._ensure_commit_count(ref)
            self._mr(ref, status="failed" if result.error else "completed",
                     stage=self._stage_for(ref),
                     error=result.error or "", elapsed=time.monotonic() - started,
                     owned_merge=result.owned_merge,
                     merged_by=result.merged_by,
                     merge_owner_known=result.merge_owner_known)
            return result
        except core.ProcessingStopped:
            self._mr(ref, status="stopped", stage=self._stage_for(ref),
                     elapsed=time.monotonic() - started,
                     summary="监听已停止，未继续处理")
            raise
        except Exception as error:
            stage = self._stage_for(ref)
            message = f"{ref.key} 处理异常：{error}"
            self.console.error(message)
            self.console.debug(repr(error))
            with self._state_lock:
                approved = ref.key in self._approved_refs
                merged = ref.key in self._merged_refs
            self._mr(ref, status="failed", stage=stage, error=message,
                     elapsed=time.monotonic() - started)
            return core.MRResult(
                approved_count=1 if approved else 0,
                merged_count=1 if merged else 0,
                error=message,
                stage=stage,
            )
        finally:
            self._discard_preloaded_approvals(ref)
            with self._active_lock:
                self.active_mrs -= 1
            self.progress()
            self._clear_state(ref)
            self.console.local.task_id = ""
            self.console.local.mr_key = ""

    @staticmethod
    def _merge_counts(results: Mapping[int, core.MRResult]) -> tuple[int, int, int, int, int]:
        approvals = sum(r.approved_count for r in results.values())
        merges = sum(r.merged_count for r in results.values())
        owned = sum(r.owned_merge for r in results.values() if r.merged_count)
        unknown_owner = sum(
            not r.owned_merge and not r.merge_owner_known
            for r in results.values()
            if r.merged_count
        )
        other_owner = max(0, merges - owned - unknown_owner)
        return approvals, merges, owned, other_owner, unknown_owner

    def _publish_progress(
        self,
        task: core.MessageTask,
        results: Mapping[int, core.MRResult],
        total: int,
        started: float,
    ) -> None:
        """Show completed MRs immediately while the rest of the message runs."""
        if self.stop_event.is_set() or len(results) >= total:
            return
        rows = [
            self._mr_result_summary(task.refs[index - 1], results[index])
            for index in sorted(results)
        ]
        approvals, merges, owned, other_owner, unknown_owner = self._merge_counts(results)
        summary = (
            f"{total} 个 MR：已完成 {len(results)} 个，"
            f"正在处理 {total - len(results)} 个"
        )
        self.events.send(
            "task_update",
            id=task.event_key,
            status="running",
            approved_count=approvals,
            merged_count=merges,
            owned_merge_count=owned,
            other_merge_count=other_owner,
            unknown_merge_count=unknown_owner,
            received=False,
            elapsed=time.monotonic() - started,
            summary=summary,
            mr_summaries=rows,
            error="",
        )

    def _process_parallel(
        self,
        task: core.MessageTask,
        total: int,
        started: float,
    ) -> tuple[dict[int, core.MRResult], bool, int]:
        """Run a multi-MR message using the persistent MR pool and live concurrency cap."""
        results: dict[int, core.MRResult] = {}
        results_lock = threading.Lock()
        pending: queue.Queue[int] = queue.Queue()
        for index in range(1, total + 1):
            pending.put(index)
        stopped_state = {"stopped": False, "stopped_count": 0}
        active_workers = {"count": 0}

        def consume() -> None:
            try:
                while True:
                    try:
                        index = pending.get_nowait()
                    except queue.Empty:
                        return
                    ref = task.refs[index - 1]
                    try:
                        result = self._run_limited(ref, index, total)
                    except core.ProcessingStopped:
                        with results_lock:
                            stopped_state["stopped"] = True
                            stopped_state["stopped_count"] += 1
                        result = core.MRResult()
                    except Exception as error:
                        message = f"任务处理异常：{error}"
                        self.console.error(message)
                        self.console.debug(repr(error))
                        result = core.MRResult(error=message)
                    with results_lock:
                        results[index] = result
                        self._publish_progress(task, results, total, started)
                    self.wake_waiters()
            finally:
                with self._approval_cv:
                    active_workers["count"] = max(0, active_workers["count"] - 1)
                    self._approval_cv.notify_all()

        with self._approval_cv:
            while True:
                desired = min(max(1, self.max_concurrent_mrs), total)
                while active_workers["count"] < desired and not pending.empty() and not self._closed:
                    try:
                        self._mr_pool.submit(consume)
                    except RuntimeError:
                        break
                    active_workers["count"] += 1
                if (pending.empty() or self._closed) and active_workers["count"] == 0:
                    break
                self._approval_cv.wait(timeout=0.5)
        return results, stopped_state["stopped"], stopped_state["stopped_count"]

    def process(self, task: core.MessageTask) -> None:
        with self._settings_lock:
            settings = dict(self.settings)
        self.apply_settings(settings)
        self.task_id = task.event_key
        self.own_user_ids = {self.primary_identity.user_id}
        configured_leader = getattr(self, "configured_leader", None)
        if settings["include_fallback_for_received"] and configured_leader:
            self.own_user_ids.add(configured_leader.user_id)
        total = len(task.refs)
        results: dict[int, Any] = {}
        started = time.monotonic()
        stopped = False
        stopped_count = 0
        if total == 1:
            try:
                results[1] = self._process_one(task.refs[0], 1, 1)
            except core.ProcessingStopped:
                stopped = True
                stopped_count = 1
                results[1] = core.MRResult()
            except Exception as error:
                message = f"任务处理异常：{error}"
                self.console.error(message)
                self.console.debug(repr(error))
                results[1] = core.MRResult(error=message)
        else:
            results, stopped, stopped_count = self._process_parallel(task, total, started)
        approvals, merges, owned, other_owner, unknown_owner = self._merge_counts(results)
        errors = [r.error for r in results.values() if r.error]
        mr_summaries = [
            self._mr_result_summary(task.refs[index - 1], results[index])
            for index in range(1, total + 1)
            if index in results
        ]
        receipt_owned = sum(r.receipt_eligible for r in results.values())
        received = False
        receipt_error = ""
        should_receive = not stopped and settings["send_received"] and receipt_owned > 0 and (
            settings["received_condition"] == "any_owned_merge" or not errors
        )
        status = "stopped" if stopped else "completed"
        if not stopped and errors:
            status = "partial" if approvals or merges or owned else "failed"
        summary_parts = [f"{total} 个 MR"]
        if approvals:
            summary_parts.append(f"已审批 {approvals} 个")
        if merges:
            summary_parts.append(f"已合并 {merges} 个")
        if stopped_count:
            summary_parts.append(f"{stopped_count} 个未完成")
        if errors:
            summary_parts.append(f"{len(errors)} 个处理失败")
        summary = "，".join(summary_parts)
        if stopped:
            summary = f"监听已停止：{summary}"

        def emit_task_update() -> None:
            self.events.send(
                "task_update",
                id=task.event_key,
                status=status,
                approved_count=approvals,
                merged_count=merges,
                owned_merge_count=owned,
                other_merge_count=other_owner,
                unknown_merge_count=unknown_owner,
                received=received,
                elapsed=time.monotonic() - started,
                summary=summary,
                mr_summaries=mr_summaries,
                error="；".join(errors + ([receipt_error] if receipt_error else [])),
            )

        # Show the MR result as soon as GitLab is done. The DWS "收到"
        # reaction is an independent best-effort write and must not make the
        # approval result look slower than it is.
        emit_task_update()
        if should_receive:
            try:
                self._wait_until_unlocked("添加收到表态")
                self.dws.add_received(task.conversation_id, task.message_id)
                received = True
                self.console.success("已给原消息添加收到表态")
            except core.ProcessingStopped:
                receipt_error = "监听已停止，未添加收到"
            except Exception as error:
                receipt_error = str(error)
                self.console.error(f"MR 处理已结束，添加收到失败：{error}")
                if status == "completed":
                    status = "partial" if approvals or merges or owned else "failed"
            if received:
                summary += "，已添加收到"
            elif receipt_error:
                summary += f"，添加收到失败：{receipt_error}"
            emit_task_update()

        notification_body = core.notification_message(
            total,
            task.refs,
            results,
            received=received,
            receipt_error=receipt_error,
            stopped_count=stopped_count,
        )
        if stopped:
            self.notifier.send("代码审批已停止", notification_body, task.sender_name, task_id=task.event_key)
        else:
            self.notifier.send(
                "代码审批处理完成" if status == "completed"
                else "代码审批处理失败" if status == "failed"
                else "代码审批部分完成",
                notification_body,
                task.sender_name,
                task_id=task.event_key,
            )

    @staticmethod
    def _mr_result_summary(ref: core.MRRef, result: core.MRResult) -> str:
        return core.mr_result_summary(ref, result)


class ApplicationRuntime(core.ListenerRuntime):
    def __init__(
        self,
        *args: Any,
        events: Events,
        settings: Callable[[], dict[str, Any]],
        store: StateStore | None = None,
        **kwargs: Any,
    ):
        snapshot = settings()
        super().__init__(
            *args,
            queue_size=snapshot["queue_capacity"],
            max_urls=snapshot["max_mrs_per_message"],
            reconnect_delays=snapshot["reconnect_delays"],
            **kwargs,
        )
        self.events = events
        self.settings = settings
        self.store = store
        if store is not None:
            self.recent_messages.hydrate(store.load_recent_keys())
        # Store both monotonic and wall-clock timestamps so macOS sleep time
        # (which pauses monotonic()) counts toward max_queue_age_seconds.
        self.enqueued: dict[str, tuple[float, float]] = {}
        self._connection_lock = threading.Lock()
        self._status_lock = threading.Lock()
        self._connection = "starting"
        self.active_task_id = ""
        self._accept_lock = threading.Lock()
        self.engine.progress = self.emit_state
        self.avatars = SenderAvatars(
            self._lookup_sender_avatar,
            lambda task_id, url: self.events.send("task_update", id=task_id, sender_avatar_url=url),
        )
        self.monitor_stop = threading.Event()
        self._wake_reconnect = threading.Event()
        self._mark_read_tasks: queue.Queue[core.MessageTask | None] = queue.Queue(
            maxsize=max(1, snapshot["queue_capacity"])
        )
        self._mark_read_thread: threading.Thread | None = None

    @property
    def connection(self) -> str:
        with self._connection_lock:
            return self._connection

    @connection.setter
    def connection(self, value: str) -> None:
        with self._connection_lock:
            self._connection = value

    def _lookup_sender_avatar(self, contact: core.ContactCandidate) -> str:
        """Resolve a DingTalk avatar, falling back to the same person on GitLab."""
        try:
            url = lookup_sender_avatar(self.dws, contact)
        except Exception as error:
            self.console.debug(f"读取{contact.name}的钉钉头像失败，尝试 GitLab：{error!r}")
            url = ""
        if url:
            return url
        glab = getattr(self.engine, "glab", None)
        if glab is None:
            return ""
        try:
            resolved = resolve_sender_contact(self.dws, contact)
            return lookup_gitlab_avatar(glab, resolved, self.gitlab_host)
        except Exception as error:
            self.console.debug(f"读取{contact.name}的 GitLab 头像失败：{error!r}")
            return ""

    def _ready(self) -> None:
        if self.stop_event.is_set():
            return
        self.connection = "listening"
        self.emit_state()

    def apply_settings(self, settings: dict[str, Any] | None = None) -> None:
        current = dict(self.settings() if settings is None else settings)
        with self._accept_lock:
            with self.tasks.mutex:
                self.tasks.maxsize = current["queue_capacity"]
            with self._mark_read_tasks.mutex:
                self._mark_read_tasks.maxsize = max(1, current["queue_capacity"])
            self._trim_queue_to_capacity()
        self.max_urls = current["max_mrs_per_message"]
        self.reconnect_delays = tuple(current["reconnect_delays"])
        if hasattr(self.engine, "apply_settings"):
            self.engine.apply_settings(current)
        else:
            self.engine.settings = current
        # A changed process_while_locked value must release waiters now.
        self.screen_lock.wake()

    def _trim_queue_to_capacity(self) -> None:
        """Discard waiting messages if a live setting reduced queue capacity."""
        while True:
            with self.tasks.mutex:
                if len(self.tasks.queue) <= self.tasks.maxsize:
                    return
            try:
                task = self.tasks.get_nowait()
            except queue.Empty:
                return
            if task is None:
                # Never swallow the shutdown sentinel; put it back immediately.
                self.tasks.task_done()
                try:
                    self.tasks.put_nowait(None)
                except queue.Full:
                    pass
                return
            self._discard(task, "队列容量已调整，移除超出上限的等待消息")
            self.tasks.task_done()

    def emit_state(self) -> None:
        status = self.connection
        if status == "listening" and self.screen_lock.reason():
            status = self.screen_lock.reason()
        self.events.send("state", status=status, connected=self.connection == "listening",
                         is_locked=self.screen_lock.locked, paused=self.screen_lock.paused.is_set(),
                         queue_count=self.tasks.qsize(), active_count=self.engine.active_mrs,
                         active_task_id=self.active_task_id)

    def set_paused(self, paused: bool) -> None:
        self.screen_lock.paused.set() if paused else self.screen_lock.paused.clear()
        self.screen_lock.wake()
        self.emit_state()

    def handle_system_wake(self, reason: str = "wake") -> None:
        """Reset stale sockets/DNS and nudge the DWS subscription after wake or network change."""
        reset = getattr(self.engine, "reset_network_state", None)
        if callable(reset):
            reset()
        self.screen_lock.refresh()
        self.screen_lock.wake()
        if self.stop_event.is_set():
            return
        self.console.info("检测到系统唤醒或网络变化，刷新连接与订阅状态" if reason == "wake" else "检测到网络变化，已刷新连接缓存")
        # After macOS sleep, DWS WebSocket streams can stay silently half-open.
        # Restart the subscription subprocess cleanly so incoming approvals resume.
        if reason == "wake":
            self._wake_reconnect.set()
            with self._process_lock:
                process = self._dws_process
            if process is not None and process.poll() is None:
                self._terminate_dws_process(process)

    def enqueue_retry(self, task: core.MessageTask) -> None:
        """Re-enqueue a previously failed/partial/stopped task for manual retry."""
        with self._accept_lock:
            if self.stop_event.is_set():
                raise core.AutomationError("监听正在停止，无法重试任务")
            if not self._reserve(task.refs):
                raise core.AutomationError("该任务的 MR 已在队列或正在处理中")
            self.enqueued[task.event_key] = (time.monotonic(), time.time())
            try:
                self.tasks.put_nowait(task)
            except queue.Full:
                self._release(task.refs)
                self.enqueued.pop(task.event_key, None)
                raise core.AutomationError("待处理队列已满，请稍后重试")
        self.events.send("task_update", id=task.event_key, status="queued", summary="已加入手动重试队列", error="")
        for ref in task.refs:
            self.events.send("mr", task_id=task.event_key, key=ref.key, status="waiting", stage="", error="")
        self.emit_state()

    def _monitor(self) -> None:
        previous = None
        while not self.monitor_stop.is_set():
            self.screen_lock.refresh()
            state = (self.screen_lock.locked, self.screen_lock.reason(), self.tasks.qsize(), self.engine.active_mrs)
            if state != previous:
                self.emit_state()
                previous = state
            self.monitor_stop.wait(1)

    def _task_record(self, event: Mapping[str, Any], key: str, sender: str, refs=(), *,
                     request_avatar: bool = True, **values: Any) -> str:
        sender_id = str(event.get("sender_open_dingtalk_id", ""))
        event_avatar = avatar_url(core.first_avatar_value(event))
        if event_avatar and sender_id:
            self.avatars.remember(sender_id, event_avatar)
        self.events.send("task", task={
            "id": key, "sender": sender, "received_at": time.time(),
            "sender_avatar_url": event_avatar or self.avatars.cached_url(sender_id),
            "conversation_id": str(event.get("conversation_id", "")),
            "conversation_title": self.approval_group.title,
            "message_id": str(event.get("message_id", "")),
            "content": str(event.get("content", "")),
            "status": "queued", "summary": "等待处理", "error": "",
            "mrs": [{"key": r.key, "url": r.url, "title": "", "status": "waiting"} for r in refs],
            **values,
        })
        if request_avatar and not event_avatar and values.get("status") != "discarded" and sender_id in self.allowed_senders:
            self.avatars.request(self.allowed_senders[sender_id], key)
        return event_avatar

    def _handle_event(self, event: Mapping[str, Any]) -> None:
        if self.stop_event.is_set():
            return
        matched, _ = core.event_matches(event, self.allowed_senders, self.approval_group.open_conversation_id)
        if not matched:
            return
        try:
            key = core.event_key(event)
        except core.AutomationError as error:
            self.console.error(str(error))
            return
        if self.recent_messages.contains(key):
            self.console.debug("忽略当前进程内重复投递的消息")
            return
        sender = self.allowed_senders[str(event["sender_open_dingtalk_id"])].name
        self.screen_lock.refresh()
        reason = self.screen_lock.reason()
        if self.screen_lock.disposition() == "discard":
            self._task_record(event, key, sender, status="discarded",
                              summary="手动暂停期间已丢弃" if reason == "paused" else "锁屏期间已丢弃")
            return
        settings = dict(self.settings())
        direct_refs = None
        direct_error: core.AutomationError | None = None
        try:
            direct_refs, _ = core.extract_mr_refs_from_message(
                str(event["content"]), None, self.gitlab_host, settings["max_mrs_per_message"])
        except core.AutomationError as error:
            direct_error = error
        try:
            detail = None
            embedded_quote = core.quoted_message(event)
            # Only perform a remote message lookup when the body had no MR link
            # at all (not when it had a malformed link or exceeded max_mrs).
            no_direct_links = direct_error is not None and (
                "没有发现合并请求链接" in str(direct_error)
                or "没有可处理的公司 GitLab 合并请求链接" in str(direct_error)
            )
            if settings["parse_quoted_messages"] and (
                no_direct_links or embedded_quote is not None
            ):
                if embedded_quote is not None:
                    detail = event
                elif no_direct_links:
                    try:
                        detail = self.dws.message_by_id(str(event["message_id"]))
                    except core.AutomationError as error:
                        self.console.warning(f"引用内容暂时不可用，继续检查正文：{error}")
            if detail is not None:
                refs, used_quote = core.extract_mr_refs_from_message(
                    str(event["content"]), detail, self.gitlab_host,
                    settings["max_mrs_per_message"])
            elif direct_refs is not None:
                refs, used_quote = direct_refs, False
            elif direct_error is not None:
                raise direct_error
            else:
                refs, used_quote = core.extract_mr_refs_from_message(
                    str(event["content"]), None, self.gitlab_host,
                    settings["max_mrs_per_message"])
        except core.AutomationError as error:
            self._task_record(event, key, sender, status="invalid", summary="消息无法处理", error=str(error))
            return
        task = core.MessageTask(key, str(event["message_id"]), str(event["conversation_id"]), sender, refs)
        with self._accept_lock:
            if self.stop_event.is_set():
                return
            if self.recent_messages.contains(key):
                self.console.debug("忽略当前进程内重复投递的消息")
                return
            if not self._reserve(refs):
                self._task_record(event, key, sender, refs, status="discarded",
                                  summary="包含已在队列或正在处理的 MR")
                return
            embedded_avatar = self._task_record(
                event,
                key,
                sender,
                refs,
                request_avatar=False,
                quoted=used_quote,
                summary="等待手动恢复" if reason == "paused" else "等待解锁" if reason == "locked" else "等待处理",
            )
            self.enqueued[key] = (time.monotonic(), time.time())
            self.recent_messages.add_if_new(key)
            if self.store is not None:
                self.store.record_recent_key(key)
            while True:
                try:
                    self.tasks.put_nowait(task)
                    break
                except queue.Full:
                    if settings["queue_overflow_policy"] != "drop_oldest":
                        self._discard(task, "队列已满，按设置丢弃了新消息")
                        self.emit_state()
                        return
                    try:
                        old = self.tasks.get_nowait()
                    except queue.Empty:
                        # Worker concurrently drained the queue; retry enqueue.
                        continue
                    if old is None:
                        self.tasks.task_done()
                        try:
                            self.tasks.put_nowait(None)
                        except queue.Full:
                            pass
                        self._discard(task, "监听正在停止，未加入队列")
                        self.emit_state()
                        return
                    self._discard(old, "队列已满，按设置移除了最早的待处理消息")
                    self.tasks.task_done()
            sender_id = str(event["sender_open_dingtalk_id"])
            if not embedded_avatar and sender_id in self.allowed_senders:
                self.avatars.request(self.allowed_senders[sender_id], key)
        self.emit_state()

    def _discard(self, task: core.MessageTask, reason: str, *, release: bool = True) -> None:
        if release:
            self._release(task.refs)
        self.enqueued.pop(task.event_key, None)
        self.recent_messages.forget(task.event_key)
        if self.store is not None:
            self.store.forget_recent_key(task.event_key)
        self.events.send("task_update", id=task.event_key, status="discarded", summary=reason)

    def clear_queue(self) -> int:
        with self._accept_lock:
            count = 0
            sentinel_seen = False
            while True:
                try:
                    task = self.tasks.get_nowait()
                except queue.Empty:
                    break
                if task is None:
                    sentinel_seen = True
                    self.tasks.task_done()
                    break
                self._discard(task, "已手动清空待处理队列")
                count += 1
                self.tasks.task_done()
            if sentinel_seen:
                try:
                    self.tasks.put_nowait(None)
                except queue.Full:
                    pass
        self.emit_state()
        return count

    def _start_mark_read_worker(self) -> None:
        if self._mark_read_thread is not None and self._mark_read_thread.is_alive():
            return
        self._mark_read_thread = threading.Thread(
            target=self._mark_read_worker,
            name="mark-read",
            daemon=True,
        )
        self._mark_read_thread.start()

    def _mark_read_worker(self) -> None:
        while True:
            task = self._mark_read_tasks.get()
            try:
                if task is None:
                    return
                if self.stop_event.is_set():
                    continue
                self._mark_read(task)
            except core.ProcessingStopped:
                continue
            except Exception as error:
                self.console.debug(f"后台标记已读异常：{error!r}")
            finally:
                self._mark_read_tasks.task_done()

    def _queue_mark_read(self, task: core.MessageTask) -> None:
        if self._mark_read_thread is None or not self._mark_read_thread.is_alive():
            self._mark_read(task)
            return
        try:
            self._mark_read_tasks.put_nowait(task)
        except queue.Full:
            self.console.debug("标记已读队列已满，跳过本次已读回执")

    def _task_age_seconds(self, event_key: str) -> float:
        with self._accept_lock:
            entry = self.enqueued.get(event_key)
        if entry is None:
            return 0.0
        if isinstance(entry, tuple):
            mono_ts, wall_ts = entry
            return max(time.monotonic() - mono_ts, time.time() - wall_ts)
        # Compatibility if tests inject a bare monotonic float directly.
        return max(0.0, time.monotonic() - float(entry))

    def _worker(self) -> None:
        while True:
            try:
                task = self.tasks.get()
            except queue.Empty:
                continue
            if task is None:
                self.tasks.task_done()
                return
            try:
                if self.stop_event.is_set():
                    with self._accept_lock:
                        self._discard(task, "监听已停止，未执行待处理消息", release=False)
                    continue
                if not self.screen_lock.wait_until_unlocked(self.stop_event, "处理审批消息"):
                    with self._accept_lock:
                        self._discard(task, "监听已停止", release=False)
                    continue
                settings = dict(self.settings())
                age = self._task_age_seconds(task.event_key)
                if settings["max_queue_age_seconds"] and age >= settings["max_queue_age_seconds"]:
                    with self._accept_lock:
                        self._discard(task, "等待时间超过设置上限，已跳过", release=False)
                    continue
                self.apply_settings(settings)
                clear_caches = getattr(self.engine.glab, "clear_caches", None)
                if callable(clear_caches):
                    clear_caches()
                self.engine.leader_identity = self.engine.configured_leader if settings["use_fallback_for_own_mr"] else None
                self.active_task_id = task.event_key
                self.console.local.task_id = task.event_key
                self._worker_active.set()
                self.events.send("task_update", id=task.event_key, status="running", summary="正在处理")
                self.emit_state()
                if settings["mark_read"]:
                    self._queue_mark_read(task)
                self.notifier.send("收到代码审批请求", f"收到 {len(task.refs)} 个 MR，开始处理", task.sender_name, task_id=task.event_key)
                self.engine.process(task)
            except core.ProcessingStopped:
                self.events.send("task_update", id=task.event_key, status="stopped", summary="已停止后续操作")
            except Exception as error:
                self.console.error(f"任务处理失败：{error}")
                self.events.send("task_update", id=task.event_key, status="failed", summary="任务处理失败", error=str(error))
            finally:
                self._worker_active.clear()
                self.active_task_id = ""
                self.console.local.task_id = ""
                self.console.local.mr_key = ""
                # Always release MR reservations exactly once here.
                self._release(task.refs)
                with self._accept_lock:
                    self.enqueued.pop(task.event_key, None)
                self.tasks.task_done()
                self.emit_state()

    def _relay_dws_status(
        self,
        stream: Any,
        ready_event: threading.Event,
        status_lines: list[str],
        done_event: threading.Event,
    ) -> None:
        try:
            for line in stream:
                status = core.ANSI_ESCAPE_RE.sub("", line).strip()
                if not status:
                    continue
                with self._status_lock:
                    status_lines.append(status)
                    del status_lines[:-core.MAX_DWS_STATUS_LINES]
                if status.startswith("[event] ready"):
                    ready_event.set()
                    self._ready_count += 1
                    self._ready()
                    self.console.success("钉钉真实订阅已就绪")
                elif "state=connected" in status:
                    if ready_event.is_set() and not self.stop_event.is_set():
                        self._ready()
                elif any(v in status.lower() for v in ("state=disconnected", "state=reconnecting", "[event] exited")) and not self.stop_event.is_set():
                    self.connection = "reconnecting"
                    self.emit_state()
                else:
                    self.console.debug(status)
        finally:
            done_event.set()

    @staticmethod
    def _terminate_dws_process(process: subprocess.Popen[str]) -> None:
        if process.poll() is not None:
            return
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError, OSError):
            try:
                process.terminate()
            except OSError:
                pass

    def request_stop(self, signum: int | None = None) -> None:
        # Set stop_event BEFORE waking waiters or marking connection="stopping",
        # otherwise woken threads can see stop_event unset and go back to sleep.
        super().request_stop(signum)
        self.avatars.close()
        self.connection = "stopping"
        self.emit_state()
        self.screen_lock.wake()
        wake = getattr(self.engine, "wake_waiters", None)
        if callable(wake):
            wake()

    def run(self) -> int:
        self.screen_lock.refresh()
        monitor = threading.Thread(target=self._monitor, name="screen-state", daemon=True)
        worker = threading.Thread(target=self._worker, name="approval-worker", daemon=True)
        self._start_mark_read_worker()
        monitor.start()
        worker.start()
        self._recover_stale_bus_before_listen()
        pre_ready_failures = 0
        reconnect_index = 0
        try:
            while not self.stop_event.is_set():
                self._wake_reconnect.clear()
                self.connection = "starting" if self._ready_count == 0 and reconnect_index == 0 else "reconnecting"
                self.emit_state()
                ready = threading.Event()
                status_done = threading.Event()
                stdout_done = threading.Event()
                process_wake = threading.Event()
                status_lines: list[str] = []
                try:
                    process = subprocess.Popen(
                        self.dws.consume_command(),
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        text=True,
                        bufsize=1,
                        start_new_session=True,
                    )
                except OSError as error:
                    raise core.AutomationError(f"无法启动钉钉监听：{error}") from error
                with self._process_lock:
                    self._dws_process = process
                assert process.stdout is not None and process.stderr is not None
                incoming: queue.Queue[str] = queue.Queue(maxsize=1000)
                reader_stop = threading.Event()
                handler_stop = threading.Event()

                def relay_status():
                    try:
                        self._relay_dws_status(process.stderr, ready, status_lines, status_done)
                    finally:
                        process_wake.set()

                def read_events(stream=process.stdout, mailbox=incoming, done=stdout_done, cancel=reader_stop):
                    try:
                        for line in stream:
                            if self.stop_event.is_set() or cancel.is_set():
                                break
                            # If stdout floods before [event] ready, drop oldest
                            # buffered line rather than stalling the OS pipe.
                            while not self.stop_event.is_set() and not cancel.is_set():
                                try:
                                    mailbox.put(line, timeout=0.2)
                                    break
                                except queue.Full:
                                    if not ready.is_set():
                                        try:
                                            mailbox.get_nowait()
                                        except queue.Empty:
                                            pass
                                        continue
                                    continue
                    finally:
                        done.set()
                        process_wake.set()

                def handle_events(mailbox=incoming, cancel=handler_stop):
                    while not cancel.is_set() and not self.stop_event.is_set() and not ready.wait(0.1):
                        pass
                    while not cancel.is_set() and not self.stop_event.is_set():
                        try:
                            line = mailbox.get(timeout=0.2)
                        except queue.Empty:
                            if stdout_done.is_set():
                                break
                            continue
                        try:
                            payload = json.loads(line)
                            if isinstance(payload, dict):
                                self._handle_event(payload)
                        except json.JSONDecodeError:
                            self.console.warning("忽略一条无法识别的钉钉事件")
                        except Exception as error:
                            self.console.error(f"处理钉钉事件异常：{error}")
                            self.console.debug(repr(error))
                        finally:
                            if stdout_done.is_set() and mailbox.empty():
                                process_wake.set()

                status_thread = threading.Thread(target=relay_status, name="dws-status", daemon=True)
                output_thread = threading.Thread(target=read_events, name="dws-events", daemon=True)
                handler_thread = threading.Thread(target=handle_events, name="approval-events", daemon=True)
                status_thread.start()
                output_thread.start()
                handler_thread.start()
                deadline = time.monotonic() + self.settings()["command_timeout_seconds"]
                try:
                    while not self.stop_event.is_set():
                        if not ready.is_set():
                            if process.poll() is not None:
                                break
                            remaining = deadline - time.monotonic()
                            if remaining <= 0:
                                with self._status_lock:
                                    status_lines.append('{"reason":"startup_timeout","retryable":true}')
                                self.console.warning("等待钉钉订阅就绪超时，正在结束本次连接")
                                break
                            # Wake immediately on stop, ready, or process stream EOF.
                            if ready.wait(timeout=min(0.25, remaining)):
                                continue
                            continue
                        if process.poll() is not None and stdout_done.is_set() and incoming.empty():
                            break
                        if self._wake_reconnect.is_set():
                            break
                        # Event-driven wait eliminates continuous 10Hz idle CPU wakeups.
                        process_wake.wait(timeout=2.0)
                        process_wake.clear()
                finally:
                    reader_stop.set()
                    handler_stop.set()
                    self._terminate_dws_process(process)
                    try:
                        returncode = process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        self.connection = "stopping"
                        self.console.warning(
                            f"钉钉连接组件（PID {process.pid}）仍在清理订阅，强制结束"
                        )
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except (ProcessLookupError, PermissionError, OSError):
                            try:
                                process.kill()
                            except OSError:
                                pass
                        try:
                            returncode = process.wait(timeout=2)
                        except subprocess.TimeoutExpired:
                            self.console.error("钉钉连接组件未能退出，已放弃等待")
                            returncode = -1
                    output_thread.join(timeout=1.5)
                    handler_thread.join(timeout=1.5)
                    status_thread.join(timeout=1.5)
                    # Only close pipes whose reader thread actually finished to
                    # prevent cross-thread ValueError on buffered I/O.
                    if not output_thread.is_alive():
                        try:
                            process.stdout.close()
                        except OSError:
                            pass
                    if not status_thread.is_alive():
                        try:
                            process.stderr.close()
                        except OSError:
                            pass
                    with self._process_lock:
                        self._dws_process = None
                if self.stop_event.is_set():
                    break
                if self._wake_reconnect.is_set():
                    pre_ready_failures = 0
                    reconnect_index = 0
                    self.stop_event.wait(0.5)
                    continue
                if not ready.is_set():
                    while not incoming.empty():
                        line = incoming.get_nowait()
                        try:
                            payload = json.loads(line)
                            if isinstance(payload, dict) and ("error" in payload or payload.get("success") is False):
                                with self._status_lock:
                                    status_lines.append(line)
                        except json.JSONDecodeError:
                            pass
                with self._status_lock:
                    snapshot_lines = list(status_lines)
                decision = startup_decision(snapshot_lines, returncode)
                if ready.is_set():
                    pre_ready_failures = 0
                    reconnect_index = 0
                else:
                    pre_ready_failures += 1
                if decision.terminal or (not ready.is_set() and pre_ready_failures > decision.additional_attempts):
                    raise core.AutomationError(f"{decision.reason}；已停止自动重试")
                delays = self.settings()["reconnect_delays"]
                delay = max(delays[min(reconnect_index, len(delays) - 1)], decision.wait_seconds)
                reconnect_index += 1
                self.connection = "reconnecting"
                self.console.warning(f"{decision.reason}；{delay:g} 秒后重新连接")
                self.emit_state()
                self.stop_event.wait(delay)
        finally:
            self.avatars.close()
            self.stop_event.set()
            self.screen_lock.wake()
            wake = getattr(self.engine, "wake_waiters", None)
            if callable(wake):
                wake()
            self.clear_queue()
            while True:
                try:
                    self.tasks.put(None, timeout=0.2)
                    break
                except queue.Full:
                    if not worker.is_alive():
                        break
            worker.join(timeout=4)
            if worker.is_alive():
                self.console.error("审批工作线程未能及时结束，可能仍有外部命令未响应")
            if hasattr(self.engine, "close"):
                self.engine.close()
            try:
                self._mark_read_tasks.put_nowait(None)
            except queue.Full:
                pass
            if self._mark_read_thread is not None:
                self._mark_read_thread.join(timeout=1.5)
            self.monitor_stop.set()
            monitor.join(timeout=2)
            self._cleanup_idle_bus_after_listen()
        return 0

    def _cleanup_idle_bus_after_listen(self) -> None:
        """Stop the local bus once its last consumer has exited."""
        cleanup = getattr(self.dws, "recover_stale_event_bus", None)
        if not callable(cleanup):
            return
        try:
            recovered, message = cleanup(timeout=5)
        except Exception as error:
            self.console.debug(f"停止后清理 DWS 事件总线失败：{error!r}")
            return
        if recovered:
            self.console.success(message)
        else:
            self.console.debug(message)
