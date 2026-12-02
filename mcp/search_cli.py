#!/usr/bin/env python3
"""Fast zero-schema CLI for driving Search's bench.sock (`a.*` protocol).

Built on `mcp/search_client.py` (Python 3.9+ stdlib only, zero external deps).
Designed for coding agents and terminal workflows that want one-shot reads,
parallel multi-URL fetches, declarative multi-step flows, cross-call snapshot
diffs, and pull-model spill-to-disk without MCP schema-discovery overhead.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import stat
import sys
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple

if __package__:
    from . import search_client as sc
else:
    _THIS_DIR = os.path.dirname(os.path.abspath(__file__))
    if _THIS_DIR not in sys.path:
        sys.path.insert(0, _THIS_DIR)
    import search_client as sc  # type: ignore[no-redef]


DEFAULT_SPILL_THRESHOLD = sc.DEFAULT_SPILL_THRESHOLD
MAX_STORED_SNAPSHOTS = 20

_HEX_UUID_PREFIX_RE = re.compile(r"^[0-9a-fA-F]{8,12}$")
_UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
_MOCK_TAB_RE = re.compile(r"^(?:t\d+|tab[-_]?\d+)$", re.IGNORECASE)
_REF_RE = re.compile(r"^(?:f\d+\.)?r\d+$")
_XY_RE = re.compile(r"^\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*$")

ACT_VERBS = frozenset({
    "click",
    "double_click",
    "triple_click",
    "right_click",
    "hover",
    "fill",
    "type",
    "key",
    "scroll",
    "scroll_to",
    "drag",
    "navigate",
    "goto",
    "wait",
    "sleep",
    "focus",
})

_GLOBAL_VALUE_FLAGS = frozenset({
    "--socket",
    "--world",
    "--timeout",
    "--spill-threshold",
    "--state-file",
})
_GLOBAL_BOOL_FLAGS = frozenset({"--json", "--no-spill"})


class _UsageError(Exception):
    """CLI argument/usage error mapped to exit code 2."""


class _ArgParser(argparse.ArgumentParser):
    """ArgumentParser that raises `_UsageError` instead of calling `sys.exit`."""

    def error(self, message: str) -> None:
        raise _UsageError(message)


# MARK: - Global Flag Extraction


def _extract_global_flags(argv: Sequence[str]) -> Tuple[Dict[str, Any], List[str]]:
    """Extract global flags from anywhere in `argv` (stopping at `--`)."""
    opts: Dict[str, Any] = {
        "socket": None,
        "world": None,
        "timeout": None,
        "json": False,
        "spill_threshold": DEFAULT_SPILL_THRESHOLD,
        "no_spill": False,
        "state_file": None,
    }
    rest: List[str] = []
    i = 0
    n = len(argv)
    while i < n:
        tok = argv[i]
        if tok == "--":
            rest.extend(argv[i:])
            break
        if tok in _GLOBAL_BOOL_FLAGS:
            if tok == "--json":
                opts["json"] = True
            elif tok == "--no-spill":
                opts["no_spill"] = True
            i += 1
            continue

        matched_eq = False
        for flag in _GLOBAL_VALUE_FLAGS:
            prefix = flag + "="
            if tok.startswith(prefix):
                val = tok[len(prefix):]
                _assign_global_flag(opts, flag, val)
                matched_eq = True
                break
        if matched_eq:
            i += 1
            continue

        if tok in _GLOBAL_VALUE_FLAGS:
            if i + 1 >= n:
                raise _UsageError(f"{tok} requires a value")
            _assign_global_flag(opts, tok, argv[i + 1])
            i += 2
            continue

        rest.append(tok)
        i += 1
    return opts, rest


def _assign_global_flag(opts: Dict[str, Any], flag: str, val: str) -> None:
    if flag == "--socket":
        opts["socket"] = val
    elif flag == "--world":
        opts["world"] = val
    elif flag == "--timeout":
        try:
            t = float(val)
        except ValueError as exc:
            raise _UsageError(f"--timeout must be a number, got {val!r}") from exc
        if not math.isfinite(t) or t <= 0:
            raise _UsageError("--timeout must be a finite number > 0")
        opts["timeout"] = t
    elif flag == "--spill-threshold":
        try:
            opts["spill_threshold"] = int(val)
        except ValueError as exc:
            raise _UsageError(f"--spill-threshold must be an integer, got {val!r}") from exc
    elif flag == "--state-file":
        opts["state_file"] = val


# MARK: - Session State Persistence


def _effective_world_name(world: Optional[str]) -> str:
    if world is not None and str(world).strip():
        return sc.normalize_world(world) or "default"
    env_world = os.environ.get("SEARCH_WORLD", "").strip()
    if env_world:
        return sc.normalize_world(env_world) or "default"
    if "SEARCH_PROBE" in os.environ:
        probe = os.environ.get("SEARCH_PROBE", "").strip()
        return sc.normalize_world(probe) or "test"
    return "default"


def default_state_path(world: Optional[str] = None) -> str:
    """Return `/tmp/sweb-state-<uid>-<world_or_default>.json`."""
    world_name = _effective_world_name(world)
    return f"/tmp/sweb-state-{os.getuid()}-{world_name}.json"


def load_state(path: str) -> Dict[str, Any]:
    """Load session state safely (no symlinks, owner-only); empty if missing/corrupt."""
    empty: Dict[str, Any] = {"tab_id": None, "snapshots": {}}
    expanded = os.path.expanduser(path)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(expanded, flags)
    except OSError:
        return empty
    f_obj = None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            return empty
        f_obj = os.fdopen(fd, "r", encoding="utf-8")
        raw = json.load(f_obj)
    except (OSError, json.JSONDecodeError, ValueError):
        return empty
    finally:
        if f_obj is not None:
            try:
                f_obj.close()
            except OSError:
                pass
        else:
            try:
                os.close(fd)
            except OSError:
                pass
    if not isinstance(raw, dict):
        return empty

    tab_id = raw.get("tab_id")
    if not isinstance(tab_id, str) or not tab_id.strip():
        tab_id = None

    snapshots: Dict[str, Dict[str, Any]] = {}
    raw_snaps = raw.get("snapshots")
    if isinstance(raw_snaps, dict):
        for k, v in raw_snaps.items():
            if not isinstance(k, str) or not isinstance(v, dict):
                continue
            url = v.get("url")
            lines = v.get("lines")
            if isinstance(url, str) and isinstance(lines, list) and all(isinstance(x, str) for x in lines):
                snapshots[k] = {"url": url, "lines": list(lines)}
    return {"tab_id": tab_id, "snapshots": snapshots}


def save_state(path: str, state: Dict[str, Any]) -> None:
    """Atomically persist session state with 0600 permissions."""
    expanded = os.path.expanduser(path)
    parent = os.path.dirname(os.path.abspath(expanded)) or "/tmp"
    os.makedirs(parent, exist_ok=True)

    # Cap stored snapshots to prevent unbounded growth
    snaps = state.get("snapshots") or {}
    if len(snaps) > MAX_STORED_SNAPSHOTS:
        keys = list(snaps.keys())[-MAX_STORED_SNAPSHOTS:]
        snaps = {k: snaps[k] for k in keys}

    payload = {
        "tab_id": state.get("tab_id"),
        "snapshots": snaps,
    }
    import tempfile

    tmp_path: Optional[str] = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".sweb-state-", suffix=".tmp", dir=parent)
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))
            f.flush()
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, expanded)
        tmp_path = None
    finally:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _hydrate_client_from_state(client: sc.SearchClient, state: Dict[str, Any]) -> None:
    if state.get("tab_id"):
        client.current_tab = state["tab_id"]
    with client.snapshots._lock:
        for k, entry in (state.get("snapshots") or {}).items():
            client.snapshots._entries[k] = (entry["url"], list(entry["lines"]))


def _sync_state_from_client(client: sc.SearchClient, state: Dict[str, Any]) -> None:
    state["tab_id"] = client.current_tab
    snaps: Dict[str, Dict[str, Any]] = {}
    with client.snapshots._lock:
        for k, (url, lines) in client.snapshots._entries.items():
            snaps[k] = {"url": url, "lines": list(lines)}
    state["snapshots"] = snaps


def _seed_snapshot(
    client: sc.SearchClient,
    tab_id: Optional[str],
    page_text: str,
    *,
    filter_name: str = "interactive",
    viewport_only: bool = False,
    selector: str = "",
) -> None:
    """Seed SnapshotCache baseline from a non-diff `read` so the next `--diff` works."""
    if not page_text:
        return
    url, _, elem_lines = sc.parse_read_page(page_text)
    key = str(tab_id or client.current_tab or "__default__")
    client.snapshots.seed(
        key,
        url,
        elem_lines,
        filter_name=filter_name,
        viewport_only=viewport_only,
        selector=selector,
    )


# MARK: - Pull-Model Spill-to-Disk


def spill_output(text: str, threshold: int = DEFAULT_SPILL_THRESHOLD) -> Tuple[str, Optional[str]]:
    """Spill oversized text to `/tmp/sweb-out-<pid>-<ts>.txt` (0600) and return summary."""
    return sc.spill_output(text, threshold=threshold, prefix="sweb-out-")


# MARK: - Argument Disambiguation Helpers


def _looks_like_tab_id(token: str, state: Dict[str, Any]) -> bool:
    """Heuristically distinguish an explicit tab ID from a query/code/path token.

    NEVER treats bare integers (like `1`, `404`, `2026`) or plain words as tab IDs:
    matches only known session tab IDs, full UUIDs, mock tab IDs, or 8-12 char hex
    UUID prefixes containing BOTH digits and hex letters (a-f).
    """
    if not token:
        return False
    if token == state.get("tab_id"):
        return True
    snaps = state.get("snapshots") or {}
    if token in snaps or any(k.startswith(f"{token}|") for k in snaps):
        return True
    if _UUID_RE.fullmatch(token):
        return True
    if _MOCK_TAB_RE.fullmatch(token):
        return True
    if (
        _HEX_UUID_PREFIX_RE.fullmatch(token)
        and any(c.isdigit() for c in token)
        and any(c in "abcdefABCDEF" for c in token)
    ):
        return True
    return False


def _looks_like_path(token: str) -> bool:
    if not token:
        return False
    if "/" in token or token.startswith(("~", ".")):
        return True
    low = token.lower()
    return low.endswith((".jpg", ".jpeg", ".png", ".webp", ".gif", ".txt", ".json"))


def _split_optional_tab_and_text(
    positional: Sequence[str],
    explicit_tab: Optional[str],
    state: Dict[str, Any],
    label: str,
) -> Tuple[Optional[str], str]:
    if not positional:
        raise _UsageError(f"{label} is required")
    if explicit_tab:
        return explicit_tab, " ".join(positional)
    if len(positional) >= 2 and _looks_like_tab_id(positional[0], state):
        return positional[0], " ".join(positional[1:])
    return None, " ".join(positional)


def _parse_target(target: str) -> Dict[str, Any]:
    """Classify a target string as `coordinate`, `ref`, or `selector`."""
    m = _XY_RE.fullmatch(target)
    if m:
        return {"coordinate": [float(m.group(1)), float(m.group(2))]}
    if _REF_RE.fullmatch(target):
        return {"ref": target}
    return {"selector": target}


def _build_wait_spec(args: argparse.Namespace) -> Optional[Any]:
    sel = getattr(args, "wait_sel", None)
    txt = getattr(args, "wait_text", None)
    idle = bool(getattr(args, "idle", False))
    sec = getattr(args, "wait_sec", None)
    if sec is not None:
        sec_f = float(sec)
        if not math.isfinite(sec_f) or sec_f < 0:
            raise _UsageError("--wait-sec must be a finite number >= 0")
    else:
        sec_f = None
    if sel or txt or idle:
        spec: Dict[str, Any] = {}
        if sel:
            spec["selector"] = sel
        if txt:
            spec["text"] = txt
        if idle:
            spec["idle"] = True
        if sec_f is not None:
            spec["seconds"] = sec_f
        return spec
    if sec_f is not None:
        return sec_f
    return None


def _resolve_browse_mode(args: argparse.Namespace) -> Tuple[str, Optional[str]]:
    chosen: List[str] = []
    if getattr(args, "read", False):
        chosen.append("read")
    if getattr(args, "text", False):
        chosen.append("text")
    if getattr(args, "reader", False):
        chosen.append("reader")
    if getattr(args, "js", None) is not None:
        chosen.append("js")
    if getattr(args, "audit", False):
        chosen.append("audit")
    if len(chosen) > 1:
        raise _UsageError(f"pick only one mode flag (got {', '.join('--' + m for m in chosen)})")
    mode = chosen[0] if chosen else "read"
    return mode, getattr(args, "js", None)


def _auto_shot_path(suffix: str = ".jpg") -> str:
    import tempfile

    fd, path = tempfile.mkstemp(prefix="sweb-shot-", suffix=suffix, dir=tempfile.gettempdir())
    try:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
    finally:
        os.close(fd)
    return path


def _emit(
    data: Any,
    text: str,
    *,
    as_json: bool,
    spill_threshold: int,
    no_spill: bool,
) -> None:
    if as_json:
        sys.stdout.write(json.dumps(data, ensure_ascii=False) + "\n")
        sys.stdout.flush()
        return
    rendered = text
    if not no_spill and spill_threshold > 0:
        rendered, _ = spill_output(rendered, threshold=spill_threshold)
    if rendered and not rendered.endswith("\n"):
        rendered += "\n"
    sys.stdout.write(rendered)
    sys.stdout.flush()


# MARK: - Subcommand Handlers


def _cmd_fetch(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    mode, js_code = _resolve_browse_mode(args)
    wait = _build_wait_spec(args)
    filt = "all" if args.all else "interactive"
    vp = bool(args.viewport or getattr(args, "compact", False))
    coords = False if (getattr(args, "no_coords", False) or getattr(args, "compact", False)) else None
    res = client.browse(
        url=args.url,
        mode=mode,
        js=js_code,
        wait=wait,
        keep_open=args.keep_open,
        private=args.private,
        mobile=args.mobile,
        filter=filt,
        selector=args.selector,
        max_items=args.max,
        max_chars=args.max_chars,
        viewport_only=vp,
        coords=coords,
        compact=bool(getattr(args, "compact", False)),
    )
    if args.keep_open and res.get("tab_id"):
        client.current_tab = res["tab_id"]
        if mode in ("read", "audit") and not args.selector and res.get("page"):
            _seed_snapshot(client, res["tab_id"], res["page"], filter_name=filt, viewport_only=vp)

    text = res.get("text", "")
    if args.keep_open and res.get("tab_id"):
        text = f"{text}\n[kept open: tab_id={res['tab_id']}]" if text else f"[kept open: tab_id={res['tab_id']}]"
    return res, text, 0


def _read_urls_from_stream(stream: Any) -> List[str]:
    urls: List[str] = []
    for raw in stream:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        urls.append(line)
    return urls


def _cmd_multi(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    urls: List[str] = list(args.urls or [])
    if args.urls_file:
        if args.urls_file == "-":
            urls.extend(_read_urls_from_stream(sys.stdin))
        else:
            try:
                with open(os.path.expanduser(args.urls_file), "r", encoding="utf-8") as f:
                    urls.extend(_read_urls_from_stream(f))
            except OSError as exc:
                raise sc.Refused(f"cannot read --urls-file {args.urls_file}: {exc}") from exc
    elif not urls and not sys.stdin.isatty():
        urls.extend(_read_urls_from_stream(sys.stdin))

    if not urls:
        raise _UsageError("multi requires at least one URL (positional, --urls-file, or stdin)")

    mode, js_code = _resolve_browse_mode(args)
    wait = _build_wait_spec(args)
    vp = bool(args.viewport or getattr(args, "compact", False))
    coords = False if (getattr(args, "no_coords", False) or getattr(args, "compact", False)) else None
    res = client.browse(
        urls=urls,
        mode=mode,
        js=js_code,
        wait=wait,
        private=args.private,
        mobile=args.mobile,
        filter="all" if args.all else "interactive",
        selector=args.selector,
        max_items=args.max,
        max_chars=args.max_chars,
        viewport_only=vp,
        coords=coords,
        compact=bool(getattr(args, "compact", False)),
        workers=args.workers,
    )
    code = 0 if res.get("ok") else 1
    if code != 0:
        failed = sum(1 for r in res.get("results") or [] if not r.get("ok"))
        sys.stderr.write(f"error: {failed}/{len(urls)} URL(s) failed\n")
    return res, res.get("text", ""), code


def _cmd_flow(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    raw_json: Optional[str] = None
    if args.steps is not None:
        raw_json = args.steps
    elif args.file is not None:
        if args.file == "-":
            raw_json = sys.stdin.read()
        else:
            try:
                with open(os.path.expanduser(args.file), "r", encoding="utf-8") as f:
                    raw_json = f.read()
            except OSError as exc:
                raise sc.Refused(f"cannot read --file {args.file}: {exc}") from exc
    elif not sys.stdin.isatty():
        raw_json = sys.stdin.read()

    steps: List[Dict[str, Any]] = []
    tab_id = args.tab
    output_mode = args.output
    open_url = args.open_url
    close_after = bool(args.close)
    auto_close_opt = bool(getattr(args, "auto_close", False))
    settle_opt: Optional[bool] = False if args.no_settle else None
    observe_opt: Optional[str] = getattr(args, "observe", None)
    step_timeout: Optional[float] = getattr(args, "step_timeout", None)

    if raw_json is not None and raw_json.strip():
        try:
            parsed = json.loads(raw_json)
        except json.JSONDecodeError as exc:
            raise _UsageError(f"flow steps must be valid JSON: {exc}") from exc
        if isinstance(parsed, list):
            steps = parsed
        elif isinstance(parsed, dict) and isinstance(parsed.get("steps"), list):
            steps = list(parsed["steps"])
            if not tab_id and parsed.get("tabId"):
                tab_id = str(parsed["tabId"])
            elif not tab_id and parsed.get("tab_id"):
                tab_id = str(parsed["tab_id"])
            if not open_url and parsed.get("open"):
                open_url = str(parsed["open"])
            if not close_after and parsed.get("close"):
                close_after = True
            if not auto_close_opt and (parsed.get("autoClose") or parsed.get("auto_close")):
                auto_close_opt = True
            if args.output_explicit is False and parsed.get("output"):
                output_mode = str(parsed["output"])
            if observe_opt is None and parsed.get("observe"):
                observe_opt = str(parsed["observe"])
            if step_timeout is None and parsed.get("stepSeconds") is not None:
                step_timeout = float(parsed["stepSeconds"])
            if settle_opt is None and "settle" in parsed and parsed["settle"] is not None:
                if not isinstance(parsed["settle"], bool):
                    raise _UsageError("flow JSON 'settle' must be a boolean")
                settle_opt = parsed["settle"]
        else:
            raise _UsageError("flow JSON must be an array of steps or an object containing 'steps'")

    if open_url:
        open_step: Dict[str, Any] = {"do": "open", "url": open_url}
        if args.private:
            open_step["private"] = True
        if args.mobile:
            open_step["mobile"] = True
        steps = [open_step, *steps]

    if (close_after or (auto_close_opt and not open_url)) and (not steps or steps[-1].get("do") != "close"):
        steps = [*steps, {"do": "close"}]

    if not steps:
        raise _UsageError("flow requires steps via --steps, --file, stdin, or --open")

    res = client.execute_batch(
        steps,
        tab_id=tab_id,
        output=output_mode,
        stop_on_error=not args.continue_on_error,
        settle=settle_opt,
        observe=observe_opt,
        auto_close=True if auto_close_opt else None,
        step_seconds=step_timeout,
    )
    if res.get("tab_id"):
        client.current_tab = res["tab_id"]

    code = 0 if res.get("ok") else 1
    if code != 0:
        stopped = res.get("stopped")
        detail = f"stopped at step {stopped + 1}" if stopped is not None else "one or more steps failed"
        sys.stderr.write(f"error: flow failed ({detail})\n")
    return res, res.get("text", ""), code


def _cmd_tabs(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    res = client.tabs()
    tabs = res.get("tabs") or []
    if not tabs:
        level = res.get("level") or ""
        text = f"no tabs" + (f"\nAccess: {level}." if level else "")
    else:
        text = sc.format_answer("tabs", res)
    return res, text, 0


def _cmd_open(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    res = client.open(
        url=args.url,
        private=args.private,
        wait=not args.no_wait,
        seconds=args.seconds,
        mobile=args.mobile,
        show=args.show,
    )
    return res, sc.format_answer("open", res), 0


def _cmd_close(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab or args.tab_id
    res = client.close(tab_id=tid)
    return res, f"closed {res.get('closed', tid or '')}".strip(), 0


def _cmd_show(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab or args.tab_id
    res = client.show(tab_id=tid)
    if res.get("id"):
        client.current_tab = res["id"]
        text = f"in front: {sc.format_tab_line(res)}"
    else:
        text = sc.format_answer("show", res)
    return res, text, 0


def _cmd_read(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab or args.tab_id
    filt = "all" if args.all else "interactive"
    vp = bool(args.viewport or getattr(args, "compact", False))
    coords = False if (getattr(args, "no_coords", False) or getattr(args, "compact", False)) else None
    res = client.read(
        tab_id=tid,
        filter=filt,
        ref=args.ref,
        selector=args.selector,
        max_items=args.max,
        diff=args.diff,
        viewport_only=vp,
        coords=coords,
        compact=bool(getattr(args, "compact", False)),
    )
    # Only remember explicit tab_id; never hijack active session tab with user's front tab.
    if tid:
        client.current_tab = tid
    resolved_tid = res.get("tab") or tid or client.current_tab
    if not args.diff and not args.ref and not args.selector and res.get("page"):
        _seed_snapshot(client, resolved_tid, res["page"], filter_name=filt, viewport_only=vp)
    text = sc.format_answer("read", res)
    return res, text, 0


def _cmd_find(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid, query = _split_optional_tab_and_text(args.args, args.tab, state, "find query")
    res = client.find(query, tab_id=tid, max_items=args.max)
    return res, sc.format_answer("find", res), 0


def _cmd_text(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab or args.tab_id
    mode = "reader" if getattr(args, "reader", False) else None
    res = client.text(tab_id=tid, max_chars=args.max_chars, ref=args.ref, mode=mode)
    return res, sc.format_answer("text", res), 0


def _cmd_js(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid, code_str = _split_optional_tab_and_text(args.args, args.tab, state, "js code")
    res = client.js(code_str, tab_id=tid, max_chars=args.max_chars)
    return res, sc.format_answer("js", res), 0


def _cmd_console(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab or args.tab_id
    res = client.console(
        tab_id=tid,
        pattern=args.pattern,
        only_errors=args.errors,
        limit=args.limit,
        clear=args.clear,
    )
    return res, res.get("text", ""), 0


def _cmd_network(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab or args.tab_id
    res = client.network(
        tab_id=tid,
        pattern=args.pattern,
        failed_only=args.failed,
        limit=args.limit,
        clear=args.clear,
    )
    return res, res.get("text", ""), 0


def _parse_csv_floats(raw: str, expected: int, label: str) -> List[float]:
    parts = [p.strip() for p in raw.split(",")]
    if len(parts) != expected:
        raise _UsageError(f"{label} must have {expected} comma-separated numbers")
    try:
        vals = [float(p) for p in parts]
    except ValueError as exc:
        raise _UsageError(f"{label} must be numeric, got {raw!r}") from exc
    if not all(math.isfinite(v) for v in vals):
        raise _UsageError(f"{label} must be finite numbers")
    return vals


def _cmd_shot(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    pos = list(args.args or [])
    if len(pos) > 2:
        raise _UsageError("shot accepts at most [tab_id] [path]")

    tid: Optional[str] = args.tab
    out_path: Optional[str] = None

    if tid is not None:
        if len(pos) > 1:
            raise _UsageError("shot: pass path only once when --tab is specified")
        out_path = pos[0] if pos else None
    elif len(pos) == 2:
        tid, out_path = pos[0], pos[1]
    elif len(pos) == 1:
        if _looks_like_path(pos[0]) or not _looks_like_tab_id(pos[0], state):
            out_path = pos[0]
        else:
            tid = pos[0]

    fmt = "webp" if getattr(args, "webp", False) else None
    region_norm = _parse_csv_floats(args.region_norm, 4, "--region-norm") if getattr(args, "region_norm", None) else None
    auto_created = out_path is None
    target_path = _auto_shot_path(".webp" if fmt == "webp" else ".jpg") if auto_created else out_path
    try:
        res = client.shot(
            tab_id=tid,
            scale=args.scale,
            quality=args.quality,
            path=target_path,
            ref=args.ref,
            selector=args.selector,
            match=getattr(args, "match", None),
            format=fmt,
            max_dim=getattr(args, "max_dim", None),
            annotate=bool(getattr(args, "som", False)),
            region_norm=region_norm,
        )
    except Exception:
        if auto_created:
            try:
                os.unlink(target_path)
            except OSError:
                pass
        raise
    saved_path = res.get("path")
    if saved_path and os.path.exists(saved_path):
        try:
            os.chmod(saved_path, 0o600)
        except OSError:
            pass
    elif auto_created and os.path.exists(target_path):
        try:
            os.unlink(target_path)
        except OSError:
            pass
    raw_b64, _ = sc._extract_image_b64(res)
    byte_len = os.path.getsize(res["path"]) if res.get("path") and os.path.exists(res["path"]) else (len(raw_b64 or "") * 3 // 4)
    json_out = {k: v for k, v in res.items() if k not in ("webp", "jpeg", "data")}
    json_out["bytes"] = byte_len
    text = f"{res.get('width', '?')}×{res.get('height', '?')} saved: {res.get('path', target_path)} ({byte_len} B)"
    return json_out, text, 0


def _cmd_capture(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    pos = list(args.args or [])
    if len(pos) > 2:
        raise _UsageError("capture accepts at most [tab_id] [path]")
    tid: Optional[str] = args.tab
    out_path: Optional[str] = None
    if tid is not None:
        if len(pos) > 1:
            raise _UsageError("capture: pass path only once when --tab is specified")
        out_path = pos[0] if pos else None
    elif len(pos) == 2:
        tid, out_path = pos[0], pos[1]
    elif len(pos) == 1:
        if _looks_like_path(pos[0]) or not _looks_like_tab_id(pos[0], state):
            out_path = pos[0]
        else:
            tid = pos[0]

    fmt = "webp" if args.webp else None
    auto_created = out_path is None
    target_path = _auto_shot_path(".webp" if fmt == "webp" else ".jpg") if auto_created else out_path
    try:
        res = client.capture(
            tab_id=tid,
            annotate=not args.no_som,
            scale=args.scale,
            quality=args.quality,
            max_dim=args.max_dim,
            viewport_only=not args.all_elements,
            coords=args.coords,
            path=target_path,
            format=fmt,
        )
    except Exception:
        if auto_created:
            try:
                os.unlink(target_path)
            except OSError:
                pass
        raise
    saved_path = res.get("path") or target_path
    if saved_path and os.path.exists(saved_path):
        try:
            os.chmod(saved_path, 0o600)
        except OSError:
            pass
    raw_b64, _ = sc._extract_image_b64(res)
    byte_len = os.path.getsize(saved_path) if saved_path and os.path.exists(saved_path) else (len(raw_b64 or "") * 3 // 4)
    json_out = {k: v for k, v in res.items() if k not in ("webp", "jpeg", "data")}
    json_out["bytes"] = byte_len
    header = f"{res.get('width', '?')}×{res.get('height', '?')} saved: {saved_path} ({byte_len} B)"
    page = res.get("page") or ""
    text = f"{header}\n{page}" if page else header
    return json_out, text, 0


def _cmd_resize(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    pos = list(args.args or [])
    tid = args.tab
    if tid is None and len(pos) == 3:
        tid, w_s, h_s = pos
    elif len(pos) == 2:
        w_s, h_s = pos
    else:
        raise _UsageError("resize requires [tab_id] <width> <height>")
    try:
        w, h = float(w_s), float(h_s)
    except ValueError as exc:
        raise _UsageError("resize width and height must be numbers") from exc
    mobile: Optional[bool] = True if args.mobile else (False if args.desktop else None)
    res = client.resize(w, h, tab_id=tid, mobile=mobile)
    words = f"{res.get('width', w)}×{res.get('height', h)}" + (" as a phone" if res.get("mobile") else "")
    if res.get("reloaded"):
        words += ", reloaded"
    return res, words, 0


def _cmd_dialog(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tid = args.tab
    if args.accept and args.dismiss:
        raise _UsageError("dialog: pick either --accept or --dismiss, not both")
    if args.accept or args.dismiss or args.text is not None:
        accept_flag = not args.dismiss
        res = client.dialog(tab_id=tid, accept=accept_flag, text=args.text)
        return res, f"next dialog armed ({'accept' if accept_flag else 'dismiss'})", 0
    res = client.dialog(tab_id=tid)
    return res, sc.format_answer("dialogs", res), 0


def _cmd_upload(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    if not (args.ref or args.selector or args.match):
        raise _UsageError("upload requires --ref, --selector, or --match")
    if not args.paths:
        raise _UsageError("upload requires at least one file path")
    res = client.upload(
        args.paths,
        tab_id=args.tab,
        ref=args.ref,
        selector=args.selector,
        match=args.match,
    )
    return res, f"{res.get('files', len(args.paths))} file(s) ({res.get('into', 'uploaded')})", 0


def _cmd_act(client: sc.SearchClient, args: argparse.Namespace, state: Dict[str, Any]) -> Tuple[Any, str, int]:
    tokens = list(args.args or [])
    explicit_tab = args.tab
    if not tokens:
        raise _UsageError(
            "act requires [tab_id] <verb> [args...] "
            "(verbs: click, hover, fill, type, key, scroll, navigate, wait, sleep, drag)"
        )

    tid: Optional[str] = explicit_tab
    if tid is not None:
        verb = tokens[0].lower()
        rest = tokens[1:]
    elif tokens[0].lower() in ACT_VERBS:
        verb = tokens[0].lower()
        rest = tokens[1:]
    elif len(tokens) >= 2 and tokens[1].lower() in ACT_VERBS:
        tid = tokens[0]
        verb = tokens[1].lower()
        rest = tokens[2:]
    else:
        raise _UsageError(
            f"act: unknown verb {tokens[0]!r} "
            "(expected click, hover, fill, type, key, scroll, navigate, wait, sleep, drag)"
        )

    if verb in ("click", "double_click", "triple_click", "right_click"):
        ap = _ArgParser(prog=f"sweb act {verb}", add_help=False)
        ap.add_argument("--button", default={"double_click": "double", "triple_click": "triple", "right_click": "right"}.get(verb, "left"))
        ap.add_argument("--modifiers", "--mods", dest="modifiers", default=None)
        ap.add_argument("--selector", default=None)
        ap.add_argument("--match", default=None)
        ap.add_argument("--role", default=None)
        ap.add_argument("--nth", type=int, default=None)
        ap.add_argument("--norm", default=None)
        ap.add_argument("--observe", default=None)
        ap.add_argument("--no-settle", action="store_true")
        ap.add_argument("target", nargs="?")
        ns = ap.parse_args(rest)
        if not ns.target and not ns.selector and not ns.match and not ns.norm:
            raise _UsageError(f"act {verb} requires <ref|x,y>, --selector, --match, or --norm X,Y")
        kw: Dict[str, Any] = {
            "tab_id": tid,
            "button": ns.button,
            "modifiers": ns.modifiers,
            "role": ns.role,
            "nth": ns.nth,
            "observe": ns.observe,
        }
        if ns.no_settle:
            kw["settle"] = False
        if ns.selector:
            kw["selector"] = ns.selector
        if ns.match:
            kw["match"] = ns.match
        if ns.norm:
            kw["norm"] = _parse_csv_floats(ns.norm, 2, "--norm")
        if ns.target:
            kw.update(_parse_target(ns.target))
        res = client.click(**kw)
        return res, sc.format_answer("click", res, compact=True), 0

    if verb == "hover":
        ap = _ArgParser(prog="sweb act hover", add_help=False)
        ap.add_argument("--selector", default=None)
        ap.add_argument("--match", default=None)
        ap.add_argument("--role", default=None)
        ap.add_argument("--nth", type=int, default=None)
        ap.add_argument("--norm", default=None)
        ap.add_argument("--observe", default=None)
        ap.add_argument("target", nargs="?")
        ns = ap.parse_args(rest)
        if not ns.target and not ns.selector and not ns.match and not ns.norm:
            raise _UsageError("act hover requires <ref|x,y>, --selector, --match, or --norm X,Y")
        kw = {"tab_id": tid, "role": ns.role, "nth": ns.nth, "observe": ns.observe}
        if ns.selector:
            kw["selector"] = ns.selector
        if ns.match:
            kw["match"] = ns.match
        if ns.norm:
            kw["norm"] = _parse_csv_floats(ns.norm, 2, "--norm")
        if ns.target:
            kw.update(_parse_target(ns.target))
        res = client.hover(**kw)
        return res, sc.format_answer("hover", res, compact=True), 0

    if verb == "fill":
        selector: Optional[str] = None
        match_arg: Optional[str] = None
        role_arg: Optional[str] = None
        nth_arg: Optional[int] = None
        obs_arg: Optional[str] = None
        items: List[str] = []
        idx = 0
        while idx < len(rest):
            tok = rest[idx]
            if tok == "--":
                items.extend(rest[idx + 1:])
                break
            if tok == "--selector" and idx + 1 < len(rest):
                selector = rest[idx + 1]
                idx += 2
            elif tok.startswith("--selector="):
                selector = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--match" and idx + 1 < len(rest):
                match_arg = rest[idx + 1]
                idx += 2
            elif tok.startswith("--match="):
                match_arg = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--role" and idx + 1 < len(rest):
                role_arg = rest[idx + 1]
                idx += 2
            elif tok.startswith("--role="):
                role_arg = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--nth" and idx + 1 < len(rest):
                try:
                    nth_arg = int(rest[idx + 1])
                except ValueError as exc:
                    raise _UsageError(f"act fill --nth must be an integer, got {rest[idx + 1]!r}") from exc
                idx += 2
            elif tok.startswith("--nth="):
                raw_n = tok.split("=", 1)[1]
                try:
                    nth_arg = int(raw_n)
                except ValueError as exc:
                    raise _UsageError(f"act fill --nth must be an integer, got {raw_n!r}") from exc
                idx += 1
            elif tok == "--observe" and idx + 1 < len(rest):
                obs_arg = rest[idx + 1]
                idx += 2
            elif tok.startswith("--observe="):
                obs_arg = tok.split("=", 1)[1]
                idx += 1
            elif tok in ("--selector", "--match", "--role", "--nth", "--observe"):
                raise _UsageError(f"act fill {tok} requires a value")
            else:
                items.append(tok)
                idx += 1
        if selector or match_arg:
            if not items:
                raise _UsageError("act fill --selector/--match requires <value>")
            value = " ".join(items)
            res = client.fill(
                value,
                tab_id=tid,
                selector=selector,
                match=match_arg,
                role=role_arg,
                nth=nth_arg,
                observe=obs_arg,
            )
        else:
            if len(items) < 2:
                raise _UsageError("act fill requires <ref|selector> <value> (or --match/--selector)")
            target_info = _parse_target(items[0])
            value = " ".join(items[1:])
            if "coordinate" in target_info:
                raise _UsageError("act fill requires a ref or CSS selector, not coordinates")
            res = client.fill(
                value,
                tab_id=tid,
                ref=target_info.get("ref"),
                selector=target_info.get("selector"),
                role=role_arg,
                nth=nth_arg,
                observe=obs_arg,
            )
        return res, sc.format_answer("fill", res, compact=True), 0

    if verb == "type":
        ref_arg: Optional[str] = None
        sel_arg: Optional[str] = None
        match_arg_t: Optional[str] = None
        role_arg_t: Optional[str] = None
        nth_arg_t: Optional[int] = None
        obs_arg_t: Optional[str] = None
        keys_flag = False
        no_settle = False
        text_parts: List[str] = []
        idx = 0
        while idx < len(rest):
            tok = rest[idx]
            if tok == "--":
                text_parts.extend(rest[idx + 1:])
                break
            if tok == "--keys":
                keys_flag = True
                idx += 1
            elif tok == "--no-settle":
                no_settle = True
                idx += 1
            elif tok == "--ref":
                if idx + 1 >= len(rest):
                    raise _UsageError("act type --ref requires a ref")
                ref_arg = rest[idx + 1]
                idx += 2
            elif tok.startswith("--ref="):
                ref_arg = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--selector":
                if idx + 1 >= len(rest):
                    raise _UsageError("act type --selector requires a CSS selector")
                sel_arg = rest[idx + 1]
                idx += 2
            elif tok.startswith("--selector="):
                sel_arg = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--match":
                if idx + 1 >= len(rest):
                    raise _UsageError("act type --match requires a label")
                match_arg_t = rest[idx + 1]
                idx += 2
            elif tok.startswith("--match="):
                match_arg_t = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--role":
                if idx + 1 >= len(rest):
                    raise _UsageError("act type --role requires a role")
                role_arg_t = rest[idx + 1]
                idx += 2
            elif tok.startswith("--role="):
                role_arg_t = tok.split("=", 1)[1]
                idx += 1
            elif tok == "--nth":
                if idx + 1 >= len(rest):
                    raise _UsageError("act type --nth requires an integer")
                try:
                    nth_arg_t = int(rest[idx + 1])
                except ValueError as exc:
                    raise _UsageError(f"act type --nth must be an integer, got {rest[idx + 1]!r}") from exc
                idx += 2
            elif tok.startswith("--nth="):
                raw_n = tok.split("=", 1)[1]
                try:
                    nth_arg_t = int(raw_n)
                except ValueError as exc:
                    raise _UsageError(f"act type --nth must be an integer, got {raw_n!r}") from exc
                idx += 1
            elif tok == "--observe":
                if idx + 1 >= len(rest):
                    raise _UsageError("act type --observe requires a mode")
                obs_arg_t = rest[idx + 1]
                idx += 2
            elif tok.startswith("--observe="):
                obs_arg_t = tok.split("=", 1)[1]
                idx += 1
            else:
                text_parts.append(tok)
                idx += 1
        if not text_parts:
            raise _UsageError("act type requires <text>")
        kw_type: Dict[str, Any] = {
            "tab_id": tid,
            "ref": ref_arg,
            "selector": sel_arg,
            "match": match_arg_t,
            "role": role_arg_t,
            "nth": nth_arg_t,
            "keys": keys_flag,
            "observe": obs_arg_t,
        }
        if no_settle:
            kw_type["settle"] = False
        res = client.type(" ".join(text_parts), **kw_type)
        return res, sc.format_answer("type", res, compact=True), 0

    if verb == "key":
        repeat_arg: Optional[int] = None
        obs_arg_k: Optional[str] = None
        no_settle = False
        key_parts: List[str] = []
        idx = 0
        while idx < len(rest):
            tok = rest[idx]
            if tok == "--":
                key_parts.extend(rest[idx + 1:])
                break
            if tok == "--no-settle":
                no_settle = True
                idx += 1
            elif tok == "--repeat":
                if idx + 1 >= len(rest):
                    raise _UsageError("act key --repeat requires an integer")
                try:
                    repeat_arg = int(rest[idx + 1])
                except ValueError as exc:
                    raise _UsageError(f"act key --repeat must be an integer, got {rest[idx + 1]!r}") from exc
                idx += 2
            elif tok.startswith("--repeat="):
                raw_r = tok.split("=", 1)[1]
                try:
                    repeat_arg = int(raw_r)
                except ValueError as exc:
                    raise _UsageError(f"act key --repeat must be an integer, got {raw_r!r}") from exc
                idx += 1
            elif tok == "--observe":
                if idx + 1 >= len(rest):
                    raise _UsageError("act key --observe requires a mode")
                obs_arg_k = rest[idx + 1]
                idx += 2
            elif tok.startswith("--observe="):
                obs_arg_k = tok.split("=", 1)[1]
                idx += 1
            else:
                key_parts.append(tok)
                idx += 1
        if not key_parts:
            raise _UsageError("act key requires <keys>")
        kw_key: Dict[str, Any] = {"tab_id": tid, "repeat": repeat_arg, "observe": obs_arg_k}
        if no_settle:
            kw_key["settle"] = False
        res = client.key(" ".join(key_parts), **kw_key)
        return res, sc.format_answer("key", res, compact=True), 0

    if verb in ("scroll", "scroll_to"):
        ap = _ArgParser(prog=f"sweb act {verb}", add_help=False)
        ap.add_argument("--ref", default=None)
        ap.add_argument("--selector", default=None)
        ap.add_argument("--match", default=None)
        ap.add_argument("--role", default=None)
        ap.add_argument("--nth", type=int, default=None)
        ap.add_argument("--coordinate", default=None)
        ap.add_argument("--norm", default=None)
        ap.add_argument("--observe", default=None)
        ap.add_argument("items", nargs="*")
        ns = ap.parse_args(rest)
        coord = None
        if ns.coordinate:
            parsed = _parse_target(ns.coordinate)
            if "coordinate" not in parsed:
                raise _UsageError("--coordinate must be x,y")
            coord = parsed["coordinate"]
        norm_pt = _parse_csv_floats(ns.norm, 2, "--norm") if ns.norm else None
        if verb == "scroll_to":
            target_ref = ns.ref
            target_sel = ns.selector
            if ns.items and not target_ref and not target_sel and not ns.match:
                parsed = _parse_target(ns.items[0])
                target_ref = parsed.get("ref")
                target_sel = parsed.get("selector")
            res = client.scroll(
                tab_id=tid,
                ref=target_ref,
                selector=target_sel,
                match=ns.match,
                role=ns.role,
                nth=ns.nth,
                coordinate=coord,
                norm=norm_pt,
                observe=ns.observe,
            )
            return res, sc.format_answer("scroll", res, compact=True), 0
        if not ns.items:
            raise _UsageError("act scroll requires <up|down|left|right> [amount]")
        direction = ns.items[0].lower()
        if direction not in ("up", "down", "left", "right"):
            raise _UsageError(f"act scroll: invalid direction {ns.items[0]!r} (expected up|down|left|right)")
        amount: Optional[float] = None
        if len(ns.items) >= 2:
            try:
                amount = float(ns.items[1])
            except ValueError as exc:
                raise _UsageError(f"act scroll amount must be a number, got {ns.items[1]!r}") from exc
        res = client.scroll(
            tab_id=tid,
            direction=direction,
            amount=amount,
            ref=ns.ref,
            selector=ns.selector,
            match=ns.match,
            role=ns.role,
            nth=ns.nth,
            coordinate=coord,
            norm=norm_pt,
            observe=ns.observe,
        )
        return res, sc.format_answer("scroll", res, compact=True), 0

    if verb == "drag":
        ap = _ArgParser(prog="sweb act drag", add_help=False)
        ap.add_argument("--norm", default=None)
        ap.add_argument("--to-norm", default=None)
        ap.add_argument("--observe", default=None)
        ap.add_argument("--no-settle", action="store_true")
        ap.add_argument("points", nargs="*")
        ns = ap.parse_args(rest)
        kw = {"tab_id": tid, "observe": ns.observe}
        if ns.no_settle:
            kw["settle"] = False
        if ns.norm and ns.to_norm:
            kw["norm"] = _parse_csv_floats(ns.norm, 2, "--norm")
            kw["to_norm"] = _parse_csv_floats(ns.to_norm, 2, "--to-norm")
        else:
            if len(ns.points) != 2:
                raise _UsageError("act drag requires <from_ref|x,y> <to_ref|x,y> (or --norm/--to-norm)")
            src = _parse_target(ns.points[0])
            dst = _parse_target(ns.points[1])
            if "ref" in src:
                kw["ref"] = src["ref"]
            elif "coordinate" in src:
                kw["coordinate"] = src["coordinate"]
            else:
                raise _UsageError("act drag source must be a ref or x,y coordinate")
            if "ref" in dst:
                kw["to_ref"] = dst["ref"]
            elif "coordinate" in dst:
                kw["to_coordinate"] = dst["coordinate"]
            else:
                raise _UsageError("act drag destination must be a ref or x,y coordinate")
        res = client.drag(**kw)
        return res, sc.format_answer("drag", res, compact=True), 0

    if verb in ("navigate", "goto"):
        ap = _ArgParser(prog="sweb act navigate", add_help=False)
        ap.add_argument("--no-wait", action="store_true")
        ap.add_argument("--seconds", type=float, default=None)
        ap.add_argument("--observe", default=None)
        ap.add_argument("url", nargs="?")
        ns = ap.parse_args(rest)
        if not ns.url:
            raise _UsageError("act navigate requires <url>")
        if ns.seconds is not None and (not math.isfinite(ns.seconds) or ns.seconds < 0):
            raise _UsageError("act navigate --seconds must be a finite number >= 0")
        res = client.navigate(ns.url, tab_id=tid, wait=not ns.no_wait, seconds=ns.seconds, observe=ns.observe)
        return res, sc.format_answer("navigate", res), 0

    if verb == "sleep":
        if not rest:
            secs = 1.0
        else:
            try:
                secs = float(rest[0])
            except ValueError as exc:
                raise _UsageError(f"act sleep seconds must be numeric, got {rest[0]!r}") from exc
        if not math.isfinite(secs) or secs < 0:
            raise _UsageError("act sleep seconds must be a finite number >= 0")
        clamped = min(sc.MAX_SLEEP_SECONDS, secs)
        time.sleep(clamped)
        res = {"ok": True, "slept": clamped}
        return res, f"slept {clamped:g}s", 0

    if verb == "wait":
        ap = _ArgParser(prog="sweb act wait", add_help=False)
        ap.add_argument("--selector", default=None)
        ap.add_argument("--text", default=None)
        ap.add_argument("--url", default=None)
        ap.add_argument("--gone", action="store_true")
        ap.add_argument("--idle", action="store_true")
        ap.add_argument("--seconds", type=float, default=None)
        ap.add_argument("extra", nargs="*")
        ns = ap.parse_args(rest)
        if not ns.selector and not ns.text and not ns.url and not ns.idle:
            secs = ns.seconds
            if secs is None and ns.extra:
                try:
                    secs = float(ns.extra[0])
                except ValueError as exc:
                    raise _UsageError("act wait requires --selector, --text, --url, --idle, or --seconds N") from exc
            if secs is not None:
                if not math.isfinite(secs) or secs < 0:
                    raise _UsageError("act wait seconds must be a finite number >= 0")
                clamped = min(sc.MAX_SLEEP_SECONDS, secs)
                time.sleep(clamped)
                return {"ok": True, "slept": clamped}, f"slept {clamped:g}s", 0
        if ns.seconds is not None and (not math.isfinite(ns.seconds) or ns.seconds < 0):
            raise _UsageError("act wait --seconds must be a finite number >= 0")
        res = client.wait_for(
            tab_id=tid,
            selector=ns.selector,
            text=ns.text,
            url=ns.url,
            gone=ns.gone,
            idle=ns.idle,
            seconds=ns.seconds,
        )
        return res, sc.format_answer("wait", res, compact=True), 0

    if verb == "focus":
        ap = _ArgParser(prog="sweb act focus", add_help=False)
        ap.add_argument("--selector", default=None)
        ap.add_argument("--match", default=None)
        ap.add_argument("--role", default=None)
        ap.add_argument("--nth", type=int, default=None)
        ap.add_argument("target", nargs="?")
        ns = ap.parse_args(rest)
        if not ns.target and not ns.selector and not ns.match:
            raise _UsageError("act focus requires <ref|selector>, --selector, or --match")
        req: Dict[str, Any] = {"do": "a.focus"}
        if tid or client.current_tab:
            req["id"] = tid or client.current_tab
        if ns.selector:
            req["selector"] = ns.selector
        if ns.match:
            req["match"] = ns.match
        if ns.role:
            req["role"] = ns.role
        if ns.nth is not None:
            req["nth"] = ns.nth
        if ns.target:
            req.update(_parse_target(ns.target))
        res = client.ask(req)
        return res, sc.format_answer("focus", res, compact=True), 0

    raise _UsageError(f"act: unsupported verb {verb!r}")


# MARK: - Parser Construction


def _add_browse_options(p: argparse.ArgumentParser, *, include_keep_open: bool = False) -> None:
    p.add_argument("--read", action="store_true", help="Return interactive elements with refs (default)")
    p.add_argument("--text", action="store_true", help="Return article/body text")
    p.add_argument("--reader", action="store_true", help="Return cleaned Markdown reader text")
    p.add_argument("--js", metavar="EXPR", default=None, help="Evaluate JS expression in page world")
    p.add_argument("--audit", action="store_true", help="Concurrent read + console errors + failed network requests")
    p.add_argument("--all", action="store_true", help="Include non-interactive labeled elements (filter=all)")
    p.add_argument("--viewport", action="store_true", help="Omit (offscreen) elements")
    p.add_argument("--compact", action="store_true", help="Compact viewport snapshot without coordinates")
    p.add_argument("--no-coords", action="store_true", help="Omit @x,y coordinates in read output")
    p.add_argument("--selector", metavar="CSS", default=None, help="Scope read to CSS selector")
    p.add_argument("--mobile", action="store_true", help="Emulate iPhone viewport (390x844) + mobile UA")
    p.add_argument("--private", action="store_true", help="Isolated ephemeral cookie store (signed out)")
    if include_keep_open:
        p.add_argument("--keep-open", action="store_true", help="Keep tab open and save as active tab")
    p.add_argument("--wait-sel", metavar="CSS", default=None, help="Wait for CSS selector before extracting")
    p.add_argument("--wait-text", metavar="TEXT", default=None, help="Wait for text on page before extracting")
    p.add_argument("--idle", action="store_true", help="Wait for page load + network quiet before extracting")
    p.add_argument("--wait-sec", type=float, default=None, help="Wait timeout/delay in seconds")
    p.add_argument("--max", type=int, default=None, help="Max elements for read")
    p.add_argument("--max-chars", type=int, default=None, help="Max characters for output")


def build_parser() -> _ArgParser:
    parser = _ArgParser(
        prog="sweb",
        description=(
            "Fast zero-schema CLI for Search's bench.sock (`a.*` protocol). "
            "Global flags (--socket, --world, --timeout, --json, --spill-threshold, "
            "--no-spill, --state-file) work before or after the subcommand."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Examples:\n"
            "  sweb fetch https://example.com --reader\n"
            "  sweb fetch http://localhost:3000 --audit --idle\n"
            "  sweb multi https://a.com https://b.com --text --workers 4\n"
            "  sweb flow --open https://example.com --auto-close --observe diff --steps '[{\"do\":\"click\",\"match\":\"More\"}]'\n"
            "  sweb open https://example.com && sweb read --compact && sweb act click --match Submit --observe diff\n"
        ),
    )
    # Listed in root help; extracted flexibly from any position before parse_args.
    parser.add_argument("--socket", metavar="PATH", default=None, help="Explicit bench.sock path")
    parser.add_argument("--world", metavar="NAME", default=None, help="Target Search world (e.g. test)")
    parser.add_argument("--timeout", metavar="SEC", type=float, default=None, help="Socket timeout in seconds")
    parser.add_argument("--json", action="store_true", help="Emit machine-readable JSON on stdout")
    parser.add_argument(
        "--spill-threshold",
        metavar="N",
        type=int,
        default=DEFAULT_SPILL_THRESHOLD,
        help=f"Spill non-JSON output > N chars to /tmp (default {DEFAULT_SPILL_THRESHOLD})",
    )
    parser.add_argument("--no-spill", action="store_true", help="Never spill large text output to /tmp")
    parser.add_argument("--state-file", metavar="PATH", default=None, help="Override per-world session state JSON")

    sub = parser.add_subparsers(dest="command", metavar="COMMAND")

    # fetch
    p_fetch = sub.add_parser("fetch", help="One-shot open -> wait -> extract -> auto-close")
    p_fetch.add_argument("url", help="URL to open")
    _add_browse_options(p_fetch, include_keep_open=True)
    p_fetch.set_defaults(handler=_cmd_fetch)

    # multi
    p_multi = sub.add_parser("multi", help="Parallel multi-URL fetch across concurrent tabs")
    p_multi.add_argument("urls", nargs="*", help="URLs to fetch concurrently")
    p_multi.add_argument("--urls-file", metavar="PATH", default=None, help="Read URLs (one per line; '-' for stdin)")
    p_multi.add_argument(
        "--workers",
        type=int,
        default=6,
        help=f"Concurrent tab workers (max {sc.MAX_PARALLEL_WORKERS}, default 6)",
    )
    _add_browse_options(p_multi, include_keep_open=False)
    p_multi.set_defaults(handler=_cmd_multi)

    # flow
    p_flow = sub.add_parser("flow", help="Execute a multi-step JSON batch in one call")
    p_flow.add_argument("--tab", metavar="ID", default=None, help="Target tab ID")
    p_flow.add_argument("--open", dest="open_url", metavar="URL", default=None, help="Prepend open step for URL")
    p_flow.add_argument("--private", action="store_true", help="Open tab in private cookie store (with --open)")
    p_flow.add_argument("--mobile", action="store_true", help="Open tab in mobile viewport (with --open)")
    p_flow.add_argument("--close", action="store_true", help="Append guaranteed close step")
    p_flow.add_argument("--auto-close", action="store_true", help="Close opened tab automatically on exit or error")
    p_flow.add_argument(
        "--observe",
        choices=("none", "diff", "viewport", "all", "text", "reader", "audit", "shot", "capture"),
        default=None,
        help="Attach trailing page observation to batch response",
    )
    p_flow.add_argument("--step-timeout", type=float, default=None, help="Per-step timeout in seconds")
    p_flow.add_argument("--steps", metavar="JSON", default=None, help="Inline JSON array/object of steps")
    p_flow.add_argument("--file", metavar="PATH", default=None, help="JSON file of steps ('-' for stdin)")
    p_flow.add_argument(
        "--output",
        choices=("compact", "last", "all", "errors"),
        default="compact",
        help="Batch output verbosity (default compact)",
    )
    p_flow.add_argument("--continue-on-error", action="store_true", help="Keep running subsequent steps after an error")
    p_flow.add_argument(
        "--no-settle",
        action="store_true",
        help="Skip 120ms post-action settle delay on click/type/key/drag steps",
    )
    p_flow.set_defaults(handler=_cmd_flow)

    # tabs
    p_tabs = sub.add_parser("tabs", help="List accessible tabs")
    p_tabs.set_defaults(handler=_cmd_tabs)

    # open
    p_open = sub.add_parser("open", help="Open a new bench tab and store as active tab")
    p_open.add_argument("url", nargs="?", default=None, help="URL to open (default about:blank)")
    p_open.add_argument("--private", action="store_true", help="Isolated ephemeral cookie store")
    p_open.add_argument("--mobile", action="store_true", help="Phone viewport (390x844) + iPhone UA")
    p_open.add_argument("--show", action="store_true", help="Bring tab to front (needs 'Your tabs too')")
    p_open.add_argument("--no-wait", action="store_true", help="Return immediately without waiting for load")
    p_open.add_argument("--seconds", type=float, default=None, help="Load wait timeout in seconds")
    p_open.set_defaults(handler=_cmd_open)

    # close
    p_close = sub.add_parser("close", help="Close a bench tab (default: active tab)")
    p_close.add_argument("tab_id", nargs="?", default=None, help="Tab ID to close")
    p_close.add_argument("--tab", metavar="ID", default=None, help="Tab ID to close")
    p_close.set_defaults(handler=_cmd_close)

    # show
    p_show = sub.add_parser("show", help="Bring a tab to the front")
    p_show.add_argument("tab_id", nargs="?", default=None, help="Tab ID to show")
    p_show.add_argument("--tab", metavar="ID", default=None, help="Tab ID to show")
    p_show.set_defaults(handler=_cmd_show)

    # read
    p_read = sub.add_parser("read", help="List page elements with refs (supports cross-call --diff)")
    p_read.add_argument("tab_id", nargs="?", default=None, help="Tab ID")
    p_read.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_read.add_argument("--all", action="store_true", help="Include non-interactive labeled elements")
    p_read.add_argument("--diff", action="store_true", help="Return delta vs previous snapshot for this tab")
    p_read.add_argument("--viewport", action="store_true", help="Omit (offscreen) elements")
    p_read.add_argument("--compact", action="store_true", help="Compact viewport snapshot without coordinates")
    p_read.add_argument("--no-coords", action="store_true", help="Omit @x,y coordinates")
    p_read.add_argument("--selector", metavar="CSS", default=None, help="Scope read to CSS selector")
    p_read.add_argument("--ref", metavar="REF", default=None, help="Scope read under element ref")
    p_read.add_argument("--max", type=int, default=None, help="Max elements")
    p_read.set_defaults(handler=_cmd_read)

    # find
    p_find = sub.add_parser("find", help="Find elements by text/label/role")
    p_find.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_find.add_argument("--max", type=int, default=None, help="Max matching elements")
    p_find.add_argument("args", nargs="+", metavar="[tab_id] query", help="Optional tab ID followed by query")
    p_find.set_defaults(handler=_cmd_find)

    # text
    p_text = sub.add_parser("text", help="Extract article/body text")
    p_text.add_argument("tab_id", nargs="?", default=None, help="Tab ID")
    p_text.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_text.add_argument("--ref", metavar="REF", default=None, help="Extract text under element ref")
    p_text.add_argument("--reader", action="store_true", help="Cleaned Markdown reader extraction")
    p_text.add_argument("--max-chars", type=int, default=None, help="Max characters to return")
    p_text.set_defaults(handler=_cmd_text)

    # js
    p_js = sub.add_parser("js", help="Evaluate JavaScript in the page's own world")
    p_js.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_js.add_argument("--max-chars", type=int, default=None, help="Max characters to return")
    p_js.add_argument("args", nargs="+", metavar="[tab_id] code", help="Optional tab ID followed by JS code")
    p_js.set_defaults(handler=_cmd_js)

    # act
    p_act = sub.add_parser(
        "act",
        help="Single-action helper: click, hover, fill, type, key, scroll, navigate, wait, sleep, drag, focus",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Act verbs:\n"
            "  sweb act [tab_id] click <ref|x,y>|--match LABEL|--norm X,Y [--button left|double|triple|right] [--observe diff]\n"
            "  sweb act [tab_id] hover <ref|x,y>|--match LABEL|--norm X,Y [--observe diff]\n"
            "  sweb act [tab_id] fill <ref|selector> <value> | --match LABEL <value> [--observe diff]\n"
            "  sweb act [tab_id] type <text> [--ref R|--match LABEL] [--keys] [--no-settle] [--observe diff]\n"
            "  sweb act [tab_id] key <keys> [--repeat N] [--no-settle] [--observe diff]\n"
            "  sweb act [tab_id] drag <from_ref|x,y> <to_ref|x,y> | --norm X,Y --to-norm X,Y [--observe diff]\n"
            "  sweb act [tab_id] scroll <up|down|left|right> [amount] [--ref R|--match LABEL|--norm X,Y] [--observe diff]\n"
            "  sweb act [tab_id] navigate <url> [--no-wait] [--seconds N] [--observe diff]\n"
            "  sweb act [tab_id] wait [--selector S|--text T|--url U|--gone|--idle|--seconds N]\n"
            "  sweb act [tab_id] focus <ref|selector>|--match LABEL\n"
        ),
    )
    p_act.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_act.add_argument("args", nargs=argparse.REMAINDER, metavar="[tab_id] verb [args...]", help="Action verb and arguments")
    p_act.set_defaults(handler=_cmd_act)

    # console
    p_con = sub.add_parser("console", help="Read page console messages and uncaught errors")
    p_con.add_argument("tab_id", nargs="?", default=None, help="Tab ID")
    p_con.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_con.add_argument("--errors", action="store_true", help="Errors and exceptions only")
    p_con.add_argument("--pattern", metavar="RE", default=None, help="Regex filter on message text")
    p_con.add_argument("--limit", type=int, default=100, help="Last N messages (default 100)")
    p_con.add_argument("--clear", action="store_true", help="Clear buffer after reading")
    p_con.set_defaults(handler=_cmd_console)

    # network
    p_net = sub.add_parser("network", help="Read page network requests and failures")
    p_net.add_argument("tab_id", nargs="?", default=None, help="Tab ID")
    p_net.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_net.add_argument("--failed", action="store_true", help="4xx, 5xx, and failed requests only")
    p_net.add_argument("--pattern", metavar="RE", default=None, help="Regex filter on URL")
    p_net.add_argument("--limit", type=int, default=100, help="Last N requests (default 100)")
    p_net.add_argument("--clear", action="store_true", help="Clear buffer after reading")
    p_net.set_defaults(handler=_cmd_network)

    # shot
    p_shot = sub.add_parser("shot", help="Save a JPEG/WebP screenshot to disk (pull-model)")
    p_shot.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_shot.add_argument("--scale", type=float, default=0.5, help="Scale 0.1-1.0 (default 0.5)")
    p_shot.add_argument("--quality", type=float, default=0.75, help="Image quality 0.1-1.0 (default 0.75)")
    p_shot.add_argument("--max-dim", type=int, default=None, help="Clamp longest edge in px (e.g. 1280)")
    p_shot.add_argument("--webp", action="store_true", help="Encode as WebP instead of JPEG")
    p_shot.add_argument("--som", "--annotate", dest="som", action="store_true", help="Overlay [rN] Set-of-Mark badges")
    p_shot.add_argument("--ref", metavar="REF", default=None, help="Capture just one element ref")
    p_shot.add_argument("--selector", metavar="CSS", default=None, help="Capture element matching CSS selector")
    p_shot.add_argument("--match", metavar="LABEL", default=None, help="Capture element matching label/text")
    p_shot.add_argument("--region-norm", metavar="X0,Y0,X1,Y1", default=None, help="Crop normalized 0..1000 box")
    p_shot.add_argument("args", nargs="*", metavar="[tab_id] [path]", help="Optional tab ID and/or output image path")
    p_shot.set_defaults(handler=_cmd_shot)

    # capture (alias: som)
    p_cap = sub.add_parser("capture", aliases=["som"], help="Atomic Set-of-Mark screenshot + compact DOM snapshot")
    p_cap.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_cap.add_argument("--scale", type=float, default=0.5, help="Scale 0.1-1.0 (default 0.5)")
    p_cap.add_argument("--quality", type=float, default=0.7, help="Image quality 0.1-1.0 (default 0.7)")
    p_cap.add_argument("--max-dim", type=int, default=1280, help="Clamp longest edge in px (default 1280)")
    p_cap.add_argument("--webp", action="store_true", help="Encode as WebP")
    p_cap.add_argument("--no-som", action="store_true", help="Disable [rN] badge overlay")
    p_cap.add_argument("--all", dest="all_elements", action="store_true", help="Include offscreen elements")
    p_cap.add_argument("--coords", action="store_true", help="Include @x,y coordinates in DOM text")
    p_cap.add_argument("args", nargs="*", metavar="[tab_id] [path]", help="Optional tab ID and/or output image path")
    p_cap.set_defaults(handler=_cmd_capture)

    # resize
    p_resize = sub.add_parser("resize", help="Resize a tab viewport (optional --mobile/--desktop)")
    p_resize.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_resize.add_argument("--mobile", action="store_true", help="Emulate mobile user-agent")
    p_resize.add_argument("--desktop", action="store_true", help="Restore desktop user-agent")
    p_resize.add_argument("args", nargs="+", metavar="[tab_id] width height", help="Optional tab ID, width, height")
    p_resize.set_defaults(handler=_cmd_resize)

    # dialog
    p_dlg = sub.add_parser("dialog", help="List recent dialogs or arm next alert/confirm/prompt response")
    p_dlg.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_dlg.add_argument("--accept", action="store_true", help="Accept next dialog")
    p_dlg.add_argument("--dismiss", action="store_true", help="Dismiss next dialog")
    p_dlg.add_argument("--text", metavar="STR", default=None, help="Prompt reply text")
    p_dlg.set_defaults(handler=_cmd_dialog)

    # upload
    p_up = sub.add_parser("upload", help="Attach local files to a file input")
    p_up.add_argument("--tab", metavar="ID", default=None, help="Tab ID")
    p_up.add_argument("--ref", metavar="REF", default=None, help="Target element ref")
    p_up.add_argument("--selector", metavar="CSS", default=None, help="Target CSS selector")
    p_up.add_argument("--match", metavar="LABEL", default=None, help="Target element label")
    p_up.add_argument("paths", nargs="+", metavar="PATH", help="Local file path(s) to upload")
    p_up.set_defaults(handler=_cmd_upload)

    return parser


def _configure_stdio() -> None:
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        reconf = getattr(stream, "reconfigure", None)
        if callable(reconf):
            try:
                reconf(encoding="utf-8")
            except Exception:
                pass


def main(argv: Optional[Sequence[str]] = None) -> int:
    _configure_stdio()
    raw_argv = list(sys.argv[1:] if argv is None else argv)

    parser = build_parser()
    if not raw_argv:
        parser.print_help(sys.stderr)
        return 2

    try:
        gopts, rest = _extract_global_flags(raw_argv)
        output_explicit = any(
            t == "--output" or t.startswith("--output=") for t in rest
        )
        # Handle `act --help` / `act -h` cleanly because REMAINDER absorbs trailing flags
        if len(rest) >= 2 and rest[0] == "act" and rest[1] in ("-h", "--help"):
            parser.parse_args(["act", "--help"])
            return 0
        args = parser.parse_args(rest)
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 0
        return code
    except _UsageError as exc:
        sys.stderr.write(f"usage error: {exc}\n")
        return 2

    if not getattr(args, "command", None):
        parser.print_help(sys.stderr)
        return 2

    args.output_explicit = output_explicit

    state_path = (
        gopts["state_file"]
        or os.environ.get("SWEB_STATE_FILE", "").strip()
        or default_state_path(gopts["world"])
    )
    state = load_state(state_path)

    client_kwargs: Dict[str, Any] = {
        "world": gopts["world"],
        "socket_path": gopts["socket"],
        "keepalive": args.command in ("flow", "multi", "fetch"),
    }
    if gopts["timeout"] is not None:
        client_kwargs["timeout"] = gopts["timeout"]
    client = sc.SearchClient(**client_kwargs)
    _hydrate_client_from_state(client, state)

    try:
        data, text, exit_code = args.handler(client, args, state)
    except _UsageError as exc:
        sys.stderr.write(f"usage error: {exc}\n")
        return 2
    except sc.Refused as exc:
        prev_tid = state.get("tab_id")
        if prev_tid and client.current_tab is None and str(exc).startswith("no tab"):
            err_tail = str(exc)[len("no tab"):].strip(" :")
            if not err_tail or err_tail == prev_tid or prev_tid.startswith(err_tail):
                state["tab_id"] = None
                try:
                    save_state(state_path, state)
                except OSError:
                    pass
        sys.stderr.write(f"error: {exc}\n")
        return 1
    except KeyboardInterrupt:
        sys.stderr.write("error: interrupted\n")
        return 130
    except Exception as exc:
        sys.stderr.write(f"error: {exc}\n")
        return 1
    finally:
        client.close_pool()

    _sync_state_from_client(client, state)
    try:
        save_state(state_path, state)
    except OSError:
        # State persistence should never fail an otherwise successful command
        pass

    _emit(
        data,
        text,
        as_json=gopts["json"],
        spill_threshold=gopts["spill_threshold"],
        no_spill=gopts["no_spill"],
    )
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
