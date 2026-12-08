"""GitLab MR link validation, quote extraction, and event deduplication."""
from __future__ import annotations

from collections import OrderedDict
from dataclasses import dataclass
import re
import threading
from typing import Any, Mapping
from urllib.parse import quote, unquote, urlsplit

from errors import AutomationError

DEFAULT_GITLAB_HOST = "git2.superboss.cc"
EVENT_KEY = "user_im_message_receive_at"
MAX_URLS = 30
# Stop URL extraction before CJK/full-width characters so DingTalk messages like
# ".../merge_requests/123谢谢" still yield a clean MR link.
URL_RE = re.compile(r"https?://[^\s<>\"'\u3000-\u9fff\uff00-\uffef]+")
PROJECT_COMPONENT_RE = re.compile(r"[A-Za-z0-9_.-]+")
TRAILING_URL_PUNCTUATION = ").,;:!?]}>,，。；：！？）】》"
_NON_MR_LIST_SEGMENTS = frozenset({"new"})


@dataclass(frozen=True)
class MRRef:
    project_path: str
    iid: int
    url: str
    gitlab_host: str = DEFAULT_GITLAB_HOST

    @property
    def key(self) -> str:
        return f"{self.project_path}!{self.iid}"

    @property
    def repo_url(self) -> str:
        return f"https://{self.gitlab_host}/{self.project_path}"

    @property
    def api_base(self) -> str:
        encoded = quote(self.project_path, safe="")
        return f"projects/{encoded}/merge_requests/{self.iid}"


class RecentKeys:
    def __init__(self, limit: int) -> None:
        self.limit = limit
        self._values: OrderedDict[str, None] = OrderedDict()
        self._lock = threading.Lock()

    def contains(self, key: str) -> bool:
        with self._lock:
            return key in self._values

    def add_if_new(self, key: str) -> bool:
        with self._lock:
            if key in self._values:
                self._values.move_to_end(key)
                return False
            self._values[key] = None
            while len(self._values) > self.limit:
                self._values.popitem(last=False)
            return True

    def hydrate(self, keys: list[str] | tuple[str, ...]) -> None:
        with self._lock:
            for key in keys:
                if not key:
                    continue
                self._values[key] = None
                self._values.move_to_end(key)
            while len(self._values) > self.limit:
                self._values.popitem(last=False)

    def forget(self, key: str) -> None:
        with self._lock:
            self._values.pop(key, None)


def normalize_gitlab_hostname(value: str) -> str:
    """Normalize a DNS hostname and reject values that cannot be a host."""
    if not isinstance(value, str):
        raise ValueError("GitLab 地址必须是文本")
    normalized = value.strip().lower()
    if not normalized or len(normalized) > 253 or normalized.startswith(".") or normalized.endswith("."):
        raise ValueError("GitLab 主机名格式不正确")
    if ".." in normalized:
        raise ValueError("GitLab 主机名格式不正确")
    for label in normalized.split("."):
        if not 1 <= len(label) <= 63:
            raise ValueError("GitLab 主机名格式不正确")
        if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?", label):
            raise ValueError("GitLab 主机名格式不正确")
    return normalized


def validate_gitlab_web_url(value: Any, gitlab_host: str, fallback: str = "") -> str:
    """Ensure a GitLab web_url uses https and points at the trusted host."""
    if not isinstance(value, str) or not value.strip():
        return fallback
    candidate = value.strip()
    try:
        trusted_host = normalize_gitlab_hostname(gitlab_host)
        parsed = urlsplit(candidate)
        port = parsed.port
    except ValueError:
        return fallback
    if (
        parsed.scheme.lower() != "https"
        or (parsed.hostname or "").lower() != trusted_host
        or port not in (None, 443)
        or parsed.username is not None
        or parsed.password is not None
    ):
        return fallback
    return candidate


def _valid_path_component(part: str) -> bool:
    return part not in {".", ".."} and PROJECT_COMPONENT_RE.fullmatch(part) is not None


def _is_non_mr_listing_path(path: str) -> bool:
    parts = [unquote(part) for part in path.split("/") if part]
    try:
        marker = parts.index("merge_requests")
    except ValueError:
        return True
    if marker + 1 >= len(parts):
        return True
    return len(parts) == marker + 2 and parts[marker + 1] in _NON_MR_LIST_SEGMENTS


def parse_mr_url(raw_url: str, gitlab_host: str = DEFAULT_GITLAB_HOST) -> MRRef:
    try:
        trusted_host = normalize_gitlab_hostname(gitlab_host)
    except ValueError as error:
        raise AutomationError(f"GitLab 主机名格式不正确：{gitlab_host}") from error
    candidate = raw_url.rstrip(TRAILING_URL_PUNCTUATION)
    try:
        parsed = urlsplit(candidate)
    except ValueError as error:
        raise AutomationError(f"GitLab 链接格式错误：{candidate}") from error
    if parsed.scheme.lower() != "https":
        raise AutomationError(f"只接受 HTTPS GitLab 合并请求链接：{candidate}")
    try:
        parsed_port = parsed.port
    except ValueError as error:
        raise AutomationError(f"GitLab 链接端口格式错误：{candidate}") from error
    if (
        (parsed.hostname or "").lower() != trusted_host
        or parsed_port not in (None, 443)
        or parsed.username is not None
        or parsed.password is not None
    ):
        raise AutomationError(f"不是受信任的 GitLab 地址：{candidate}")

    parts = [unquote(part) for part in parsed.path.split("/") if part]
    try:
        marker = parts.index("merge_requests")
    except ValueError:
        raise AutomationError(f"合并请求链接不完整：{candidate}") from None
    if marker + 1 >= len(parts):
        raise AutomationError(f"合并请求链接不完整：{candidate}")
    raw_iid = parts[marker + 1]
    if not (raw_iid.isascii() and raw_iid.isdigit()):
        raise AutomationError(f"合并请求链接不完整：{candidate}")

    project_parts = parts[:marker]
    if project_parts and project_parts[-1] == "-":
        project_parts = project_parts[:-1]
    if len(project_parts) < 2:
        raise AutomationError(f"合并请求项目路径不完整：{candidate}")
    if not all(_valid_path_component(part) for part in project_parts):
        raise AutomationError(f"合并请求项目路径包含不支持的字符：{candidate}")
    # GitLab appends subroutes such as /diffs, /commits or /pipelines when a
    # link is copied from a tab. The MR identity is the iid, not the tab.
    if not all(_valid_path_component(part) for part in parts[marker + 2:]):
        raise AutomationError(f"合并请求链接包含不支持的路径：{candidate}")

    project_path = "/".join(project_parts)
    iid = int(raw_iid)
    return MRRef(
        project_path=project_path,
        iid=iid,
        # GitLab versions use different browser routes. The original validated
        # link remains usable; API routing and deduplication use project_path/iid.
        url=candidate,
        gitlab_host=trusted_host,
    )


def extract_mr_refs(
    content: str,
    gitlab_host: str = DEFAULT_GITLAB_HOST,
    max_urls: int | None = None,
) -> tuple[MRRef, ...]:
    limit = MAX_URLS if max_urls is None else max_urls
    try:
        trusted_host = normalize_gitlab_hostname(gitlab_host)
    except ValueError as error:
        raise AutomationError(f"GitLab 主机名格式不正确：{gitlab_host}") from error
    raw_urls = URL_RE.findall(content or "")
    if not raw_urls:
        raise AutomationError("消息中没有发现合并请求链接")

    refs: list[MRRef] = []
    seen: set[str] = set()
    errors: list[str] = []
    suspicious_gitlab_url = False

    for raw_url in raw_urls:
        candidate = raw_url.rstrip(TRAILING_URL_PUNCTUATION)
        try:
            parsed = urlsplit(candidate)
        except ValueError:
            continue
        hostname = (parsed.hostname or "").lower()
        if hostname == trusted_host:
            try:
                ref = parse_mr_url(candidate, trusted_host)
            except AutomationError as error:
                # A commit, issue, pipeline, or MR listing link must not fail a
                # message that also contains valid MR links. Only malformed
                # MR-specific links are treated as errors for the whole message.
                if "merge_requests" in parsed.path and not _is_non_mr_listing_path(parsed.path):
                    errors.append(str(error))
                continue
            if ref.key not in seen:
                seen.add(ref.key)
                refs.append(ref)
            continue
        if (
            hostname
            and "." in hostname
            and trusted_host.startswith(hostname)
            and len(hostname) >= 6
        ):
            suspicious_gitlab_url = True

    if suspicious_gitlab_url:
        errors.append("发现疑似被截断的 GitLab 链接")
    if errors:
        raise AutomationError("整条消息预检失败：" + "；".join(errors))
    if not refs:
        raise AutomationError("消息中没有可处理的公司 GitLab 合并请求链接")
    if len(refs) > limit:
        raise AutomationError(f"单条消息包含 {len(refs)} 个 MR，超过上限 {limit}")
    return tuple(refs)


def quoted_message(value: Mapping[str, Any]) -> Mapping[str, Any] | None:
    """Return a quoted message from either flattened or raw DWS payloads."""
    for key in ("quoted_message", "quotedMessage"):
        quoted = value.get(key)
        if isinstance(quoted, Mapping):
            return quoted
    return None


def extract_mr_refs_from_message(
    content: str,
    message_detail: Mapping[str, Any] | None = None,
    gitlab_host: str = DEFAULT_GITLAB_HOST,
    max_urls: int | None = None,
) -> tuple[tuple[MRRef, ...], bool]:
    """从当前消息和引用上下文中提取 MR，返回是否使用了引用内容。"""
    contents: list[str] = [content]
    seen_contents = {content}
    used_quote = False
    current: Mapping[str, Any] | None = message_detail
    visited_message_ids: set[str] = set()

    while isinstance(current, Mapping):
        detail_content = current.get("content")
        if isinstance(detail_content, str) and detail_content not in seen_contents:
            contents.append(detail_content)
            seen_contents.add(detail_content)

        quoted = quoted_message(current)
        if not isinstance(quoted, Mapping):
            break
        quoted_id = str(
            quoted.get("openMessageId")
            or quoted.get("open_message_id")
            or ""
        ).strip()
        if quoted_id:
            if quoted_id in visited_message_ids:
                break
            visited_message_ids.add(quoted_id)
        quoted_content = quoted.get("content")
        if isinstance(quoted_content, str) and quoted_content.strip():
            if quoted_content not in seen_contents:
                contents.append(quoted_content)
                seen_contents.add(quoted_content)
                used_quote = True
        current = quoted

    return extract_mr_refs("\n".join(contents), gitlab_host, max_urls), used_quote


def event_key(event: Mapping[str, Any]) -> str:
    value = str(event.get("event_id") or event.get("message_id") or "").strip()
    if not value:
        raise AutomationError("事件缺少唯一标识，无法安全处理")
    return value


def event_matches(
    event: Mapping[str, Any],
    allowed_senders: Mapping[str, Any],
    approval_group_id: str,
) -> tuple[bool, str]:
    if str(event.get("type") or EVENT_KEY) != EVENT_KEY:
        return False, "不是 @我 消息事件"
    if str(event.get("conversation_id") or "") != approval_group_id:
        return False, "不是目标审批群"
    sender_id = str(event.get("sender_open_dingtalk_id") or "")
    if sender_id not in allowed_senders:
        return False, "发送人不在允许名单中"
    if not str(event.get("message_id") or "").strip():
        return False, "缺少消息 ID"
    if not isinstance(event.get("content"), str):
        return False, "缺少消息正文"
    return True, ""
