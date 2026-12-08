"""DWS startup decisions; a live process is not proof of a ready subscription."""
from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
import json
import math
import re
import time

import listener_core as core

MAX_STARTUP_RETRY_DELAY_SECONDS = 300.0
_DECISION_KEYS = frozenset({"retryable", "retry_after_seconds", "next_retry_at", "reason", "category"})


@dataclass(frozen=True)
class RetryDecision:
    reason: str
    additional_attempts: int
    wait_seconds: float = 0
    terminal: bool = False


def _extract_json_objects(text: str) -> list[object]:
    decoder = json.JSONDecoder()
    found: list[object] = []
    index = 0
    length = len(text)
    while index < length:
        brace = text.find("{", index)
        if brace < 0:
            break
        try:
            payload, end = decoder.raw_decode(text, brace)
        except ValueError:
            index = brace + 1
            continue
        found.append(payload)
        index = max(brace + 1, end)
    return found


def startup_decision(lines: list[str], returncode: int, now: float | None = None) -> RetryDecision:
    text = "\n".join(lines)
    fields: dict[str, object] = {}

    def collect(value: object) -> None:
        if isinstance(value, dict):
            # Capture outer fields first so nested objects do not overwrite
            # primary error attributes.
            for key, item in value.items():
                if key in _DECISION_KEYS and key not in fields and item is not None:
                    fields[key] = item
            for item in value.values():
                collect(item)
        elif isinstance(value, list):
            for item in value:
                collect(item)

    try:
        collect(json.loads(text))
    except (ValueError, TypeError):
        for line in lines:
            for payload in _extract_json_objects(line):
                collect(payload)
    for key in ("retryable", "retry_after_seconds", "next_retry_at"):
        matches = re.findall(rf"\b{key}=([^\s,]+)", text)
        if matches and key not in fields:
            fields[key] = matches[-1].strip('"')

    retryable = fields.get("retryable")
    if isinstance(retryable, str):
        retryable = {"true": True, "false": False}.get(retryable.lower())
    attempts = 2 if retryable is True else 0 if retryable is False else 1
    lowered = text.lower()
    reason, stale_bus, _ = core.dws_listener_error_reason(text, returncode)
    raw_reason = fields.get("reason")
    if raw_reason:
        cleaned_reason = core.compact_error_detail(str(raw_reason))
        if cleaned_reason:
            reason += f"（{cleaned_reason}）"
    terminal = retryable is False or stale_bus or any(marker in lowered for marker in (
        "terminal_hold", "in_flight", "auth_refresh_failed", "unauthorized", "authentication failed",
    )) or fields.get("category") in {"auth", "validation"}
    delay = 0.0
    try:
        parsed_delay = float(fields.get("retry_after_seconds", 0))  # type: ignore[arg-type]
        if math.isfinite(parsed_delay):
            delay = max(0.0, parsed_delay)
    except (TypeError, ValueError):
        pass
    next_retry = fields.get("next_retry_at")
    if next_retry:
        try:
            timestamp = float(next_retry)  # type: ignore[arg-type]
            if not math.isfinite(timestamp):
                timestamp = 0.0
            elif timestamp > 10_000_000_000:
                timestamp /= 1000
        except (TypeError, ValueError):
            try:
                timestamp = datetime.fromisoformat(str(next_retry).replace("Z", "+00:00")).timestamp()
            except (TypeError, ValueError):
                timestamp = 0.0
        if timestamp > 0 and math.isfinite(timestamp):
            candidate = timestamp - (time.time() if now is None else now)
            if math.isfinite(candidate):
                delay = max(delay, candidate)
    delay = min(MAX_STARTUP_RETRY_DELAY_SECONDS, max(0.0, delay))
    # A cooldown without an announced retry time cannot be worked around.
    if "cooldown" in lowered and delay <= 0:
        terminal = True
    return RetryDecision(reason, 0 if terminal else attempts, delay, terminal)
