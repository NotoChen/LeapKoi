"""Optional sender avatars, resolved independently of approval processing."""
from __future__ import annotations

import base64
from concurrent.futures import Future, ThreadPoolExecutor
import re
import threading
import time
from typing import Any, Callable, Mapping
from urllib.parse import urlencode, urlsplit
import weakref

import listener_core as core

AVATAR_HOST_SUFFIXES = ("dingtalk.com", "alicdn.com")
GITLAB_AVATAR_HOST_SUFFIXES = ("gravatar.com",)
AVATAR_FAILURE_TTL_SECONDS = 60
AVATAR_CACHE_LIMIT = 512
CONTACT_CACHE_SECONDS = 300
CONTACT_CACHE_LIMIT = 256

_contact_cache_lock = threading.Lock()
_contact_cache: "weakref.WeakKeyDictionary[Any, dict[tuple[str, str], tuple[float, tuple[core.ContactCandidate, ...]]]]" = weakref.WeakKeyDictionary()


def _search_contacts(
    dws: core.DwsClient,
    contact: core.ContactCandidate,
) -> tuple[core.ContactCandidate, ...] | None:
    """Search once per sender for both the avatar and the GitLab fallback.

    DWS name search is the expensive part of sender resolution, and both
    lookups need exactly the same result. A short TTL keeps renamed or newly
    admitted members visible without repeating the call for every task.
    """
    key = (contact.name, contact.open_dingtalk_id or "")
    now = time.monotonic()
    with _contact_cache_lock:
        bucket = _contact_cache.get(dws)
        entry = bucket.get(key) if bucket else None
        if entry is not None and entry[0] > now:
            return entry[1]
    try:
        contacts = tuple(dws.search_contacts(contact.name))
    except core.AutomationError:
        return None
    with _contact_cache_lock:
        bucket = _contact_cache.get(dws)
        if bucket is None:
            bucket = {}
            _contact_cache[dws] = bucket
        bucket.pop(key, None)
        bucket[key] = (now + CONTACT_CACHE_SECONDS, contacts)
        while len(bucket) > CONTACT_CACHE_LIMIT:
            bucket.pop(next(iter(bucket)))
    return contacts


def allowed_avatar_url(value: str) -> bool:
    try:
        parsed = urlsplit(value)
        hostname = (parsed.hostname or "").lower()
        port = parsed.port
    except ValueError:
        return False
    if parsed.scheme.lower() != "https" or not hostname or parsed.username or parsed.password:
        return False
    if port not in (None, 443):
        return False
    return any(hostname == suffix or hostname.endswith("." + suffix)
               for suffix in AVATAR_HOST_SUFFIXES)


def normalized_avatar_url(value: str) -> str:
    if value.startswith("//"):
        value = "https:" + value
    try:
        parsed = urlsplit(value)
        hostname = (parsed.hostname or "").lower()
        port = parsed.port
    except ValueError:
        return ""
    if (
        parsed.scheme.lower() not in {"http", "https"}
        or not hostname
        or parsed.username
        or parsed.password
        or port not in (None, 443)
    ):
        return ""
    if not any(hostname == suffix or hostname.endswith("." + suffix)
               for suffix in AVATAR_HOST_SUFFIXES):
        return ""
    # DingTalk's legacy API often returns an HTTP avatar even though the same
    # object is available over HTTPS. Upgrade it instead of dropping the
    # avatar entirely.
    if parsed.scheme.lower() == "http":
        parsed = parsed._replace(scheme="https")
    return parsed.geturl()


def messagepack_uint(data: bytes, position: int) -> tuple[int, int] | None:
    if position >= len(data):
        return None
    marker = data[position]
    position += 1
    if marker <= 0x7F:
        return marker, position
    length = {0xCC: 1, 0xCD: 2, 0xCE: 4, 0xCF: 8}.get(marker)
    if length is None or position + length > len(data):
        return None
    return int.from_bytes(data[position:position + length], "big"), position + length


def media_values(data: bytes) -> list[int] | None:
    if not data or data[0] not in {0x94, 0x95}:
        return None
    values: list[int] = []
    position = 1
    for _ in range(4):
        parsed = messagepack_uint(data, position)
        if parsed is None:
            return None
        value, position = parsed
        values.append(value)
    if data[0] == 0x95:
        if position >= len(data):
            return None
        marker = data[position]
        position += 1
        if marker == 0xC0:
            length = 0
        elif 0xA0 <= marker <= 0xBF:
            length = marker & 0x1F
        elif marker in {0xC4, 0xD9}:
            if position >= len(data):
                return None
            length = data[position]
            position += 1
        elif marker in {0xC5, 0xDA}:
            if position + 2 > len(data):
                return None
            length = int.from_bytes(data[position:position + 2], "big")
            position += 2
        elif marker in {0xC6, 0xDB}:
            if position + 4 > len(data):
                return None
            length = int.from_bytes(data[position:position + 4], "big")
            position += 4
        else:
            return None
        if position + length != len(data):
            return None
    elif position != len(data):
        return None
    return values


def avatar_url(value: object) -> str:
    if not isinstance(value, str) or not value.strip():
        return ""
    value = value.strip()
    if value.startswith("//") or value.lower().startswith(("http://", "https://")):
        return normalized_avatar_url(value)
    encoded = value.removeprefix("@").strip().rstrip("=")
    # DWS has used both URL-safe and regular base64 for media IDs. Accept both
    # instead of turning a valid avatar into the placeholder.
    if not re.fullmatch(r"[A-Za-z0-9+/_-]{8,256}", encoded):
        return ""
    try:
        data = base64.b64decode(encoded + "=" * (-len(encoded) % 4), altchars=b"-_", validate=True)
        # DingTalk legacy image IDs encode [type, id, height, width] as a
        # MessagePack array. Some records append an opaque string, producing a
        # five-item array; both variants map to the same static thumbnail URL.
        values = media_values(data)
        if values is None:
            return ""
        height, width = values[2:]
        if not (0 < height <= 65535 and 0 < width <= 65535):
            return ""
    except (ValueError, IndexError):
        return ""
    # The first extension identifies the original object, not the thumbnail.
    # DWS media format 0 is JPEG and 2 is PNG; both were verified against real
    # avatars. Unknown formats must not silently turn into a guessed JPEG URL.
    extension = {0: "jpg", 2: "png"}.get(values[0])
    if extension is None:
        return ""
    # Regular base64 can contain "/" and "+"; "/" would split the media path
    # into extra segments. The static endpoint accepts the URL-safe alphabet,
    # which is also what DWS itself emits.
    media = encoded.replace("+", "-").replace("/", "_")
    return f"https://static-legacy.dingtalk.com/media/{media}_{width}_{height}.{extension}_128x128.jpg"


def resolve_sender_contact(
    dws: core.DwsClient,
    contact: core.ContactCandidate,
) -> core.ContactCandidate:
    """Resolve the sender's employee record (userId) by exact open id."""
    if not contact.open_dingtalk_id:
        return contact
    contacts = _search_contacts(dws, contact)
    if contacts is None:
        return contact
    for candidate in contacts:
        if candidate.open_dingtalk_id == contact.open_dingtalk_id:
            return candidate
    return contact


def lookup_sender_avatar(dws: core.DwsClient, contact: core.ContactCandidate) -> str:
    group_avatar = avatar_url(contact.avatar_media_id)
    if group_avatar:
        return group_avatar
    if not contact.open_dingtalk_id:
        return ""
    resolved_contact = contact
    contacts = _search_contacts(dws, contact) or ()
    exact_contacts = [
        candidate
        for candidate in contacts
        if candidate.open_dingtalk_id == contact.open_dingtalk_id
    ]
    if exact_contacts:
        resolved_contact = exact_contacts[0]
        contact_avatar = avatar_url(resolved_contact.avatar_media_id)
        if contact_avatar:
            return contact_avatar
    description = f"读取{contact.name}的头像"
    completed = core.run_command(
        dws.command("aisearch", "person", "--query", contact.name, "--dimension", "name", "--format", "json"),
        console=dws.console, description=description,
        timeout=min(getattr(dws, "command_timeout", core.COMMAND_TIMEOUT_SECONDS), 10),
        stop_event=dws.stop_event,
    )
    payload = core.parse_json_output(completed, description)
    if not isinstance(payload, dict) or payload.get("success") is not True:
        raise core.AutomationError("发送人头像查询未成功")
    rows = payload.get("result")
    if not isinstance(rows, list):
        raise core.AutomationError("发送人头像查询返回格式异常")
    # Names are only search terms. Bind the result to the exact identity that
    # was admitted from the configured group, including when names are shared.
    # Some DWS versions omit openDingTalkId from aisearch results; in that
    # case the exact userId resolved by contact search is the stable fallback.
    matches = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        row_open_id = str(row.get("openDingTalkId") or "").strip()
        row_user_id = str(row.get("userId") or "").strip()
        if row_open_id:
            if row_open_id == contact.open_dingtalk_id:
                matches.append(row)
        elif resolved_contact.user_id and row_user_id == resolved_contact.user_id:
            matches.append(row)
    urls = {avatar_url(core.first_avatar_value(row)) for row in matches}
    urls.discard("")
    return urls.pop() if len(urls) == 1 else ""


def gitlab_avatar_url(value: object, gitlab_host: str) -> str:
    """Normalize a GitLab avatar URL, accepting only the trusted hosts."""
    if not isinstance(value, str) or not value.strip() or not gitlab_host:
        return ""
    raw = value.strip()
    if raw.startswith("//"):
        raw = "https:" + raw
    elif raw.startswith("/"):
        # GitLab returns uploaded avatars as a path on the configured host.
        raw = f"https://{gitlab_host}{raw}"
    try:
        parsed = urlsplit(raw)
        hostname = (parsed.hostname or "").lower()
        port = parsed.port
    except ValueError:
        return ""
    if (
        parsed.scheme.lower() not in {"http", "https"}
        or not hostname
        or parsed.username
        or parsed.password
        or port not in (None, 443)
    ):
        return ""
    trusted = hostname == gitlab_host.lower() or any(
        hostname == suffix or hostname.endswith("." + suffix)
        for suffix in GITLAB_AVATAR_HOST_SUFFIXES
    )
    if not trusted:
        return ""
    if parsed.scheme.lower() == "http":
        parsed = parsed._replace(scheme="https")
    return parsed.geturl()


def gitlab_username_hints(contact: core.ContactCandidate) -> list[str]:
    """Derive GitLab usernames from the corporate DingTalk user id.

    This installation uses ``<gitlab-username>.<initials>`` as the DingTalk
    userId (for example ``jixing.fjw`` for GitLab user ``jixing``), so the
    segment before the first dot is the strongest identity link available.
    """
    user_id = contact.user_id.strip()
    if not user_id:
        return []
    hints: list[str] = []
    for hint in (user_id.split(".", 1)[0], user_id):
        hint = hint.strip()
        if hint and all(hint.casefold() != existing.casefold() for existing in hints):
            hints.append(hint)
    return hints


def lookup_gitlab_avatar(
    glab: core.GlabClient,
    contact: core.ContactCandidate,
    gitlab_host: str,
) -> str:
    """Fall back to the sender's GitLab avatar when DingTalk has none.

    Identity is resolved by exact GitLab username from the DingTalk user id
    first; a name search is only a secondary fallback. Search results are
    substring-based, so every match must be exact and unique. A conflicting
    match stays unresolved instead of guessing which colleague the sender is.
    """
    name = contact.name.strip()
    if not name or not gitlab_host:
        return ""
    users: list[Mapping[str, Any]] = []
    seen_ids: set[Any] = set()
    for hint in gitlab_username_hints(contact):
        query = urlencode({"username": hint, "per_page": "20"})
        try:
            payload = glab.api(f"users?{query}", f"查询 {name} 的 GitLab 账号")
        except core.AutomationError:
            continue
        if not isinstance(payload, list):
            continue
        for item in payload:
            if not isinstance(item, dict):
                continue
            if str(item.get("state") or "active") != "active":
                continue
            if str(item.get("username") or "").strip().casefold() != hint.casefold():
                continue
            user_id = item.get("id")
            if user_id in seen_ids:
                continue
            seen_ids.add(user_id)
            users.append(item)
    if len(users) > 1:
        return ""
    if users:
        return gitlab_avatar_url(users[0].get("avatar_url"), gitlab_host)

    query = urlencode({"search": name, "per_page": "20"})
    try:
        payload = glab.api(f"users?{query}", f"查询 {name} 的 GitLab 头像")
    except core.AutomationError:
        return ""
    if not isinstance(payload, list):
        return ""
    folded = name.casefold()
    matches = [
        item
        for item in payload
        if isinstance(item, dict)
        and str(item.get("state") or "active") == "active"
        and (
            str(item.get("name") or "").strip() == name
            or str(item.get("username") or "").strip().casefold() == folded
        )
    ]
    if len(matches) != 1:
        return ""
    return gitlab_avatar_url(matches[0].get("avatar_url"), gitlab_host)


class SenderAvatars:
    def __init__(self, lookup: Callable[[core.ContactCandidate], str], publish: Callable[[str, str], None]):
        self.lookup = lookup
        self.publish = publish
        self.pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="sender-avatar")
        self.lock = threading.RLock()
        self.cache: dict[str, tuple[str, float]] = {}
        self.waiting: dict[str, set[str]] = {}
        self.closed = False

    def cached_url(self, sender_id: str) -> str:
        with self.lock:
            url, expires = self.cache.get(sender_id, ("", 0))
            return url if expires > time.monotonic() else ""

    def _store_locked(self, sender_id: str, url: str, expires: float) -> None:
        self.cache.pop(sender_id, None)
        self.cache[sender_id] = (url, expires)
        while len(self.cache) > AVATAR_CACHE_LIMIT:
            self.cache.pop(next(iter(self.cache)))

    def remember(self, sender_id: str, url: str) -> None:
        if not sender_id or not url:
            return
        with self.lock:
            if not self.closed:
                self._store_locked(sender_id, url, float("inf"))

    def request(self, contact: core.ContactCandidate, task_id: str) -> None:
        sender_id = contact.open_dingtalk_id
        with self.lock:
            if self.closed:
                return
            cached = self.cache.get(sender_id)
            if cached and cached[1] > time.monotonic():
                if cached[0]:
                    self.publish(task_id, cached[0])
                return
            if sender_id in self.waiting:
                self.waiting[sender_id].add(task_id)
                return
            self.waiting[sender_id] = {task_id}
            future = self.pool.submit(self.lookup, contact)
            future.add_done_callback(lambda result: self._finish(sender_id, result))

    def _finish(self, sender_id: str, future: Future) -> None:
        try:
            url = future.result()
        except Exception:
            url = ""
        with self.lock:
            task_ids = self.waiting.pop(sender_id, set())
            if self.closed:
                return
            # Successful addresses last for this listening session. Missing or
            # failed lookups can be retried by a later request without waiting
            # for a long negative-cache window.
            self._store_locked(
                sender_id,
                url,
                float("inf") if url else time.monotonic() + AVATAR_FAILURE_TTL_SECONDS,
            )
            for task_id in task_ids:
                if url:
                    self.publish(task_id, url)

    def close(self) -> None:
        with self.lock:
            if self.closed:
                return
            self.closed = True
            self.waiting.clear()
        self.pool.shutdown(wait=False, cancel_futures=True)
