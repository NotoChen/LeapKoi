"""Regression tests for security, concurrency, lifecycle, persistence, and edge-case fixes."""
from __future__ import annotations

import json
from pathlib import Path
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Engine"))
import configuration
from configuration import DEFAULTS, validate
from gitlab_http import GitLabHTTPClient, _DnsResolver
from lifecycle import MAX_STARTUP_RETRY_DELAY_SECONDS, startup_decision
import listener_core as core
from persistence import StateStore
from protocol import EventConsole, EventNotifier, Events
from runtime import ApplicationRuntime, PolicyGate
import worker as worker_module


class ErrorAndRedactionTests(unittest.TestCase):
    def test_json_quoted_secrets_are_redacted_in_logs_and_details(self):
        raw = '{"access_token": "secret-abc", "private-token": "glpat-xyz", "gitlab_token": "tok-1"}'
        cleaned = core.redact_sensitive_text(raw)
        for secret in ("secret-abc", "glpat-xyz", "tok-1"):
            self.assertNotIn(secret, cleaned)
        self.assertIn("[已隐藏敏感信息]", cleaned)

        emitted = []
        console = EventConsole(Events(emitted.append), debug=True)
        console.debug(f"response: {raw}")
        self.assertEqual(len(emitted), 1)
        self.assertNotIn("secret-abc", emitted[0]["message"])

    def test_status_classification_avoids_mr_iid_false_positives_and_prioritizes_specific_errors(self):
        reason, retryable = core.classify_command_error("处理 erp/core!401 失败：未知原因")
        self.assertEqual(reason, "命令返回失败")
        self.assertFalse(retryable)

        reason, retryable = core.classify_command_error("处理 erp/core!500 失败：未知原因")
        self.assertEqual(reason, "命令返回失败")
        self.assertFalse(retryable)

        reason, retryable = core.classify_command_error("HTTP 422 Unprocessable Entity: cannot be merged due to conflict")
        self.assertEqual(reason, "合并请求存在冲突或当前不可合并")
        self.assertFalse(retryable)

        reason, _ = core.classify_command_error("HTTP 400 Bad Request: SHA does not match HEAD")
        self.assertEqual(reason, "代码版本已经变化")

        self.assertTrue(core.known_terminal_command_error("HTTP 405 Method Not Allowed"))
        self.assertTrue(core.known_terminal_command_error("HTTP 409 Conflict"))


class MRLinkHardeningTests(unittest.TestCase):
    def test_cjk_suffix_malformed_ipv6_dot_segments_and_unicode_digits(self):
        refs = core.extract_mr_refs("麻烦看下 https://git2.superboss.cc/erp/core/-/merge_requests/42谢谢")
        self.assertEqual([r.key for r in refs], ["erp/core!42"])

        with self.assertRaises(core.AutomationError):
            core.parse_mr_url("https://[bad")
        with self.assertRaises(core.AutomationError):
            core.parse_mr_url("https://git2.superboss.cc/erp/../merge_requests/42")
        with self.assertRaises(core.AutomationError):
            core.parse_mr_url("https://git2.superboss.cc/erp/core/-/merge_requests/²")

        # Non-MR listing paths and unrelated short hosts must not fail valid MR messages.
        refs = core.extract_mr_refs(
            "看下 https://git/docs 与 https://git2.superboss.cc/erp/core/-/merge_requests/new "
            "合并 https://git2.superboss.cc/erp/core/-/merge_requests/99"
        )
        self.assertEqual([r.key for r in refs], ["erp/core!99"])

    def test_web_url_validation_rejects_untrusted_schemes_and_hosts(self):
        fallback = "https://git2.superboss.cc/erp/core/-/merge_requests/1"
        self.assertEqual(core.validate_gitlab_web_url("javascript:alert(1)", "git2.superboss.cc", fallback), fallback)
        self.assertEqual(core.validate_gitlab_web_url("http://git2.superboss.cc/erp/core/merge_requests/1", "git2.superboss.cc", fallback), fallback)
        self.assertEqual(core.validate_gitlab_web_url("https://evil.example/erp/core/merge_requests/1", "git2.superboss.cc", fallback), fallback)
        valid = "https://git2.superboss.cc/erp/core/merge_requests/1"
        self.assertEqual(core.validate_gitlab_web_url(valid, "git2.superboss.cc", fallback), valid)


class GitLabHTTPPoolAndTokenTests(unittest.TestCase):
    def test_missing_glab_config_token_is_negative_cached_and_disables_prefetch(self):
        client = GitLabHTTPClient("glab", Mock(), "git2.superboss.cc", primary_token="", allow_env_tokens=False)
        self.addCleanup(client.close)
        completed = subprocess.CompletedProcess([], 1, "", "keychain")
        with patch("gitlab_http.subprocess.run", return_value=completed) as token_cmd, \
             patch.object(core.GlabClient, "api", return_value={"ok": True}) as fallback:
            self.assertEqual(client.api("user", "第一次"), {"ok": True})
            self.assertEqual(client.api("user", "第二次"), {"ok": True})
        self.assertEqual(token_cmd.call_count, 1)
        self.assertEqual(fallback.call_count, 2)
        self.assertFalse(client.supports_parallel_approval_prefetch)

    def test_dns_resolver_deduplicates_in_flight_and_closes_thread(self):
        resolver = _DnsResolver()
        resolved = [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("203.0.113.10", 443))]
        started = threading.Event()
        release = threading.Event()
        calls = {"count": 0}

        def slow_lookup(*_args, **_kwargs):
            calls["count"] += 1
            started.set()
            release.wait(2)
            return resolved

        results = []
        with patch("gitlab_http.socket.getaddrinfo", side_effect=slow_lookup):
            t1 = threading.Thread(target=lambda: results.append(resolver.resolve("git2.superboss.cc", 443, 2)))
            t2 = threading.Thread(target=lambda: results.append(resolver.resolve("git2.superboss.cc", 443, 2)))
            t1.start()
            self.assertTrue(started.wait(1))
            t2.start()
            time.sleep(0.05)
            release.set()
            t1.join(2)
            t2.join(2)
        self.assertEqual(calls["count"], 1)
        self.assertEqual(len(results), 2)
        thread = resolver._thread
        resolver.close()
        if thread is not None:
            thread.join(2)
            self.assertFalse(thread.is_alive())


class RuntimeAndPersistenceTests(unittest.TestCase):
    def test_worker_discard_does_not_double_release_concurrent_mr_reservation(self):
        settings = dict(DEFAULTS, max_queue_age_seconds=1)
        events = Events(lambda _: None)
        console = EventConsole(events)
        gate = PolicyGate(console, lambda: settings)
        gate.refresh = lambda: False
        dws = Mock()
        engine = Mock(active_mrs=0, configured_leader=None)
        group = core.GroupCandidate("审批", "group", 2)
        contact = core.ContactCandidate("成员", "u", "sender", "", "", "")
        runtime = ApplicationRuntime(dws, engine, console, EventNotifier(events, lambda: settings),
                                     {"sender": contact}, group, group, "git2.superboss.cc", gate, threading.Event(),
                                     events=events, settings=lambda: settings)
        self.addCleanup(runtime.avatars.close)
        ref = core.parse_mr_url("https://git2.superboss.cc/erp/core/-/merge_requests/77")
        task = core.MessageTask("evt-old", "m1", "group", "成员", (ref,))
        self.assertTrue(runtime._reserve((ref,)))
        runtime.enqueued["evt-old"] = (time.monotonic() - 10, time.time() - 10)
        runtime.tasks.put(task)
        runtime.tasks.put(None)

        releases = {"count": 0}
        orig_release = runtime._release

        def tracked_release(refs):
            releases["count"] += 1
            orig_release(refs)

        with patch.object(runtime, "_release", side_effect=tracked_release):
            runtime._worker()
        self.assertEqual(releases["count"], 1)

    def test_clear_queue_preserves_shutdown_sentinel(self):
        settings = dict(DEFAULTS)
        events = Events(lambda _: None)
        console = EventConsole(events)
        gate = PolicyGate(console, lambda: settings)
        group = core.GroupCandidate("审批", "group", 2)
        runtime = ApplicationRuntime(Mock(), Mock(active_mrs=0), console, EventNotifier(events, lambda: settings),
                                     {}, group, group, "git2.superboss.cc", gate, threading.Event(),
                                     events=events, settings=lambda: settings)
        self.addCleanup(runtime.avatars.close)
        runtime.tasks.put(None)
        self.assertEqual(runtime.clear_queue(), 0)
        self.assertIsNone(runtime.tasks.get_nowait())
        runtime.tasks.task_done()

    def test_wall_clock_sleep_counts_toward_queue_age(self):
        settings = dict(DEFAULTS, max_queue_age_seconds=30)
        events = Events(lambda _: None)
        console = EventConsole(events)
        gate = PolicyGate(console, lambda: settings)
        group = core.GroupCandidate("审批", "group", 2)
        runtime = ApplicationRuntime(Mock(), Mock(active_mrs=0), console, EventNotifier(events, lambda: settings),
                                     {}, group, group, "git2.superboss.cc", gate, threading.Event(),
                                     events=events, settings=lambda: settings)
        self.addCleanup(runtime.avatars.close)
        # Monotonic barely moved (paused during macOS sleep), but wall clock moved 120s.
        runtime.enqueued["evt-sleep"] = (time.monotonic() - 1, time.time() - 120)
        self.assertGreaterEqual(runtime._task_age_seconds("evt-sleep"), 100)

    def test_state_store_persists_tasks_and_recent_keys_across_restarts(self):
        with tempfile.TemporaryDirectory() as folder:
            db = Path(folder) / "history.sqlite"
            store = StateStore(db)
            store.record_recent_key("evt-1")
            store.upsert_task({
                "id": "evt-1",
                "sender": "测试",
                "received_at": time.time(),
                "status": "running",
                "summary": "正在处理",
                "mrs": [{"key": "erp/core!1", "url": "https://git2.superboss.cc/erp/core/-/merge_requests/1", "status": "waiting"}],
            })
            store.update_mr("evt-1", "erp/core!1", {"status": "failed", "error": "合并冲突"})
            store.close()

            reopened = StateStore(db)
            self.addCleanup(reopened.close)
            self.assertIn("evt-1", reopened.load_recent_keys())
            loaded = reopened.load_tasks()
            self.assertEqual(len(loaded), 1)
            # In-flight task from prior crash is transitioned to stopped on reload.
            self.assertEqual(loaded[0]["status"], "stopped")
            self.assertEqual(loaded[0]["mrs"][0]["status"], "failed")

    def test_lifecycle_caps_unbounded_and_non_finite_delays(self):
        inf_decision = startup_decision(['{"retryable": true, "retry_after_seconds": "inf"}'], 1)
        self.assertLessEqual(inf_decision.wait_seconds, MAX_STARTUP_RETRY_DELAY_SECONDS)
        huge_decision = startup_decision(['{"retryable": true, "retry_after_seconds": 999999}'], 1)
        self.assertEqual(huge_decision.wait_seconds, MAX_STARTUP_RETRY_DELAY_SECONDS)

    def test_configuration_rejects_float_delays_and_newline_tokens(self):
        with self.assertRaises(ValueError):
            validate(dict(DEFAULTS, retry_delays=[1.5]))
        with self.assertRaises(ValueError):
            validate(dict(DEFAULTS, gitlab_token="tok\nX-Injected: 1"))
        with self.assertRaises(ValueError):
            validate(dict(DEFAULTS, fallback_token="中文token"))

    def test_controller_rejects_unknown_commands_cleanly(self):
        emitted = []
        controller = worker_module.Controller(Events(emitted.append))
        controller.dispatch({"command": "nonexistent_cmd", "request_id": "req-99"})
        self.assertTrue(any(
            e.get("type") == "error" and e.get("operation_rejected") is True and e.get("request_id") == "req-99"
            for e in emitted
        ))


if __name__ == "__main__":
    unittest.main()
