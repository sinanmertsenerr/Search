"""Shared stdlib-only client library for Search's bench.sock Unix IPC.

Used by both `mcp/search_mcp.py` (MCP server) and `mcp/search_cli.py` (fast CLI),
and importable directly by Python automation scripts.

Zero external dependencies; Python 3.9+ compatible.
"""

from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
import difflib
import json
import math
import mimetypes
import os
import re
import socket
import subprocess
import tempfile
import threading
import time
from typing import Any, Callable, Dict, Iterable, List, Optional, Pattern, Sequence, Tuple, Union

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
    "ALL_BATCH_VERBS",
    "VERB_ALIASES",
    "MUTATING_VERBS",
    "SETTLE_VERBS",
    # Transport & socket resolution
    "normalize_world",
    "resolve_socket",
    "connect",
    "ask_socket",
    # Shared helpers
    "normalize_step",
    "compile_regex_safe",
    "filter_viewport_lines",
    "truncate_text",
    "parse_read_page",
    "format_read_elements",
    "format_tab_line",
    "format_console_messages",
    "format_network_requests",
    "format_answer",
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
MAX_PARALLEL_WORKERS = 12
SCROLL_TICK_PX = 100.0
MOBILE_VIEWPORT = (390.0, 844.0)

# Verbs accepted by normalize_step() and execute_batch().
# Matches every a.* verb in Sources/Search/Agent.swift plus local `sleep`.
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
    "eval": "js",
    "screenshot": "shot",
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

_NATIVE_VERB_MAP: Dict[str, str] = {
    v: f"a.{v}" for v in ALL_BATCH_VERBS if v != "sleep"
}


# MARK: - Exceptions


class Refused(Exception):
    """Search refused a command or client parameters were invalid."""


class SearchTimeout(Refused):
    """Search did not respond before the socket timeout elapsed."""


class SocketUnavailable(Refused):
    """Search's bench.sock is unavailable or connection failed."""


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
      2. `SEARCH_SOCKET` env var
      3. Explicit `world` > `SEARCH_WORLD` env > `SEARCH_PROBE` env
         -> `~/Library/Application Support/Search (<world>)/bench.sock`
         (matching Sources/Search/Store.swift and ./bench)
      4. Default: `~/Library/Application Support/Search/bench.sock`
    """
    if socket_path:
        return os.path.expanduser(socket_path)
    env_sock = os.environ.get("SEARCH_SOCKET", "").strip()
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
    if os.environ.get("SEARCH_SOCKET", "").strip():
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


def _search_process_running() -> bool:
    try:
        return subprocess.run(
            ["pgrep", "-x", "Search"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
            check=False,
        ).returncode == 0
    except Exception:
        return False


def connect(
    socket_path: str,
    timeout: float = DEFAULT_TIMEOUT,
    auto_launch: bool = True,
    world: Optional[str] = None,
) -> socket.socket:
    """Connect to Search's AF_UNIX socket, optionally launching Search.app once.

    Fast path: single direct AF_UNIX connect (~0.01 ms on macOS).
    Auto-launch only runs when `auto_launch=True` AND targeting the default
    installed browser socket (never for custom sockets or test worlds).
    Uses exponential connect-probe backoff (15 ms -> 200 ms, capped at 10 s).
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
                "“Let Claude use Search”."
            ) from first_err
        if _search_process_running():
            raise SocketUnavailable(
                "Search is running but isn't listening. Turn on Settings › General › "
                "“Let Claude use Search”."
            ) from first_err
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
            "“Let Claude use Search”."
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
) -> Dict[str, Any]:
    """Send one NDJSON command and return the decoded JSON reply dict.

    Reads 64 KB chunks into a bytearray and breaks immediately on `\\n`
    without waiting for socket EOF.
    """
    payload_obj = dict(cmd)
    if from_tag:
        payload_obj.setdefault("from", from_tag)
    wire = (json.dumps(payload_obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")

    sock = connect(socket_path, timeout=timeout, auto_launch=auto_launch, world=world)
    buf = bytearray()
    nl_pos = -1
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
    except (socket.timeout, TimeoutError) as exc:
        raise SearchTimeout(f"Search didn't answer within {timeout:g}s") from exc
    except OSError as exc:
        raise SocketUnavailable(f"Search didn't answer ({exc})") from exc
    finally:
        sock.close()

    raw_line = bytes(buf[:nl_pos] if nl_pos != -1 else buf)
    if not raw_line.strip():
        raise SocketUnavailable("Search closed connection without answering")
    try:
        decoded = json.loads(raw_line.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise Refused(f"invalid JSON from Search: {exc}") from exc
    if not isinstance(decoded, dict):
        raise Refused("Search returned non-object JSON reply")
    answer = decoded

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
    return num


def _write_private_bytes(path: str, data: bytes) -> str:
    """Atomically write bytes to `path` at mode 0o600 (never world-readable)."""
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


def _parse_xy(value: Any, label: str) -> Tuple[float, float]:
    if not isinstance(value, (list, tuple)) or len(value) != 2:
        raise Refused(f"{label} must be a 2-element [x, y] list")
    return _parse_finite_float(value[0], f"{label}[0]"), _parse_finite_float(value[1], f"{label}[1]")


def normalize_step(step: Dict[str, Any]) -> Dict[str, Any]:
    """Validate and translate a batch/CLI step into a normalized wire/local step.

    Returns a dict with:
      - `"_verb"`: canonical verb name (e.g. `"click"`, `"sleep"`, `"read"`)
      - `"do"`: `"a.<verb>"` for native Search commands, or `"sleep"` for local delay
      - `"_meta"`: optional client-side post-processing options (e.g. `diff`,
        `viewport_only`, `pattern`, `only_errors`, `failed_only`, `limit`, `path`,
        `max_chars`) stripped from the wire dict before sending to `bench.sock`.

    Wire translations match `Sources/Search/Agent.swift` and `mcp/search_mcp.py`:
      - `goto` -> `navigate`, `eval` -> `js`, `screenshot` -> `shot`,
        `left_click`/`double_click`/`triple_click`/`right_click` -> `click` (+ `button`),
        `left_click_drag` -> `drag`, `scroll_to` -> `scroll`
      - `coordinate` -> `x`, `y`
      - `to_coordinate` -> `toX`, `toY`
      - `to_ref` -> `toRef`
      - `modifiers` -> `mods`
      - `scroll_direction`/`direction` + `scroll_amount`/`amount` -> `dx`, `dy` (* 100 px)
      - `key`: accepts `keys`, `text`, or `key` -> wire field `"keys"` (per Agent.swift:552)
      - `sleep` or `wait` with only `seconds`/`duration` (no `selector`/`text`/`idle`/`load`)
        -> local `"sleep"` step
    """
    if not isinstance(step, dict):
        raise Refused("batch step must be an object")
    s = dict(step)
    raw_verb = s.pop("do", None)
    if raw_verb is None:
        raw_verb = s.pop("action", None)
    if not isinstance(raw_verb, str) or not raw_verb.strip():
        raise Refused("batch step requires 'do' (or 'action')")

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

    if "settle" in s:
        settle_val = _parse_optional_bool(s["settle"], "settle")
        if settle_val is None:
            s.pop("settle", None)
        elif verb not in SETTLE_VERBS:
            raise Refused(f"{verb} step does not support 'settle' (only click, type, key, drag)")
        else:
            s["settle"] = settle_val

    # Distinguish local sleep from a.wait
    if verb == "sleep":
        dur = s.pop("seconds", s.pop("duration", None))
        if dur is None:
            dur = 1.0
        secs = _parse_finite_float(dur, "sleep seconds", min_value=0.0)
        return {"do": "sleep", "_verb": "sleep", "seconds": min(MAX_SLEEP_SECONDS, secs), "_meta": meta}

    if verb == "wait":
        has_condition = any(s.get(k) for k in ("selector", "text", "idle", "load"))
        has_duration = ("duration" in s and s["duration"] is not None) or (
            "seconds" in s and s["seconds"] is not None
        )
        if not has_condition and has_duration:
            dur = s.pop("duration", s.pop("seconds", 1.0))
            secs = _parse_finite_float(dur, "wait seconds", min_value=0.0)
            return {"do": "sleep", "_verb": "sleep", "seconds": min(MAX_SLEEP_SECONDS, secs), "_meta": meta}
        s.pop("load", None)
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
            meta["diff"] = bool(s.pop("diff"))
        if "viewport_only" in s:
            meta["viewport_only"] = bool(s.pop("viewport_only"))
        if "viewportOnly" in s:
            meta["viewport_only"] = bool(s.pop("viewportOnly"))

    elif verb == "find":
        if not isinstance(s.get("query"), str) or not s["query"].strip():
            raise Refused("find step requires 'query'")
        if "max_items" in s and "max" not in s:
            max_items = s.pop("max_items")
            if max_items is not None:
                s["max"] = int(max_items)

    elif verb == "text":
        if "max_chars" in s:
            max_chars = s.pop("max_chars")
            if max_chars is not None:
                s.setdefault("max", int(max_chars))
                meta["max_chars"] = int(max_chars)

    elif verb == "fill":
        if not (s.get("ref") or s.get("selector")):
            raise Refused("fill step requires 'ref' or 'selector'")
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

    elif verb == "shot":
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
        if "path" in s:
            meta["path"] = s.pop("path")
        if "inline" in s:
            meta["inline"] = bool(s.pop("inline"))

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
        if not (s.get("ref") or s.get("selector") or (s.get("x") is not None and s.get("y") is not None)):
            raise Refused("upload step requires 'ref', 'selector', or 'coordinate'")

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
                    pos = f" @{el['x']},{el['y']}" if "x" in el and "y" in el else (" (offscreen)" if el.get("offscreen") else "")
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


def _format_decorations(answer: Dict[str, Any]) -> List[str]:
    extra: List[str] = []
    for d in answer.get("dialogs") or []:
        how = "accepted" if d.get("accepted") else "refused"
        answered = f", answered “{d['answered']}”" if d.get("answered") else ""
        extra.append(f"the page asked ({d.get('kind')}): {d.get('message')} — {how}{answered}")
    for t in answer.get("opened") or []:
        extra.append(f"the page opened a new tab of Claude's: {t}")
    return extra


def format_answer(verb: str, answer: Dict[str, Any], compact: bool = False) -> str:
    """Render a native `a.*` (or canonical verb) reply into concise text."""
    canon = verb[2:] if verb.startswith("a.") else verb
    if canon == "dialogs":
        if "error" in answer:
            return f"error: {answer['error']}"
        lines = []
        for d in answer.get("dialogs") or []:
            how = "accepted" if d.get("accepted") else "refused"
            answered = f", answered “{d['answered']}”" if d.get("answered") else ""
            lines.append(f"{d.get('kind')}: {d.get('message')} — {how}{answered}")
        return "\n".join(lines) or "nothing was asked"
    extra = _format_decorations(answer)
    clean = {k: v for k, v in answer.items() if k not in ("dialogs", "opened", "tab")}

    if "error" in clean:
        out = f"error: {clean['error']}"
    elif canon == "read":
        out = format_read_elements(clean)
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
            b64 = clean.get("jpeg") or ""
            out = f"{clean.get('width', '?')}×{clean.get('height', '?')} jpeg ({len(b64) * 3 // 4} B)"
    elif canon == "console":
        _, out = format_console_messages(clean)
    elif canon == "network":
        _, out = format_network_requests(clean)
    elif compact and canon in MUTATING_VERBS and clean.get("ok") is not False:
        notes: List[str] = ["ok"]
        if clean.get("navigated"):
            nav = clean["navigated"]
            notes.append(f"navigated → {nav.get('url', '')}")
        elif clean.get("url"):
            notes.append(f"url → {clean['url']}")
        if clean.get("note"):
            notes.append(str(clean["note"]))
        if canon == "close" and clean.get("closed"):
            notes = [f"closed {clean['closed']}"]
        out = " — ".join(notes)
    else:
        out = json.dumps(clean, ensure_ascii=False)

    return out + ("\n" + "\n".join(extra) if extra else "")


# MARK: - Thread-Safe Snapshot Cache


class SnapshotCache:
    """Thread-safe per-tab `(url, lines)` cache for compact `read_page` diffs."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._entries: Dict[str, Tuple[str, List[str]]] = {}

    def diff(
        self,
        tab_id: str,
        url: str,
        lines: Union[str, Sequence[str]],
    ) -> Dict[str, Any]:
        """Compute delta against the previous snapshot for `tab_id`.

        Auto-resets to a full snapshot when no prior entry exists or `url` changed.
        """
        cur_lines = lines.splitlines() if isinstance(lines, str) else list(lines)
        key = str(tab_id or "__default__")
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
                "text": "\n".join(cur_lines),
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
    ) -> None:
        """Record a baseline snapshot for `tab_id` without computing a diff."""
        cur_lines = lines.splitlines() if isinstance(lines, str) else list(lines)
        key = str(tab_id or "__default__")
        with self._lock:
            self._entries[key] = (url, list(cur_lines))

    def invalidate(self, tab_id: Optional[str]) -> None:
        if not tab_id:
            return
        with self._lock:
            self._entries.pop(str(tab_id), None)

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

    def navigate(self, url: str, wait: bool = True, seconds: Optional[float] = None) -> Dict[str, Any]:
        res = self._client.navigate(url, tab_id=self.id, wait=wait, seconds=seconds)
        self.info = res
        return res

    def wait_for(
        self,
        selector: Optional[str] = None,
        text: Optional[str] = None,
        idle: bool = False,
        seconds: Optional[float] = None,
    ) -> Dict[str, Any]:
        return self._client.wait_for(
            tab_id=self.id, selector=selector, text=text, idle=idle, seconds=seconds
        )

    def read(
        self,
        filter: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        max_items: Optional[int] = None,
        diff: bool = False,
        viewport_only: bool = False,
    ) -> Dict[str, Any]:
        return self._client.read(
            tab_id=self.id,
            filter=filter,
            ref=ref,
            selector=selector,
            max_items=max_items,
            diff=diff,
            viewport_only=viewport_only,
        )

    def find(self, query: str, max_items: Optional[int] = None) -> Dict[str, Any]:
        return self._client.find(query, tab_id=self.id, max_items=max_items)

    def text(self, max_chars: Optional[int] = None, ref: Optional[str] = None) -> Dict[str, Any]:
        return self._client.text(tab_id=self.id, max_chars=max_chars, ref=ref)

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
    ) -> Dict[str, Any]:
        return self._client.click(
            tab_id=self.id,
            ref=ref,
            selector=selector,
            coordinate=coordinate,
            button=button,
            modifiers=modifiers,
            settle=settle,
        )

    def hover(
        self,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
    ) -> Dict[str, Any]:
        return self._client.hover(tab_id=self.id, ref=ref, selector=selector, coordinate=coordinate)

    def type(
        self,
        text: str,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        keys: bool = False,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        return self._client.type(
            text,
            tab_id=self.id,
            ref=ref,
            selector=selector,
            coordinate=coordinate,
            keys=keys,
            settle=settle,
        )

    def fill(
        self,
        value: Any,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
    ) -> Dict[str, Any]:
        return self._client.fill(value, tab_id=self.id, ref=ref, selector=selector)

    def key(
        self,
        keys: str,
        repeat: Optional[int] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        return self._client.key(keys, tab_id=self.id, repeat=repeat, settle=settle)

    def scroll(
        self,
        dx: float = 0.0,
        dy: float = 0.0,
        direction: Optional[str] = None,
        amount: Optional[float] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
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
        )

    def drag(
        self,
        ref: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        to_ref: Optional[str] = None,
        to_coordinate: Optional[Sequence[float]] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        return self._client.drag(
            tab_id=self.id,
            ref=ref,
            coordinate=coordinate,
            to_ref=to_ref,
            to_coordinate=to_coordinate,
            settle=settle,
        )

    def shot(
        self,
        scale: Optional[float] = None,
        quality: Optional[float] = None,
        path: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        region: Optional[Sequence[float]] = None,
    ) -> Dict[str, Any]:
        return self._client.shot(
            tab_id=self.id, scale=scale, quality=quality, path=path, ref=ref, selector=selector, region=region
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
    ) -> Dict[str, Any]:
        return self._client.upload(paths, tab_id=self.id, ref=ref, selector=selector)

    def batch(
        self,
        steps: Sequence[Dict[str, Any]],
        output: str = "compact",
        stop_on_error: bool = True,
        timeout: Optional[float] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        return self._client.execute_batch(
            steps,
            tab_id=self.id,
            output=output,
            stop_on_error=stop_on_error,
            timeout=timeout,
            settle=settle,
        )


class SearchClient:
    """Thread-safe high-level client for Search's `bench.sock`."""

    def __init__(
        self,
        world: Optional[str] = None,
        socket_path: Optional[str] = None,
        timeout: float = DEFAULT_TIMEOUT,
        auto_launch: bool = True,
        from_tag: Optional[str] = None,
    ) -> None:
        self._lock = threading.RLock()
        self.world = normalize_world(world) if world is not None else None
        self.socket_path = resolve_socket(world=world, socket_path=socket_path)
        self.timeout = float(timeout)
        self.auto_launch = bool(auto_launch)
        self.from_tag = from_tag
        self._current_tab: Optional[str] = None
        self.snapshots = SnapshotCache()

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
            )
        except Refused as exc:
            # Clear stale current_tab when Search reports "no tab"
            if str(exc).startswith("no tab") and cmd.get("id"):
                with self._lock:
                    if self._current_tab == cmd.get("id"):
                        self._current_tab = None
            raise

    # MARK: - Core Tab & Navigation Methods

    def tabs(self) -> Dict[str, Any]:
        return self.ask({"do": "a.tabs"})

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
        remember: bool = True,
    ) -> Dict[str, Any]:
        if not isinstance(wait, bool):
            raise Refused("wait must be a boolean")
        req: Dict[str, Any] = {"do": "a.open", "url": url or "about:blank"}
        if show:
            req["show"] = True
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
        answer = self.ask(req, timeout=req_timeout)
        tid = answer.get("id")

        # Safety guard matching search_mcp.py: an older Search without private
        # support would open a regular tab; verify `shy` (already in describe(tab)).
        if private and tid and answer.get("shy") is not True:
            tabs_resp = self.ask({"do": "a.tabs"})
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

    def close(self, tab_id: Optional[str] = None) -> Dict[str, Any]:
        tid = self._resolve_tab(tab_id, remember=False)
        if not tid:
            raise Refused("which tab? specify tab_id or call tabs()")
        answer = self.ask({"do": "a.close", "id": tid})
        self.snapshots.invalidate(tid)
        with self._lock:
            if self._current_tab == tid:
                self._current_tab = None
        return answer

    def show(self, tab_id: Optional[str] = None) -> Dict[str, Any]:
        return self.ask(self._with_tab({"do": "a.show"}, tab_id))

    def navigate(
        self,
        url: str,
        tab_id: Optional[str] = None,
        wait: bool = True,
        seconds: Optional[float] = None,
    ) -> Dict[str, Any]:
        if not isinstance(wait, bool):
            raise Refused("wait must be a boolean")
        secs_val = _parse_finite_float(seconds, "seconds", min_value=0.0) if seconds is not None else None
        tid = self._resolve_tab(tab_id)
        if not tid and url not in ("back", "forward", "reload", "hard", "empty"):
            return self.open(url=url, wait=wait, seconds=secs_val)
        req: Dict[str, Any] = {"do": "a.navigate", "url": url}
        if tid:
            req["id"] = tid
        if not wait:
            req["wait"] = False
        if secs_val is not None:
            req["seconds"] = secs_val
        req_timeout = (secs_val + 5.0 + PATIENCE) if secs_val is not None else max(self.timeout, DEFAULT_TIMEOUT + PATIENCE)
        answer = self.ask(req, timeout=req_timeout)
        new_tid = answer.get("id") or tid
        if new_tid:
            self.snapshots.invalidate(new_tid)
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
        remember: bool = True,
    ) -> Dict[str, Any]:
        secs = 10.0 if seconds is None else _parse_finite_float(seconds, "seconds", min_value=0.0)
        req = self._with_tab({"do": "a.wait", "seconds": secs}, tab_id, remember=remember)
        if selector:
            req["selector"] = selector
        if text:
            req["text"] = text
        if idle:
            req["idle"] = True
        return self.ask(req, timeout=secs + 5.0 + PATIENCE)

    # MARK: - Reading & Inspection

    def _postprocess_read(
        self,
        answer: Dict[str, Any],
        tab_id: Optional[str],
        *,
        viewport_only: bool = False,
        diff: bool = False,
        seed: bool = False,
        scoped: bool = False,
    ) -> Dict[str, Any]:
        out = dict(answer)
        page_text = format_read_elements(out, viewport_only=viewport_only)
        out["page"] = page_text
        if scoped:
            # Scoped reads (`ref` or `selector`) must NEVER seed or overwrite
            # the tab's full-page SnapshotCache baseline.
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
            delta = self.snapshots.diff(cache_key, url, elem_lines)
            out["diff"] = delta
            if delta["is_diff"]:
                out["page"] = delta["text"]
            else:
                out["page"] = "\n".join([*header_lines, *elem_lines]) if header_lines else delta["text"]
        elif seed:
            cache_key = out.get("tab") or tab_id
            if cache_key:
                url, _, elem_lines = parse_read_page(page_text)
                self.snapshots.seed(str(cache_key), url, elem_lines)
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
        remember: bool = True,
    ) -> Dict[str, Any]:
        if selector is not None:
            if not isinstance(selector, str) or not selector.strip():
                raise Refused("read selector must be a non-empty string")
        req = self._with_tab({"do": "a.read"}, tab_id, remember=remember)
        if filter is not None:
            req["filter"] = filter
        if ref is not None:
            req["ref"] = ref
        if selector is not None:
            req["selector"] = selector
        if max_items is not None:
            req["max"] = int(max_items)
        answer = self.ask(req)
        tid = answer.get("tab") or req.get("id")
        if remember and tid and tab_id is None and self.current_tab is None:
            self.current_tab = tid
        is_scoped = (ref is not None) or (selector is not None)
        should_seed = bool(not diff and remember and not is_scoped and tid is not None)
        return self._postprocess_read(
            answer,
            tid,
            viewport_only=viewport_only,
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
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.find", "query": query}, tab_id, remember=remember)
        if max_items is not None:
            req["max"] = int(max_items)
        return self.ask(req)

    def text(
        self,
        tab_id: Optional[str] = None,
        max_chars: Optional[int] = None,
        *,
        ref: Optional[str] = None,
        remember: bool = True,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.text"}, tab_id, remember=remember)
        if ref is not None:
            req["ref"] = ref
        if max_chars is not None:
            req["max"] = int(max_chars)
        answer = self.ask(req)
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
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.js", "code": code}, tab_id, remember=remember)
        answer = self.ask(req)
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
    ) -> Dict[str, Any]:
        compile_regex_safe(pattern)
        req = self._with_tab({"do": "a.console", "clear": bool(clear)}, tab_id, remember=remember)
        answer = self.ask(req)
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
    ) -> Dict[str, Any]:
        compile_regex_safe(pattern)
        req = self._with_tab({"do": "a.network", "clear": bool(clear)}, tab_id, remember=remember)
        answer = self.ask(req)
        reqs, rendered = format_network_requests(
            answer, pattern=pattern, failed_only=failed_only, limit=limit, max_chars=max_chars
        )
        return {"since": answer.get("since"), "requests": reqs, "count": len(reqs), "text": rendered}

    # MARK: - Interaction, Screenshots, Resize, Dialogs, Upload

    def _invalidate_if_navigated(self, tab_id: Optional[str], answer: Dict[str, Any]) -> None:
        if tab_id and (answer.get("navigated") or answer.get("url")):
            self.snapshots.invalidate(tab_id)

    def click(
        self,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        button: str = "left",
        modifiers: Optional[str] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        req = self._with_tab({"do": "a.click", "button": button}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        if coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if modifiers:
            req["mods"] = modifiers
        if settle_val is not None:
            req["settle"] = settle_val
        answer = self.ask(req)
        self._invalidate_if_navigated(req.get("id"), answer)
        return answer

    def hover(
        self,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.hover"}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        if coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        return self.ask(req)

    def type(
        self,
        text: str,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        keys: bool = False,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        req = self._with_tab({"do": "a.type", "text": str(text)}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        if coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if keys:
            req["keys"] = True
        if settle_val is not None:
            req["settle"] = settle_val
        answer = self.ask(req)
        self._invalidate_if_navigated(req.get("id"), answer)
        return answer

    def fill(
        self,
        value: Any,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.fill", "value": value}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        return self.ask(req)

    def key(
        self,
        keys: str,
        tab_id: Optional[str] = None,
        repeat: Optional[int] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        req = self._with_tab({"do": "a.key", "keys": keys}, tab_id)
        if repeat is not None:
            req["repeat"] = int(repeat)
        if settle_val is not None:
            req["settle"] = settle_val
        answer = self.ask(req)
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
    ) -> Dict[str, Any]:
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
        if coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        return self.ask(req)

    def drag(
        self,
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        coordinate: Optional[Sequence[float]] = None,
        to_ref: Optional[str] = None,
        to_coordinate: Optional[Sequence[float]] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        settle_val = _parse_optional_bool(settle, "settle")
        req = self._with_tab({"do": "a.drag"}, tab_id)
        if ref:
            req["ref"] = ref
        if coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        if to_ref:
            req["toRef"] = to_ref
        if to_coordinate is not None:
            req["toX"], req["toY"] = _parse_xy(to_coordinate, "to_coordinate")
        if settle_val is not None:
            req["settle"] = settle_val
        answer = self.ask(req)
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
        region: Optional[Sequence[float]] = None,
        remember: bool = True,
    ) -> Dict[str, Any]:
        req = self._with_tab({"do": "a.shot"}, tab_id, remember=remember)
        if scale is not None:
            req["scale"] = _parse_finite_float(scale, "scale", min_value=0.01)
        if quality is not None:
            req["quality"] = _parse_finite_float(quality, "quality", min_value=0.01)
        if region is not None:
            if len(region) != 4:
                raise Refused("region must be [x0, y0, x1, y1]")
            x0, y0, x1, y1 = (_parse_finite_float(v, "region") for v in region)
            req.update(x=min(x0, x1), y=min(y0, y1), w=abs(x1 - x0), h=abs(y1 - y0))
        else:
            if ref:
                req["ref"] = ref
            if selector:
                req["selector"] = selector
        answer = self.ask(req)
        if path and answer.get("jpeg"):
            out_path = _write_private_bytes(path, base64.b64decode(answer["jpeg"]))
            answer = dict(answer)
            answer["path"] = out_path
        return answer

    def resize(
        self,
        width: float,
        height: float,
        tab_id: Optional[str] = None,
        mobile: Optional[bool] = None,
        *,
        remember: bool = True,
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
        return self.ask(req)

    def dialog(
        self,
        action: Optional[str] = None,
        tab_id: Optional[str] = None,
        text: Optional[str] = None,
        *,
        accept: Optional[bool] = None,
    ) -> Dict[str, Any]:
        if action is None and accept is None and text is None:
            return self.ask(self._with_tab({"do": "a.dialogs"}, tab_id))
        if action is not None:
            act = str(action).strip().lower()
            if act in ("list", "get", "read"):
                return self.ask(self._with_tab({"do": "a.dialogs"}, tab_id))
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
        return self.ask(req)

    def upload(
        self,
        paths: Sequence[str],
        tab_id: Optional[str] = None,
        ref: Optional[str] = None,
        selector: Optional[str] = None,
        *,
        coordinate: Optional[Sequence[float]] = None,
    ) -> Dict[str, Any]:
        files = encode_upload_files(paths)
        req = self._with_tab({"do": "a.upload", "files": files}, tab_id)
        if ref:
            req["ref"] = ref
        if selector:
            req["selector"] = selector
        if coordinate is not None:
            req["x"], req["y"] = _parse_xy(coordinate, "coordinate")
        return self.ask(req)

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

    # MARK: - Batch Orchestration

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
        tid = norm.get("id") or active_tab

        if verb == "read":
            is_diff = bool(meta.get("diff"))
            is_scoped = (norm.get("ref") is not None) or (norm.get("selector") is not None)
            return self._postprocess_read(
                reply,
                tid,
                viewport_only=bool(meta.get("viewport_only")),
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
        if verb == "shot":
            out = dict(reply)
            if meta.get("path") and out.get("jpeg"):
                out["path"] = _write_private_bytes(meta["path"], base64.b64decode(out["jpeg"]))
                if meta.get("inline") is False:
                    out.pop("jpeg", None)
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

    def execute_batch(
        self,
        steps: Sequence[Dict[str, Any]],
        tab_id: Optional[str] = None,
        output: str = "compact",
        stop_on_error: bool = True,
        timeout: Optional[float] = None,
        settle: Optional[bool] = None,
    ) -> Dict[str, Any]:
        """Execute a multi-step sequence with tab-ID carry-over and batch coalescing.

        - Validates and normalizes every step upfront.
        - Coalesces contiguous native `a.*` steps into a single `a.batch` socket call.
        - Splits around `open` (to propagate its newly created tab ID into later steps),
          local `sleep`, and `close`.
        - When step 0 is `open` and the final step is `close`, guarantees the opened
          tab is closed in a `finally` block even on mid-batch errors.
        - `output`: `"compact"` (default), `"last"`, `"all"`, or `"errors"`.
        - `settle`: optional bool propagated to `click`/`type`/`key`/`drag` steps that
          did not explicitly set `"settle"` (default `None` preserves server settling).
        """
        batch_settle = _parse_optional_bool(settle, "settle")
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

        # Guarantee cleanup when batch pattern is [open, ..., close]
        trailing_auto_close = (
            len(normalized) >= 2
            and normalized[0]["_verb"] == "open"
            and normalized[-1]["_verb"] == "close"
            and "id" not in normalized[-1]
        )
        opened_ephemeral_id: Optional[str] = None
        ephemeral_closed = False

        # Recorded tuples: (step_index, norm_step, reply_dict)
        executed: List[Tuple[int, Dict[str, Any], Dict[str, Any]]] = []
        stopped: Optional[int] = None

        def _flush_chunk(chunk: List[Tuple[int, Dict[str, Any]]]) -> bool:
            """Execute a contiguous slice of native steps. Returns False if stopped."""
            nonlocal stopped, active_tab
            if not chunk:
                return True
            if len(chunk) == 1:
                idx, norm = chunk[0]
                wire = _strip_internal(norm)
                if "id" not in wire and active_tab:
                    wire["id"] = active_tab
                reply = self.ask(wire, timeout=batch_timeout, check_ok=False)
                reply = self._postprocess_step_reply(norm, reply, active_tab)
                executed.append((idx, norm, reply))
                if "error" in reply and stop_on_error:
                    stopped = idx
                    return False
                return True

            wire_steps = [_strip_internal(norm) for _, norm in chunk]
            req: Dict[str, Any] = {
                "do": "a.batch",
                "steps": wire_steps,
                "keepGoing": not stop_on_error,
            }
            if active_tab:
                req["id"] = active_tab
            reply = self.ask(req, timeout=batch_timeout, check_ok=False)
            if "error" in reply and "results" not in reply:
                first_idx, first_norm = chunk[0]
                executed.append((first_idx, first_norm, {"error": reply["error"]}))
                if stop_on_error:
                    stopped = first_idx
                    return False
                return True

            raw_results = reply.get("results") or []
            for pos, (idx, norm) in enumerate(chunk):
                if pos >= len(raw_results):
                    break
                step_rep = self._postprocess_step_reply(norm, raw_results[pos], active_tab)
                executed.append((idx, norm, step_rep))
                if "error" in step_rep and stop_on_error:
                    stopped = idx
                    return False
            if "stopped" in reply and stop_on_error:
                rel = int(reply["stopped"])
                stopped = chunk[rel][0] if 0 <= rel < len(chunk) else chunk[-1][0]
                return False
            return True

        chunk: List[Tuple[int, Dict[str, Any]]] = []
        try:
            for idx, norm in enumerate(normalized):
                verb = norm["_verb"]

                if verb == "sleep":
                    if not _flush_chunk(chunk):
                        break
                    chunk = []
                    time.sleep(norm["seconds"])
                    executed.append((idx, norm, {"ok": True, "slept": norm["seconds"]}))
                    continue

                if verb == "open":
                    if not _flush_chunk(chunk):
                        break
                    chunk = []
                    wire = _strip_internal(norm)
                    reply = self.ask(wire, timeout=batch_timeout, check_ok=False)
                    executed.append((idx, norm, reply))
                    if "error" in reply:
                        if stop_on_error:
                            stopped = idx
                            break
                        continue
                    new_id = reply.get("id")
                    if new_id:
                        active_tab = new_id
                        self.snapshots.invalidate(new_id)
                        if idx == 0 and trailing_auto_close:
                            opened_ephemeral_id = new_id
                        else:
                            self.current_tab = new_id
                    continue

                if verb == "close":
                    if not _flush_chunk(chunk):
                        break
                    chunk = []
                    wire = _strip_internal(norm)
                    target = wire.get("id") or active_tab
                    if not target:
                        reply = {"error": "which tab? no active tab to close"}
                    else:
                        wire["id"] = target
                        reply = self.ask(wire, timeout=batch_timeout, check_ok=False)
                    executed.append((idx, norm, reply))
                    if "error" in reply:
                        if stop_on_error:
                            stopped = idx
                            break
                        continue
                    self.snapshots.invalidate(target)
                    if target == opened_ephemeral_id:
                        ephemeral_closed = True
                    if target == active_tab:
                        active_tab = None
                    with self._lock:
                        if self._current_tab == target:
                            self._current_tab = None
                    continue

                # Contiguous native a.* step
                chunk.append((idx, norm))

            if stopped is None and chunk:
                _flush_chunk(chunk)
        finally:
            if opened_ephemeral_id and not ephemeral_closed:
                try:
                    self.ask({"do": "a.close", "id": opened_ephemeral_id}, timeout=10.0, check_ok=False)
                except Exception:
                    pass
                self.snapshots.invalidate(opened_ephemeral_id)
                if active_tab == opened_ephemeral_id:
                    active_tab = None

        # Format results according to `output` mode
        rendered_results, rendered_text = self._render_batch_output(executed, output, stopped)
        return {
            "ok": stopped is None and not any("error" in r for _, _, r in executed),
            "tab_id": active_tab,
            "steps": len(normalized),
            "completed": len(executed),
            "stopped": stopped,
            "results": rendered_results,
            "text": rendered_text,
        }

    def _render_batch_output(
        self,
        executed: List[Tuple[int, Dict[str, Any], Dict[str, Any]]],
        output: str,
        stopped: Optional[int],
    ) -> Tuple[List[Dict[str, Any]], str]:
        if not executed:
            return [], ""

        last_idx = executed[-1][0]
        entries: List[Dict[str, Any]] = []
        lines: List[str] = []

        if output == "last":
            idx, norm, rep = executed[-1]
            verb = norm["_verb"]
            text = rep.get("text") if verb in ("console", "network") and "text" in rep else format_answer(verb, rep, compact=False)
            # Surface any dialogs/opened tabs from earlier steps so nothing is silently dropped
            earlier_extra: List[str] = []
            for _, _, prev_rep in executed[:-1]:
                earlier_extra.extend(_format_decorations(prev_rep))
            if earlier_extra:
                text = text + "\n" + "\n".join(earlier_extra)
            if stopped is not None:
                text += f"\nstopped at step {stopped + 1}"
            entries.append({"step": idx + 1, "do": verb, "result": rep, "text": text})
            return entries, text

        for idx, norm, rep in executed:
            verb = norm["_verb"]
            is_err = "error" in rep
            if output == "errors" and not is_err:
                continue

            use_compact = output == "compact" and idx != last_idx and not is_err
            if verb in ("console", "network") and "text" in rep and not is_err:
                step_text = str(rep["text"])
            else:
                step_text = format_answer(verb, rep, compact=use_compact)

            entry = {"step": idx + 1, "do": verb, "result": rep, "text": step_text}
            entries.append(entry)
            lines.append(f"{idx + 1}. {verb}: {step_text}")

        if output == "errors" and not lines:
            return [], f"ok ({len(executed)} steps, 0 errors)"

        if stopped is not None:
            lines.append(f"stopped at step {stopped + 1}")
        return entries, "\n".join(lines)

    # MARK: - High-Level One-Shot & Parallel `browse()`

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
        timeout: Optional[float],
        width: Optional[float],
        height: Optional[float],
        scale: Optional[float],
        quality: Optional[float],
        path: Optional[str],
        remember_if_kept: bool,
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
            remember=should_remember,
        )
        tid = opened.get("id")
        if not tid:
            raise Refused(f"failed to open tab for {url}")

        try:
            if wait is not None:
                if isinstance(wait, bool):
                    raise Refused("browse wait cannot be a boolean; use a dict, selector string, or finite seconds")
                if isinstance(wait, dict):
                    self.wait_for(
                        tab_id=tid,
                        selector=wait.get("selector"),
                        text=wait.get("text"),
                        idle=bool(wait.get("idle")),
                        seconds=wait.get("seconds"),
                        remember=should_remember,
                    )
                elif isinstance(wait, str):
                    self.wait_for(tab_id=tid, selector=wait, remember=should_remember)
                elif isinstance(wait, (int, float)):
                    secs = _parse_finite_float(wait, "wait", min_value=0.0)
                    time.sleep(min(MAX_SLEEP_SECONDS, secs))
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
            if opened.get("failure"):
                result["failure"] = opened["failure"]
            if opened.get("timeout"):
                result["timeout"] = True

            if mode == "read":
                r = self.read(
                    tab_id=tid,
                    filter=filter,
                    ref=ref,
                    selector=selector,
                    max_items=max_items,
                    viewport_only=viewport_only,
                    remember=should_remember,
                )
                page_text = truncate_text(r.get("page", ""), max_chars)
                result["page"] = page_text
                result["count"] = r.get("count", 0)
                result["text"] = page_text

            elif mode == "text":
                r = self.text(tab_id=tid, max_chars=max_chars, ref=ref, remember=should_remember)
                result["title"] = r.get("title") or result["title"]
                result["url"] = r.get("url") or result["url"]
                body = truncate_text(r.get("text", ""), max_chars)
                result["content"] = body
                result["truncated"] = bool(r.get("truncated"))
                result["text"] = f"{result['title']} — {result['url']}\n\n{body}"

            elif mode == "js":
                if not js:
                    raise Refused("browse(mode='js') requires 'js' code")
                r = self.js(js, tab_id=tid, max_chars=max_chars, remember=should_remember)
                result["value"] = r.get("value")
                result["text"] = format_answer("js", r)

            elif mode == "audit":
                # Run read + console + network concurrently across 3 threads
                with ThreadPoolExecutor(max_workers=3) as pool:
                    fut_read = pool.submit(
                        self.read,
                        tab_id=tid,
                        filter=filter,
                        ref=ref,
                        selector=selector,
                        max_items=max_items,
                        viewport_only=viewport_only,
                        remember=should_remember,
                    )
                    fut_console = pool.submit(
                        self.console, tab_id=tid, only_errors=True, limit=50, remember=should_remember
                    )
                    fut_network = pool.submit(
                        self.network, tab_id=tid, failed_only=True, limit=50, remember=should_remember
                    )
                    r_read = fut_read.result()
                    r_console = fut_console.result()
                    r_network = fut_network.result()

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
                    remember=should_remember,
                )
                result["shot"] = r
                result["text"] = format_answer("shot", r)

            else:
                raise Refused(f"browse: unknown mode “{mode}” (expected read|text|js|audit|shot)")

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
        width: Optional[float] = None,
        height: Optional[float] = None,
        scale: Optional[float] = None,
        quality: Optional[float] = None,
        path: Optional[str] = None,
    ) -> Dict[str, Any]:
        """One-shot or parallel multi-URL open -> wait -> extract -> auto-close.

        Modes: `"read"`, `"text"`, `"js"`, `"audit"` (concurrent read+console+network), `"shot"`.
        When `urls` is provided, runs up to `min(workers, MAX_PARALLEL_WORKERS, len(urls))`
        tabs concurrently (up to 12; default `workers=6`), preserving input order and isolating
        per-URL errors.
        """
        if mode not in ("read", "text", "js", "audit", "shot", "screenshot"):
            raise Refused(f"browse: unknown mode “{mode}” (expected read|text|js|audit|shot)")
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
                        timeout=timeout,
                        width=width,
                        height=height,
                        scale=scale,
                        quality=quality,
                        path=None,
                        remember_if_kept=False,
                    )
                except Exception as exc:
                    results[index] = {
                        "ok": False,
                        "url": target_url,
                        "mode": mode,
                        "error": str(exc),
                        "text": f"ERROR ({target_url}): {exc}",
                    }

            with ThreadPoolExecutor(max_workers=max_workers) as pool:
                futures = [pool.submit(_run_one, i, u) for i, u in enumerate(url_list)]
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
            timeout=timeout,
            width=width,
            height=height,
            scale=scale,
            quality=quality,
            path=path,
            remember_if_kept=True,
        )
