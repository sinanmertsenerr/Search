#!/usr/bin/env python3
"""Search Browser MCP Server (Full 21-tool & Gemini 5-tool profiles).

    # Gemini / Antigravity fast 5-tool profile (~4 KB schema, from="gemini"):
    python3 /Applications/Search.app/Contents/Resources/search_mcp.py --profile gemini

    # Full 21-tool backward-compatible profile (default, from="claude"):
    python3 /Applications/Search.app/Contents/Resources/search_mcp.py

Speaks MCP (JSON-RPC 2.0, concurrent tools/call dispatch, JSON-RPC batch arrays,
and notifications/cancelled socket abort) over stdio and drives Search through
`mcp/search_client.py` over Search's local AF_UNIX bench socket (with keepalive
pooling). Python 3.9+ standard library only.
"""

from __future__ import annotations

import base64
from concurrent.futures import Future, ThreadPoolExecutor, wait as _wait_futures
import json
import math
import os
import socket
import stat
import sys
import tempfile
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

# Never write __pycache__ beside search_mcp.py: when run from inside
# Search.app/Contents/Resources/, creating .pyc files invalidates the
# signed macOS app bundle's code signature.
sys.dont_write_bytecode = True

try:
    from . import search_client as _sc
except ImportError:
    _HERE = os.path.dirname(os.path.realpath(__file__))
    if _HERE not in sys.path:
        sys.path.insert(0, _HERE)
    import search_client as _sc

Refused = _sc.Refused
SearchTimeout = _sc.SearchTimeout
SocketUnavailable = _sc.SocketUnavailable

VERSION = "2.1.0"
PATIENCE = int(_sc.PATIENCE)
MAX_WORKERS = 8
DEFAULT_JS_MAX_CHARS = 32768
DEFAULT_LOG_MAX_CHARS = 32768
GEMINI_SPILL_THRESHOLD = _sc.DEFAULT_SPILL_THRESHOLD  # 24,000 chars
SHUTDOWN_GRACE_SECONDS = float(os.environ.get("SEARCH_MCP_SHUTDOWN_GRACE", "5.0"))

WORLD = os.environ.get("SEARCH_WORLD", "").strip().lower()
PROFILE = os.environ.get("SEARCH_MCP_PROFILE", "full").strip().lower()
if PROFILE not in ("full", "gemini"):
    PROFILE = "full"

FROM = os.environ.get("SEARCH_MCP_FROM", "gemini" if PROFILE == "gemini" else "claude")

_state_lock = threading.RLock()
_stdout_lock = threading.Lock()
_inflight_lock = threading.Lock()
_inflight: Dict[Any, str] = {}
_cancel_seq = 0

_initial_env_socket = _sc.resolve_socket()
client = _sc.SearchClient(from_tag=FROM)
_initial_client = client
SOCKET = client.socket_path
_initial_socket = SOCKET

# Shared mutable session state (always guarded by _state_lock; never held during I/O).
shots: Dict[str, str] = {}
shot_order: List[str] = []
recording: Dict[str, Any] = {"on": False, "frames": []}


def _next_cancel_key() -> str:
    global _cancel_seq
    with _inflight_lock:
        _cancel_seq += 1
        return f"mcp_{_cancel_seq}"


def _active_client() -> _sc.SearchClient:
    """Return the active SearchClient, honoring runtime env/SOCKET overrides."""
    global _initial_env_socket, _initial_socket
    with _state_lock:
        cli = client
        if cli is _initial_client:
            env_sock = _sc.resolve_socket()
            if SOCKET != _initial_socket:
                cli.socket_path = os.path.expanduser(SOCKET)
                _initial_socket = SOCKET
            elif env_sock != _initial_env_socket:
                cli.socket_path = env_sock
                _initial_env_socket = env_sock
        return cli


class _CurrentTabProxy(dict):
    """Live dict view (`current['id']`) backed solely by the active client's current_tab."""

    def __getitem__(self, key: str) -> Any:
        if key == "id":
            return _active_client().current_tab
        return super().__getitem__(key)

    def get(self, key: str, default: Any = None) -> Any:
        if key == "id":
            return _active_client().current_tab
        return super().get(key, default)

    def __setitem__(self, key: str, value: Any) -> None:
        if key == "id":
            _active_client().current_tab = value
            return
        super().__setitem__(key, value)

    def __contains__(self, key: object) -> bool:
        return key == "id" or super().__contains__(key)

    def __len__(self) -> int:
        return 1

    def __iter__(self):
        yield "id"

    def keys(self):
        return ["id"]

    def values(self):
        return [_active_client().current_tab]

    def items(self):
        return [("id", _active_client().current_tab)]

    def copy(self) -> Dict[str, Optional[str]]:
        return {"id": _active_client().current_tab}

    def __eq__(self, other: object) -> bool:
        if isinstance(other, dict):
            return {"id": _active_client().current_tab} == other
        return False

    def __repr__(self) -> str:
        return repr({"id": _active_client().current_tab})


current: Dict[str, Optional[str]] = _CurrentTabProxy()


def _set_current(cli: _sc.SearchClient, tab_id: Optional[str]) -> None:
    cli.current_tab = tab_id


def tab_of(args: Dict[str, Any]) -> Optional[str]:
    cli = _active_client()
    explicit = args.get("tabId")
    if explicit:
        _set_current(cli, str(explicit))
        return str(explicit)
    return cli.current_tab


def ask(request: Dict[str, Any], timeout: Optional[float] = None) -> Dict[str, Any]:
    """Send one raw request dict through the active SearchClient."""
    return _active_client().ask(request, timeout=timeout)


def _finite_number(value: Any, label: str, *, minimum: Optional[float] = None) -> float:
    """Validate that `value` is a finite non-boolean float (rejecting bool/NaN/Inf)."""
    if isinstance(value, bool):
        raise Refused(f"{label} must be a number, not boolean")
    try:
        num = float(value)
    except (TypeError, ValueError) as exc:
        raise Refused(f"{label} must be a finite number") from exc
    if not math.isfinite(num):
        raise Refused(f"{label} must be a finite number")
    if minimum is not None and num < minimum:
        raise Refused(f"{label} must be >= {minimum:g}")
    return num


def _parse_xy(value: Any, label: str) -> Tuple[float, float]:
    """Validate a 2-element finite [x, y] coordinate pair, raising Refused on error."""
    x, y = _sc._parse_xy(value, label)
    if isinstance(value[0], bool) or isinstance(value[1], bool) or not (math.isfinite(x) and math.isfinite(y)):
        raise Refused(f"{label} coordinates must be finite numbers")
    return x, y


def _optional_bool(value: Any, label: str) -> Optional[bool]:
    """Validate an optional boolean argument (None passes through; non-bool raises Refused)."""
    if value is None:
        return None
    if not isinstance(value, bool):
        raise Refused(f"{label} must be a boolean")
    return value


def text(value: Any) -> Dict[str, str]:
    return {
        "type": "text",
        "text": value if isinstance(value, str) else json.dumps(value, ensure_ascii=False, indent=1),
    }


def tab_line(t: Dict[str, Any]) -> str:
    return _sc.format_tab_line(t)


def keep_shot(answer: Dict[str, Any]) -> str:
    """Keep the last 20 screenshots by id for upload_image."""
    raw_b64, _ = _sc._extract_image_b64(answer)
    jpeg = raw_b64 or ""
    with _state_lock:
        n = (int(shot_order[-1].split("_")[1]) + 1) if shot_order else 1
        image_id = f"img_{n}"
        shots[image_id] = jpeg
        shot_order.append(image_id)
        while len(shot_order) > 20:
            shots.pop(shot_order.pop(0), None)
        return image_id


def frame(
    args: Dict[str, Any],
    label: str,
    click: Optional[List[float]] = None,
    drag: Optional[List[float]] = None,
    answer: Optional[Dict[str, Any]] = None,
) -> None:
    """While gif_creator is recording: capture a frame without holding locks during I/O."""
    with _state_lock:
        if not recording["on"]:
            return
    try:
        if answer is None:
            cli = _active_client()
            a = cli.shot(tab_id=args.get("tabId"), quality=0.5, scale=0.75)
        else:
            a = answer
    except Exception:
        return
    raw_b64, _ = _sc._extract_image_b64(a)
    if not raw_b64:
        return
    entry: Dict[str, Any] = {
        "jpeg": raw_b64,
        "pageWidth": a.get("pageWidth", a["width"]),
        "label": label,
    }
    if click:
        entry["click"] = click
    if drag:
        entry["drag"] = drag
    with _state_lock:
        if not recording["on"]:
            return
        recording["frames"].append(entry)
        del recording["frames"][:-200]


def spot(args: Dict[str, Any], answer: Any) -> Optional[List[float]]:
    """Where an action landed in page coordinates."""
    at = answer.get("at") if isinstance(answer, dict) else None
    if at and len(at) == 2:
        return [float(at[0]), float(at[1])]
    if args.get("coordinate") is not None:
        try:
            x, y = _parse_xy(args["coordinate"], "coordinate")
            return [x, y]
        except Refused:
            return None
    return None


def _ensure_safe_dir(folder: str, *, strict_temp: bool = False) -> Optional[str]:
    """Ensure `folder` exists as an owned non-symlink directory (0o700 in shared /tmp)."""
    try:
        os.makedirs(folder, mode=0o700 if strict_temp else 0o755, exist_ok=True)
        st = os.lstat(folder)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            return None
        if strict_temp:
            if st.st_uid != os.getuid():
                return None
            os.chmod(folder, 0o700)
        return folder
    except OSError:
        return None


def _write_exclusive_0600(folder: str, prefix: str, raw: bytes, suffix: str = ".jpg") -> str:
    """Create a collision-safe mode-0o600 image via O_CREAT|O_EXCL (`mkstemp`)."""
    fd, path = tempfile.mkstemp(prefix=prefix, suffix=suffix, dir=folder)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(raw)
        return path
    except Exception:
        try:
            os.unlink(path)
        except OSError:
            pass
        raise


def _save_jpeg(jpeg_b64: str, image_id: str, fmt: str = "jpeg") -> str:
    """Save a base64 JPEG/WebP atomically (mode 0o600, O_EXCL), with safe temp fallback."""
    stamp = time.strftime("%Y%m%d-%H%M%S")
    prefix = f"search-{stamp}-{image_id}-"
    suffix = ".webp" if fmt == "webp" else ".jpg"
    raw = base64.b64decode(jpeg_b64)
    env_dir = os.environ.get("SEARCH_SCREENSHOT_DIR", "").strip()
    candidates: List[Tuple[str, bool]] = (
        [(os.path.expanduser(env_dir), False)]
        if env_dir
        else [
            (os.path.join(os.path.expanduser("~/Downloads"), "Search screenshots"), False),
            (os.path.join(tempfile.gettempdir(), "search-screenshots"), True),
        ]
    )
    last_err: Optional[OSError] = None
    for folder, strict_temp in candidates:
        target = _ensure_safe_dir(folder, strict_temp=strict_temp)
        if target is None and strict_temp:
            try:
                target = tempfile.mkdtemp(prefix="search-shots-")
            except OSError as exc:
                last_err = exc
                continue
        if target is None:
            continue
        try:
            return _write_exclusive_0600(target, prefix, raw, suffix=suffix)
        except OSError as exc:
            last_err = exc
    raise Refused(f"could not save screenshot: {last_err}")


def said(verb: str, answer: Dict[str, Any]) -> str:
    """Format a bench reply with any dialog or popup decorations."""
    return _sc.format_answer(verb, answer, compact=False)


def _mime_for(fmt: Optional[str]) -> str:
    return "image/webp" if (fmt or "").lower() == "webp" else "image/jpeg"


# MARK: - Instructions & Strictly-Typed Tool Schemas (Gemini + Full)

FULL_INSTRUCTIONS = (
    "Search browser on this Mac. Fast path: use `browse` for one-shot open+read/text/reader/js/audit/capture "
    "or parallel `urls` (auto-closes tabs); use `batch` to chain actions (supports match/selector/norm/optional/observe). "
    "Call `tabs_context` only when inspecting existing tabs. "
    "Prefer `read_page` (`diff:true` on re-reads, `viewport_only:true` on large pages) and `find` over screenshots; "
    "for shots use `scale:0.5` or `inline:false`. "
    "Localhost & agent tabs record console/network from load; `navigate` url `hard` busts caches; dialogs auto-answer."
)

GEMINI_INSTRUCTIONS = (
    "Search native Mac browser (<1ms IPC). Finish in 1-3 turns: "
    "(1) Read/extract/audit 1 or <=12 URLs in 1 call via `web_browse` (viewport_only=true, auto-closes). "
    "(2) Multi-step flows in 1 call via `web_run` (`match`/`role`/`selector`/`ref`/`norm:[0..1000]`, `optional:true` for popups, default `observe:\"diff\"`). "
    "(3) Loops/scraping in 1 call via `web_eval` (async JS). "
    "(4) Visual grounding via `web_inspect(mode:\"capture\",annotate:true)` for synced Set-of-Mark [rN] shot+refs. Never loop 1 action/turn."
)

TAB = {"type": "string"}
REF = {"type": "string"}
XY = {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2}
NORM_XY = {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2}
REGION4 = {"type": "array", "items": {"type": "number"}, "minItems": 4, "maxItems": 4}
OBSERVE_ENUM = ["none", "diff", "viewport", "all", "text", "reader", "audit", "shot", "capture"]

_RO = {"readOnlyHint": True, "idempotentHint": True}
_RW_OPEN = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}
_RW_LOCAL = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}
_RW_IDEM = {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True}
_DESTRUCTIVE = {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": False}

# Strictly typed step schema (zero bare `{"type":"object"}` — Gemini API compliant).
_STEP_PROPS: Dict[str, Any] = {
    "do": {
        "type": "string",
        "enum": [
            "open", "close", "tabs", "navigate", "wait", "sleep", "read", "find",
            "text", "js", "click", "hover", "type", "fill", "key", "scroll",
            "focus", "drag", "shot", "capture", "console", "network", "resize",
            "show", "dialog", "dialogs", "upload",
        ],
    },
    "url": {"type": "string"},
    "ref": {"type": "string"},
    "selector": {"type": "string"},
    "match": {"type": "string"},
    "role": {"type": "string"},
    "nth": {"type": "integer"},
    "exact": {"type": "boolean"},
    "waitMs": {"type": "integer"},
    "value": {"type": "string"},
    "text": {"type": "string"},
    "keys": {"type": "string"},
    "code": {"type": "string"},
    "query": {"type": "string"},
    "coordinate": XY,
    "to_coordinate": XY,
    "to_ref": {"type": "string"},
    "norm": NORM_XY,
    "toNorm": NORM_XY,
    "button": {"type": "string", "enum": ["left", "double", "triple", "right"]},
    "modifiers": {"type": "string"},
    "direction": {"type": "string", "enum": ["up", "down", "left", "right"]},
    "amount": {"type": "number"},
    "idle": {"type": "boolean"},
    "gone": {"type": "boolean"},
    "seconds": {"type": "number"},
    "filter": {"type": "string", "enum": ["interactive", "all"]},
    "diff": {"type": "boolean"},
    "viewport_only": {"type": "boolean"},
    "coords": {"type": "boolean"},
    "mode": {"type": "string", "enum": ["text", "reader"]},
    "scale": {"type": "number"},
    "quality": {"type": "number"},
    "path": {"type": "string"},
    "format": {"type": "string", "enum": ["jpeg", "webp"]},
    "maxDim": {"type": "integer"},
    "annotate": {"type": "boolean"},
    "inline": {"type": "boolean"},
    "optional": {"type": "boolean"},
    "settle": {"type": "boolean"},
    "observe": {"type": "string", "enum": OBSERVE_ENUM},
    "onlyErrors": {"type": "boolean"},
    "onlyFailed": {"type": "boolean"},
    "clear": {"type": "boolean"},
    "width": {"type": "number"},
    "height": {"type": "number"},
    "mobile": {"type": "boolean"},
    "private": {"type": "boolean"},
    "accept": {"type": "boolean"},
    "paths": {"type": "array", "items": {"type": "string"}},
}

_STEP_ITEM_SCHEMA: Dict[str, Any] = {
    "type": "object",
    "properties": _STEP_PROPS,
    "required": ["do"],
}

_WAIT_SCHEMA: Dict[str, Any] = {
    "type": "object",
    "properties": {
        "selector": {"type": "string"},
        "text": {"type": "string"},
        "idle": {"type": "boolean"},
        "gone": {"type": "boolean"},
        "url": {"type": "string"},
        "seconds": {"type": "number"},
    },
}

# MARK: - Gemini 5-Tool Profile (~4.2 KB total, 100% strictly typed)

_GEMINI_STEP_PROPS: Dict[str, Any] = {
    "do": {
        "type": "string",
        "enum": [
            "open", "close", "navigate", "wait", "sleep", "read", "find", "text",
            "js", "click", "hover", "type", "fill", "key", "scroll", "drag",
            "shot", "capture", "console", "network", "dialog", "upload",
        ],
    },
    "url": {"type": "string"},
    "ref": {"type": "string"},
    "selector": {"type": "string"},
    "match": {"type": "string"},
    "role": {"type": "string"},
    "nth": {"type": "integer"},
    "waitMs": {"type": "integer"},
    "norm": NORM_XY,
    "toNorm": NORM_XY,
    "value": {"type": "string"},
    "text": {"type": "string"},
    "keys": {"type": "string"},
    "code": {"type": "string"},
    "query": {"type": "string"},
    "direction": {"type": "string", "enum": ["up", "down", "left", "right"]},
    "amount": {"type": "number"},
    "idle": {"type": "boolean"},
    "gone": {"type": "boolean"},
    "seconds": {"type": "number"},
    "optional": {"type": "boolean"},
    "settle": {"type": "boolean"},
    "path": {"type": "string"},
    "scale": {"type": "number"},
    "annotate": {"type": "boolean"},
    "inline": {"type": "boolean"},
    "mode": {"type": "string", "enum": ["text", "reader"]},
    "diff": {"type": "boolean"},
    "viewport_only": {"type": "boolean"},
    "paths": {"type": "array", "items": {"type": "string"}},
}

GEMINI_TOOLS: List[Dict[str, Any]] = [
    {
        "name": "web_browse",
        "description": "1-shot or parallel (<=12 urls) open+wait+extract (read|text|reader|js|audit|shot|capture)+auto-close.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "urls": {"type": "array", "items": {"type": "string"}, "maxItems": 12},
                "mode": {"type": "string", "enum": ["read", "text", "reader", "js", "audit", "shot", "capture"]},
                "js": {"type": "string"},
                "selector": {"type": "string"},
                "wait": _WAIT_SCHEMA,
                "viewport_only": {"type": "boolean"},
                "coords": {"type": "boolean"},
                "filter": {"type": "string", "enum": ["interactive", "all"]},
                "annotate": {"type": "boolean"},
                "scale": {"type": "number", "minimum": 0.1, "maximum": 1},
                "inline": {"type": "boolean"},
                "keep_open": {"type": "boolean"},
                "private": {"type": "boolean"},
                "mobile": {"type": "boolean"},
                "max": {"type": "integer"},
                "max_chars": {"type": "integer"},
                "workers": {"type": "integer", "minimum": 1, "maximum": 12},
            },
        },
    },
    {
        "name": "web_run",
        "description": "Run multi-step pipeline in 1 call (optional `url` auto-opens). Supports match/role/selector/ref/norm:[0..1000], optional:true, fused observe (default diff).",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "tabId": TAB,
                "steps": {
                    "type": "array",
                    "items": {"type": "object", "properties": _GEMINI_STEP_PROPS, "required": ["do"]},
                },
                "observe": {"type": "string", "enum": OBSERVE_ENUM},
                "output": {"type": "string", "enum": ["last", "compact", "all", "errors"]},
                "auto_close": {"type": "boolean"},
                "stop_on_error": {"type": "boolean"},
                "settle": {"type": "boolean"},
                "step_seconds": {"type": "number"},
                "private": {"type": "boolean"},
                "mobile": {"type": "boolean"},
                "max_chars": {"type": "integer"},
            },
            "required": ["steps"],
        },
    },
    {
        "name": "web_inspect",
        "description": "Read-only inspect: tabs|page|diff|find|text|reader|console|network|audit|shot|capture (SoM [rN] badges).",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {
                    "type": "string",
                    "enum": ["tabs", "page", "diff", "find", "text", "reader", "console", "network", "audit", "shot", "capture"],
                },
                "tabId": TAB,
                "query": {"type": "string"},
                "selector": {"type": "string"},
                "ref": REF,
                "filter": {"type": "string", "enum": ["interactive", "all"]},
                "viewport_only": {"type": "boolean"},
                "coords": {"type": "boolean"},
                "max": {"type": "integer"},
                "max_chars": {"type": "integer"},
                "pattern": {"type": "string"},
                "only_errors": {"type": "boolean"},
                "failed_only": {"type": "boolean"},
                "clear": {"type": "boolean"},
                "limit": {"type": "integer"},
                "scale": {"type": "number", "minimum": 0.1, "maximum": 1},
                "quality": {"type": "number", "minimum": 0.1, "maximum": 1},
                "max_dim": {"type": "integer"},
                "annotate": {"type": "boolean"},
                "inline": {"type": "boolean"},
                "region_norm": REGION4,
            },
        },
    },
    {
        "name": "web_eval",
        "description": "Run async JS (top-level await) in page world. Optional `url` opens+auto-closes tab. Auto-spills >24 KB.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "code": {"type": "string"},
                "tabId": TAB,
                "url": {"type": "string"},
                "auto_close": {"type": "boolean"},
                "private": {"type": "boolean"},
                "max_chars": {"type": "integer"},
            },
            "required": ["code"],
        },
    },
    {
        "name": "web_tab",
        "description": "Tab lifecycle: list|open|close|show|resize|dialog|upload|gif.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["list", "open", "close", "show", "resize", "dialog", "upload", "gif"]},
                "tabId": TAB,
                "url": {"type": "string"},
                "private": {"type": "boolean"},
                "mobile": {"type": "boolean"},
                "show": {"type": "boolean"},
                "wait": {"type": "boolean"},
                "seconds": {"type": "number"},
                "width": {"type": "number"},
                "height": {"type": "number"},
                "accept": {"type": "boolean"},
                "text": {"type": "string"},
                "ref": REF,
                "selector": {"type": "string"},
                "match": {"type": "string"},
                "paths": {"type": "array", "items": {"type": "string"}},
                "imageId": {"type": "string"},
                "gif_action": {"type": "string", "enum": ["start_recording", "stop_recording", "export", "clear"]},
                "filename": {"type": "string"},
            },
            "required": ["action"],
        },
    },
]

# MARK: - Full 21-Tool Profile (Repaired & Strictly Typed)

FULL_TOOLS: List[Dict[str, Any]] = [
    {
        "name": "browse",
        "description": "Open URL(s), wait, extract (read|text|reader|js|audit|shot|capture), and auto-close in 1 call. Pass urls for parallel fan-out.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "urls": {"type": "array", "items": {"type": "string"}},
                "mode": {"type": "string", "enum": ["read", "text", "reader", "js", "audit", "shot", "capture"]},
                "js": {"type": "string"},
                "wait": _WAIT_SCHEMA,
                "keepOpen": {"type": "boolean"},
                "private": {"type": "boolean"},
                "mobile": {"type": "boolean"},
                "filter": {"type": "string", "enum": ["interactive", "all"]},
                "selector": {"type": "string"},
                "ref": REF,
                "max": {"type": "integer"},
                "maxChars": {"type": "integer"},
                "viewportOnly": {"type": "boolean"},
                "coords": {"type": "boolean"},
                "timeout": {"type": "number"},
                "width": {"type": "number"},
                "height": {"type": "number"},
                "scale": {"type": "number", "minimum": 0.1, "maximum": 1},
                "quality": {"type": "number", "minimum": 0.1, "maximum": 1},
                "annotate": {"type": "boolean"},
                "path": {"type": "string"},
                "workers": {"type": "integer", "minimum": 1, "maximum": 12},
            },
        },
    },
    {
        "name": "batch",
        "description": (
            "Run typed steps in 1 call (open/close/navigate/wait/sleep/read/find/text/js/click/hover/type/fill/key/"
            "scroll/drag/shot/capture/console/network/resize/show/dialog/upload). Supports match/selector/norm/optional/observe."
        ),
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "steps": {"type": "array", "items": _STEP_ITEM_SCHEMA},
                "output": {"type": "string", "enum": ["compact", "last", "all", "errors"]},
                "stopOnError": {"type": "boolean"},
                "settle": {"type": "boolean"},
                "observe": {"type": "string", "enum": OBSERVE_ENUM},
                "autoClose": {"type": "boolean"},
                "stepSeconds": {"type": "number"},
            },
            "required": ["steps"],
        },
    },
    {
        "name": "tabs_context",
        "description": "List accessible tabs (id, mark, title, url, state).",
        "annotations": _RO,
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "tabs_create",
        "description": "Open a tab at url (1280x800, wait=true). mobile: iPhone UA; private: empty cookies; show: focus.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "show": {"type": "boolean"},
                "width": {"type": "number"},
                "height": {"type": "number"},
                "mobile": {"type": "boolean"},
                "private": {"type": "boolean"},
                "wait": {"type": "boolean"},
                "seconds": {"type": "number"},
            },
            "required": ["url"],
        },
    },
    {
        "name": "resize_page",
        "description": "Resize an agent tab (e.g. 390x844 mobile:true). Changing mobile reloads with that UA.",
        "annotations": _RW_IDEM,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "width": {"type": "number"},
                "height": {"type": "number"},
                "mobile": {"type": "boolean"},
            },
            "required": ["width", "height"],
        },
    },
    {
        "name": "tabs_close",
        "description": "Close an agent tab.",
        "annotations": _DESTRUCTIVE,
        "inputSchema": {"type": "object", "properties": {"tabId": TAB}},
    },
    {
        "name": "tab_show",
        "description": "Bring a tab to front (needs 'Your tabs too').",
        "annotations": _RW_IDEM,
        "inputSchema": {"type": "object", "properties": {"tabId": TAB}},
    },
    {
        "name": "navigate",
        "description": "Go to url or back|forward|reload|hard|empty (wait=true). Opens a tab if none is active.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "url": {"type": "string"},
                "wait": {"type": "boolean"},
                "seconds": {"type": "number"},
                "observe": {"type": "string", "enum": OBSERVE_ENUM},
            },
            "required": ["url"],
        },
    },
    {
        "name": "read_page",
        "description": "List elements with refs ([r12],[f1.r4]). Scope with ref/selector; diff:true for delta, viewport_only:true skips offscreen, compact:true drops coords.",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "filter": {"type": "string", "enum": ["interactive", "all"]},
                "ref": REF,
                "selector": {"type": "string"},
                "max": {"type": "integer"},
                "diff": {"type": "boolean"},
                "viewport_only": {"type": "boolean"},
                "coords": {"type": "boolean"},
                "compact": {"type": "boolean"},
            },
        },
    },
    {
        "name": "find",
        "description": "Find elements by text, label, placeholder, role, id, or name.",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {"tabId": TAB, "query": {"type": "string"}, "max": {"type": "integer"}},
            "required": ["query"],
        },
    },
    {
        "name": "get_page_text",
        "description": "Extract main/article/reader text, or text under ref.",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "ref": REF,
                "mode": {"type": "string", "enum": ["text", "reader"]},
                "max": {"type": "integer"},
                "max_chars": {"type": "integer"},
            },
        },
    },
    {
        "name": "computer",
        "description": (
            "Real mouse/keyboard/screenshot actions (prefer ref/selector/match/norm over pixel coordinate). "
            "screenshot defaults scale=0.5; inline:false saves to disk; annotate:true adds [rN] SoM badges. "
            "key accepts `key` or `text` (e.g. 'Enter','cmd+a Backspace'). settle:false skips post-action wait."
        ),
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "action": {
                    "type": "string",
                    "enum": [
                        "screenshot", "zoom", "left_click", "double_click", "triple_click",
                        "right_click", "hover", "left_click_drag", "type", "key",
                        "scroll", "scroll_to", "wait",
                    ],
                },
                "ref": REF,
                "selector": {"type": "string"},
                "match": {"type": "string"},
                "role": {"type": "string"},
                "coordinate": XY,
                "norm": NORM_XY,
                "to_ref": REF,
                "to_coordinate": XY,
                "to_norm": NORM_XY,
                "text": {"type": "string"},
                "key": {"type": "string"},
                "keys": {"type": "boolean"},
                "modifiers": {"type": "string"},
                "repeat": {"type": "integer"},
                "scroll_direction": {"type": "string", "enum": ["up", "down", "left", "right"]},
                "scroll_amount": {"type": "number"},
                "duration": {"type": "number"},
                "region": REGION4,
                "region_norm": REGION4,
                "scale": {"type": "number", "minimum": 0.1, "maximum": 1},
                "quality": {"type": "number", "minimum": 0.1, "maximum": 1},
                "format": {"type": "string", "enum": ["jpeg", "webp"]},
                "max_dim": {"type": "integer"},
                "annotate": {"type": "boolean"},
                "inline": {"type": "boolean"},
                "save_to_disk": {"type": "boolean"},
                "settle": {"type": "boolean"},
                "observe": {"type": "string", "enum": OBSERVE_ENUM},
            },
            "required": ["action"],
        },
    },
    {
        "name": "form_input",
        "description": "Set input, <select> (value/text), checkbox or radio directly by ref, selector, or semantic match.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "ref": REF,
                "selector": {"type": "string"},
                "match": {"type": "string"},
                "role": {"type": "string"},
                "value": {"type": "string", "description": "Value to set (or 'true'/'false' for checkbox/radio)."},
                "observe": {"type": "string", "enum": OBSERVE_ENUM},
            },
            "required": ["value"],
        },
    },
    {
        "name": "upload_file",
        "description": "Upload local paths (<=24 MB) to a file input or drop zone by ref, selector, or match.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "ref": REF,
                "selector": {"type": "string"},
                "match": {"type": "string"},
                "paths": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["paths"],
        },
    },
    {
        "name": "upload_image",
        "description": "Upload/drop a recent screenshot (imageId) onto ref or coordinate.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "imageId": {"type": "string"},
                "ref": REF,
                "coordinate": XY,
                "filename": {"type": "string"},
            },
            "required": ["imageId"],
        },
    },
    {
        "name": "gif_creator",
        "description": "Record actions as an animated GIF (start_recording|stop_recording|export|clear).",
        "annotations": _RW_LOCAL,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "action": {"type": "string", "enum": ["start_recording", "stop_recording", "export", "clear"]},
                "download": {"type": "boolean"},
                "filename": {"type": "string"},
                "coordinate": XY,
                "options": {
                    "type": "object",
                    "properties": {
                        "showClickIndicators": {"type": "boolean"},
                        "showDragPaths": {"type": "boolean"},
                        "showActionLabels": {"type": "boolean"},
                        "showProgressBar": {"type": "boolean"},
                    },
                },
            },
            "required": ["action"],
        },
    },
    {
        "name": "wait_for",
        "description": "Wait for CSS selector, text, gone:true disappearance, URL substring, or network idle (default 10s).",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "selector": {"type": "string"},
                "text": {"type": "string"},
                "idle": {"type": "boolean"},
                "gone": {"type": "boolean"},
                "url": {"type": "string"},
                "seconds": {"type": "number"},
            },
        },
    },
    {
        "name": "handle_dialog",
        "description": "Set next alert/confirm/prompt/login answer (accept, text), or list past dialogs.",
        "annotations": _RW_LOCAL,
        "inputSchema": {
            "type": "object",
            "properties": {"tabId": TAB, "accept": {"type": "boolean"}, "text": {"type": "string"}},
        },
    },
    {
        "name": "javascript_tool",
        "description": "Run JS in page globals (top-level await, returns last expression; bounded by max_chars, default 32768).",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {"tabId": TAB, "code": {"type": "string"}, "max_chars": {"type": "integer"}},
            "required": ["code"],
        },
    },
    {
        "name": "read_console_messages",
        "description": "Read console logs/errors/exceptions (regex pattern, onlyErrors, clear, limit=100).",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "pattern": {"type": "string"},
                "onlyErrors": {"type": "boolean"},
                "clear": {"type": "boolean"},
                "limit": {"type": "integer"},
                "max_chars": {"type": "integer"},
            },
        },
    },
    {
        "name": "read_network_requests",
        "description": "Read document/resource/fetch/XHR requests (URL regex pattern, failed_only/onlyFailed, clear, limit=100).",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "pattern": {"type": "string"},
                "failed_only": {"type": "boolean"},
                "onlyFailed": {"type": "boolean"},
                "clear": {"type": "boolean"},
                "limit": {"type": "integer"},
                "max_chars": {"type": "integer"},
            },
        },
    },
]


def get_profile_config(profile: str) -> Tuple[List[Dict[str, Any]], str, str]:
    """Return `(tools, instructions, default_from)` for `'full'` or `'gemini'`."""
    p = (profile or "full").strip().lower()
    if p == "gemini":
        return GEMINI_TOOLS, GEMINI_INSTRUCTIONS, "gemini"
    return FULL_TOOLS, FULL_INSTRUCTIONS, "claude"


TOOLS, INSTRUCTIONS, _default_from = get_profile_config(PROFILE)


def configure_profile(profile: str) -> None:
    """Switch active server profile (`'full'` or `'gemini'`)."""
    global PROFILE, TOOLS, INSTRUCTIONS, FROM
    p = (profile or "full").strip().lower()
    if p not in ("full", "gemini"):
        raise ValueError(f"unknown profile {profile!r} (expected full|gemini)")
    PROFILE = p
    TOOLS, INSTRUCTIONS, default_from = get_profile_config(p)
    FROM = os.environ.get("SEARCH_MCP_FROM") or default_from
    with _state_lock:
        client.from_tag = FROM


# MARK: - Tool Dispatch


def _pick(args: Dict[str, Any], *keys: str, default: Any = None) -> Any:
    for k in keys:
        if k in args and args[k] is not None:
            return args[k]
    return default


def _maybe_spill(content: str, threshold: int) -> str:
    if threshold > 0 and len(content) > threshold:
        spilled, _ = _sc.spill_output(content, threshold=threshold, prefix="gweb-out-")
        return spilled
    return content


def _attach_batch_images(res: Dict[str, Any], out_text: str, *, default_inline: bool = False) -> List[Dict[str, Any]]:
    """Preserve screenshots/captures produced inside `batch` or `web_run`."""
    images = res.get("images") or []
    if not images:
        return [text(out_text)]
    blocks: List[Dict[str, Any]] = []
    notes: List[str] = []
    for img in images:
        raw_b64, fmt = _sc._extract_image_b64(img)
        img_id = keep_shot(img) if raw_b64 else None
        inline_opt = img.get("inline")
        want_inline = default_inline if inline_opt is None else bool(inline_opt)
        saved_path = img.get("path")
        if raw_b64 and not saved_path and not want_inline and img_id:
            saved_path = _save_jpeg(raw_b64, img_id, fmt=fmt)
        meta_bits: List[str] = []
        if img_id:
            meta_bits.append(f"imageId: {img_id}")
        if saved_path:
            meta_bits.append(f"saved: {saved_path}")
        if meta_bits:
            notes.append(f"[step {img.get('step', '?')} {img.get('verb', 'shot')}: {', '.join(meta_bits)}]")
        if raw_b64 and want_inline:
            blocks.append({"type": "image", "data": raw_b64, "mimeType": _mime_for(fmt)})
    final_text = out_text + ("\n" + "\n".join(notes) if notes else "")
    blocks.append(text(final_text))
    return blocks


def _format_shot_blocks(
    a: Dict[str, Any],
    *,
    action: str = "screenshot",
    ref: Optional[str] = None,
    inline: bool = True,
    save_to_disk: bool = False,
    extra_text: str = "",
) -> List[Dict[str, Any]]:
    raw_b64, fmt = _sc._extract_image_b64(a)
    image_id = keep_shot(a) if raw_b64 else None
    w = a.get("width", "?")
    h = a.get("height", "?")
    page_w, page_h = a.get("pageWidth", w), a.get("pageHeight", h)

    if action == "zoom":
        where = (
            f"{w}×{h} picture of the page from "
            f"({a.get('left', 0)}, {a.get('top', 0)}) to ({a.get('left', 0) + page_w}, {a.get('top', 0) + page_h})"
        )
    elif ref:
        where = f"{w}×{h} — the element, from ({a.get('left', 0)}, {a.get('top', 0)}) on the page"
    elif isinstance(w, (int, float)) and isinstance(page_w, (int, float)) and w and w != page_w:
        where = (
            f"{w}×{h}, scaled from {page_w}×{page_h} — "
            f"click in the page's coordinates: multiply this picture's by {page_w / w:.3g}"
        )
    else:
        where = f"{w}×{h} — coordinates on this picture are the ones to click"

    if image_id:
        where += f"\nimageId: {image_id}"
    saved_path = a.get("path")
    if (save_to_disk or not inline) and not saved_path and raw_b64 and image_id:
        saved_path = _save_jpeg(raw_b64, image_id, fmt=fmt)
    if saved_path:
        where += f"\nsaved: {saved_path}"
    if extra_text:
        where = f"{where}\n\n{extra_text}"
    if not inline or not raw_b64:
        return [text(where)]
    return [{"type": "image", "data": raw_b64, "mimeType": _mime_for(fmt)}, text(where)]


def _call_with_status(
    name: str,
    args: Dict[str, Any],
    *,
    cancel_key: Optional[str] = None,
) -> Tuple[List[Dict[str, Any]], bool]:
    """Dispatch tool and return `(content_blocks, is_error)`."""
    if not isinstance(args, dict):
        raise Refused("arguments must be an object")
    cli = _active_client()
    try:
        return _call_impl(cli, name, args, cancel_key=cancel_key)
    except (ValueError, TypeError) as exc:
        raise Refused(str(exc)) from exc


def call(name: str, args: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Backward-compatible direct call API returning MCP content blocks."""
    blocks, _ = _call_with_status(name, args)
    return blocks


def _call_impl(
    cli: _sc.SearchClient,
    name: str,
    args: Dict[str, Any],
    *,
    cancel_key: Optional[str] = None,
) -> Tuple[List[Dict[str, Any]], bool]:
    # MARK: Gemini 5-tool profile handlers

    if name == "web_browse":
        url = args.get("url")
        urls = args.get("urls")
        js_code = args.get("js")
        mode = args.get("mode") or ("js" if js_code else "read")
        keep_open = bool(_pick(args, "keep_open", "keepOpen", default=False))
        max_items = _pick(args, "max", "max_items")
        max_chars = int(_pick(args, "max_chars", "maxChars", default=GEMINI_SPILL_THRESHOLD))
        vp = _pick(args, "viewport_only", "viewportOnly", default=True)
        coords = _pick(args, "coords", default=False)
        annotate = _pick(args, "annotate", default=(mode == "capture"))
        scale = _finite_number(args["scale"], "scale", minimum=0.1) if args.get("scale") is not None else 0.5
        inline = bool(args.get("inline", False))
        raw_workers = _pick(args, "workers", default=6)
        if isinstance(raw_workers, bool):
            raise Refused("workers must be an integer, not boolean")
        workers = int(raw_workers)
        res = cli.browse(
            url=url,
            urls=urls,
            mode=mode,
            js=js_code,
            wait=args.get("wait"),
            keep_open=keep_open,
            private=bool(args.get("private")),
            mobile=bool(args.get("mobile")),
            filter=args.get("filter") or "interactive",
            selector=args.get("selector"),
            max_items=int(max_items) if max_items is not None else None,
            max_chars=None,  # allow spill helper to preserve full content on disk
            viewport_only=bool(vp),
            coords=bool(coords),
            scale=scale,
            annotate=bool(annotate),
            workers=workers,
            cancel_key=cancel_key,
        )
        if urls is not None:
            if keep_open:
                sections = []
                for idx, item in enumerate(res.get("results") or [], 1):
                    tid_note = f" (tabId: {item['tab_id']})" if item.get("tab_id") else ""
                    sections.append(f"=== [{idx}/{res['count']}] {item['url']}{tid_note} ===\n{item.get('text', '')}")
                out = _maybe_spill("\n\n".join(sections), max_chars)
            else:
                out = _maybe_spill(res.get("text", ""), max_chars)
            return [text(out)], not bool(res.get("ok", True))

        if mode in ("shot", "capture") and isinstance(res.get("shot"), dict):
            shot_data = res["shot"]
            extra = _maybe_spill(res.get("page", ""), max_chars) if mode == "capture" else ""
            if keep_open and res.get("tab_id"):
                _set_current(cli, res["tab_id"])
                extra = f"tabId: {res['tab_id']}\n{extra}" if extra else f"tabId: {res['tab_id']}"
            return _format_shot_blocks(shot_data, inline=inline, extra_text=extra), False

        out = _maybe_spill(res.get("text", ""), max_chars)
        if keep_open and res.get("tab_id"):
            _set_current(cli, res["tab_id"])
            out = f"tabId: {res['tab_id']}\n{out}" if out else f"tabId: {res['tab_id']}"
        if res.get("failure"):
            out += f"\nfailed: {res['failure']}"
        if res.get("timeout"):
            out += "\n(still loading)"
        return [text(out)], False

    if name == "web_run":
        raw_steps = args.get("steps")
        if not isinstance(raw_steps, list) or not raw_steps:
            raise Refused("web_run requires a non-empty 'steps' array")
        steps = list(raw_steps)
        if args.get("url"):
            open_step: Dict[str, Any] = {"do": "open", "url": str(args["url"])}
            if args.get("private"):
                open_step["private"] = True
            if args.get("mobile"):
                open_step["mobile"] = True
            steps = [open_step, *steps]

        def _step_verb(step: Any) -> str:
            if not isinstance(step, dict):
                return ""
            raw = str(step.get("do") or step.get("cmd") or step.get("action") or "").strip().lower()
            return raw[2:] if raw.startswith("a.") else raw

        auto_close = _optional_bool(_pick(args, "auto_close", "autoClose"), "auto_close")
        # Pass auto_close directly to execute_batch (do NOT append a close step before observe runs!).
        # When url was omitted (existing tab), append explicit close only if auto_close=True.
        if auto_close and not args.get("url") and _step_verb(steps[-1]) != "close":
            steps = [*steps, {"do": "close"}]

        output = args.get("output") or "last"
        stop_on_error = True if _pick(args, "stop_on_error", "stopOnError") is None else bool(_pick(args, "stop_on_error", "stopOnError"))
        settle = _optional_bool(args.get("settle"), "settle")
        step_secs = _pick(args, "step_seconds", "stepSeconds")
        max_chars = int(_pick(args, "max_chars", "maxChars", default=GEMINI_SPILL_THRESHOLD))

        # Smart observe default: "diff" unless explicitly specified OR last step already reads/extracts/closes.
        observe = args.get("observe")
        if observe is None:
            last_verb = _step_verb(steps[-1])
            if last_verb and last_verb not in (
                "close", "read", "diff", "snap", "find", "text", "reader", "js", "eval",
                "shot", "screenshot", "capture", "som", "console", "network", "audit",
            ):
                observe = "diff"

        res = cli.execute_batch(
            steps,
            tab_id=args.get("tabId"),
            output=output,
            stop_on_error=stop_on_error,
            settle=settle,
            observe=observe,
            auto_close=auto_close,
            step_seconds=step_secs,
            cancel_key=cancel_key,
        )
        rendered = _maybe_spill(res.get("text", ""), max_chars)
        blocks = _attach_batch_images(res, rendered, default_inline=False)
        return blocks, not bool(res.get("ok", True))

    if name == "web_inspect":
        mode = str(args.get("mode") or "page").strip().lower()
        tid = args.get("tabId")
        max_chars = int(_pick(args, "max_chars", "maxChars", default=GEMINI_SPILL_THRESHOLD))
        if mode == "tabs":
            a = cli.tabs(cancel_key=cancel_key)
            lines = [tab_line(t) for t in a.get("tabs", [])]
            level = a.get("level") or ""
            note = f"\n\nAccess: {level}." if a.get("yours") else f"\n\nAccess: {level} ([agent] tabs only)."
            return [text("\n".join(lines) + note)], False
        if mode in ("page", "diff"):
            vp = True if args.get("viewport_only") is None else bool(args["viewport_only"])
            coords = False if args.get("coords") is None else bool(args["coords"])
            a = cli.read(
                tab_id=tid,
                filter=args.get("filter"),
                ref=args.get("ref"),
                selector=args.get("selector"),
                max_items=int(args["max"]) if args.get("max") is not None else None,
                diff=(mode == "diff"),
                viewport_only=vp,
                coords=coords,
                cancel_key=cancel_key,
            )
            return [text(_maybe_spill(said("a.read", a), max_chars))], False
        if mode == "find":
            if not args.get("query"):
                raise Refused("web_inspect(mode='find') requires 'query'")
            a = cli.find(
                str(args["query"]),
                tab_id=tid,
                max_items=int(args["max"]) if args.get("max") is not None else None,
                cancel_key=cancel_key,
            )
            return [text(_maybe_spill(said("a.find", a), max_chars))], False
        if mode in ("text", "reader"):
            a = cli.text(
                tab_id=tid,
                max_chars=None,
                ref=args.get("ref"),
                mode="reader" if mode == "reader" else None,
                cancel_key=cancel_key,
            )
            return [text(_maybe_spill(said("a.text", a), max_chars))], False
        if mode == "console":
            a = cli.console(
                tab_id=tid,
                pattern=args.get("pattern"),
                only_errors=bool(_pick(args, "only_errors", "onlyErrors", default=False)),
                limit=int(args.get("limit") or 100),
                clear=bool(args.get("clear")),
                cancel_key=cancel_key,
            )
            return [text(_maybe_spill(a.get("text", "no messages"), max_chars))], False
        if mode == "network":
            a = cli.network(
                tab_id=tid,
                pattern=args.get("pattern"),
                failed_only=bool(_pick(args, "failed_only", "onlyFailed", default=False)),
                limit=int(args.get("limit") or 100),
                clear=bool(args.get("clear")),
                cancel_key=cancel_key,
            )
            return [text(_maybe_spill(a.get("text", "no requests"), max_chars))], False
        if mode == "audit":
            r_read = cli.read(
                tab_id=tid,
                selector=args.get("selector"),
                viewport_only=True if args.get("viewport_only") is None else bool(args["viewport_only"]),
                coords=False if args.get("coords") is None else bool(args["coords"]),
                cancel_key=cancel_key,
            )
            r_con = cli.console(tab_id=tid, only_errors=True, limit=50, cancel_key=cancel_key)
            r_net = cli.network(tab_id=tid, failed_only=True, limit=50, cancel_key=cancel_key)
            summary = "\n".join([
                r_read.get("page", ""),
                f"\n--- Console errors ({r_con['count']}) ---\n{r_con['text']}",
                f"\n--- Failed requests ({r_net['count']}) ---\n{r_net['text']}",
            ])
            return [text(_maybe_spill(summary, max_chars))], False
        if mode in ("shot", "capture"):
            scale = _finite_number(args["scale"], "scale", minimum=0.1) if args.get("scale") is not None else 0.5
            quality = _finite_number(args["quality"], "quality", minimum=0.1) if args.get("quality") is not None else 0.7
            max_dim = int(args["max_dim"]) if args.get("max_dim") is not None else 1280
            inline = bool(args.get("inline", False))
            if mode == "capture":
                annotate = True if args.get("annotate") is None else bool(args["annotate"])
                a = cli.capture(
                    tab_id=tid,
                    annotate=annotate,
                    scale=scale,
                    quality=quality,
                    max_dim=max_dim,
                    viewport_only=True if args.get("viewport_only") is None else bool(args["viewport_only"]),
                    coords=False if args.get("coords") is None else bool(args["coords"]),
                    cancel_key=cancel_key,
                )
                extra = _maybe_spill(a.get("page", ""), max_chars)
                return _format_shot_blocks(a, inline=inline, extra_text=extra), False
            annotate = bool(args.get("annotate", False))
            a = cli.shot(
                tab_id=tid,
                scale=scale,
                quality=quality,
                ref=args.get("ref"),
                selector=args.get("selector"),
                region_norm=args.get("region_norm"),
                max_dim=max_dim,
                annotate=annotate,
                cancel_key=cancel_key,
            )
            return _format_shot_blocks(a, ref=args.get("ref"), inline=inline), False
        raise Refused(f"web_inspect: unknown mode “{mode}”")

    if name == "web_eval":
        if "code" not in args or not isinstance(args.get("code"), str) or not args["code"].strip():
            raise Refused("web_eval requires non-empty 'code'")
        max_chars = int(_pick(args, "max_chars", "maxChars", default=GEMINI_SPILL_THRESHOLD))
        if args.get("url"):
            auto_close = True if args.get("auto_close") is None else bool(args["auto_close"])
            res = cli.browse(
                url=str(args["url"]),
                mode="js",
                js=args["code"],
                keep_open=not auto_close,
                private=bool(args.get("private")),
                cancel_key=cancel_key,
            )
            out = _maybe_spill(res.get("text", ""), max_chars)
            if not auto_close and res.get("tab_id"):
                _set_current(cli, res["tab_id"])
                out = f"tabId: {res['tab_id']}\n{out}" if out else f"tabId: {res['tab_id']}"
            return [text(out)], False
        a = cli.js(args["code"], tab_id=args.get("tabId"), cancel_key=cancel_key)
        return [text(_maybe_spill(said("a.js", a), max_chars))], False

    if name == "web_tab":
        action = str(args.get("action") or "").strip().lower()
        if action == "list":
            return _call_impl(cli, "tabs_context", args, cancel_key=cancel_key)
        if action == "open":
            return _call_impl(cli, "tabs_create", args, cancel_key=cancel_key)
        if action == "close":
            return _call_impl(cli, "tabs_close", args, cancel_key=cancel_key)
        if action == "show":
            return _call_impl(cli, "tab_show", args, cancel_key=cancel_key)
        if action == "resize":
            return _call_impl(cli, "resize_page", args, cancel_key=cancel_key)
        if action == "dialog":
            d_args = {k: v for k, v in args.items() if k in ("tabId", "accept", "text")}
            return _call_impl(cli, "handle_dialog", d_args, cancel_key=cancel_key)
        if action == "upload":
            if args.get("imageId"):
                return _call_impl(cli, "upload_image", args, cancel_key=cancel_key)
            return _call_impl(cli, "upload_file", args, cancel_key=cancel_key)
        if action == "gif":
            g_args = dict(args, action=args.get("gif_action") or "stop_recording")
            return _call_impl(cli, "gif_creator", g_args, cancel_key=cancel_key)
        raise Refused(f"web_tab: unknown action “{action}”")

    # MARK: Full 21-tool profile handlers

    if name == "browse":
        url = args.get("url")
        urls = args.get("urls")
        js_code = args.get("js")
        mode = args.get("mode") or ("js" if js_code else "read")
        keep_open = bool(_pick(args, "keepOpen", "keep_open", default=False))
        max_items = _pick(args, "max", "max_items")
        max_chars = _pick(args, "maxChars", "max_chars")
        viewport_only = bool(_pick(args, "viewportOnly", "viewport_only", default=False))
        coords = _optional_bool(args.get("coords"), "coords")
        annotate = bool(args.get("annotate", mode == "capture"))
        scale = _finite_number(args["scale"], "scale", minimum=0.1) if args.get("scale") is not None else None
        quality = _finite_number(args["quality"], "quality", minimum=0.1) if args.get("quality") is not None else None
        width = _finite_number(args["width"], "width", minimum=1.0) if args.get("width") is not None else None
        height = _finite_number(args["height"], "height", minimum=1.0) if args.get("height") is not None else None
        timeout_val = _finite_number(args["timeout"], "timeout", minimum=0.0) if args.get("timeout") is not None else None
        raw_workers = _pick(args, "workers", default=6)
        if isinstance(raw_workers, bool):
            raise Refused("workers must be an integer, not boolean")
        workers = int(raw_workers)
        res = cli.browse(
            url=url,
            urls=urls,
            mode=mode,
            js=js_code,
            wait=args.get("wait"),
            keep_open=keep_open,
            private=bool(args.get("private")),
            mobile=bool(args.get("mobile")),
            filter=args.get("filter") or "interactive",
            ref=args.get("ref"),
            selector=args.get("selector"),
            max_items=int(max_items) if max_items is not None else None,
            max_chars=int(max_chars) if max_chars is not None else None,
            viewport_only=viewport_only,
            coords=coords,
            timeout=timeout_val,
            width=width,
            height=height,
            scale=scale,
            quality=quality,
            annotate=annotate,
            path=args.get("path"),
            workers=workers,
            cancel_key=cancel_key,
        )
        if urls is not None:
            if keep_open:
                sections = []
                for idx, item in enumerate(res.get("results") or [], 1):
                    tid_note = f" (tabId: {item['tab_id']})" if item.get("tab_id") else ""
                    sections.append(f"=== [{idx}/{res['count']}] {item['url']}{tid_note} ===\n{item.get('text', '')}")
                return [text("\n\n".join(sections))], False
            return [text(res.get("text", ""))], False
        out = res.get("text", "")
        if keep_open and res.get("tab_id"):
            _set_current(cli, res["tab_id"])
            out = f"tabId: {res['tab_id']}\n{out}" if out else f"tabId: {res['tab_id']}"
        if res.get("failure"):
            out += f"\nfailed: {res['failure']}"
        if res.get("timeout"):
            out += "\n(still loading)"
        return [text(out)], False

    if name == "batch":
        steps = args.get("steps")
        if not isinstance(steps, list) or not steps:
            raise Refused("batch requires a non-empty 'steps' array")
        output = args.get("output") or "compact"
        if "stopOnError" in args and args["stopOnError"] is not None:
            stop_on_error = bool(args["stopOnError"])
        elif "stop_on_error" in args and args["stop_on_error"] is not None:
            stop_on_error = bool(args["stop_on_error"])
        elif "keepGoing" in args and args["keepGoing"] is not None:
            stop_on_error = not bool(args["keepGoing"])
        else:
            stop_on_error = True
        settle = _optional_bool(args.get("settle"), "settle")
        auto_close = _optional_bool(_pick(args, "autoClose", "auto_close"), "autoClose")
        step_secs = _pick(args, "stepSeconds", "step_seconds")
        res = cli.execute_batch(
            steps,
            tab_id=args.get("tabId"),
            output=output,
            stop_on_error=stop_on_error,
            settle=settle,
            observe=args.get("observe"),
            auto_close=auto_close,
            step_seconds=step_secs,
            cancel_key=cancel_key,
        )
        blocks = _attach_batch_images(res, res.get("text", ""), default_inline=False)
        return blocks, not bool(res.get("ok", True))

    if name == "tabs_context":
        a = cli.tabs(cancel_key=cancel_key)
        lines = [tab_line(t) for t in a.get("tabs", [])]
        level = a.get("level") or ""
        # Keep "\n\n" separator: ClaudeLink.swift parses tab count from text.components(separatedBy: "\n\n").first.
        note = (
            f"\n\nAccess: {level}."
            if a.get("yours")
            else f"\n\nAccess: {level} ([claude] tabs only)."
        )
        return [text("\n".join(lines) + note)], False

    if name == "tabs_create":
        if not args.get("url"):
            raise Refused("tabs_create requires 'url'")
        wait_opt = _optional_bool(args.get("wait"), "wait")
        wait = True if wait_opt is None else wait_opt
        seconds = _finite_number(args["seconds"], "seconds", minimum=0.0) if args.get("seconds") is not None else None
        width = _finite_number(args["width"], "width", minimum=1.0) if args.get("width") is not None else None
        height = _finite_number(args["height"], "height", minimum=1.0) if args.get("height") is not None else None
        a = cli.open(
            url=str(args["url"]),
            private=bool(args.get("private")),
            wait=wait,
            seconds=seconds,
            mobile=bool(args.get("mobile")),
            width=width,
            height=height,
            show=bool(args.get("show")),
            cancel_key=cancel_key,
        )
        if a.get("id"):
            _set_current(cli, a["id"])
        return [text(said("a.open", a))], False

    if name == "tabs_close":
        tab = tab_of(args)
        if not tab:
            raise Refused("which tab? see tabs_context")
        a = cli.close(tab, cancel_key=cancel_key)
        return [text(f"closed {a.get('closed')}")], False

    if name == "resize_page":
        if args.get("width") is None or args.get("height") is None:
            raise Refused("resize_page requires 'width' and 'height'")
        width = _finite_number(args["width"], "width", minimum=1.0)
        height = _finite_number(args["height"], "height", minimum=1.0)
        mobile = bool(args["mobile"]) if "mobile" in args and args["mobile"] is not None else None
        a = cli.resize(width, height, tab_id=args.get("tabId"), mobile=mobile, cancel_key=cancel_key)
        words = f"{a['width']}×{a['height']}" + (" as a phone" if a.get("mobile") else "")
        if a.get("reloaded"):
            words += ", reloaded with that user agent"
        page = a.get("page")
        if page and page != [a["width"], a["height"]]:
            words += f"; the page itself says {page[0]}×{page[1]}"
        if a.get("front"):
            words += " — in the user's window, shown at that size"
        return [text(words)], False

    if name == "upload_file":
        if not args.get("ref") and not args.get("selector") and not args.get("match"):
            raise Refused("upload_file requires 'ref', 'selector', or 'match'")
        if not args.get("paths"):
            raise Refused("upload_file requires 'paths'")
        a = cli.upload(
            args["paths"],
            tab_id=args.get("tabId"),
            ref=args.get("ref"),
            selector=args.get("selector"),
            match=args.get("match"),
            cancel_key=cancel_key,
        )
        return [text(f"{a.get('files')} file(s) " + ("put in the field" if a.get("into") == "field" else "dropped"))], False

    if name == "handle_dialog":
        if "accept" in args or "text" in args:
            cli.dialog(
                tab_id=args.get("tabId"),
                accept=bool(args.get("accept", True)),
                text=str(args["text"]) if args.get("text") is not None else None,
                cancel_key=cancel_key,
            )
            return [text("the next dialog will be answered that way")], False
        a = cli.dialog(tab_id=args.get("tabId"), cancel_key=cancel_key)
        raw_dialogs = a.get("dialogs")
        lines = [
            f"{d.get('kind')}: {d.get('message')} — " + ("accepted" if d.get("accepted") else "refused")
            for d in (raw_dialogs if isinstance(raw_dialogs, list) else [])
            if isinstance(d, dict)
        ]
        return [text("\n".join(lines) or "nothing was asked")], False

    if name == "tab_show":
        a = cli.show(tab_id=args.get("tabId"), cancel_key=cancel_key)
        return [text(f"in front: {tab_line(a)}")], False

    if name == "navigate":
        if not args.get("url"):
            raise Refused("navigate requires 'url'")
        wait_opt = _optional_bool(args.get("wait"), "wait")
        wait = True if wait_opt is None else wait_opt
        seconds = _finite_number(args["seconds"], "seconds", minimum=0.0) if args.get("seconds") is not None else None
        a = cli.navigate(
            str(args["url"]),
            tab_id=args.get("tabId"),
            wait=wait,
            seconds=seconds,
            observe=args.get("observe"),
            cancel_key=cancel_key,
        )
        if a.get("id") and (args.get("tabId") or cli.current_tab is not None or a.get("bench")):
            _set_current(cli, a["id"])
        frame(args, "navigate " + str(args["url"]))
        return [text(said("a.navigate", a))], False

    if name == "read_page":
        max_items = _pick(args, "max", "max_items")
        viewport_only = bool(_pick(args, "viewport_only", "viewportOnly", default=False))
        diff = bool(args.get("diff", False))
        coords = _optional_bool(args.get("coords"), "coords")
        compact = bool(args.get("compact", False))
        a = cli.read(
            tab_id=args.get("tabId"),
            filter=args.get("filter"),
            ref=args.get("ref"),
            selector=args.get("selector"),
            max_items=int(max_items) if max_items is not None else None,
            diff=diff,
            viewport_only=viewport_only,
            coords=coords,
            compact=compact,
            cancel_key=cancel_key,
        )
        # Never overwrite cli.current_tab when tabId was omitted (prevents hijacking user's front tab).
        return [text(said("a.read", a))], False

    if name == "find":
        if not args.get("query"):
            raise Refused("find requires 'query'")
        max_items = _pick(args, "max", "max_items")
        a = cli.find(
            str(args["query"]),
            tab_id=args.get("tabId"),
            max_items=int(max_items) if max_items is not None else None,
            cancel_key=cancel_key,
        )
        return [text(said("a.find", a))], False

    if name == "get_page_text":
        max_chars = _pick(args, "max_chars", "maxChars", "max")
        a = cli.text(
            tab_id=args.get("tabId"),
            max_chars=int(max_chars) if max_chars is not None else None,
            ref=args.get("ref"),
            mode=args.get("mode"),
            cancel_key=cancel_key,
        )
        return [text(said("a.text", a))], False

    if name == "form_input":
        if not args.get("ref") and not args.get("selector") and not args.get("match"):
            raise Refused("form_input requires 'ref', 'selector', or 'match'")
        if "value" not in args:
            raise Refused("form_input requires 'value'")
        a = cli.fill(
            args["value"],
            tab_id=args.get("tabId"),
            ref=args.get("ref"),
            selector=args.get("selector"),
            match=args.get("match"),
            role=args.get("role"),
            observe=args.get("observe"),
            cancel_key=cancel_key,
        )
        return [text(said("a.fill", a))], False

    if name == "wait_for":
        secs = _finite_number(args["seconds"], "seconds", minimum=0.0) if args.get("seconds") is not None else 10.0
        a = cli.wait_for(
            tab_id=args.get("tabId"),
            selector=args.get("selector"),
            text=args.get("text"),
            idle=bool(args.get("idle")),
            gone=bool(args.get("gone")),
            url=args.get("url"),
            seconds=secs,
            cancel_key=cancel_key,
        )
        return [text(said("a.wait", a))], False

    if name == "javascript_tool":
        if "code" not in args or not isinstance(args.get("code"), str):
            raise Refused("javascript_tool requires 'code'")
        raw_cap = _pick(args, "max_chars", "maxChars", default=DEFAULT_JS_MAX_CHARS)
        max_chars = int(raw_cap) if raw_cap is not None else DEFAULT_JS_MAX_CHARS
        a = cli.js(args["code"], tab_id=args.get("tabId"), max_chars=max_chars, cancel_key=cancel_key)
        return [text(said("a.js", a))], False

    if name == "read_console_messages":
        only_errors = bool(_pick(args, "onlyErrors", "only_errors", default=False))
        limit = int(args.get("limit") or 100)
        max_chars = int(_pick(args, "max_chars", "maxChars", default=DEFAULT_LOG_MAX_CHARS))
        a = cli.console(
            tab_id=args.get("tabId"),
            pattern=args.get("pattern"),
            only_errors=only_errors,
            limit=limit,
            clear=bool(args.get("clear")),
            max_chars=max_chars,
            cancel_key=cancel_key,
        )
        return [text(a.get("text", "no messages"))], False

    if name == "read_network_requests":
        failed_only = bool(_pick(args, "failed_only", "onlyFailed", default=False))
        limit = int(args.get("limit") or 100)
        max_chars = int(_pick(args, "max_chars", "maxChars", default=DEFAULT_LOG_MAX_CHARS))
        a = cli.network(
            tab_id=args.get("tabId"),
            pattern=args.get("pattern"),
            failed_only=failed_only,
            limit=limit,
            clear=bool(args.get("clear")),
            max_chars=max_chars,
            cancel_key=cancel_key,
        )
        return [text(a.get("text", "no requests"))], False

    if name == "upload_image":
        image_id = str(args.get("imageId") or "")
        with _state_lock:
            data = shots.get(image_id)
        if not data:
            raise Refused(f"no screenshot {image_id} — take one with computer screenshot and use its imageId")
        req: Dict[str, Any] = {
            "do": "a.upload",
            "files": [
                {
                    "name": os.path.basename(args.get("filename") or "screenshot.jpg"),
                    "type": "image/jpeg",
                    "data": data,
                }
            ],
        }
        tid = tab_of(args)
        if tid:
            req["id"] = tid
        if args.get("ref"):
            req["ref"] = args["ref"]
        elif args.get("selector"):
            req["selector"] = args["selector"]
        elif args.get("match"):
            req["match"] = args["match"]
        elif args.get("coordinate") is not None:
            req["x"], req["y"] = _parse_xy(args["coordinate"], "coordinate")
        else:
            raise Refused("upload_image needs a ref, selector, match, or coordinate")
        a = cli.ask(req, cancel_key=cancel_key)
        return [text(f"{a.get('files')} image " + ("put in the field" if a.get("into") == "field" else "dropped"))], False

    if name == "gif_creator":
        action = args.get("action")
        if action == "start_recording":
            with _state_lock:
                recording.update(on=True, frames=[])
            return [text("recording — take a screenshot now for the first frame")], False
        if action == "stop_recording":
            with _state_lock:
                recording["on"] = False
                count = len(recording["frames"])
            return [text(f"stopped with {count} frames")], False
        if action == "clear":
            with _state_lock:
                recording.update(on=False, frames=[])
            return [text("frames discarded")], False
        if action == "export":
            drop_xy = _parse_xy(args["coordinate"], "coordinate") if args.get("coordinate") is not None else None
            with _state_lock:
                frames = list(recording["frames"])
            if not frames:
                raise Refused("no frames — start_recording, act, then export")
            a = cli.ask(
                {
                    "do": "a.gif",
                    "frames": frames,
                    "options": args.get("options") or {},
                    "name": args.get("filename") or "",
                },
                timeout=120.0,
                cancel_key=cancel_key,
            )
            if drop_xy is not None:
                with open(a["path"], "rb") as f:
                    gif = base64.b64encode(f.read()).decode("ascii")
                req = {
                    "do": "a.upload",
                    "x": drop_xy[0],
                    "y": drop_xy[1],
                    "files": [{"name": os.path.basename(a["path"]), "type": "image/gif", "data": gif}],
                }
                tid = tab_of(args)
                if tid:
                    req["id"] = tid
                cli.ask(req, cancel_key=cancel_key)
                return [text(f"{a['frames']} frames, {a['bytes'] // 1024} KB, dropped on the page — also at {a['path']}")], False
            return [text(f"{a['frames']} frames, {a['bytes'] // 1024} KB: {a['path']}")], False
        raise Refused(f"unknown action {action}")

    if name == "computer":
        action = args.get("action")
        settle = _optional_bool(args.get("settle"), "settle")
        if action in ("screenshot", "zoom"):
            # Smarter default: scale=0.5 on screenshot when omitted (4x fewer tokens).
            default_scale = 0.5 if action == "screenshot" else None
            scale = (
                _finite_number(args["scale"], "scale", minimum=0.1)
                if args.get("scale") is not None
                else default_scale
            )
            quality = _finite_number(args["quality"], "quality", minimum=0.1) if args.get("quality") is not None else None
            max_dim = int(args["max_dim"]) if args.get("max_dim") is not None else None
            region = None
            region_norm = args.get("region_norm")
            ref = args.get("ref")
            selector = args.get("selector")
            match = args.get("match")
            if action == "zoom":
                raw_region = args.get("region")
                if region_norm is None:
                    if not isinstance(raw_region, (list, tuple)) or len(raw_region) != 4:
                        raise Refused("zoom needs region [x0, y0, x1, y1] (or region_norm)")
                    region = [_finite_number(v, "region") for v in raw_region]
                ref = None
                selector = None
                match = None
            a = cli.shot(
                tab_id=args.get("tabId"),
                scale=scale,
                quality=quality,
                ref=ref,
                selector=selector,
                match=match,
                role=args.get("role"),
                region=region,
                region_norm=region_norm,
                format=args.get("format"),
                max_dim=max_dim,
                annotate=bool(args.get("annotate", False)),
                cancel_key=cancel_key,
            )
            if action == "screenshot" and not ref and not selector:
                frame(args, "screenshot", answer=a)
            inline = True if args.get("inline") is None else bool(args.get("inline"))
            blocks = _format_shot_blocks(
                a,
                action=action,
                ref=ref,
                inline=inline,
                save_to_disk=bool(args.get("save_to_disk")),
            )
            return blocks, False

        if action == "left_click_drag":
            a = cli.drag(
                tab_id=args.get("tabId"),
                ref=args.get("ref"),
                coordinate=args.get("coordinate"),
                to_ref=args.get("to_ref"),
                to_coordinate=args.get("to_coordinate"),
                norm=args.get("norm"),
                to_norm=args.get("to_norm"),
                settle=settle,
                cancel_key=cancel_key,
            )
            start = spot(args, a)
            end = list(_parse_xy(args["to_coordinate"], "to_coordinate")) if args.get("to_coordinate") is not None else None
            frame(args, "drag", drag=(start + end) if start and end else None)
            return [text(said("a.drag", a))], False

        if action in ("left_click", "double_click", "triple_click", "right_click"):
            button = {
                "left_click": "left",
                "double_click": "double",
                "triple_click": "triple",
                "right_click": "right",
            }[action]
            a = cli.click(
                tab_id=args.get("tabId"),
                ref=args.get("ref"),
                selector=args.get("selector"),
                match=args.get("match"),
                role=args.get("role"),
                coordinate=args.get("coordinate"),
                norm=args.get("norm"),
                button=button,
                modifiers=args.get("modifiers"),
                settle=settle,
                observe=args.get("observe"),
                cancel_key=cancel_key,
            )
            frame(args, action.replace("_", " "), click=spot(args, a))
            return [text(said("a.click", a))], False

        if action == "hover":
            a = cli.hover(
                tab_id=args.get("tabId"),
                ref=args.get("ref"),
                selector=args.get("selector"),
                match=args.get("match"),
                role=args.get("role"),
                coordinate=args.get("coordinate"),
                norm=args.get("norm"),
                cancel_key=cancel_key,
            )
            frame(args, "hover", click=spot(args, a))
            return [text(said("a.hover", a))], False

        if action == "type":
            txt = str(args.get("text", ""))
            a = cli.type(
                txt,
                tab_id=args.get("tabId"),
                ref=args.get("ref"),
                selector=args.get("selector"),
                match=args.get("match"),
                role=args.get("role"),
                coordinate=args.get("coordinate"),
                norm=args.get("norm"),
                keys=bool(args.get("keys")),
                settle=settle,
                observe=args.get("observe"),
                cancel_key=cancel_key,
            )
            frame(args, "type “" + txt[:40] + "”")
            return [text(said("a.type", a))], False

        if action == "key":
            # Accept `text`, `key`, OR string `keys` (fixes parameter inversion trap vs batch/sweb!).
            raw_keys = args.get("text")
            if not raw_keys:
                raw_keys = args.get("key")
            if not raw_keys and isinstance(args.get("keys"), str):
                raw_keys = args.get("keys")
            chords = str(raw_keys or "")
            repeat = int(args["repeat"]) if args.get("repeat") is not None else None
            a = cli.key(
                chords,
                tab_id=args.get("tabId"),
                repeat=repeat,
                settle=settle,
                observe=args.get("observe"),
                cancel_key=cancel_key,
            )
            frame(args, "key " + chords)
            return [text(said("a.key", a))], False

        if action in ("scroll", "scroll_to"):
            if action == "scroll":
                direction = args.get("scroll_direction", "down")
                raw_amt = 3.0 if args.get("scroll_amount") is None else args["scroll_amount"]
                amount = _finite_number(raw_amt, "scroll_amount")
                a = cli.scroll(
                    tab_id=args.get("tabId"),
                    direction=direction,
                    amount=amount,
                    ref=args.get("ref"),
                    selector=args.get("selector"),
                    match=args.get("match"),
                    role=args.get("role"),
                    coordinate=args.get("coordinate"),
                    norm=args.get("norm"),
                    observe=args.get("observe"),
                    cancel_key=cancel_key,
                )
                label = "scroll " + str(direction)
            else:
                a = cli.scroll(
                    tab_id=args.get("tabId"),
                    ref=args.get("ref"),
                    selector=args.get("selector"),
                    match=args.get("match"),
                    role=args.get("role"),
                    coordinate=args.get("coordinate"),
                    norm=args.get("norm"),
                    observe=args.get("observe"),
                    cancel_key=cancel_key,
                )
                label = "scroll to " + str(args.get("ref") or args.get("selector") or args.get("match") or "")
            frame(args, label)
            return [text(said("a.scroll", a))], False

        if action == "wait":
            raw_dur = 1.0 if args.get("duration") is None else args["duration"]
            dur = _finite_number(raw_dur, "duration", minimum=0.0)
            time.sleep(min(30.0, dur))
            return [text("waited")], False

        raise Refused(f"unknown action {action}")

    raise Refused(f"unknown tool {name}")


# MARK: - MCP over stdio (Concurrent + JSON-RPC 2.0 Batching + Cancellation)


def send(message: Any) -> None:
    line = json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n"
    with _stdout_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def _handle_notification(message: Dict[str, Any]) -> None:
    """Process MCP JSON-RPC notifications (e.g. notifications/cancelled)."""
    method = message.get("method")
    if method == "notifications/cancelled":
        params = message.get("params")
        if isinstance(params, dict) and "requestId" in params:
            req_id = params["requestId"]
            with _inflight_lock:
                ck = _inflight.get(req_id)
            if ck:
                _active_client().abort_request(ck)


def _reserve_cancel_key(mid: Any) -> str:
    """Pre-register a cancel key for `mid` on the reader thread BEFORE submitting to the pool."""
    ck = _next_cancel_key()
    with _inflight_lock:
        _inflight[mid] = ck
    return ck


def handle_request(message: Any, *, cancel_key: Optional[str] = None) -> Optional[Dict[str, Any]]:
    """Process one JSON-RPC 2.0 request dict. Returns None for notifications."""
    if not isinstance(message, dict):
        return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}}
    method = message.get("method")
    mid = message.get("id")
    if not isinstance(method, str) or not method:
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32600, "message": "Invalid Request"}}
    if mid is None:
        _handle_notification(message)
        return None  # notification
    try:
        if method == "initialize":
            params = message.get("params") or {}
            proto = params.get("protocolVersion", "2024-11-05") if isinstance(params, dict) else "2024-11-05"
            result: Dict[str, Any] = {
                "protocolVersion": proto,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "search", "version": VERSION},
                "instructions": INSTRUCTIONS,
            }
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            params = message.get("params") or {}
            if not isinstance(params, dict):
                return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Invalid params"}}
            ck = cancel_key or _reserve_cancel_key(mid)
            try:
                if _sc._ACTIVE_SOCKETS.is_aborted(ck):
                    raise Refused("request cancelled")
                content, is_err = _call_with_status(params.get("name"), params.get("arguments") or {}, cancel_key=ck)
                result = {"content": content}
                if is_err:
                    result["isError"] = True
            except Refused as e:
                result = {"content": [text(f"Error: {e}")], "isError": True}
            except (socket.timeout, OSError) as e:
                result = {"content": [text(f"Error: Search didn't answer ({e})")], "isError": True}
            finally:
                with _inflight_lock:
                    if _inflight.get(mid) == ck:
                        _inflight.pop(mid, None)
                _sc._ACTIVE_SOCKETS.clear_aborted(ck)
        elif method == "ping":
            result = {}
        else:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"no method {method}"}}
        return {"jsonrpc": "2.0", "id": mid, "result": result}
    except Exception as e:  # never die on one bad call
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": str(e)}}


def _is_async_request(message: Any) -> bool:
    return isinstance(message, dict) and message.get("method") == "tools/call" and message.get("id") is not None


def _dispatch_single(
    pool: ThreadPoolExecutor,
    message: Dict[str, Any],
    pending: List[Future],
) -> None:
    if _is_async_request(message):
        ck = _reserve_cancel_key(message.get("id"))

        def _worker(msg: Dict[str, Any], key: str) -> None:
            resp = handle_request(msg, cancel_key=key)
            if resp is not None:
                send(resp)

        pending.append(pool.submit(_worker, message, ck))
        return
    resp = handle_request(message)
    if resp is not None:
        send(resp)


def _dispatch_batch(
    pool: ThreadPoolExecutor,
    messages: List[Any],
    pending: List[Future],
) -> None:
    if not messages:
        send({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}})
        return

    # Process notifications immediately while preserving positions of all response-producing entries.
    work: List[Any] = []
    for item in messages:
        if isinstance(item, dict) and isinstance(item.get("method"), str) and item.get("method") and item.get("id") is None:
            _handle_notification(item)
            continue
        work.append(item)

    if not work:
        return  # all notifications -> JSON-RPC 2.0 mandates no response

    total = len(work)
    results: List[Optional[Dict[str, Any]]] = [None] * total
    remaining = [total]
    batch_lock = threading.Lock()

    def _finish(idx: int, resp: Optional[Dict[str, Any]]) -> None:
        to_send: Optional[List[Dict[str, Any]]] = None
        with batch_lock:
            results[idx] = resp
            remaining[0] -= 1
            if remaining[0] == 0:
                to_send = [r for r in results if r is not None]
        if to_send:
            send(to_send)

    def _batch_worker(idx: int, item: Any, key: str) -> None:
        _finish(idx, handle_request(item, cancel_key=key))

    for idx, item in enumerate(work):
        if _is_async_request(item):
            ck = _reserve_cancel_key(item.get("id"))
            pending.append(pool.submit(_batch_worker, idx, item, ck))
        else:
            _finish(idx, handle_request(item))


def _parse_cli_args(argv: List[str]) -> Optional[str]:
    profile: Optional[str] = None
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok == "--profile" and i + 1 < len(argv):
            profile = argv[i + 1]
            i += 2
            continue
        if tok.startswith("--profile="):
            profile = tok.split("=", 1)[1]
            i += 1
            continue
        i += 1
    return profile


def main(argv: Optional[List[str]] = None) -> None:
    cli_profile = _parse_cli_args(sys.argv[1:] if argv is None else argv)
    if cli_profile:
        configure_profile(cli_profile)

    # UTF-8 both ways, whatever the locale the host starts this in.
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")

    pool = ThreadPoolExecutor(max_workers=MAX_WORKERS)
    pending: List[Future] = []
    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            # Prune completed futures periodically so pending stays tiny
            if len(pending) > 32:
                pending = [f for f in pending if not f.done()]
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}})
                continue
            if isinstance(message, list):
                _dispatch_batch(pool, message, pending)
            elif isinstance(message, dict):
                _dispatch_single(pool, message, pending)
            else:
                send({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}})
    except (KeyboardInterrupt, BrokenPipeError):
        pass
    finally:
        # Bounded drain on stdin EOF: lets quick in-flight requests finish cleanly
        # without ever hanging 180s on a stalled socket!
        live = [f for f in pending if not f.done()]
        if live:
            _, still_running = _wait_futures(live, timeout=max(0.1, SHUTDOWN_GRACE_SECONDS))
            if still_running:
                _sc._ACTIVE_SOCKETS.abort_all()
                _wait_futures(still_running, timeout=0.5)
        try:
            _active_client().close_pool()
        except Exception:
            pass
        pool.shutdown(wait=False, cancel_futures=True)


if __name__ == "__main__":
    main()
