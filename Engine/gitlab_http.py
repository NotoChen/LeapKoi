"""Fast GitLab REST access for the desktop worker.

The CLI remains the authentication and compatibility fallback, but spawning
`glab` for every read adds seconds to a click-sized workflow. This client uses
the token already managed by glab for the same host and falls back to the CLI
whenever direct HTTP cannot be used safely.
"""
from __future__ import annotations

import http.client
import json
import os
import queue
import socket
import ssl
import subprocess
import threading
import time
from typing import Any, Mapping, Sequence
import urllib.parse

import listener_core as core

MAX_RESPONSE_BYTES = 5 * 1024 * 1024
DIRECT_TIMEOUT_LIMIT_SECONDS = 20
# A merge is not a read: GitLab may spend much longer than a metadata request
# applying it. Let the write use the configured command budget so large merges
# can return their result instead of being cut off at the read timeout.
DIRECT_WRITE_TIMEOUT_LIMIT_SECONDS = 120
# socket timeouts cover connect/read, not name resolution. A broken VPN or
# offline Mac can leave getaddrinfo waiting forever, so startup bounds it.
DIRECT_DNS_TIMEOUT_LIMIT_SECONDS = 5.0
# A keep-alive connection that has not been used for this long is more likely
# to have been closed by an intermediate proxy than to still be usable. Drop it
# proactively instead of spending a request on discovering that.
KEEPALIVE_IDLE_SECONDS = 45.0
DNS_CACHE_SECONDS = 60.0
TOKEN_NEGATIVE_CACHE_SECONDS = 300.0
CONNECTION_POOL_SIZE = 16


class _DirectUnavailable(Exception):
    """Signal that the CLI fallback should handle the current operation."""


class _DnsJob:
    __slots__ = ("host", "port", "addresses", "error", "done")

    def __init__(self, host: str, port: int) -> None:
        self.host = host
        self.port = port
        self.addresses: list[tuple[Any, ...]] = []
        self.error: BaseException | None = None
        self.done = threading.Event()


class _DnsResolver:
    """One bounded resolver thread per client, with in-flight deduplication and TTL cache.

    Checks both monotonic and wall-clock timestamps so macOS system sleep
    (which pauses monotonic time) invalidates stale pre-sleep DNS entries.
    """

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cache: dict[tuple[str, int], tuple[float, float, list[tuple[Any, ...]]]] = {}
        self._in_flight: dict[tuple[str, int], _DnsJob] = {}
        self._jobs: queue.Queue[_DnsJob | None] = queue.Queue()
        self._thread: threading.Thread | None = None
        self._closed = False

    def resolve(self, host: str, port: int, timeout: float) -> list[tuple[Any, ...]]:
        key = (host, port)
        mono_now = time.monotonic()
        wall_now = time.time()
        with self._lock:
            cached = self._cache.get(key)
            if (
                cached is not None
                and cached[0] > mono_now
                and cached[1] > wall_now
                and cached[2]
            ):
                return cached[2]
            if self._closed:
                raise core.AutomationError(f"无法解析 GitLab 地址：{host}", retryable=True)
            if self._thread is None or not self._thread.is_alive():
                self._thread = threading.Thread(
                    target=self._run,
                    name="gitlab-dns",
                    daemon=True,
                )
                self._thread.start()
            job = self._in_flight.get(key)
            if job is None:
                job = _DnsJob(host, port)
                self._in_flight[key] = job
                self._jobs.put(job)
        if not job.done.wait(max(0.05, timeout)):
            raise core.AutomationError(
                f"无法解析 GitLab 地址：{host}",
                "DNS 查询超时，请检查网络或 VPN 连接",
                retryable=True,
            )
        if job.error is not None:
            raise core.AutomationError(
                f"无法解析 GitLab 地址：{host}",
                core.compact_error_detail(str(job.error)),
                retryable=True,
            )
        return job.addresses

    def invalidate(self) -> None:
        with self._lock:
            self._cache.clear()

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            self._cache.clear()
            thread = self._thread
        if thread is not None and thread.is_alive():
            self._jobs.put(None)

    def _run(self) -> None:
        while True:
            job = self._jobs.get()
            if job is None:
                return
            key = (job.host, job.port)
            try:
                job.addresses = socket.getaddrinfo(job.host, job.port, type=socket.SOCK_STREAM)
            except Exception as error:  # getaddrinfo raises gaierror/UnicodeError
                job.error = error
            finally:
                with self._lock:
                    if self._in_flight.get(key) is job:
                        self._in_flight.pop(key, None)
                    if job.addresses and not self._closed:
                        self._cache[key] = (
                            time.monotonic() + DNS_CACHE_SECONDS,
                            time.time() + DNS_CACHE_SECONDS,
                            job.addresses,
                        )
                job.done.set()


class _BoundedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS connection whose DNS lookup cannot outlive its socket timeout."""

    def __init__(self, *args, resolver: _DnsResolver | None = None, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self._owns_resolver = resolver is None
        self._resolver = resolver or _DnsResolver()
        # HTTPConnection installs socket.create_connection as an instance
        # attribute, so replacing the method alone would have no effect.
        self._create_connection = self._bounded_create_connection

    def close(self) -> None:
        try:
            super().close()
        finally:
            if self._owns_resolver:
                self._resolver.close()

    def _bounded_create_connection(self, address, timeout=None, source_address=None):
        host, port = address[0], address[1]
        budget = float(timeout if timeout is not None else self.timeout or DIRECT_TIMEOUT_LIMIT_SECONDS)
        addresses = self._resolver.resolve(host, port, min(budget, DIRECT_DNS_TIMEOUT_LIMIT_SECONDS))
        last_error: OSError | None = None
        for family, socktype, proto, _canonical, sockaddr in addresses:
            sock = None
            try:
                sock = socket.socket(family, socktype, proto)
                if timeout is not None:
                    sock.settimeout(timeout)
                if source_address:
                    sock.bind(source_address)
                sock.connect(sockaddr)
                return sock
            except OSError as error:
                last_error = error
                if sock is not None:
                    sock.close()
        if last_error is not None:
            raise last_error
        raise OSError(f"无法连接到 {host}")


class GitLabHTTPClient(core.GlabClient):
    def __init__(
        self,
        executable: str,
        console: core.Console,
        hostname: str,
        *,
        primary_token: str = "",
        fallback_token: str = "",
        stop_event: threading.Event | None = None,
        allow_env_tokens: bool = True,
        command_timeout: int = core.COMMAND_TIMEOUT_SECONDS,
        retry_attempts: int = core.RETRY_ATTEMPTS,
        retry_delays: Sequence[int] = core.RETRY_DELAYS_SECONDS,
    ) -> None:
        super().__init__(
            executable,
            console,
            hostname,
            stop_event,
            command_timeout=command_timeout,
            retry_attempts=retry_attempts,
            retry_delays=retry_delays,
        )
        self.primary_token = primary_token.strip()
        self.leader_token = fallback_token.strip()
        self.uses_legacy_fallback_token = False
        # The desktop worker removes token environment variables before handing
        # a session to glab. Reading them here anyway would make the direct API
        # and the CLI fallback authenticate as different people.
        self.allow_env_tokens = allow_env_tokens
        self._resolved_primary_token: str | None = None
        self._token_lookup_failed_until: float = 0.0
        self._token_lock = threading.Lock()
        self._direct_disabled = False
        self._pool: queue.LifoQueue[tuple[http.client.HTTPSConnection, float, float]] = queue.LifoQueue(
            maxsize=CONNECTION_POOL_SIZE
        )
        self._closed = False
        self._dns = _DnsResolver()
        # Certificate loading is comparatively expensive. Reuse one validated
        # context across all pooled HTTPS connections.
        self._ssl_context = ssl.create_default_context()

    @property
    def supports_parallel_approval_prefetch(self) -> bool:
        if self._direct_disabled:
            return False
        if self.primary_token or self._resolved_primary_token:
            return True
        return time.monotonic() >= self._token_lookup_failed_until

    def _token(self, use_leader: bool) -> str:
        if use_leader:
            if self.leader_token:
                return self.leader_token
            raise core.AutomationError("未配置备用审批账号")
        if self.primary_token:
            return self.primary_token
        with self._token_lock:
            if self._resolved_primary_token:
                return self._resolved_primary_token
            now = time.monotonic()
            if now < self._token_lookup_failed_until:
                raise _DirectUnavailable
            if self.stop_event is not None and self.stop_event.is_set():
                raise core.ProcessingStopped("监听正在停止，未读取 GitLab 凭据")
            if self.allow_env_tokens:
                for name in ("GITLAB_TOKEN", "GITLAB_ACCESS_TOKEN", "OAUTH_TOKEN"):
                    value = os.environ.get(name, "").strip()
                    if value:
                        self._resolved_primary_token = value
                        return value
            env = None if self.allow_env_tokens else self.environment(False)
            try:
                completed = subprocess.run(
                    [
                        self.executable,
                        "config",
                        "get",
                        "token",
                        "--host",
                        self.hostname,
                    ],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    env=env,
                    timeout=min(30, max(5, self.command_timeout)),
                    check=False,
                )
            except (OSError, subprocess.SubprocessError) as error:
                self._token_lookup_failed_until = time.monotonic() + TOKEN_NEGATIVE_CACHE_SECONDS
                raise _DirectUnavailable from error
            token = (completed.stdout or "").strip()
            if completed.returncode != 0 or not token:
                # When glab stores credentials in macOS Keychain, config get
                # token returns empty. Cache this miss so subsequent API calls
                # do not spawn a doomed subprocess on every request.
                self._token_lookup_failed_until = time.monotonic() + TOKEN_NEGATIVE_CACHE_SECONDS
                self.console.debug("未在 glab 配置中发现可读 Token，后续将直接复用 glab 执行")
                raise _DirectUnavailable
            self._resolved_primary_token = token
            self.console.debug("已复用 glab 登录凭据启用快速 GitLab API")
            return token

    def _direct_timeout(self, limit: int = DIRECT_TIMEOUT_LIMIT_SECONDS) -> float:
        return float(max(1, min(self.command_timeout, limit)))

    def _connection(self) -> http.client.HTTPSConnection:
        mono_now = time.monotonic()
        wall_now = time.time()
        while True:
            try:
                connection, last_mono, last_wall = self._pool.get_nowait()
            except queue.Empty:
                break
            if (
                not self._closed
                and connection.sock is not None
                and mono_now - last_mono <= KEEPALIVE_IDLE_SECONDS
                and wall_now - last_wall <= KEEPALIVE_IDLE_SECONDS
            ):
                return connection
            self._close_connection(connection)
        connection = _BoundedHTTPSConnection(
            self.hostname,
            timeout=self._direct_timeout(),
            context=self._ssl_context,
            resolver=self._dns,
        )
        try:
            connection.connect()
            if connection.sock is not None:
                connection.sock.setsockopt(
                    socket.IPPROTO_TCP,
                    socket.TCP_NODELAY,
                    1,
                )
        except Exception:
            self._close_connection(connection)
            raise
        return connection

    def _return_connection(self, connection: http.client.HTTPSConnection) -> None:
        if self._closed or not isinstance(connection, _BoundedHTTPSConnection):
            return
        if connection.sock is None:
            self._close_connection(connection)
            return
        try:
            self._pool.put_nowait((connection, time.monotonic(), time.time()))
        except queue.Full:
            self._close_connection(connection)

    @staticmethod
    def _close_connection(connection: http.client.HTTPSConnection) -> None:
        try:
            connection.close()
        except OSError:
            pass

    def _drop_connection(self, connection: http.client.HTTPSConnection | None = None) -> None:
        if connection is not None:
            self._close_connection(connection)

    def _drain_pool(self) -> None:
        while True:
            try:
                connection, _mono, _wall = self._pool.get_nowait()
            except queue.Empty:
                break
            self._close_connection(connection)

    def reset_network_state(self) -> None:
        """Drop pooled sockets and DNS cache after macOS sleep/wake or VPN switch."""
        self._drain_pool()
        self._dns.invalidate()
        with self._token_lock:
            self._token_lookup_failed_until = 0.0

    def close(self) -> None:
        self._closed = True
        self._drain_pool()
        self._dns.close()

    def _perform(
        self,
        method: str,
        path: str,
        body: bytes | None,
        headers: Mapping[str, str],
        timeout: float | None = None,
    ) -> tuple[int, bytes, Mapping[str, str]]:
        connection = self._connection()
        sock = getattr(connection, "sock", None)
        original_timeout = sock.gettimeout() if sock is not None else None
        if timeout is not None and sock is not None:
            sock.settimeout(timeout)
        reusable = False
        try:
            connection.request(method, path, body=body, headers=dict(headers))
            response = connection.getresponse()
            status = int(response.status)
            raw = response.read(MAX_RESPONSE_BYTES + 1)
            response_headers = {
                str(key).lower(): str(value)
                for key, value in response.getheaders()
            }
            if len(raw) <= MAX_RESPONSE_BYTES and not response.will_close:
                reusable = True
            return status, raw, response_headers
        except BaseException:
            # The HTTP state machine is only trustworthy after a complete
            # response. Any interruption leaves the pooled socket unusable.
            self._drop_connection(connection)
            raise
        finally:
            if reusable:
                sock = getattr(connection, "sock", None)
                if timeout is not None and original_timeout is not None and sock is not None:
                    try:
                        sock.settimeout(original_timeout)
                    except OSError:
                        reusable = False
            if reusable:
                self._return_connection(connection)
            else:
                self._drop_connection(connection)

    def _request_once(
        self,
        method: str,
        endpoint: str,
        description: str,
        *,
        use_leader: bool,
        fields: Mapping[str, str] | None = None,
        timeout: float | None = None,
    ) -> tuple[Any, Mapping[str, str]]:
        if self._direct_disabled:
            raise _DirectUnavailable
        if self.stop_event is not None and self.stop_event.is_set():
            raise core.ProcessingStopped(f"监听正在停止，未执行{description}")
        token = self._token(use_leader)
        data = urllib.parse.urlencode(fields).encode() if fields else None
        headers = {
            "Accept": "application/json",
            "PRIVATE-TOKEN": token,
            "User-Agent": "LeapKoi",
        }
        if data is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        # A kept-alive socket can be closed by the server between requests.
        # GETs are retried by the caller; writes are not, so rebuild the
        # connection and try a write once more when the request never got a
        # response. Approve and merge are idempotent for the same SHA.
        attempts = 1 if method.upper() == "GET" else 2
        for attempt in range(attempts):
            try:
                status, raw, response_headers = self._perform(
                    method,
                    f"/api/v4/{endpoint.lstrip('/')}",
                    data,
                    headers,
                    timeout=timeout,
                )
                break
            except (UnicodeEncodeError, ValueError) as error:
                raise core.AutomationError(
                    f"{description}失败：GitLab Token 包含无效字符",
                    retryable=False,
                ) from error
            except (ssl.SSLError, ssl.CertificateError) as error:
                self._direct_disabled = True
                self._drain_pool()
                self.console.debug("GitLab 直连 TLS 校验不可用，回退到 glab")
                raise _DirectUnavailable from error
            except (TimeoutError, socket.timeout) as error:
                self._dns.invalidate()
                raise core.AutomationError(
                    f"{description}失败：请求超时",
                    str(error),
                    retryable=True,
                ) from error
            except (
                OSError,
                http.client.HTTPException,
                ConnectionResetError,
                BrokenPipeError,
            ) as error:
                # The address may have changed with a VPN transition; do not
                # keep reconnecting to a stale answer.
                self._dns.invalidate()
                if attempt + 1 < attempts:
                    self.console.debug(f"{description}的连接已断开，重建后重试一次")
                    continue
                raise core.AutomationError(
                    f"{description}失败：临时网络故障",
                    str(error),
                    retryable=True,
                ) from error

        if status < 200 or status >= 300:
            if status == 401 and not use_leader and not self.primary_token:
                with self._token_lock:
                    self._resolved_primary_token = None
            raise self._http_error(
                description,
                status,
                raw.decode("utf-8", "replace"),
            )
        if len(raw) > MAX_RESPONSE_BYTES:
            raise core.AutomationError(f"{description}返回内容过大")
        if not raw.strip():
            return None, response_headers
        try:
            return json.loads(raw), response_headers
        except json.JSONDecodeError as error:
            detail = raw.decode("utf-8", "replace")
            raise core.AutomationError(
                f"{description}返回了无法识别的数据",
                core.compact_error_detail(detail),
            ) from error

    @staticmethod
    def _http_error(
        description: str,
        status: int,
        body: str,
    ) -> core.AutomationError:
        lowered = body.lower()
        if status == 401:
            reason, retryable = "认证失败", False
        elif status == 403:
            reason, retryable = "权限不足", False
        elif status == 404:
            reason, retryable = "MR 不存在或当前账号无权访问", False
        elif status == 405:
            reason, retryable = "合并请求失败", False
        elif status == 409:
            reason, retryable = "请求冲突", False
        elif status == 429:
            reason, retryable = "服务端限流", True
        elif status in (400, 422):
            if "sha" in lowered and any(
                word in lowered for word in ("does not match", "mismatch", "changed")
            ):
                reason = "代码版本已经变化"
            elif "conflict" in lowered or "cannot be merged" in lowered:
                reason = "合并请求存在冲突或当前不可合并"
            else:
                reason = "请求参数或当前状态不合法"
            retryable = False
        elif status >= 500:
            reason, retryable = "GitLab 服务暂时不可用", True
        else:
            reason, retryable = "请求失败", False
        detail = core.compact_error_detail(body)
        message = f"{description}失败：{reason}（HTTP {status}）"
        if detail:
            message += f"；返回信息：{detail}"
        return core.AutomationError(message, detail or f"HTTP {status}", retryable=retryable)

    def _read(
        self,
        method: str,
        endpoint: str,
        description: str,
        *,
        use_leader: bool,
        fields: Mapping[str, str] | None = None,
        timeout: float | None = None,
        attempts: int | None = None,
    ) -> Any:
        def operation() -> Any:
            payload, _headers = self._request_once(
                method,
                endpoint,
                description,
                use_leader=use_leader,
                fields=fields,
                timeout=timeout,
            )
            return payload

        if method.upper() == "GET":
            return core.retry_operation(
                operation,
                console=self.console,
                description=description,
                stop_event=self.stop_event,
                attempts=self.retry_attempts if attempts is None else attempts,
                retry_delays=self.retry_delays,
            )
        return operation()

    def api(
        self,
        endpoint: str,
        description: str,
        use_leader: bool = False,
        *,
        attempts: int | None = None,
    ) -> Any:
        try:
            return self._read(
                "GET",
                endpoint,
                description,
                use_leader=use_leader,
                attempts=attempts,
            )
        except _DirectUnavailable:
            if attempts is None:
                return super().api(endpoint, description, use_leader)
            return super().api(endpoint, description, use_leader, attempts=attempts)

    def commit_count(self, ref: core.MRRef, use_leader: bool = False) -> int:
        try:
            description = f"查询 {ref.key} 提交数"
            count = 0
            page = "1"
            visited: set[str] = set()

            def load(current: str) -> tuple[Any, Mapping[str, str]]:
                return self._request_once(
                    "GET",
                    f"{ref.api_base}/commits?per_page=20&page={urllib.parse.quote(current)}",
                    description,
                    use_leader=use_leader,
                )

            while page:
                if page in visited:
                    raise core.AutomationError(f"{ref.key} 提交分页游标重复")
                first_page = not visited
                visited.add(page)
                payload, headers = core.retry_operation(
                    lambda current=page: load(current),
                    console=self.console,
                    description=description,
                    stop_event=self.stop_event,
                    attempts=self.retry_attempts,
                    retry_delays=self.retry_delays,
                )
                if not isinstance(payload, list):
                    raise core.AutomationError(f"{ref.key} 提交列表格式异常")
                if first_page:
                    # GitLab returns the total for the list even when the body
                    # has already been paginated. This is the common case and
                    # avoids extra round trips.
                    total = str(headers.get("x-total") or "").strip()
                    if total.isascii() and total.isdigit():
                        return int(total)
                count += len(payload)
                page = str(headers.get("x-next-page") or "").strip()
            return count
        except _DirectUnavailable:
            return super().commit_count(ref, use_leader)

    def approve(self, ref: core.MRRef, sha: str, use_leader: bool) -> None:
        try:
            self._read(
                "POST",
                f"{ref.api_base}/approve",
                f"审批 {ref.key}",
                use_leader=use_leader,
                fields={"sha": sha},
            )
        except _DirectUnavailable:
            super().approve(ref, sha, use_leader)

    def merge(
        self,
        ref: core.MRRef,
        sha: str,
        use_leader: bool,
    ) -> core.MRDetails | None:
        try:
            payload = self._read(
                "PUT",
                f"{ref.api_base}/merge",
                f"合并 {ref.key}",
                use_leader=use_leader,
                fields={"sha": sha},
                timeout=self._direct_timeout(DIRECT_WRITE_TIMEOUT_LIMIT_SECONDS),
            )
        except _DirectUnavailable:
            return super().merge(ref, sha, use_leader)
        if not isinstance(payload, dict):
            return None
        try:
            return self._parse_details(ref, payload)
        except core.AutomationError:
            return None
