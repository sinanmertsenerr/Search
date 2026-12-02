#!/usr/bin/env python3
"""Headless & live latency/token-efficiency benchmark harness for Search MCP & CLI.

Pure Python 3 stdlib only.

Usage:
    python3 mcp/tests/bench_latency.py                # Mock benchmark (CI-safe, ~2s)
    python3 mcp/tests/bench_latency.py --check        # Enforce regression gates (exit 1 on failure)
    python3 mcp/tests/bench_latency.py --json         # Emit JSON metrics
    python3 mcp/tests/bench_latency.py --live         # Read-only benchmark against live Search.app
    python3 mcp/tests/bench_latency.py --live-tabs    # Live ephemeral data: URL browse & parallel benchmark
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import statistics
import subprocess
import sys
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

_TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
_MCP_DIR = os.path.dirname(_TESTS_DIR)
_REPO_ROOT = os.path.dirname(_MCP_DIR)
_MCP_SCRIPT = os.path.join(_MCP_DIR, "search_mcp.py")
_SWEB = os.path.join(_REPO_ROOT, "sweb")

for _p in (_MCP_DIR, _TESTS_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from mock_server import MockSearchServer  # noqa: E402
import search_client as sc  # noqa: E402
import search_mcp  # noqa: E402


def _percentile(values: List[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, int(round((pct / 100.0) * (len(ordered) - 1)))))
    return ordered[idx]


def _stats_ms(samples_ms: List[float]) -> Dict[str, float]:
    return {
        "n": float(len(samples_ms)),
        "p50_ms": round(statistics.median(samples_ms), 3),
        "p95_ms": round(_percentile(samples_ms, 95), 3),
        "mean_ms": round(statistics.mean(samples_ms), 3),
        "min_ms": round(min(samples_ms), 3),
        "max_ms": round(max(samples_ms), 3),
    }


def _est_tokens(num_bytes: int) -> int:
    return max(1, (num_bytes + 3) // 4)


class _WarmMcp:
    """Minimal warm stdio driver for `mcp/search_mcp.py`."""

    def __init__(self, socket_path: Optional[str], screenshot_dir: str) -> None:
        self.socket_path = socket_path
        self.screenshot_dir = screenshot_dir
        self.proc: Optional[subprocess.Popen[str]] = None
        self._q: "queue.Queue[Optional[str]]" = queue.Queue()
        self._reader: Optional[threading.Thread] = None

    def __enter__(self) -> "_WarmMcp":
        env = dict(os.environ)
        env["PYTHONUNBUFFERED"] = "1"
        env["SEARCH_SCREENSHOT_DIR"] = self.screenshot_dir
        if self.socket_path is not None:
            env["SEARCH_SOCKET"] = self.socket_path
            env.pop("SEARCH_WORLD", None)
            env.pop("SEARCH_PROBE", None)
        self.proc = subprocess.Popen(
            [sys.executable, _MCP_SCRIPT],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
        )

        def _pump() -> None:
            assert self.proc is not None and self.proc.stdout is not None
            try:
                for line in self.proc.stdout:
                    self._q.put(line)
            finally:
                self._q.put(None)

        self._reader = threading.Thread(target=_pump, daemon=True)
        self._reader.start()
        self.rpc("initialize", {"protocolVersion": "2025-03-26"}, mid=0)
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self.proc is not None:
            try:
                if self.proc.stdin and not self.proc.stdin.closed:
                    self.proc.stdin.close()
            except Exception:
                pass
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2.0)
            for p in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                if p is not None and not p.closed:
                    try:
                        p.close()
                    except Exception:
                        pass
        if self._reader is not None:
            self._reader.join(timeout=1.0)

    def send(self, obj: Any) -> None:
        assert self.proc is not None and self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(obj, separators=(",", ":")) + "\n")
        self.proc.stdin.flush()

    def recv(self, timeout: float = 10.0) -> Any:
        line = self._q.get(timeout=timeout)
        if line is None:
            raise EOFError("MCP server closed stdout unexpectedly")
        return json.loads(line)

    def rpc(self, method: str, params: Optional[Dict[str, Any]] = None, mid: int = 1) -> Dict[str, Any]:
        msg: Dict[str, Any] = {"jsonrpc": "2.0", "id": mid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        return self.recv()


def run_mock_benchmark(seq_iters: int = 50, cli_iters: int = 15) -> Dict[str, Any]:
    """Run deterministic headless benchmarks against MockSearchServer."""
    results: Dict[str, Any] = {}

    with MockSearchServer() as srv:
        dense_elements = (
            [
                {"ref": f"r{i}", "role": "button", "name": f"Action Button Number {i}", "x": 100, "y": 40 + i * 15}
                for i in range(1, 36)
            ]
            + [{"ref": "r36", "role": "textbox", "name": "Search Query", "x": 200, "y": 100}]
            + [
                {"ref": f"r{i}", "role": "link", "name": f"Footer Link {i}", "href": f"/footer/{i}", "x": 100, "y": 1500, "offscreen": True}
                for i in range(37, 45)
            ]
        )
        srv.register_page("https://bench.test/dense", title="Dense App", elements=dense_elements)
        for i in range(8):
            srv.register_page(f"https://bench.test/p{i}", title=f"Parallel {i}", body_text=f"Content {i}")

        client = sc.SearchClient(socket_path=srv.socket_path, auto_launch=False)
        state_file = os.path.join(srv.temp_dir, "bench-state.json")

        # 1. Sequential latency (50 calls): Direct AF_UNIX vs Warm MCP stdio vs Cold CLI vs 1-process CLI flow
        tid = client.open("https://bench.test/dense")["id"]

        direct_ms: List[float] = []
        for _ in range(seq_iters):
            t0 = time.perf_counter()
            client.read(tab_id=tid)
            direct_ms.append((time.perf_counter() - t0) * 1000.0)

        with _WarmMcp(srv.socket_path, srv.temp_dir) as mcp:
            # Warm one call so tab is cached
            mcp.rpc("tools/call", {"name": "read_page", "arguments": {"tabId": tid}}, mid=1)
            mcp_ms: List[float] = []
            for i in range(seq_iters):
                t0 = time.perf_counter()
                resp = mcp.rpc("tools/call", {"name": "read_page", "arguments": {"tabId": tid}}, mid=10 + i)
                mcp_ms.append((time.perf_counter() - t0) * 1000.0)
                if resp.get("result", {}).get("isError"):
                    raise RuntimeError(f"MCP error during benchmark: {resp}")

        cli_env = dict(os.environ, SEARCH_SOCKET=srv.socket_path)
        cli_env.pop("SEARCH_WORLD", None)
        cli_env.pop("SEARCH_PROBE", None)
        cli_cold_ms: List[float] = []
        for _ in range(cli_iters):
            t0 = time.perf_counter()
            cp = subprocess.run(
                [_SWEB, "--state-file", state_file, "read", tid],
                capture_output=True,
                text=True,
                env=cli_env,
                timeout=10,
            )
            cli_cold_ms.append((time.perf_counter() - t0) * 1000.0)
            if cp.returncode != 0:
                raise RuntimeError(f"sweb read failed: {cp.stderr}")

        # 5-step workflow: 5x cold `./sweb` subprocesses vs 1x `./sweb flow` process
        t0 = time.perf_counter()
        for cmd_args in (
            ["act", tid, "fill", "r36", "alpha"],
            ["act", tid, "click", "r1"],
            ["act", tid, "hover", "r2"],
            ["act", tid, "scroll", "down", "2"],
            ["read", tid],
        ):
            subprocess.run([_SWEB, "--state-file", state_file, *cmd_args], capture_output=True, env=cli_env, check=True)
        cli_5x_cold_ms = (time.perf_counter() - t0) * 1000.0

        flow_steps = json.dumps(
            [
                {"do": "fill", "ref": "r36", "value": "alpha"},
                {"do": "click", "ref": "r1"},
                {"do": "hover", "ref": "r2"},
                {"do": "scroll", "scroll_direction": "down", "scroll_amount": 2},
                {"do": "read"},
            ]
        )
        t0 = time.perf_counter()
        subprocess.run(
            [_SWEB, "--state-file", state_file, "flow", "--tab", tid, "--steps", flow_steps],
            capture_output=True,
            env=cli_env,
            check=True,
        )
        cli_1x_flow_ms = (time.perf_counter() - t0) * 1000.0

        results["sequential"] = {
            "direct_client_read": _stats_ms(direct_ms),
            "warm_mcp_read": _stats_ms(mcp_ms),
            "cold_sweb_read": _stats_ms(cli_cold_ms),
            "cli_5x_cold_ms": round(cli_5x_cold_ms, 2),
            "cli_1x_flow_ms": round(cli_1x_flow_ms, 2),
            "cli_flow_speedup": round(cli_5x_cold_ms / max(0.01, cli_1x_flow_ms), 2),
        }

        # 2. Concurrency speedup: 8 x 40ms requests (serial vs concurrent MCP stdio vs browse(urls))
        delay_s = 0.04
        srv.set_delay("a.read", delay_s)
        t0 = time.perf_counter()
        for _ in range(8):
            client.read(tab_id=tid)
        serial_8x_ms = (time.perf_counter() - t0) * 1000.0

        with _WarmMcp(srv.socket_path, srv.temp_dir) as mcp:
            srv.reset_concurrency()
            t0 = time.perf_counter()
            for i in range(8):
                mcp.send(
                    {
                        "jsonrpc": "2.0",
                        "id": 500 + i,
                        "method": "tools/call",
                        "params": {"name": "read_page", "arguments": {"tabId": tid}},
                    }
                )
            for _ in range(8):
                mcp.recv()
            mcp_8x_ms = (time.perf_counter() - t0) * 1000.0
            mcp_max_conc = srv.max_concurrent

        srv.clear_delays()
        srv.set_delay("a.open", delay_s)
        par_urls = [f"https://bench.test/p{i}" for i in range(8)]
        srv.reset_concurrency()
        t0 = time.perf_counter()
        browse_res = client.browse(urls=par_urls, mode="text", workers=6)
        browse_8x_ms = (time.perf_counter() - t0) * 1000.0
        browse_max_conc = srv.max_concurrent
        if not browse_res.get("ok"):
            raise RuntimeError("parallel browse benchmark failed")
        srv.clear_delays()
        client.close(tid)

        results["concurrency"] = {
            "per_req_delay_ms": delay_s * 1000.0,
            "serial_8x_ms": round(serial_8x_ms, 2),
            "mcp_stdio_8x_ms": round(mcp_8x_ms, 2),
            "mcp_stdio_speedup": round(serial_8x_ms / max(0.01, mcp_8x_ms), 2),
            "mcp_max_concurrent": mcp_max_conc,
            "browse_8urls_ms": round(browse_8x_ms, 2),
            "browse_8urls_speedup": round(serial_8x_ms / max(0.01, browse_8x_ms), 2),
            "browse_max_concurrent": browse_max_conc,
        }

        # 3. Payload bytes & estimated token savings (schema, 5-step workflow, diff, screenshot)
        schema_bytes = len(json.dumps(search_mcp.FULL_TOOLS, separators=(",", ":")).encode("utf-8"))
        gemini_schema_bytes = len(json.dumps(search_mcp.GEMINI_TOOLS, separators=(",", ":")).encode("utf-8"))
        instructions_chars = len(search_mcp.INSTRUCTIONS)
        gemini_instructions_chars = len(search_mcp.GEMINI_INSTRUCTIONS)

        with _WarmMcp(srv.socket_path, srv.temp_dir) as mcp:
            def _call_bytes(name: str, arguments: Dict[str, Any], mid: int) -> Tuple[int, str]:
                resp = mcp.rpc("tools/call", {"name": name, "arguments": arguments}, mid=mid)
                content = resp["result"]["content"]
                raw = json.dumps(content, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
                txt = content[-1].get("text", "") if content else ""
                return len(raw), txt

            # 5-step interaction workflow: granular (5 calls) vs batch(compact) vs batch(last)
            b1, _ = _call_bytes("tabs_create", {"url": "https://bench.test/dense"}, 701)
            b2, _ = _call_bytes("form_input", {"ref": "r36", "value": "search"}, 702)
            b3, _ = _call_bytes("computer", {"action": "left_click", "ref": "r1"}, 703)
            b4, _ = _call_bytes("javascript_tool", {"code": "document.title"}, 704)
            b5, _ = _call_bytes("tabs_close", {}, 705)
            granular_5step_bytes = b1 + b2 + b3 + b4 + b5

            batch_steps = [
                {"do": "open", "url": "https://bench.test/dense"},
                {"do": "fill", "ref": "r36", "value": "search"},
                {"do": "click", "ref": "r1"},
                {"do": "js", "code": "document.title"},
                {"do": "close"},
            ]
            batch_compact_bytes, _ = _call_bytes("batch", {"steps": batch_steps, "output": "compact"}, 706)
            batch_last_bytes, _ = _call_bytes("batch", {"steps": batch_steps, "output": "last"}, 707)

            # Single-URL read workflow: 3 granular calls (open+read+close) vs 1 browse(viewportOnly)
            g_open_b, _ = _call_bytes("tabs_create", {"url": "https://bench.test/dense"}, 708)
            g_read_b, _ = _call_bytes("read_page", {}, 709)
            g_close_b, _ = _call_bytes("tabs_close", {}, 710)
            granular_browse_bytes = g_open_b + g_read_b + g_close_b
            browse_vp_bytes, _ = _call_bytes(
                "browse", {"url": "https://bench.test/dense", "mode": "read", "viewportOnly": True}, 711
            )

            # read_page full vs diff=True after 1 field mutation on 44-element page
            _call_bytes("tabs_create", {"url": "https://bench.test/dense"}, 712)
            full_read_bytes, _ = _call_bytes("read_page", {"diff": True}, 713)
            _call_bytes("form_input", {"ref": "r36", "value": "mutated"}, 714)
            diff_read_bytes, _ = _call_bytes("read_page", {"diff": True}, 715)

            # screenshot(scale=1, inline=True) vs screenshot(scale=0.5, inline=False) with ~60 KB JPEG
            srv.shot_extra_bytes = 60_000
            shot_inline_bytes, _ = _call_bytes("computer", {"action": "screenshot", "scale": 1.0, "inline": True}, 716)
            shot_disk_bytes, _ = _call_bytes("computer", {"action": "screenshot", "scale": 0.5, "inline": False}, 717)
            srv.shot_extra_bytes = 0
            _call_bytes("tabs_close", {}, 718)

        batch_last_savings_pct = round((1.0 - batch_last_bytes / max(1, granular_5step_bytes)) * 100.0, 1)
        diff_savings_pct = round((1.0 - diff_read_bytes / max(1, full_read_bytes)) * 100.0, 1)
        shot_savings_pct = round((1.0 - shot_disk_bytes / max(1, shot_inline_bytes)) * 100.0, 1)

        results["payloads"] = {
            "schema_bytes": schema_bytes,
            "schema_est_tokens": _est_tokens(schema_bytes),
            "gemini_schema_bytes": gemini_schema_bytes,
            "gemini_schema_est_tokens": _est_tokens(gemini_schema_bytes),
            "instructions_chars": instructions_chars,
            "gemini_instructions_chars": gemini_instructions_chars,
            "granular_5step_bytes": granular_5step_bytes,
            "batch_compact_bytes": batch_compact_bytes,
            "batch_last_bytes": batch_last_bytes,
            "batch_last_savings_pct": batch_last_savings_pct,
            "granular_browse_3call_bytes": granular_browse_bytes,
            "browse_viewport_1call_bytes": browse_vp_bytes,
            "read_full_bytes": full_read_bytes,
            "read_diff_bytes": diff_read_bytes,
            "read_diff_savings_pct": diff_savings_pct,
            "shot_inline_bytes": shot_inline_bytes,
            "shot_disk_only_bytes": shot_disk_bytes,
            "shot_disk_savings_pct": shot_savings_pct,
        }

    return results


def evaluate_gates(metrics: Dict[str, Any]) -> List[Tuple[str, bool, str]]:
    """Evaluate deterministic CI regression gates."""
    seq = metrics["sequential"]
    conc = metrics["concurrency"]
    pay = metrics["payloads"]
    return [
        ("warm MCP read p95 < 10 ms", seq["warm_mcp_read"]["p95_ms"] < 10.0, f"{seq['warm_mcp_read']['p95_ms']} ms"),
        ("8x concurrent MCP speedup >= 3.0x", conc["mcp_stdio_speedup"] >= 3.0, f"{conc['mcp_stdio_speedup']}x"),
        ("8x MCP max_concurrent >= 4", conc["mcp_max_concurrent"] >= 4, f"{conc['mcp_max_concurrent']}"),
        ("8-URL browse speedup >= 3.0x", conc["browse_8urls_speedup"] >= 3.0, f"{conc['browse_8urls_speedup']}x"),
        ("8-URL browse max_concurrent >= 4", conc["browse_max_concurrent"] >= 4, f"{conc['browse_max_concurrent']}"),
        ("gemini tools/list schema <= 6,000 B", pay["gemini_schema_bytes"] <= 6_000, f"{pay['gemini_schema_bytes']} B"),
        ("full tools/list schema <= 15,000 B", pay["schema_bytes"] <= 15_000, f"{pay['schema_bytes']} B"),
        ("instructions <= 600 chars", pay["instructions_chars"] <= 600, f"{pay['instructions_chars']} chars"),
        ("batch(last) savings >= 70%", pay["batch_last_savings_pct"] >= 70.0, f"{pay['batch_last_savings_pct']}%"),
        ("read_page(diff) savings >= 70%", pay["read_diff_savings_pct"] >= 70.0, f"{pay['read_diff_savings_pct']}%"),
        ("shot(inline=false) savings >= 90%", pay["shot_disk_savings_pct"] >= 90.0, f"{pay['shot_disk_savings_pct']}%"),
    ]


def run_live_readonly(iters: int = 15) -> Dict[str, Any]:
    """Strictly read-only latency comparison against live Search.app (`a.tabs` only)."""
    client = sc.SearchClient(auto_launch=False)
    # Probe once first
    tabs_info = client.tabs()

    direct_ms: List[float] = []
    for _ in range(iters):
        t0 = time.perf_counter()
        client.tabs()
        direct_ms.append((time.perf_counter() - t0) * 1000.0)

    mcp_ms: List[float] = []
    with _WarmMcp(None, "/tmp") as mcp:
        for i in range(iters):
            t0 = time.perf_counter()
            mcp.rpc("tools/call", {"name": "tabs_context", "arguments": {}}, mid=10 + i)
            mcp_ms.append((time.perf_counter() - t0) * 1000.0)

    cli_ms: List[float] = []
    for _ in range(min(iters, 10)):
        t0 = time.perf_counter()
        subprocess.run([_SWEB, "tabs"], capture_output=True, text=True, check=True, timeout=10)
        cli_ms.append((time.perf_counter() - t0) * 1000.0)

    return {
        "live_tabs_seen": len(tabs_info.get("tabs") or []),
        "access_level": tabs_info.get("level"),
        "direct_client_tabs": _stats_ms(direct_ms),
        "warm_mcp_tabs": _stats_ms(mcp_ms),
        "cold_sweb_tabs": _stats_ms(cli_ms),
    }


def run_live_ephemeral_tabs() -> Dict[str, Any]:
    """Live ephemeral `data:text/html` single + 4-URL parallel browse with guaranteed cleanup."""
    client = sc.SearchClient(auto_launch=False)
    before = len(client.tabs().get("tabs") or [])
    import base64
    urls = [
        "data:text/html;base64,"
        + base64.b64encode(
            f"<title>Bench{i}</title><h1>Page {i}</h1><button>Go {i}</button>".encode("utf-8")
        ).decode("ascii")
        for i in range(4)
    ]
    t0 = time.perf_counter()
    single = client.browse(urls[0], mode="read", keep_open=False)
    single_ms = (time.perf_counter() - t0) * 1000.0

    t0 = time.perf_counter()
    multi = client.browse(urls=urls, mode="read", workers=4, keep_open=False)
    multi_ms = (time.perf_counter() - t0) * 1000.0

    after = len(client.tabs().get("tabs") or [])
    return {
        "single_ok": bool(single.get("ok")),
        "single_ms": round(single_ms, 2),
        "parallel_4urls_ok": bool(multi.get("ok")),
        "parallel_4urls_ms": round(multi_ms, 2),
        "tabs_before": before,
        "tabs_after": after,
        "leaked_tabs": max(0, after - before),
    }


def _print_mock_report(metrics: Dict[str, Any], gates: Optional[List[Tuple[str, bool, str]]]) -> None:
    seq = metrics["sequential"]
    conc = metrics["concurrency"]
    pay = metrics["payloads"]

    print("=== Search MCP & CLI Headless Latency / Token Benchmark ===")
    print("\n1. Sequential Overhead (0 ms mock server):")
    print(f"  Direct SearchClient.read (n={int(seq['direct_client_read']['n'])}):  p50={seq['direct_client_read']['p50_ms']:6.3f} ms  p95={seq['direct_client_read']['p95_ms']:6.3f} ms")
    print(f"  Warm search_mcp.py read  (n={int(seq['warm_mcp_read']['n'])}):  p50={seq['warm_mcp_read']['p50_ms']:6.3f} ms  p95={seq['warm_mcp_read']['p95_ms']:6.3f} ms")
    print(f"  Cold ./sweb read         (n={int(seq['cold_sweb_read']['n'])}):  p50={seq['cold_sweb_read']['p50_ms']:6.2f} ms  p95={seq['cold_sweb_read']['p95_ms']:6.2f} ms")
    print(f"  5-step CLI: 5x cold={seq['cli_5x_cold_ms']:.1f} ms vs 1x flow={seq['cli_1x_flow_ms']:.1f} ms ({seq['cli_flow_speedup']:.2f}x faster)")

    print(f"\n2. Concurrency Speedup (8x {conc['per_req_delay_ms']:.0f} ms simulated I/O):")
    print(f"  Serial 8x baseline:         {conc['serial_8x_ms']:6.1f} ms")
    print(f"  Concurrent MCP stdio (8x):  {conc['mcp_stdio_8x_ms']:6.1f} ms  ({conc['mcp_stdio_speedup']:.2f}x speedup, max_concurrent={conc['mcp_max_concurrent']})")
    print(f"  Parallel browse (8 URLs):   {conc['browse_8urls_ms']:6.1f} ms  ({conc['browse_8urls_speedup']:.2f}x speedup, max_concurrent={conc['browse_max_concurrent']})")

    print("\n3. Payload Size & Estimated Token Efficiency (~4 B/token):")
    print(f"  tools/list schema:          {pay['schema_bytes']:,} B (~{pay['schema_est_tokens']:,} tok) | instructions: {pay['instructions_chars']} chars")
    print(f"  5-step workflow:            granular={pay['granular_5step_bytes']} B -> batch(compact)={pay['batch_compact_bytes']} B -> batch(last)={pay['batch_last_bytes']} B ({pay['batch_last_savings_pct']}% saved)")
    print(f"  Single-URL read:            3-call granular={pay['granular_browse_3call_bytes']} B -> 1-call browse(vp)={pay['browse_viewport_1call_bytes']} B")
    print(f"  read_page (44 elems):       full={pay['read_full_bytes']} B -> diff=True={pay['read_diff_bytes']} B ({pay['read_diff_savings_pct']}% saved)")
    print(f"  screenshot (~60 KB JPEG):   inline=True={pay['shot_inline_bytes']:,} B -> inline=False={pay['shot_disk_only_bytes']} B ({pay['shot_disk_savings_pct']}% saved)")

    if gates is not None:
        print("\n4. Regression Gates (--check):")
        for label, ok, actual in gates:
            tag = "PASS" if ok else "FAIL"
            print(f"  [{tag}] {label:<36} ({actual})")


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="Search MCP & CLI latency/token benchmark")
    ap.add_argument("--check", action="store_true", help="Enforce CI regression gates (non-zero exit on failure)")
    ap.add_argument("--json", action="store_true", help="Output metrics as JSON")
    ap.add_argument("--iters", type=int, default=50, help="Sequential iterations for direct & warm MCP (default 50)")
    ap.add_argument("--cli-iters", type=int, default=15, help="Cold ./sweb iterations (default 15)")
    ap.add_argument("--live", action="store_true", help="Run strictly read-only tabs latency benchmark against live Search.app")
    ap.add_argument("--live-tabs", action="store_true", help="Run live ephemeral data: URL browse & parallel benchmark")
    args = ap.parse_args(argv)

    if args.live or args.live_tabs:
        out: Dict[str, Any] = {}
        try:
            if args.live:
                out["live_readonly"] = run_live_readonly()
            if args.live_tabs:
                out["live_ephemeral_tabs"] = run_live_ephemeral_tabs()
        except sc.Refused as exc:
            sys.stderr.write(f"live benchmark unavailable: {exc}\n")
            return 1
        if args.json:
            print(json.dumps(out, indent=2))
        else:
            print(json.dumps(out, indent=2))
        return 0

    metrics = run_mock_benchmark(seq_iters=args.iters, cli_iters=args.cli_iters)
    gates = evaluate_gates(metrics) if args.check else None

    if args.json:
        payload: Dict[str, Any] = dict(metrics)
        if gates is not None:
            payload["gates"] = [{"name": n, "ok": ok, "actual": a} for n, ok, a in gates]
        print(json.dumps(payload, indent=2))
    else:
        _print_mock_report(metrics, gates)

    if gates is not None and not all(ok for _, ok, _ in gates):
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
