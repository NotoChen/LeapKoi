from dataclasses import replace
from pathlib import Path
import json
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Engine"))
import listener_core as core
from configuration import DEFAULTS
from protocol import Events, EventConsole, EventNotifier
from runtime import ApplicationEngine, PolicyGate
from worker import AppDws


class GitLabFake:
    def __init__(self):
        self.calls = []
        self.items = {}
        self.approved = set()
        self.approvers = {}
        self.commit_counts = {}
        self.lost_merge_response = False
        self.return_merge_details = False
        self.changed_sha = False
        self.preflight_barrier = None
        self.details_errors = set()
        self.approve_errors = set()
        self.merge_errors = set()
        self.seen = set()
        self.lock = threading.Lock()

    def add(self, iid=1, **changes):
        ref = core.parse_mr_url(f"https://git2.superboss.cc/erp/core/-/merge_requests/{iid}")
        details = core.MRDetails(ref, "测试修改", "opened", "sha-original", 20, "作者", "author", None, "",
                                 False, False, "can_be_merged", "feature/test", "main", "3", "2026-10-01", "2026-10-08")
        self.items[iid] = replace(details, **changes)
        return ref

    def details(self, ref):
        with self.lock:
            first = ref.iid not in self.seen
            self.seen.add(ref.iid)
            self.calls.append(("details", ref.iid))
        if ref.iid in self.details_errors:
            raise RuntimeError("preflight exploded")
        if first and self.preflight_barrier and ref.iid <= 2:
            self.preflight_barrier.wait(timeout=2)
        return replace(self.items[ref.iid])

    def commit_count(self, ref):
        self.calls.append(("commits", ref.iid))
        self.commit_counts[ref.key] = 2
        return 2

    def approvals(self, ref, use_leader=False):
        self.calls.append(("approvals", ref.iid, use_leader))
        done = ref.iid in self.approved
        actor = 2 if use_leader else 1
        names = dict(self.approvers.get(ref.iid, {}))
        if done:
            names[actor] = "本人"
        return core.ApprovalInfo(1, 0 if done else 1, done, True, names)

    def approve(self, ref, sha, use_leader=False):
        self.calls.append(("approve", ref.iid, sha, use_leader))
        if ref.iid in self.approve_errors:
            raise RuntimeError("approval exploded")
        self.approved.add(ref.iid)

    def merge(self, ref, sha, use_leader=False):
        self.calls.append(("merge", ref.iid, sha, use_leader))
        if ref.iid in self.merge_errors:
            raise RuntimeError("merge exploded")
        if self.items[ref.iid].state == "merged":
            raise core.AutomationError("合并请求已经被其他成员合并")
        if self.changed_sha:
            self.items[ref.iid].sha = "sha-new"
            raise core.AutomationError("version changed", retryable=True)
        self.items[ref.iid].state = "merged"
        self.items[ref.iid].merged_by_id = 2 if use_leader else 1
        self.items[ref.iid].merged_by_name = "备用账号" if use_leader else "本人"
        if self.lost_merge_response:
            raise core.AutomationError("connection reset", retryable=True)
        if self.return_merge_details:
            return replace(self.items[ref.iid])
        return None


class ExecutionTests(unittest.TestCase):
    def setUp(self):
        self.settings = dict(DEFAULTS)
        self.events = []
        sink = Events(self.events.append)
        self.console = EventConsole(sink)
        self.glab = GitLabFake()
        self.receipts = []
        self.dws = type("DwsFake", (), {"add_received": lambda _, conversation, message: self.receipts.append(message)})()
        self.stop = threading.Event()
        self.gate = PolicyGate(self.console, lambda: self.settings)
        self.gate.refresh = lambda: False
        self.engine = ApplicationEngine(self.glab, self.dws, core.Identity(1, "本人", "me"), core.Identity(2, "备用", "backup"),
                                        self.console, EventNotifier(sink, lambda: self.settings), self.gate, self.stop,
                                        settings=self.settings, events=sink)

    def process(self, *refs):
        self.engine.process(core.MessageTask("event", "message", "group", "发送人", tuple(refs)))
        return [event for event in self.events if event["type"] == "task_update"][-1]

    def notifications(self):
        return [event for event in self.events if event["type"] == "notification"]

    def mr_state(self, ref):
        state = {}
        for event in self.events:
            if event["type"] == "mr" and event["key"] == ref.key:
                state.update(event)
        return state

    def merge_405(self, ref, sha, use_leader=False):
        raise core.AutomationError("合并请求失败（HTTP 405）", "glab: Method Not Allowed (HTTP 405)", retryable=True)

    def finish_elsewhere(self, ref, **changes):
        self.glab.items[ref.iid] = replace(self.glab.items[ref.iid], state="merged",
                                         merged_by_id=20, merged_by_name="协作成员", **changes)

    def test_full_sequence_approves_and_merges_the_checked_sha(self):
        result = self.process(self.glab.add())
        self.assertEqual(self.glab.calls[:4], [
            ("details", 1), ("approvals", 1, False),
            ("approve", 1, "sha-original", False),
            ("merge", 1, "sha-original", False),
        ])
        self.assertEqual(result["status"], "completed")
        self.assertEqual(self.receipts, ["message"])
        notification = self.notifications()[-1]
        self.assertEqual(notification["title"], "代码审批处理完成")
        self.assertEqual(
            notification["message"],
            "1 个 MR 已合并 · 已添加收到\nerp/core!1 · 本人 审批并合并",
        )

    def test_notifications_use_one_line_per_mr_without_ownership_labels(self):
        self.process(self.glab.add(1), self.glab.add(2))
        notification = self.notifications()[-1]
        self.assertEqual(
            notification["message"],
            "2 个 MR 已合并 · 已添加收到\n"
            "erp/core!1 · 本人 审批并合并\n"
            "erp/core!2 · 本人 审批并合并",
        )
        self.assertNotIn("本机", notification["message"])

    def test_completion_is_visible_before_final_approver_refresh(self):
        ref = self.glab.add()
        self.glab.return_merge_details = True
        refresh_started = threading.Event()
        refresh_release = threading.Event()
        original = self.glab.approvals

        def approvals(ref, use_leader=False):
            if self.glab.items[ref.iid].state == "merged":
                refresh_started.set()
                refresh_release.wait(2)
            return original(ref, use_leader)

        with patch.object(self.glab, "approvals", side_effect=approvals):
            result = self.process(ref)
            self.assertTrue(refresh_started.wait(2))
            updates = [event for event in self.events if event["type"] == "task_update"]
            self.assertEqual(updates[-1]["status"], "completed")
            refresh_release.set()
        self.assertEqual(result["merged_count"], 1)

    def test_empty_background_refresh_keeps_known_approvers(self):
        ref = self.glab.add()
        self.glab.return_merge_details = True
        self.glab.approvers[1] = {20: "张三"}
        refresh_done = threading.Event()
        original = self.glab.approvals

        def approvals(ref, use_leader=False):
            if self.glab.items[ref.iid].state == "merged":
                refresh_done.set()
                return core.ApprovalInfo(1, 0, False, True, {30: "李四"})
            return original(ref, use_leader)

        with patch.object(self.glab, "approvals", side_effect=approvals):
            result = self.process(ref)
            self.assertTrue(refresh_done.wait(2))
            deadline = time.monotonic() + 2
            while not any(
                event.get("type") == "mr"
                and event.get("key") == ref.key
                and event.get("approvers") == ["张三", "本人", "李四"]
                for event in self.events
            ) and time.monotonic() < deadline:
                time.sleep(0.01)

        self.assertEqual(result["merged_count"], 1)
        self.assertEqual(self.mr_state(ref)["approvers"], ["张三", "本人", "李四"])
        self.assertTrue(self.mr_state(ref)["approved_by_own"])

    def test_display_only_commit_count_runs_after_merge(self):
        ref = self.glab.add()
        self.process(ref)
        merge_index = next(index for index, call in enumerate(self.glab.calls) if call[0] == "merge")
        deadline = time.monotonic() + 2
        while not any(call[0] == "commits" for call in self.glab.calls) and time.monotonic() < deadline:
            time.sleep(0.01)
        commit_index = next(index for index, call in enumerate(self.glab.calls) if call[0] == "commits")
        self.assertGreater(commit_index, merge_index)
        deadline = time.monotonic() + 2
        while "commit_count" not in self.mr_state(ref) and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(self.mr_state(ref)["commit_count"], 2)

    def test_merge_response_avoids_the_post_merge_detail_request(self):
        self.glab.return_merge_details = True
        ref = self.glab.add()
        result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        merge_index = next(index for index, call in enumerate(self.glab.calls) if call[0] == "merge")
        self.assertFalse(any(call[0] == "details" for call in self.glab.calls[merge_index + 1:]))
        self.assertEqual(self.mr_state(ref)["merged_by"], "本人")

    def test_merge_response_without_identity_reads_the_actual_merger(self):
        ref = self.glab.add()
        original_merge = self.glab.merge

        def merge_without_identity(ref, sha, use_leader=False):
            original_merge(ref, sha, use_leader)
            return replace(
                self.glab.items[ref.iid],
                merged_by_id=None,
                merged_by_name="",
            )

        with patch.object(self.glab, "merge", side_effect=merge_without_identity):
            result = self.process(ref)

        merge_index = next(index for index, call in enumerate(self.glab.calls) if call[0] == "merge")
        self.assertTrue(any(call[0] == "details" for call in self.glab.calls[merge_index + 1:]))
        self.assertEqual(result["status"], "completed")
        self.assertEqual(self.mr_state(ref)["merged_by"], "本人")
        self.assertTrue(self.mr_state(ref)["merge_owner_known"])
        self.assertTrue(self.mr_state(ref)["owned_merge"])

    def test_background_commit_count_stays_attached_to_its_original_task(self):
        self.glab.return_merge_details = True
        entered, release = threading.Event(), threading.Event()
        original = self.glab.commit_count
        def slow_commit_count(ref):
            entered.set()
            release.wait(2)
            return original(ref)
        with patch.object(self.glab, "commit_count", side_effect=slow_commit_count):
            self.process(self.glab.add())
            self.assertTrue(entered.wait(2))
            self.engine.task_id = "another-event"
            release.set()
            deadline = time.monotonic() + 2
            while not any(event.get("commit_count") == 2 for event in self.events) and time.monotonic() < deadline:
                time.sleep(0.01)
        update = next(event for event in self.events if event.get("commit_count") == 2)
        self.assertEqual(update["task_id"], "event")

    def test_approval_names_include_other_people_and_local_actor(self):
        ref = self.glab.add()
        self.glab.approvers[1] = {20: "张三"}
        self.process(ref)
        mr = self.mr_state(ref)
        self.assertEqual(mr["approvers"], ["张三", "本人"])
        self.assertTrue(mr["approved_by_own"])

    def test_mr_details_publish_the_server_link_to_the_native_ui(self):
        ref = self.glab.add()
        url = "https://git2.superboss.cc/erp/core/merge_requests/1"
        self.glab.items[1].web_url = url
        self.process(ref)
        links = [event["url"] for event in self.events if event["type"] == "mr" and "url" in event]
        self.assertTrue(links)
        self.assertEqual(set(links), {url})

    def test_conflicted_mr_has_no_writes_but_success_can_receive(self):
        self.settings["received_condition"] = "any_owned_merge"
        result = self.process(self.glab.add(), self.glab.add(2, has_conflicts=True))
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["merged_count"], 1)
        self.assertEqual(self.receipts, ["message"])
        self.assertFalse(any(c[0] in {"approve", "merge"} and c[1] == 2 for c in self.glab.calls))

    def test_own_mr_uses_fallback_and_receipt_can_exclude_it(self):
        self.settings["include_fallback_for_received"] = False
        result = self.process(self.glab.add(author_id=1, author_username="me"))
        self.assertEqual(result["status"], "completed")
        self.assertIn(("approve", 1, "sha-original", True), self.glab.calls)
        self.assertIn(("merge", 1, "sha-original", True), self.glab.calls)
        self.assertEqual(self.receipts, [])

    def test_approve_response_lost_after_gitlab_recorded_it_is_still_a_write(self):
        ref = self.glab.add()
        original = self.glab.approve

        def approve_with_lost_response(ref, sha, use_leader=False):
            original(ref, sha, use_leader)
            raise core.AutomationError("approval response lost", retryable=True)

        with patch.object(self.glab, "approve", side_effect=approve_with_lost_response):
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["merged_count"], 1)
        self.assertIn(("merge", 1, "sha-original", False), self.glab.calls)
        self.assertTrue(self.mr_state(ref)["approved_by_own"])

    def test_already_merged_by_other_person_has_no_writes_or_receipt(self):
        ref = self.glab.add(state="merged", merged_by_id=20, merged_by_name="同事")
        self.glab.approvers[1] = {20: "张三"}
        result = self.process(ref)
        self.assertFalse(any(c[0] in {"approve", "merge"} for c in self.glab.calls))
        self.assertEqual(self.receipts, [])
        self.assertEqual(result["merged_count"], 1)
        mr = self.mr_state(ref)
        self.assertEqual(mr["merged_by"], "同事")
        self.assertEqual(mr["approvers"], ["张三"])
        self.assertFalse(mr["approved_by_own"])
        self.assertTrue(mr["approvals_known"])
        self.assertEqual(mr["status"], "completed")

    def test_merge_405_confirmed_merged_by_other_person_completes_without_receipt(self):
        ref = self.glab.add()
        def conflict(ref, sha, use_leader=False):
            self.finish_elsewhere(ref)
            self.merge_405(ref, sha, use_leader)
        with patch.object(self.glab, "merge", side_effect=conflict) as merge:
            result = self.process(ref)
        self.assertEqual(merge.call_count, 1)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["merged_count"], 1)
        self.assertIn("已合并 1 个", result["summary"])
        self.assertEqual(result["error"], "")
        mr = self.mr_state(ref)
        self.assertEqual((mr["status"], mr["merged_by"], mr["error"]), ("completed", "协作成员", ""))
        self.assertEqual(mr["actor"], "本人")
        self.assertEqual(mr["approvers"], ["本人"])
        self.assertTrue(mr["approved_by_own"])
        self.assertFalse(mr["owned_merge"])
        self.assertEqual(result["owned_merge_count"], 0)
        self.assertEqual(result["other_merge_count"], 1)
        self.assertNotIn("本机", result["summary"])
        self.assertIn("审批人 本人", result["mr_summaries"][0])
        self.assertIn("合并人 协作成员", result["mr_summaries"][0])
        self.assertEqual(self.receipts, [])
        notification = self.notifications()[-1]
        self.assertEqual(notification["message"],
                         "1 个 MR 已合并\nerp/core!1 · 本人 审批 · 协作成员 合并")

    def test_task_update_explains_each_mr_with_actual_people(self):
        ref = self.glab.add(state="merged", merged_by_id=20, merged_by_name="同事")
        self.glab.approvers[1] = {20: "张三", 1: "本人"}
        result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(
            result["mr_summaries"],
            ["erp/core!1：审批人 张三、本人 · 合并人 同事"],
        )

    def test_direct_client_prefetches_approval_state_while_details_are_loaded(self):
        ref = self.glab.add()
        self.glab.supports_parallel_approval_prefetch = True
        approval_started = threading.Event()
        details_released = threading.Event()
        original_approvals = self.glab.approvals
        original_details = self.glab.details

        def approvals(ref, use_leader=False):
            approval_started.set()
            details_released.wait(2)
            return original_approvals(ref, use_leader)

        def details(ref):
            self.assertTrue(approval_started.wait(2))
            details_released.set()
            return original_details(ref)

        with patch.object(self.glab, "approvals", side_effect=approvals), \
                patch.object(self.glab, "details", side_effect=details):
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")

    def test_details_are_visible_before_a_slow_approval_lookup_finishes(self):
        ref = self.glab.add()
        approval_started = threading.Event()
        approval_release = threading.Event()
        original_approvals = self.glab.approvals

        def slow_approvals(ref, use_leader=False):
            approval_started.set()
            approval_release.wait(2)
            return original_approvals(ref, use_leader)

        with patch.object(self.glab, "approvals", side_effect=slow_approvals):
            worker = threading.Thread(target=self.process, args=(ref,))
            worker.start()
            self.assertTrue(approval_started.wait(2))
            details = [
                event for event in self.events
                if event["type"] == "mr" and event.get("title") == "测试修改"
            ]
            self.assertTrue(details)
            self.assertFalse(
                any(
                    event["type"] == "task_update" and event.get("status") == "completed"
                    for event in self.events
                )
            )
            approval_release.set()
            worker.join(2)
        self.assertFalse(worker.is_alive())

    def test_preflight_publishes_the_actual_local_actor_before_approval(self):
        ref = self.glab.add()
        self.process(ref)
        actor_events = [
            event for event in self.events
            if event["type"] == "mr" and event.get("key") == ref.key and event.get("actor")
        ]
        self.assertTrue(actor_events)
        self.assertEqual(actor_events[-1]["actor"], "本人")

    def test_task_completion_is_visible_before_the_dingtalk_receipt_finishes(self):
        ref = self.glab.add()
        receipt_started = threading.Event()
        receipt_released = threading.Event()
        original_receipt = self.dws.add_received

        def slow_receipt(conversation, message):
            receipt_started.set()
            receipt_released.wait(2)
            return original_receipt(conversation, message)

        with patch.object(self.dws, "add_received", side_effect=slow_receipt):
            worker = threading.Thread(target=self.engine.process,
                                      args=(core.MessageTask("event", "message", "group", "发送人", (ref,)),))
            worker.start()
            self.assertTrue(receipt_started.wait(2))
            updates = [event for event in self.events if event["type"] == "task_update"]
            self.assertTrue(updates)
            self.assertEqual(updates[-1]["status"], "completed")
            self.assertFalse(updates[-1]["received"])
            receipt_released.set()
            worker.join(2)
        self.assertFalse(worker.is_alive())
        self.assertEqual(self.receipts, ["message"])

    def test_default_receipt_accepts_own_merge_plus_confirmed_other_merge(self):
        first, second = self.glab.add(), self.glab.add(2)
        original = self.glab.merge
        def conflict(ref, sha, use_leader=False):
            if ref == first:
                return original(ref, sha, use_leader)
            self.finish_elsewhere(ref)
            self.merge_405(ref, sha, use_leader)
        with patch.object(self.glab, "merge", side_effect=conflict):
            result = self.process(first, second)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["merged_count"], 2)
        self.assertTrue(self.mr_state(first)["owned_merge"])
        self.assertFalse(self.mr_state(second)["owned_merge"])
        self.assertEqual(self.receipts, ["message"])

    def test_merge_405_with_open_mr_does_not_invent_success(self):
        ref = self.glab.add()
        self.settings["merge_timeout_seconds"] = 0
        self.settings["max_attempts"] = 1
        with patch.object(self.glab, "merge", side_effect=self.merge_405) as merge:
            result = self.process(ref)
        self.assertEqual(merge.call_count, 1)
        self.assertEqual(result["merged_count"], 0)
        self.assertEqual(self.mr_state(ref)["status"], "failed")
        self.assertIn("405", result["error"])
        self.assertIn("仍显示未合并", result["error"])
        self.assertEqual(self.receipts, [])

    def test_timed_out_merge_with_locked_state_waits_for_the_server_result(self):
        ref = self.glab.add()
        self.settings["merge_timeout_seconds"] = 5
        self.settings["merge_poll_seconds"] = 0.01
        polls = {"count": 0}
        original_details = self.glab.details

        def timed_out_merge(ref, sha, use_leader=False):
            self.glab.calls.append(("merge", ref.iid, sha, use_leader))
            self.glab.items[ref.iid] = replace(self.glab.items[ref.iid], state="locked")
            raise core.AutomationError(
                f"合并 {ref.key}失败：请求超时",
                "socket timed out",
                retryable=True,
            )

        def details(ref):
            current = original_details(ref)
            if current.state == "locked":
                polls["count"] += 1
                if polls["count"] >= 2:
                    current = replace(
                        current,
                        state="merged",
                        merged_by_id=1,
                        merged_by_name="本人",
                    )
                    self.glab.items[ref.iid] = current
            return current

        with patch.object(self.glab, "details", side_effect=details), \
                patch.object(self.glab, "merge", side_effect=timed_out_merge) as merge:
            result = self.process(ref)
        self.assertEqual(merge.call_count, 1)
        self.assertEqual(polls["count"], 2)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["merged_count"], 1)
        self.assertEqual(result["error"], "")
        mr = self.mr_state(ref)
        self.assertEqual((mr["status"], mr["merged_by"], mr["error"]),
                         ("completed", "本人", ""))
        self.assertTrue(mr["owned_merge"])
        self.assertEqual(self.receipts, ["message"])

    def test_preflight_locked_mr_is_treated_as_an_in_flight_merge(self):
        ref = self.glab.add(state="locked")
        self.settings["merge_timeout_seconds"] = 5
        self.settings["merge_poll_seconds"] = 0.01
        original_details = self.glab.details
        locked_reads = {"count": 0}

        def details(ref):
            current = original_details(ref)
            if current.state == "locked":
                locked_reads["count"] += 1
                if locked_reads["count"] >= 2:
                    current = replace(
                        current,
                        state="merged",
                        merged_by_id=20,
                        merged_by_name="协作成员",
                    )
                    self.glab.items[ref.iid] = current
            return current

        with patch.object(self.glab, "details", side_effect=details):
            result = self.process(ref)
        self.assertEqual(locked_reads["count"], 2)
        self.assertFalse(any(call[0] in {"approve", "merge"} for call in self.glab.calls))
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["merged_count"], 1)
        mr = self.mr_state(ref)
        self.assertEqual((mr["status"], mr["merged_by"]), ("completed", "协作成员"))
        self.assertFalse(mr["owned_merge"])
        self.assertEqual(self.receipts, [])

    def test_merge_405_with_closed_mr_reports_closed_not_merged(self):
        ref = self.glab.add()
        def conflict(ref, sha, use_leader=False):
            self.glab.items[ref.iid].state = "closed"
            self.merge_405(ref, sha, use_leader)
        with patch.object(self.glab, "merge", side_effect=conflict) as merge:
            result = self.process(ref)
        self.assertEqual(merge.call_count, 1)
        self.assertIn("已关闭，未合并", result["error"])
        self.assertEqual(result["merged_count"], 0)
        self.assertEqual(self.receipts, [])

    def test_failed_verification_keeps_original_merge_405(self):
        ref = self.glab.add()
        original_details = self.glab.details
        failed = False
        def conflict(ref, sha, use_leader=False):
            nonlocal failed
            failed = True
            self.merge_405(ref, sha, use_leader)
        def details(ref):
            if failed:
                raise core.AutomationError("查询失败（HTTP 503）", "glab: Service Unavailable (HTTP 503)")
            return original_details(ref)
        self.settings["max_attempts"] = 3
        self.settings["retry_delays"] = [0]
        with patch.object(self.glab, "details", side_effect=details), \
             patch.object(self.glab, "merge", side_effect=conflict) as merge:
            result = self.process(ref)
        self.assertEqual(merge.call_count, 1)
        self.assertIn("405", result["error"])
        self.assertIn("503", result["error"])
        self.assertIn("无法确认 MR 最终状态", result["error"])
        self.assertEqual(result["error"].count("无法确认 MR 最终状态"), 1)
        self.assertEqual(result["merged_count"], 0)
        self.assertEqual(self.mr_state(ref)["status"], "failed")
        self.assertEqual(self.receipts, [])

    def test_retry_rechecks_server_before_another_merge_write(self):
        ref = self.glab.add()
        def during_backoff(_delay):
            self.finish_elsewhere(ref)
            return False
        self.settings["merge_timeout_seconds"] = 0
        self.settings["max_attempts"] = 2
        self.settings["retry_delays"] = [0]
        with patch.object(self.stop, "wait", side_effect=during_backoff), \
             patch.object(self.glab, "merge", side_effect=self.merge_405) as merge:
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(merge.call_count, 1)
        self.assertEqual(self.mr_state(ref)["merged_by"], "协作成员")
        self.assertEqual(self.receipts, [])

    def test_final_verification_recovers_merge_after_last_poll(self):
        ref = self.glab.add()
        def after_poll(_plan, _initial=None):
            self.finish_elsewhere(ref)
            raise core.AutomationError("轮询未确认合并", retryable=True)
        self.settings["merge_timeout_seconds"] = 0
        self.settings["max_attempts"] = 1
        with patch.object(self.engine, "_wait_until_merged", side_effect=after_poll), \
             patch.object(self.glab, "merge", side_effect=self.merge_405) as merge:
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(merge.call_count, 1)
        self.assertEqual(self.mr_state(ref)["merged_by"], "协作成员")
        self.assertEqual(self.mr_state(ref)["error"], "")
        self.assertEqual(self.receipts, [])

    def test_approval_405_is_also_reconciled_with_actual_merge_state(self):
        ref = self.glab.add()
        def conflict(ref, sha, use_leader=False):
            self.finish_elsewhere(ref)
            raise core.AutomationError("审批失败（HTTP 405）")
        with patch.object(self.glab, "approve", side_effect=conflict):
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["approved_count"], 0)
        self.assertEqual(result["merged_count"], 1)
        self.assertEqual(self.mr_state(ref)["merged_by"], "协作成员")
        self.assertFalse(any(call[0] == "merge" for call in self.glab.calls))
        self.assertEqual(self.receipts, [])

    def test_merged_without_identity_completes_without_claiming_ownership(self):
        ref = self.glab.add()
        def conflict(ref, sha, use_leader=False):
            self.glab.items[ref.iid].state = "merged"
            self.merge_405(ref, sha, use_leader)
        with patch.object(self.glab, "merge", side_effect=conflict):
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(self.mr_state(ref)["merged_by"], "")
        self.assertFalse(self.mr_state(ref)["owned_merge"])
        self.assertEqual(result["unknown_merge_count"], 1)
        self.assertEqual(result["other_merge_count"], 0)
        self.assertEqual(self.receipts, [])

    def test_merge_during_approval_is_reconciled_from_the_rejected_write(self):
        ref = self.glab.add()
        approve = self.glab.approve
        def finish(ref, sha, use_leader=False):
            approve(ref, sha, use_leader)
            self.finish_elsewhere(ref)
        with patch.object(self.glab, "approve", side_effect=finish):
            result = self.process(ref)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(len([call for call in self.glab.calls if call[0] == "merge"]), 1)
        self.assertEqual(self.mr_state(ref)["merged_by"], "协作成员")
        self.assertEqual(self.receipts, [])

    def test_lost_success_response_is_verified_without_second_merge(self):
        self.glab.lost_merge_response = True
        result = self.process(self.glab.add())
        self.assertEqual(result["status"], "completed")
        self.assertEqual(len([c for c in self.glab.calls if c[0] == "merge"]), 1)

    def test_changed_head_stops_without_retrying_a_different_version(self):
        self.glab.changed_sha = True
        result = self.process(self.glab.add())
        self.assertIn("代码版本已经变化", result["error"])
        self.assertEqual(len([c for c in self.glab.calls if c[0] == "merge"]), 1)
        self.assertEqual(self.receipts, [])

    def test_parallel_mrs_obey_configured_limit(self):
        self.settings["max_concurrent_mrs"] = 2
        self.glab.preflight_barrier = threading.Barrier(2)
        active = []
        self.engine.progress = lambda: active.append(self.engine.active_mrs)
        self.process(*(self.glab.add(n) for n in range(1, 5)))
        self.assertEqual(max(active), 2)
        self.assertEqual(self.engine.active_mrs, 0)

    def test_parallel_task_publishes_completed_mr_before_slow_sibling(self):
        first, second = self.glab.add(1), self.glab.add(2)
        self.settings["max_concurrent_mrs"] = 2
        progress_seen = threading.Event()
        original_details = self.glab.details
        original_progress = self.engine._publish_progress

        def details(ref):
            if ref == second:
                self.assertTrue(progress_seen.wait(2))
            return original_details(ref)

        def progress(*args):
            original_progress(*args)
            progress_seen.set()

        with patch.object(self.glab, "details", side_effect=details), \
                patch.object(self.engine, "_publish_progress", side_effect=progress):
            result = self.process(first, second)

        updates = [event for event in self.events
                   if event["type"] == "task_update" and event.get("status") == "running"]
        self.assertTrue(updates)
        self.assertTrue(any("erp/core!1" in rows[0] for rows in
                            (event.get("mr_summaries", []) for event in updates) if rows))
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["merged_count"], 2)

    def test_stopped_task_does_not_start_gitlab_calls(self):
        ref = self.glab.add()
        self.stop.set()
        result = self.process(ref)
        self.assertEqual(self.glab.calls, [])
        self.assertEqual(self.receipts, [])
        self.assertEqual(result["status"], "stopped")
        self.assertIn("1 个未完成", result["summary"])
        self.assertEqual(self.mr_state(ref)["status"], "stopped")

    def test_stopped_parallel_task_marks_unstarted_mrs_and_skips_stale_progress(self):
        first, second = self.glab.add(1), self.glab.add(2)
        self.stop.set()
        result = self.process(first, second)
        self.assertEqual(result["status"], "stopped")
        self.assertEqual(self.glab.calls, [])
        self.assertEqual(self.mr_state(first)["status"], "stopped")
        self.assertEqual(self.mr_state(second)["status"], "stopped")
        self.assertFalse(
            any(
                event["type"] == "task_update" and event.get("status") == "running"
                for event in self.events
            )
        )

    def test_unexpected_mr_failure_does_not_abort_other_mrs(self):
        failed = self.glab.add(1)
        completed = self.glab.add(2)
        self.glab.details_errors.add(1)
        result = self.process(failed, completed)
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["merged_count"], 1)
        self.assertIn("preflight exploded", result["error"])
        self.assertEqual(self.mr_state(failed)["status"], "failed")
        self.assertEqual(self.mr_state(failed)["stage"], "preflight")
        self.assertEqual(self.mr_state(completed)["status"], "completed")
        self.assertFalse(any(call[1] == 1 and call[0] in {"approve", "merge"} for call in self.glab.calls))

    def test_approval_failure_publishes_approval_stage(self):
        ref = self.glab.add()
        self.glab.approve_errors.add(1)
        result = self.process(ref)
        self.assertEqual(result["status"], "failed")
        self.assertEqual(self.mr_state(ref)["status"], "failed")
        self.assertEqual(self.mr_state(ref)["stage"], "approval")
        self.assertFalse(any(call[0] == "merge" for call in self.glab.calls))

    def test_merge_failure_publishes_merge_stage(self):
        ref = self.glab.add()
        self.glab.merge_errors.add(1)
        result = self.process(ref)
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["approved_count"], 1)
        self.assertEqual(self.mr_state(ref)["status"], "failed")
        self.assertEqual(self.mr_state(ref)["stage"], "merge")
        self.assertTrue(any(call[0] == "approve" for call in self.glab.calls))

    def test_dingtalk_retry_rechecks_pause_before_each_write(self):
        dws = AppDws("/unused/dws", self.console, self.settings)
        dws.stop_event = self.stop
        dws.gate = Mock()
        dws.gate.wait_until_unlocked.side_effect = [True, False]
        dws.retry_delays = (0,)
        with patch.object(core, "run_command", side_effect=core.AutomationError("network", retryable=True)) as command:
            with self.assertRaises(core.ProcessingStopped): dws.mark_read("group", "message")
            self.assertEqual(command.call_count, 1)
            self.assertEqual(dws.gate.wait_until_unlocked.call_count, 2)


class GlabCommandTests(unittest.TestCase):
    def setUp(self):
        self.client = core.GlabClient("glab", Mock(), "git2.superboss.cc")
        self.ref = core.parse_mr_url(
            "https://git2.superboss.cc/erp/core/-/merge_requests/7"
        )

    def test_approve_uses_the_gitlab_approval_api_directly(self):
        completed = subprocess.CompletedProcess([], 0, "{}", "")
        with patch.object(core, "run_command", return_value=completed) as command:
            self.client.approve(self.ref, "sha-checked", False)
        args = command.call_args.args[0]
        self.assertIn("api", args)
        self.assertTrue(any(part.endswith("/merge_requests/7/approve") for part in args))
        self.assertIn("POST", args)
        self.assertIn("sha=sha-checked", args)
        self.assertNotIn("mr", args)

    def test_merge_response_can_confirm_the_final_merger_without_a_second_read(self):
        payload = {
            "state": "merged",
            "sha": "sha-checked",
            "title": "测试修改",
            "author": {"id": 20, "name": "作者", "username": "author"},
            "merge_user": {"id": 30, "name": "王五", "username": "wangwu"},
            "source_branch": "feature/a",
            "target_branch": "main",
            "changes_count": "2",
            "web_url": "https://git2.superboss.cc/erp/core/merge_requests/7",
        }
        completed = subprocess.CompletedProcess([], 0, json.dumps(payload), "")
        with patch.object(core, "run_command", return_value=completed):
            details = self.client.merge(self.ref, "sha-checked", False)
        self.assertIsNotNone(details)
        assert details is not None
        self.assertEqual(details.state, "merged")
        self.assertEqual((details.merged_by_id, details.merged_by_name), (30, "王五"))


if __name__ == "__main__": unittest.main()
