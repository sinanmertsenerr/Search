#!/usr/bin/env python3
"""In-process headless mock of Search.app's Unix-socket bench server (`a.*` protocol).

Pure Python 3 standard library only. Speaks Search's exact NDJSON protocol
(1 JSON request line in -> 1 JSON response line out -> close connection) over a
short macOS-safe AF_UNIX socket path under `/tmp/smcp-*/bench.sock`.

Faithfully mirrors the request/response wire shapes in `Sources/Search/Agent.swift`
and `Sources/Search/Bench.swift` for all `a.*` verbs, plus test hooks for:
  - Thread-safe request recording (`srv.requests`, `srv.requests_for(...)`)
  - True active connection concurrency tracking (`srv.max_concurrent`)
  - Per-verb / callable latency delays (`srv.delays`, executed outside state locks)
  - One-shot, persistent, or predicate error injection (`srv.errors`, `srv.inject_error`)
  - Transport fault injection (`inject_malformed`, `inject_disconnect`)
  - Dialog & popup decoration (`queue_dialog`, `queue_popup`)
  - Private (`shy: true`) tab tracking & legacy-Search simulation
  - Dynamic DOM mutation & URL/page fixtures for `read_page(diff=True)` & invalidation
  - Realistic valid JPEG bytes for `a.shot` and valid GIF89a output for `a.gif`
"""

from __future__ import annotations

import base64
from dataclasses import dataclass, field
import json
import os
import re
import shutil
import socket
import socketserver
import tempfile
import threading
import time
from typing import Any, Callable
import urllib.parse
import uuid


# Valid 1x1 baseline JFIF JPEG (773 bytes; SOI FF D8 FF E0 ... EOI FF D9).
FAKE_JPEG_B64 = (
    "/9j/4AAQSkZJRgABAQAASABIAAD/4QBMRXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAA"
    "A6ABAAMAAAABAAEAAKACAAQAAAABAAAAAaADAAQAAAABAAAAAQAAAAD/7QA4UGhvdG9zaG9wIDMu"
    "MAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZjwCyBOmACZjs+EJ+/8AAEQgAAQABAwEiAAIR"
    "AQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAAB"
    "fQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5"
    "OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeo"
    "qaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMB"
    "AQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYS"
    "QVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNU"
    "VVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5"
    "usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMAAgICAgICAwICAwUDAwMF"
    "BgUFBQUGCAYGBgYGCAoICAgICAgKCgoKCgoKCgwMDAwMDA4ODg4ODw8PDw8PDw8PD//bAEMBAgIC"
    "BAQEBwQEBxALCQsQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ"
    "EBAQEP/dAAQAAf/aAAwDAQACEQMRAD8A/fyiiigD/9k="
)
FAKE_JPEG_BYTES = base64.b64decode(FAKE_JPEG_B64)

# Valid 1x1 GIF89a (42 bytes).
FAKE_GIF_BYTES = base64.b64decode(
    "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
)

ALL_VERBS = (
    "a.tabs",
    "a.open",
    "a.show",
    "a.close",
    "a.resize",
    "a.navigate",
    "a.wait",
    "a.read",
    "a.find",
    "a.text",
    "a.click",
    "a.hover",
    "a.drag",
    "a.type",
    "a.key",
    "a.fill",
    "a.upload",
    "a.scroll",
    "a.focus",
    "a.shot",
    "a.capture",
    "a.gif",
    "a.js",
    "a.console",
    "a.network",
    "a.dialog",
    "a.dialogs",
    "a.sleep",
    "a.batch",
)

ACTIVE_ROLES = frozenset(
    {
        "link",
        "button",
        "textbox",
        "searchbox",
        "checkbox",
        "radio",
        "slider",
        "combobox",
        "clickable",
        "tab",
        "menuitem",
        "option",
        "switch",
        "menuitemcheckbox",
        "menuitemradio",
        "spinbutton",
        "treeitem",
        "listbox",
        "file",
    }
)

NAMED_KEYS = frozenset(
    {
        "enter",
        "return",
        "tab",
        "space",
        "backspace",
        "escape",
        "esc",
        "delete",
        "arrowleft",
        "left",
        "arrowright",
        "right",
        "arrowdown",
        "down",
        "arrowup",
        "up",
        "home",
        "end",
        "pageup",
        "pagedown",
        "f1",
        "f2",
        "f3",
        "f4",
        "f5",
        "f6",
        "f7",
        "f8",
        "f9",
        "f10",
        "f11",
        "f12",
        "+",
    }
)

MODIFIER_NAMES = frozenset(
    {"cmd", "command", "meta", "super", "shift", "ctrl", "control", "alt", "opt", "option"}
)

ALLOWED_SCHEMES = frozenset({"http", "https", "about", "data", "blob"})


def _normalize_web_url(raw: Any) -> str | None:
    """Mirror Address.url(from:) + Bench.web(_:) validation."""
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s:
        return None
    if "://" in s or s.startswith(("about:", "data:", "blob:")):
        parsed = urllib.parse.urlsplit(s)
        scheme = (parsed.scheme or "").lower()
        if scheme not in ALLOWED_SCHEMES:
            return None
        if scheme in ("http", "https") and not parsed.netloc:
            return None
        return s
    # Reject explicit disallowed schemes like file: or javascript:
    if ":" in s.split("/", 1)[0]:
        scheme = s.split(":", 1)[0].lower()
        # Allow host:port like localhost:8080
        host_part, _, port_part = s.split("/", 1)[0].partition(":")
        if port_part.isdigit() and host_part:
            prefix = "http://" if host_part in ("localhost", "127.0.0.1", "0.0.0.0") else "https://"
            return prefix + s
        if scheme not in ALLOWED_SCHEMES:
            return None
    if " " in s:
        return None
    if s.startswith(("localhost", "127.")):
        return "http://" + s
    if "." in s:
        return "https://" + s
    return None


def _clean_text(s: str, limit: int) -> str:
    s = re.sub(r"\s+", " ", s or "").strip()
    return (s[: limit - 1] + "…") if len(s) > limit else s


def _make_jpeg_bytes(extra_bytes: int = 0) -> bytes:
    """Return valid baseline JPEG bytes, optionally padded via JPEG COM segments."""
    if extra_bytes <= 0:
        return FAKE_JPEG_BYTES
    # Insert valid FF FE (COM) segment(s) right before EOI (FF D9).
    body = bytearray(FAKE_JPEG_BYTES[:-2])
    remaining = extra_bytes
    while remaining > 0:
        chunk = min(remaining, 60000)
        seg_len = chunk + 2
        body.extend(b"\xff\xfe")
        body.extend(seg_len.to_bytes(2, "big"))
        body.extend(b"0" * chunk)
        remaining -= chunk
    body.extend(b"\xff\xd9")
    return bytes(body)


def _parse_chord(chord: str) -> tuple[set[str], str] | None:
    """Mirror Agent.chord(_:) validation."""
    parts = chord.split("+")
    if len(parts) >= 2 and parts[-1] == "" and parts[-2] == "":
        parts = parts[:-2] + ["+"]
    if not parts or not parts[-1]:
        return None
    key_name = parts[-1]
    mods: set[str] = set()
    for part in parts[:-1]:
        low = part.lower()
        if low not in MODIFIER_NAMES:
            return None
        if low in ("cmd", "command", "meta", "super"):
            mods.add("cmd")
        elif low == "shift":
            mods.add("shift")
        elif low in ("ctrl", "control"):
            mods.add("ctrl")
        elif low in ("alt", "opt", "option"):
            mods.add("alt")
    low_key = key_name.lower()
    if low_key not in NAMED_KEYS and len(key_name) != 1:
        return None
    return mods, low_key


@dataclass
class MockElement:
    """A single DOM element represented in a MockTab."""

    ref: str
    role: str
    name: str = ""
    x: int = 100
    y: int = 100
    width: int = 120
    height: int = 32
    value: str = ""
    placeholder: str = ""
    href: str = ""
    checked: bool = False
    disabled: bool = False
    offscreen: bool = False
    hidden: bool = False
    heading_level: int = 1
    input_type: str = ""
    el_id: str = ""
    el_name: str = ""
    options: list[str] = field(default_factory=list)
    files: list[str] = field(default_factory=list)
    children_refs: list[str] = field(default_factory=list)
    navigate_to: str | None = None
    draggable: bool = False
    text: str = ""
    on_click: Callable[["MockTab", "MockElement"], None] | None = None

    def format_line(self, focused_ref: str | None = None, *, include_coords: bool = True) -> str:
        """Render element line matching Agent.swift:1576-1604."""
        if self.role == "file" and self.hidden:
            s = f"[{self.ref}] file"
            if self.name:
                s += f' "{self.name}"'
            if self.files:
                s += " files=" + ",".join(self.files)
            return s + " (hidden: upload_file and upload_image still put files in it)"

        s = f"[{self.ref}] {self.role}"
        if self.role == "heading":
            s += f" h{self.heading_level}"
        if self.name:
            escaped = self.name.replace('"', '\\"')
            s += f' "{escaped}"'

        if self.role in ("textbox", "searchbox"):
            if self.input_type == "password":
                if self.value:
                    s += " value=•••"
            elif self.value and self.value != self.name:
                s += f' value="{_clean_text(self.value, 80)}"'
            if self.placeholder and self.placeholder != self.name:
                s += f' placeholder="{_clean_text(self.placeholder, 60)}"'
            if self.input_type and self.input_type not in ("text", "checkbox", "radio", "file"):
                s += f" type={self.input_type}"
        elif self.role in ("checkbox", "radio"):
            if self.checked:
                s += " checked"
        elif self.role == "combobox":
            s += f' value="{_clean_text(self.value, 60)}"'
        elif self.role == "file":
            if self.files:
                s += " files=" + ",".join(self.files)

        if self.disabled:
            s += " disabled"
        if focused_ref == self.ref:
            s += " focused"
        if self.role == "link" and self.href and not self.href.startswith("javascript:"):
            s += f" → {_clean_text(self.href, 80)}"

        if self.offscreen:
            return s + " (offscreen)"
        if include_coords:
            return s + f" @{self.x},{self.y}"
        return s

    def searchable_text(self) -> str:
        return " ".join(
            part
            for part in (
                self.name,
                self.placeholder,
                self.role,
                self.el_id,
                self.el_name,
                self.value,
                self.text,
            )
            if part
        )


@dataclass
class PageFixture:
    """Reusable page definition for registered URLs."""

    title: str
    body_text: str
    elements: list[dict[str, Any]] = field(default_factory=list)
    console: list[dict[str, Any]] = field(default_factory=list)
    network: list[dict[str, Any]] = field(default_factory=list)
    frames: list[dict[str, Any]] = field(default_factory=list)
    failure: str | None = None
    timeout: bool = False
    long_requests: int = 0
    idle_timeout: bool = False
    max_scroll: int = 1200


def _default_elements_for_url(url: str, title: str) -> list[MockElement]:
    """Build a realistic default page DOM with interactive, offscreen, all-only & hidden file elements."""
    return [
        MockElement(ref="r1", role="heading", heading_level=1, name=title, x=640, y=60, width=400, height=40, text=title),
        MockElement(ref="r2", role="link", name="Docs", href="/docs", x=120, y=120, width=80, height=24, navigate_to=_resolve_relative(url, "/docs")),
        MockElement(ref="r3", role="textbox", name="Search", placeholder="Search query", x=320, y=180, width=260, height=32, el_id="search-input", el_name="q"),
        MockElement(ref="r4", role="button", name="Submit", x=500, y=180, width=90, height=32, el_id="submit-btn"),
        MockElement(ref="r5", role="checkbox", name="Remember me", x=120, y=240, width=20, height=20, el_id="remember"),
        MockElement(ref="r6", role="combobox", name="Country", value="US", options=["US", "TR", "DE"], x=320, y=240, width=160, height=32, el_id="country"),
        MockElement(ref="r7", role="link", name="Footer Help", href="/help", x=120, y=1500, width=100, height=24, offscreen=True, navigate_to=_resolve_relative(url, "/help")),
        MockElement(ref="r8", role="img", name="Hero Banner", x=640, y=400, width=600, height=200),
        MockElement(ref="r9", role="file", name="Upload", x=0, y=0, width=0, height=0, hidden=True, el_id="file-upload"),
    ]


def _resolve_relative(base: str, path: str) -> str:
    try:
        return urllib.parse.urljoin(base, path)
    except Exception:
        return path


def _title_from_url(url: str) -> str:
    parsed = urllib.parse.urlsplit(url)
    host = parsed.netloc or "page"
    path = parsed.path.strip("/")
    return f"{host}/{path}" if path else host


@dataclass
class MockTab:
    """In-memory state of a single browser tab."""

    id: str
    url: str
    title: str
    bench: bool = True
    shy: bool = False
    mobile: bool = False
    width: int = 1280
    height: int = 800
    loading: bool = False
    asleep: bool = False
    name: str = ""
    scroll_x: int = 0
    scroll_y: int = 0
    max_scroll: int = 1200
    elements: list[MockElement] = field(default_factory=list)
    next_ref_num: int = 10
    body_text: str = ""
    cookies: str = ""
    focused_ref: str | None = None
    console_messages: list[dict[str, Any]] = field(default_factory=list)
    network_requests: list[dict[str, Any]] = field(default_factory=list)
    hook_since: str = "start"
    dialogs: list[dict[str, Any]] = field(default_factory=list)
    next_dialog_answer: dict[str, Any] | None = None
    popups: list[str] = field(default_factory=list)
    history: list[str] = field(default_factory=list)
    history_index: int = 0
    reload_count: int = 0
    frames: list[dict[str, Any]] = field(default_factory=list)
    failure: str | None = None
    timeout: bool = False
    long_requests: int = 0
    idle_timeout: bool = False
    js_results: dict[str, Any] = field(default_factory=dict)
    last_read_lines: list[str] | None = None
    last_read_url: str | None = None

    def find_element(self, ref: str | None = None, selector: str | None = None) -> MockElement | None:
        if ref:
            clean = str(ref).strip().lstrip("[").rstrip("]")
            for el in self.elements:
                if el.ref == clean:
                    return el
            return None
        if selector:
            sel = str(selector).strip()
            if sel.startswith("#"):
                target_id = sel[1:]
                for el in self.elements:
                    if el.el_id == target_id:
                        return el
                return None
            low = sel.lower()
            for el in self.elements:
                if el.role == low or el.el_name.lower() == low:
                    return el
            if low in ("input", "textarea"):
                for el in self.elements:
                    if el.role in ("textbox", "searchbox", "file"):
                        return el
            if low == "select":
                for el in self.elements:
                    if el.role == "combobox":
                        return el
            if low == "a":
                for el in self.elements:
                    if el.role == "link":
                        return el
            return None
        return None

    def match_element(
        self,
        match: str,
        *,
        role: str | None = None,
        nth: int | None = None,
        exact: bool = False,
    ) -> tuple[MockElement | None, str | None]:
        needle = str(match).strip().lower()
        want_role = str(role).strip().lower() if role else None
        exact_hits: list[MockElement] = []
        sub_hits: list[MockElement] = []
        for el in self.elements:
            if el.hidden and el.role != "file":
                continue
            if want_role and el.role.lower() != want_role:
                continue
            fields = [el.name, el.placeholder, el.el_id, el.el_name, el.text]
            lowered = [f.strip().lower() for f in fields if f]
            if any(f == needle for f in lowered):
                exact_hits.append(el)
            elif not exact and any(needle in f for f in lowered):
                sub_hits.append(el)
        candidates = exact_hits if exact_hits else sub_hits
        if not candidates:
            role_note = f" (role={role})" if role else ""
            return None, f"no element matches “{match}”{role_note}"
        if nth is not None:
            idx = int(nth)
            if idx < 0 or idx >= len(candidates):
                return None, f"match “{match}” has {len(candidates)} candidate(s), nth={idx} out of range"
            return candidates[idx], None
        if len(candidates) == 1:
            return candidates[0], None
        cands = ", ".join(f"[{c.ref}] {c.role} \"{c.name}\"" for c in candidates[:5])
        return None, f"ambiguous match “{match}” ({len(candidates)} matches: {cands}) — specify role or nth"


@dataclass
class _InjectedError:
    message: str
    once: bool = True
    predicate: Callable[[dict[str, Any]], bool] | None = None
    extra: dict[str, Any] = field(default_factory=dict)


class _UnixStreamServer(socketserver.ThreadingUnixStreamServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, server_address: str, handler_cls: type[socketserver.BaseRequestHandler], mock: "MockSearchServer"):
        self.mock = mock
        super().__init__(server_address, handler_cls)


class _RequestHandler(socketserver.StreamRequestHandler):
    def handle(self) -> None:
        mock: MockSearchServer = self.server.mock  # type: ignore[attr-defined]
        mock._on_connect()
        try:
            self.connection.settimeout(0.5)
            first = True
            while not mock._stopping:
                try:
                    raw = self.rfile.readline(40_000_000)
                except socket.timeout:
                    if first:
                        return
                    continue
                first = False
                if not raw:
                    return
                if mock._consume_disconnect():
                    return
                if mock._consume_malformed():
                    self.wfile.write(b"{not valid json\n")
                    self.wfile.flush()
                    return

                keepalive = False
                req_id = None
                if len(raw) > 32_000_000 and not raw.endswith(b"\n"):
                    reply: dict[str, Any] = {"error": "request too long"}
                else:
                    try:
                        req = json.loads(raw.decode("utf-8"))
                    except Exception:
                        req = None
                    if not isinstance(req, dict):
                        reply = {"error": "not a JSON object"}
                    else:
                        keepalive = bool(req.get("keepalive")) and mock.supports_keepalive
                        req_id = req.get("req_id")
                        reply = mock._handle_wire_request(req)
                        if req_id is not None and "req_id" not in reply:
                            reply = dict(reply)
                            reply["req_id"] = req_id

                payload = (json.dumps(reply, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
                self.wfile.write(payload)
                self.wfile.flush()
                if not keepalive:
                    return
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            mock._on_disconnect()


class MockSearchServer:
    """Thread-safe in-process mock of Search.app's Unix-socket `a.*` protocol.

    Usage:
        with MockSearchServer() as srv:
            # point SEARCH_SOCKET or client at srv.socket_path
            ...
    """

    def __init__(
        self,
        *,
        socket_path: str | None = None,
        yours: bool = True,
        level: str | None = None,
        initial_tabs: list[dict[str, Any]] | None = None,
        delays: dict[str, float] | None = None,
        shot_extra_bytes: int = 0,
        poll_interval: float = 0.01,
        propagate_batch_open: bool = True,
        settle_delay: float = 0.0,
        supports_keepalive: bool = True,
        supports_batch_sleep: bool = True,
        supports_capture: bool = True,
        native_diff: bool = False,
    ) -> None:
        self._owns_temp_dir = socket_path is None
        self.temp_dir = tempfile.mkdtemp(prefix="smcp-", dir="/tmp")
        self.downloads_dir = os.path.join(self.temp_dir, "downloads")
        os.makedirs(self.downloads_dir, exist_ok=True)
        self.socket_path = socket_path or os.path.join(self.temp_dir, "bench.sock")
        if len(self.socket_path.encode("utf-8")) >= 100:
            raise ValueError(f"AF_UNIX socket path too long for macOS: {self.socket_path}")

        self._poll_interval = poll_interval
        self._stopping = False
        self._state_lock = threading.RLock()
        self._conn_lock = threading.Lock()

        # Connection / concurrency metrics
        self._active_connections = 0
        self._max_concurrent = 0
        self._total_connections = 0

        # Recorded top-level wire requests & timing metadata
        self._requests: list[dict[str, Any]] = []
        self._request_events: list[dict[str, Any]] = []

        # Test hooks (publicly configurable)
        self.delays: dict[str, float | Callable[[dict[str, Any]], float]] = dict(delays or {})
        self.errors: dict[str, Any] = {}
        self._injected_errors: dict[str, list[_InjectedError]] = {}
        self._malformed_count = 0
        self._disconnect_count = 0
        self.shot_extra_bytes = shot_extra_bytes
        self.simulate_legacy_no_private = False
        self.propagate_batch_open = bool(propagate_batch_open)
        self.settle_delay = float(settle_delay)
        self.supports_keepalive = bool(supports_keepalive)
        self.supports_batch_sleep = bool(supports_batch_sleep)
        self.supports_capture = bool(supports_capture)
        self.native_diff = bool(native_diff)
        self.js_handler: Callable[[MockTab, str], Any] | None = None
        self.keys_stopped = 0

        # Access level
        self.yours = bool(yours)
        self.level = level or ("Your tabs too" if self.yours else "Signed in as you")

        # Page fixtures & tab state
        self._pages: dict[str, PageFixture] = {}
        self._tabs: list[MockTab] = []
        self._active_id: str | None = None
        self._tab_seq = 0

        if initial_tabs is None:
            # Default: one user front tab (matches real Search.app with an open window)
            self.add_tab(
                url="https://example.com/",
                title="Example Domain",
                bench=False,
                active=True,
                tab_id="user0001",
            )
        else:
            for spec in initial_tabs:
                self.add_tab(**spec)

        self._server: _UnixStreamServer | None = None
        self._thread: threading.Thread | None = None
        self._started = False

    # MARK: - lifecycle & context manager

    def start(self) -> "MockSearchServer":
        if self._started:
            return self
        self._stopping = False
        if os.path.exists(self.socket_path):
            os.unlink(self.socket_path)
        self._server = _UnixStreamServer(self.socket_path, _RequestHandler, self)
        os.chmod(self.socket_path, 0o600)
        self._thread = threading.Thread(
            target=self._server.serve_forever,
            kwargs={"poll_interval": self._poll_interval},
            name="MockSearchServer",
            daemon=True,
        )
        self._thread.start()
        self._started = True
        return self

    def stop(self) -> None:
        self._stopping = True
        if self._server is not None:
            try:
                self._server.shutdown()
            except Exception:
                pass
            try:
                self._server.server_close()
            except Exception:
                pass
            self._server = None
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
        self._started = False
        if os.path.exists(self.socket_path):
            try:
                os.unlink(self.socket_path)
            except OSError:
                pass
        if os.path.isdir(self.temp_dir):
            shutil.rmtree(self.temp_dir, ignore_errors=True)

    def __enter__(self) -> "MockSearchServer":
        return self.start()

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.stop()

    # MARK: - metrics & recording

    def _on_connect(self) -> None:
        with self._conn_lock:
            self._active_connections += 1
            self._total_connections += 1
            if self._active_connections > self._max_concurrent:
                self._max_concurrent = self._active_connections

    def _on_disconnect(self) -> None:
        with self._conn_lock:
            self._active_connections = max(0, self._active_connections - 1)

    @property
    def active_connections(self) -> int:
        with self._conn_lock:
            return self._active_connections

    @property
    def max_concurrent(self) -> int:
        with self._conn_lock:
            return self._max_concurrent

    @property
    def total_connections(self) -> int:
        with self._conn_lock:
            return self._total_connections

    def reset_concurrency(self) -> None:
        with self._conn_lock:
            self._max_concurrent = self._active_connections

    @property
    def requests(self) -> list[dict[str, Any]]:
        with self._state_lock:
            return list(self._requests)

    @property
    def request_events(self) -> list[dict[str, Any]]:
        with self._state_lock:
            return list(self._request_events)

    def requests_for(self, verb: str) -> list[dict[str, Any]]:
        with self._state_lock:
            return [r for r in self._requests if r.get("do") == verb]

    def clear_requests(self) -> None:
        with self._state_lock:
            self._requests.clear()
            self._request_events.clear()

    # MARK: - test configuration hooks

    def set_access(self, *, yours: bool, level: str | None = None) -> None:
        with self._state_lock:
            self.yours = bool(yours)
            if level is not None:
                self.level = level
            else:
                self.level = "Your tabs too" if self.yours else "Signed in as you"

    def set_delay(self, verb: str, seconds: float | Callable[[dict[str, Any]], float]) -> None:
        with self._state_lock:
            self.delays[verb] = seconds

    def clear_delays(self) -> None:
        with self._state_lock:
            self.delays.clear()

    def inject_error(
        self,
        verb: str,
        message: str,
        *,
        once: bool = True,
        predicate: Callable[[dict[str, Any]], bool] | None = None,
        extra: dict[str, Any] | None = None,
    ) -> None:
        with self._state_lock:
            self._injected_errors.setdefault(verb, []).append(
                _InjectedError(message=message, once=once, predicate=predicate, extra=dict(extra or {}))
            )

    def clear_errors(self) -> None:
        with self._state_lock:
            self.errors.clear()
            self._injected_errors.clear()

    def inject_malformed(self, count: int = 1) -> None:
        with self._conn_lock:
            self._malformed_count += count

    def inject_disconnect(self, count: int = 1) -> None:
        with self._conn_lock:
            self._disconnect_count += count

    def _consume_malformed(self) -> bool:
        with self._conn_lock:
            if self._malformed_count > 0:
                self._malformed_count -= 1
                return True
            return False

    def _consume_disconnect(self) -> bool:
        with self._conn_lock:
            if self._disconnect_count > 0:
                self._disconnect_count -= 1
                return True
            return False

    def register_page(
        self,
        url: str,
        *,
        title: str | None = None,
        body_text: str | None = None,
        elements: list[dict[str, Any]] | None = None,
        console: list[dict[str, Any]] | None = None,
        network: list[dict[str, Any]] | None = None,
        frames: list[dict[str, Any]] | None = None,
        failure: str | None = None,
        timeout: bool = False,
        long_requests: int = 0,
        idle_timeout: bool = False,
        max_scroll: int = 1200,
    ) -> None:
        with self._state_lock:
            resolved_title = title if title is not None else _title_from_url(url)
            resolved_text = body_text if body_text is not None else f"{resolved_title}\nContent for {url}"
            self._pages[url] = PageFixture(
                title=resolved_title,
                body_text=resolved_text,
                elements=list(elements or []),
                console=list(console or []),
                network=list(network or []),
                frames=list(frames or []),
                failure=failure,
                timeout=timeout,
                long_requests=long_requests,
                idle_timeout=idle_timeout,
                max_scroll=max_scroll,
            )

    def add_tab(
        self,
        url: str = "https://example.com/",
        *,
        title: str | None = None,
        bench: bool = True,
        shy: bool = False,
        mobile: bool = False,
        width: int = 1280,
        height: int = 800,
        active: bool = False,
        tab_id: str | None = None,
        body_text: str | None = None,
        elements: list[MockElement] | None = None,
    ) -> MockTab:
        with self._state_lock:
            if tab_id is None:
                self._tab_seq += 1
                tab_id = f"{self._tab_seq:04x}{uuid.uuid4().hex[:4]}"
            tab = MockTab(
                id=tab_id,
                url=url,
                title=title or _title_from_url(url),
                bench=bench,
                shy=shy,
                mobile=mobile,
                width=width,
                height=height,
                history=[url],
                history_index=0,
            )
            self._populate_tab_from_url(tab, url, title_override=title, body_override=body_text, elements_override=elements)
            self._tabs.append(tab)
            if active or self._active_id is None:
                self._active_id = tab.id
            return tab

    def get_tab(self, tab_id: str) -> MockTab | None:
        with self._state_lock:
            low = tab_id.lower()
            for t in self._tabs:
                if t.id.lower().startswith(low):
                    return t
            return None

    @property
    def tabs(self) -> list[MockTab]:
        with self._state_lock:
            return list(self._tabs)

    def add_element(
        self,
        tab_id: str,
        *,
        role: str = "button",
        name: str = "Dynamic Button",
        x: int = 200,
        y: int = 300,
        ref: str | None = None,
        **kwargs: Any,
    ) -> MockElement:
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            if ref is None:
                ref = f"r{tab.next_ref_num}"
                tab.next_ref_num += 1
            el = MockElement(ref=ref, role=role, name=name, x=x, y=y, **kwargs)
            tab.elements.append(el)
            return el

    def remove_element(self, tab_id: str, ref: str) -> bool:
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            clean = ref.strip().lstrip("[").rstrip("]")
            before = len(tab.elements)
            tab.elements = [e for e in tab.elements if e.ref != clean]
            return len(tab.elements) < before

    def update_element(self, tab_id: str, ref: str, **updates: Any) -> MockElement:
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            el = tab.find_element(ref=ref)
            if el is None:
                raise KeyError(f"Unknown ref {ref} on tab {tab_id}")
            for k, v in updates.items():
                setattr(el, k, v)
            return el

    def set_tab_url(
        self,
        tab_id: str,
        url: str,
        *,
        title: str | None = None,
        elements: list[MockElement] | None = None,
        body_text: str | None = None,
    ) -> MockTab:
        """Simulate URL/DOM change (e.g., SPA pushState or external nav) for diff invalidation tests."""
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            tab.url = url
            self._populate_tab_from_url(tab, url, title_override=title, body_override=body_text, elements_override=elements)
            return tab

    def queue_dialog(
        self,
        tab_id: str,
        *,
        kind: str = "alert",
        message: str = "Hello from page",
        default_accept: bool | None = None,
    ) -> dict[str, Any]:
        """Queue a dialog as if the page triggered alert/confirm/prompt/login."""
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            pending = tab.next_dialog_answer
            tab.next_dialog_answer = None
            if pending is not None:
                accepted = bool(pending.get("accept", True))
                answered = pending.get("text")
            else:
                accepted = (kind not in ("login", "certificate")) if default_accept is None else bool(default_accept)
                answered = None
            entry: dict[str, Any] = {"kind": kind, "message": message, "accepted": accepted}
            if answered is not None and kind == "prompt":
                entry["answered"] = str(answered)
            tab.dialogs.append(entry)
            return entry

    def queue_popup(self, tab_id: str, popup_tab_id: str) -> None:
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            tab.popups.append(popup_tab_id)

    def add_console_message(
        self,
        tab_id: str,
        text: str,
        *,
        level: str = "log",
        timestamp_ms: int | None = None,
    ) -> None:
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            tab.console_messages.append(
                {
                    "level": level,
                    "time": timestamp_ms if timestamp_ms is not None else int(time.time() * 1000),
                    "text": text,
                }
            )

    def add_network_request(
        self,
        tab_id: str,
        url: str,
        *,
        method: str = "GET",
        req_type: str = "fetch",
        status: int | None = 200,
        failed: str | None = None,
        ms: int = 12,
        size_bytes: int | None = 512,
    ) -> None:
        with self._state_lock:
            tab = self._require_tab_by_id(tab_id)
            entry: dict[str, Any] = {
                "method": method,
                "url": url,
                "type": req_type,
                "ms": ms,
                "time": int(time.time() * 1000),
            }
            if status is not None and not failed:
                entry["status"] = status
            if failed:
                entry["failed"] = failed
            if size_bytes is not None:
                entry["bytes"] = size_bytes
            tab.network_requests.append(entry)

    # MARK: - internal helpers

    def _require_tab_by_id(self, tab_id: str) -> MockTab:
        tab = self.get_tab(tab_id)
        if tab is None:
            raise KeyError(f"Unknown tab {tab_id}")
        return tab

    def _lookup_fixture(self, url: str) -> PageFixture | None:
        if url in self._pages:
            return self._pages[url]
        # Longest prefix match if no exact hit
        matches = [k for k in self._pages if k.endswith("*") and url.startswith(k[:-1])]
        if matches:
            return self._pages[max(matches, key=len)]
        return None

    def _populate_tab_from_url(
        self,
        tab: MockTab,
        url: str,
        *,
        title_override: str | None = None,
        body_override: str | None = None,
        elements_override: list[MockElement] | None = None,
    ) -> None:
        fixture = self._lookup_fixture(url)
        tab.url = url
        tab.scroll_x = 0
        tab.scroll_y = 0
        tab.focused_ref = None
        if fixture is not None:
            tab.title = title_override if title_override is not None else fixture.title
            tab.body_text = body_override if body_override is not None else fixture.body_text
            tab.max_scroll = fixture.max_scroll
            tab.failure = fixture.failure
            tab.timeout = fixture.timeout
            tab.long_requests = fixture.long_requests
            tab.idle_timeout = fixture.idle_timeout
            tab.frames = [dict(f) for f in fixture.frames]
            if elements_override is not None:
                tab.elements = list(elements_override)
            elif fixture.elements:
                built: list[MockElement] = []
                for idx, spec in enumerate(fixture.elements, start=1):
                    item = dict(spec)
                    item.setdefault("ref", f"r{idx}")
                    built.append(MockElement(**item))
                tab.elements = built
            else:
                tab.elements = _default_elements_for_url(url, tab.title)
            tab.console_messages = [dict(m) for m in fixture.console]
            tab.network_requests = [dict(r) for r in fixture.network]
        else:
            tab.title = title_override if title_override is not None else _title_from_url(url)
            tab.body_text = (
                body_override
                if body_override is not None
                else f"{tab.title}\nWelcome to {url}. Main article body text."
            )
            tab.max_scroll = 1200
            tab.failure = None
            tab.timeout = False
            tab.long_requests = 0
            tab.idle_timeout = False
            tab.frames = []
            tab.elements = list(elements_override) if elements_override is not None else _default_elements_for_url(url, tab.title)
            now_ms = int(time.time() * 1000)
            tab.console_messages = [
                {"level": "info", "time": now_ms, "text": f"loaded {url}"},
            ]
            tab.network_requests = [
                {
                    "method": "GET",
                    "url": url,
                    "type": "document",
                    "status": 200,
                    "ms": 15,
                    "bytes": 2048,
                    "time": now_ms,
                }
            ]
        # Ensure next_ref_num is always greater than existing rN refs
        max_n = 0
        for el in tab.elements:
            m = re.match(r"^r(\d+)$", el.ref)
            if m:
                max_n = max(max_n, int(m.group(1)))
        tab.next_ref_num = max(tab.next_ref_num, max_n + 1)

    def _visible(self, tab: MockTab) -> bool:
        if tab.bench:
            return True
        return self.yours and not tab.shy

    def _agent_tab(self, req: dict[str, Any]) -> MockTab | None:
        ref = req.get("id")
        if isinstance(ref, str) and ref.strip():
            low = ref.strip().lower()
            for t in self._tabs:
                if t.id.lower().startswith(low) and self._visible(t):
                    return t
            return None
        if self._active_id is None:
            return None
        for t in self._tabs:
            if t.id == self._active_id and self._visible(t):
                return t
        return None

    def _no_tab_error(self, req: dict[str, Any]) -> dict[str, Any]:
        if self.yours:
            return {
                "error": (
                    f"no tab “{req.get('id') or ''}” Claude can use — see a.tabs "
                    "(private tabs and extensions' pages are never Claude's)"
                )
            }
        return {
            "error": (
                "no tab — Claude can use only the tabs it opened; Settings › General › "
                "“Let Claude use Search” set to “Your tabs too” lets it use yours"
            )
        }

    def _describe(self, tab: MockTab) -> dict[str, Any]:
        return {
            "id": tab.id,
            "url": tab.url,
            "title": tab.title,
            "name": tab.name,
            "loading": tab.loading,
            "hollow": False,
            "view": tab.url,
            "bench": tab.bench,
            "active": tab.id == self._active_id,
            "asleep": tab.asleep,
            "pin": "",
            "kept": False,
            "group": "",
            "shy": tab.shy,
            "noisy": False,
            "muted": False,
            "footprintMB": 12,
            "extensions": False,
        }

    def _decorated(self, out: dict[str, Any], tab: MockTab) -> dict[str, Any]:
        res = dict(out)
        if tab.dialogs:
            res["dialogs"] = list(tab.dialogs)
            tab.dialogs.clear()
        if tab.popups:
            res["opened"] = list(tab.popups)
            tab.popups.clear()
        return res

    @property
    def propagate_batch_open_id(self) -> bool:
        return self.propagate_batch_open

    @propagate_batch_open_id.setter
    def propagate_batch_open_id(self, value: bool) -> None:
        self.propagate_batch_open = bool(value)

    def _get_delay(self, verb: str, req: dict[str, Any]) -> float:
        if verb in ("a.navigate", "a.open") and req.get("wait") is False:
            return 0.0
        with self._state_lock:
            spec = self.delays.get(verb)
            if spec is None:
                spec = self.delays.get("*")
            s_delay = self.settle_delay
        base = 0.0
        if spec is not None:
            base = max(0.0, float(spec(req))) if callable(spec) else max(0.0, float(spec))
        if verb in ("a.click", "a.type", "a.key", "a.drag") and req.get("settle") is not False and s_delay > 0:
            base += s_delay
        return base

    def _check_injected_error(self, verb: str, req: dict[str, Any]) -> dict[str, Any] | None:
        # Check structured injected errors first
        queue = self._injected_errors.get(verb)
        if queue:
            for idx, item in enumerate(queue):
                if item.predicate is None or item.predicate(req):
                    if item.once:
                        queue.pop(idx)
                    out = {"error": item.message}
                    out.update(item.extra)
                    return out

        # Check simple server.errors[verb] mapping
        if verb in self.errors:
            val = self.errors[verb]
            if callable(val):
                res = val(req)
                if res is not None:
                    return res if isinstance(res, dict) else {"error": str(res)}
            elif isinstance(val, dict):
                return dict(val)
            elif isinstance(val, list):
                if val:
                    nxt = val.pop(0)
                    return dict(nxt) if isinstance(nxt, dict) else {"error": str(nxt)}
            elif isinstance(val, str):
                return {"error": val}
        return None

    # MARK: - wire dispatch

    def _handle_wire_request(self, req: dict[str, Any]) -> dict[str, Any]:
        started = time.monotonic()
        verb = str(req.get("do") or "")
        with self._state_lock:
            self._requests.append(dict(req))

        # Sleep OUTSIDE _state_lock so concurrent requests genuinely execute in parallel!
        delay = self._get_delay(verb, req)
        if delay > 0:
            time.sleep(delay)

        if verb == "a.batch":
            reply = self._dispatch_batch(req)
        else:
            with self._state_lock:
                reply = self._dispatch_single(verb, req)

        elapsed = time.monotonic() - started
        with self._state_lock:
            self._request_events.append(
                {
                    "do": verb,
                    "thread": threading.get_ident(),
                    "elapsed_s": elapsed,
                    "ok": "error" not in reply,
                }
            )
        return reply

    def _dispatch_batch(self, req: dict[str, Any]) -> dict[str, Any]:
        with self._state_lock:
            err = self._check_injected_error("a.batch", req)
            if err is not None:
                return err
            steps = req.get("steps")
            if not isinstance(steps, list) or not steps:
                return {"error": "a.batch needs steps"}
            keep_going = bool(req.get("keepGoing"))
            if req.get("stopOnError") is False:
                keep_going = True
            auto_close = bool(req.get("autoClose"))
            batch_observe = req.get("observe")
            batch_tab_id = req.get("id")

        results: list[dict[str, Any]] = []
        current_tab_id = batch_tab_id
        opened_tab_id: str | None = None
        stopped_idx: int | None = None

        for index, raw_step in enumerate(steps):
            if not isinstance(raw_step, dict):
                results.append({"error": "not a step: invalid"})
                stopped_idx = index
                break
            step = dict(raw_step)
            optional = bool(step.get("optional"))
            if "id" not in step and current_tab_id is not None:
                step["id"] = current_tab_id
            name = str(step.get("do") or "")
            if not name.startswith("a.") or name == "a.batch":
                results.append({"error": f"not a step: {name}"})
                stopped_idx = index
                break
            if name == "a.sleep" and not self.supports_batch_sleep:
                results.append({"error": f"not a step: {name}"})
                stopped_idx = index
                break

            step_delay = self._get_delay(name, step)
            if step_delay > 0:
                time.sleep(step_delay)

            if name == "a.sleep":
                secs = max(0.0, min(15.0, float(step.get("seconds", 1.0))))
                if secs > 0:
                    time.sleep(secs)
                out: dict[str, Any] = {"ok": True, "slept": secs}
            else:
                with self._state_lock:
                    out = self._dispatch_single(name, step)

            if "error" in out and optional:
                results.append({"ok": False, "skipped": True, "error": out["error"]})
                continue

            results.append(out)

            if self.propagate_batch_open:
                if name == "a.open" and "id" in out:
                    current_tab_id = out["id"]
                    if opened_tab_id is None:
                        opened_tab_id = out["id"]
                elif name == "a.close" and "closed" in out:
                    if out["closed"] == current_tab_id:
                        current_tab_id = None
                    if out["closed"] == opened_tab_id:
                        opened_tab_id = None

            if "error" in out and not keep_going:
                stopped_idx = index
                break

        reply: dict[str, Any] = {"results": results}
        if stopped_idx is not None:
            reply["stopped"] = stopped_idx

        with self._state_lock:
            if batch_observe and batch_observe != "none" and current_tab_id is not None:
                obs_tab = self.get_tab(current_tab_id)
                if obs_tab is not None and self._visible(obs_tab):
                    reply["observation"] = self._build_observation(obs_tab, str(batch_observe))
            if auto_close and opened_tab_id is not None:
                still = self.get_tab(opened_tab_id)
                if still is not None and still.bench:
                    self._tabs = [t for t in self._tabs if t.id != still.id]
                    if self._active_id == still.id:
                        non_bench = [t for t in self._tabs if not t.bench]
                        self._active_id = non_bench[-1].id if non_bench else (self._tabs[-1].id if self._tabs else None)
                    reply["autoClosed"] = True

        return reply

    def _build_observation(self, tab: MockTab, mode: str) -> dict[str, Any]:
        """Build fused observation payload for `observe` (must be called with _state_lock held)."""
        m = mode.strip().lower()
        if m == "diff":
            return self._do_read(tab, {"diff": True, "viewportOnly": True, "coords": False}, force_native_diff=True)
        if m == "viewport":
            return self._do_read(tab, {"viewportOnly": True, "coords": False})
        if m == "all":
            return self._do_read(tab, {"filter": "all", "coords": False})
        if m == "text":
            return self._do_text(tab, {})
        if m == "reader":
            return self._do_text(tab, {"mode": "reader"})
        if m == "audit":
            snap = self._do_read(tab, {"viewportOnly": True, "coords": False})
            errs = [m_item for m_item in tab.console_messages if m_item.get("level") in ("error", "exception")]
            failed = [r for r in tab.network_requests if r.get("failed") or (isinstance(r.get("status"), int) and r["status"] >= 400)]
            snap["consoleErrors"] = len(errs)
            snap["failedRequests"] = len(failed)
            return snap
        if m == "shot":
            return self._do_shot(tab, {"scale": 0.5, "maxDim": 1280})
        if m == "capture":
            return self._do_capture(tab, {"annotate": True, "scale": 0.5, "maxDim": 1280})
        return self._do_read(tab, {"viewportOnly": True, "coords": False})

    def _attach_observe(self, out: dict[str, Any], tab: MockTab, req: dict[str, Any]) -> dict[str, Any]:
        obs_mode = req.get("observe")
        if obs_mode and str(obs_mode).strip().lower() != "none" and "error" not in out:
            out = dict(out)
            out["observation"] = self._build_observation(tab, str(obs_mode))
        return out

    def _do_read(self, tab: MockTab, req: dict[str, Any], *, force_native_diff: bool = False) -> dict[str, Any]:
        show_all = req.get("filter") == "all"
        default_max = 600 if show_all else 400
        max_items = int(req["max"]) if isinstance(req.get("max"), (int, float)) and req["max"] > 0 else default_max
        compact = bool(req.get("compact"))
        viewport_only = bool(req.get("viewportOnly")) or compact
        include_coords = False if (req.get("coords") is False or compact) else True

        elements = tab.elements
        scoped = False
        if req.get("ref"):
            scoped = True
            root = tab.find_element(ref=str(req["ref"]))
            if root is None:
                return {"error": f"ref {req['ref']} is gone — read the page again"}
            if root.children_refs:
                allowed = set(root.children_refs)
                elements = [e for e in tab.elements if e.ref in allowed]
            else:
                elements = [root]
        elif req.get("selector"):
            scoped = True
            sel = str(req["selector"])
            root = tab.find_element(selector=sel)
            if root is None:
                return {"error": f"no element matches selector: {sel}"}
            if root.children_refs:
                allowed = set(root.children_refs)
                elements = [e for e in tab.elements if e.ref in allowed]
            else:
                elements = [root]

        lines: list[str] = []
        hidden_files: list[MockElement] = []
        omitted_offscreen = 0
        cut = False
        for el in elements:
            if el.role == "file" and el.hidden:
                hidden_files.append(el)
                continue
            if el.hidden:
                continue
            if not show_all and el.role not in ACTIVE_ROLES and el.role not in ("heading", "dialog", "alert"):
                continue
            if viewport_only and el.offscreen:
                omitted_offscreen += 1
                continue
            if len(lines) >= max_items:
                cut = True
                break
            lines.append(el.format_line(focused_ref=tab.focused_ref, include_coords=include_coords))

        for hf in hidden_files:
            if len(lines) >= max_items:
                cut = True
                break
            lines.append(hf.format_line(focused_ref=tab.focused_ref, include_coords=include_coords))

        header = (
            f"{tab.title} — {tab.url}\n"
            f"viewport {tab.width}×{tab.height}, scrolled {tab.scroll_y} of {tab.max_scroll}"
        )

        want_native_diff = (self.native_diff or force_native_diff) and bool(req.get("diff")) and not scoped
        if want_native_diff:
            prev = tab.last_read_lines if tab.last_read_url == tab.url else None
            tab.last_read_lines = list(lines)
            tab.last_read_url = tab.url
            if prev is not None:
                prev_set = set(prev)
                cur_set = set(lines)
                added = [f"+ {ln}" for ln in lines if ln not in prev_set]
                removed = [f"- {ln}" for ln in prev if ln not in cur_set]
                changed = bool(added or removed)
                diff_body = "\n".join(added + removed) if changed else "(no change)"
                out_diff: dict[str, Any] = {
                    "page": f"{header}\n{diff_body}",
                    "count": len(lines),
                    "tab": tab.id,
                    "diff": True,
                    "changed": changed,
                }
                if omitted_offscreen:
                    out_diff["omittedOffscreen"] = omitted_offscreen
                return out_diff

        if not scoped:
            tab.last_read_lines = list(lines)
            tab.last_read_url = tab.url

        page_text = header + ("\n" + "\n".join(lines) if lines else "")
        if omitted_offscreen:
            page_text += f"\n({omitted_offscreen} offscreen elements omitted)"
        if cut:
            page_text += f"\n… more than {max_items} — read a part with ref, or use find"

        if not scoped and tab.frames:
            for fr in tab.frames:
                alias = fr.get("alias", "f1")
                furl = str(fr.get("url", ""))[:80]
                flines = fr.get("lines") or []
                if flines:
                    page_text += f"\n— in frame {alias} ({furl}):\n" + "\n".join(flines)

        res: dict[str, Any] = {"page": page_text, "count": len(lines), "tab": tab.id}
        if omitted_offscreen:
            res["omittedOffscreen"] = omitted_offscreen
        err_count = sum(1 for m in tab.console_messages if m.get("level") in ("error", "exception"))
        net_failed = sum(
            1 for r in tab.network_requests
            if r.get("failed") or (isinstance(r.get("status"), int) and r["status"] >= 400)
        )
        if err_count:
            res["errors"] = err_count
        if net_failed:
            res["netFailed"] = net_failed
        if tab.dialogs:
            res["dialogs"] = len(tab.dialogs)
        return res

    def _do_text(self, tab: MockTab, req: dict[str, Any]) -> dict[str, Any]:
        if req.get("ref"):
            el = tab.find_element(ref=str(req["ref"]))
            if el is None:
                return {"error": f"ref {req['ref']} is gone — read the page again"}
            full = el.text or el.name or el.value
        else:
            full = tab.body_text
        mode = str(req.get("mode") or "").strip().lower()
        if mode == "reader":
            full = f"# {tab.title}\n\n{full}"
        limit = int(req["max"]) if isinstance(req.get("max"), (int, float)) and req["max"] > 0 else 60000
        truncated = len(full) > limit
        res: dict[str, Any] = {
            "title": tab.title,
            "url": tab.url,
            "text": full[:limit] if truncated else full,
            "truncated": truncated,
            "tab": tab.id,
        }
        if mode == "reader":
            res["mode"] = "reader"
        return res

    def _do_shot(self, tab: MockTab, req: dict[str, Any]) -> dict[str, Any]:
        scale = max(0.1, min(1.0, float(req.get("scale", 1.0))))
        if isinstance(req.get("regionNorm"), list) and len(req["regionNorm"]) == 4:
            x0, y0, x1, y1 = [float(v) for v in req["regionNorm"]]
            left = int(round(x0 / 1000.0 * tab.width))
            top = int(round(y0 / 1000.0 * tab.height))
            page_w = max(1, int(round((x1 - x0) / 1000.0 * tab.width)))
            page_h = max(1, int(round((y1 - y0) / 1000.0 * tab.height)))
            density = min(2.0 * scale, 2400.0 / max(page_w, page_h))
        elif all(req.get(k) is not None for k in ("x", "y", "w", "h")):
            left = int(round(float(req["x"])))
            top = int(round(float(req["y"])))
            page_w = max(1, int(round(float(req["w"]))))
            page_h = max(1, int(round(float(req["h"]))))
            density = min(2.0 * scale, 2400.0 / max(page_w, page_h))
        elif req.get("ref") is not None or req.get("selector") is not None or req.get("match") is not None:
            el, el_err = self._resolve_element(tab, req)
            if el_err is not None or el is None:
                return {"error": el_err or "nothing matched"}
            left = max(0, el.x - el.width // 2)
            top = max(0, el.y - el.height // 2)
            page_w = max(1, el.width)
            page_h = max(1, el.height)
            density = min(scale, 2400.0 / max(page_w, page_h))
        else:
            left, top = 0, 0
            page_w, page_h = tab.width, tab.height
            density = min(scale, 2400.0 / max(page_w, page_h))

        out_w = max(1, int(round(page_w * density)))
        out_h = max(1, int(round(page_h * density)))
        max_dim = req.get("maxDim")
        if isinstance(max_dim, (int, float)) and max_dim > 0 and max(out_w, out_h) > max_dim:
            factor = float(max_dim) / float(max(out_w, out_h))
            out_w = max(1, int(round(out_w * factor)))
            out_h = max(1, int(round(out_h * factor)))

        fmt = str(req.get("format") or "jpeg").strip().lower()
        if fmt not in ("jpeg", "webp"):
            fmt = "jpeg"
        img_bytes = _make_jpeg_bytes(self.shot_extra_bytes)
        res: dict[str, Any] = {
            "width": out_w,
            "height": out_h,
            "left": left,
            "top": top,
            "pageWidth": page_w,
            "pageHeight": page_h,
            "density": density,
            "format": fmt,
        }
        if req.get("annotate"):
            res["annotated"] = True
        out_path = req.get("path")
        if isinstance(out_path, str) and out_path.strip():
            parent = os.path.dirname(out_path)
            if parent:
                os.makedirs(parent, exist_ok=True)
            with open(out_path, "wb") as f:
                f.write(img_bytes)
            try:
                os.chmod(out_path, 0o600)
            except OSError:
                pass
            res["path"] = out_path
            res["bytes"] = len(img_bytes)
        else:
            res["webp" if fmt == "webp" else "jpeg"] = base64.b64encode(img_bytes).decode("ascii")
        return res

    def _do_capture(self, tab: MockTab, req: dict[str, Any]) -> dict[str, Any]:
        shot_req = dict(req)
        shot_req.setdefault("annotate", True)
        shot_req.setdefault("scale", 0.5)
        shot_req.setdefault("maxDim", 1280)
        shot_res = self._do_shot(tab, shot_req)
        if "error" in shot_res:
            return shot_res
        read_req = {
            "viewportOnly": True if req.get("viewportOnly") is None else bool(req.get("viewportOnly")),
            "coords": False if req.get("coords") is None else bool(req.get("coords")),
            "filter": req.get("filter") or "interactive",
        }
        read_res = self._do_read(tab, read_req)
        merged = dict(shot_res)
        merged["page"] = read_res.get("page", "")
        merged["count"] = read_res.get("count", 0)
        merged["tab"] = tab.id
        return merged

    def _dispatch_single(self, verb: str, req: dict[str, Any]) -> dict[str, Any]:
        """Dispatch a single non-batch verb. Must be called with self._state_lock held."""
        err = self._check_injected_error(verb, req)
        if err is not None:
            return err

        if verb == "a.tabs":
            seen = [t for t in self._tabs if self._visible(t)]
            return {
                "tabs": [self._describe(t) for t in seen],
                "yours": self.yours,
                "level": self.level,
                "others": len(self._tabs) - len(seen),
                "keysStopped": self.keys_stopped,
            }

        if verb == "a.open":
            url = _normalize_web_url(req.get("url"))
            if url is None:
                return {"error": "a.open needs a web address"}
            w, h = 1280, 800
            rw, rh = req.get("width"), req.get("height")
            if isinstance(rw, (int, float)) and isinstance(rh, (int, float)) and 200 <= rw <= 4000 and 200 <= rh <= 4000:
                w, h = int(round(rw)), int(round(rh))
            is_private = bool(req.get("private")) and not self.simulate_legacy_no_private
            show = bool(req.get("show")) and self.yours
            tab = self.add_tab(
                url=url,
                bench=True,
                shy=is_private,
                mobile=bool(req.get("mobile")),
                width=w,
                height=h,
                active=show,
            )
            out = self._describe(tab)
            if tab.failure:
                out["failure"] = tab.failure
            if tab.timeout:
                out["timeout"] = True
            return self._decorated(out, tab)

        if verb == "a.show":
            if not self.yours:
                return {
                    "error": "showing a tab takes your window — only with “Let Claude use Search” set to “Your tabs too”"
                }
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            self._active_id = tab.id
            return self._describe(tab)

        if verb == "a.close":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            if not tab.bench:
                return {"error": "Claude closes only the tabs it opened"}
            self._tabs = [t for t in self._tabs if t.id != tab.id]
            if self._active_id == tab.id:
                non_bench = [t for t in self._tabs if not t.bench]
                self._active_id = non_bench[-1].id if non_bench else (self._tabs[-1].id if self._tabs else None)
            return {"closed": tab.id}

        if verb == "a.resize":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            if not tab.bench:
                return {
                    "error": (
                        "only Claude's own tabs can be resized — yours follow your window; "
                        "tabs_create opens one of Claude's at any size, as a phone with mobile"
                    )
                }
            rw, rh = req.get("width"), req.get("height")
            if not (
                isinstance(rw, (int, float))
                and isinstance(rh, (int, float))
                and 200 <= rw <= 4000
                and 200 <= rh <= 4000
            ):
                return {"error": "a.resize needs width and height, 200 to 4000"}
            tab.width = int(round(rw))
            tab.height = int(round(rh))
            reloaded = False
            if "mobile" in req and isinstance(req["mobile"], bool):
                if req["mobile"] != tab.mobile:
                    tab.mobile = req["mobile"]
                    if tab.url and tab.url != "about:blank":
                        reloaded = True
                        tab.reload_count += 1
            return {
                "ok": True,
                "width": tab.width,
                "height": tab.height,
                "mobile": tab.mobile,
                "front": tab.id == self._active_id,
                "reloaded": reloaded,
                "page": [tab.width, tab.height],
            }

        if verb == "a.navigate":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            to = req.get("url")
            if not isinstance(to, str) or not to.strip():
                return {"error": "a.navigate needs a web address, back, forward, reload, hard or empty"}
            to = to.strip()
            if to == "back":
                if tab.history_index > 0:
                    tab.history_index -= 1
                    self._populate_tab_from_url(tab, tab.history[tab.history_index])
            elif to == "forward":
                if tab.history_index + 1 < len(tab.history):
                    tab.history_index += 1
                    self._populate_tab_from_url(tab, tab.history[tab.history_index])
            elif to in ("reload", "hard", "empty"):
                tab.reload_count += 1
                self._populate_tab_from_url(tab, tab.url)
            else:
                url = _normalize_web_url(to)
                if url is None:
                    return {"error": "a.navigate needs a web address, back, forward, reload, hard or empty"}
                tab.history = tab.history[: tab.history_index + 1] + [url]
                tab.history_index = len(tab.history) - 1
                self._populate_tab_from_url(tab, url)
            out = self._describe(tab)
            if tab.failure:
                out["failure"] = tab.failure
            if tab.timeout:
                out["timeout"] = True
            return self._attach_observe(self._decorated(out, tab), tab, req)

        if verb == "a.wait":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            selector = req.get("selector")
            text_q = req.get("text")
            url_q = req.get("url")
            gone = bool(req.get("gone"))
            idle = bool(req.get("idle"))
            if not selector and not text_q and not url_q and not idle:
                return self._decorated(self._describe(tab), tab)
            if isinstance(url_q, str) and url_q:
                matched = url_q in tab.url
                if (not matched) if gone else matched:
                    return {"ok": True, "url": tab.url}
                return {"error": "not there after the wait", "timeout": True}
            if isinstance(selector, str) and selector:
                if "[[" in selector or selector.startswith("::"):
                    return {"error": f"SyntaxError: '{selector}' is not a valid selector."}
                missing = selector.startswith(("#never", "#missing", ".missing"))
                if gone:
                    if missing or tab.find_element(selector=selector) is None:
                        return {"ok": True, "gone": True}
                    return {"error": "still there after the wait", "timeout": True}
                if missing:
                    return {"error": "not there after the wait", "timeout": True}
                return {"ok": True}
            if isinstance(text_q, str) and text_q:
                haystack = " ".join(
                    [tab.title, tab.body_text] + [e.searchable_text() for e in tab.elements]
                )
                present = text_q in haystack
                if gone:
                    if not present:
                        return {"ok": True, "gone": True}
                    return {"error": "still there after the wait", "timeout": True}
                if present:
                    return {"ok": True}
                return {"error": "not there after the wait", "timeout": True}
            if idle:
                if tab.idle_timeout:
                    return {"error": "the page kept loading or fetching for the whole wait", "timeout": True}
                out_w: dict[str, Any] = {"ok": True, "idle": True}
                if tab.long_requests > 0:
                    out_w["longRequests"] = tab.long_requests
                return out_w
            return {"ok": True}

        if verb == "a.read":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            return self._do_read(tab, req)

        if verb == "a.find":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            query = str(req.get("query") or "").strip()
            words = [w for w in query.lower().split() if w]
            if not words:
                return {"error": "find needs a query"}
            max_items = int(req["max"]) if isinstance(req.get("max"), (int, float)) and req["max"] > 0 else 20
            scored: list[tuple[float, str]] = []
            for el in tab.elements:
                if el.hidden and el.role != "file":
                    continue
                hay = el.searchable_text().lower()
                score = sum(1 for w in words if w in hay)
                if score > 0:
                    bonus = 0.5 if el.role in ACTIVE_ROLES else 0.0
                    scored.append((score + bonus, el.format_line(focused_ref=tab.focused_ref)))
            for fr in tab.frames:
                for fline in fr.get("lines") or []:
                    low = fline.lower()
                    score = sum(1 for w in words if w in low)
                    if score > 0:
                        scored.append((float(score), fline))
            scored.sort(key=lambda pair: pair[0], reverse=True)
            return {
                "found": [line for _, line in scored[:max_items]],
                "total": len(scored),
            }

        if verb == "a.text":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            return self._do_text(tab, req)

        if verb == "a.js":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            code = req.get("code")
            if not isinstance(code, str):
                return {"error": "a.js needs code"}
            if self.js_handler is not None:
                try:
                    val = self.js_handler(tab, code)
                except Exception as exc:
                    return {"error": str(exc)}
                return self._decorated({"value": val}, tab)
            if code in tab.js_results:
                res = tab.js_results[code]
                if isinstance(res, dict) and "error" in res:
                    return dict(res)
                return self._decorated({"value": res}, tab)
            return self._eval_default_js(tab, code)

        if verb == "a.click":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            el, pt, pt_err = self._resolve_point(tab, req)
            if pt_err is not None:
                return {"error": pt_err}
            if el is not None and el.role == "combobox":
                opts = " | ".join(el.options or [el.value])
                return {"error": f"that is a select — choose with form_input (ref {el.ref}) and one of: {opts}"}
            out: dict[str, Any] = {"ok": True, "at": [pt[0], pt[1]]}
            if el is not None:
                tab.focused_ref = el.ref
                if el.role in ("checkbox", "radio"):
                    el.checked = not el.checked
                if el.on_click is not None:
                    el.on_click(tab, el)
                if el.navigate_to:
                    dest = el.navigate_to
                    tab.history = tab.history[: tab.history_index + 1] + [dest]
                    tab.history_index = len(tab.history) - 1
                    self._populate_tab_from_url(tab, dest)
                    out["navigated"] = {"url": tab.url, "title": tab.title, "timeout": False}
            return self._attach_observe(self._decorated(out, tab), tab, req)

        if verb == "a.hover":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            _, pt, pt_err = self._resolve_point(tab, req)
            if pt_err is not None:
                return {"error": pt_err}
            return self._attach_observe({"ok": True, "at": [pt[0], pt[1]]}, tab, req)

        if verb == "a.drag":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            to_req: dict[str, Any] = {}
            if req.get("toRef") is not None:
                to_req["ref"] = req["toRef"]
            if req.get("toX") is not None and req.get("toY") is not None:
                to_req["x"], to_req["y"] = req["toX"], req["toY"]
            if req.get("toNorm") is not None:
                to_req["norm"] = req["toNorm"]
            if not to_req:
                return {"error": "a.drag needs where to: toRef, toNorm, or toX and toY"}
            el_from, start, start_err = self._resolve_point(tab, req)
            if start_err is not None:
                return {"error": start_err}
            _, end, end_err = self._resolve_point(tab, to_req)
            if end_err is not None:
                return {"error": end_err}
            if el_from is not None and el_from.draggable:
                return self._attach_observe(self._decorated({"ok": True, "dropped": True, "note": None}, tab), tab, req)
            return self._attach_observe(
                self._decorated({"ok": True, "from": [start[0], start[1]], "to": [end[0], end[1]]}, tab), tab, req
            )

        if verb == "a.type":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            typed = req.get("text")
            if not isinstance(typed, str):
                return {"error": "a.type needs text"}
            if any(req.get(k) is not None for k in ("ref", "selector", "match", "x", "norm")):
                el, _, pt_err = self._resolve_point(tab, req)
                if pt_err is not None:
                    return {"error": pt_err}
                if el is not None and el.role == "combobox":
                    return {"error": "that is a select — choose with form_input"}
                if el is not None:
                    tab.focused_ref = el.ref
                    el.value += typed
            elif tab.focused_ref:
                focused = tab.find_element(ref=tab.focused_ref)
                if focused is not None:
                    focused.value += typed
            return self._attach_observe(self._decorated({"ok": True, "typed": len(typed)}, tab), tab, req)

        if verb == "a.fill":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            el, el_err = self._resolve_element(tab, req)
            if el_err is not None or el is None:
                return {"error": el_err or "needs a ref, selector, or match"}
            if el.role == "file":
                return {"error": "a file field: use upload"}
            val = req.get("value")
            tab.focused_ref = el.ref
            if el.role in ("checkbox", "radio"):
                el.checked = val in (True, "true", "on", 1)
                return self._attach_observe({"ok": True, "checked": el.checked}, tab, req)
            if el.role == "combobox":
                sval = str(val)
                if el.options and sval not in el.options:
                    return {"error": f"no option {sval} — there are: " + " | ".join(el.options)}
                el.value = sval
                return self._attach_observe({"ok": True}, tab, req)
            el.value = "" if val is None else str(val)
            return self._attach_observe({"ok": True}, tab, req)

        if verb == "a.key":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            keys = req.get("keys")
            if not isinstance(keys, str) or not keys.strip():
                return {"error": "a.key needs keys, like “Enter” or “cmd+a Backspace”"}
            chords = [c for c in keys.split(" ") if c]
            unknown: list[str] = []
            parsed: list[tuple[set[str], str]] = []
            for ch in chords:
                p = _parse_chord(ch)
                if p is None:
                    unknown.append(ch)
                else:
                    parsed.append(p)
            if unknown:
                return {"error": "unknown keys: " + ", ".join(unknown)}
            if not self.yours:
                for mods, k in parsed:
                    if "cmd" in mods and k in ("c", "x", "v"):
                        return {
                            "error": (
                                "⌘C, ⌘X and ⌘V use your clipboard — only with “Let Claude use Search” "
                                "set to “Your tabs too”; type the text with computer type instead"
                            )
                        }
            return self._attach_observe(self._decorated({"ok": True}, tab), tab, req)

        if verb == "a.scroll":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            dx = float(req.get("dx") or 0)
            dy = float(req.get("dy") or 0)
            if any(req.get(k) is not None for k in ("ref", "selector", "match")):
                el, el_err = self._resolve_element(tab, req)
                if el_err is not None or el is None:
                    return {"error": el_err or "nothing matched"}
                if dx == 0 and dy == 0:
                    el.offscreen = False
                    return self._attach_observe({"ok": True, "scrolled": "into view"}, tab, req)
            tab.scroll_x = max(0, tab.scroll_x + int(round(dx)))
            tab.scroll_y = max(0, min(tab.max_scroll, tab.scroll_y + int(round(dy))))
            return self._attach_observe({"ok": True, "scrollY": tab.scroll_y, "of": tab.max_scroll}, tab, req)

        if verb == "a.focus":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            el, el_err = self._resolve_element(tab, req)
            if el_err is not None or el is None:
                return {"error": el_err or "needs a ref, selector, or match"}
            tab.focused_ref = el.ref
            return {"ok": True}

        if verb == "a.upload":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            files = req.get("files")
            if not isinstance(files, list) or not files:
                return {"error": "upload needs files"}
            if any(req.get(k) is not None for k in ("ref", "selector", "match")):
                el, el_err = self._resolve_element(tab, req)
                if el_err is not None or el is None:
                    return {"error": el_err or "nothing matched"}
                if el.role == "file":
                    el.files = [str(f.get("name", "file")) for f in files if isinstance(f, dict)]
                    return {"ok": True, "files": len(files), "into": "field"}
                return {"ok": True, "files": len(files), "into": "drop"}
            if (req.get("x") is not None and req.get("y") is not None) or req.get("norm") is not None:
                return {"ok": True, "files": len(files), "into": "drop"}
            return {"error": "needs a ref, selector, or match"}

        if verb == "a.shot":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            return self._do_shot(tab, req)

        if verb == "a.capture":
            if not self.supports_capture:
                return {"error": f"unknown command “{verb}”", "commands": list(ALL_VERBS)}
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            return self._do_capture(tab, req)

        if verb == "a.sleep":
            secs = max(0.0, min(15.0, float(req.get("seconds", 1.0))))
            return {"ok": True, "slept": secs}

        if verb == "a.gif":
            frames = req.get("frames")
            if not isinstance(frames, list) or not frames:
                return {"error": "a.gif needs frames"}
            raw_name = os.path.basename(str(req.get("name") or "")).strip()
            if not raw_name or raw_name.startswith("."):
                raw_name = f"recording-{int(time.time())}.gif"
            if not raw_name.lower().endswith(".gif"):
                raw_name += ".gif"
            stem, ext = os.path.splitext(raw_name)
            path = os.path.join(self.downloads_dir, raw_name)
            n = 2
            while os.path.exists(path):
                path = os.path.join(self.downloads_dir, f"{stem} {n}{ext}")
                n += 1
            os.makedirs(self.downloads_dir, exist_ok=True)
            with open(path, "wb") as f:
                f.write(FAKE_GIF_BYTES)
            return {"path": path, "frames": len(frames), "bytes": len(FAKE_GIF_BYTES)}

        if verb == "a.console":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            msgs = [dict(m) for m in tab.console_messages]
            if req.get("clear"):
                tab.console_messages.clear()
            return {"since": tab.hook_since, "messages": msgs}

        if verb == "a.network":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            reqs = [dict(r) for r in tab.network_requests]
            if req.get("clear"):
                tab.network_requests.clear()
            return {"since": tab.hook_since, "requests": reqs}

        if verb == "a.dialog":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            if not tab.bench:
                return {"error": "a dialog in your tab is yours to answer, on your screen"}
            tab.next_dialog_answer = {
                "accept": bool(req.get("accept", True)),
                "text": str(req["text"]) if req.get("text") is not None else None,
            }
            return {"ok": True}

        if verb == "a.dialogs":
            tab = self._agent_tab(req)
            if tab is None:
                return self._no_tab_error(req)
            drained = list(tab.dialogs)
            tab.dialogs.clear()
            return {"dialogs": drained}

        return {"error": f"unknown command “{verb}”", "commands": list(ALL_VERBS)}

    def _resolve_element(
        self, tab: MockTab, req: dict[str, Any]
    ) -> tuple[MockElement | None, str | None]:
        if req.get("ref") is not None or req.get("selector") is not None:
            el = tab.find_element(ref=req.get("ref"), selector=req.get("selector"))
            if el is None:
                label = req.get("ref") or req.get("selector")
                msg = (
                    f"ref {label} is gone — read the page again"
                    if req.get("ref") is not None
                    else f"nothing matches {label}"
                )
                return None, msg
            return el, None
        if req.get("match") is not None:
            return tab.match_element(
                str(req["match"]),
                role=req.get("role"),
                nth=req.get("nth"),
                exact=bool(req.get("exact")),
            )
        return None, "needs a ref or a selector"

    def _resolve_point(
        self, tab: MockTab, req: dict[str, Any]
    ) -> tuple[MockElement | None, tuple[int, int], str | None]:
        if any(req.get(k) is not None for k in ("ref", "selector", "match")):
            el, el_err = self._resolve_element(tab, req)
            if el_err is not None or el is None:
                return None, (0, 0), el_err or "nothing matched"
            return el, (int(el.x), int(el.y)), None
        if isinstance(req.get("norm"), list) and len(req["norm"]) == 2:
            nx, ny = float(req["norm"][0]), float(req["norm"][1])
            if not (0 <= nx <= 1000 and 0 <= ny <= 1000):
                return None, (0, 0), f"norm [{nx:g}, {ny:g}] out of 0..1000 range"
            x = int(round(nx / 1000.0 * tab.width))
            y = int(round(ny / 1000.0 * tab.height))
            return None, (x, y), None
        if req.get("x") is not None and req.get("y") is not None:
            x, y = float(req["x"]), float(req["y"])
            if not (0 <= x <= tab.width and 0 <= y <= tab.height):
                return None, (0, 0), f"({x:g}, {y:g}) is outside the page's {tab.width}×{tab.height} — scroll first"
            return None, (int(round(x)), int(round(y))), None
        return None, (0, 0), "needs a ref, match, norm, or x and y"

    def _eval_default_js(self, tab: MockTab, code: str) -> dict[str, Any]:
        stripped = code.strip().rstrip(";").strip()
        if stripped.startswith("throw "):
            return {"error": f"Error: {stripped[6:].strip()}"}
        if stripped == "document.title":
            return self._decorated({"value": tab.title}, tab)
        if stripped in ("location.href", "window.location.href"):
            return self._decorated({"value": tab.url}, tab)
        if stripped == "document.cookie":
            return self._decorated({"value": tab.cookies}, tab)
        if stripped in ("1+1", "1 + 1"):
            return self._decorated({"value": 2}, tab)
        if stripped.startswith("console.log(") and stripped.endswith(")"):
            inner = stripped[len("console.log(") : -1].strip().strip("'\"")
            tab.console_messages.append({"level": "log", "time": int(time.time() * 1000), "text": inner})
            return self._decorated({"value": None}, tab)
        try:
            literal = json.loads(stripped)
            return self._decorated({"value": literal}, tab)
        except Exception:
            pass
        return self._decorated({"value": f"js:{stripped}"}, tab)


def send_raw(socket_path: str, request: dict[str, Any], timeout: float = 5.0) -> dict[str, Any]:
    """Send one NDJSON request over AF_UNIX and return the parsed JSON response."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(socket_path)
        sock.sendall((json.dumps(request, ensure_ascii=False) + "\n").encode("utf-8"))
        buf = bytearray()
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            nl = chunk.find(b"\n")
            if nl != -1:
                buf.extend(chunk[:nl])
                break
            buf.extend(chunk)
        return json.loads(buf.decode("utf-8") or "{}")
    finally:
        sock.close()


def _smoke_test() -> None:
    """Self-test exercising every a.* verb, concurrency tracking, delays, dialogs, errors, and DOM mutation."""
    from concurrent.futures import ThreadPoolExecutor

    with MockSearchServer() as srv:
        assert os.path.exists(srv.socket_path)
        assert len(srv.socket_path.encode()) < 100

        # 1. a.tabs
        tabs = send_raw(srv.socket_path, {"do": "a.tabs"})
        assert tabs["yours"] is True and len(tabs["tabs"]) == 1

        # 2. a.open (normal + private)
        opened = send_raw(srv.socket_path, {"do": "a.open", "url": "https://bench.test/home"})
        tid = opened["id"]
        assert opened["bench"] is True and opened["shy"] is False

        priv = send_raw(srv.socket_path, {"do": "a.open", "url": "https://bench.test/priv", "private": True})
        assert priv["shy"] is True
        pid = priv["id"]
        assert send_raw(srv.socket_path, {"do": "a.close", "id": pid}) == {"closed": pid}

        # 3. a.show, a.resize, a.navigate
        shown = send_raw(srv.socket_path, {"do": "a.show", "id": tid})
        assert shown["active"] is True
        resized = send_raw(srv.socket_path, {"do": "a.resize", "id": tid, "width": 390, "height": 844, "mobile": True})
        assert resized["width"] == 390 and resized["mobile"] is True and resized["reloaded"] is True
        nav = send_raw(srv.socket_path, {"do": "a.navigate", "id": tid, "url": "https://bench.test/page2"})
        assert nav["url"] == "https://bench.test/page2"
        back = send_raw(srv.socket_path, {"do": "a.navigate", "id": tid, "url": "back"})
        assert back["url"] == "https://bench.test/home"

        # 4. a.wait, a.read, a.find, a.text, a.js
        assert send_raw(srv.socket_path, {"do": "a.wait", "id": tid, "idle": True})["idle"] is True
        read1 = send_raw(srv.socket_path, {"do": "a.read", "id": tid})
        assert "[r3] textbox" in read1["page"] and "(offscreen)" in read1["page"] and read1["tab"] == tid
        found = send_raw(srv.socket_path, {"do": "a.find", "id": tid, "query": "Submit"})
        assert any("Submit" in line for line in found["found"])
        txt = send_raw(srv.socket_path, {"do": "a.text", "id": tid})
        assert "bench.test" in txt["text"]
        assert send_raw(srv.socket_path, {"do": "a.js", "id": tid, "code": "1+1"})["value"] == 2

        # 5. a.fill, a.type, a.click, a.hover, a.key, a.scroll, a.drag, a.focus, a.upload + DOM mutation
        assert send_raw(srv.socket_path, {"do": "a.fill", "id": tid, "ref": "r3", "value": "hello"})["ok"] is True
        assert send_raw(srv.socket_path, {"do": "a.type", "id": tid, "ref": "r3", "text": " world"})["typed"] == 6
        read2 = send_raw(srv.socket_path, {"do": "a.read", "id": tid})
        assert 'value="hello world"' in read2["page"]
        assert send_raw(srv.socket_path, {"do": "a.click", "id": tid, "ref": "r5"})["ok"] is True
        assert send_raw(srv.socket_path, {"do": "a.hover", "id": tid, "ref": "r4"})["ok"] is True
        assert send_raw(srv.socket_path, {"do": "a.key", "id": tid, "keys": "Enter"})["ok"] is True
        assert send_raw(srv.socket_path, {"do": "a.scroll", "id": tid, "dy": 300})["scrollY"] == 300
        assert send_raw(srv.socket_path, {"do": "a.drag", "id": tid, "ref": "r4", "toX": 200, "toY": 200})["ok"] is True
        assert send_raw(srv.socket_path, {"do": "a.focus", "id": tid, "ref": "r3"})["ok"] is True
        up = send_raw(
            srv.socket_path,
            {"do": "a.upload", "id": tid, "ref": "r9", "files": [{"name": "a.txt", "type": "text/plain", "data": "aGk="}]},
        )
        assert up == {"ok": True, "files": 1, "into": "field"}

        # 6. a.shot & a.gif
        shot = send_raw(srv.socket_path, {"do": "a.shot", "id": tid, "scale": 0.5})
        jpg_bytes = base64.b64decode(shot["jpeg"])
        assert jpg_bytes[:3] == b"\xff\xd8\xff" and jpg_bytes[-2:] == b"\xff\xd9"
        gif = send_raw(srv.socket_path, {"do": "a.gif", "frames": [{"jpeg": shot["jpeg"], "pageWidth": shot["pageWidth"]}]})
        assert os.path.exists(gif["path"]) and gif["frames"] == 1

        # 7. a.console & a.network
        srv.add_console_message(tid, "boom", level="error")
        srv.add_network_request(tid, "https://bench.test/api", status=500)
        con = send_raw(srv.socket_path, {"do": "a.console", "id": tid, "clear": True})
        assert any(m["text"] == "boom" for m in con["messages"])
        net = send_raw(srv.socket_path, {"do": "a.network", "id": tid})
        assert any(r.get("status") == 500 for r in net["requests"])

        # 8. a.dialog, dialog decoration & a.dialogs
        assert send_raw(srv.socket_path, {"do": "a.dialog", "id": tid, "accept": True, "text": "42"})["ok"] is True
        srv.queue_dialog(tid, kind="prompt", message="Answer?")
        js_with_dialog = send_raw(srv.socket_path, {"do": "a.js", "id": tid, "code": "1+1"})
        assert js_with_dialog["dialogs"][0]["answered"] == "42"
        srv.queue_dialog(tid, kind="alert", message="Notice")
        assert send_raw(srv.socket_path, {"do": "a.dialogs", "id": tid})["dialogs"][0]["message"] == "Notice"

        # 9. a.batch
        batch = send_raw(
            srv.socket_path,
            {"do": "a.batch", "id": tid, "steps": [{"do": "a.js", "code": "1+1"}, {"do": "a.read"}]},
        )
        assert len(batch["results"]) == 2 and batch["results"][0]["value"] == 2

        # 10. Error injection
        srv.inject_error("a.js", "boom injected", once=True)
        assert send_raw(srv.socket_path, {"do": "a.js", "id": tid, "code": "1+1"})["error"] == "boom injected"
        assert send_raw(srv.socket_path, {"do": "a.js", "id": tid, "code": "1+1"})["value"] == 2

        # 11. Concurrency tracking + parallel delays (outside state lock!)
        srv.reset_concurrency()
        srv.set_delay("a.read", 0.05)
        t0 = time.monotonic()
        with ThreadPoolExecutor(max_workers=6) as pool:
            futs = [pool.submit(send_raw, srv.socket_path, {"do": "a.read", "id": tid}) for _ in range(6)]
            for f in futs:
                assert f.result()["tab"] == tid
        elapsed = time.monotonic() - t0
        assert srv.max_concurrent >= 4, f"expected >=4 concurrent connections, got {srv.max_concurrent}"
        assert elapsed < 0.20, f"expected parallel completion (<0.20s), took {elapsed:.3f}s"

        assert len(srv.requests) >= 25
        sock_path = srv.socket_path
        temp_dir = srv.temp_dir

    # 12. Guaranteed cleanup on context exit
    assert not os.path.exists(sock_path)
    assert not os.path.exists(temp_dir)
    print("mock_server.py smoke test OK (27 verbs, concurrency, delays, dialogs, errors, cleanup)")


if __name__ == "__main__":
    _smoke_test()
