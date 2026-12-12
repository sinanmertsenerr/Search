#!/usr/bin/env python3
"""End-to-end headless mock test suite covering all 21 tools in `mcp/search_mcp.py`.

Exercises every MCP tool, batch/browse optimizations, schema/payload bounds,
dialog decorations, error handling, and token-efficiency golden regressions
against `MockSearchServer`. Pure Python 3 stdlib only.

Run with:
    python3 -m unittest mcp/tests/test_mcp_mock.py -v
"""

from __future__ import annotations

import base64
import json
import os
import re
import stat
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

_TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
_MCP_DIR = os.path.dirname(_TESTS_DIR)
for _p in (_MCP_DIR, _TESTS_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from mock_server import MockElement, MockSearchServer  # noqa: E402
import search_client as sc  # noqa: E402
import search_mcp  # noqa: E402


class _McpMockTestBase(unittest.TestCase):
    """Provides a fresh MockSearchServer bound to `search_mcp` per test."""

    def setUp(self) -> None:
        self.srv = MockSearchServer()
        self.srv.start()
        self._orig_client = search_mcp.client
        self._orig_initial_client = search_mcp._initial_client
        self._orig_socket = search_mcp.SOCKET
        self._orig_initial_socket = search_mcp._initial_socket
        self._orig_shot_dir = os.environ.get("SEARCH_SCREENSHOT_DIR")

        os.environ["SEARCH_SCREENSHOT_DIR"] = self.srv.temp_dir
        fresh_client = sc.SearchClient(socket_path=self.srv.socket_path, auto_launch=False, from_tag="claude")
        search_mcp.client = fresh_client
        search_mcp._initial_client = fresh_client
        search_mcp.SOCKET = self.srv.socket_path
        search_mcp._initial_socket = self.srv.socket_path
        search_mcp.current["id"] = None
        search_mcp.shots.clear()
        search_mcp.shot_order.clear()
        search_mcp.recording.update(on=False, frames=[])

    def tearDown(self) -> None:
        search_mcp.client.close_pool()
        search_mcp.client = self._orig_client
        search_mcp._initial_client = self._orig_initial_client
        search_mcp.SOCKET = self._orig_socket
        search_mcp._initial_socket = self._orig_initial_socket
        search_mcp.current["id"] = None
        search_mcp.shots.clear()
        search_mcp.shot_order.clear()
        search_mcp.recording.update(on=False, frames=[])
        if self._orig_shot_dir is None:
            os.environ.pop("SEARCH_SCREENSHOT_DIR", None)
        else:
            os.environ["SEARCH_SCREENSHOT_DIR"] = self._orig_shot_dir
        self.srv.stop()

    def call_text(self, name: str, args: dict | None = None) -> str:
        content = search_mcp.call(name, args or {})
        self.assertTrue(content)
        return content[-1]["text"]

    def rpc_call(self, name: str, args: dict | None = None, mid: int = 1) -> dict:
        resp = search_mcp.handle_request(
            {
                "jsonrpc": "2.0",
                "id": mid,
                "method": "tools/call",
                "params": {"name": name, "arguments": args or {}},
            }
        )
        assert resp is not None
        return resp


class TestBrowseTool(_McpMockTestBase):
    def test_browse_reports_load_failure_in_both_profiles(self) -> None:
        bad, good = "https://bad.test/", "https://good.test/"
        self.srv.register_page(bad, failure="navigation failed")
        self.srv.register_page(good, title="Healthy")
        tabs = len(self.srv.tabs)
        for tool in ("browse", "web_browse"):
            for args in ({"url": bad}, {"urls": [bad, good]}):
                result = self.rpc_call(tool, args)["result"]
                self.assertTrue(result["isError"])
                body = result["content"][0]["text"]
                self.assertIn("navigation failed", body)
                if "urls" in args:
                    self.assertIn("Healthy", body)
                self.assertEqual(len(self.srv.tabs), tabs)
        self.assertEqual(len(self.srv.requests_for("a.read")), 2)

    def test_audit_pins_tab_across_concurrent_session_change(self) -> None:
        client = search_mcp.client
        other = client.open("https://other.test/")["id"]
        target = client.open("https://target.test/")["id"]
        read = client.read

        def switch_after_read(*args, **kwargs):
            reply = read(*args, **kwargs)
            client.current_tab = other
            return reply

        with mock.patch.object(client, "read", side_effect=switch_after_read):
            self.call_text("web_inspect", {"mode": "audit"})
        for verb in ("a.read", "a.console", "a.network"):
            self.assertEqual(self.srv.requests_for(verb)[0]["id"], target)
        self.assertEqual(client.current_tab, other)

    def test_audit_overlaps_slow_requests_without_changing_output(self) -> None:
        tid = search_mcp.client.open("https://audit.test/")["id"]
        for verb in ("a.read", "a.console", "a.network"):
            self.srv.set_delay(verb, 0.02)
        args = {"mode": "audit", "tabId": tid}
        expected = self.call_text("web_inspect", args)
        barrier = threading.Barrier(3, timeout=2)

        def overlap(req):
            barrier.wait()
            return 0

        for verb in ("a.read", "a.console", "a.network"):
            self.srv.set_delay(verb, overlap)
        self.assertEqual(self.call_text("web_inspect", args), expected)
        self.assertFalse(barrier.broken)

    def test_browse_single_modes_and_keep_open(self) -> None:
        self.srv.register_page(
            "https://mcp-browse.test/doc",
            title="MCP Doc",
            body_text="Hello world " * 40,
            console=[
                {"level": "info", "time": 1, "text": "boot"},
                {"level": "error", "time": 2, "text": "CrashError: bad state"},
            ],
            network=[
                {"method": "GET", "url": "https://mcp-browse.test/doc", "type": "document", "status": 200, "ms": 10, "time": 1},
                {"method": "GET", "url": "https://mcp-browse.test/fail", "type": "fetch", "status": 500, "ms": 15, "time": 2},
            ],
        )
        base_tabs = len(self.srv.tabs)

        # read + viewportOnly + mobile + wait + auto-close
        out_read = self.call_text(
            "browse",
            {
                "url": "https://mcp-browse.test/doc",
                "mode": "read",
                "viewportOnly": True,
                "mobile": True,
                "wait": {"idle": True},
            },
        )
        self.assertIn("MCP Doc", out_read)
        self.assertNotIn("(offscreen)", out_read)
        self.assertEqual(len(self.srv.tabs), base_tabs)

        # text + maxChars
        out_text = self.call_text(
            "browse",
            {"url": "https://mcp-browse.test/doc", "mode": "text", "maxChars": 40},
        )
        self.assertIn("MCP Doc", out_text)
        self.assertLess(len(out_text), 120)

        # js mode auto-inferred when `js` given
        out_js = self.call_text("browse", {"url": "https://mcp-browse.test/doc", "js": "document.title"})
        self.assertEqual(out_js, "MCP Doc")

        # audit mode proves 3-way concurrency
        self.srv.set_delay("a.read", 0.04)
        self.srv.set_delay("a.console", 0.04)
        self.srv.set_delay("a.network", 0.04)
        self.srv.reset_concurrency()
        out_audit = self.call_text("browse", {"url": "https://mcp-browse.test/doc", "mode": "audit"})
        self.assertIn("CrashError", out_audit)
        self.assertIn("500", out_audit)
        self.assertGreaterEqual(self.srv.max_concurrent, 2)
        self.srv.clear_delays()

        # keepOpen=False cleanup on error
        err_resp = self.rpc_call("browse", {"url": "https://mcp-browse.test/doc", "mode": "js", "js": "throw boom"})
        self.assertTrue(err_resp["result"].get("isError"))
        self.assertEqual(len(self.srv.tabs), base_tabs)

        # keepOpen=True updates current["id"] and prepends tabId so follow-up calls work immediately
        kept = self.call_text("browse", {"url": "https://mcp-browse.test/doc", "keepOpen": True})
        m = re.match(r"^tabId:\s*(\S+)", kept)
        self.assertIsNotNone(m, f"expected leading tabId line, got: {kept[:80]!r}")
        assert m is not None
        kept_id = m.group(1)
        self.assertEqual(search_mcp.current["id"], kept_id)
        self.assertEqual(len(self.srv.tabs), base_tabs + 1)
        follow = self.call_text("javascript_tool", {"code": "document.title"})
        self.assertEqual(follow, "MCP Doc")
        self.call_text("tabs_close")
        self.assertEqual(len(self.srv.tabs), base_tabs)

    def test_browse_multi_url_parallel_order_isolation_cleanup(self) -> None:
        urls = [f"https://mcp-par.test/u{i}" for i in range(5)]
        for i, u in enumerate(urls):
            self.srv.register_page(u, title=f"Site {i}", body_text=f"Payload {i}")
        self.srv.inject_error(
            "a.open",
            "host unreachable",
            once=True,
            predicate=lambda req: req.get("url") == urls[1],
        )
        self.srv.set_delay("a.open", 0.04)
        self.srv.reset_concurrency()
        base_tabs = len(self.srv.tabs)

        t0 = time.monotonic()
        out = self.call_text("browse", {"urls": urls, "mode": "text", "workers": 5})
        elapsed = time.monotonic() - t0

        # Order preserved, partial error isolated
        positions = [out.index(f"=== [{i + 1}/5] {u} ===") for i, u in enumerate(urls)]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("ERROR (https://mcp-par.test/u1): host unreachable", out)
        self.assertIn("Payload 0", out)
        self.assertIn("Payload 4", out)
        self.assertGreaterEqual(self.srv.max_concurrent, 3)
        self.assertLess(elapsed, 0.16)
        self.assertEqual(len(self.srv.tabs), base_tabs)


class TestBatchAndTokenEfficiency(_McpMockTestBase):
    def test_batch_full_verbs_aliases_carryover_modes_and_dialogs(self) -> None:
        self.srv.register_page(
            "https://mcp-batch.test/step1",
            title="Step 1",
            console=[{"level": "error", "time": 1, "text": "warn-err"}],
            network=[{"method": "GET", "url": "https://mcp-batch.test/fail", "type": "fetch", "status": 404, "ms": 5, "time": 1}],
        )
        self.srv.register_page("https://mcp-batch.test/step2", title="Step 2")
        base_tabs = len(self.srv.tabs)

        # Full end-to-end open -> navigate -> fill -> click -> scroll -> drag -> sleep -> wait -> read -> console -> network -> close
        out = self.call_text(
            "batch",
            {
                "steps": [
                    {"do": "open", "url": "https://mcp-batch.test/step1"},
                    {"do": "fill", "ref": "r3", "value": "alpha"},
                    {"do": "click", "coordinate": [500, 180], "modifiers": "shift"},
                    {"do": "scroll", "scroll_direction": "down", "scroll_amount": 2},
                    {"do": "drag", "ref": "r4", "to_coordinate": [200, 200]},
                    {"do": "sleep", "seconds": 0.01},
                    {"do": "wait", "idle": True},
                    {"do": "read"},
                    {"do": "console", "onlyErrors": True},
                    {"do": "network", "onlyFailed": True},
                    {"do": "navigate", "url": "https://mcp-batch.test/step2"},
                    {"do": "close"},
                ],
                "output": "compact",
            },
        )
        self.assertIn("2. fill: ok", out)
        self.assertIn("3. click: ok", out)
        self.assertIn('value="alpha"', out)
        self.assertIn("warn-err", out)
        self.assertIn("404", out)
        self.assertIn("Step 2", out)
        self.assertEqual(len(self.srv.tabs), base_tabs)

        # Open without close updates search_mcp.current["id"]
        self.call_text("batch", {"steps": [{"do": "open", "url": "https://mcp-batch.test/step1"}]})
        tid = search_mcp.current["id"]
        self.assertIsNotNone(tid)
        assert tid is not None

        # Output modes: last (with earlier dialog decoration!), all, errors, stopOnError=False
        self.srv.queue_dialog(tid, kind="alert", message="Heads up!")
        out_last = self.call_text(
            "batch",
            {"steps": [{"do": "click", "ref": "r4"}, {"do": "js", "code": "document.title"}], "output": "last"},
        )
        self.assertIn("Step 1", out_last)
        self.assertIn("Heads up!", out_last)

        out_all = self.call_text(
            "batch",
            {"steps": [{"do": "click", "ref": "r4"}, {"do": "js", "code": "1+1"}], "output": "all"},
        )
        self.assertIn('"at":', out_all)

        out_err_ok = self.call_text(
            "batch",
            {"steps": [{"do": "click", "ref": "r4"}, {"do": "js", "code": "1+1"}], "output": "errors"},
        )
        self.assertIn("0 errors", out_err_ok)

        out_keep = self.call_text(
            "batch",
            {
                "steps": [{"do": "js", "code": "throw fail1"}, {"do": "js", "code": "1+1"}],
                "output": "all",
                "stopOnError": False,
            },
        )
        self.assertIn("1. js: error:", out_keep)
        self.assertIn("2. js: 2", out_keep)

    def test_token_efficiency_golden_regression(self) -> None:
        """Golden regression: compound batch/browse & read_page(diff=True) drastically cut calls and tokens."""
        dense_elements = (
            [
                {"ref": f"r{i}", "role": "button", "name": f"Action Button Number {i}", "x": 100, "y": 40 + i * 15}
                for i in range(1, 36)
            ]
            + [{"ref": "r36", "role": "textbox", "name": "Query", "x": 200, "y": 100}]
            + [
                {"ref": f"r{i}", "role": "link", "name": f"Footer Link {i}", "href": f"/f/{i}", "x": 100, "y": 1500, "offscreen": True}
                for i in range(37, 45)
            ]
        )
        self.srv.register_page("https://golden.test/app", title="Golden App", elements=dense_elements)

        # (A) Granular 6-step form workflow (6 separate MCP calls)
        granular_outputs = [
            self.call_text("tabs_create", {"url": "https://golden.test/app"}),
            self.call_text("form_input", {"ref": "r36", "value": "fast"}),
            self.call_text("computer", {"action": "left_click", "ref": "r1"}),
            self.call_text("computer", {"action": "hover", "ref": "r2"}),
            self.call_text("computer", {"action": "scroll", "scroll_direction": "down", "scroll_amount": 2}),
            self.call_text("javascript_tool", {"code": "document.title"}),
            self.call_text("tabs_close"),
        ]
        granular_chars = sum(len(s) for s in granular_outputs)

        # (B) Equivalent workflow via 1 batch(output="last") call (ending with js + close, or open..js)
        batch_last = self.call_text(
            "batch",
            {
                "steps": [
                    {"do": "open", "url": "https://golden.test/app"},
                    {"do": "fill", "ref": "r36", "value": "fast"},
                    {"do": "click", "ref": "r1"},
                    {"do": "hover", "ref": "r2"},
                    {"do": "scroll", "scroll_direction": "down", "scroll_amount": 2},
                    {"do": "js", "code": "document.title"},
                    {"do": "close"},
                ],
                "output": "last",
            },
        )
        # 1 call instead of 7, and >= 75% smaller response payload
        self.assertLess(len(batch_last), granular_chars * 0.25, f"batch(last)={len(batch_last)} vs granular={granular_chars}")

        # (C) 5-step read workflow: granular (tabs_create + form_input + click + read_page + tabs_close) vs batch(compact) vs browse(viewportOnly)
        g_read = [
            self.call_text("tabs_create", {"url": "https://golden.test/app"}),
            self.call_text("form_input", {"ref": "r36", "value": "q"}),
            self.call_text("computer", {"action": "left_click", "ref": "r1"}),
            self.call_text("read_page"),
            self.call_text("tabs_close"),
        ]
        g_read_chars = sum(len(s) for s in g_read)

        b_compact = self.call_text(
            "batch",
            {
                "steps": [
                    {"do": "open", "url": "https://golden.test/app"},
                    {"do": "fill", "ref": "r36", "value": "q"},
                    {"do": "click", "ref": "r1"},
                    {"do": "read", "viewport_only": True},
                    {"do": "close"},
                ],
                "output": "compact",
            },
        )
        self.assertLess(len(b_compact), g_read_chars)

        browse_vp = self.call_text("browse", {"url": "https://golden.test/app", "mode": "read", "viewportOnly": True})
        self.assertLess(len(browse_vp), len(g_read[0]) + len(g_read[3]) + len(g_read[4]))

        # (D) Repeated read_page(diff=True) vs full read_page on 44-element page (>= 75% reduction!)
        self.call_text("tabs_create", {"url": "https://golden.test/app"})
        full_read = self.call_text("read_page", {"diff": True})
        self.call_text("form_input", {"ref": "r36", "value": "changed"})
        diff_read = self.call_text("read_page", {"diff": True})
        self.assertIn("unchanged:", diff_read)
        self.assertLess(
            len(diff_read),
            len(full_read) * 0.25,
            f"diff read ({len(diff_read)} chars) not >=75% smaller than full ({len(full_read)} chars)",
        )
        self.call_text("tabs_close")


class TestAllRemainingMcpTools(_McpMockTestBase):
    def test_tabs_context_create_close_show_resize_and_navigate(self) -> None:
        # tabs_context preserves "\n\n" separator (ClaudeLink.swift) and sends from="claude"
        ctx = self.call_text("tabs_context")
        self.assertIn("\n\nAccess: Your tabs too.", ctx)
        self.assertEqual(self.srv.requests[-1].get("from"), "claude")

        # tabs_create passes wait=False & seconds
        self.call_text("tabs_create", {"url": "https://create.test/a", "wait": False, "seconds": 5})
        open_req = self.srv.requests_for("a.open")[-1]
        self.assertIs(open_req.get("wait"), False)
        self.assertEqual(open_req.get("seconds"), 5.0)
        tid = search_mcp.current["id"]
        assert tid is not None

        # tabs_create(private=True) skips redundant 2nd a.tabs when server returns shy: True
        self.srv.clear_requests()
        self.call_text("tabs_create", {"url": "https://create.test/priv", "private": True})
        self.assertEqual([r["do"] for r in self.srv.requests], ["a.open"])
        priv_id = search_mcp.current["id"]
        assert priv_id is not None
        self.assertIn(f"closed {priv_id}", self.call_text("tabs_close", {"tabId": priv_id}))

        # Legacy server omitting shy triggers fallback check + closes leaked tab + Refused
        self.srv.simulate_legacy_no_private = True
        with self.assertRaisesRegex(sc.Refused, "private tab"):
            self.call_text("tabs_create", {"url": "https://create.test/priv2", "private": True})
        self.srv.simulate_legacy_no_private = False

        # tab_show + resize_page
        shown = self.call_text("tab_show", {"tabId": tid})
        self.assertIn("in front:", shown)
        resized = self.call_text("resize_page", {"tabId": tid, "width": 390, "height": 844, "mobile": True})
        self.assertIn("390×844 as a phone", resized)
        self.assertIn("reloaded with that user agent", resized)

        # navigate with wait=False, seconds, and diff invalidation (Phase 2 Agent.swift)
        self.call_text("read_page", {"tabId": tid, "diff": True})
        self.call_text("navigate", {"tabId": tid, "url": "https://create.test/b", "wait": False, "seconds": 7})
        nav_req = self.srv.requests_for("a.navigate")[-1]
        self.assertIs(nav_req.get("wait"), False)
        self.assertEqual(nav_req.get("seconds"), 7.0)
        bad_nav = self.rpc_call("navigate", {"tabId": tid, "url": "https://create.test/b", "wait": "nope"})
        self.assertTrue(bad_nav["result"].get("isError"))
        # First read after navigate must be full snapshot (not diff)
        after_nav = self.call_text("read_page", {"tabId": tid, "diff": True})
        self.assertIn("https://create.test/b", after_nav)
        self.assertNotIn("unchanged:", after_nav)

        # tabs_context when yours=False
        self.srv.set_access(yours=False, level="Its own tabs")
        ctx_own = self.call_text("tabs_context")
        self.assertIn("\n\nAccess: Its own tabs ([claude] tabs only).", ctx_own)
        with self.assertRaises(sc.Refused):
            self.call_text("tab_show", {"tabId": tid})

    def test_read_find_text_js_wait_and_form_input(self) -> None:
        self.srv.register_page("https://inspect.test/", title="Inspect", body_text="X" * 200)
        self.call_text("tabs_create", {"url": "https://inspect.test/"})
        tid = search_mcp.current["id"]
        assert tid is not None

        # read_page(filter="all", viewport_only=True)
        rp_all = self.call_text("read_page", {"filter": "all"})
        self.assertIn("Hero Banner", rp_all)
        self.assertIn("(offscreen)", rp_all)
        rp_vp = self.call_text("read_page", {"viewport_only": True})
        self.assertNotIn("(offscreen)", rp_vp)

        # find
        found = self.call_text("find", {"query": "Submit", "max": 5})
        self.assertIn("Submit", found)
        self.assertEqual(self.call_text("find", {"query": "nonexistent_xyz_token"}), "nothing found")

        # get_page_text with max_chars
        pt = self.call_text("get_page_text", {"max_chars": 30})
        self.assertIn("[… cut]", pt)
        self.assertIn("X" * 30, pt)

        # javascript_tool with max_chars truncation
        self.srv.get_tab(tid).js_results["big()"] = "Z" * 200  # type: ignore[union-attr]
        js_out = self.call_text("javascript_tool", {"code": "big()", "max_chars": 40})
        self.assertIn("truncated: showing 40 of 200 chars", js_out)

        # form_input & wait_for
        self.assertIn("true", self.call_text("form_input", {"ref": "r3", "value": "typed"}))
        self.assertIn("true", self.call_text("wait_for", {"idle": True, "seconds": 2}))

    def test_console_and_network_tools(self) -> None:
        self.call_text("tabs_create", {"url": "https://logs.test/"})
        tid = search_mcp.current["id"]
        assert tid is not None
        self.srv.add_console_message(tid, "hello info", level="info")
        self.srv.add_console_message(tid, "fatal error 500", level="error")
        self.srv.add_network_request(tid, "https://logs.test/ok", status=200)
        self.srv.add_network_request(tid, "https://logs.test/bad", status=503)

        con_err = self.call_text("read_console_messages", {"onlyErrors": True})
        self.assertIn("fatal error 500", con_err)
        self.assertNotIn("hello info", con_err)

        net_fail = self.call_text("read_network_requests", {"failed_only": True})
        self.assertIn("503", net_fail)
        self.assertNotIn("/ok", net_fail)

        # Invalid regex through RPC returns isError: True (never -32603)
        r1 = self.rpc_call("read_console_messages", {"pattern": "[bad"})
        self.assertNotIn("error", r1)
        self.assertTrue(r1["result"]["isError"])

        r2 = self.rpc_call("read_network_requests", {"pattern": "(bad"})
        self.assertNotIn("error", r2)
        self.assertTrue(r2["result"]["isError"])

    def test_computer_screenshot_inline_false_save_to_disk_and_actions(self) -> None:
        self.call_text("tabs_create", {"url": "https://comp.test/"})

        # Inline screenshot with scale=0.5 & quality=0.6
        blocks = search_mcp.call("computer", {"action": "screenshot", "scale": 0.5, "quality": 0.6})
        self.assertEqual(len(blocks), 2)
        self.assertEqual(blocks[0]["type"], "image")
        self.assertEqual(blocks[0]["mimeType"], "image/jpeg")
        self.assertIn("imageId: img_1", blocks[1]["text"])
        shot_req = self.srv.requests_for("a.shot")[-1]
        self.assertEqual(shot_req.get("scale"), 0.5)
        self.assertEqual(shot_req.get("quality"), 0.6)

        # inline=False: saves JPEG to disk (0o600, non-colliding) and OMITS base64 image block
        no_inline = search_mcp.call("computer", {"action": "screenshot", "scale": 0.5, "inline": False})
        self.assertEqual(len(no_inline), 1)
        self.assertEqual(no_inline[0]["type"], "text")
        m = re.search(r"saved:\s*(.+)$", no_inline[0]["text"], re.MULTILINE)
        self.assertIsNotNone(m)
        assert m is not None
        saved_path = m.group(1).strip()
        self.assertTrue(os.path.exists(saved_path))
        self.assertEqual(stat.S_IMODE(os.stat(saved_path).st_mode), 0o600)
        with open(saved_path, "rb") as f:
            raw = f.read()
        self.assertEqual(raw[:3], b"\xff\xd8\xff")
        self.assertEqual(raw[-2:], b"\xff\xd9")

        # Second inline=False call in same second does NOT collide or overwrite first
        no_inline2 = search_mcp.call("computer", {"action": "screenshot", "scale": 0.5, "inline": False})
        m2 = re.search(r"saved:\s*(.+)$", no_inline2[0]["text"], re.MULTILINE)
        assert m2 is not None
        saved_path2 = m2.group(1).strip()
        self.assertNotEqual(saved_path, saved_path2)
        self.assertEqual(stat.S_IMODE(os.stat(saved_path2).st_mode), 0o600)

        # save_to_disk=True backwards compatibility: saves AND returns image block
        both = search_mcp.call("computer", {"action": "screenshot", "save_to_disk": True})
        self.assertEqual(len(both), 2)
        self.assertEqual(both[0]["type"], "image")
        self.assertIn("saved:", both[1]["text"])

        # zoom & interaction actions
        zoom = search_mcp.call("computer", {"action": "zoom", "region": [10, 20, 110, 120]})
        self.assertEqual(zoom[0]["type"], "image")
        self.assertIn("from (10, 20)", zoom[1]["text"])

        self.assertIn("true", self.call_text("computer", {"action": "left_click", "ref": "r4"}))
        self.assertIn("true", self.call_text("computer", {"action": "double_click", "coordinate": [100, 100]}))
        self.assertIn("true", self.call_text("computer", {"action": "triple_click", "coordinate": [100, 100]}))
        self.assertIn("true", self.call_text("computer", {"action": "right_click", "ref": "r4"}))
        self.assertIn("true", self.call_text("computer", {"action": "hover", "ref": "r4"}))
        self.assertIn("true", self.call_text("computer", {"action": "left_click_drag", "ref": "r4", "to_coordinate": [200, 200]}))
        self.assertIn("typed", self.call_text("computer", {"action": "type", "ref": "r3", "text": "hi", "keys": True}))
        self.assertIn("true", self.call_text("computer", {"action": "key", "text": "Enter", "repeat": 2}))
        self.assertIn("scrollY", self.call_text("computer", {"action": "scroll", "scroll_direction": "down", "scroll_amount": 2}))
        self.assertIn("into view", self.call_text("computer", {"action": "scroll_to", "ref": "r7"}))
        self.assertEqual(self.call_text("computer", {"action": "wait", "duration": 0.01}), "waited")

    def test_dialog_upload_file_upload_image_and_gif_creator(self) -> None:
        self.call_text("tabs_create", {"url": "https://media.test/"})
        tid = search_mcp.current["id"]
        assert tid is not None

        # handle_dialog: arm answer + list past dialogs
        self.assertIn("answered that way", self.call_text("handle_dialog", {"accept": False}))
        self.srv.queue_dialog(tid, kind="confirm", message="Delete item?")
        listed = self.call_text("handle_dialog")
        self.assertIn("confirm: Delete item? — refused", listed)
        self.assertEqual(self.call_text("handle_dialog"), "nothing was asked")

        # upload_file
        sample = os.path.join(self.srv.temp_dir, "doc.txt")
        with open(sample, "wb") as f:
            f.write(b"file bytes")
        self.assertEqual(self.call_text("upload_file", {"ref": "r9", "paths": [sample]}), "1 file(s) put in the field")

        # upload_image (from screenshot imageId)
        shot_blocks = search_mcp.call("computer", {"action": "screenshot", "scale": 0.5})
        m = re.search(r"imageId:\s*(\S+)", shot_blocks[1]["text"])
        assert m is not None
        img_id = m.group(1)
        self.assertEqual(
            self.call_text("upload_image", {"imageId": img_id, "ref": "r9", "filename": "cap.jpg"}),
            "1 image put in the field",
        )
        self.assertEqual(
            self.call_text("upload_image", {"imageId": img_id, "coordinate": [200, 200]}),
            "1 image dropped",
        )
        with self.assertRaises(sc.Refused):
            self.call_text("upload_image", {"imageId": "img_missing", "ref": "r9"})

        # gif_creator: start -> screenshot -> click -> stop -> export (file + coordinate drop) -> clear
        self.assertIn("recording", self.call_text("gif_creator", {"action": "start_recording"}))
        search_mcp.call("computer", {"action": "screenshot", "scale": 0.5})
        self.call_text("computer", {"action": "left_click", "ref": "r4"})
        stopped = self.call_text("gif_creator", {"action": "stop_recording"})
        self.assertIn("2 frames", stopped)

        exported = self.call_text("gif_creator", {"action": "export", "filename": "demo.gif"})
        self.assertIn("2 frames", exported)
        gif_path = exported.split(": ", 1)[1].strip()
        self.assertTrue(os.path.exists(gif_path))

        dropped = self.call_text("gif_creator", {"action": "export", "filename": "demo.gif", "coordinate": [100, 100]})
        self.assertIn("dropped on the page", dropped)

        self.assertEqual(self.call_text("gif_creator", {"action": "clear"}), "frames discarded")
        with self.assertRaises(sc.Refused):
            self.call_text("gif_creator", {"action": "export"})


class TestAuditFixRegressionsMcp(_McpMockTestBase):
    def test_save_jpeg_temp_fallback_dir_0700_and_symlink_rejection(self) -> None:
        # #2: _ensure_safe_dir creates strict temp dir with mode 0o700 and rejects symlinks
        strict_dir = os.path.join(self.srv.temp_dir, "safe-shots")
        resolved = search_mcp._ensure_safe_dir(strict_dir, strict_temp=True)
        self.assertEqual(resolved, strict_dir)
        self.assertEqual(stat.S_IMODE(os.stat(strict_dir).st_mode), 0o700)

        sym_dir = os.path.join(self.srv.temp_dir, "sym-shots")
        os.symlink(strict_dir, sym_dir)
        self.assertIsNone(search_mcp._ensure_safe_dir(sym_dir, strict_temp=True))

    def test_read_page_plain_seeds_diff_baseline_immediately(self) -> None:
        # #5: read_page() followed by read_page(diff=True) immediately returns delta
        self.call_text("tabs_create", {"url": "https://mcp-seed.test/"})
        full = self.call_text("read_page")
        self.assertIn("https://mcp-seed.test/", full)
        self.call_text("form_input", {"ref": "r3", "value": "seeded"})
        delta = self.call_text("read_page", {"diff": True})
        self.assertIn("unchanged:", delta)
        self.assertIn('value="seeded"', delta)

    def test_upload_image_and_gif_creator_bad_coordinates_return_is_error(self) -> None:
        # #7: malformed coordinate must return MCP isError: True, never JSON-RPC -32603
        self.call_text("tabs_create", {"url": "https://coord-err.test/"})
        shot_blocks = search_mcp.call("computer", {"action": "screenshot", "scale": 0.5})
        m = re.search(r"imageId:\s*(\S+)", shot_blocks[1]["text"])
        assert m is not None
        img_id = m.group(1)

        for bad_coord in ([100], [], "not-a-list", [float("nan"), 1], [True, 2]):
            resp = self.rpc_call("upload_image", {"imageId": img_id, "coordinate": bad_coord})
            self.assertNotIn("error", resp, f"upload_image({bad_coord}) raised JSON-RPC error: {resp}")
            self.assertTrue(resp["result"].get("isError"))

        self.call_text("gif_creator", {"action": "start_recording"})
        search_mcp.call("computer", {"action": "screenshot", "scale": 0.5})
        self.call_text("gif_creator", {"action": "stop_recording"})
        for bad_coord in ([100], [float("nan"), 1]):
            resp = self.rpc_call("gif_creator", {"action": "export", "coordinate": bad_coord})
            self.assertNotIn("error", resp, f"gif_creator({bad_coord}) raised JSON-RPC error: {resp}")
            self.assertTrue(resp["result"].get("isError"))

    def test_computer_wait_nonfinite_bool_and_concurrent_close_no_resurrect(self) -> None:
        # #8: computer(wait) rejects nan/inf/bool/-1 immediately with isError: True
        for bad_dur in (float("nan"), float("inf"), float("-inf"), True, False, -1):
            t0 = time.monotonic()
            resp = self.rpc_call("computer", {"action": "wait", "duration": bad_dur})
            elapsed = time.monotonic() - t0
            self.assertNotIn("error", resp)
            self.assertTrue(resp["result"].get("isError"), f"expected isError for duration={bad_dur!r}")
            self.assertLess(elapsed, 0.05)

        # #8: concurrent tabs_close + _active_client() never resurrects dead current["id"]
        self.call_text("tabs_create", {"url": "https://race.test/"})
        tid = search_mcp.current["id"]
        self.assertIsNotNone(tid)

        stop_flag = threading.Event()
        seen_errors: list[Exception] = []

        def _hammer_active_client() -> None:
            while not stop_flag.is_set():
                try:
                    _ = search_mcp._active_client().current_tab
                    _ = search_mcp.current["id"]
                except Exception as exc:
                    seen_errors.append(exc)

        hammer = threading.Thread(target=_hammer_active_client, daemon=True)
        hammer.start()
        try:
            self.call_text("tabs_close", {"tabId": tid})
            time.sleep(0.02)
        finally:
            stop_flag.set()
            hammer.join(timeout=1.0)

        self.assertEqual(seen_errors, [])
        self.assertIsNone(search_mcp.current["id"])
        self.assertIsNone(search_mcp.client.current_tab)

    def test_phase2_schemas_selector_settle_and_12_workers(self) -> None:
        # Phase 2 schemas expose navigate.wait, read_page/browse.selector, batch/computer.settle, workers<=12
        by_name = {t["name"]: t["inputSchema"]["properties"] for t in search_mcp.TOOLS}
        self.assertIn("wait", by_name["navigate"])
        self.assertIn("seconds", by_name["navigate"])
        self.assertIn("wait", by_name["tabs_create"])
        self.assertIn("selector", by_name["browse"])
        self.assertIn("selector", by_name["read_page"])
        self.assertEqual(by_name["browse"]["workers"].get("maximum"), 12)
        self.assertIn("settle", by_name["batch"])
        self.assertIn("settle", by_name["computer"])

        # read_page(selector=...) scopes output, errors on missing, does NOT poison full-page diff baseline
        self.call_text("tabs_create", {"url": "https://mcp-p2.test/"})
        self.call_text("read_page")  # seed full-page baseline
        scoped = self.call_text("read_page", {"selector": "#search-input"})
        self.assertIn("[r3] textbox", scoped)
        self.assertNotIn("[r4] button", scoped)
        missing = self.rpc_call("read_page", {"selector": "#missing"})
        self.assertTrue(missing["result"].get("isError"))
        self.assertIn("no element matches selector", missing["result"]["content"][0]["text"])
        delta = self.call_text("read_page", {"diff": True})
        self.assertIn("unchanged:", delta)

        # browse(selector=...) forwards selector
        b_sel = self.call_text("browse", {"url": "https://mcp-p2.test/b", "selector": "#search-input"})
        self.assertIn("[r3] textbox", b_sel)
        self.assertNotIn("[r4] button", b_sel)

        # computer & batch settle=False + per-step override + non-bool rejection
        self.srv.clear_requests()
        self.call_text("computer", {"action": "left_click", "ref": "r4", "settle": False})
        self.assertIs(self.srv.requests_for("a.click")[-1].get("settle"), False)
        self.call_text("computer", {"action": "type", "ref": "r3", "text": "a", "settle": False})
        self.assertIs(self.srv.requests_for("a.type")[-1].get("settle"), False)
        self.call_text("computer", {"action": "key", "text": "Enter", "settle": False})
        self.assertIs(self.srv.requests_for("a.key")[-1].get("settle"), False)
        self.call_text("computer", {"action": "left_click_drag", "ref": "r4", "to_coordinate": [200, 200], "settle": False})
        self.assertIs(self.srv.requests_for("a.drag")[-1].get("settle"), False)
        self.call_text("computer", {"action": "left_click", "ref": "r4"})
        self.assertNotIn("settle", self.srv.requests_for("a.click")[-1])
        self.assertTrue(self.rpc_call("computer", {"action": "left_click", "ref": "r4", "settle": "no"})["result"].get("isError"))

        self.srv.clear_requests()
        self.call_text(
            "batch",
            {
                "steps": [
                    {"do": "click", "ref": "r4"},
                    {"do": "key", "keys": "Enter", "settle": True},
                ],
                "settle": False,
            },
        )
        steps_sent = self.srv.requests_for("a.batch")[-1]["steps"]
        self.assertIs(steps_sent[0].get("settle"), False)
        self.assertIs(steps_sent[1].get("settle"), True)
        self.assertTrue(self.rpc_call("batch", {"steps": [{"do": "click", "ref": "r4"}], "settle": "no"})["result"].get("isError"))

        # browse(urls=[12 urls], workers=12) fans out beyond old cap of 6
        self.call_text("tabs_close")
        urls12 = [f"https://mcp-12.test/u{i}" for i in range(12)]
        self.srv.set_delay("a.open", 0.045)
        self.srv.reset_concurrency()
        out12 = self.call_text("browse", {"urls": urls12, "mode": "text", "workers": 12})
        self.assertIn("=== [12/12] https://mcp-12.test/u11 ===", out12)
        self.assertGreaterEqual(self.srv.max_concurrent, 8)

    def test_p0_fixes_batch_is_error_images_tabid_key_aliases_selectors_and_no_hijack(self) -> None:
        # 1. read_page() without tabId must NOT hijack current['id']!
        search_mcp.current["id"] = None
        self.call_text("read_page", {})
        self.assertIsNone(search_mcp.current["id"])

        # 2. batch failing step MUST set MCP isError: True on JSON-RPC response
        err_rpc = search_mcp.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 901,
                "method": "tools/call",
                "params": {
                    "name": "batch",
                    "arguments": {
                        "steps": [{"do": "click", "ref": "r999"}],
                        "stopOnError": True,
                    },
                },
            }
        )
        assert err_rpc is not None
        self.assertTrue(err_rpc["result"].get("isError", False))

        # 3. batch with open + shot(inline=True) + output=last preserves image block AND emits tabId header
        shot_rpc = search_mcp.handle_request(
            {
                "jsonrpc": "2.0",
                "id": 902,
                "method": "tools/call",
                "params": {
                    "name": "batch",
                    "arguments": {
                        "steps": [
                            {"do": "open", "url": "https://p0.test/img"},
                            {"do": "shot", "scale": 0.5, "inline": True},
                        ],
                        "output": "last",
                    },
                },
            }
        )
        assert shot_rpc is not None
        self.assertFalse(shot_rpc["result"].get("isError", False))
        blocks = shot_rpc["result"]["content"]
        self.assertTrue(any(b.get("type") == "image" for b in blocks), blocks)
        txt_blocks = "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")
        self.assertIn("tabId:", txt_blocks)
        self.call_text("tabs_close")

        # 4. computer(key) accepts keys/key/text; computer(screenshot) defaults scale=0.5;
        #    form_input / upload_file / computer accept selector & match; console/network support max_chars
        self.call_text("tabs_create", {"url": "https://p0.test/form"})
        self.srv.clear_requests()
        self.call_text("computer", {"action": "key", "keys": "Enter"})
        self.assertEqual(self.srv.requests_for("a.key")[-1]["keys"], "Enter")
        self.call_text("computer", {"action": "key", "key": "Tab"})
        self.assertEqual(self.srv.requests_for("a.key")[-1]["keys"], "Tab")

        self.call_text("computer", {"action": "screenshot", "inline": False})
        self.assertAlmostEqual(self.srv.requests_for("a.shot")[-1]["scale"], 0.5)

        self.call_text("form_input", {"selector": "#search-input", "value": "by-sel"})
        self.call_text("form_input", {"match": "Search", "value": "by-match"})
        self.call_text("computer", {"action": "left_click", "selector": "#submit-btn"})
        self.call_text("computer", {"action": "left_click", "match": "Submit", "role": "button"})

        # upload_file with selector & match
        with tempfile.NamedTemporaryFile("wb", suffix=".txt", delete=False) as tf:
            tf.write(b"hello")
            tmp_path = tf.name
        try:
            up_sel = self.call_text("upload_file", {"selector": "#file-upload", "paths": [tmp_path]})
            self.assertIn("1 file", up_sel)
            up_match = self.call_text("upload_file", {"match": "Upload", "paths": [tmp_path]})
            self.assertIn("1 file", up_match)
        finally:
            os.unlink(tmp_path)

        # console & network max_chars bound
        tid = search_mcp.current["id"]
        assert tid is not None
        for i in range(15):
            self.srv.add_console_message(tid, f"console payload number {i} " + ("z" * 40), level="log")
            self.srv.add_network_request(tid, f"https://p0.test/api/item/{i}/" + ("q" * 40), status=200)
        con_cut = self.call_text("read_console_messages", {"max_chars": 80})
        self.assertIn("truncated", con_cut)
        net_cut = self.call_text("read_network_requests", {"max_chars": 80})
        self.assertIn("truncated", net_cut)
        self.call_text("tabs_close")


if __name__ == "__main__":
    unittest.main()
