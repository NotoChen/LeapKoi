"""Lightweight local SQLite persistence for task history and deduplication."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import threading
import time
from typing import Any, Mapping

RECENT_KEY_TTL_SECONDS = 48 * 60 * 60
DEFAULT_HISTORY_LIMIT = 300


class StateStore:
    """Persist recent tasks and processed event keys across worker restarts.

    Storage failures are isolated so a read-only disk or sandboxed test
    directory never interrupts approval processing.
    """

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._conn: sqlite3.Connection | None = None
        self._tasks: dict[str, dict[str, Any]] = {}
        self._open()

    def _open(self) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            try:
                os.chmod(self.path.parent, 0o700)
            except OSError:
                pass
            conn = sqlite3.connect(str(self.path), check_same_thread=False, timeout=5.0)
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA synchronous=NORMAL")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS tasks (
                    id TEXT PRIMARY KEY,
                    received_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    payload_json TEXT NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS recent_keys (
                    event_key TEXT PRIMARY KEY,
                    recorded_at REAL NOT NULL
                )
                """
            )
            conn.commit()
            try:
                os.chmod(self.path, 0o600)
            except OSError:
                pass
            self._conn = conn
        except (OSError, sqlite3.Error):
            self._conn = None

    def load_tasks(self, limit: int = DEFAULT_HISTORY_LIMIT) -> list[dict[str, Any]]:
        with self._lock:
            if self._conn is None:
                return []
            try:
                rows = self._conn.execute(
                    "SELECT id, payload_json FROM tasks ORDER BY received_at DESC LIMIT ?",
                    (max(1, int(limit)),),
                ).fetchall()
            except sqlite3.Error:
                return []
            tasks: list[dict[str, Any]] = []
            for task_id, raw in rows:
                try:
                    payload = json.loads(raw)
                except ValueError:
                    continue
                if isinstance(payload, dict):
                    # Tasks still marked running/queued from a crashed worker
                    # cannot still be executing after a fresh launch.
                    if payload.get("status") in {"queued", "running"}:
                        payload["status"] = "stopped"
                        payload["summary"] = "上次运行中断，可重试继续处理"
                    self._tasks[str(task_id)] = payload
                    tasks.append(payload)
            return tasks

    def load_recent_keys(self, max_age_seconds: float = RECENT_KEY_TTL_SECONDS) -> list[str]:
        cutoff = time.time() - max_age_seconds
        with self._lock:
            if self._conn is None:
                return []
            try:
                self._conn.execute("DELETE FROM recent_keys WHERE recorded_at < ?", (cutoff,))
                self._conn.commit()
                rows = self._conn.execute(
                    "SELECT event_key FROM recent_keys ORDER BY recorded_at ASC"
                ).fetchall()
                return [str(row[0]) for row in rows if row and row[0]]
            except sqlite3.Error:
                return []

    def record_recent_key(self, event_key: str) -> None:
        if not event_key:
            return
        with self._lock:
            if self._conn is None:
                return
            try:
                self._conn.execute(
                    "INSERT OR REPLACE INTO recent_keys (event_key, recorded_at) VALUES (?, ?)",
                    (event_key, time.time()),
                )
                self._conn.commit()
            except sqlite3.Error:
                pass

    def forget_recent_key(self, event_key: str) -> None:
        if not event_key:
            return
        with self._lock:
            if self._conn is None:
                return
            try:
                self._conn.execute("DELETE FROM recent_keys WHERE event_key = ?", (event_key,))
                self._conn.commit()
            except sqlite3.Error:
                pass

    def upsert_task(self, task: Mapping[str, Any], *, limit: int = DEFAULT_HISTORY_LIMIT) -> None:
        task_id = str(task.get("id") or "").strip()
        if not task_id:
            return
        now = time.time()
        with self._lock:
            snapshot = dict(task)
            if "mrs" in snapshot and isinstance(snapshot["mrs"], list):
                snapshot["mrs"] = [dict(item) if isinstance(item, Mapping) else item for item in snapshot["mrs"]]
            self._tasks[task_id] = snapshot
            self._write_task_locked(task_id, snapshot, now, limit)

    def update_task(self, task_id: str, fields: Mapping[str, Any], *, limit: int = DEFAULT_HISTORY_LIMIT) -> None:
        if not task_id:
            return
        now = time.time()
        with self._lock:
            current = self._tasks.get(task_id)
            if current is None:
                return
            for key, value in fields.items():
                if key in {"type", "timestamp", "id"}:
                    continue
                current[key] = value
            self._write_task_locked(task_id, current, now, limit)

    def update_mr(self, task_id: str, mr_key: str, fields: Mapping[str, Any], *, limit: int = DEFAULT_HISTORY_LIMIT) -> None:
        if not task_id or not mr_key:
            return
        now = time.time()
        with self._lock:
            current = self._tasks.get(task_id)
            if current is None:
                return
            mrs = current.setdefault("mrs", [])
            if not isinstance(mrs, list):
                return
            target = None
            for item in mrs:
                if isinstance(item, dict) and item.get("key") == mr_key:
                    target = item
                    break
            if target is None:
                target = {"key": mr_key, "url": str(fields.get("url") or ""), "title": "", "status": "waiting"}
                mrs.append(target)
            for key, value in fields.items():
                if key in {"type", "timestamp", "task_id", "key"}:
                    continue
                target[key] = value
            self._write_task_locked(task_id, current, now, limit)

    def get_task(self, task_id: str) -> dict[str, Any] | None:
        with self._lock:
            task = self._tasks.get(task_id)
            if task is not None:
                return json.loads(json.dumps(task))
            if self._conn is None:
                return None
            try:
                row = self._conn.execute(
                    "SELECT payload_json FROM tasks WHERE id = ?",
                    (task_id,),
                ).fetchone()
            except sqlite3.Error:
                return None
            if not row:
                return None
            try:
                parsed = json.loads(row[0])
                if isinstance(parsed, dict):
                    self._tasks[task_id] = parsed
                    return json.loads(json.dumps(parsed))
            except ValueError:
                pass
            return None

    def clear_tasks(self) -> None:
        with self._lock:
            self._tasks.clear()
            if self._conn is None:
                return
            try:
                self._conn.execute("DELETE FROM tasks")
                self._conn.commit()
            except sqlite3.Error:
                pass

    def _write_task_locked(self, task_id: str, payload: Mapping[str, Any], now: float, limit: int) -> None:
        if self._conn is None:
            return
        try:
            received_at = float(payload.get("received_at") or now)
            encoded = json.dumps(payload, ensure_ascii=False, default=str)
            self._conn.execute(
                "INSERT OR REPLACE INTO tasks (id, received_at, updated_at, payload_json) VALUES (?, ?, ?, ?)",
                (task_id, received_at, now, encoded),
            )
            self._conn.execute(
                """
                DELETE FROM tasks WHERE id NOT IN (
                    SELECT id FROM tasks ORDER BY received_at DESC LIMIT ?
                )
                """,
                (max(1, int(limit)),),
            )
            self._conn.commit()
        except (sqlite3.Error, TypeError, ValueError):
            pass

    def close(self) -> None:
        with self._lock:
            conn = self._conn
            self._conn = None
            if conn is not None:
                try:
                    conn.close()
                except sqlite3.Error:
                    pass
