"""Error classification, redaction, and DWS failure parsing for the LeapKoi engine."""
from __future__ import annotations

import json
import re
from typing import Any, Mapping

MAX_ERROR_DETAIL_LENGTH = 500
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")

# Match both unquoted key=value/header pairs and JSON-quoted key/value pairs so
# credentials in CLI output, JSON payloads, or PTY transcripts never reach logs.
SENSITIVE_VALUE_RE = re.compile(
    r"(?i)(?:"
    r"glpat-|glrt-|gloas-|gldt-|glcbt-|glptt-|glsoat-|glffct-|glft-|"
    r'"(?:access_token|refresh_token|gitlab_token|fallback_token|private[-_]token|token|password|secret|authorization)"\s*:\s*"[^"]*"|'
    r"'(?:access_token|refresh_token|gitlab_token|fallback_token|private[-_]token|token|password|secret|authorization)'\s*:\s*'[^']*'|"
    r"private-token\s*[:=]\s*|"
    r"authorization\s*[:=]\s*(?:bearer\s+)?|"
    r"bearer\s+|"
    r"(?:access_token|refresh_token|gitlab_token|fallback_token|token|password|secret)\s*[:=]\s*"
    r")[^\s,;\"']*"
)

_STATUS_401_RE = re.compile(r"(?<![!/#.\w-])401(?![.\w-])")
_STATUS_403_RE = re.compile(r"(?<![!/#.\w-])403(?![.\w-])")
_STATUS_404_RE = re.compile(r"(?<![!/#.\w-])404(?![.\w-])")
_STATUS_405_RE = re.compile(r"(?<![!/#.\w-])405(?![.\w-])")
_STATUS_409_RE = re.compile(r"(?<![!/#.\w-])409(?![.\w-])")
_STATUS_429_RE = re.compile(r"(?<![!/#.\w-])429(?![.\w-])")
_STATUS_400_422_RE = re.compile(r"(?<![!/#.\w-])(?:400|422)(?![.\w-])")
_STATUS_5XX_RE = re.compile(r"(?<![!/#.\w-])(?:500|502|503|504)(?![.\w-])")


class AutomationError(RuntimeError):
    def __init__(
        self,
        message: str,
        detail: str = "",
        *,
        retryable: bool = False,
    ) -> None:
        super().__init__(message)
        self.detail = detail
        self.retryable = retryable


class ProcessingStopped(RuntimeError):
    """当前监听正在停止，任务不应继续产生外部副作用。"""


def redact_sensitive_text(text: str) -> str:
    """Strip ANSI escapes and replace secret tokens while keeping line breaks."""
    cleaned = ANSI_ESCAPE_RE.sub("", text or "")
    return SENSITIVE_VALUE_RE.sub("[已隐藏敏感信息]", cleaned)


def compact_error_detail(detail: str) -> str:
    cleaned = redact_sensitive_text(detail)
    compact = " ".join(cleaned.split())
    if len(compact) > MAX_ERROR_DETAIL_LENGTH:
        return compact[:MAX_ERROR_DETAIL_LENGTH] + "..."
    return compact


def classify_command_error(output: str) -> tuple[str, bool]:
    lowered = (output or "").lower()
    if _STATUS_401_RE.search(lowered) or any(
        word in lowered for word in ("unauthorized", "authentication failed")
    ):
        return "认证失败", False
    if _STATUS_403_RE.search(lowered) or any(
        word in lowered for word in ("forbidden", "permission denied", "not allowed")
    ):
        return "权限不足", False
    if any(
        word in lowered
        for word in (
            "could not resolve host",
            "connection refused",
            "connection reset",
            "network error",
            "network is unreachable",
            "no such host",
            "temporary failure",
            "timed out",
            "timeout",
            "unexpected eof",
            "broken pipe",
            "tls handshake",
        )
    ):
        return "临时网络故障", True
    if _STATUS_429_RE.search(lowered) or any(
        word in lowered for word in ("too many requests", "rate limit", "rate_limit")
    ):
        return "服务端限流", True
    if _STATUS_5XX_RE.search(lowered) or any(
        word in lowered for word in ("internal server error", "bad gateway", "service unavailable")
    ):
        return "GitLab 服务暂时不可用", True
    # Check specific GitLab business errors before generic HTTP 400/422/405/409
    # so actionable reasons are not shadowed by the status code.
    if "sha" in lowered and any(
        word in lowered for word in ("does not match", "mismatch", "changed")
    ):
        return "代码版本已经变化", False
    if any(
        word in lowered
        for word in ("conflict", "cannot be merged", "cannot_be_merged")
    ):
        return "合并请求存在冲突或当前不可合并", False
    if any(word in lowered for word in ("pipeline", "ci job", "checks failed")):
        return "流水线或检查条件尚未满足", False
    if any(word in lowered for word in ("merge request is closed", "already closed")):
        return "合并请求已经关闭", False
    if _STATUS_405_RE.search(lowered) or "method not allowed" in lowered:
        return "合并请求失败", False
    if _STATUS_409_RE.search(lowered):
        return "请求冲突", False
    if _STATUS_400_422_RE.search(lowered) or any(
        word in lowered for word in ("bad request", "unprocessable entity")
    ):
        return "请求参数或当前状态不合法", False
    if _STATUS_404_RE.search(lowered) or "not found" in lowered:
        return "MR 不存在或当前账号无权访问", False
    return "命令返回失败", False


def known_terminal_command_error(output: str) -> bool:
    """Return whether a command failure is definitely not worth retrying."""
    reason, _retryable = classify_command_error(output)
    return reason in {
        "认证失败",
        "权限不足",
        "合并请求失败",
        "请求冲突",
        "请求参数或当前状态不合法",
        "MR 不存在或当前账号无权访问",
        "代码版本已经变化",
        "合并请求存在冲突或当前不可合并",
        "流水线或检查条件尚未满足",
        "合并请求已经关闭",
    }


def friendly_command_error(description: str, output: str, returncode: int) -> str:
    reason, _retryable = classify_command_error(output)
    detail = compact_error_detail(output)
    message = f"{description}失败：{reason}（退出码 {returncode}）"
    if detail:
        message += f"；返回信息：{detail}"
    return message


def dws_error_payload(output: str) -> Mapping[str, Any] | None:
    decoder = json.JSONDecoder()
    for index, character in enumerate(output):
        if character != "{":
            continue
        try:
            payload, _end = decoder.raw_decode(output[index:])
        except json.JSONDecodeError:
            continue
        if isinstance(payload, dict) and isinstance(payload.get("error"), dict):
            return payload["error"]
    return None


def dws_listener_error_reason(output: str, returncode: int) -> tuple[str, bool, bool]:
    lowered = output.lower()
    stale_bus = all(
        marker in lowered
        for marker in (
            "discover bus",
            "inspect socket directory",
            "no such file or directory",
            "bus child reported startup failure",
        )
    )
    if stale_bus:
        return "DWS 升级后残留的旧事件总线与当前版本不兼容", True, True
    if "terminal_hold" in lowered:
        return "DWS 已触发订阅保护，请按返回的允许重试时间稍后再启动", False, False
    if "cooldown" in lowered or "in_flight" in lowered:
        return "DWS 正在创建或冷却同一订阅，请稍后再启动", False, False
    if any(
        marker in lowered
        for marker in ("auth_refresh_failed", "unauthorized", "authentication failed")
    ):
        return "DWS 登录状态已失效，请重新登录", False, False
    if any(
        marker in lowered
        for marker in (
            "network error",
            "connection reset",
            "connection closed",
            "network is unreachable",
            "no such host",
            "timed out",
            "timeout",
        )
    ):
        return "钉钉网络连接暂时不可用", False, True

    error = dws_error_payload(output)
    if error is not None:
        category = str(error.get("category") or "").strip()
        retryable = error.get("retryable") is True
        if category == "auth":
            return "DWS 登录或身份认证失败", False, retryable
        if category == "validation":
            return "DWS 监听参数与当前版本不兼容", False, retryable
        if category == "api":
            return "钉钉服务端拒绝了监听请求", False, retryable
        if category == "internal":
            return "DWS 内部运行异常", False, retryable
    return f"DWS 监听进程异常退出（退出码 {returncode}）", False, False
