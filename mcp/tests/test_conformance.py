#!/usr/bin/env python3
"""MCP protocol conformance, schema token-budget gate, and stdio concurrency tests.

Spawns `mcp/search_mcp.py` as a real subprocess over stdio pipes against an
in-process `MockSearchServer`. Pure Python 3 stdlib only.

Run with:
    python3 -m unittest mcp/tests/test_conformance.py -v
"""

from __future__ import annotations

import json
import os
import queue
import subprocess
import sys
import threading
import time
import unittest
from typing import Any, Dict, List, Optional

_TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
_MCP_DIR = os.path.dirname(_TESTS_DIR)
_MCP_SCRIPT = os.path.join(_MCP_DIR, "search_mcp.py")
for _p in (_MCP_DIR, _TESTS_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from mock_server import MockSearchServer  # noqa: E402

EXPECTED_TOOLS = frozenset(
    {
        "browse",
        "batch",
        "tabs_context",
        "tabs_create",
        "resize_page",
        "tabs_close",
        "tab_show",
        "navigate",
        "read_page",
        "find",
        "get_page_text",
        "computer",
        "form_input",
        "upload_file",
        "upload_image",
        "gif_creator",
        "wait_for",
        "handle_dialog",
        "javascript_tool",
        "read_console_messages",
        "read_network_requests",
    }
)

READ_ONLY_TOOLS = frozenset(
    {
        "tabs_context",
        "read_page",
        "find",
        "get_page_text",
        "read_console_messages",
        "read_network_requests",
        "wait_for",
    }
)

GEMINI_EXPECTED_TOOLS = frozenset(
    {
        "web_browse",
        "web_run",
        "web_inspect",
        "web_eval",
        "web_tab",
    }
)

SCHEMA_BYTE_BUDGET = 15_000
GEMINI_SCHEMA_BYTE_BUDGET = 6_000
INSTRUCTIONS_CHAR_BUDGET = 600


def _find_untyped_schema_nodes(node: Any, path: str = "$", *, is_root: bool = True) -> List[str]:
    """Return paths of any JSON Schema nodes that Gemini function declarations reject."""
    issues: List[str] = []
    if not isinstance(node, dict):
        return issues
    if not node:
        issues.append(f"{path}: empty untyped schema {{}}")
        return issues
    t = node.get("type")
    if t is None and "enum" not in node and "anyOf" not in node and "oneOf" not in node:
        issues.append(f"{path}: missing 'type'")
    if t == "object" and not is_root and not node.get("properties"):
        issues.append(f"{path}: bare object without properties")
    if t == "array":
        items = node.get("items")
        if not isinstance(items, dict) or not items:
            issues.append(f"{path}: array missing typed items")
        else:
            issues.extend(_find_untyped_schema_nodes(items, f"{path}.items", is_root=False))
    for k, v in (node.get("properties") or {}).items():
        issues.extend(_find_untyped_schema_nodes(v, f"{path}.{k}", is_root=False))
    return issues


class StdioMcpProcess:
    """Context manager driving `mcp/search_mcp.py` over real stdio pipes."""

    def __init__(
        self,
        socket_path: str,
        screenshot_dir: str,
        extra_env: Optional[Dict[str, str]] = None,
        extra_args: Optional[List[str]] = None,
    ) -> None:
        self.socket_path = socket_path
        self.screenshot_dir = screenshot_dir
        self.extra_env = dict(extra_env or {})
        self.extra_args = list(extra_args or [])
        self.proc: Optional[subprocess.Popen[str]] = None
        self._lines: "queue.Queue[Optional[str]]" = queue.Queue()
        self._reader: Optional[threading.Thread] = None
        self._stderr_chunks: List[str] = []
        self._stderr_reader: Optional[threading.Thread] = None

    def __enter__(self) -> "StdioMcpProcess":
        env = dict(os.environ)
        env["SEARCH_SOCKET"] = self.socket_path
        env["SEARCH_SCREENSHOT_DIR"] = self.screenshot_dir
        env["PYTHONUNBUFFERED"] = "1"
        env.pop("SEARCH_WORLD", None)
        env.pop("SEARCH_PROBE", None)
        env.pop("SEARCH_MCP_PROFILE", None)
        env.pop("SEARCH_MCP_FROM", None)
        env.update(self.extra_env)

        self.proc = subprocess.Popen(
            [sys.executable, _MCP_SCRIPT, *self.extra_args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
        )

        def _read_stdout() -> None:
            assert self.proc is not None and self.proc.stdout is not None
            try:
                for line in self.proc.stdout:
                    self._lines.put(line)
            finally:
                self._lines.put(None)

        def _read_stderr() -> None:
            assert self.proc is not None and self.proc.stderr is not None
            for line in self.proc.stderr:
                self._stderr_chunks.append(line)

        self._reader = threading.Thread(target=_read_stdout, daemon=True)
        self._reader.start()
        self._stderr_reader = threading.Thread(target=_read_stderr, daemon=True)
        self._stderr_reader.start()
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
        if self._reader is not None:
            self._reader.join(timeout=1.0)
        if self._stderr_reader is not None:
            self._stderr_reader.join(timeout=1.0)
        if self.proc is not None:
            for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                if pipe is not None and not pipe.closed:
                    try:
                        pipe.close()
                    except Exception:
                        pass

    def send_raw(self, raw_line: str) -> None:
        assert self.proc is not None and self.proc.stdin is not None
        self.proc.stdin.write(raw_line if raw_line.endswith("\n") else raw_line + "\n")
        self.proc.stdin.flush()

    def send_json(self, payload: Any) -> None:
        self.send_raw(json.dumps(payload, ensure_ascii=False))

    def close_stdin(self) -> None:
        assert self.proc is not None and self.proc.stdin is not None
        if not self.proc.stdin.closed:
            self.proc.stdin.close()

    def recv_json(self, timeout: float = 5.0) -> Any:
        try:
            line = self._lines.get(timeout=timeout)
        except queue.Empty as exc:
            stderr = "".join(self._stderr_chunks)
            raise TimeoutError(f"Timed out waiting for MCP stdout reply. stderr={stderr!r}") from exc
        if line is None:
            stderr = "".join(self._stderr_chunks)
            raise EOFError(f"MCP stdout closed unexpectedly. stderr={stderr!r}")
        return json.loads(line)

    def recv_all_until_eof(self, timeout: float = 5.0) -> List[Any]:
        out: List[Any] = []
        deadline = time.monotonic() + timeout
        while True:
            rem = max(0.01, deadline - time.monotonic())
            try:
                line = self._lines.get(timeout=rem)
            except queue.Empty as exc:
                raise TimeoutError(f"Timed out draining MCP stdout after {len(out)} messages") from exc
            if line is None:
                return out
            if line.strip():
                out.append(json.loads(line))

    def rpc(self, method: str, params: Optional[Dict[str, Any]] = None, mid: int = 1, timeout: float = 5.0) -> Dict[str, Any]:
        msg: Dict[str, Any] = {"jsonrpc": "2.0", "id": mid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send_json(msg)
        return self.recv_json(timeout=timeout)


class TestMcpConformance(unittest.TestCase):
    def test_initialize_notification_silence_and_ping(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            init = mcp.rpc("initialize", {"protocolVersion": "2025-03-26"}, mid=1)
            self.assertEqual(init["jsonrpc"], "2.0")
            self.assertEqual(init["id"], 1)
            res = init["result"]
            self.assertEqual(res["protocolVersion"], "2025-03-26")
            self.assertIn("tools", res["capabilities"])
            self.assertEqual(res["serverInfo"]["name"], "search")
            self.assertTrue(res["serverInfo"]["version"])

            instructions = res["instructions"]
            self.assertIsInstance(instructions, str)
            self.assertGreater(len(instructions), 20)
            self.assertLessEqual(
                len(instructions),
                INSTRUCTIONS_CHAR_BUDGET,
                f"INSTRUCTIONS exceeded budget: {len(instructions)} > {INSTRUCTIONS_CHAR_BUDGET}",
            )
            self.assertNotIn("start with tabs_context", instructions.lower())

            # Notification must emit NO response; next ping arrives cleanly with id=2
            mcp.send_json({"jsonrpc": "2.0", "method": "notifications/initialized"})
            pong = mcp.rpc("ping", mid=2)
            self.assertEqual(pong, {"jsonrpc": "2.0", "id": 2, "result": {}})

    def test_tools_list_schema_annotations_and_budget_gate(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            resp = mcp.rpc("tools/list", mid=1)
            tools = resp["result"]["tools"]
            self.assertEqual(len(tools), 21)

            names = {t["name"] for t in tools}
            self.assertEqual(names, EXPECTED_TOOLS)

            for tool in tools:
                name = tool["name"]
                with self.subTest(tool=name):
                    self.assertIsInstance(tool.get("description"), str)
                    self.assertTrue(tool["description"].strip())

                    schema = tool.get("inputSchema")
                    self.assertIsInstance(schema, dict)
                    self.assertEqual(schema.get("type"), "object")
                    props = schema.get("properties")
                    self.assertIsInstance(props, dict)
                    if "required" in schema:
                        self.assertIsInstance(schema["required"], list)
                        for req_key in schema["required"]:
                            self.assertIn(req_key, props, f"{name}: required key {req_key!r} missing from properties")

                    ann = tool.get("annotations")
                    self.assertIsInstance(ann, dict, f"{name}: missing annotations")
                    self.assertIsInstance(ann.get("readOnlyHint"), bool)
                    if name in READ_ONLY_TOOLS:
                        self.assertTrue(ann.get("readOnlyHint"), f"{name}: expected readOnlyHint=True")
                        self.assertTrue(ann.get("idempotentHint"), f"{name}: expected idempotentHint=True")
                    else:
                        self.assertFalse(ann.get("readOnlyHint"), f"{name}: expected readOnlyHint=False")
                    if name == "tabs_close":
                        self.assertTrue(ann.get("destructiveHint"))
                    schema_issues = _find_untyped_schema_nodes(schema, name)
                    self.assertEqual(schema_issues, [], f"Gemini-incompatible schema in {name}: {schema_issues}")

            compact_bytes = len(json.dumps(tools, separators=(",", ":")).encode("utf-8"))
            self.assertLessEqual(
                compact_bytes,
                SCHEMA_BYTE_BUDGET,
                f"tools/list compact schema exceeded budget: {compact_bytes} B > {SCHEMA_BYTE_BUDGET} B",
            )

    def test_jsonrpc_error_codes_and_tool_errors(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            # Unknown method -> -32601
            unk = mcp.rpc("nonexistent/method", mid=10)
            self.assertEqual(unk["id"], 10)
            self.assertEqual(unk["error"]["code"], -32601)

            # Malformed JSON -> -32700
            mcp.send_raw("{broken json")
            parse_err = mcp.recv_json()
            self.assertEqual(parse_err["error"]["code"], -32700)

            # Empty batch [] -> -32600
            mcp.send_json([])
            empty_batch_err = mcp.recv_json()
            self.assertEqual(empty_batch_err["error"]["code"], -32600)

            # Primitive JSON value -> -32600
            mcp.send_json(12345)
            prim_err = mcp.recv_json()
            self.assertEqual(prim_err["error"]["code"], -32600)

            # Invalid tools/call params -> -32602
            bad_params = mcp.rpc("tools/call", params="not-a-dict", mid=11)  # type: ignore[arg-type]
            self.assertEqual(bad_params["error"]["code"], -32602)

            # Unknown tool -> tool-level isError: True (NOT JSON-RPC error)
            unk_tool = mcp.rpc("tools/call", {"name": "no_such_tool", "arguments": {}}, mid=12)
            self.assertEqual(unk_tool["id"], 12)
            self.assertNotIn("error", unk_tool)
            self.assertTrue(unk_tool["result"].get("isError"))
            self.assertIn("unknown tool", unk_tool["result"]["content"][0]["text"])

            # Invalid regex in console tool -> tool-level isError: True (never -32603)
            bad_re = mcp.rpc(
                "tools/call",
                {"name": "read_console_messages", "arguments": {"pattern": "[unclosed"}},
                mid=13,
            )
            self.assertNotIn("error", bad_re)
            self.assertTrue(bad_re["result"].get("isError"))
            self.assertIn("invalid regex", bad_re["result"]["content"][0]["text"])

    def test_jsonrpc_batch_arrays_notifications_and_concurrency(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            # All-notifications batch must emit ZERO output; subsequent ping arrives first
            mcp.send_json(
                [
                    {"jsonrpc": "2.0", "method": "notifications/initialized"},
                    {"jsonrpc": "2.0", "method": "notifications/cancelled"},
                ]
            )
            pong = mcp.rpc("ping", mid=20)
            self.assertEqual(pong["id"], 20)

            # Mixed batch: notification + ping + tool call + unknown method
            mcp.send_json(
                [
                    {"jsonrpc": "2.0", "method": "notifications/initialized"},
                    {"jsonrpc": "2.0", "id": 21, "method": "ping"},
                    {"jsonrpc": "2.0", "id": 22, "method": "tools/call", "params": {"name": "tabs_context", "arguments": {}}},
                    {"jsonrpc": "2.0", "id": 23, "method": "no/such"},
                ]
            )
            batch_reply = mcp.recv_json()
            self.assertIsInstance(batch_reply, list)
            self.assertEqual([r["id"] for r in batch_reply], [21, 22, 23])
            self.assertEqual(batch_reply[0]["result"], {})
            self.assertIn("Access:", batch_reply[1]["result"]["content"][0]["text"])
            self.assertEqual(batch_reply[2]["error"]["code"], -32601)

            # Concurrent execution inside JSON-RPC batch array (4 x 60ms read_page)
            srv.set_delay("a.read", 0.06)
            srv.reset_concurrency()
            t0 = time.monotonic()
            mcp.send_json(
                [
                    {"jsonrpc": "2.0", "id": 30 + i, "method": "tools/call", "params": {"name": "read_page", "arguments": {}}}
                    for i in range(4)
                ]
            )
            par_reply = mcp.recv_json()
            elapsed = time.monotonic() - t0
            self.assertIsInstance(par_reply, list)
            self.assertEqual([r["id"] for r in par_reply], [30, 31, 32, 33])
            self.assertLess(elapsed, 0.22, f"JSON-RPC batch ran serially ({elapsed:.3f}s)")
            self.assertGreaterEqual(srv.max_concurrent, 2, f"expected >=2 concurrent reads, got {srv.max_concurrent}")

    def test_true_concurrency_over_stdio_and_nonblocking_wait(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            # 4 concurrent individual tools/call read_page with 60ms mock delay
            srv.set_delay("a.read", 0.06)
            srv.reset_concurrency()
            t0 = time.monotonic()
            for i in range(4):
                mcp.send_json(
                    {
                        "jsonrpc": "2.0",
                        "id": 100 + i,
                        "method": "tools/call",
                        "params": {"name": "read_page", "arguments": {}},
                    }
                )
            replies = [mcp.recv_json() for _ in range(4)]
            elapsed = time.monotonic() - t0

            self.assertEqual({r["id"] for r in replies}, {100, 101, 102, 103})
            for r in replies:
                self.assertFalse(r["result"].get("isError", False))
                self.assertIn("example.com", r["result"]["content"][0]["text"])
            self.assertLess(elapsed, 0.22, f"4x stdio read_page ran serially ({elapsed:.3f}s)")
            self.assertGreaterEqual(srv.max_concurrent, 2, f"expected >=2 concurrent connections, got {srv.max_concurrent}")

            # Non-blocking computer(wait): send slow wait (0.15s) then fast read_page (0ms)
            srv.clear_delays()
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "id": 201,
                    "method": "tools/call",
                    "params": {"name": "computer", "arguments": {"action": "wait", "duration": 0.15}},
                }
            )
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "id": 202,
                    "method": "tools/call",
                    "params": {"name": "read_page", "arguments": {}},
                }
            )
            first = mcp.recv_json()
            second = mcp.recv_json()
            self.assertEqual(first["id"], 202, "fast read_page was blocked behind computer(wait)")
            self.assertEqual(second["id"], 201)
            self.assertEqual(second["result"]["content"][0]["text"], "waited")

    def test_graceful_stdin_eof_drains_inflight_requests(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            srv.set_delay("a.read", 0.05)
            for i in range(3):
                mcp.send_json(
                    {
                        "jsonrpc": "2.0",
                        "id": 300 + i,
                        "method": "tools/call",
                        "params": {"name": "read_page", "arguments": {}},
                    }
                )
            # Immediately close stdin before any reply has come back
            mcp.close_stdin()
            drained = mcp.recv_all_until_eof(timeout=5.0)
            assert mcp.proc is not None
            rc = mcp.proc.wait(timeout=3.0)
            self.assertEqual(rc, 0)
            self.assertEqual({r["id"] for r in drained}, {300, 301, 302})
            for r in drained:
                self.assertFalse(r["result"].get("isError", False))
                self.assertIn("example.com", r["result"]["content"][0]["text"])

    def test_no_pycache_written_inside_bundle_dir(self) -> None:
        """Running search_mcp.py from an isolated copy must never create __pycache__ (protects .app codesign)."""
        import shutil
        import tempfile

        with tempfile.TemporaryDirectory(prefix="smcp-bundle-") as td:
            shutil.copy2(_MCP_SCRIPT, os.path.join(td, "search_mcp.py"))
            shutil.copy2(os.path.join(_MCP_DIR, "search_client.py"), os.path.join(td, "search_client.py"))
            env = os.environ.copy()
            env.pop("PYTHONDONTWRITEBYTECODE", None)
            proc = subprocess.run(
                [sys.executable, os.path.join(td, "search_mcp.py")],
                input=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}) + "\n",
                text=True,
                capture_output=True,
                env=env,
                timeout=10,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(json.loads(proc.stdout.strip()).get("id"), 1)
            self.assertFalse(
                os.path.exists(os.path.join(td, "__pycache__")),
                "search_mcp.py created __pycache__ beside itself, which invalidates Search.app codesign",
            )

    def test_gemini_profile_5_tools_e2e_and_from_tag(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(
            srv.socket_path, srv.temp_dir, extra_args=["--profile", "gemini"]
        ) as mcp:
            init = mcp.rpc("initialize", {"protocolVersion": "2025-03-26"}, mid=1)
            self.assertLessEqual(len(init["result"]["instructions"]), INSTRUCTIONS_CHAR_BUDGET)

            tools = mcp.rpc("tools/list", mid=2)["result"]["tools"]
            self.assertEqual(len(tools), 5)
            self.assertEqual({t["name"] for t in tools}, GEMINI_EXPECTED_TOOLS)
            for tool in tools:
                issues = _find_untyped_schema_nodes(tool["inputSchema"], tool["name"])
                self.assertEqual(issues, [], f"Gemini schema issue in {tool['name']}: {issues}")
                if tool["name"] == "web_inspect":
                    self.assertTrue(tool["annotations"]["readOnlyHint"])
            compact_bytes = len(json.dumps(tools, separators=(",", ":")).encode("utf-8"))
            self.assertLessEqual(
                compact_bytes,
                GEMINI_SCHEMA_BYTE_BUDGET,
                f"gemini tools/list exceeded budget: {compact_bytes} B > {GEMINI_SCHEMA_BYTE_BUDGET} B",
            )

            # 1. web_inspect(mode="tabs") sends from="gemini"
            tabs_r = mcp.rpc("tools/call", {"name": "web_inspect", "arguments": {"mode": "tabs"}}, mid=3)
            self.assertFalse(tabs_r["result"].get("isError", False))
            self.assertIn("Access:", tabs_r["result"]["content"][0]["text"])
            self.assertEqual(srv.requests_for("a.tabs")[-1].get("from"), "gemini")

            # 2. web_browse (reader + multi-URL)
            br = mcp.rpc(
                "tools/call",
                {"name": "web_browse", "arguments": {"url": "https://gem.test/doc", "mode": "reader"}},
                mid=4,
            )
            self.assertFalse(br["result"].get("isError", False))
            self.assertIn("# gem.test/doc", br["result"]["content"][0]["text"])

            # 3. web_run with match, optional banner, observe=diff, auto_close=True
            run_ok = mcp.rpc(
                "tools/call",
                {
                    "name": "web_run",
                    "arguments": {
                        "url": "https://gem.test/form",
                        "auto_close": True,
                        "steps": [
                            {"do": "click", "match": "Missing Cookie", "optional": True},
                            {"do": "fill", "match": "Search", "value": "gemini-fast"},
                            {"do": "click", "match": "Submit"},
                        ],
                    },
                },
                mid=5,
            )
            self.assertFalse(run_ok["result"].get("isError", False), run_ok)
            self.assertIn("gemini-fast", run_ok["result"]["content"][0]["text"])

            # web_run failing step MUST set MCP isError: True
            run_err = mcp.rpc(
                "tools/call",
                {
                    "name": "web_run",
                    "arguments": {
                        "url": "https://gem.test/err",
                        "auto_close": True,
                        "steps": [{"do": "click", "match": "DoesNotExist"}],
                    },
                },
                mid=6,
            )
            self.assertTrue(run_err["result"].get("isError", False), run_err)

            # 4. web_tab open + pending dialog int counter on web_inspect(page) + capture + eval spill + existing-tab auto_close
            opened = mcp.rpc("tools/call", {"name": "web_tab", "arguments": {"action": "open", "url": "https://gem.test/live"}}, mid=7)
            self.assertFalse(opened["result"].get("isError", False))
            opened_tid = srv.tabs[-1].id
            srv.queue_dialog(opened_tid, kind="alert", message="Notice!")
            pg_with_dlg = mcp.rpc("tools/call", {"name": "web_inspect", "arguments": {"mode": "page"}}, mid=11)
            self.assertFalse(pg_with_dlg["result"].get("isError", False), pg_with_dlg)
            self.assertIn("dialogs: 1", pg_with_dlg["result"]["content"][0]["text"])

            cap = mcp.rpc("tools/call", {"name": "web_inspect", "arguments": {"mode": "capture", "inline": False}}, mid=8)
            self.assertFalse(cap["result"].get("isError", False))
            cap_text = cap["result"]["content"][0]["text"]
            self.assertIn("saved:", cap_text)
            self.assertIn("gem.test/live", cap_text)

            # web_eval oversized output > 24KB auto-spills to /tmp/gweb-out-*.txt
            srv.js_handler = lambda tab, code: ("X" * 30_000) if code == "BIG" else 42
            ev = mcp.rpc("tools/call", {"name": "web_eval", "arguments": {"code": "BIG"}}, mid=9)
            self.assertFalse(ev["result"].get("isError", False))
            ev_text = ev["result"]["content"][0]["text"]
            self.assertIn("[output spilled to ", ev_text)
            self.assertIn("gweb-out-", ev_text)
            # Clean up spilled file
            for line in ev_text.splitlines():
                if line.startswith("[output spilled to "):
                    sp = line[len("[output spilled to "):].split(" ", 1)[0].strip()
                    if os.path.exists(sp):
                        os.unlink(sp)

            # web_run on existing tab with auto_close=True must NOT attach observe="diff" after trailing close
            srv.clear_requests()
            run_close = mcp.rpc(
                "tools/call",
                {
                    "name": "web_run",
                    "arguments": {
                        "tabId": opened_tid,
                        "auto_close": True,
                        "steps": [{"do": "fill", "match": "Search", "value": "bye"}],
                    },
                },
                mid=10,
            )
            self.assertFalse(run_close["result"].get("isError", False), run_close)
            last_batch_req = srv.requests_for("a.batch")[-1]
            self.assertNotIn("observe", last_batch_req)
            self.assertIsNone(srv.get_tab(opened_tid))

        # Verify SEARCH_MCP_FROM=settings override (used by GeminiLink.swift health check)
        with MockSearchServer() as srv, StdioMcpProcess(
            srv.socket_path,
            srv.temp_dir,
            extra_args=["--profile", "gemini"],
            extra_env={"SEARCH_MCP_FROM": "settings"},
        ) as mcp:
            r = mcp.rpc("tools/call", {"name": "web_inspect", "arguments": {"mode": "tabs"}}, mid=1)
            self.assertFalse(r["result"].get("isError", False))
            self.assertEqual(srv.requests_for("a.tabs")[-1].get("from"), "settings")

    def test_notifications_cancelled_aborts_inflight_tool_call(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(srv.socket_path, srv.temp_dir) as mcp:
            # Ensure server is warm and listening on stdin before timing cancellation
            self.assertEqual(mcp.rpc("ping", mid=1)["result"], {})
            srv.set_delay("a.read", 2.0)

            # 1. Mid-flight cancellation (socket already blocked in recv)
            t0 = time.monotonic()
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "id": 501,
                    "method": "tools/call",
                    "params": {"name": "read_page", "arguments": {}},
                }
            )
            time.sleep(0.08)
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/cancelled",
                    "params": {"requestId": 501, "reason": "user aborted"},
                }
            )
            reply = mcp.recv_json(timeout=1.5)
            elapsed = time.monotonic() - t0
            self.assertEqual(reply["id"], 501)
            self.assertTrue(reply["result"].get("isError", False))
            self.assertLess(elapsed, 0.8, f"cancelled request took too long: {elapsed:.2f}s")

            # 2. Immediate back-to-back cancellation (before worker enters ask_socket)
            t1 = time.monotonic()
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "id": 502,
                    "method": "tools/call",
                    "params": {"name": "read_page", "arguments": {}},
                }
            )
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/cancelled",
                    "params": {"requestId": 502, "reason": "immediate abort"},
                }
            )
            reply2 = mcp.recv_json(timeout=1.5)
            elapsed2 = time.monotonic() - t1
            self.assertEqual(reply2["id"], 502)
            self.assertTrue(reply2["result"].get("isError", False))
            self.assertLess(elapsed2, 0.8, f"immediate cancelled request took too long: {elapsed2:.2f}s")

    def test_bounded_stdin_eof_does_not_hang_on_stalled_socket(self) -> None:
        with MockSearchServer() as srv, StdioMcpProcess(
            srv.socket_path,
            srv.temp_dir,
            extra_env={"SEARCH_MCP_SHUTDOWN_GRACE": "0.25"},
        ) as mcp:
            srv.set_delay("a.read", 3.0)
            t0 = time.monotonic()
            mcp.send_json(
                {
                    "jsonrpc": "2.0",
                    "id": 601,
                    "method": "tools/call",
                    "params": {"name": "read_page", "arguments": {}},
                }
            )
            time.sleep(0.05)
            mcp.close_stdin()
            assert mcp.proc is not None
            rc = mcp.proc.wait(timeout=2.0)
            elapsed = time.monotonic() - t0
            self.assertEqual(rc, 0)
            self.assertLess(elapsed, 1.2, f"EOF shutdown hung too long: {elapsed:.2f}s")


if __name__ == "__main__":
    unittest.main()
