from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import tempfile
import time
from typing import Any

DEFAULTS: dict[str, Any] = {
    "schema_version": 1,
    "profile": "",
    "approval_group": "代码审批",
    "approval_group_id": "",
    "sender_group": "向钱冲",
    "sender_group_id": "",
    "gitlab_host": "git2.superboss.cc",
    "gitlab_token": "",
    "fallback_token": "",
    "dws_path": "",
    "glab_path": "",
    "process_while_locked": False,
    "locked_message_policy": "discard",
    "paused_message_policy": "discard",
    "queue_capacity": 100,
    "queue_overflow_policy": "drop_oldest",
    "max_queue_age_seconds": 0,
    "max_concurrent_mrs": 3,
    "max_mrs_per_message": 30,
    "parse_quoted_messages": True,
    "mark_read": True,
    "send_received": True,
    "received_condition": "all_succeeded_and_owned",
    "include_fallback_for_received": True,
    "use_fallback_for_own_mr": True,
    "command_timeout_seconds": 90,
    "merge_timeout_seconds": 60,
    "merge_poll_seconds": 2,
    "max_attempts": 3,
    "retry_delays": [2, 5],
    "reconnect_delays": [2, 5, 10, 20, 30],
    "notifications_enabled": True,
    "notify_on_request": True,
    "notify_on_success": True,
    "notify_on_failure": True,
    "launch_at_login": True,
    "start_on_launch": True,
    "show_workbench_on_launch": False,
    "appearance": "system",
    "activity_limit": 300,
    "debug_output": False,
}


def _validate_token_value(name: str, value: str) -> str:
    cleaned = value.strip()
    if not cleaned:
        return ""
    if any(ch in cleaned for ch in ("\r", "\n", "\x00")) or not cleaned.isascii():
        raise ValueError(f"{name} 包含无效字符（不能含换行或非 ASCII 字符）")
    return cleaned


def validate(raw: dict[str, Any]) -> dict[str, Any]:
    result = DEFAULTS | {k: v for k, v in raw.items() if k in DEFAULTS}
    if isinstance(result["schema_version"], bool) or not isinstance(result["schema_version"], int):
        raise ValueError("schema_version 必须为整数")
    if result["schema_version"] != DEFAULTS["schema_version"]:
        raise ValueError(f"不支持的配置版本：{result['schema_version']}")
    for key, value in DEFAULTS.items():
        if isinstance(value, bool) and not isinstance(result[key], bool):
            raise ValueError(f"{key} 必须为开关值")
        if isinstance(value, str) and not isinstance(result[key], str):
            raise ValueError(f"{key} 必须为文本")
    ranges = {
        "queue_capacity": (1, 10000), "max_queue_age_seconds": (0, 604800),
        "max_concurrent_mrs": (1, 16), "max_mrs_per_message": (1, 200),
        "command_timeout_seconds": (5, 600), "merge_timeout_seconds": (5, 3600),
        "merge_poll_seconds": (1, 60), "max_attempts": (1, 10),
        "activity_limit": (50, 3000),
    }
    for key, (low, high) in ranges.items():
        value = result[key]
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not low <= value <= high:
            raise ValueError(f"{key} 必须在 {low} 至 {high} 之间")
        if int(value) != value:
            raise ValueError(f"{key} 必须为整数")
        result[key] = int(value)
    for key, choices in {
        "locked_message_policy": {"queue", "discard"},
        "paused_message_policy": {"queue", "discard"},
        "queue_overflow_policy": {"reject_new", "drop_oldest"},
        "received_condition": {"any_owned_merge", "all_succeeded_and_owned"},
        "appearance": {"system", "light", "dark"},
    }.items():
        if result[key] not in choices:
            raise ValueError(f"{key} 的选项不受支持")
    for key in ("retry_delays", "reconnect_delays"):
        values = result[key]
        if not isinstance(values, list) or not values or len(values) > 10 or any(
            isinstance(v, bool) or not isinstance(v, (int, float)) or not 1 <= v <= 300 or int(v) != v
            for v in values
        ):
            raise ValueError(f"{key} 需要 1 至 10 个 1–300 秒的整数等待时间")
        result[key] = [int(v) for v in values]
    for key in ("gitlab_token", "fallback_token"):
        result[key] = _validate_token_value(key, result[key])
    for key in ("approval_group", "sender_group", "gitlab_host"):
        if not result[key].strip():
            raise ValueError("审批群、人员来源群和 GitLab 地址不能为空")
        result[key] = result[key].strip()
    from listener_core import normalize_gitlab_hostname
    try:
        result["gitlab_host"] = normalize_gitlab_hostname(result["gitlab_host"])
    except ValueError as error:
        raise ValueError(str(error)) from error
    return result


def executable(name: str, settings: dict[str, Any]) -> str | None:
    custom = settings.get(f"{name}_path", "").strip()
    if custom:
        path = Path(custom).expanduser()
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
        return None
    bundled = Path(__file__).resolve().parent.parent / "bin" / name
    candidates = [bundled, Path.home() / ".local/bin" / name, Path("/opt/homebrew/bin") / name, Path("/usr/local/bin") / name]
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            if name == "dws" and path == bundled:
                return str(stage_dws(path))
            return str(path)
    return shutil.which(name)


def data_dir() -> Path:
    configured = os.environ.get("LEAPKOI_DATA_DIR") or os.environ.get("APPROVALDESK_DATA_DIR")
    return Path(configured or Path.home() / "Library/Application Support/LeapKoi")


def ensure_private_data_dir(folder: Path | None = None) -> Path:
    target = data_dir() if folder is None else folder
    target.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(target, 0o700)
    except OSError:
        pass
    return target


STALE_COMPONENT_SECONDS = 7 * 24 * 60 * 60


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(256 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def stage_dws(source: Path) -> Path:
    """DWS expands native runtime sidecars next to itself; keep the .app immutable."""
    source_hash = _sha256_file(source)
    digest = source_hash[:16]
    components = ensure_private_data_dir() / "Components"
    folder = components / f"dws-{digest}"
    folder.mkdir(parents=True, exist_ok=True)
    destination = folder / "dws"
    needs_copy = not destination.is_file()
    if not needs_copy:
        try:
            needs_copy = _sha256_file(destination) != source_hash
        except OSError:
            needs_copy = True
    if needs_copy:
        descriptor, name = tempfile.mkstemp(prefix=".dws-", dir=folder)
        os.close(descriptor)
        temporary = Path(name)
        try:
            shutil.copy2(source, temporary)
            temporary.chmod(0o755)
            temporary.replace(destination)
        finally:
            temporary.unlink(missing_ok=True)
    _prune_stale_components(components, folder)
    return destination


def _prune_stale_components(components: Path, current: Path) -> None:
    """Remove component trees left behind by older app versions.

    Each staged DWS copy is large, so keeping every historical hash would grow
    the data directory without bound. A grace period avoids racing a second
    instance that is still starting with the previous build.
    """
    cutoff = time.time() - STALE_COMPONENT_SECONDS
    try:
        entries = list(components.iterdir())
    except OSError:
        return
    for entry in entries:
        if entry == current or not entry.is_dir() or not entry.name.startswith("dws-"):
            continue
        try:
            if entry.stat().st_mtime >= cutoff:
                continue
            shutil.rmtree(entry, ignore_errors=True)
        except OSError:
            continue
