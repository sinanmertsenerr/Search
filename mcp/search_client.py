"""Shared stdlib-only client library for Search's bench.sock Unix IPC.

Used by `mcp/search_mcp.py` (MCP server — full & Gemini profiles) and
`mcp/search_cli.py` (`sweb` CLI), and importable directly by Python automation
scripts ("Code Mode").

Zero external dependencies; Python 3.9+ compatible; lazy-imports heavy stdlib
modules (`concurrent.futures`, `difflib`, `mimetypes`, `subprocess`, `tempfile`,
`base64`) to minimize CLI cold-start latency.
"""

from __future__ import annotations

import errno
import json
import math
import os
import re
import select
import socket
import threading
import time
from typing import Any, Dict, Iterable, List, Optional, Pattern, Sequence, Tuple, Union

__all__ = [
    # Exceptions
    "Refused",
    "SearchTimeout",
    "SocketUnavailable",
    # Constants
    "DEFAULT_SOCKET",
    "DEFAULT_TIMEOUT",
    "BATCH_TIMEOUT",
    "PATIENCE",
    "MAX_UPLOAD_BYTES",
    "MAX_SLEEP_SECONDS",
    "MAX_PARALLEL_WORKERS",
    "SCROLL_TICK_PX",
    "DEFAULT_SPILL_THRESHOLD",
    "ALL_BATCH_VERBS",
    "VERB_ALIASES",
    "MUTATING_VERBS",
    "SETTLE_VERBS",
    "OBSERVE_MODES",
    # Transport & socket resolution
    "normalize_world",
    "resolve_socket",
    "connect",
    "ask_socket",
    "abort_request",
    # Shared helpers
    "normalize_step",
    "compile_regex_safe",
    "filter_viewport_lines",
    "truncate_text",
    "spill_output",
    "parse_read_page",
    "format_read_elements",
    "format_tab_line",
    "format_console_messages",
    "format_network_requests",
    "format_answer",
    "format_observation",
    "encode_upload_files",
    "SnapshotCache",
    # High-level client
    "SearchClient",
    "TabHandle",
]

DEFAULT_SOCKET = os.path.expanduser("~/Library/Application Support/Search/bench.sock")
DEFAULT_TIMEOUT = 30.0
BATCH_TIMEOUT = 170.0
PATIENCE = 10.0
MAX_UPLOAD_BYTES = 24_000_000
MAX_SLEEP_SECONDS = 30.0
MAX_PARALLEL_WORKERS = 12  # per browse call
# Share capacity for three default six-URL groups across MCP calls. Each
# audit reads the page in its own slot and can request two log workers.
_BROWSE_SLOTS = 18
SCROLL_TICK_PX = 100.0
MOBILE_VIEWPORT = (390.0, 844.0)
DEFAULT_SPILL_THRESHOLD = 24_000

_OFFSCREEN_FOOTER_RE = re.compile(r"^\(\d+ offscreen elements omitted\)$")

# Verbs accepted by normalize_step() and execute_batch().
# Matches every a.* verb in Sources/Search/Agent.swift (including v2 capture & sleep).
ALL_BATCH_VERBS = frozenset({
    "open",
    "close",
    "tabs",
    "navigate",
    "wait",
    "sleep",
    "read",
    "find",
    "text",
    "js",
    "click",
    "hover",
    "type",
    "fill",
    "key",
    "scroll",
    "focus",
    "drag",
    "shot",
    "capture",
    "console",
    "network",
    "resize",
    "show",
    "dialog",
    "dialogs",
    "upload",
})

VERB_ALIASES: Dict[str, str] = {
    "goto": "navigate",
    "nav": "navigate",
    "eval": "js",
    "screenshot": "shot",
    "som": "capture",
    "snap": "read",
    "diff": "read",
    "reader": "text",
    "scroll_to": "scroll",
    "left_click": "click",
    "double_click": "click",
    "triple_click": "click",
    "right_click": "click",
    "left_click_drag": "drag",
}

_CLICK_ALIAS_BUTTONS: Dict[str, str] = {
    "left_click": "left",
    "double_click": "double",
    "triple_click": "triple",
    "right_click": "right",
}

MUTATING_VERBS = frozenset({
    "click",
    "hover",
    "type",
    "fill",
    "key",
    "scroll",
    "focus",
    "drag",
    "wait",
    "sleep",
    "resize",
    "show",
    "dialog",
    "close",
    "upload",
})

# Interactive verbs supporting optional `settle: bool` (Agent.swift settled() skip).
SETTLE_VERBS = frozenset({"click", "type", "key", "drag"})

# Verbs supporting semantic targeting (`match`, `role`, `nth`, `exact`, `waitMs`).
SEMANTIC_VERBS = frozenset({"click", "fill", "type", "hover", "focus", "scroll", "upload", "shot"})

# Verbs supporting normalized 0..1000 coordinates (`norm` / `toNorm`).
NORM_VERBS = frozenset({"click", "hover", "drag", "scroll", "type"})

# Verbs supporting fused `observe` snapshots.
OBSERVE_VERBS = frozenset({"click", "fill", "type", "key", "navigate", "scroll"})

OBSERVE_MODES = frozenset({
    "none",
    "diff",
    "viewport",
    "all",
    "text",
    "reader",
    "audit",
    "shot",
    "capture",
})

_NATIVE_VERB_MAP: Dict[str, str] = {
    v: f"a.{v}" for v in ALL_BATCH_VERBS
}


# MARK: - Exceptions


class Refused(Exception):
    """Search refused a command or client parameters were invalid."""


class SearchTimeout(Refused):
    """Search did not respond before the socket timeout elapsed."""


class SocketUnavailable(Refused):
    """Search's bench.sock is unavailable or connection failed."""


# MARK: - Active Request Cancellation Registry & Keepalive Pool


class _ActiveSockets:
    """Thread-safe registry of in-flight bench.sock sockets keyed by cancel/req id."""

    def __init__(self) -> None:
        self._lock = threading.Condition()
        self._by_key: Dict[str, set[socket.socket]] = {}
        self._aborted: set = set()

    def register(self, key: str, sock: socket.socket) -> bool:
        """Register `sock` under `key`. Returns False if `key` was already aborted."""
        with self._lock:
            if key in self._aborted:
                return False
            self._by_key.setdefault(key, set()).add(sock)
            return True

    def unregister(self, key: str, sock: socket.socket) -> None:
        with self._lock:
            sockets = self._by_key.get(key)
            if sockets:
                sockets.discard(sock)
                if not sockets:
                    del self._by_key[key]

    def clear_aborted(self, key: str) -> None:
        with self._lock:
            self._aborted.discard(key)

    def is_aborted(self, key: str) -> bool:
        with self._lock:
            return key in self._aborted

    def sleep(self, seconds: float, key: Optional[str]) -> None:
        if key is None:
            time.sleep(seconds)
            return
        with self._lock:
            if self._lock.wait_for(lambda: key in self._aborted, timeout=seconds):
                raise Refused("request cancelled")

    @staticmethod
    def _shutdown(sockets: Iterable[socket.socket]) -> None:
        # On Darwin, wake recv with shutdown. Only the owning thread closes the fd.
        for sock in sockets:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def abort(self, key: str) -> bool:
        with self._lock:
            self._aborted.add(key)
            sockets = self._by_key.pop(key, set())
            self._lock.notify_all()
        self._shutdown(sockets)
        return bool(sockets)

    def abort_all(self) -> int:
        with self._lock:
            sockets = [sock for group in self._by_key.values() for sock in group]
            self._aborted.update(self._by_key)
            self._by_key.clear()
            self._lock.notify_all()
        self._shutdown(sockets)
        return len(sockets)


_ACTIVE_SOCKETS = _ActiveSockets()
_REQ_SEQ_LOCK = threading.Lock()
_REQ_SEQ = 0


def _next_req_id() -> str:
    global _REQ_SEQ
    with _REQ_SEQ_LOCK:
        _REQ_SEQ += 1
        return f"r{_REQ_SEQ:x}"


def abort_request(cancel_key: str) -> bool:
    """Abort an in-flight `ask_socket` / `SearchClient` call by closing its Unix socket."""
    return _ACTIVE_SOCKETS.abort(str(cancel_key))


def _socket_peer_closed(sock: socket.socket) -> bool:
    """Non-blocking probe: returns True if the peer already sent EOF or socket errored."""
    try:
        r, _, _ = select.select([sock], [], [], 0.0)
        if not r:
            return False
        peek = sock.recv(1, socket.MSG_PEEK | getattr(socket, "MSG_DONTWAIT", 0))
        return len(peek) == 0
    except OSError as exc:
        if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
            return False
        return True


class _SocketPool:
    """Thread-safe bounded pool of keepalive AF_UNIX connections keyed by socket path."""

    def __init__(self, max_size: int = 8, max_idle_s: float = 30.0) -> None:
        self._lock = threading.Lock()
        self._max_size = max_size
        self._max_idle_s = max_idle_s
        self._idle: Dict[str, List[Tuple[socket.socket, float]]] = {}

    def acquire(self, socket_path: str, timeout: float) -> Optional[socket.socket]:
        now = time.monotonic()
        stale: List[socket.socket] = []
        chosen: Optional[socket.socket] = None
        with self._lock:
            bucket = self._idle.get(socket_path)
            while bucket:
                sock, ts = bucket.pop()
                if (now - ts) > self._max_idle_s:
                    stale.append(sock)
                    continue
                if _socket_peer_closed(sock):
                    stale.append(sock)
                    continue
                chosen = sock
                break
            if bucket is not None and not bucket:
                self._idle.pop(socket_path, None)
        for s in stale:
            try:
                s.close()
            except OSError:
                pass
        if chosen is not None:
            try:
                chosen.settimeout(timeout)
            except OSError:
                try:
                    chosen.close()
                except OSError:
                    pass
                return None
        return chosen

    def release(self, socket_path: str, sock: socket.socket) -> None:
        if _socket_peer_closed(sock):
            try:
                sock.close()
            except OSError:
                pass
            return
        evicted: Optional[socket.socket] = None
        with self._lock:
            bucket = self._idle.setdefault(socket_path, [])
            if len(bucket) >= self._max_size:
                evicted, _ = bucket.pop(0)
            bucket.append((sock, time.monotonic()))
        if evicted is not None:
            try:
                evicted.close()
            except OSError:
                pass

    def close_all(self) -> None:
        with self._lock:
            all_socks = [s for bucket in self._idle.values() for s, _ in bucket]
            self._idle.clear()
        for s in all_socks:
            try:
                s.close()
            except OSError:
                pass


# MARK: - Transport & Socket Resolution


def normalize_world(world: Optional[str]) -> Optional[str]:
    """Normalize a Search world name to match Store.swift / ./bench rules."""
    if world is None:
        return None
    raw = str(world).strip().lower()
    if not raw:
        return None
    cleaned = "".join(c for c in raw if c.isascii() and (c.isalnum() or c == "-"))
    if cleaned in ("", "1", "test"):
        return "test"
    return cleaned


def resolve_socket(world: Optional[str] = None, socket_path: Optional[str] = None) -> str:
    """Resolve Search's Unix domain socket path.

    Priority:
      1. Explicit `socket_path`
      2. `SEARCH_SOCKET` or `SEARCH_BENCH_SOCK` env var
      3. Explicit `world` > `SEARCH_WORLD` env > `SEARCH_PROBE` env
         -> `~/Library/Application Support/Search (<world>)/bench.sock`
      4. Default: `~/Library/Application Support/Search/bench.sock`
    """
    if socket_path:
        return os.path.expanduser(socket_path)
    env_sock = os.environ.get("SEARCH_SOCKET", "").strip() or os.environ.get("SEARCH_BENCH_SOCK", "").strip()
    if env_sock:
        return os.path.expanduser(env_sock)

    resolved_world: Optional[str] = None
    if world is not None and str(world).strip():
        resolved_world = normalize_world(world)
    else:
        env_world = os.environ.get("SEARCH_WORLD", "").strip()
        if env_world:
            resolved_world = normalize_world(env_world)
        elif "SEARCH_PROBE" in os.environ:
            probe = os.environ.get("SEARCH_PROBE", "").strip()
            resolved_world = normalize_world(probe) or "test"

    if resolved_world:
        return os.path.expanduser(f"~/Library/Application Support/Search ({resolved_world})/bench.sock")
    return DEFAULT_SOCKET


def _is_default_socket(socket_path: str, world: Optional[str]) -> bool:
    if world is not None and str(world).strip():
        return False
    if os.environ.get("SEARCH_SOCKET", "").strip() or os.environ.get("SEARCH_BENCH_SOCK", "").strip():
        return False
    if os.environ.get("SEARCH_WORLD", "").strip():
        return False
    if "SEARCH_PROBE" in os.environ:
        return False
    return os.path.abspath(os.path.expanduser(socket_path)) == os.path.abspath(DEFAULT_SOCKET)


def _try_connect_once(socket_path: str, timeout: float) -> socket.socket:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(socket_path)
        return sock
    except Exception:
        sock.close()
        raise


def _search_process_running() -> Optional[bool]:
    """Return True if Search is running, False if confirmed absent, None if sandbox blocks pgrep."""
    import subprocess

    try:
        proc = subprocess.run(
            ["pgrep", "-x", "Search"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            timeout=2.0,
            check=False,
        )
        if proc.returncode == 0:
            return True
        err = (proc.stderr or "").lower()
        if "sysmon" in err or "not permitted" in err or "cannot get process list" in err:
            return None
        return False
    except Exception:
        return None


def connect(
    socket_path: str,
    timeout: float = DEFAULT_TIMEOUT,
    auto_launch: bool = True,
    world: Optional[str] = None,
) -> socket.socket:
    """Connect to Search's AF_UNIX socket, optionally launching Search.app once.

    Fast path: single direct AF_UNIX connect (~0.01 ms on macOS).
    Auto-launch only runs when `auto_launch=True` AND targeting the default
    installed browser socket (never for custom sockets, test worlds, or when
    sandboxed process inspection is blocked).
    """
    path = os.path.expanduser(socket_path)
    try:
        return _try_connect_once(path, timeout)
    except (socket.timeout, TimeoutError) as exc:
        raise SearchTimeout(f"Timed out connecting to Search socket ({path}): {exc}") from exc
    except PermissionError as exc:
        raise SocketUnavailable(f"Permission denied connecting to Search socket ({path}): {exc}") from exc
    except (FileNotFoundError, ConnectionRefusedError) as first_err:
        if not auto_launch or not _is_default_socket(path, world):
            raise SocketUnavailable(
                "Search isn't listening. Open Search and turn on Settings › General › "
                "“Let AI agents use Search” (or “Let Claude use Search”)."
            ) from first_err
        running = _search_process_running()
        if running is True:
            raise SocketUnavailable(
                "Search is running but isn't listening. Turn on Settings › General › "
                "“Let AI agents use Search” (or “Let Claude use Search”)."
            ) from first_err
        if running is None:
            # Sandboxed environment blocked `pgrep`; fail fast instead of stalling 10s.
            raise SocketUnavailable(
                "Search isn't listening (and process check is sandboxed). Open Search and turn on "
                "Settings › General › “Let AI agents use Search”."
            ) from first_err

        import subprocess

        try:
            subprocess.run(
                ["open", "-g", "-b", "com.officecommun.search"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5.0,
                check=False,
            )
        except Exception as exc:
            raise SocketUnavailable(f"Could not launch Search.app: {exc}") from exc

        launch_budget = min(10.0, max(0.5, float(timeout)))
        deadline = time.monotonic() + launch_budget
        delay = 0.015
        while time.monotonic() < deadline:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(delay, remaining))
            try:
                return _try_connect_once(path, timeout)
            except (FileNotFoundError, ConnectionRefusedError):
                delay = min(delay * 1.8, 0.2)
            except (socket.timeout, TimeoutError) as exc:
                raise SearchTimeout(f"Timed out connecting to Search socket ({path}): {exc}") from exc
            except OSError as exc:
                raise SocketUnavailable(f"Search socket error ({path}): {exc}") from exc

        raise SocketUnavailable(
            "Search isn't listening. Open Search and turn on Settings › General › "
            "“Let AI agents use Search” (or “Let Claude use Search”)."
        ) from first_err
    except OSError as exc:
        raise SocketUnavailable(f"Search socket error ({path}): {exc}") from exc


def ask_socket(
    socket_path: str,
    cmd: Dict[str, Any],
    timeout: float = DEFAULT_TIMEOUT,
    auto_launch: bool = True,
    world: Optional[str] = None,
    check_ok: bool = False,
    from_tag: Optional[str] = None,
    *,
    keepalive: bool = False,
    req_id: Optional[str] = None,
    pool: Optional[_SocketPool] = None,
    cancel_key: Optional[str] = None,
) -> Dict[str, Any]:
    """Send one NDJSON command and return the decoded JSON reply dict.

    Supports optional persistent keepalive pooling (`keepalive=True` + `pool`)
    with automatic reconnect for replay-safe requests on stale connections,
    `req_id` correlation, and socket abort via `abort_request(cancel_key)`.
    """
    payload_obj = dict(cmd)
    if from_tag:
        payload_obj.setdefault("from", from_tag)
    use_keepalive = bool(keepalive and pool is not None)
    auto_req_id = False
    eff_req_id = req_id
    if use_keepalive:
        payload_obj.setdefault("keepalive", True)
        if eff_req_id is None and "req_id" not in payload_obj:
            eff_req_id = _next_req_id()
            auto_req_id = True
    if eff_req_id is not None:
        payload_obj.setdefault("req_id", str(eff_req_id))
    wire = (json.dumps(payload_obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")

    # A dropped reply does not mean the command failed. req_id correlates replies,
    # but Search does not deduplicate actions. Even read(diff) advances a baseline.
    verb = payload_obj.get("do")
    replay_safe = verb in ("a.tabs", "a.find", "a.text") or (
        verb in ("a.console", "a.network") and not payload_obj.get("clear")
    )
    exp_path = os.path.expanduser(socket_path)
    attempt = 0
    while True:
        if cancel_key is not None and _ACTIVE_SOCKETS.is_aborted(cancel_key):
            raise Refused("request cancelled")
        attempt += 1
        reused = False
        sock: Optional[socket.socket] = None
        if use_keepalive and pool is not None and attempt == 1:
            sock = pool.acquire(exp_path, timeout)
            if sock is not None:
                reused = True
        if sock is None:
            sock = connect(exp_path, timeout=timeout, auto_launch=auto_launch, world=world)

        if cancel_key is not None:
            if not _ACTIVE_SOCKETS.register(cancel_key, sock):
                try:
                    sock.close()
                except OSError:
                    pass
                raise Refused("request cancelled")

        buf = bytearray()
        nl_pos = -1
        keep_open_for_pool = False
        try:
            sock.sendall(wire)
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                search_from = len(buf)
                buf.extend(chunk)
                nl_pos = buf.find(b"\n", search_from)
                if nl_pos != -1:
                    break
            if (
                nl_pos != -1
                and nl_pos == len(buf) - 1
                and use_keepalive
                and (cancel_key is None or not _ACTIVE_SOCKETS.is_aborted(cancel_key))
            ):
                keep_open_for_pool = True
        except (socket.timeout, TimeoutError) as exc:
            if cancel_key is not None and _ACTIVE_SOCKETS.is_aborted(cancel_key):
                raise Refused("request cancelled") from exc
            raise SearchTimeout(f"Search didn't answer within {timeout:g}s") from exc
        except OSError as exc:
            if cancel_key is not None and _ACTIVE_SOCKETS.is_aborted(cancel_key):
                raise Refused("request cancelled") from exc
            if reused and replay_safe:
                continue
            raise SocketUnavailable(f"Search didn't answer ({exc}); outcome unknown, check before retrying") from exc
        finally:
            if cancel_key is not None:
                _ACTIVE_SOCKETS.unregister(cancel_key, sock)
            if keep_open_for_pool and pool is not None:
                pool.release(exp_path, sock)
            else:
                try:
                    sock.close()
                except OSError:
                    pass

        raw_line = bytes(buf[:nl_pos] if nl_pos != -1 else buf)
        if not raw_line.strip():
            if cancel_key is not None and _ACTIVE_SOCKETS.is_aborted(cancel_key):
                raise Refused("request cancelled")
            if reused and replay_safe:
                # Reused keepalive socket hit peer close before replying; transparently reconnect once.
                continue
            raise SocketUnavailable("Search closed connection without answering; outcome unknown, check before retrying")
        break

    try:
        decoded = json.loads(raw_line.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise Refused(f"invalid JSON from Search: {exc}") from exc
    if not isinstance(decoded, dict):
        raise Refused("Search returned non-object JSON reply")
    answer = decoded
    if eff_req_id is not None and "req_id" in answer:
        if str(answer["req_id"]) != str(eff_req_id):
            raise Refused(f"Search returned mismatched req_id (expected {eff_req_id}, got {answer['req_id']})")
        if auto_req_id:
            answer.pop("req_id", None)

    if check_ok and ("error" in answer or answer.get("ok") is False):
        raise Refused(str(answer.get("error") or "command failed"))
    return answer


# MARK: - Shared Helpers


def compile_regex_safe(pattern: Optional[str]) -> Optional[Pattern[str]]:
    """Compile a regex pattern, converting `re.error` into `Refused`."""
    if pattern is None:
        return None
    if not isinstance(pattern, str):
        raise Refused("pattern must be a string")
    try:
        return re.compile(pattern)
    except re.error as exc:
        raise Refused(f"invalid regex pattern {pattern!r}: {exc}") from exc


def encode_upload_files(
    paths: Sequence[str],
    max_bytes: int = MAX_UPLOAD_BYTES,
) -> List[Dict[str, str]]:
    """Read local file paths and base64-encode them for `a.upload`."""
    import base64
    import mimetypes

    if not paths:
        raise Refused("upload requires at least one file path")
    files: List[Dict[str, str]] = []
    total = 0
    for raw_path in paths:
        path = os.path.expanduser(str(raw_path))
        try:
            with open(path, "rb") as f:
                data = f.read()
        except OSError as exc:
            raise Refused(f"cannot read upload file {path}: {exc}") from exc
        total += len(data)
        if total > max_bytes:
            raise Refused(f"more than {max_bytes // 1_000_000} MB — upload fewer or smaller files")
        mime = mimetypes.guess_type(path)[0] or ""
        files.append({
            "name": os.path.basename(path),
            "type": mime,
            "data": base64.b64encode(data).decode("ascii"),
        })
    return files


def _parse_optional_bool(value: Any, label: str) -> Optional[bool]:
    """Validate an optional boolean, rejecting non-bool truthy/falsy values."""
    if value is None:
        return None
    if not isinstance(value, bool):
        raise Refused(f"{label} must be a boolean")
    return value


def _parse_finite_float(
    value: Any,
    label: str,
    *,
    min_value: Optional[float] = None,
    max_value: Optional[float] = None,
) -> float:
    """Validate a finite numeric float, rejecting bool, NaN, and +/-Inf."""
    if isinstance(value, bool):
        raise Refused(f"{label} must be a finite number, not bool")
    try:
        num = float(value)
    except (TypeError, ValueError) as exc:
        raise Refused(f"{label} must be a finite number") from exc
    if not math.isfinite(num):
        raise Refused(f"{label} must be a finite number")
    if min_value is not None and num < min_value:
        raise Refused(f"{label} must be >= {min_value:g}")
    if max_value is not None and num > max_value:
        raise Refused(f"{label} must be <= {max_value:g}")
    return num


def _parse_xy(value: Any, label: str) -> Tuple[float, float]:
    if not isinstance(value, (list, tuple)) or len(value) != 2:
        raise Refused(f"{label} must be a 2-element [x, y] list")
    return _parse_finite_float(value[0], f"{label}[0]"), _parse_finite_float(value[1], f"{label}[1]")


def _parse_norm_xy(value: Any, label: str) -> List[float]:
    if not isinstance(value, (list, tuple)) or len(value) != 2:
        raise Refused(f"{label} must be a 2-element [nx, ny] list in 0..1000")
    nx = _parse_finite_float(value[0], f"{label}[0]", min_value=0.0, max_value=1000.0)
    ny = _parse_finite_float(value[1], f"{label}[1]", min_value=0.0, max_value=1000.0)
    return [nx, ny]


def _parse_norm_region(value: Any, label: str) -> List[float]:
    if not isinstance(value, (list, tuple)) or len(value) != 4:
        raise Refused(f"{label} must be [x0, y0, x1, y1] in 0..1000")
    return [
        _parse_finite_float(v, f"{label}[{i}]", min_value=0.0, max_value=1000.0)
        for i, v in enumerate(value)
    ]


def _parse_observe(value: Any) -> Optional[str]:
    if value is None:
        return None
    if not isinstance(value, str):
        raise Refused("observe must be a string")
    mode = value.strip().lower()
    if not mode:
        return None
    if mode not in OBSERVE_MODES:
        raise Refused(f"invalid observe mode “{value}” (expected {'|'.join(sorted(OBSERVE_MODES))})")
    return mode


def _write_private_bytes(path: str, data: bytes) -> str:
    """Atomically write bytes to `path` at mode 0o600 (never world-readable)."""
    import tempfile

    out_path = os.path.abspath(os.path.expanduser(path))
    parent = os.path.dirname(out_path) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".search-tmp-", dir=parent)
    try:
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp_path, out_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return out_path


def spill_output(
    text: str,
    threshold: int = DEFAULT_SPILL_THRESHOLD,
    *,
    prefix: str = "gweb-out-",
) -> Tuple[str, Optional[str]]:
    """Spill oversized text to `/tmp/<prefix><pid>-<ts>.txt` (0600) and return preview."""
    if threshold <= 0 or len(text) <= threshold:
        return text, None

    ts = int(time.time() * 1000)
    pid = os.getpid()
    path: Optional[str] = None
    for attempt in range(100):
        suffix = "" if attempt == 0 else f"-{attempt}"
        candidate = f"/tmp/{prefix}{pid}-{ts}{suffix}.txt"
        try:
            fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            continue
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        path = candidate
        break

    if path is None:
        return text, None

    lines = text.splitlines()
    total_chars = len(text)
    total_lines = len(lines)
    head_budget = min(1200, max(120, threshold // 4))
    tail_budget = min(600, max(80, threshold // 8))

    head_preview = text[:head_budget].rstrip()
    tail_preview = text[-tail_budget:].lstrip() if total_chars > head_budget + tail_budget else ""
    omitted = max(0, total_chars - len(head_preview) - len(tail_preview))

    parts = [
        f"[output spilled to {path} — {total_chars} chars, {total_lines} lines (threshold {threshold})]",
        "--- head ---",
        head_preview,
    ]
    if tail_preview:
        parts.extend([
            f"--- ... {omitted} chars omitted (read or grep {path}) ... ---",
            "--- tail ---",
            tail_preview,
        ])
    return "\n".join(parts), path


def normalize_step(step: Dict[str, Any]) -> Dict[str, Any]:
    """Validate and translate a batch/CLI step into a normalized wire step.

    Returns a dict with:
      - `"_verb"`: canonical verb name (e.g. `"click"`, `"sleep"`, `"read"`, `"capture"`)
      - `"do"`: `"a.<verb>"` for every native Search command (including `"a.sleep"`)
      - `"_meta"`: optional client-side post-processing options stripped before sending.
    """
    if not isinstance(step, dict):
        raise Refused("batch step must be an object")
    s = dict(step)
    raw_verb = s.pop("do", None)
    if raw_verb is None:
        raw_verb = s.pop("cmd", None)
    if raw_verb is None:
        raw_verb = s.pop("action", None)
    if not isinstance(raw_verb, str) or not raw_verb.strip():
        raise Refused("batch step requires 'do' (or 'cmd'/'action')")

    raw_verb = raw_verb.strip()
    if raw_verb.startswith("a."):
        raw_verb = raw_verb[2:]

    click_button = _CLICK_ALIAS_BUTTONS.get(raw_verb)
    verb = VERB_ALIASES.get(raw_verb, raw_verb)
    if verb not in ALL_BATCH_VERBS:
        raise Refused(f"batch: unknown step “{raw_verb}”")

    # Strip unsafe/internal keys
    s.pop("world", None)
    if "tabId" in s and "id" not in s:
        tab_id = s.pop("tabId")
        if tab_id:
            s["id"] = tab_id
    else:
        s.pop("tabId", None)

    meta: Dict[str, Any] = {}

    # Alias pre-population
    if raw_verb == "reader":
        s.setdefault("mode", "reader")
    elif raw_verb == "diff":
        s.setdefault("diff", True)

    # Optional step flag
    if "optional" in s:
        opt_val = _parse_optional_bool(s["optional"], "optional")
        if opt_val:
            s["optional"] = True
        else:
            s.pop("optional", None)

    # Shared coordinate & target translations
    if "coordinate" in s and s["coordinate"] is not None:
        s["x"], s["y"] = _parse_xy(s.pop("coordinate"), "coordinate")
    else:
        s.pop("coordinate", None)

    if "to_coordinate" in s and s["to_coordinate"] is not None:
        s["toX"], s["toY"] = _parse_xy(s.pop("to_coordinate"), "to_coordinate")
    else:
        s.pop("to_coordinate", None)

    if "to_ref" in s:
        to_ref = s.pop("to_ref")
        if to_ref is not None and "toRef" not in s:
            s["toRef"] = to_ref

    if "modifiers" in s:
        mods = s.pop("modifiers")
        if mods is not None and "mods" not in s:
            s["mods"] = mods

    if click_button and "button" not in s:
        s["button"] = click_button

    # Normalized 0..1000 coordinates
    if "norm" in s and s["norm"] is not None:
        if verb not in NORM_VERBS:
            raise Refused(f"{verb} step does not support 'norm'")
        s["norm"] = _parse_norm_xy(s["norm"], "norm")
    else:
        s.pop("norm", None)

    if "to_norm" in s:
        tn = s.pop("to_norm")
        if tn is not None and "toNorm" not in s:
            s["toNorm"] = tn
    if "toNorm" in s and s["toNorm"] is not None:
        if verb != "drag":
            raise Refused(f"{verb} step does not support 'toNorm'")
        s["toNorm"] = _parse_norm_xy(s["toNorm"], "toNorm")
    else:
        s.pop("toNorm", None)

    # Semantic targeting fields (`match`, `role`, `nth`, `exact`, `waitMs`)
    if "wait_ms" in s:
        wm = s.pop("wait_ms")
        if wm is not None and "waitMs" not in s:
            s["waitMs"] = wm
    if "waitMs" in s and s["waitMs"] is not None:
        s["waitMs"] = int(_parse_finite_float(s["waitMs"], "waitMs", min_value=0.0))
    else:
        s.pop("waitMs", None)
    if "nth" in s and s["nth"] is not None:
        if isinstance(s["nth"], bool):
            raise Refused("nth must be an integer")
        s["nth"] = int(s["nth"])
    else:
        s.pop("nth", None)
    if "exact" in s:
        ex = _parse_optional_bool(s["exact"], "exact")
        if ex is None:
            s.pop("exact", None)
        else:
            s["exact"] = ex

    # Observe fusion
    if "observe" in s:
        obs = _parse_observe(s["observe"])
        if obs is None:
            s.pop("observe", None)
        elif verb not in OBSERVE_VERBS:
            raise Refused(f"{verb} step does not support 'observe'")
        else:
            s["observe"] = obs

    if "settle" in s:
        settle_val = _parse_optional_bool(s["settle"], "settle")
        if settle_val is None:
            s.pop("settle", None)
        elif verb not in SETTLE_VERBS:
            raise Refused(f"{verb} step does not support 'settle' (only click, type, key, drag)")
        else:
            s["settle"] = settle_val

    # Distinguish sleep from a.wait
    if verb == "sleep":
        dur = s.pop("seconds", s.pop("duration", None))
        if dur is None:
            dur = 1.0
        secs = _parse_finite_float(dur, "sleep seconds", min_value=0.0)
        return {"do": "a.sleep", "_verb": "sleep", "seconds": min(MAX_SLEEP_SECONDS, secs), "_meta": meta}

    if verb == "wait":
        has_condition = any(s.get(k) for k in ("selector", "text", "idle", "load", "gone", "url"))
        has_duration = ("duration" in s and s["duration"] is not None) or (
            "seconds" in s and s["seconds"] is not None
        )
        if not has_condition and has_duration:
            dur = s.pop("duration", s.pop("seconds", 1.0))
            secs = _parse_finite_float(dur, "wait seconds", min_value=0.0)
            return {"do": "a.sleep", "_verb": "sleep", "seconds": min(MAX_SLEEP_SECONDS, secs), "_meta": meta}
        s.pop("load", None)
        if "gone" in s:
            gv = _parse_optional_bool(s["gone"], "wait gone")
            if gv:
                s["gone"] = True
            else:
                s.pop("gone", None)
        if "duration" in s and "seconds" not in s and s["duration"] is not None:
            s["seconds"] = _parse_finite_float(s.pop("duration"), "wait seconds", min_value=0.0)
        elif "seconds" in s and s["seconds"] is not None:
            s["seconds"] = _parse_finite_float(s["seconds"], "wait seconds", min_value=0.0)

    elif verb == "scroll":
        direction = s.pop("scroll_direction", s.pop("direction", None))
        amount = s.pop("scroll_amount", s.pop("amount", None))
        if direction is not None:
            direction_low = str(direction).lower()
            if direction_low not in ("up", "down", "left", "right"):
                raise Refused(f"scroll: invalid direction “{direction}”")
            ticks = 3.0 if amount is None else _parse_finite_float(amount, "scroll amount")
            px = ticks * SCROLL_TICK_PX
            s.setdefault("dx", {"left": -px, "right": px}.get(direction_low, 0.0))
            s.setdefault("dy", {"up": -px, "down": px}.get(direction_low, 0.0))
        elif amount is not None and "dx" not in s and "dy" not in s:
            s["dy"] = _parse_finite_float(amount, "scroll amount") * SCROLL_TICK_PX

    elif verb == "key":
        keys_val = s.get("keys")
        if not keys_val:
            for alt in ("text", "key"):
                if s.get(alt):
                    keys_val = s.pop(alt)
                    break
        else:
            s.pop("text", None)
            s.pop("key", None)
        if not isinstance(keys_val, str) or not keys_val.strip():
            raise Refused("key step requires non-empty 'keys' (or 'text'/'key')")
        s["keys"] = keys_val
        if "repeat" in s and s["repeat"] is not None:
            s["repeat"] = int(s["repeat"])

    elif verb == "js":
        if "js" in s and "code" not in s:
            s["code"] = s.pop("js")
        if not isinstance(s.get("code"), str) or not s["code"].strip():
            raise Refused("js step requires non-empty 'code'")
        if "max_chars" in s:
            meta["max_chars"] = s.pop("max_chars")
        if "maxChars" in s:
            meta["max_chars"] = s.pop("maxChars")

    elif verb == "open":
        if not s.get("url"):
            s["url"] = "about:blank"
        if "wait" in s:
            wait_val = _parse_optional_bool(s["wait"], "open wait")
            if wait_val is False:
                s["wait"] = False
            else:
                s.pop("wait", None)
        if s.get("mobile") and "width" not in s and "height" not in s:
            s["width"], s["height"] = MOBILE_VIEWPORT
        if "width" in s and s["width"] is not None:
            s["width"] = _parse_finite_float(s["width"], "open width", min_value=1.0)
        if "height" in s and s["height"] is not None:
            s["height"] = _parse_finite_float(s["height"], "open height", min_value=1.0)
        if "seconds" in s and s["seconds"] is not None:
            s["seconds"] = _parse_finite_float(s["seconds"], "open seconds", min_value=0.0)

    elif verb == "navigate":
        if not isinstance(s.get("url"), str) or not s["url"].strip():
            raise Refused("navigate step requires 'url'")
        if "wait" in s:
            wait_val = _parse_optional_bool(s["wait"], "navigate wait")
            if wait_val is False:
                s["wait"] = False
            else:
                s.pop("wait", None)
        if "seconds" in s and s["seconds"] is not None:
            s["seconds"] = _parse_finite_float(s["seconds"], "navigate seconds", min_value=0.0)

    elif verb == "read":
        if "selector" in s:
            sel = s["selector"]
            if sel is None:
                s.pop("selector", None)
            elif not isinstance(sel, str) or not sel.strip():
                raise Refused("read selector must be a non-empty string")
        if "max_items" in s and "max" not in s:
            max_items = s.pop("max_items")
            if max_items is not None:
                s["max"] = int(max_items)
        if "diff" in s:
            diff_b = bool(s["diff"])
            meta["diff"] = diff_b
            if diff_b:
                s["diff"] = True
            else:
                s.pop("diff", None)
        vp = None
        if "viewport_only" in s:
            vp = bool(s.pop("viewport_only"))
        if "viewportOnly" in s:
            vp = bool(s["viewportOnly"])
        if vp is not None:
            meta["viewport_only"] = vp
            if vp:
                s["viewportOnly"] = True
            else:
                s.pop("viewportOnly", None)
        if "compact" in s:
            comp = bool(s["compact"])
            meta["compact"] = comp
            if comp:
                s["compact"] = True
                meta["viewport_only"] = True
            else:
                s.pop("compact", None)
        if "coords" in s and s["coords"] is not None:
            c_val = _parse_optional_bool(s["coords"], "read coords")
            s["coords"] = c_val
            meta["coords"] = c_val

    elif verb == "find":
        if not isinstance(s.get("query"), str) or not s["query"].strip():
            raise Refused("find step requires 'query'")
        if "max_items" in s and "max" not in s:
            max_items = s.pop("max_items")
            if max_items is not None:
                s["max"] = int(max_items)

    elif verb == "text":
        if "mode" in s and s["mode"] is not None:
            m = str(s["mode"]).strip().lower()
            if m not in ("text", "reader"):
                raise Refused(f"text: invalid mode “{s['mode']}” (expected text|reader)")
            s["mode"] = m
        if "max_chars" in s:
            max_chars = s.pop("max_chars")
            if max_chars is not None:
                s.setdefault("max", int(max_chars))
                meta["max_chars"] = int(max_chars)
        if "maxChars" in s:
            max_chars = s.pop("maxChars")
            if max_chars is not None:
                s.setdefault("max", int(max_chars))
                meta["max_chars"] = int(max_chars)

    elif verb == "fill":
        if not (s.get("ref") or s.get("selector") or s.get("match")):
            raise Refused("fill step requires 'ref', 'selector', or 'match'")
        if "value" not in s:
            raise Refused("fill step requires 'value'")

    elif verb == "type":
        if "text" not in s:
            raise Refused("type step requires 'text'")
        s["text"] = str(s["text"])

    elif verb == "resize":
        if "width" not in s or "height" not in s:
            raise Refused("resize step requires 'width' and 'height'")
        s["width"] = _parse_finite_float(s["width"], "resize width", min_value=1.0)
        s["height"] = _parse_finite_float(s["height"], "resize height", min_value=1.0)

    elif verb in ("shot", "capture"):
        if "region_norm" in s:
            rn = s.pop("region_norm")
            if rn is not None and "regionNorm" not in s:
                s["regionNorm"] = rn
        if "regionNorm" in s and s["regionNorm"] is not None:
            s["regionNorm"] = _parse_norm_region(s["regionNorm"], "regionNorm")
            s.pop("ref", None)
        if "region" in s and s["region"] is not None:
            region = s.pop("region")
            if not isinstance(region, (list, tuple)) or len(region) != 4:
                raise Refused("shot region must be [x0, y0, x1, y1]")
            x0, y0, x1, y1 = (_parse_finite_float(v, "shot region") for v in region)
            s.update(x=min(x0, x1), y=min(y0, y1), w=abs(x1 - x0), h=abs(y1 - y0))
            s.pop("ref", None)
        if "scale" in s and s["scale"] is not None:
            s["scale"] = _parse_finite_float(s["scale"], "shot scale", min_value=0.01)
        if "quality" in s and s["quality"] is not None:
            s["quality"] = _parse_finite_float(s["quality"], "shot quality", min_value=0.01)
        if "max_dim" in s:
            md = s.pop("max_dim")
            if md is not None and "maxDim" not in s:
                s["maxDim"] = md
        if "maxDim" in s and s["maxDim"] is not None:
            s["maxDim"] = int(_parse_finite_float(s["maxDim"], "maxDim", min_value=64.0))
        if "format" in s and s["format"] is not None:
            fmt = str(s["format"]).strip().lower()
            if fmt not in ("jpeg", "jpg", "webp"):
                raise Refused(f"shot: invalid format “{s['format']}” (expected jpeg|webp)")
            s["format"] = "jpeg" if fmt == "jpg" else fmt
        if "annotate" in s and s["annotate"] is not None:
            s["annotate"] = _parse_optional_bool(s["annotate"], "annotate")
        if "viewport_only" in s:
            s["viewportOnly"] = bool(s.pop("viewport_only"))
        if "inline" in s:
            meta["inline"] = bool(s.pop("inline"))
        if "path" in s and s["path"]:
            expanded = os.path.abspath(os.path.expanduser(str(s["path"])))
            meta["path"] = expanded
            s["path"] = expanded

    elif verb == "console":
        for k in ("pattern", "only_errors", "onlyErrors", "limit"):
            if k in s:
                meta[k] = s.pop(k)
        if "onlyErrors" in meta and "only_errors" not in meta:
            meta["only_errors"] = bool(meta.pop("onlyErrors"))
        if meta.get("pattern"):
            compile_regex_safe(meta["pattern"])
        if "clear" in s:
            s["clear"] = bool(s["clear"])

    elif verb == "network":
        for k in ("pattern", "failed_only", "onlyFailed", "limit"):
            if k in s:
                meta[k] = s.pop(k)
        if "onlyFailed" in meta and "failed_only" not in meta:
            meta["failed_only"] = bool(meta.pop("onlyFailed"))
        if meta.get("pattern"):
            compile_regex_safe(meta["pattern"])
        if "clear" in s:
            s["clear"] = bool(s["clear"])

    elif verb == "dialog":
        action = s.pop("action", None)
        if action is not None:
            act = str(action).strip().lower()
            if act in ("list", "get", "read"):
                verb = "dialogs"
            elif act in ("dismiss", "cancel", "reject", "no", "false"):
                s["accept"] = False
            elif act in ("accept", "ok", "yes", "true"):
                s["accept"] = True
            else:
                raise Refused(f"dialog: unknown action “{action}”")
        elif "accept" not in s and "text" not in s:
            verb = "dialogs"
        else:
            s["accept"] = bool(s.get("accept", True))
        if verb == "dialog" and s.get("text") is not None:
            s["text"] = str(s["text"])

    elif verb == "upload":
        if "paths" in s and not s.get("files"):
            paths = s.pop("paths")
            if isinstance(paths, str):
                paths = [paths]
            s["files"] = encode_upload_files(paths)
        elif not s.get("files"):
            raise Refused("upload step requires 'paths' or 'files'")
        if not (
            s.get("ref")
            or s.get("selector")
            or s.get("match")
            or (s.get("x") is not None and s.get("y") is not None)
            or s.get("norm") is not None
        ):
            raise Refused("upload step requires 'ref', 'selector', 'match', 'coordinate', or 'norm'")

    # Remove None values so Swift optional casts stay clean
    wire = {k: v for k, v in s.items() if v is not None}
    wire["do"] = _NATIVE_VERB_MAP[verb]
    wire["_verb"] = verb
    wire["_meta"] = meta
    return wire


def _strip_internal(step: Dict[str, Any]) -> Dict[str, Any]:
    return {k: v for k, v in step.items() if not k.startswith("_")}


def truncate_text(text: str, max_chars: Optional[int]) -> str:
    """Bound text to `max_chars` with a clear truncation footer."""
    if not isinstance(text, str):
        text = json.dumps(text, ensure_ascii=False)
    if max_chars is None or max_chars <= 0 or len(text) <= max_chars:
        return text
    return f"{text[:max_chars]}\n[… truncated: showing {max_chars} of {len(text)} chars]"


def parse_read_page(page_text: str) -> Tuple[str, List[str], List[str]]:
    """Split an `a.read` page string into `(url, header_lines, element_lines)`."""
    if not page_text:
        return "", [], []
    raw_lines = page_text.splitlines()
    url = ""
    header_lines: List[str] = []
    idx = 0
    if raw_lines:
        first = raw_lines[0]
        if " — " in first:
            url = first.rsplit(" — ", 1)[-1].strip()
        header_lines.append(first)
        idx = 1
    if idx < len(raw_lines) and raw_lines[idx].startswith("viewport "):
        header_lines.append(raw_lines[idx])
        idx += 1
    return url, header_lines, raw_lines[idx:]


def filter_viewport_lines(text_or_lines: Union[str, Sequence[str]]) -> Union[str, List[str]]:
    """Filter `(offscreen)` elements while preserving headers and non-empty frame labels.

    Returns the same type as the input (`str` -> `str`, sequence -> `list[str]`).
    """
    as_str = isinstance(text_or_lines, str)
    lines = text_or_lines.splitlines() if as_str else list(text_or_lines)

    filtered: List[str] = []
    pending_frame: Optional[str] = None
    omitted = 0

    for line in lines:
        if _OFFSCREEN_FOOTER_RE.match(line):
            m_num = re.search(r"\d+", line)
            if m_num:
                omitted += int(m_num.group(0))
            continue
        if line.startswith("— in frame "):
            pending_frame = line
            continue
        if line.endswith(" (offscreen)"):
            omitted += 1
            continue
        if pending_frame is not None:
            if line.startswith("… more than "):
                pending_frame = None
            else:
                filtered.append(pending_frame)
                pending_frame = None
        filtered.append(line)

    if omitted > 0:
        filtered.append(f"({omitted} offscreen elements omitted)")

    return "\n".join(filtered) if as_str else filtered


def _strip_synthetic_footer(lines: Sequence[str]) -> Tuple[List[str], Optional[str]]:
    """Separate synthetic `"(N offscreen elements omitted)"` footer from DOM element lines."""
    clean: List[str] = []
    footer: Optional[str] = None
    for ln in lines:
        if _OFFSCREEN_FOOTER_RE.match(ln):
            footer = ln
        else:
            clean.append(ln)
    return clean, footer


def format_read_elements(
    resp: Union[Dict[str, Any], str],
    viewport_only: bool = False,
) -> str:
    """Format an `a.read` response into ref-annotated lines matching search_mcp.py."""
    if isinstance(resp, str):
        page_text = resp
    elif isinstance(resp, dict):
        if "page" in resp and isinstance(resp["page"], str):
            page_text = resp["page"]
        elif isinstance(resp.get("elements"), list):
            parts: List[str] = []
            title = resp.get("title") or ""
            url = resp.get("url") or ""
            if title or url:
                parts.append(f"{title} — {url}".strip(" —"))
            for el in resp["elements"]:
                if isinstance(el, str):
                    parts.append(el)
                elif isinstance(el, dict):
                    ref = el.get("ref", "?")
                    role = el.get("role", "element")
                    name = el.get("name")
                    pos = (
                        f" @{el['x']},{el['y']}"
                        if "x" in el and "y" in el
                        else (" (offscreen)" if el.get("offscreen") else "")
                    )
                    label = f' "{name}"' if name else ""
                    parts.append(f"[{ref}] {role}{label}{pos}")
            page_text = "\n".join(parts)
        else:
            page_text = ""
    else:
        page_text = str(resp)

    if viewport_only and page_text:
        return str(filter_viewport_lines(page_text))
    return page_text


def format_tab_line(tab: Dict[str, Any]) -> str:
    """Format one tab entry identically to `search_mcp.py`."""
    mark = (
        ("claude, private" if tab.get("shy") else "claude")
        if tab.get("bench")
        else ("front" if tab.get("active") else "yours")
    )
    state = " (loading)" if tab.get("loading") else (" (asleep)" if tab.get("asleep") else "")
    return f"{tab['id']}  [{mark}]  {tab.get('title') or '—'}  {tab.get('url')}{state}"


def format_console_messages(
    answer: Dict[str, Any],
    pattern: Optional[str] = None,
    only_errors: bool = False,
    limit: int = 100,
    max_chars: Optional[int] = None,
) -> Tuple[List[Dict[str, Any]], str]:
    """Filter and format an `a.console` reply."""
    messages = list(answer.get("messages") or [])
    if only_errors:
        messages = [m for m in messages if m.get("level") in ("error", "exception")]
    rx = compile_regex_safe(pattern)
    if rx is not None:
        messages = [m for m in messages if rx.search(str(m.get("text", "")))]
    cap = max(1, int(limit or 100))
    messages = messages[-cap:]
    lines = [f"[{m.get('level', 'log')}] {m.get('text', '')}" for m in messages]
    head = (
        "listening from now on — what the page said before this call was not heard\n"
        if answer.get("since") == "now"
        else ""
    )
    rendered = head + ("\n".join(lines) or "no messages")
    return messages, truncate_text(rendered, max_chars)


def format_network_requests(
    answer: Dict[str, Any],
    pattern: Optional[str] = None,
    failed_only: bool = False,
    limit: int = 100,
    max_chars: Optional[int] = None,
) -> Tuple[List[Dict[str, Any]], str]:
    """Filter and format an `a.network` reply."""
    reqs = list(answer.get("requests") or [])
    rx = compile_regex_safe(pattern)
    if rx is not None:
        reqs = [r for r in reqs if rx.search(str(r.get("url", "")))]
    if failed_only:
        reqs = [r for r in reqs if r.get("failed") or (r.get("status") or 0) >= 400]
    cap = max(1, int(limit or 100))
    reqs = reqs[-cap:]

    def _row(r: Dict[str, Any]) -> str:
        status = f"FAILED ({r['failed']})" if r.get("failed") else str(r.get("status", "—"))
        size = f" {r['bytes']}B" if r.get("bytes") else ""
        ms = f" {r['ms']}ms" if r.get("ms") is not None else ""
        return f"{status} {r.get('method', 'GET')} {r.get('type', '')}{ms}{size} {r.get('url', '')}"

    head = (
        "listening from now on — only files the page loaded are listed from before\n"
        if answer.get("since") == "now"
        else ""
    )
    rendered = head + ("\n".join(_row(r) for r in reqs) or "no requests")
    return reqs, truncate_text(rendered, max_chars)


def _extract_image_b64(obj: Dict[str, Any]) -> Tuple[Optional[str], str]:
    """Return `(base64_str_or_None, format_str)` checking `webp`, `jpeg`, and `data` keys."""
    if obj.get("webp"):
        return str(obj["webp"]), str(obj.get("format") or "webp")
    if obj.get("jpeg"):
        return str(obj["jpeg"]), str(obj.get("format") or "jpeg")
    if obj.get("data"):
        return str(obj["data"]), str(obj.get("format") or "jpeg")
    return None, str(obj.get("format") or "jpeg")


def _format_decorations(answer: Dict[str, Any]) -> List[str]:
    extra: List[str] = []
    dialogs = answer.get("dialogs")
    if isinstance(dialogs, list):
        for d in dialogs:
            if isinstance(d, dict):
                how = "accepted" if d.get("accepted") else "refused"
                answered = f", answered “{d['answered']}”" if d.get("answered") else ""
                extra.append(f"the page asked ({d.get('kind')}): {d.get('message')} — {how}{answered}")
    elif isinstance(dialogs, int) and not isinstance(dialogs, bool) and dialogs > 0:
        extra.append(f"dialogs: {dialogs}")
    opened = answer.get("opened")
    if isinstance(opened, list):
        for t in opened:
            extra.append(f"the page opened a new tab of Search's: {t}")
    return extra


def format_observation(obs: Any) -> str:
    """Format an attached Swift `observation` payload from fused action/batch calls."""
    if obs is None:
        return ""
    if isinstance(obs, str):
        return obs
    if not isinstance(obs, dict):
        return json.dumps(obs, ensure_ascii=False)
    if "error" in obs:
        return f"observation error: {obs['error']}"
    if "page" in obs:
        parts: List[str] = []
        raw_b64, fmt = _extract_image_b64(obs)
        if obs.get("path"):
            parts.append(f"saved: {obs['path']} ({obs.get('width', '?')}×{obs.get('height', '?')})")
        elif raw_b64:
            parts.append(f"{obs.get('width', '?')}×{obs.get('height', '?')} {fmt} ({len(raw_b64) * 3 // 4} B)")
        parts.append(str(obs["page"]))
        return "\n".join(parts)
    if "text" in obs and "title" in obs:
        return format_answer("text", obs)
    if "path" in obs or "webp" in obs or "jpeg" in obs or "data" in obs:
        return format_answer("shot", obs)
    return json.dumps(obs, ensure_ascii=False)


def format_answer(verb: str, answer: Dict[str, Any], compact: bool = False) -> str:
    """Render a native `a.*` (or canonical verb) reply into concise text."""
    canon = verb[2:] if verb.startswith("a.") else verb
    if canon == "dialogs":
        if "error" in answer:
            return f"error: {answer['error']}"
        lines = []
        raw_dialogs = answer.get("dialogs")
        if isinstance(raw_dialogs, list):
            for d in raw_dialogs:
                if isinstance(d, dict):
                    how = "accepted" if d.get("accepted") else "refused"
                    answered = f", answered “{d['answered']}”" if d.get("answered") else ""
                    lines.append(f"{d.get('kind')}: {d.get('message')} — {how}{answered}")
        elif isinstance(raw_dialogs, int) and not isinstance(raw_dialogs, bool) and raw_dialogs > 0:
            lines.append(f"dialogs: {raw_dialogs}")
        return "\n".join(lines) or "nothing was asked"

    if answer.get("skipped") is True:
        return f"skipped ({answer.get('error') or 'optional step did not match'})"

    extra = _format_decorations(answer)
    obs = answer.get("observation")
    clean = {k: v for k, v in answer.items() if k not in ("dialogs", "opened", "tab", "observation")}

    if "error" in clean:
        out = f"error: {clean['error']}"
    elif canon == "read":
        out = format_read_elements(clean)
    elif canon == "capture":
        parts = []
        b64, fmt = _extract_image_b64(clean)
        if clean.get("path"):
            parts.append(f"{clean.get('width', '?')}×{clean.get('height', '?')} saved: {clean['path']}")
        elif b64:
            parts.append(f"{clean.get('width', '?')}×{clean.get('height', '?')} {fmt} ({len(b64) * 3 // 4} B)")
        if clean.get("page"):
            parts.append(str(clean["page"]))
        out = "\n".join(parts) or json.dumps(clean, ensure_ascii=False)
    elif canon == "find":
        found = clean.get("found") or []
        out = "\n".join(found) if found else "nothing found"
    elif canon == "text":
        trunc = "\n[… cut]" if clean.get("truncated") else ""
        out = f"{clean.get('title')} — {clean.get('url')}\n\n{clean.get('text', '')}{trunc}"
    elif canon == "js":
        val = clean.get("value")
        out = val if isinstance(val, str) else json.dumps(val, ensure_ascii=False)
    elif canon in ("navigate", "open"):
        out = f"{clean.get('id')}: {clean.get('title') or '—'} — {clean.get('url')}"
        if clean.get("failure"):
            out += f"\nfailed: {clean['failure']}"
        if clean.get("timeout"):
            out += "\n(still loading)"
    elif canon == "tabs":
        lines = [format_tab_line(t) for t in clean.get("tabs") or []]
        level = clean.get("level") or ""
        out = "\n".join(lines) + (f"\nAccess: {level}." if level else "")
    elif canon == "shot":
        if clean.get("path"):
            out = f"{clean.get('width', '?')}×{clean.get('height', '?')} saved: {clean['path']}"
        else:
            b64, fmt = _extract_image_b64(clean)
            out = f"{clean.get('width', '?')}×{clean.get('height', '?')} {fmt} ({len(b64 or '') * 3 // 4} B)"
    elif canon == "console":
        _, out = format_console_messages(clean)
    elif canon == "network":
        _, out = format_network_requests(clean)
    elif canon == "close" and compact and clean.get("closed"):
        out = f"closed {clean['closed']}"
    elif compact and canon in MUTATING_VERBS and clean.get("ok") is not False:
        notes: List[str] = ["ok"]
        if clean.get("navigated"):
            nav = clean["navigated"]
            notes.append(f"navigated → {nav.get('url', '')}")
        elif clean.get("url"):
            notes.append(f"url → {clean['url']}")
        if clean.get("note"):
            notes.append(str(clean["note"]))
        out = " — ".join(notes)
    else:
        out = json.dumps(clean, ensure_ascii=False)

    if obs is not None:
        obs_str = format_observation(obs)
        if obs_str:
            out = f"{out}\n{obs_str}" if out else obs_str

    return out + ("\n" + "\n".join(extra) if extra else "")


# MARK: - Thread-Safe Snapshot Cache


class SnapshotCache:
    """Thread-safe per-tab and read-options cache for compact `read_page` diffs."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._entries: Dict[str, Tuple[str, List[str]]] = {}

    @staticmethod
    def _make_key(
        tab_id: str,
        filter_name: str = "interactive",
        viewport_only: bool = False,
        selector: str = "",
        coords: bool = True,
        max_items: Optional[int] = None,
    ) -> str:
        base = str(tab_id or "__default__")
        f_norm = (filter_name or "interactive").strip().lower()
        s_norm = (selector or "").strip()
        if not coords or max_items is not None:
            base += f"|coords={int(coords)}|max={max_items}"
        if f_norm == "interactive" and not viewport_only and not s_norm:
            return base
        return f"{base}|f={f_norm}|vp={int(bool(viewport_only))}|s={s_norm}"

    def diff(
        self,
        tab_id: str,
        url: str,
        lines: Union[str, Sequence[str]],
        *,
        filter_name: str = "interactive",
        viewport_only: bool = False,
        selector: str = "",
        coords: bool = True,
        max_items: Optional[int] = None,
    ) -> Dict[str, Any]:
        """Compute delta against the previous snapshot for matching tab and read options.

        Never stores synthetic `"(N offscreen elements omitted)"` lines as DOM elements.
        Auto-resets to a full snapshot when no prior entry exists or `url` changed.
        """
        import difflib

        raw_lines = lines.splitlines() if isinstance(lines, str) else list(lines)
        cur_lines, _ = _strip_synthetic_footer(raw_lines)
        key = self._make_key(tab_id, filter_name, viewport_only, selector, coords, max_items)
        with self._lock:
            prev = self._entries.get(key)
            self._entries[key] = (url, list(cur_lines))

        if prev is None or prev[0] != url:
            return {
                "is_diff": False,
                "url": url,
                "changed": True,
                "added": cur_lines,
                "removed": [],
                "unchanged": 0,
                "text": "\n".join(raw_lines),
            }

        prev_lines = prev[1]
        matcher = difflib.SequenceMatcher(None, prev_lines, cur_lines, autojunk=False)
        added: List[str] = []
        removed: List[str] = []
        unchanged = 0
        delta_lines: List[str] = []

        for tag, i1, i2, j1, j2 in matcher.get_opcodes():
            if tag == "equal":
                unchanged += i2 - i1
            elif tag == "delete":
                for ln in prev_lines[i1:i2]:
                    removed.append(ln)
                    delta_lines.append(f"- {ln}")
            elif tag == "insert":
                for ln in cur_lines[j1:j2]:
                    added.append(ln)
                    delta_lines.append(f"+ {ln}")
            elif tag == "replace":
                for ln in prev_lines[i1:i2]:
                    removed.append(ln)
                    delta_lines.append(f"- {ln}")
                for ln in cur_lines[j1:j2]:
                    added.append(ln)
                    delta_lines.append(f"+ {ln}")

        changed = bool(added or removed)
        if not changed:
            text = f"unchanged: {unchanged} elements ({url})" if url else f"unchanged: {unchanged} elements"
        else:
            header = f"unchanged: {unchanged} (+{len(added)}/-{len(removed)})"
            if url:
                header = f"{header} — {url}"
            text = "\n".join([header, *delta_lines])

        return {
            "is_diff": True,
            "url": url,
            "changed": changed,
            "added": added,
            "removed": removed,
            "unchanged": unchanged,
            "text": text,
        }

    def seed(
        self,
        tab_id: str,
        url: str,
        lines: Union[str, Sequence[str]],
        *,
        filter_name: str = "interactive",
        viewport_only: bool = False,
        selector: str = "",
        coords: bool = True,
        max_items: Optional[int] = None,
    ) -> None:
        """Record a baseline snapshot without computing a diff."""
        raw_lines = lines.splitlines() if isinstance(lines, str) else list(lines)
        cur_lines, _ = _strip_synthetic_footer(raw_lines)
        key = self._make_key(tab_id, filter_name, viewport_only, selector, coords, max_items)
        with self._lock:
            self._entries[key] = (url, list(cur_lines))

    def invalidate(self, tab_id: Optional[str]) -> None:
        if not tab_id:
            return
        prefix = f"{tab_id}|"
        with self._lock:
            self._entries.pop(str(tab_id), None)
            for k in [key for key in self._entries if key.startswith(prefix)]:
                self._entries.pop(k, None)

    def clear(self) -> None:
        with self._lock:
            self._entries.clear()


# MARK: - SearchClient & TabHandle


class TabHandle:
    """Tab-scoped convenience wrapper returned by `with client.tab(...) as t:`."""

    def __init__(
        self,
        client: "SearchClient",
        url: Optional[str] = None,
        *,
        tab_id: Optional[str] = None,
        private: bool = False,
        wait: bool = True,
        close: bool = True,
        mobile: bool = False,
        width: Optional[float] = None,
        height: Optional[float] = None,
        show: bool = False,
        seconds: Optional[float] = None,
    ) -> None:
        self._client = client
        self._initial_url = url
        self._private = private
        self._wait = wait
        self._auto_close = close
        self._mobile = mobile
        self._width = width
        self._height = height
        self._show = show
        self._seconds = seconds
        self.id: Optional[str] = tab_id
        self.info: Dict[str, Any] = {}
        self._closed = False

    @property
    def url(self) -> str:
        return str(self.info.get("url") or "")

    @property
    def title(self) -> str:
        return str(self.info.get("title") or "")

    def __enter__(self) -> "TabHandle":
        if self.id is None:
            self.info = self._client.open(
                url=self._initial_url,
                private=self._private,
                wait=self._wait,
                seconds=self._seconds,
                mobile=self._mobile,
                width=self._width,
                height=self._height,
                show=self._show,
            )
            self.id = self.info.get("id")
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._auto_close and self.id and not self._closed:
            try:
                self.close()
            except Exception:
                pass

    def close(self) -> Dict[str, Any]:
        if self._closed or not self.id:
            return {"closed": self.id}
        self._closed = True
        return self._client.close(self.id)

    def show(self) -> Dict[str, Any]:
        return self._client.show(tab_id=self.id)

    def navigate(
        self,
        url: str,
        wait: bool = True,
        seconds: Optional[float] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        res = self._client.navigate(url, tab_id=self.id, wait=wait, seconds=seconds, observe=observe)
        self.info = res
        return res

    def wait_for(
        self,
        selector: Optional[str] = None,
        text: Optional[str] = None,
        idle: bool = False,
        seconds: Optional[float] = None,
        *,
        gone: bool = False,
        url: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.wait_for(
            tab_id=self.id, selector=selector, text=text, idle=idle, seconds=seconds, gone=gone, url=url
        )

    def read(
        self,
        filter: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        max_items: Optional[int] = None,
        diff: bool = False,
        viewport_only: bool = False,
        *,
        coords: Optional[bool] = None,
        compact: bool = False,
    ) -> Dict[str, Any]:
        return self._client.read(
            tab_id=self.id,
            filter=filter,
            ref=ref,
            selector=selector,
            max_items=max_items,
            diff=diff,
            viewport_only=viewport_only,
            coords=coords,
            compact=compact,
        )

    def find(self, query: str, max_items: Optional[int] = None) -> Dict[str, Any]:
        return self._client.find(query, tab_id=self.id, max_items=max_items)

    def text(
        self,
        max_chars: Optional[int] = None,
        ref: Optional[str] = None,
        *,
        mode: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.text(tab_id=self.id, max_chars=max_chars, ref=ref, mode=mode)

    def js(self, code: str, max_chars: Optional[int] = None) -> Dict[str, Any]:
        return self._client.js(code, tab_id=self.id, max_chars=max_chars)

    def click(
        self,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        button: str = "left",
        modifiers: Optional[str] = None,
        settle: Optional[bool] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.click(
            tab_id=self.id,
            ref=ref,
            selector=selector,
            coordinate=coordinate,
            button=button,
            modifiers=modifiers,
            settle=settle,
            match=match,
            role=role,
            nth=nth,
            exact=exact,
            wait_ms=wait_ms,
            norm=norm,
            observe=observe,
        )

    def hover(
        self,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.hover(
            tab_id=self.id,
            ref=ref,
            selector=selector,
            coordinate=coordinate,
            match=match,
            role=role,
            nth=nth,
            exact=exact,
            wait_ms=wait_ms,
            norm=norm,
            observe=observe,
        )

    def type(
        self,
        text: str,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        keys: bool = False,
        settle: Optional[bool] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.type(
            text,
            tab_id=self.id,
            ref=ref,
            selector=selector,
            coordinate=coordinate,
            keys=keys,
            settle=settle,
            match=match,
            role=role,
            norm=norm,
            observe=observe,
        )

    def fill(
        self,
        value: Any,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.fill(
            value,
            tab_id=self.id,
            ref=ref,
            selector=selector,
            match=match,
            role=role,
            nth=nth,
            exact=exact,
            wait_ms=wait_ms,
            observe=observe,
        )

    def key(
        self,
        keys: str,
        repeat: Optional[int] = None,
        settle: Optional[bool] = None,
        *,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.key(keys, tab_id=self.id, repeat=repeat, settle=settle, observe=observe)

    def scroll(
        self,
        dx: float = 0.0,
        dy: float = 0.0,
        direction: Optional[str] = None,
        amount: Optional[float] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.scroll(
            tab_id=self.id,
            dx=dx,
            dy=dy,
            direction=direction,
            amount=amount,
            ref=ref,
            selector=selector,
            coordinate=coordinate,
            match=match,
            role=role,
            nth=nth,
            exact=exact,
            wait_ms=wait_ms,
            norm=norm,
            observe=observe,
        )

    def drag(
        self,
        ref: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        to_ref: Optional[str] = None,
        to_coordinate: Optional[Sequence[float]] = None,
        settle: Optional[bool] = None,
        *,
        norm: Optional[Sequence[float]] = None,
        to_norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.drag(
            tab_id=self.id,
            ref=ref,
            coordinate=coordinate,
            to_ref=to_ref,
            to_coordinate=to_coordinate,
            settle=settle,
            norm=norm,
            to_norm=to_norm,
            observe=observe,
        )

    def shot(
        self,
        scale: Optional[float] = None,
        quality: Optional[float] = None,
        path: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        region: Optional[Sequence[float]] = None,
        *,
        format: Optional[str] = None,
        max_dim: Optional[int] = None,
        annotate: bool = False,
        region_norm: Optional[Sequence[float]] = None,
        match: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.shot(
            tab_id=self.id,
            scale=scale,
            quality=quality,
            path=path,
            ref=ref,
            selector=selector,
            region=region,
            format=format,
            max_dim=max_dim,
            annotate=annotate,
            region_norm=region_norm,
            match=match,
        )

    def capture(
        self,
        *,
        annotate: bool = True,
        scale: float = 0.5,
        quality: float = 0.7,
        max_dim: int = 1280,
        viewport_only: bool = True,
        coords: bool = False,
        path: Optional[str] = None,
        format: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.capture(
            tab_id=self.id,
            annotate=annotate,
            scale=scale,
            quality=quality,
            max_dim=max_dim,
            viewport_only=viewport_only,
            coords=coords,
            path=path,
            format=format,
        )

    def console(
        self,
        pattern: Optional[str] = None,
        only_errors: bool = False,
        limit: int = 100,
        clear: bool = False,
    ) -> Dict[str, Any]:
        return self._client.console(
            tab_id=self.id, pattern=pattern, only_errors=only_errors, limit=limit, clear=clear
        )

    def network(
        self,
        pattern: Optional[str] = None,
        failed_only: bool = False,
        limit: int = 100,
        clear: bool = False,
    ) -> Dict[str, Any]:
        return self._client.network(
            tab_id=self.id, pattern=pattern, failed_only=failed_only, limit=limit, clear=clear
        )

    def resize(
        self,
        width: float,
        height: float,
        mobile: Optional[bool] = None,
    ) -> Dict[str, Any]:
        return self._client.resize(width, height, tab_id=self.id, mobile=mobile)

    def dialog(self, action: Optional[str] = None, text: Optional[str] = None) -> Dict[str, Any]:
        return self._client.dialog(action, tab_id=self.id, text=text)

    def upload(
        self,
        paths: Sequence[str],
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        *,
        match: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.upload(paths, tab_id=self.id, ref=ref, selector=selector, match=match)

    def batch(
        self,
        steps: Sequence[Dict[str, Any]],
        output: str = "compact",
        stop_on_error: bool = True,
        timeout: Optional[float] = None,
        settle: Optional[bool] = None,
        *,
        observe: Optional[str] = None,
        auto_close: Optional[bool] = None,
        step_seconds: Optional[float] = None,
    ) -> Dict[str, Any]:
        return self._client.execute_batch(
            steps,
            tab_id=self.id,
            output=output,
            stop_on_error=stop_on_error,
            timeout=timeout,
            settle=settle,
            observe=observe,
            auto_close=auto_close,
            step_seconds=step_seconds,
        )


class SearchClient:
    """Thread-safe high-level client for Search's `bench.sock` with keepalive pooling."""

    def __init__(
        self,
        world: Optional[str] = None,
        socket_path: Optional[str] = None,
        timeout: float = DEFAULT_TIMEOUT,
        auto_launch: bool = True,
        from_tag: Optional[str] = None,
        *,
        keepalive: bool = True,
    ) -> None:
        self._lock = threading.RLock()
        self.world = normalize_world(world) if world is not None else None
        self.socket_path = resolve_socket(world=world, socket_path=socket_path)
        self.timeout = float(timeout)
        self.auto_launch = bool(auto_launch)
        self.from_tag = from_tag
        self.keepalive = bool(keepalive)
        self._current_tab: Optional[str] = None
        self.snapshots = SnapshotCache()
        self._pool = _SocketPool()
        self._workers: Dict[str, Any] = {}
        self._parallel_inspect = False

    def _executor(self, role: str) -> Any:
        # URL workers wait for audit I/O. Separate, bounded pools prevent
        # nested submissions from deadlocking when every URL slot is busy.
        from concurrent.futures import ThreadPoolExecutor

        with self._lock:
            if role not in self._workers:
                self._workers[role] = ThreadPoolExecutor(
                    max_workers=_BROWSE_SLOTS * (2 if role == "audit" else 1),
                    thread_name_prefix=f"search-{role}",
                )
            return self._workers[role]

    @staticmethod
    def _join_workers(futures: Sequence[Any], cancel_key: Optional[str]) -> None:
        """Do not leave cancelled requests waiting behind unrelated pool work."""
        from concurrent.futures import wait

        pending = set(futures)
        while pending:
            if cancel_key and _ACTIVE_SOCKETS.is_aborted(cancel_key):
                # Drain running owners before the caller closes tabs or clears the key.
                wait([f for f in pending if not f.cancel()])
                raise Refused("request cancelled")
            _, pending = wait(pending, timeout=0.05 if cancel_key else None)
        if cancel_key and _ACTIVE_SOCKETS.is_aborted(cancel_key):
            raise Refused("request cancelled")

    def close_pool(self) -> None:
        with self._lock:
            workers, self._workers = self._workers, {}
        for pool in workers.values():
            pool.shutdown(wait=False)
        self._pool.close_all()

    def abort_request(self, cancel_key: str) -> bool:
        return abort_request(cancel_key)

    def __del__(self) -> None:
        try:
            self._pool.close_all()
        except Exception:
            pass

    @property
    def current_tab(self) -> Optional[str]:
        with self._lock:
            return self._current_tab

    @current_tab.setter
    def current_tab(self, value: Optional[str]) -> None:
        with self._lock:
            self._current_tab = value

    def _resolve_tab(self, tab_id: Optional[str], remember: bool = True) -> Optional[str]:
        with self._lock:
            if tab_id:
                if remember:
                    self._current_tab = tab_id
                return tab_id
            return self._current_tab

    def _with_tab(self, req: Dict[str, Any], tab_id: Optional[str], remember: bool = True) -> Dict[str, Any]:
        tid = self._resolve_tab(tab_id, remember=remember)
        if tid:
            req["id"] = tid
        return req

    def ask(
        self,
        cmd: Dict[str, Any],
        timeout: Optional[float] = None,
        check_ok: bool = True,
        *,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Send a raw command dict to `bench.sock` (does NOT hold `_lock` during I/O)."""
        eff_timeout = self.timeout if timeout is None else float(timeout)
        try:
            return ask_socket(
                self.socket_path,
                cmd,
                timeout=eff_timeout,
                auto_launch=self.auto_launch,
                world=self.world,
                check_ok=check_ok,
                from_tag=self.from_tag,
                keepalive=self.keepalive,
                pool=self._pool if self.keepalive else None,
                cancel_key=cancel_key,
            )
        except Refused as exc:
            # Clear stale current_tab when Search reports "no tab"
            if str(exc).startswith("no tab") and cmd.get("id"):
                with self._lock:
                    if self._current_tab == cmd.get("id"):
                        self._current_tab = None
            raise

    # MARK: - Core Tab & Navigation Methods

    def tabs(self, *, cancel_key: Optional[str] = None) -> Dict[str, Any]:
        return self.ask({"do": "a.tabs"}, cancel_key=cancel_key)

    def open(
        self,
        url: Optional[str] = None,
        private: bool = False,
        wait: bool = True,
        seconds: Optional[float] = None,
        *,
        mobile: bool = False,
        width: Optional[float] = None,
        height: Optional[float] = None,
        show: bool = False,
        close_on_cancel: bool = False,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        if not isinstance(wait, bool):
            raise Refused("wait must be a boolean")
        req: Dict[str, Any] = {"do": "a.open", "url": url or "about:blank"}
        if show:
            req["show"] = True
        if close_on_cancel:
            req["closeOnCancel"] = True
        if private:
            req["private"] = True
        if mobile:
            req["mobile"] = True
            if width is None and height is None:
                width, height = MOBILE_VIEWPORT
        if width is not None and height is not None:
            req["width"] = _parse_finite_float(width, "width", min_value=1.0)
            req["height"] = _parse_finite_float(height, "height", min_value=1.0)
        if not wait:
            req["wait"] = False
        secs_val: Optional[float] = None
        if seconds is not None:
            secs_val = _parse_finite_float(seconds, "seconds", min_value=0.0)
            req["seconds"] = secs_val

        req_timeout = (secs_val + 5.0 + PATIENCE) if secs_val is not None else max(self.timeout, DEFAULT_TIMEOUT + PATIENCE)
        answer = self.ask(req, timeout=req_timeout, cancel_key=cancel_key)
        tid = answer.get("id")

        # Safety guard: an older Search without private support would open a regular tab.
        if private and tid and answer.get("shy") is not True:
            tabs_resp = self.ask({"do": "a.tabs"}, cancel_key=cancel_key)
            tab_entry = next((t for t in tabs_resp.get("tabs", []) if t.get("id") == tid), None)
            if not (tab_entry and tab_entry.get("shy")):
                try:
                    self.ask({"do": "a.close", "id": tid})
                except Exception:
                    pass
                raise Refused(
                    "this Search can't open a private tab yet — it needs updating. "
                    "It opened an ordinary tab instead, and that tab has been closed"
                )

        if tid:
            self.snapshots.invalidate(tid)
            if remember:
                self.current_tab = tid
        return answer

    def close(self, tab_id: Optional[str] = None, *, cancel_key: Optional[str] = None) -> Dict[str, Any]:
        tid = self._resolve_tab(tab_id, remember=False)
        if not tid:
            raise Refused("which tab? specify tab_id or call tabs()")
        answer = self.ask({"do": "a.close", "id": tid}, cancel_key=cancel_key)
        self.snapshots.invalidate(tid)
        with self._lock:
            if self._current_tab == tid:
                self._current_tab = None
        return answer

    def show(self, tab_id: Optional[str] = None, *, cancel_key: Optional[str] = None) -> Dict[str, Any]:
        return self.ask(self._with_tab({"do": "a.show"}, tab_id), cancel_key=cancel_key)

    def navigate(
        self,
        url: str,
        tab_id: Optional[str] = None,
        wait: bool = True,
        seconds: Optional[float] = None,
        *,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        if not isinstance(wait, bool):
            raise Refused("wait must be a boolean")
        secs_val = _parse_finite_float(seconds, "seconds", min_value=0.0) if seconds is not None else None
        obs = _parse_observe(observe)
        tid = self._resolve_tab(tab_id)
        if not tid and url not in ("back", "forward", "reload", "hard", "empty"):
            return self.open(url=url, wait=wait, seconds=secs_val, cancel_key=cancel_key)
        req: Dict[str, Any] = {"do": "a.navigate", "url": url}
        if tid:
            req["id"] = tid
        if not wait:
            req["wait"] = False
        if secs_val is not None:
            req["seconds"] = secs_val
        if obs is not None:
            req["observe"] = obs
        req_timeout = (secs_val + 5.0 + PATIENCE) if secs_val is not None else max(self.timeout, DEFAULT_TIMEOUT + PATIENCE)
        answer = self.ask(req, timeout=req_timeout, cancel_key=cancel_key)
        new_tid = answer.get("id") or tid
        if new_tid:
            self.snapshots.invalidate(new_tid)
            if tid is not None or tab_id is not None:
                self.current_tab = new_tid
        return answer

    def wait_for(
        self,
        tab_id: Optional[str] = None,
        selector: Optional[str] = None,
        text: Optional[str] = None,
        idle: bool = False,
        seconds: Optional[float] = None,
        *,
        gone: bool = False,
        url: Optional[str] = None,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        secs = 10.0 if seconds is None else _parse_finite_float(seconds, "seconds", min_value=0.0)
        req = self._with_tab({"do": "a.wait", "seconds": secs}, tab_id, remember=remember)
        if selector:
            req["selector"] = selector
        if text:
            req["text"] = text
        if idle:
            req["idle"] = True
        if gone:
            req["gone"] = True
        if url:
            req["url"] = url
        return self.ask(req, timeout=secs + 5.0 + PATIENCE, cancel_key=cancel_key)

    # MARK: - Reading & Inspection

    def _postprocess_read(
        self,
        answer: Dict[str, Any],
        tab_id: Optional[str],
        *,
        filter_name: str = "interactive",
        viewport_only: bool = False,
        selector: str = "",
        coords: bool = True,
        max_items: Optional[int] = None,
        diff: bool = False,
        seed: bool = False,
        scoped: bool = False,
    ) -> Dict[str, Any]:
        out = dict(answer)
        # If Swift natively computed the diff (Contract #8), honor it directly and keep client cache aligned.
        if diff and (out.get("diff") is True or "unchanged" in out or out.get("nativeDiff") is True):
            page_text = format_read_elements(out, viewport_only=False)
            out["page"] = page_text
            if not isinstance(out.get("diff"), dict):
                is_diff = bool(out["diff"]) if isinstance(out.get("diff"), bool) else True
                is_changed = bool(out.get("changed")) if "changed" in out else (not bool(out.get("unchanged")))
                out["diff"] = {
                    "is_diff": is_diff,
                    "changed": is_changed,
                    "text": page_text,
                }
            return out

        page_text = format_read_elements(out, viewport_only=viewport_only)
        out["page"] = page_text
        if scoped:
            # Scoped reads (`ref` or `selector`) must NEVER poison the full-page baseline.
            if diff:
                url, header_lines, elem_lines = parse_read_page(page_text)
                out["diff"] = {
                    "is_diff": False,
                    "url": url,
                    "changed": True,
                    "added": elem_lines,
                    "removed": [],
                    "unchanged": 0,
                    "text": "\n".join(elem_lines),
                }
                out["page"] = "\n".join([*header_lines, *elem_lines]) if header_lines else out["diff"]["text"]
            return out

        if diff:
            url, header_lines, elem_lines = parse_read_page(page_text)
            cache_key = str(out.get("tab") or tab_id or self.current_tab or "__default__")
            delta = self.snapshots.diff(
                cache_key,
                url,
                elem_lines,
                filter_name=filter_name,
                viewport_only=viewport_only,
                selector=selector,
                coords=coords,
                max_items=max_items,
            )
            out["diff"] = delta
            if delta["is_diff"]:
                out["page"] = delta["text"]
            else:
                out["page"] = "\n".join([*header_lines, *elem_lines]) if header_lines else delta["text"]
        elif seed:
            cache_key = out.get("tab") or tab_id
            if cache_key:
                url, _, elem_lines = parse_read_page(page_text)
                self.snapshots.seed(
                    str(cache_key),
                    url,
                    elem_lines,
                    filter_name=filter_name,
                    viewport_only=viewport_only,
                    selector=selector,
                    coords=coords,
                    max_items=max_items,
                )
        return out

    def read(
        self,
        tab_id: Optional[str] = None,
        filter: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        max_items: Optional[int] = None,
        diff: bool = False,
        viewport_only: bool = False,
        *,
        coords: Optional[bool] = None,
        compact: bool = False,
        remember: bool = True,
        seed_cache: Optional[bool] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        if selector is not None:
            if not isinstance(selector, str) or not selector.strip():
                raise Refused("read selector must be a non-empty string")
        eff_vp = bool(viewport_only or compact)
        eff_filter = filter or "interactive"
        req = self._with_tab({"do": "a.read"}, tab_id, remember=remember)
        if filter is not None:
            req["filter"] = filter
        if ref is not None:
            req["ref"] = ref
        if selector is not None:
            req["selector"] = selector
        if max_items is not None:
            req["max"] = int(max_items)
        if eff_vp:
            req["viewportOnly"] = True
        if compact:
            req["compact"] = True
        if coords is not None:
            req["coords"] = bool(coords)
        if diff:
            req["diff"] = True
        answer = self.ask(req, cancel_key=cancel_key)
        # Do NOT overwrite self.current_tab when tab_id was omitted (prevents hijacking user's front tab).
        tid = answer.get("tab") or req.get("id")
        is_scoped = (ref is not None) or (selector is not None)
        should_seed = (
            bool(seed_cache)
            if seed_cache is not None
            else bool(not diff and remember and not is_scoped and tid is not None)
        )
        return self._postprocess_read(
            answer,
            tid,
            filter_name=eff_filter,
            viewport_only=eff_vp,
            selector=selector or "",
            coords=not compact if coords is None else bool(coords),
            max_items=req.get("max"),
            diff=diff,
            seed=should_seed,
            scoped=is_scoped,
        )

    def find(
        self,
        query: str,
        tab_id: Optional[str] = None,
        max_items: Optional[int] = None,
        *,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.find", "query": query}, tab_id, remember=remember)
        if max_items is not None:
            req["max"] = int(max_items)
        return self.ask(req, cancel_key=cancel_key)

    def text(
        self,
        tab_id: Optional[str] = None,
        max_chars: Optional[int] = None,
        *,
        ref: Optional[str] = None,
        mode: Optional[str] = None,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.text"}, tab_id, remember=remember)
        if ref is not None:
            req["ref"] = ref
        if mode is not None:
            m = str(mode).strip().lower()
            if m not in ("text", "reader"):
                raise Refused(f"text: invalid mode “{mode}” (expected text|reader)")
            req["mode"] = m
        if max_chars is not None:
            req["max"] = int(max_chars)
        answer = self.ask(req, cancel_key=cancel_key)
        if max_chars is not None and isinstance(answer.get("text"), str) and len(answer["text"]) > max_chars:
            answer = dict(answer)
            answer["text"] = answer["text"][:max_chars]
            answer["truncated"] = True
        return answer

    def js(
        self,
        code: str,
        tab_id: Optional[str] = None,
        max_chars: Optional[int] = None,
        *,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.js", "code": code}, tab_id, remember=remember)
        answer = self.ask(req, cancel_key=cancel_key)
        if max_chars is not None:
            out = dict(answer)
            val = out.get("value")
            rendered = val if isinstance(val, str) else json.dumps(val, ensure_ascii=False)
            if len(rendered) > max_chars:
                out["value"] = truncate_text(rendered, max_chars)
                out["truncated"] = True
            return out
        return answer

    def console(
        self,
        tab_id: Optional[str] = None,
        pattern: Optional[str] = None,
        only_errors: bool = False,
        limit: int = 100,
        clear: bool = False,
        *,
        max_chars: Optional[int] = None,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        compile_regex_safe(pattern)
        req = self._with_tab({"do": "a.console", "clear": bool(clear)}, tab_id, remember=remember)
        answer = self.ask(req, cancel_key=cancel_key)
        msgs, rendered = format_console_messages(
            answer, pattern=pattern, only_errors=only_errors, limit=limit, max_chars=max_chars
        )
        return {"since": answer.get("since"), "messages": msgs, "count": len(msgs), "text": rendered}

    def network(
        self,
        tab_id: Optional[str] = None,
        pattern: Optional[str] = None,
        failed_only: bool = False,
        limit: int = 100,
        clear: bool = False,
        *,
        max_chars: Optional[int] = None,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        compile_regex_safe(pattern)
        req = self._with_tab({"do": "a.network", "clear": bool(clear)}, tab_id, remember=remember)
        answer = self.ask(req, cancel_key=cancel_key)
        reqs, rendered = format_network_requests(
            answer, pattern=pattern, failed_only=failed_only, limit=limit, max_chars=max_chars
        )
        return {"since": answer.get("since"), "requests": reqs, "count": len(reqs), "text": rendered}

    # MARK: - Interaction, Screenshots, Capture, Resize, Dialogs, Upload

    def _invalidate_if_navigated(self, tab_id: Optional[str], answer: Dict[str, Any]) -> None:
        if tab_id and (answer.get("navigated") or answer.get("url")):
            self.snapshots.invalidate(tab_id)

    @staticmethod
    def _apply_semantic(
        req: Dict[str, Any],
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
    ) -> None:
        if match:
            req["match"] = str(match)
        if role:
            req["role"] = str(role)
        if nth is not None:
            if isinstance(nth, bool):
                raise Refused("nth must be an integer")
            req["nth"] = int(nth)
        if exact is not None:
            req["exact"] = bool(exact)
        if wait_ms is not None:
            req["waitMs"] = int(_parse_finite_float(wait_ms, "wait_ms", min_value=0.0))

    def click(
        self,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        button: str = "left",
        modifiers: Optional[str] = None,
        settle: Optional[bool] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.click", "button": button}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        self._apply_semantic(req, match=match, role=role, nth=nth, exact=exact, wait_ms=wait_ms)
        if norm is not None:
            req["norm"] = _parse_norm_xy(norm, "norm")
        elif coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if modifiers:
            req["mods"] = modifiers
        if settle_val is not None:
            req["settle"] = settle_val
        if obs is not None:
            req["observe"] = obs
        answer = self.ask(req, cancel_key=cancel_key)
        self._invalidate_if_navigated(req.get("id"), answer)
        return answer

    def hover(
        self,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.hover"}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        self._apply_semantic(req, match=match, role=role, nth=nth, exact=exact, wait_ms=wait_ms)
        if norm is not None:
            req["norm"] = _parse_norm_xy(norm, "norm")
        elif coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if obs is not None:
            req["observe"] = obs
        return self.ask(req, cancel_key=cancel_key)

    def type(
        self,
        text: str,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        keys: bool = False,
        settle: Optional[bool] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.type", "text": str(text)}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        self._apply_semantic(req, match=match, role=role, nth=nth, exact=exact, wait_ms=wait_ms)
        if norm is not None:
            req["norm"] = _parse_norm_xy(norm, "norm")
        elif coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if keys:
            req["keys"] = True
        if settle_val is not None:
            req["settle"] = settle_val
        if obs is not None:
            req["observe"] = obs
        answer = self.ask(req, cancel_key=cancel_key)
        self._invalidate_if_navigated(req.get("id"), answer)
        return answer

    def fill(
        self,
        value: Any,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.fill", "value": value}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        self._apply_semantic(req, match=match, role=role, nth=nth, exact=exact, wait_ms=wait_ms)
        if obs is not None:
            req["observe"] = obs
        return self.ask(req, cancel_key=cancel_key)

    def key(
        self,
        keys: str,
        tab_id: Optional[str] = None,
        repeat: Optional[int] = None,
        settle: Optional[bool] = None,
        *,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.key", "keys": keys}, tab_id)
        if repeat is not None:
            req["repeat"] = int(repeat)
        if settle_val is not None:
            req["settle"] = settle_val
        if obs is not None:
            req["observe"] = obs
        answer = self.ask(req, cancel_key=cancel_key)
        self._invalidate_if_navigated(req.get("id"), answer)
        return answer

    def scroll(
        self,
        tab_id: Optional[str] = None,
        dx: float = 0.0,
        dy: float = 0.0,
        direction: Optional[str] = None,
        amount: Optional[float] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        nth: Optional[int] = None,
        exact: Optional[bool] = None,
        wait_ms: Optional[int] = None,
        norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.scroll"}, tab_id)
        if direction is not None:
            d = str(direction).lower()
            if d not in ("up", "down", "left", "right"):
                raise Refused(f"invalid scroll direction “{direction}”")
            px = (3.0 if amount is None else float(amount)) * SCROLL_TICK_PX
            req["dx"] = {"left": -px, "right": px}.get(d, 0.0)
            req["dy"] = {"up": -px, "down": px}.get(d, 0.0)
        elif dx or dy:
            req["dx"] = float(dx)
            req["dy"] = float(dy)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        self._apply_semantic(req, match=match, role=role, nth=nth, exact=exact, wait_ms=wait_ms)
        if norm is not None:
            req["norm"] = _parse_norm_xy(norm, "norm")
        elif coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if obs is not None:
            req["observe"] = obs
        return self.ask(req, cancel_key=cancel_key)

    def drag(
        self,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        to_ref: Optional[str] = None,
        to_coordinate: Optional[Sequence[float]] = None,
        settle: Optional[bool] = None,
        *,
        norm: Optional[Sequence[float]] = None,
        to_norm: Optional[Sequence[float]] = None,
        observe: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        obs = _parse_observe(observe)
        req = self._with_tab({"do": "a.drag"}, tab_id)
        if ref:
            req["ref"] = ref
        if norm is not None:
            req["norm"] = _parse_norm_xy(norm, "norm")
        elif coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if to_ref:
            req["toRef"] = to_ref
        if to_norm is not None:
            req["toNorm"] = _parse_norm_xy(to_norm, "to_norm")
        elif to_coordinate is not None:
            req["toX"], req["toY"] = _parse_xy(to_coordinate, "to_coordinate")
        if settle_val is not None:
            req["settle"] = settle_val
        if obs is not None:
            req["observe"] = obs
        answer = self.ask(req, cancel_key=cancel_key)
        self._invalidate_if_navigated(req.get("id"), answer)
        return answer

    def shot(
        self,
        tab_id: Optional[str] = None,
        scale: Optional[float] = None,
        quality: Optional[float] = None,
        path: Optional[str] = None,
        *,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        match: Optional[str] = None,
        role: Optional[str] = None,
        region: Optional[Sequence[float]] = None,
        region_norm: Optional[Sequence[float]] = None,
        format: Optional[str] = None,
        max_dim: Optional[int] = None,
        annotate: bool = False,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        import base64

        req = self._with_tab({"do": "a.shot"}, tab_id, remember=remember)
        if scale is not None:
            req["scale"] = _parse_finite_float(scale, "scale", min_value=0.01)
        if quality is not None:
            req["quality"] = _parse_finite_float(quality, "quality", min_value=0.01)
        if format is not None:
            fmt = str(format).strip().lower()
            if fmt not in ("jpeg", "jpg", "webp"):
                raise Refused(f"shot: invalid format “{format}” (expected jpeg|webp)")
            req["format"] = "jpeg" if fmt == "jpg" else fmt
        if max_dim is not None:
            req["maxDim"] = int(_parse_finite_float(max_dim, "max_dim", min_value=64.0))
        if annotate:
            req["annotate"] = True
        if region_norm is not None:
            req["regionNorm"] = _parse_norm_region(region_norm, "region_norm")
        elif region is not None:
            if len(region) != 4:
                raise Refused("region must be [x0, y0, x1, y1]")
            x0, y0, x1, y1 = (_parse_finite_float(v, "region") for v in region)
            req.update(x=min(x0, x1), y=min(y0, y1), w=abs(x1 - x0), h=abs(y1 - y0))
        else:
            if ref:
                req["ref"] = ref
            if selector:
                req["selector"] = selector
            self._apply_semantic(req, match=match, role=role)
        # Note: if `path` is requested AND we may run against either upgraded Swift (direct disk write)
        # or legacy Search (returns base64 `jpeg` without writing `path`), pass `path` only when not
        # overwriting a symlink (keep atomic 0o600 client fallback when server returns base64).
        expanded_path = os.path.abspath(os.path.expanduser(path)) if path else None
        if expanded_path and not os.path.islink(expanded_path):
            req["path"] = expanded_path
        answer = self.ask(req, cancel_key=cancel_key)
        raw_b64, _ = _extract_image_b64(answer)
        if expanded_path and raw_b64 and not (answer.get("path") and os.path.exists(str(answer["path"]))):
            out_path = _write_private_bytes(expanded_path, base64.b64decode(raw_b64))
            answer = dict(answer)
            answer["path"] = out_path
        elif expanded_path and answer.get("path") and os.path.exists(str(answer["path"])):
            try:
                os.chmod(str(answer["path"]), 0o600)
            except OSError:
                pass
        return answer

    def capture(
        self,
        tab_id: Optional[str] = None,
        *,
        annotate: bool = True,
        scale: float = 0.5,
        quality: float = 0.7,
        max_dim: int = 1280,
        viewport_only: bool = True,
        coords: bool = False,
        path: Optional[str] = None,
        format: Optional[str] = None,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Atomic synced Set-of-Mark screenshot + compact `a.read` (falls back on legacy Search)."""
        import base64

        req = self._with_tab(
            {
                "do": "a.capture",
                "annotate": bool(annotate),
                "scale": _parse_finite_float(scale, "scale", min_value=0.01),
                "quality": _parse_finite_float(quality, "quality", min_value=0.01),
                "maxDim": int(_parse_finite_float(max_dim, "max_dim", min_value=64.0)),
                "viewportOnly": bool(viewport_only),
                "coords": bool(coords),
            },
            tab_id,
            remember=remember,
        )
        if format is not None:
            fmt = str(format).strip().lower()
            if fmt not in ("jpeg", "jpg", "webp"):
                raise Refused(f"capture: invalid format “{format}” (expected jpeg|webp)")
            req["format"] = "jpeg" if fmt == "jpg" else fmt
        expanded_path = os.path.abspath(os.path.expanduser(path)) if path else None
        if expanded_path and not os.path.islink(expanded_path):
            req["path"] = expanded_path

        try:
            answer = self.ask(req, cancel_key=cancel_key)
        except Refused as exc:
            if "unknown command" not in str(exc).lower():
                raise
            # Graceful fallback for older Search.app without native `a.capture`.
            s_ans = self.shot(
                tab_id=tab_id,
                scale=scale,
                quality=quality,
                path=expanded_path,
                format=format,
                max_dim=max_dim,
                annotate=annotate,
                remember=remember,
                cancel_key=cancel_key,
            )
            r_ans = self.read(
                tab_id=tab_id,
                viewport_only=viewport_only,
                coords=coords,
                remember=remember,
                cancel_key=cancel_key,
            )
            merged = dict(s_ans)
            merged["page"] = r_ans.get("page", "")
            merged["count"] = r_ans.get("count", 0)
            if r_ans.get("tab"):
                merged["tab"] = r_ans["tab"]
            return merged

        raw_b64, _ = _extract_image_b64(answer)
        if expanded_path and raw_b64 and not (answer.get("path") and os.path.exists(str(answer["path"]))):
            out_path = _write_private_bytes(expanded_path, base64.b64decode(raw_b64))
            answer = dict(answer)
            answer["path"] = out_path
        elif expanded_path and answer.get("path") and os.path.exists(str(answer["path"])):
            try:
                os.chmod(str(answer["path"]), 0o600)
            except OSError:
                pass
        return answer

    def resize(
        self,
        width: float,
        height: float,
        tab_id: Optional[str] = None,
        mobile: Optional[bool] = None,
        *,
        remember: bool = True,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        req = self._with_tab(
            {
                "do": "a.resize",
                "width": _parse_finite_float(width, "width", min_value=1.0),
                "height": _parse_finite_float(height, "height", min_value=1.0),
            },
            tab_id,
            remember=remember,
        )
        if mobile is not None:
            req["mobile"] = bool(mobile)
        return self.ask(req, cancel_key=cancel_key)

    def dialog(
        self,
        action: Optional[str] = None,
        tab_id: Optional[str] = None,
        text: Optional[str] = None,
        *,
        accept: Optional[bool] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        if action is None and accept is None and text is None:
            return self.ask(self._with_tab({"do": "a.dialogs"}, tab_id), cancel_key=cancel_key)
        if action is not None:
            act = str(action).strip().lower()
            if act in ("list", "get", "read"):
                return self.ask(self._with_tab({"do": "a.dialogs"}, tab_id), cancel_key=cancel_key)
            if act in ("dismiss", "cancel", "reject", "no", "false"):
                accept_flag = False
            elif act in ("accept", "ok", "yes", "true"):
                accept_flag = True
            else:
                raise Refused(f"dialog: unknown action “{action}”")
        else:
            accept_flag = True if accept is None else bool(accept)
        req = self._with_tab({"do": "a.dialog", "accept": accept_flag}, tab_id)
        if text is not None:
            req["text"] = str(text)
        return self.ask(req, cancel_key=cancel_key)

    def upload(
        self,
        paths: Sequence[str],
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        *,
        match: Optional[str] = None,
        role: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        norm: Optional[Sequence[float]] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        files = encode_upload_files(paths)
        req = self._with_tab({"do": "a.upload", "files": files}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        self._apply_semantic(req, match=match, role=role)
        if norm is not None:
            req["norm"] = _parse_norm_xy(norm, "norm")
        elif coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        return self.ask(req, cancel_key=cancel_key)

    def tab(
        self,
        url: Optional[str] = None,
        *,
        tab_id: Optional[str] = None,
        private: bool = False,
        wait: bool = True,
        close: bool = True,
        mobile: bool = False,
        width: Optional[float] = None,
        height: Optional[float] = None,
        show: bool = False,
        seconds: Optional[float] = None,
    ) -> TabHandle:
        """Context manager returning a `TabHandle` that auto-closes on exit."""
        return TabHandle(
            self,
            url,
            tab_id=tab_id,
            private=private,
            wait=wait,
            close=close,
            mobile=mobile,
            width=width,
            height=height,
            show=show,
            seconds=seconds,
        )

    # MARK: - Batch Orchestration (Single-Socket v2 + Legacy Fallback)

    def _postprocess_step_reply(
        self,
        norm: Dict[str, Any],
        reply: Dict[str, Any],
        active_tab: Optional[str],
    ) -> Dict[str, Any]:
        if "error" in reply:
            return reply
        verb = norm["_verb"]
        meta = norm["_meta"]
        tid = norm.get("id") or reply.get("tab") or active_tab

        if verb == "read":
            is_diff = bool(meta.get("diff"))
            is_scoped = (norm.get("ref") is not None) or (norm.get("selector") is not None)
            eff_vp = bool(meta.get("viewport_only") or meta.get("compact"))
            eff_filter = str(norm.get("filter") or "interactive")
            return self._postprocess_read(
                reply,
                tid,
                filter_name=eff_filter,
                viewport_only=eff_vp,
                selector=str(norm.get("selector") or ""),
                coords=meta.get("coords", not meta.get("compact")),
                max_items=norm.get("max"),
                diff=is_diff,
                seed=bool(not is_diff and not is_scoped and tid is not None),
                scoped=is_scoped,
            )
        if verb == "console":
            msgs, rendered = format_console_messages(
                reply,
                pattern=meta.get("pattern"),
                only_errors=bool(meta.get("only_errors")),
                limit=int(meta.get("limit") or 100),
            )
            return {"since": reply.get("since"), "messages": msgs, "count": len(msgs), "text": rendered}
        if verb == "network":
            reqs, rendered = format_network_requests(
                reply,
                pattern=meta.get("pattern"),
                failed_only=bool(meta.get("failed_only")),
                limit=int(meta.get("limit") or 100),
            )
            return {"since": reply.get("since"), "requests": reqs, "count": len(reqs), "text": rendered}
        if verb in ("shot", "capture"):
            import base64

            out = dict(reply)
            raw_b64, _ = _extract_image_b64(out)
            if meta.get("path") and raw_b64 and not (out.get("path") and os.path.exists(str(out["path"]))):
                out["path"] = _write_private_bytes(meta["path"], base64.b64decode(raw_b64))
                if meta.get("inline") is False:
                    out.pop("webp", None)
                    out.pop("jpeg", None)
                    out.pop("data", None)
            return out
        if verb == "js" and meta.get("max_chars") is not None:
            out = dict(reply)
            val = out.get("value")
            rendered = val if isinstance(val, str) else json.dumps(val, ensure_ascii=False)
            if len(rendered) > int(meta["max_chars"]):
                out["value"] = truncate_text(rendered, int(meta["max_chars"]))
                out["truncated"] = True
            return out
        if verb == "text" and meta.get("max_chars") is not None:
            max_c = int(meta["max_chars"])
            if isinstance(reply.get("text"), str) and len(reply["text"]) > max_c:
                out = dict(reply)
                out["text"] = out["text"][:max_c]
                out["truncated"] = True
                return out
        if verb in ("navigate", "close"):
            self.snapshots.invalidate(tid)
        elif verb in ("click", "key", "type", "drag"):
            self._invalidate_if_navigated(tid, reply)
        return reply

    @staticmethod
    def _needs_legacy_batch_fallback(
        normalized: List[Dict[str, Any]],
        raw_results: List[Dict[str, Any]],
    ) -> Optional[str]:
        """Detect legacy Search servers lacking native `a.sleep` or `a.open` carry-over in `a.batch`."""
        for idx, rep in enumerate(raw_results):
            if idx >= len(normalized):
                break
            err = str(rep.get("error") or "")
            if not err:
                continue
            verb = normalized[idx]["_verb"]
            if verb == "sleep" and ("not a step" in err or "unknown command" in err):
                return "sleep"
            if idx > 0 and err.startswith("no tab") and any(
                normalized[k]["_verb"] == "open" and "error" not in raw_results[k] and raw_results[k].get("id")
                for k in range(idx)
            ):
                return "open_carryover"
        return None

    def execute_batch(
        self,
        steps: Sequence[Dict[str, Any]],
        tab_id: Optional[str] = None,
        output: str = "compact",
        stop_on_error: bool = True,
        timeout: Optional[float] = None,
        settle: Optional[bool] = None,
        *,
        observe: Optional[str] = None,
        auto_close: Optional[bool] = None,
        step_seconds: Optional[float] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Execute a multi-step sequence in ONE native `a.batch` socket call (with legacy fallback).

        - Validates and normalizes every step upfront.
        - Coalesces `[open, ..., sleep, ..., close]` into a single `a.batch` request.
        - Transparently falls back to client-side chunking on legacy Search servers that
          lack `a.sleep` or `a.open` tab-ID carry-over inside `a.batch`.
        - Automatically converts step 0 `navigate(url)` into `open(url)` if `active_tab` is None
          and Search refuses with `no tab` under access < "Your tabs too".
        - Guarantees ephemeral tab cleanup in `finally` on mid-batch error/abort.
        - Preserves `shot`/`capture` images in `result["images"]` and emits `tabId` header
          when an `open` step leaves a new tab open with `output="last"`.
        """
        batch_settle = _parse_optional_bool(settle, "settle")
        batch_obs = _parse_observe(observe)
        auto_close_flag = _parse_optional_bool(auto_close, "auto_close")
        step_secs_val = (
            _parse_finite_float(step_seconds, "step_seconds", min_value=0.1)
            if step_seconds is not None
            else None
        )
        if output not in ("compact", "last", "all", "errors"):
            raise Refused(f"batch: invalid output mode “{output}” (expected compact|last|all|errors)")
        if not steps:
            raise Refused("batch requires at least one step")

        normalized = [normalize_step(s) for s in steps]
        if batch_settle is not None:
            for norm in normalized:
                if norm["_verb"] in SETTLE_VERBS and "settle" not in norm:
                    norm["settle"] = batch_settle

        active_tab = self._resolve_tab(tab_id, remember=bool(tab_id))
        batch_timeout = (BATCH_TIMEOUT + PATIENCE) if timeout is None else float(timeout)

        # Guarantee cleanup when batch pattern is [open, ..., close] OR auto_close=True with open
        trailing_auto_close = (
            (
                len(normalized) >= 2
                and normalized[0]["_verb"] == "open"
                and normalized[-1]["_verb"] == "close"
                and "id" not in normalized[-1]
            )
            or (bool(auto_close_flag) and normalized[0]["_verb"] == "open")
        )
        opened_ephemeral_id: Optional[str] = None
        ephemeral_closed = False
        newly_opened_id: Optional[str] = None
        top_observation: Any = None
        executed: List[Tuple[int, Dict[str, Any], Dict[str, Any]]] = []
        stopped: Optional[int] = None

        def _record_tab_effects(idx: int, norm: Dict[str, Any], rep: Dict[str, Any]) -> None:
            nonlocal active_tab, opened_ephemeral_id, ephemeral_closed, newly_opened_id
            verb = norm["_verb"]
            if "error" in rep:
                return
            if verb == "open":
                new_id = rep.get("id")
                if new_id:
                    active_tab = new_id
                    newly_opened_id = new_id
                    self.snapshots.invalidate(new_id)
                    if idx == 0 and trailing_auto_close:
                        opened_ephemeral_id = new_id
                    else:
                        self.current_tab = new_id
            elif verb == "close":
                closed_id = rep.get("closed") or norm.get("id") or active_tab
                if closed_id:
                    self.snapshots.invalidate(str(closed_id))
                    if opened_ephemeral_id and (
                        str(closed_id) == opened_ephemeral_id
                        or opened_ephemeral_id.startswith(str(closed_id))
                    ):
                        ephemeral_closed = True
                    if newly_opened_id and (
                        str(closed_id) == newly_opened_id
                        or newly_opened_id.startswith(str(closed_id))
                    ):
                        newly_opened_id = None
                    if active_tab and (
                        str(closed_id) == active_tab or active_tab.startswith(str(closed_id))
                    ):
                        active_tab = None
                    with self._lock:
                        if self._current_tab and (
                            str(closed_id) == self._current_tab
                            or self._current_tab.startswith(str(closed_id))
                        ):
                            self._current_tab = None

        def _run_chunked_fallback(start_idx: int) -> None:
            """Client-side chunked execution for legacy Search servers (e.g. no a.sleep or no open carry-over)."""
            nonlocal stopped, active_tab

            def _flush_chunk(chunk: List[Tuple[int, Dict[str, Any]]]) -> bool:
                nonlocal stopped, active_tab
                if not chunk:
                    return True
                if len(chunk) == 1:
                    c_idx, c_norm = chunk[0]
                    wire = _strip_internal(c_norm)
                    if "id" not in wire and active_tab:
                        wire["id"] = active_tab
                    rep = self.ask(wire, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                    rep = self._postprocess_step_reply(c_norm, rep, active_tab)
                    executed.append((c_idx, c_norm, rep))
                    _record_tab_effects(c_idx, c_norm, rep)
                    if "error" in rep and not rep.get("skipped") and stop_on_error:
                        stopped = c_idx
                        return False
                    return True

                wire_steps = [_strip_internal(n) for _, n in chunk]
                req: Dict[str, Any] = {
                    "do": "a.batch",
                    "steps": wire_steps,
                    "keepGoing": not stop_on_error,
                    "stopOnError": stop_on_error,
                }
                if active_tab:
                    req["id"] = active_tab
                rep = self.ask(req, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                if "error" in rep and "results" not in rep:
                    f_idx, f_norm = chunk[0]
                    executed.append((f_idx, f_norm, {"error": rep["error"]}))
                    if stop_on_error:
                        stopped = f_idx
                        return False
                    return True
                raw_res = rep.get("results") or []
                for pos, (c_idx, c_norm) in enumerate(chunk):
                    if pos >= len(raw_res):
                        break
                    s_rep = self._postprocess_step_reply(c_norm, raw_res[pos], active_tab)
                    executed.append((c_idx, c_norm, s_rep))
                    _record_tab_effects(c_idx, c_norm, s_rep)
                    if "error" in s_rep and not s_rep.get("skipped") and stop_on_error:
                        stopped = c_idx
                        return False
                if "stopped" in rep and stop_on_error:
                    rel = int(rep["stopped"])
                    stopped = chunk[rel][0] if 0 <= rel < len(chunk) else chunk[-1][0]
                    return False
                return True

            chunk: List[Tuple[int, Dict[str, Any]]] = []
            for idx in range(start_idx, len(normalized)):
                norm = normalized[idx]
                verb = norm["_verb"]
                if verb == "sleep":
                    if not _flush_chunk(chunk):
                        return
                    chunk = []
                    _ACTIVE_SOCKETS.sleep(norm["seconds"], cancel_key)
                    executed.append((idx, norm, {"ok": True, "slept": norm["seconds"]}))
                    continue
                if verb == "open":
                    if not _flush_chunk(chunk):
                        return
                    chunk = []
                    wire = _strip_internal(norm)
                    rep = self.ask(wire, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                    executed.append((idx, norm, rep))
                    _record_tab_effects(idx, norm, rep)
                    if "error" in rep and stop_on_error:
                        stopped = idx
                        return
                    continue
                if verb == "close":
                    if not _flush_chunk(chunk):
                        return
                    chunk = []
                    wire = _strip_internal(norm)
                    target = wire.get("id") or active_tab
                    if not target:
                        rep = {"error": "which tab? no active tab to close"}
                    else:
                        wire["id"] = target
                        rep = self.ask(wire, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                    executed.append((idx, norm, rep))
                    _record_tab_effects(idx, norm, rep)
                    if "error" in rep and stop_on_error:
                        stopped = idx
                        return
                    continue
                chunk.append((idx, norm))
            if stopped is None and chunk:
                _flush_chunk(chunk)

        try:
            # Fast single-step dispatch when there is 1 plain native step (no batch-only options).
            if (
                len(normalized) == 1
                and batch_obs is None
                and not auto_close_flag
                and step_secs_val is None
                and not normalized[0].get("optional")
            ):
                norm0 = normalized[0]
                if norm0["_verb"] == "sleep":
                    _ACTIVE_SOCKETS.sleep(norm0["seconds"], cancel_key)
                    executed.append((0, norm0, {"ok": True, "slept": norm0["seconds"]}))
                else:
                    wire0 = _strip_internal(norm0)
                    if "id" not in wire0 and active_tab and norm0["_verb"] != "open":
                        wire0["id"] = active_tab
                    rep0 = self.ask(wire0, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                    # Auto-open fallback if step 0 is navigate(url) with no active tab under < .yours
                    if (
                        norm0["_verb"] == "navigate"
                        and active_tab is None
                        and "id" not in wire0
                        and str(rep0.get("error") or "").startswith("no tab")
                        and str(wire0.get("url") or "") not in ("back", "forward", "reload", "hard", "empty")
                    ):
                        open_wire = dict(wire0)
                        open_wire["do"] = "a.open"
                        rep0 = self.ask(open_wire, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                        norm0 = dict(norm0, _verb="open", do="a.open")
                    rep0 = self._postprocess_step_reply(norm0, rep0, active_tab)
                    executed.append((0, norm0, rep0))
                    _record_tab_effects(0, norm0, rep0)
                    if "error" in rep0 and stop_on_error:
                        stopped = 0
            else:
                # Single-socket native `a.batch` v2 fast path!
                wire_steps = [_strip_internal(n) for n in normalized]
                req: Dict[str, Any] = {
                    "do": "a.batch",
                    "steps": wire_steps,
                    "keepGoing": not stop_on_error,
                    "stopOnError": stop_on_error,
                }
                if active_tab:
                    req["id"] = active_tab
                if batch_settle is not None:
                    req["settle"] = batch_settle
                if batch_obs is not None:
                    req["observe"] = batch_obs
                if auto_close_flag:
                    req["autoClose"] = True
                if step_secs_val is not None:
                    req["stepSeconds"] = step_secs_val

                reply = self.ask(req, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)

                # Step 0 navigate auto-open fallback when access < "Your tabs too" and no active tab
                raw_results = reply.get("results") if isinstance(reply.get("results"), list) else None
                if (
                    raw_results
                    and len(raw_results) >= 1
                    and normalized[0]["_verb"] == "navigate"
                    and active_tab is None
                    and "id" not in normalized[0]
                    and str(raw_results[0].get("error") or "").startswith("no tab")
                    and str(normalized[0].get("url") or "") not in ("back", "forward", "reload", "hard", "empty")
                ):
                    normalized[0] = dict(normalized[0], _verb="open", do="a.open")
                    req["steps"] = [_strip_internal(n) for n in normalized]
                    reply = self.ask(req, timeout=batch_timeout, check_ok=False, cancel_key=cancel_key)
                    raw_results = reply.get("results") if isinstance(reply.get("results"), list) else None

                if "error" in reply and raw_results is None:
                    executed.append((0, normalized[0], {"error": reply["error"]}))
                    if stop_on_error:
                        stopped = 0
                else:
                    raw_results = raw_results or []
                    fallback_reason = self._needs_legacy_batch_fallback(normalized, raw_results)
                    if fallback_reason is not None:
                        # Preserve already-succeeded prefix steps (e.g. step 0 a.open), then run rest chunked!
                        resume_at = 0
                        for pos, s_rep in enumerate(raw_results):
                            if pos >= len(normalized):
                                break
                            if "error" in s_rep:
                                resume_at = pos
                                break
                            norm_i = normalized[pos]
                            proc = self._postprocess_step_reply(norm_i, s_rep, active_tab)
                            executed.append((pos, norm_i, proc))
                            _record_tab_effects(pos, norm_i, proc)
                            resume_at = pos + 1
                        _run_chunked_fallback(resume_at)
                    else:
                        for pos, norm_i in enumerate(normalized):
                            if pos >= len(raw_results):
                                break
                            s_rep = self._postprocess_step_reply(norm_i, raw_results[pos], active_tab)
                            executed.append((pos, norm_i, s_rep))
                            _record_tab_effects(pos, norm_i, s_rep)
                            if "error" in s_rep and not s_rep.get("skipped") and stop_on_error:
                                stopped = pos
                                break
                        if stopped is None and "stopped" in reply and stop_on_error:
                            stopped = int(reply["stopped"])
                        if "observation" in reply:
                            top_observation = reply["observation"]
                        if auto_close_flag and opened_ephemeral_id:
                            # v2 Agent.swift always sets top-level "ok" and runs closeOpenedBenchTabs() on autoClose;
                            # mock_server sets "autoClosed". Legacy servers set neither and fall through to finally:.
                            if reply.get("closed") or reply.get("autoClosed") or ("ok" in reply):
                                ephemeral_closed = True
                                if active_tab == opened_ephemeral_id:
                                    active_tab = None
                                if newly_opened_id == opened_ephemeral_id:
                                    newly_opened_id = None
        finally:
            if opened_ephemeral_id and not ephemeral_closed:
                try:
                    self.ask({"do": "a.close", "id": opened_ephemeral_id}, timeout=10.0, check_ok=False)
                except Exception:
                    pass
                self.snapshots.invalidate(opened_ephemeral_id)
                if active_tab == opened_ephemeral_id:
                    active_tab = None
                if newly_opened_id == opened_ephemeral_id:
                    newly_opened_id = None

        # Collect any captured screenshots/SoM frames so MCP callers never lose images!
        images: List[Dict[str, Any]] = []
        for idx, norm, rep in executed:
            if norm["_verb"] in ("shot", "capture") and "error" not in rep:
                raw_b64, fmt = _extract_image_b64(rep)
                if raw_b64 or rep.get("path"):
                    images.append({
                        "step": idx + 1,
                        "verb": norm["_verb"],
                        "jpeg": raw_b64,
                        "format": fmt,
                        "path": rep.get("path"),
                        "width": rep.get("width"),
                        "height": rep.get("height"),
                        "pageWidth": rep.get("pageWidth", rep.get("width")),
                        "pageHeight": rep.get("pageHeight", rep.get("height")),
                        "inline": norm["_meta"].get("inline"),
                    })
        if isinstance(top_observation, dict):
            obs_b64, obs_fmt = _extract_image_b64(top_observation)
            if obs_b64 or top_observation.get("path"):
                images.append({
                    "step": len(executed),
                    "verb": "observe",
                    "jpeg": obs_b64,
                    "format": obs_fmt,
                    "path": top_observation.get("path"),
                    "width": top_observation.get("width"),
                    "height": top_observation.get("height"),
                    "pageWidth": top_observation.get("pageWidth", top_observation.get("width")),
                    "pageHeight": top_observation.get("pageHeight", top_observation.get("height")),
                    "inline": None,
                })

        rendered_results, rendered_text = self._render_batch_output(
            executed,
            output,
            stopped,
            newly_opened_id=newly_opened_id,
            observation=top_observation,
        )
        has_hard_error = any("error" in r and not r.get("skipped") for _, _, r in executed)
        out_dict: Dict[str, Any] = {
            "ok": stopped is None and not has_hard_error,
            "tab_id": active_tab,
            "steps": len(normalized),
            "completed": len(executed),
            "stopped": stopped,
            "results": rendered_results,
            "text": rendered_text,
        }
        if images:
            out_dict["images"] = images
        if top_observation is not None:
            out_dict["observation"] = top_observation
        return out_dict

    def _render_batch_output(
        self,
        executed: List[Tuple[int, Dict[str, Any], Dict[str, Any]]],
        output: str,
        stopped: Optional[int],
        *,
        newly_opened_id: Optional[str] = None,
        observation: Any = None,
    ) -> Tuple[List[Dict[str, Any]], str]:
        if not executed:
            return [], ""

        last_idx = executed[-1][0]
        entries: List[Dict[str, Any]] = []
        lines: List[str] = []

        if output == "last":
            idx, norm, rep = executed[-1]
            verb = norm["_verb"]
            text = (
                rep.get("text")
                if verb in ("console", "network") and "text" in rep
                else format_answer(verb, rep, compact=(verb == "close"))
            )
            if newly_opened_id and verb != "open" and f"tabId: {newly_opened_id}" not in text:
                text = f"tabId: {newly_opened_id}\n{text}" if text else f"tabId: {newly_opened_id}"
            earlier_extra: List[str] = []
            for _, _, prev_rep in executed[:-1]:
                earlier_extra.extend(_format_decorations(prev_rep))
            if earlier_extra:
                text = text + "\n" + "\n".join(earlier_extra)
            if observation is not None:
                obs_str = format_observation(observation)
                if obs_str:
                    text = f"{text}\n{obs_str}" if text else obs_str
            if stopped is not None:
                text += f"\nstopped at step {stopped + 1}"
            entries.append({"step": idx + 1, "do": verb, "result": rep, "text": text})
            return entries, text

        for idx, norm, rep in executed:
            verb = norm["_verb"]
            is_err = "error" in rep and not rep.get("skipped")
            if output == "errors" and not is_err:
                continue

            use_compact = output == "compact" and (idx != last_idx or verb == "close") and not is_err
            if verb in ("console", "network") and "text" in rep and not is_err:
                step_text = str(rep["text"])
            else:
                step_text = format_answer(verb, rep, compact=use_compact)

            entry = {"step": idx + 1, "do": verb, "result": rep, "text": step_text}
            entries.append(entry)
            lines.append(f"{idx + 1}. {verb}: {step_text}")

        if output == "errors" and not lines:
            out_txt = f"ok ({len(executed)} steps, 0 errors)"
            if observation is not None:
                obs_str = format_observation(observation)
                if obs_str:
                    out_txt += f"\n{obs_str}"
            return [], out_txt

        if observation is not None:
            obs_str = format_observation(observation)
            if obs_str:
                lines.append(obs_str)
        if stopped is not None:
            lines.append(f"stopped at step {stopped + 1}")
        return entries, "\n".join(lines)

    # MARK: - High-Level One-Shot & Parallel `browse()`

    def audit(
        self,
        tab_id: Optional[str] = None,
        *,
        browsing: bool = False,
        cancel_key: Optional[str] = None,
        **read_options: Any,
    ) -> Tuple[Dict[str, Any], Dict[str, Any], Dict[str, Any]]:
        """Read the page and error logs from one pinned tab, even if current_tab changes."""
        pinned = self._resolve_tab(tab_id, remember=not browsing)
        with self._lock:
            # Browse already has a fresh tab. For standalone inspection, first
            # measure a serial call to avoid thread overhead on fast connections.
            parallel = bool(pinned) and (browsing or self._parallel_inspect)
        start = time.monotonic()
        common = dict(remember=False, cancel_key=cancel_key)
        read_options.setdefault("seed_cache", not browsing)
        if parallel:
            pool = self._executor("audit")
            console = pool.submit(self.console, pinned, only_errors=True, limit=50, **common)
            network = pool.submit(self.network, pinned, failed_only=True, limit=50, **common)
            try:
                page = self.read(pinned, **read_options, **common)
            finally:
                # A failed read must not race the caller's tab cleanup.
                self._join_workers((console, network), cancel_key)
            logs, requests = console.result(), network.result()
        else:
            page = self.read(pinned, **read_options, **common)
            target = page.get("tab") or pinned
            if not target:
                raise Refused("audit: Search did not identify the tab")
            logs = self.console(target, only_errors=True, limit=50, **common)
            requests = self.network(target, failed_only=True, limit=50, **common)
        if not browsing:
            # Hysteresis avoids switching back and forth around the cutoff.
            elapsed = time.monotonic() - start
            with self._lock:
                self._parallel_inspect = elapsed >= (0.0005 if parallel else 0.0015)
        return page, logs, requests

    def _browse_one(
        self,
        url: str,
        *,
        mode: str,
        js: Optional[str],
        wait: Optional[Any],
        keep_open: bool,
        private: bool,
        mobile: bool,
        filter: str,
        ref: Optional[str],
        selector: Optional[str],
        max_items: Optional[int],
        max_chars: Optional[int],
        viewport_only: bool,
        coords: Optional[bool],
        compact: bool,
        timeout: Optional[float],
        width: Optional[float],
        height: Optional[float],
        scale: Optional[float],
        quality: Optional[float],
        max_dim: Optional[int],
        format: Optional[str],
        annotate: bool,
        path: Optional[str],
        remember_if_kept: bool,
        cancel_key: Optional[str],
    ) -> Dict[str, Any]:
        should_remember = bool(keep_open and remember_if_kept)
        opened = self.open(
            url=url,
            private=private,
            wait=True,
            seconds=timeout,
            mobile=mobile,
            width=width,
            height=height,
            close_on_cancel=not keep_open,
            remember=should_remember,
            cancel_key=cancel_key,
        )
        tid = opened.get("id")
        if not tid:
            raise Refused(f"failed to open tab for {url}")

        try:
            if opened.get("failure"):
                error = str(opened["failure"])
                return {
                    "ok": False, "url": url, "mode": mode, "failure": error,
                    "error": error, "text": f"ERROR ({url}): {error}",
                    "tab_id": tid if keep_open else None, "kept_open": keep_open,
                }
            if wait is not None:
                if isinstance(wait, bool):
                    raise Refused("browse wait cannot be a boolean; use a dict, selector string, or finite seconds")
                if isinstance(wait, dict):
                    self.wait_for(
                        tab_id=tid,
                        selector=wait.get("selector"),
                        text=wait.get("text"),
                        idle=bool(wait.get("idle")),
                        gone=bool(wait.get("gone")),
                        url=wait.get("url"),
                        seconds=wait.get("seconds"),
                        remember=should_remember,
                        cancel_key=cancel_key,
                    )
                elif isinstance(wait, str):
                    self.wait_for(tab_id=tid, selector=wait, remember=should_remember, cancel_key=cancel_key)
                elif isinstance(wait, (int, float)):
                    secs = _parse_finite_float(wait, "wait", min_value=0.0)
                    _ACTIVE_SOCKETS.sleep(min(MAX_SLEEP_SECONDS, secs), cancel_key)
                else:
                    raise Refused("browse wait must be a dict, selector string, or finite seconds")

            result: Dict[str, Any] = {
                "ok": True,
                "url": opened.get("url") or url,
                "title": opened.get("title") or "",
                "mode": mode,
                "tab_id": tid if keep_open else None,
                "kept_open": keep_open,
            }
            if opened.get("timeout"):
                result["timeout"] = True

            # Seed diff cache whenever tab is kept open (even in parallel multi-URL browse!).
            should_seed_kept = bool(keep_open and not ref and not selector)

            if mode == "read":
                r = self.read(
                    tab_id=tid,
                    filter=filter,
                    ref=ref,
                    selector=selector,
                    max_items=max_items,
                    viewport_only=viewport_only,
                    coords=coords,
                    compact=compact,
                    remember=should_remember,
                    seed_cache=should_seed_kept,
                    cancel_key=cancel_key,
                )
                page_text = truncate_text(r.get("page", ""), max_chars)
                result["page"] = page_text
                result["count"] = r.get("count", 0)
                result["text"] = page_text

            elif mode in ("text", "reader"):
                r = self.text(
                    tab_id=tid,
                    max_chars=max_chars,
                    ref=ref,
                    mode="reader" if mode == "reader" else None,
                    remember=should_remember,
                    cancel_key=cancel_key,
                )
                result["title"] = r.get("title") or result["title"]
                result["url"] = r.get("url") or result["url"]
                body = truncate_text(r.get("text", ""), max_chars)
                result["content"] = body
                result["truncated"] = bool(r.get("truncated"))
                result["text"] = f"{result['title']} — {result['url']}\n\n{body}"

            elif mode == "js":
                if not js:
                    raise Refused("browse(mode='js') requires 'js' code")
                r = self.js(js, tab_id=tid, max_chars=max_chars, remember=should_remember, cancel_key=cancel_key)
                result["value"] = r.get("value")
                result["text"] = format_answer("js", r)

            elif mode == "audit":
                r_read, r_console, r_network = self.audit(
                    tab_id=tid, filter=filter, ref=ref, selector=selector,
                    max_items=max_items, viewport_only=viewport_only, coords=coords,
                    compact=compact, browsing=True, seed_cache=should_seed_kept,
                    cancel_key=cancel_key,
                )
                page_text = truncate_text(r_read.get("page", ""), max_chars)
                result["page"] = page_text
                result["count"] = r_read.get("count", 0)
                result["console_errors"] = r_console["messages"]
                result["failed_requests"] = r_network["requests"]
                summary = [
                    page_text,
                    f"\n--- Console errors ({len(r_console['messages'])}) ---\n{r_console['text']}",
                    f"\n--- Failed requests ({len(r_network['requests'])}) ---\n{r_network['text']}",
                ]
                result["text"] = "\n".join(summary)

            elif mode in ("shot", "screenshot"):
                r = self.shot(
                    tab_id=tid,
                    scale=scale,
                    quality=quality,
                    path=path,
                    ref=ref,
                    selector=selector,
                    format=format,
                    max_dim=max_dim,
                    annotate=annotate,
                    remember=should_remember,
                    cancel_key=cancel_key,
                )
                result["shot"] = r
                result["text"] = format_answer("shot", r)

            elif mode == "capture":
                r = self.capture(
                    tab_id=tid,
                    annotate=True if annotate is None else bool(annotate),
                    scale=0.5 if scale is None else scale,
                    quality=0.7 if quality is None else quality,
                    max_dim=1280 if max_dim is None else max_dim,
                    viewport_only=viewport_only,
                    coords=False if coords is None else bool(coords),
                    path=path,
                    format=format,
                    remember=should_remember,
                    cancel_key=cancel_key,
                )
                result["capture"] = r
                result["shot"] = r
                result["page"] = truncate_text(r.get("page", ""), max_chars)
                result["text"] = format_answer("capture", r)

            else:
                raise Refused(f"browse: unknown mode “{mode}” (expected read|text|reader|js|audit|shot|capture)")

            if result.get("timeout"):
                result["text"] += "\n(still loading)"
            return result
        finally:
            if not keep_open:
                try:
                    self.ask({"do": "a.close", "id": tid}, timeout=10.0, check_ok=False)
                except Exception:
                    pass
                self.snapshots.invalidate(tid)

    def browse(
        self,
        url: Optional[str] = None,
        urls: Optional[Sequence[str]] = None,
        mode: str = "read",
        js: Optional[str] = None,
        wait: Optional[Any] = None,
        keep_open: bool = False,
        private: bool = False,
        mobile: bool = False,
        filter: str = "interactive",
        max_items: Optional[int] = None,
        max_chars: Optional[int] = None,
        viewport_only: bool = False,
        workers: int = 6,
        timeout: Optional[float] = None,
        *,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coords: Optional[bool] = None,
        compact: bool = False,
        width: Optional[float] = None,
        height: Optional[float] = None,
        scale: Optional[float] = None,
        quality: Optional[float] = None,
        max_dim: Optional[int] = None,
        format: Optional[str] = None,
        annotate: bool = False,
        path: Optional[str] = None,
        cancel_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        """One-shot or parallel multi-URL open -> wait -> extract -> auto-close.

        Modes: `"read"`, `"text"`, `"reader"`, `"js"`, `"audit"`, `"shot"`, `"capture"`.
        When `urls` is provided, runs up to `min(workers, MAX_PARALLEL_WORKERS, len(urls))`
        tabs concurrently (up to 12; default `workers=6`), preserving input order and isolating
        per-URL errors.
        """
        if mode not in ("read", "text", "reader", "js", "audit", "shot", "screenshot", "capture"):
            raise Refused(f"browse: unknown mode “{mode}” (expected read|text|reader|js|audit|shot|capture)")
        if mode == "js" and not js:
            raise Refused("browse(mode='js') requires 'js' code")
        if selector is not None:
            if not isinstance(selector, str) or not selector.strip():
                raise Refused("browse selector must be a non-empty string")
        if timeout is not None:
            timeout = _parse_finite_float(timeout, "timeout", min_value=0.0)
        if wait is not None:
            if isinstance(wait, bool):
                raise Refused("browse wait cannot be a boolean; use a dict, selector string, or finite seconds")
            if isinstance(wait, (int, float)):
                _parse_finite_float(wait, "wait", min_value=0.0)
            elif isinstance(wait, dict):
                if wait.get("seconds") is not None:
                    _parse_finite_float(wait["seconds"], "wait.seconds", min_value=0.0)
            elif not isinstance(wait, str):
                raise Refused("browse wait must be a dict, selector string, or finite seconds")

        if urls is not None:
            if isinstance(urls, (str, bytes)) or not isinstance(urls, Iterable):
                raise Refused("urls must be a list of URL strings")
            url_list = [str(u) for u in urls if u]
            if not url_list:
                raise Refused("browse: 'urls' must be a non-empty list")
            if isinstance(workers, bool):
                raise Refused("workers must be an integer")
            max_workers = max(1, min(int(workers), MAX_PARALLEL_WORKERS, len(url_list)))
            results: List[Optional[Dict[str, Any]]] = [None] * len(url_list)

            def _run_one(index: int, target_url: str) -> None:
                try:
                    results[index] = self._browse_one(
                        target_url,
                        mode=mode,
                        js=js,
                        wait=wait,
                        keep_open=keep_open,
                        private=private,
                        mobile=mobile,
                        filter=filter,
                        ref=ref,
                        selector=selector,
                        max_items=max_items,
                        max_chars=max_chars,
                        viewport_only=viewport_only,
                        coords=coords,
                        compact=compact,
                        timeout=timeout,
                        width=width,
                        height=height,
                        scale=scale,
                        quality=quality,
                        max_dim=max_dim,
                        format=format,
                        annotate=annotate,
                        path=None,
                        remember_if_kept=False,
                        cancel_key=cancel_key,
                    )
                except Exception as exc:
                    results[index] = {
                        "ok": False,
                        "url": target_url,
                        "mode": mode,
                        "error": str(exc),
                        "text": f"ERROR ({target_url}): {exc}",
                    }

            # Only queue one runner per requested slot, not one future per URL.
            jobs = iter(enumerate(url_list))
            jobs_lock = threading.Lock()

            def _run_slot() -> None:
                while not cancel_key or not _ACTIVE_SOCKETS.is_aborted(cancel_key):
                    with jobs_lock:
                        job = next(jobs, None)
                    if job is None:
                        return
                    _run_one(*job)

            pool = self._executor("browse")
            futures = [pool.submit(_run_slot) for _ in range(max_workers)]
            self._join_workers(futures, cancel_key)
            for fut in futures:
                fut.result()

            final_results = [r for r in results if r is not None]
            sections = [
                f"=== [{i + 1}/{len(final_results)}] {r['url']} ===\n{r.get('text', '')}"
                for i, r in enumerate(final_results)
            ]
            return {
                "ok": all(r.get("ok") for r in final_results),
                "mode": mode,
                "count": len(final_results),
                "results": final_results,
                "text": "\n\n".join(sections),
            }

        if not url:
            raise Refused("browse requires 'url' or 'urls'")

        return self._browse_one(
            url,
            mode=mode,
            js=js,
            wait=wait,
            keep_open=keep_open,
            private=private,
            mobile=mobile,
            filter=filter,
            ref=ref,
            selector=selector,
            max_items=max_items,
            max_chars=max_chars,
            viewport_only=viewport_only,
            coords=coords,
            compact=compact,
            timeout=timeout,
            width=width,
            height=height,
            scale=scale,
            quality=quality,
            max_dim=max_dim,
            format=format,
            annotate=annotate,
            path=path,
            remember_if_kept=True,
            cancel_key=cancel_key,
        )
