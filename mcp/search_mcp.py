#!/usr/bin/env python3
"""Claude in Search: an accelerated MCP server for the Search browser.

    claude mcp add --scope user search -- python3 /Applications/Search.app/Contents/Resources/search_mcp.py

Speaks MCP (JSON-RPC 2.0, including concurrent tools/call dispatch and batch
arrays) over stdio and drives Search through `mcp/search_client.py` over
Search's local AF_UNIX bench socket. Python 3.9+ standard library only.
"""

from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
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

VERSION = "2.0.0"
PATIENCE = int(_sc.PATIENCE)
MAX_WORKERS = 8
DEFAULT_JS_MAX_CHARS = 32768
DEFAULT_LOG_MAX_CHARS = 32768

WORLD = os.environ.get("SEARCH_WORLD", "").strip().lower()
FROM = os.environ.get("SEARCH_MCP_FROM", "claude")

_state_lock = threading.RLock()
_stdout_lock = threading.Lock()

_initial_env_socket = _sc.resolve_socket()
client = _sc.SearchClient(from_tag=FROM)
_initial_client = client
SOCKET = client.socket_path
_initial_socket = SOCKET

# Shared mutable session state (always guarded by _state_lock; never held during I/O).
shots: Dict[str, str] = {}
shot_order: List[str] = []
recording: Dict[str, Any] = {"on": False, "frames": []}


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
    """Live dict view (`current['id']`) backed solely by the active client's current_tab.

    Eliminates dual-state races where a stale `current['id']` could resurrect a
    just-closed tab under concurrent tool execution.
    """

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
    jpeg = answer.get("jpeg", "")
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
    entry: Dict[str, Any] = {
        "jpeg": a["jpeg"],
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


def _write_exclusive_0600(folder: str, prefix: str, raw: bytes) -> str:
    """Create a collision-safe mode-0o600 JPEG via O_CREAT|O_EXCL (`mkstemp`)."""
    fd, path = tempfile.mkstemp(prefix=prefix, suffix=".jpg", dir=folder)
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


def _save_jpeg(jpeg_b64: str, image_id: str) -> str:
    """Save a base64 JPEG atomically (mode 0o600, O_EXCL), with safe temp fallback."""
    stamp = time.strftime("%Y%m%d-%H%M%S")
    prefix = f"search-{stamp}-{image_id}-"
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
            return _write_exclusive_0600(target, prefix, raw)
        except OSError as exc:
            last_err = exc
    raise Refused(f"could not save screenshot: {last_err}")


def said(verb: str, answer: Dict[str, Any]) -> str:
    """Format a bench reply with any dialog or popup decorations."""
    return _sc.format_answer(verb, answer, compact=False)


# MARK: - Instructions & Slim Tool Schemas

INSTRUCTIONS = (
    "Search browser on this Mac. Fast path: use `browse` for one-shot open+read/text/js/audit "
    "or parallel `urls` (auto-closes tabs); use `batch` to chain actions (supports open/close/wait/read/console/network). "
    "Call `tabs_context` only when inspecting existing tabs. "
    "Prefer `read_page` (`diff:true` on re-reads, `viewport_only:true` on large pages) and `find` over screenshots; "
    "for shots use `scale:0.5` or `inline:false`. "
    "Localhost & Claude tabs record console/network from load; `navigate` url `hard` busts caches; dialogs auto-answer."
)

TAB = {"type": "string", "description": "Tab id (defaults to last used tab)."}
REF = {"type": "string", "description": "Element ref (e.g. r12, f1.r4)."}
XY = {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2}

_RO = {"readOnlyHint": True, "idempotentHint": True}
_RW_OPEN = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True}
_RW_LOCAL = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}
_RW_IDEM = {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True}
_DESTRUCTIVE = {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": False}

TOOLS: List[Dict[str, Any]] = [
    {
        "name": "browse",
        "description": "Open URL(s), wait, extract (read|text|js|audit), and auto-close in 1 call. Pass urls for parallel fan-out.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string"},
                "urls": {"type": "array", "items": {"type": "string"}},
                "mode": {"type": "string", "enum": ["read", "text", "js", "audit"]},
                "js": {"type": "string"},
                "wait": {
                    "type": "object",
                    "properties": {
                        "selector": {"type": "string"},
                        "text": {"type": "string"},
                        "idle": {"type": "boolean"},
                        "seconds": {"type": "number"},
                    },
                },
                "keepOpen": {"type": "boolean"},
                "private": {"type": "boolean"},
                "mobile": {"type": "boolean"},
                "filter": {"type": "string", "enum": ["interactive", "all"]},
                "selector": {"type": "string"},
                "max": {"type": "integer"},
                "maxChars": {"type": "integer"},
                "viewportOnly": {"type": "boolean"},
                "workers": {"type": "integer", "minimum": 1, "maximum": 12},
            },
        },
    },
    {
        "name": "batch",
        "description": (
            "Run steps in order in 1 call. Verbs: open,close,tabs,navigate,wait,sleep,read,find,text,js,"
            "click,hover,type,fill,key,scroll,drag,shot,console,network,resize,show,dialog,dialogs,upload. "
            "Propagates open tabId; [open,...,close] auto-closes on error; settle:false skips 120ms action waits."
        ),
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "steps": {"type": "array", "items": {"type": "object"}},
                "output": {"type": "string", "enum": ["compact", "last", "all", "errors"]},
                "stopOnError": {"type": "boolean"},
                "settle": {"type": "boolean"},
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
        "description": "Open a Claude tab at url (1280x800, wait=true). mobile: iPhone UA (390x844); private: empty cookies; show: focus.",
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
        "description": "Resize a Claude tab (e.g. 390x844 mobile:true). Changing mobile reloads with that UA.",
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
        "description": "Close a Claude tab.",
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
        "description": "Go to url or back|forward|reload|hard|empty (wait=true). Opens a Claude tab if none is active.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "url": {"type": "string"},
                "wait": {"type": "boolean"},
                "seconds": {"type": "number"},
            },
            "required": ["url"],
        },
    },
    {
        "name": "read_page",
        "description": "List page/frame elements with refs ([r12],[f1.r4]) and @x,y. Scope with ref/selector; diff:true for delta, viewport_only:true skips offscreen.",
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
        "description": "Extract main/article (or body) text, or text under ref.",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "ref": REF,
                "max": {"type": "integer"},
                "max_chars": {"type": "integer"},
            },
        },
    },
    {
        "name": "computer",
        "description": (
            "Real mouse/keyboard/screenshot actions (prefer ref over coordinate). "
            "screenshot: scale(0.1-1), quality(0.1-1), inline:false saves to disk without base64, save_to_disk writes copy. "
            "zoom: region [x0,y0,x1,y1]. key: chords e.g. 'Enter','cmd+a Backspace'. "
            "scroll: scroll_direction + scroll_amount (100px ticks). settle:false skips 120ms wait on click/type/key/drag. wait: duration sec (max 30)."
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
                "coordinate": XY,
                "to_ref": REF,
                "to_coordinate": XY,
                "text": {"type": "string"},
                "keys": {"type": "boolean"},
                "modifiers": {"type": "string"},
                "repeat": {"type": "integer"},
                "scroll_direction": {"type": "string", "enum": ["up", "down", "left", "right"]},
                "scroll_amount": {"type": "number"},
                "duration": {"type": "number"},
                "region": {"type": "array", "items": {"type": "number"}, "minItems": 4, "maxItems": 4},
                "scale": {"type": "number", "minimum": 0.1, "maximum": 1},
                "quality": {"type": "number", "minimum": 0.1, "maximum": 1},
                "inline": {"type": "boolean"},
                "save_to_disk": {"type": "boolean"},
                "settle": {"type": "boolean"},
            },
            "required": ["action"],
        },
    },
    {
        "name": "form_input",
        "description": "Set input, <select> (value/text), checkbox or radio directly.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {"tabId": TAB, "ref": REF, "value": {}},
            "required": ["ref", "value"],
        },
    },
    {
        "name": "upload_file",
        "description": "Upload local paths (<=24 MB) to a file input or drop zone.",
        "annotations": _RW_OPEN,
        "inputSchema": {
            "type": "object",
            "properties": {"tabId": TAB, "ref": REF, "paths": {"type": "array", "items": {"type": "string"}}},
            "required": ["ref", "paths"],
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
                "options": {"type": "object"},
            },
            "required": ["action"],
        },
    },
    {
        "name": "wait_for",
        "description": "Wait for CSS selector, page text, or network idle (default 10s).",
        "annotations": _RO,
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabId": TAB,
                "selector": {"type": "string"},
                "text": {"type": "string"},
                "idle": {"type": "boolean"},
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
            },
        },
    },
]


# MARK: - Tool Dispatch

def _pick(args: Dict[str, Any], *keys: str, default: Any = None) -> Any:
    for k in keys:
        if k in args and args[k] is not None:
            return args[k]
    return default


def call(name: str, args: Dict[str, Any]) -> List[Dict[str, Any]]:
    if not isinstance(args, dict):
        raise Refused("arguments must be an object")
    cli = _active_client()

    try:
        return _call_impl(cli, name, args)
    except (ValueError, TypeError) as exc:
        raise Refused(str(exc)) from exc


def _call_impl(cli: _sc.SearchClient, name: str, args: Dict[str, Any]) -> List[Dict[str, Any]]:
    if name == "browse":
        url = args.get("url")
        urls = args.get("urls")
        js_code = args.get("js")
        mode = args.get("mode") or ("js" if js_code else "read")
        keep_open = bool(_pick(args, "keepOpen", "keep_open", default=False))
        max_items = _pick(args, "max", "max_items")
        max_chars = _pick(args, "maxChars", "max_chars")
        viewport_only = bool(_pick(args, "viewportOnly", "viewport_only", default=False))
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
            max_chars=int(max_chars) if max_chars is not None else None,
            viewport_only=viewport_only,
            workers=workers,
        )
        if urls is not None:
            if keep_open:
                sections = []
                for idx, item in enumerate(res.get("results") or [], 1):
                    tid_note = f" (tabId: {item['tab_id']})" if item.get("tab_id") else ""
                    sections.append(f"=== [{idx}/{res['count']}] {item['url']}{tid_note} ===\n{item.get('text', '')}")
                return [text("\n\n".join(sections))]
            return [text(res.get("text", ""))]
        out = res.get("text", "")
        if keep_open and res.get("tab_id"):
            _set_current(cli, res["tab_id"])
            out = f"tabId: {res['tab_id']}\n{out}" if out else f"tabId: {res['tab_id']}"
        if res.get("failure"):
            out += f"\nfailed: {res['failure']}"
        if res.get("timeout"):
            out += "\n(still loading)"
        return [text(out)]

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
        res = cli.execute_batch(
            steps,
            tab_id=args.get("tabId"),
            output=output,
            stop_on_error=stop_on_error,
            settle=settle,
        )
        return [text(res.get("text", ""))]

    if name == "tabs_context":
        a = cli.tabs()
        lines = [tab_line(t) for t in a.get("tabs", [])]
        level = a.get("level") or ""
        # Keep "\n\n" separator: ClaudeLink.swift parses tab count from text.components(separatedBy: "\n\n").first.
        note = (
            f"\n\nAccess: {level}."
            if a.get("yours")
            else f"\n\nAccess: {level} ([claude] tabs only)."
        )
        return [text("\n".join(lines) + note)]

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
        )
        if a.get("id"):
            _set_current(cli, a["id"])
        return [text(said("a.open", a))]

    if name == "tabs_close":
        tab = tab_of(args)
        if not tab:
            raise Refused("which tab? see tabs_context")
        a = cli.close(tab)
        return [text(f"closed {a.get('closed')}")]

    if name == "resize_page":
        if args.get("width") is None or args.get("height") is None:
            raise Refused("resize_page requires 'width' and 'height'")
        width = _finite_number(args["width"], "width", minimum=1.0)
        height = _finite_number(args["height"], "height", minimum=1.0)
        mobile = bool(args["mobile"]) if "mobile" in args and args["mobile"] is not None else None
        a = cli.resize(width, height, tab_id=args.get("tabId"), mobile=mobile)
        words = f"{a['width']}×{a['height']}" + (" as a phone" if a.get("mobile") else "")
        if a.get("reloaded"):
            words += ", reloaded with that user agent"
        page = a.get("page")
        if page and page != [a["width"], a["height"]]:
            words += f"; the page itself says {page[0]}×{page[1]}"
        if a.get("front"):
            words += " — in the user's window, shown at that size"
        return [text(words)]

    if name == "upload_file":
        if not args.get("ref") and not args.get("selector"):
            raise Refused("upload_file requires 'ref'")
        if not args.get("paths"):
            raise Refused("upload_file requires 'paths'")
        a = cli.upload(args["paths"], tab_id=args.get("tabId"), ref=args.get("ref"), selector=args.get("selector"))
        return [text(f"{a.get('files')} file(s) " + ("put in the field" if a.get("into") == "field" else "dropped"))]

    if name == "handle_dialog":
        if "accept" in args or "text" in args:
            cli.dialog(
                tab_id=args.get("tabId"),
                accept=bool(args.get("accept", True)),
                text=str(args["text"]) if args.get("text") is not None else None,
            )
            return [text("the next dialog will be answered that way")]
        a = cli.dialog(tab_id=args.get("tabId"))
        lines = [
            f"{d.get('kind')}: {d.get('message')} — " + ("accepted" if d.get("accepted") else "refused")
            for d in a.get("dialogs", [])
        ]
        return [text("\n".join(lines) or "nothing was asked")]

    if name == "tab_show":
        a = cli.show(tab_id=args.get("tabId"))
        return [text(f"in front: {tab_line(a)}")]

    if name == "navigate":
        if not args.get("url"):
            raise Refused("navigate requires 'url'")
        wait_opt = _optional_bool(args.get("wait"), "wait")
        wait = True if wait_opt is None else wait_opt
        seconds = _finite_number(args["seconds"], "seconds", minimum=0.0) if args.get("seconds") is not None else None
        a = cli.navigate(str(args["url"]), tab_id=args.get("tabId"), wait=wait, seconds=seconds)
        if a.get("id"):
            _set_current(cli, a["id"])
        frame(args, "navigate " + str(args["url"]))
        return [text(said("a.navigate", a))]

    if name == "read_page":
        max_items = _pick(args, "max", "max_items")
        viewport_only = bool(_pick(args, "viewport_only", "viewportOnly", default=False))
        diff = bool(args.get("diff", False))
        a = cli.read(
            tab_id=args.get("tabId"),
            filter=args.get("filter"),
            ref=args.get("ref"),
            selector=args.get("selector"),
            max_items=int(max_items) if max_items is not None else None,
            diff=diff,
            viewport_only=viewport_only,
        )
        if a.get("tab"):
            _set_current(cli, a["tab"])
        return [text(said("a.read", a))]

    if name == "find":
        if not args.get("query"):
            raise Refused("find requires 'query'")
        max_items = _pick(args, "max", "max_items")
        a = cli.find(str(args["query"]), tab_id=args.get("tabId"), max_items=int(max_items) if max_items is not None else None)
        return [text(said("a.find", a))]

    if name == "get_page_text":
        max_chars = _pick(args, "max_chars", "maxChars", "max")
        a = cli.text(
            tab_id=args.get("tabId"),
            max_chars=int(max_chars) if max_chars is not None else None,
            ref=args.get("ref"),
        )
        return [text(said("a.text", a))]

    if name == "form_input":
        if not args.get("ref") and not args.get("selector"):
            raise Refused("form_input requires 'ref'")
        if "value" not in args:
            raise Refused("form_input requires 'value'")
        a = cli.fill(args["value"], tab_id=args.get("tabId"), ref=args.get("ref"), selector=args.get("selector"))
        return [text(said("a.fill", a))]

    if name == "wait_for":
        secs = _finite_number(args["seconds"], "seconds", minimum=0.0) if args.get("seconds") is not None else 10.0
        a = cli.wait_for(
            tab_id=args.get("tabId"),
            selector=args.get("selector"),
            text=args.get("text"),
            idle=bool(args.get("idle")),
            seconds=secs,
        )
        return [text(said("a.wait", a))]

    if name == "javascript_tool":
        if "code" not in args or not isinstance(args.get("code"), str):
            raise Refused("javascript_tool requires 'code'")
        raw_cap = _pick(args, "max_chars", "maxChars", default=DEFAULT_JS_MAX_CHARS)
        max_chars = int(raw_cap) if raw_cap is not None else DEFAULT_JS_MAX_CHARS
        a = cli.js(args["code"], tab_id=args.get("tabId"), max_chars=max_chars)
        return [text(said("a.js", a))]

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
        )
        return [text(a.get("text", "no messages"))]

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
        )
        return [text(a.get("text", "no requests"))]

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
        elif args.get("coordinate") is not None:
            req["x"], req["y"] = _parse_xy(args["coordinate"], "coordinate")
        else:
            raise Refused("upload_image needs a ref or a coordinate")
        a = cli.ask(req)
        return [text(f"{a.get('files')} image " + ("put in the field" if a.get("into") == "field" else "dropped"))]

    if name == "gif_creator":
        action = args.get("action")
        if action == "start_recording":
            with _state_lock:
                recording.update(on=True, frames=[])
            return [text("recording — take a screenshot now for the first frame")]
        if action == "stop_recording":
            with _state_lock:
                recording["on"] = False
                count = len(recording["frames"])
            return [text(f"stopped with {count} frames")]
        if action == "clear":
            with _state_lock:
                recording.update(on=False, frames=[])
            return [text("frames discarded")]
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
                cli.ask(req)
                return [text(f"{a['frames']} frames, {a['bytes'] // 1024} KB, dropped on the page — also at {a['path']}")]
            return [text(f"{a['frames']} frames, {a['bytes'] // 1024} KB: {a['path']}")]
        raise Refused(f"unknown action {action}")

    if name == "computer":
        action = args.get("action")
        settle = _optional_bool(args.get("settle"), "settle")
        if action in ("screenshot", "zoom"):
            scale = _finite_number(args["scale"], "scale", minimum=0.1) if args.get("scale") is not None else None
            quality = _finite_number(args["quality"], "quality", minimum=0.1) if args.get("quality") is not None else None
            region = None
            ref = args.get("ref")
            if action == "zoom":
                raw_region = args.get("region")
                if not isinstance(raw_region, (list, tuple)) or len(raw_region) != 4:
                    raise Refused("zoom needs region [x0, y0, x1, y1]")
                region = [_finite_number(v, "region") for v in raw_region]
                ref = None
            a = cli.shot(tab_id=args.get("tabId"), scale=scale, quality=quality, ref=ref, region=region)
            image_id = keep_shot(a)
            if action == "screenshot" and not args.get("ref"):
                frame(args, "screenshot", answer=a)
            page_w, page_h = a.get("pageWidth", a["width"]), a.get("pageHeight", a["height"])
            if action == "zoom":
                where = (
                    f"{a['width']}×{a['height']} picture of the page from "
                    f"({a['left']}, {a['top']}) to ({a['left'] + page_w}, {a['top'] + page_h})"
                )
            elif args.get("ref"):
                where = f"{a['width']}×{a['height']} — the element, from ({a['left']}, {a['top']}) on the page"
            elif a["width"] != page_w:
                where = (
                    f"{a['width']}×{a['height']}, scaled from {page_w}×{page_h} — "
                    f"click in the page's coordinates: multiply this picture's by {page_w / a['width']:.3g}"
                )
            else:
                where = f"{a['width']}×{a['height']} — coordinates on this picture are the ones to click"
            where += f"\nimageId: {image_id}"

            inline = True if args.get("inline") is None else bool(args.get("inline"))
            if args.get("save_to_disk") or not inline:
                saved_path = _save_jpeg(a["jpeg"], image_id)
                where += f"\nsaved: {saved_path}"
            if not inline:
                return [text(where)]
            return [{"type": "image", "data": a["jpeg"], "mimeType": "image/jpeg"}, text(where)]

        if action == "left_click_drag":
            a = cli.drag(
                tab_id=args.get("tabId"),
                ref=args.get("ref"),
                coordinate=args.get("coordinate"),
                to_ref=args.get("to_ref"),
                to_coordinate=args.get("to_coordinate"),
                settle=settle,
            )
            start = spot(args, a)
            end = list(_parse_xy(args["to_coordinate"], "to_coordinate")) if args.get("to_coordinate") is not None else None
            frame(args, "drag", drag=(start + end) if start and end else None)
            return [text(said("a.drag", a))]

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
                coordinate=args.get("coordinate"),
                button=button,
                modifiers=args.get("modifiers"),
                settle=settle,
            )
            frame(args, action.replace("_", " "), click=spot(args, a))
            return [text(said("a.click", a))]

        if action == "hover":
            a = cli.hover(tab_id=args.get("tabId"), ref=args.get("ref"), coordinate=args.get("coordinate"))
            frame(args, "hover", click=spot(args, a))
            return [text(said("a.hover", a))]

        if action == "type":
            txt = str(args.get("text", ""))
            a = cli.type(
                txt,
                tab_id=args.get("tabId"),
                ref=args.get("ref"),
                coordinate=args.get("coordinate"),
                keys=bool(args.get("keys")),
                settle=settle,
            )
            frame(args, "type “" + txt[:40] + "”")
            return [text(said("a.type", a))]

        if action == "key":
            chords = str(args.get("text", ""))
            repeat = int(args["repeat"]) if args.get("repeat") is not None else None
            a = cli.key(chords, tab_id=args.get("tabId"), repeat=repeat, settle=settle)
            frame(args, "key " + chords)
            return [text(said("a.key", a))]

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
                    coordinate=args.get("coordinate"),
                )
                label = "scroll " + str(direction)
            else:
                a = cli.scroll(tab_id=args.get("tabId"), ref=args.get("ref"), coordinate=args.get("coordinate"))
                label = "scroll to " + str(args.get("ref", ""))
            frame(args, label)
            return [text(said("a.scroll", a))]

        if action == "wait":
            raw_dur = 1.0 if args.get("duration") is None else args["duration"]
            dur = _finite_number(raw_dur, "duration", minimum=0.0)
            time.sleep(min(30.0, dur))
            return [text("waited")]

        raise Refused(f"unknown action {action}")

    raise Refused(f"unknown tool {name}")


# MARK: - MCP over stdio (Concurrent + JSON-RPC 2.0 Batching)

def send(message: Any) -> None:
    line = json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n"
    with _stdout_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def handle_request(message: Any) -> Optional[Dict[str, Any]]:
    """Process one JSON-RPC 2.0 request dict. Returns None for notifications."""
    if not isinstance(message, dict):
        return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}}
    method = message.get("method")
    mid = message.get("id")
    if not isinstance(method, str) or not method:
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32600, "message": "Invalid Request"}}
    if mid is None:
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
            try:
                result = {"content": call(params.get("name"), params.get("arguments") or {})}
            except Refused as e:
                result = {"content": [text(f"Error: {e}")], "isError": True}
            except (socket.timeout, OSError) as e:
                result = {"content": [text(f"Error: Search didn't answer ({e})")], "isError": True}
        elif method == "ping":
            result = {}
        else:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"no method {method}"}}
        return {"jsonrpc": "2.0", "id": mid, "result": result}
    except Exception as e:  # never die on one bad call
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": str(e)}}


def _is_async_request(message: Any) -> bool:
    return isinstance(message, dict) and message.get("method") == "tools/call" and message.get("id") is not None


def _dispatch_single(pool: ThreadPoolExecutor, message: Dict[str, Any]) -> None:
    if _is_async_request(message):
        def _worker(msg: Dict[str, Any]) -> None:
            resp = handle_request(msg)
            if resp is not None:
                send(resp)
        pool.submit(_worker, message)
        return
    resp = handle_request(message)
    if resp is not None:
        send(resp)


def _dispatch_batch(pool: ThreadPoolExecutor, messages: List[Any]) -> None:
    if not messages:
        send({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}})
        return

    # Filter out notifications upfront while preserving positions of all response-producing entries.
    work: List[Any] = []
    for item in messages:
        if isinstance(item, dict) and isinstance(item.get("method"), str) and item.get("method") and item.get("id") is None:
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

    def _batch_worker(idx: int, item: Any) -> None:
        _finish(idx, handle_request(item))

    for idx, item in enumerate(work):
        if _is_async_request(item):
            pool.submit(_batch_worker, idx, item)
        else:
            _finish(idx, handle_request(item))


def main() -> None:
    # UTF-8 both ways, whatever the locale the host starts this in.
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    with ThreadPoolExecutor(max_workers=MAX_WORKERS) as pool:
        try:
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                try:
                    message = json.loads(line)
                except json.JSONDecodeError:
                    send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}})
                    continue
                if isinstance(message, list):
                    _dispatch_batch(pool, message)
                elif isinstance(message, dict):
                    _dispatch_single(pool, message)
                else:
                    send({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}})
        except (KeyboardInterrupt, BrokenPipeError):
            pass


if __name__ == "__main__":
    main()
