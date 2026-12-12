#!/usr/bin/env python3
"""Live end-to-end WebKit verification of Phase 2 Swift + MCP optimizations.

Launches an isolated `SEARCH_PROBE=phase2verify` instance of `build/Search.app`
(never touching `/Applications/Search.app` or user browser data) against a local
stdlib HTTP test server on `127.0.0.1:0` and verifies all Phase 2 Swift features
plus the actual bundled `Contents/Resources/search_mcp.py`.

Usage:
    python3 mcp/tests/live_swift_verify.py [build/Search.app]

NOT named `test_*.py` so `unittest discover -p 'test_*.py'` stays strictly headless.
"""

from __future__ import annotations

import base64
import http.server
import json
import os
import queue
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from typing import Any, Dict, List, Optional, Tuple

_TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
_MCP_DIR = os.path.dirname(_TESTS_DIR)
_REPO_ROOT = os.path.dirname(_MCP_DIR)
if _MCP_DIR not in sys.path:
    sys.path.insert(0, _MCP_DIR)

import search_client as sc  # noqa: E402

WORLD = "phase2verify"
SUITE = f"com.officecommun.search.test.{WORLD}"
FOLDER = os.path.expanduser(f"~/Library/Application Support/Search ({WORLD})")
SOCKET = os.path.join(FOLDER, "bench.sock")

failures: List[str] = []


def check(label: str, ok: bool, detail: str = "") -> None:
    suffix = f" — {detail}" if detail else ""
    mark = "  ok   " if ok else "  FAIL "
    print(f"{mark}{label}{suffix}", flush=True)
    if not ok:
        failures.append(f"{label}{suffix}")


# MARK: - Local Deterministic HTTP Test Server


class _FixtureHandler(http.server.BaseHTTPRequestHandler):
    server_port: int = 0

    def log_message(self, *args: Any) -> None:
        pass

    def do_GET(self) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/slow":
            delay = min(5.0, max(0.0, float(qs.get("delay", ["1.5"])[0])))
            time.sleep(delay)
            body = "<!doctype html><title>Slow</title><p>Slow loaded</p>"
        elif path == "/static":
            n = qs.get("n", qs.get("p", ["0"]))[0]
            body = (
                f"<!doctype html><title>Static {n}</title>"
                "<div id='box'>"
                "<button id='inside-btn'>Inside Box</button>"
                "<input id='inside-input' placeholder='Inside Input'>"
                "</div>"
                "<div id='outside'>"
                "<button id='outside-btn'>Outside Box</button>"
                "</div>"
                "<div id='section2' style='margin-top:800px'>Section 2</div>"
            )
        elif path == "/dynamic":
            el_id = qs.get("id", ["late"])[0]
            el_text = qs.get("text", ["READY_NOW"])[0]
            body = (
                "<!doctype html><title>Dynamic</title>"
                "<div id='root'>Loading...</div>"
                "<script>"
                "setTimeout(function(){"
                "  var d = document.createElement('div');"
                f"  d.id = {json.dumps(el_id)};"
                f"  d.textContent = {json.dumps(el_text)};"
                "  document.body.appendChild(d);"
                "}, 80);"
                "</script>"
            )
        elif path == "/framed":
            body = (
                "<!doctype html><title>Framed</title>"
                "<p>Outer page</p>"
                f"<iframe src='http://localhost:{self.server.server_port}/inner' width='320' height='120'></iframe>"
            )
        elif path == "/inner":
            body = "<!doctype html><title>Inner</title><button id='inner-btn'>Frame Button</button>"
        elif path == "/form":
            body = (
                "<!doctype html><title>Form</title>"
                "<input id='q' placeholder='Query'>"
                "<button id='btn1' onclick='window.__clicks=(window.__clicks||0)+1'>Click Me</button>"
                "<script>window.__clicks=0;</script>"
            )
        else:
            body = "<!doctype html><title>Not Found</title><p>404</p>"

        data = body.encode("utf-8")
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            pass


# MARK: - Isolated Search.app Lifecycle


def _defaults(*args: str) -> None:
    subprocess.run(["defaults", *args], capture_output=True, check=False)


def _listening() -> bool:
    try:
        sc.ask_socket(SOCKET, {"do": "a.tabs"}, timeout=2.0, auto_launch=False, world=WORLD)
        return True
    except Exception:
        return False


def _launch_app(app_path: str) -> subprocess.Popen[bytes]:
    binary = os.path.join(app_path, "Contents", "MacOS", "Search")
    if not os.path.exists(binary):
        raise SystemExit(f"Search binary not found at {binary}")
    env = dict(os.environ, SEARCH_PROBE=WORLD)
    env.pop("SEARCH_CONSENT", None)
    proc = subprocess.Popen(
        [binary],
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    deadline = time.monotonic() + 25.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise SystemExit(f"Search exited early with code {proc.returncode}")
        if os.path.exists(SOCKET) and _listening():
            return proc
        time.sleep(0.15)
    proc.terminate()
    raise SystemExit(f"Timed out waiting for isolated probe socket {SOCKET}")


def _quit_app(proc: Optional[subprocess.Popen[bytes]]) -> None:
    if proc is None:
        return
    try:
        proc.terminate()
        proc.wait(timeout=8.0)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=3.0)
    except Exception:
        pass


# MARK: - Bundled MCP Stdio Helper


class _BundledMcp:
    def __init__(self, script_path: str, screenshot_dir: str) -> None:
        self.script_path = script_path
        self.screenshot_dir = screenshot_dir
        self.proc: Optional[subprocess.Popen[str]] = None
        self._q: "queue.Queue[Optional[str]]" = queue.Queue()
        self._reader: Optional[threading.Thread] = None
        self._stderr: List[str] = []
        self._err_reader: Optional[threading.Thread] = None

    def __enter__(self) -> "_BundledMcp":
        env = dict(os.environ)
        env["SEARCH_WORLD"] = WORLD
        env["SEARCH_PROBE"] = WORLD
        env["SEARCH_SOCKET"] = SOCKET
        env["SEARCH_SCREENSHOT_DIR"] = self.screenshot_dir
        env["SEARCH_MCP_FROM"] = "phase2verify"
        env["PYTHONUNBUFFERED"] = "1"
        self.proc = subprocess.Popen(
            [sys.executable, self.script_path],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
        )

        def _pump_out() -> None:
            assert self.proc and self.proc.stdout
            try:
                for line in self.proc.stdout:
                    self._q.put(line)
            finally:
                self._q.put(None)

        def _pump_err() -> None:
            assert self.proc and self.proc.stderr
            for line in self.proc.stderr:
                self._stderr.append(line)

        self._reader = threading.Thread(target=_pump_out, daemon=True)
        self._reader.start()
        self._err_reader = threading.Thread(target=_pump_err, daemon=True)
        self._err_reader.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self.proc is not None:
            try:
                if self.proc.stdin and not self.proc.stdin.closed:
                    self.proc.stdin.close()
            except Exception:
                pass
            try:
                self.proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2.0)
            for p in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                if p and not p.closed:
                    try:
                        p.close()
                    except Exception:
                        pass
        if self._reader:
            self._reader.join(timeout=1.0)
        if self._err_reader:
            self._err_reader.join(timeout=1.0)

    def rpc(self, method: str, params: Optional[Dict[str, Any]] = None, mid: int = 1, timeout: float = 20.0) -> Dict[str, Any]:
        assert self.proc and self.proc.stdin
        msg: Dict[str, Any] = {"jsonrpc": "2.0", "id": mid, "method": method}
        if params is not None:
            msg["params"] = params
        self.proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        try:
            line = self._q.get(timeout=timeout)
        except queue.Empty as exc:
            raise TimeoutError(f"Bundled MCP timed out on {method}; stderr={''.join(self._stderr)!r}") from exc
        if line is None:
            raise EOFError(f"Bundled MCP exited early on {method}; stderr={''.join(self._stderr)!r}")
        return json.loads(line)


# MARK: - Verification Suite


def run_verifications(app_path: str, base_url: str) -> None:
    client = sc.SearchClient(socket_path=SOCKET, auto_launch=False, world=WORLD)

    # 1. Agent.page JS cache + iframe pruning (with real cross-origin frame check)
    print("\n[1] Agent.page JS cache & iframe pruning")
    tab = client.open(f"{base_url}/static?n=cache")
    tid = tab["id"]
    try:
        first_read = client.read(tab_id=tid)["page"]
        warm_read_ms: List[float] = []
        for _ in range(10):
            t0 = time.perf_counter()
            r = client.read(tab_id=tid)["page"]
            warm_read_ms.append((time.perf_counter() - t0) * 1000.0)
            assert r == first_read, "stable refs/read output mismatch"
        warm_find_ms: List[float] = []
        for _ in range(5):
            t0 = time.perf_counter()
            f = client.find("Inside Box", tab_id=tid)
            warm_find_ms.append((time.perf_counter() - t0) * 1000.0)
            assert any("Inside Box" in line for line in f.get("found") or [])
        med_read = statistics.median(warm_read_ms)
        med_find = statistics.median(warm_find_ms)
        check(
            "warm a.read & a.find stable refs with JS cache",
            med_read < 50.0 and med_find < 50.0,
            f"read p50={med_read:.2f}ms, find p50={med_find:.2f}ms",
        )

        # Cross-origin iframe still read when iframes exist
        client.navigate(f"{base_url}/framed", tab_id=tid)
        framed_page = client.read(tab_id=tid)["page"]
        check(
            "cross-origin iframe read preserved (f1.* ref)",
            "Frame Button" in framed_page and "f1." in framed_page,
            f"len={len(framed_page)}",
        )
        # Re-bootstrap cleanly after navigating back to non-framed page
        client.navigate(f"{base_url}/static?n=afterframe", tab_id=tid)
        back_page = client.read(tab_id=tid)["page"]
        check("post-navigation JS cache re-bootstrap works", "Inside Box" in back_page)
    finally:
        client.close(tid)

    # 2. a.read(selector="#box") scoping & missing selector error
    print("\n[2] a.read(selector=...)")
    tab = client.open(f"{base_url}/static?n=sel")
    tid = tab["id"]
    try:
        scoped = client.read(tab_id=tid, selector="#box")["page"]
        check(
            "a.read(selector='#box') includes #box and excludes #outside",
            "Inside Box" in scoped and "Inside Input" in scoped and "Outside Box" not in scoped,
            scoped.replace("\n", " | ")[:160],
        )
        # Exercise native Swift snapshots directly so client fallback cannot mask a regression.
        read = {"do": "a.read", "id": tid, "coords": False}
        baseline = client.ask(read)["page"]
        client.ask(dict(read, max=1))
        after_limit = client.ask(dict(read, diff=True))
        check("limited reads preserve the full-page baseline", after_limit.get("unchanged") is True)
        inside = next(line for line in baseline.splitlines() if "Inside Box" in line)
        client.ask(dict(read, ref=inside.split("]", 1)[0].lstrip("[")))
        after_ref = client.ask(dict(read, diff=True))
        check("subtree reads preserve the full-page baseline", after_ref.get("unchanged") is True)
        client.js("document.body.prepend(document.getElementById('outside')); true", tab_id=tid)
        reordered = client.ask(dict(read, diff=True))
        page = reordered.get("page", "")
        check("reordered elements return the new page in DOM order",
              reordered.get("unchanged") is False and "Outside Box" in page
              and "Inside Box" in page and page.index("Outside Box") < page.index("Inside Box"))
        missing_reply = client.ask({"do": "a.read", "id": tid, "selector": "#does-not-exist"}, check_ok=False)
        check(
            "a.read(selector='#does-not-exist') returns clean error",
            "error" in missing_reply,
            str(missing_reply)[:120],
        )
    finally:
        client.close(tid)

    # 3. Native a.batch open tab-ID carry-over + settle: false vs settle: true
    print("\n[3] Native a.batch tab-ID carry-over & settle: false savings")
    before_tabs = len(client.tabs().get("tabs") or [])
    raw_batch = client.ask(
        {
            "do": "a.batch",
            "steps": [
                {"do": "a.open", "url": f"{base_url}/static?n=nativebatch"},
                {"do": "a.read"},
                {"do": "a.close"},
            ],
        },
        check_ok=False,
    )
    after_tabs = len(client.tabs().get("tabs") or [])
    res_list = raw_batch.get("results") or []
    check(
        "raw single a.batch [a.open, a.read, a.close] carries tab ID & cleans up",
        len(res_list) == 3
        and "error" not in raw_batch
        and all("error" not in r for r in res_list)
        and "Inside Box" in str(res_list[1].get("page", ""))
        and after_tabs == before_tabs,
        f"results={len(res_list)}, tabs {before_tabs}->{after_tabs}",
    )

    tab = client.open(f"{base_url}/form")
    tid = tab["id"]
    try:
        t0 = time.perf_counter()
        client.execute_batch([{"do": "click", "selector": "#btn1"} for _ in range(4)], tab_id=tid, settle=True)
        t_settle_true_ms = (time.perf_counter() - t0) * 1000.0
        clicks_true = client.js("window.__clicks", tab_id=tid).get("value")

        client.js("window.__clicks = 0", tab_id=tid)
        t0 = time.perf_counter()
        client.execute_batch([{"do": "click", "selector": "#btn1"} for _ in range(4)], tab_id=tid, settle=False)
        t_settle_false_ms = (time.perf_counter() - t0) * 1000.0
        clicks_false = client.js("window.__clicks", tab_id=tid).get("value")

        saved_ms = t_settle_true_ms - t_settle_false_ms
        check(
            "4x a.click settle:false saves >= 300ms vs settle:true",
            clicks_true == 4 and clicks_false == 4 and saved_ms >= 300.0,
            f"true={t_settle_true_ms:.1f}ms ({clicks_true} clicks), false={t_settle_false_ms:.1f}ms ({clicks_false} clicks), saved={saved_ms:.1f}ms",
        )
    finally:
        client.close(tid)

    # 4. a.wait MutationObserver (selector & text, each on a fresh tab with unique DOM insert)
    print("\n[4] a.wait MutationObserver (selector & text)")
    tab = client.open(f"{base_url}/dynamic?id=late&text=READY_NOW", wait=False)
    tid = tab["id"]
    try:
        t0 = time.perf_counter()
        w_sel = client.wait_for(tab_id=tid, selector="#late", seconds=5)
        sel_ms = (time.perf_counter() - t0) * 1000.0
        check(
            "a.wait(selector='#late') genuinely waits for 80ms DOM insert (60..300ms)",
            w_sel.get("ok") is True and 60.0 <= sel_ms < 300.0,
            f"{sel_ms:.1f}ms",
        )

        # Already-present selector resolves immediately
        t0 = time.perf_counter()
        w_now = client.wait_for(tab_id=tid, selector="#late", seconds=5)
        now_ms = (time.perf_counter() - t0) * 1000.0
        check("a.wait(selector='#late') immediate hit < 50ms", w_now.get("ok") is True and now_ms < 50.0, f"{now_ms:.1f}ms")
    finally:
        client.close(tid)

    tab2 = client.open(f"{base_url}/dynamic?id=late2&text=READY_TEXT_2", wait=False)
    tid2 = tab2["id"]
    try:
        t0 = time.perf_counter()
        w_txt = client.wait_for(tab_id=tid2, text="READY_TEXT_2", seconds=5)
        txt_ms = (time.perf_counter() - t0) * 1000.0
        page_txt = client.text(tab_id=tid2).get("text", "")
        check(
            "a.wait(text='READY_TEXT_2') genuinely waits for 80ms DOM insert (60..300ms)",
            w_txt.get("ok") is True and 60.0 <= txt_ms < 300.0 and "READY_TEXT_2" in page_txt,
            f"{txt_ms:.1f}ms",
        )
    finally:
        client.close(tid2)

    # 5. a.navigate wait:false + non-spinning no-op back & hash #section2
    print("\n[5] a.navigate wait:false + non-spinning back & hash")
    tab = client.open(f"{base_url}/static?n=nav")
    tid = tab["id"]
    try:
        t0 = time.perf_counter()
        client.navigate("back", tab_id=tid)
        back_ms = (time.perf_counter() - t0) * 1000.0
        check("no-op a.navigate('back') completes < 500ms (no 1.5s spin)", back_ms < 500.0, f"{back_ms:.1f}ms")

        t0 = time.perf_counter()
        h_res = client.navigate(f"{base_url}/static?n=nav#section2", tab_id=tid)
        hash_ms = (time.perf_counter() - t0) * 1000.0
        check(
            "hash #section2 navigation completes < 500ms (no 1.5s spin)",
            hash_ms < 500.0 and "#section2" in str(h_res.get("url", "")),
            f"{hash_ms:.1f}ms, url={h_res.get('url')}",
        )

        t0 = time.perf_counter()
        client.navigate(f"{base_url}/slow?delay=1.5", tab_id=tid, wait=False)
        nowait_ms = (time.perf_counter() - t0) * 1000.0
        check(
            "a.navigate('/slow?delay=1.5', wait=False) returns < 300ms",
            nowait_ms < 300.0,
            f"{nowait_ms:.1f}ms",
        )
    finally:
        client.close(tid)

    # 6. Bench.wait Combine $loading + settle() dict fix (static localhost nav speed)
    print("\n[6] Bench.wait Combine $loading + settle() dict fix")
    tab = client.open(f"{base_url}/static?n=w0")
    tid = tab["id"]
    try:
        nav_ms: List[float] = []
        for k in range(1, 4):
            t0 = time.perf_counter()
            r = client.navigate(f"{base_url}/static?n=w{k}", tab_id=tid)
            nav_ms.append((time.perf_counter() - t0) * 1000.0)
            assert r.get("title") == f"Static w{k}", f"unexpected title {r.get('title')}"
        med_nav = statistics.median(nav_ms)
        check(
            "static localhost navigate settles quickly (fixed 250ms settle bug)",
            med_nav < 350.0,
            f"p50={med_nav:.1f}ms, runs={[round(x, 1) for x in nav_ms]}",
        )
    finally:
        client.close(tid)

    # 7. Off-@MainActor a.shot + 10-URL concurrent browse(workers=10) against listen(fd, 64)
    print("\n[7] Off-@MainActor a.shot & 10-URL parallel browse (listen backlog 64)")
    before_tabs = len(client.tabs().get("tabs") or [])
    urls10 = [f"{base_url}/static?p={i}" for i in range(10)]
    t0 = time.perf_counter()
    multi = client.browse(urls=urls10, mode="read", workers=10)
    multi_ms = (time.perf_counter() - t0) * 1000.0
    after_tabs = len(client.tabs().get("tabs") or [])
    check(
        "10-URL parallel browse(workers=10) succeeds with 0 drops & 0 leaks",
        multi.get("ok") is True
        and multi.get("count") == 10
        and [r["url"] for r in multi["results"]] == urls10
        and after_tabs == before_tabs,
        f"{multi_ms:.1f}ms, tabs {before_tabs}->{after_tabs}",
    )

    tab = client.open(f"{base_url}/static?n=shot")
    tid = tab["id"]
    try:
        t0 = time.perf_counter()
        shot = client.shot(tab_id=tid, scale=0.5, quality=0.7)
        shot_ms = (time.perf_counter() - t0) * 1000.0
        jpg = base64.b64decode(shot.get("jpeg") or "")
        check(
            "off-@MainActor a.shot returns valid JPEG",
            len(jpg) > 200 and jpg[:3] == b"\xff\xd8\xff" and jpg[-2:] == b"\xff\xd9" and shot.get("width", 0) > 0,
            f"{shot_ms:.1f}ms, {shot.get('width')}x{shot.get('height')}, {len(jpg)}B",
        )
    finally:
        client.close(tid)

    # 8. Bundled build/Search.app/Contents/Resources/search_mcp.py live stdio test
    print("\n[8] Bundled Search.app/Contents/Resources/search_mcp.py live stdio")
    res_dir = os.path.join(app_path, "Contents", "Resources")
    bundled_mcp = os.path.join(res_dir, "search_mcp.py")
    bundled_client = os.path.join(res_dir, "search_client.py")
    check(
        "both search_mcp.py & search_client.py bundled in app Resources",
        os.path.exists(bundled_mcp) and os.path.exists(bundled_client),
        res_dir,
    )
    if os.path.exists(bundled_mcp) and os.path.exists(bundled_client):
        shot_dir = tempfile.mkdtemp(prefix="p2shots-", dir="/tmp")
        try:
            with _BundledMcp(bundled_mcp, shot_dir) as mcp:
                init = mcp.rpc("initialize", {"protocolVersion": "2025-03-26"}, mid=1)
                instr = init["result"]["instructions"]
                check(
                    "bundled MCP initialize (version 2.0.0, instructions <= 600 chars)",
                    init["result"]["serverInfo"]["version"] == "2.0.0" and len(instr) <= 600,
                    f"v={init['result']['serverInfo']['version']}, instr={len(instr)} chars",
                )

                tlist = mcp.rpc("tools/list", mid=2)
                tools = tlist["result"]["tools"]
                tbytes = len(json.dumps(tools, separators=(",", ":")).encode("utf-8"))
                check(
                    "bundled MCP tools/list (21 tools, <= 12,000 B)",
                    len(tools) == 21 and tbytes <= 12_000,
                    f"{len(tools)} tools, {tbytes} B",
                )

                br = mcp.rpc(
                    "tools/call",
                    {"name": "browse", "arguments": {"url": f"{base_url}/static?n=mcp", "mode": "read", "selector": "#box"}},
                    mid=3,
                )
                br_txt = br["result"]["content"][0]["text"]
                check(
                    "bundled MCP browse(selector='#box') scopes cleanly",
                    not br["result"].get("isError") and "Inside Box" in br_txt and "Outside Box" not in br_txt,
                    br_txt.replace("\n", " | ")[:140],
                )

                before_tabs = len(client.tabs().get("tabs") or [])
                ba = mcp.rpc(
                    "tools/call",
                    {
                        "name": "batch",
                        "arguments": {
                            "steps": [
                                {"do": "open", "url": f"{base_url}/form"},
                                {"do": "fill", "selector": "#q", "value": "phase2"},
                                {"do": "click", "selector": "#btn1"},
                                {"do": "js", "code": "window.__clicks"},
                                {"do": "close"},
                            ],
                            "settle": False,
                            "output": "last",
                        },
                    },
                    mid=4,
                )
                after_tabs = len(client.tabs().get("tabs") or [])
                check(
                    "bundled MCP batch(settle=False, open..close) succeeds & cleans up",
                    not ba["result"].get("isError") and after_tabs == before_tabs,
                    f"out={ba['result']['content'][0]['text'][:80]!r}, tabs {before_tabs}->{after_tabs}",
                )

                tc = mcp.rpc("tools/call", {"name": "tabs_create", "arguments": {"url": f"{base_url}/form"}}, mid=5)
                check("bundled MCP tabs_create ok", not tc["result"].get("isError"))
                rp1 = mcp.rpc("tools/call", {"name": "read_page", "arguments": {}}, mid=6)
                rp1_txt = rp1["result"]["content"][0]["text"]
                # Find the textbox ref for #q (Query)
                ref_q = None
                for ln in rp1_txt.splitlines():
                    if "Query" in ln and ln.startswith("["):
                        ref_q = ln.split("]", 1)[0].lstrip("[")
                        break
                check("bundled MCP read_page finds Query textbox ref", ref_q is not None, str(ref_q))
                if ref_q:
                    mcp.rpc("tools/call", {"name": "form_input", "arguments": {"ref": ref_q, "value": "diff_ok"}}, mid=7)
                    rp2 = mcp.rpc("tools/call", {"name": "read_page", "arguments": {"diff": True}}, mid=8)
                    rp2_txt = rp2["result"]["content"][0]["text"]
                    check(
                        "bundled MCP read_page() -> form_input -> read_page(diff=True) returns delta",
                        "unchanged:" in rp2_txt and 'value="diff_ok"' in rp2_txt,
                        rp2_txt.replace("\n", " | ")[:140],
                    )
                mcp.rpc("tools/call", {"name": "tabs_close", "arguments": {}}, mid=9)
            assert mcp.proc is not None
            check("bundled MCP exits cleanly on stdin EOF (rc==0)", mcp.proc.returncode == 0, f"rc={mcp.proc.returncode}")
        finally:
            shutil.rmtree(shot_dir, ignore_errors=True)


def main() -> int:
    app_arg = sys.argv[1] if len(sys.argv) > 1 else os.path.join(_REPO_ROOT, "build", "Search.app")
    app_path = os.path.abspath(app_arg)
    if not os.path.isdir(app_path):
        sys.stderr.write(f"App bundle not found: {app_path}\nUsage: python3 mcp/tests/live_swift_verify.py build/Search.app\n")
        return 2
    if os.path.exists(SOCKET) and _listening():
        sys.stderr.write(f"Another process is already listening on {SOCKET}; quit it first.\n")
        return 2

    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _FixtureHandler)
    port = httpd.server_address[1]
    base_url = f"http://127.0.0.1:{port}"
    http_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    http_thread.start()

    _defaults("delete", SUITE)
    shutil.rmtree(FOLDER, ignore_errors=True)
    _defaults("write", SUITE, "claude.access", "-int", "3")
    _defaults("write", SUITE, "welcomed", "-bool", "true")

    print(f"Launching isolated Search probe ({WORLD}) from {app_path} against {base_url} ...", flush=True)
    proc: Optional[subprocess.Popen[bytes]] = None
    try:
        proc = _launch_app(app_path)
        run_verifications(app_path, base_url)
    finally:
        _quit_app(proc)
        httpd.shutdown()
        httpd.server_close()
        _defaults("delete", SUITE)
        shutil.rmtree(FOLDER, ignore_errors=True)

    print(f"\nSummary: {len(failures)} failed" if failures else "\nSummary: ALL PHASE 2 LIVE VERIFICATIONS PASSED")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
