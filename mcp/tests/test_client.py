#!/usr/bin/env python3
"""Headless unittest suite for `mcp/search_client.py` using `MockSearchServer`.

Pure Python 3 standard library only — no Search.app GUI or third-party deps.
Run with:
    python3 -m unittest mcp/tests/test_client.py -v
"""

from __future__ import annotations

import inspect
import json
import os
import re
import socket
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

import mock_server  # noqa: E402
from mock_server import MockSearchServer  # noqa: E402
import search_client as sc  # noqa: E402
from search_client import (  # noqa: E402
    ALL_BATCH_VERBS,
    DEFAULT_SOCKET,
    Refused,
    SearchClient,
    SearchTimeout,
    SnapshotCache,
    SocketUnavailable,
    ask_socket,
    compile_regex_safe,
    filter_viewport_lines,
    normalize_step,
    normalize_world,
    resolve_socket,
    truncate_text,
)


class TestSocketResolutionAndTransport(unittest.TestCase):
    def test_normalize_world(self) -> None:
        self.assertIsNone(normalize_world(None))
        self.assertIsNone(normalize_world("   "))
        self.assertEqual(normalize_world("1"), "test")
        self.assertEqual(normalize_world("test"), "test")
        self.assertEqual(normalize_world("My_World-2!"), "myworld-2")

    def test_resolve_socket_precedence(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(resolve_socket(), DEFAULT_SOCKET)

            os.environ["SEARCH_PROBE"] = "probe1"
            self.assertEqual(
                resolve_socket(),
                os.path.expanduser("~/Library/Application Support/Search (probe1)/bench.sock"),
            )

            os.environ["SEARCH_WORLD"] = "world2"
            self.assertEqual(
                resolve_socket(),
                os.path.expanduser("~/Library/Application Support/Search (world2)/bench.sock"),
            )

            self.assertEqual(
                resolve_socket(world="explicit3"),
                os.path.expanduser("~/Library/Application Support/Search (explicit3)/bench.sock"),
            )

            os.environ["SEARCH_SOCKET"] = "/tmp/env-override.sock"
            self.assertEqual(resolve_socket(world="explicit3"), "/tmp/env-override.sock")
            self.assertEqual(
                resolve_socket(world="explicit3", socket_path="/tmp/arg-override.sock"),
                "/tmp/arg-override.sock",
            )

    def test_ask_socket_breaks_immediately_on_newline_without_eof(self) -> None:
        """Server writes one JSON line + newline and keeps socket open for 2s; client must return immediately."""
        tmp = tempfile.mkdtemp(prefix="smcp-nl-", dir="/tmp")
        sock_path = os.path.join(tmp, "nl.sock")
        srv_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv_sock.bind(sock_path)
        srv_sock.listen(4)
        release = threading.Event()

        def _serve_once() -> None:
            try:
                conn, _ = srv_sock.accept()
            except OSError:
                return
            try:
                conn.recv(4096)
                conn.sendall(b'{"ok":true,"early":1}\n')
                # Hold connection open without closing to prove client doesn't block waiting for EOF
                release.wait(timeout=2.0)
            finally:
                conn.close()

        t = threading.Thread(target=_serve_once, daemon=True)
        t.start()
        try:
            t0 = time.monotonic()
            reply = ask_socket(sock_path, {"do": "a.tabs"}, timeout=2.0, auto_launch=False)
            elapsed = time.monotonic() - t0
            self.assertEqual(reply, {"ok": True, "early": 1})
            self.assertLess(elapsed, 0.25, f"ask_socket waited for EOF ({elapsed:.3f}s)")
        finally:
            release.set()
            t.join(timeout=2.0)
            srv_sock.close()
            if os.path.exists(sock_path):
                os.unlink(sock_path)
            os.rmdir(tmp)

    def test_ask_socket_timeout_raises_search_timeout(self) -> None:
        with MockSearchServer() as srv:
            srv.set_delay("a.tabs", 0.35)
            with self.assertRaises(SearchTimeout) as ctx:
                ask_socket(srv.socket_path, {"do": "a.tabs"}, timeout=0.05, auto_launch=False)
            self.assertIsInstance(ctx.exception, Refused)

    def test_ask_socket_unavailable_raises_socket_unavailable(self) -> None:
        missing = "/tmp/smcp-definitely-missing-999999.sock"
        with self.assertRaises(SocketUnavailable) as ctx:
            ask_socket(missing, {"do": "a.tabs"}, timeout=0.2, auto_launch=False)
        self.assertIsInstance(ctx.exception, Refused)

    def test_ask_socket_malformed_json_raises_refused(self) -> None:
        with MockSearchServer() as srv:
            srv.inject_malformed(1)
            with self.assertRaisesRegex(Refused, "invalid JSON"):
                ask_socket(srv.socket_path, {"do": "a.tabs"}, timeout=2.0, auto_launch=False)

    def test_ask_socket_check_ok_error_and_ok_false(self) -> None:
        with MockSearchServer() as srv:
            # Real a.tabs omits "ok" key; check_ok=True must succeed
            tabs = ask_socket(srv.socket_path, {"do": "a.tabs"}, check_ok=True, auto_launch=False)
            self.assertIn("tabs", tabs)

            # Error key raises when check_ok=True, returns dict when check_ok=False
            srv.inject_error("a.tabs", "simulated failure", once=True)
            with self.assertRaisesRegex(Refused, "simulated failure"):
                ask_socket(srv.socket_path, {"do": "a.tabs"}, check_ok=True, auto_launch=False)

            srv.inject_error("a.tabs", "soft failure", once=True)
            raw = ask_socket(srv.socket_path, {"do": "a.tabs"}, check_ok=False, auto_launch=False)
            self.assertEqual(raw["error"], "soft failure")

            # Explicit {"ok": False} raises when check_ok=True
            srv.errors["a.tabs"] = {"ok": False, "error": "nope"}
            with self.assertRaisesRegex(Refused, "nope"):
                ask_socket(srv.socket_path, {"do": "a.tabs"}, check_ok=True, auto_launch=False)

    def test_ask_socket_from_tag_and_stale_current_tab_clear(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False, from_tag="claude")
            client.tabs()
            self.assertEqual(srv.requests[-1].get("from"), "claude")

            # Explicit "from" is preserved
            client.ask({"do": "a.tabs", "from": "settings"})
            self.assertEqual(srv.requests[-1].get("from"), "settings")

            # No from_tag omits "from"
            cli_client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            cli_client.tabs()
            self.assertNotIn("from", srv.requests[-1])

            # Stale current_tab cleared automatically on "no tab" error
            client.current_tab = "deadbeef"
            with self.assertRaises(Refused):
                client.read()
            self.assertIsNone(client.current_tab)


class TestNormalizeStep(unittest.TestCase):
    def test_all_batch_verbs_accepted(self) -> None:
        samples = {
            "open": {"do": "open", "url": "https://example.com"},
            "close": {"do": "close"},
            "tabs": {"do": "tabs"},
            "navigate": {"do": "navigate", "url": "https://example.com/2"},
            "wait": {"do": "wait", "selector": "#ready"},
            "sleep": {"do": "sleep", "seconds": 0.1},
            "read": {"do": "read"},
            "find": {"do": "find", "query": "Submit"},
            "text": {"do": "text"},
            "js": {"do": "js", "code": "1+1"},
            "click": {"do": "click", "ref": "r1"},
            "hover": {"do": "hover", "ref": "r1"},
            "type": {"do": "type", "text": "abc"},
            "fill": {"do": "fill", "ref": "r3", "value": "val"},
            "key": {"do": "key", "keys": "Enter"},
            "scroll": {"do": "scroll", "dy": 200},
            "focus": {"do": "focus", "ref": "r3"},
            "drag": {"do": "drag", "ref": "r1", "to_ref": "r2"},
            "shot": {"do": "shot", "scale": 0.5},
            "capture": {"do": "capture", "annotate": True},
            "console": {"do": "console", "onlyErrors": True},
            "network": {"do": "network", "onlyFailed": True},
            "resize": {"do": "resize", "width": 800, "height": 600},
            "show": {"do": "show"},
            "dialog": {"do": "dialog", "action": "accept"},
            "dialogs": {"do": "dialogs"},
            "upload": {"do": "upload", "ref": "r9", "files": [{"name": "a.txt", "type": "text/plain", "data": "YQ=="}]},
        }
        self.assertEqual(set(samples.keys()), set(ALL_BATCH_VERBS))
        for verb, step in samples.items():
            norm = normalize_step(step)
            self.assertEqual(norm["_verb"], verb)
            self.assertEqual(norm["do"], f"a.{verb}")

    def test_aliases_and_wire_translations(self) -> None:
        self.assertEqual(normalize_step({"do": "goto", "url": "https://a.test"})["do"], "a.navigate")
        self.assertEqual(normalize_step({"do": "eval", "js": "1+1"})["do"], "a.js")
        self.assertEqual(normalize_step({"do": "eval", "js": "1+1"})["code"], "1+1")
        self.assertEqual(normalize_step({"do": "screenshot", "scale": 0.5})["do"], "a.shot")
        self.assertEqual(normalize_step({"action": "a.read"})["do"], "a.read")

        # Click aliases set button
        dbl = normalize_step({"do": "double_click", "coordinate": [10, 20], "modifiers": "shift+cmd", "tabId": "t1", "world": "ignored"})
        self.assertEqual(dbl["do"], "a.click")
        self.assertEqual(dbl["button"], "double")
        self.assertEqual((dbl["x"], dbl["y"]), (10.0, 20.0))
        self.assertEqual(dbl["mods"], "shift+cmd")
        self.assertEqual(dbl["id"], "t1")
        self.assertNotIn("world", dbl)
        self.assertNotIn("tabId", dbl)

        # Drag aliases
        drag = normalize_step({"do": "left_click_drag", "coordinate": [1, 2], "to_coordinate": [30, 40]})
        self.assertEqual(drag["do"], "a.drag")
        self.assertEqual((drag["x"], drag["y"], drag["toX"], drag["toY"]), (1.0, 2.0, 30.0, 40.0))
        drag_ref = normalize_step({"do": "drag", "ref": "r1", "to_ref": "r2"})
        self.assertEqual(drag_ref["toRef"], "r2")

    def test_scroll_direction_and_key_aliases(self) -> None:
        down = normalize_step({"do": "scroll", "scroll_direction": "down", "scroll_amount": 4})
        self.assertEqual((down["dx"], down["dy"]), (0.0, 400.0))
        left = normalize_step({"do": "scroll", "direction": "left"})
        self.assertEqual((left["dx"], left["dy"]), (-300.0, 0.0))

        self.assertEqual(normalize_step({"do": "key", "text": "Enter"})["keys"], "Enter")
        self.assertEqual(normalize_step({"do": "key", "key": "Tab", "repeat": 2})["keys"], "Tab")
        self.assertEqual(normalize_step({"do": "key", "keys": "cmd+a"})["keys"], "cmd+a")

    def test_sleep_vs_wait_distinction(self) -> None:
        s1 = normalize_step({"do": "sleep", "seconds": 0.2})
        self.assertEqual(s1["do"], "a.sleep")
        self.assertEqual(s1["_verb"], "sleep")
        self.assertEqual(s1["seconds"], 0.2)

        # wait with only duration/seconds -> a.sleep
        s2 = normalize_step({"do": "wait", "seconds": 0.5})
        self.assertEqual(s2["do"], "a.sleep")
        self.assertEqual(s2["_verb"], "sleep")
        self.assertEqual(s2["seconds"], 0.5)

        # wait with selector/text/idle/load -> native a.wait
        w1 = normalize_step({"do": "wait", "selector": "#ok", "seconds": 5})
        self.assertEqual(w1["do"], "a.wait")
        self.assertEqual(w1["selector"], "#ok")
        self.assertEqual(w1["seconds"], 5.0)

        w2 = normalize_step({"do": "wait", "idle": True})
        self.assertEqual(w2["do"], "a.wait")
        self.assertTrue(w2["idle"])

        w3 = normalize_step({"do": "wait", "load": True, "seconds": 3})
        self.assertEqual(w3["do"], "a.wait")
        self.assertNotIn("load", w3)

    def test_invalid_steps_raise_refused(self) -> None:
        bad_steps = [
            "not-a-dict",
            {},
            {"do": "nonexistent_verb"},
            {"do": "sleep", "seconds": -1},
            {"do": "wait", "seconds": -0.5},
            {"do": "scroll", "scroll_direction": "diagonal"},
            {"do": "key", "keys": "   "},
            {"do": "js", "code": ""},
            {"do": "navigate"},
            {"do": "find", "query": ""},
            {"do": "fill", "ref": "r1"},
            {"do": "fill", "value": "x"},
            {"do": "type"},
            {"do": "resize", "width": 800},
            {"do": "click", "coordinate": [1]},
            {"do": "shot", "region": [1, 2, 3]},
            {"do": "console", "pattern": "[unclosed"},
            {"do": "network", "pattern": "(bad"},
            {"do": "dialog", "action": "explode"},
            {"do": "upload", "ref": "r9"},
        ]
        for bad in bad_steps:
            with self.subTest(step=bad):
                with self.assertRaises(Refused):
                    normalize_step(bad)  # type: ignore[arg-type]


class TestSnapshotCacheAndRead(unittest.TestCase):
    def test_snapshot_cache_deltas_and_invalidation(self) -> None:
        cache = SnapshotCache()
        first = cache.diff("t1", "https://a.test/", ["[r1] button \"Go\" @10,10", "[r2] link \"Home\" @20,20"])
        self.assertFalse(first["is_diff"])
        self.assertTrue(first["changed"])

        same = cache.diff("t1", "https://a.test/", ["[r1] button \"Go\" @10,10", "[r2] link \"Home\" @20,20"])
        self.assertTrue(same["is_diff"])
        self.assertFalse(same["changed"])
        self.assertEqual(same["unchanged"], 2)
        self.assertIn("unchanged: 2 elements", same["text"])

        changed = cache.diff("t1", "https://a.test/", ["[r1] button \"Go\" @10,10", "[r3] button \"New\" @30,30"])
        self.assertTrue(changed["is_diff"])
        self.assertTrue(changed["changed"])
        self.assertEqual(changed["unchanged"], 1)
        self.assertEqual(changed["added"], ['[r3] button "New" @30,30'])
        self.assertEqual(changed["removed"], ['[r2] link "Home" @20,20'])
        self.assertIn('+ [r3] button "New" @30,30', changed["text"])
        self.assertIn('- [r2] link "Home" @20,20', changed["text"])

        # URL change auto-resets to full snapshot
        nav = cache.diff("t1", "https://a.test/next", ["[r1] heading h1 \"Next\" @10,10"])
        self.assertFalse(nav["is_diff"])

        # Explicit invalidate & clear
        cache.invalidate("t1")
        after_inv = cache.diff("t1", "https://a.test/next", ["[r1] heading h1 \"Next\" @10,10"])
        self.assertFalse(after_inv["is_diff"])
        cache.clear()
        after_clear = cache.diff("t1", "https://a.test/next", ["[r1] heading h1 \"Next\" @10,10"])
        self.assertFalse(after_clear["is_diff"])

    def test_read_diff_dom_mutation_and_url_invalidation(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            opened = client.open("https://diff.test/app")
            tid = opened["id"]

            r1 = client.read(tab_id=tid, diff=True)
            self.assertFalse(r1["diff"]["is_diff"])
            self.assertIn("https://diff.test/app", r1["page"])

            # Unchanged second read
            r2 = client.read(tab_id=tid, diff=True)
            self.assertTrue(r2["diff"]["is_diff"])
            self.assertFalse(r2["diff"]["changed"])
            self.assertIn("unchanged:", r2["page"])

            # Mutate DOM: fill textbox + add element + remove element
            client.fill("hello", tab_id=tid, ref="r3")
            new_el = srv.add_element(tid, role="button", name="Toast Dismiss", x=400, y=50)
            srv.remove_element(tid, "r5")

            r3 = client.read(tab_id=tid, diff=True)
            self.assertTrue(r3["diff"]["is_diff"])
            self.assertTrue(r3["diff"]["changed"])
            self.assertIn(f'+ [{new_el.ref}] button "Toast Dismiss" @400,50', r3["page"])
            self.assertIn('- [r5] checkbox "Remember me" @120,240', r3["page"])
            self.assertIn('value="hello"', r3["page"])

            # SPA URL change auto-invalidates without explicit navigate()
            srv.set_tab_url(tid, "https://diff.test/settings", title="Settings")
            r4 = client.read(tab_id=tid, diff=True)
            self.assertFalse(r4["diff"]["is_diff"])
            self.assertIn("Settings — https://diff.test/settings", r4["page"])

            # Navigate invalidates cache even when navigating back to same URL
            client.read(tab_id=tid, diff=True)  # prime diff baseline
            client.navigate("reload", tab_id=tid)
            r5 = client.read(tab_id=tid, diff=True)
            self.assertFalse(r5["diff"]["is_diff"])

            # Close invalidates cache
            client.close(tid)
            self.assertNotIn(tid, client.snapshots._entries)

    def test_read_viewport_only_filters_offscreen(self) -> None:
        raw = "\n".join(
            [
                "Title — https://vp.test/",
                "viewport 1280×800, scrolled 0 of 1200",
                '[r1] button "Top" @100,50',
                '[r2] link "Below" (offscreen)',
                "— in frame f1 (https://empty.frame/):",
                '[f1.r1] button "Far" (offscreen)',
                "— in frame f2 (https://visible.frame/):",
                '[f2.r1] button "Near" @200,200',
            ]
        )
        filtered = filter_viewport_lines(raw)
        self.assertIsInstance(filtered, str)
        self.assertIn('[r1] button "Top" @100,50', filtered)
        self.assertNotIn("(offscreen)", filtered)
        self.assertNotIn("empty.frame", filtered)
        self.assertIn("visible.frame", filtered)
        self.assertIn("(2 offscreen elements omitted)", filtered)

        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://vp.test/")["id"]
            full = client.read(tab_id=tid, viewport_only=False)["page"]
            vp = client.read(tab_id=tid, viewport_only=True)["page"]
            self.assertIn("(offscreen)", full)
            self.assertNotIn("(offscreen)", vp)
            self.assertIn("offscreen elements omitted", vp)


class TestRegexConsoleAndNetwork(unittest.TestCase):
    def test_compile_regex_safe(self) -> None:
        self.assertIsNone(compile_regex_safe(None))
        rx = compile_regex_safe(r"err\d+")
        assert rx is not None
        self.assertIsNotNone(rx.search("err42"))

        with self.assertRaises(Refused) as ctx:
            compile_regex_safe("[unclosed")
        self.assertNotIsInstance(ctx.exception, re.error)

        with self.assertRaises(Refused):
            compile_regex_safe(123)  # type: ignore[arg-type]

    def test_console_and_network_filtering_and_clear(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://obs.test/")["id"]

            srv.add_console_message(tid, "info boot", level="info")
            srv.add_console_message(tid, "warn slow query", level="warn")
            srv.add_console_message(tid, "TypeError: null ref", level="error")
            srv.add_console_message(tid, "Unhandled rejection: timeout", level="exception")

            srv.add_network_request(tid, "https://obs.test/api/ok", status=200)
            srv.add_network_request(tid, "https://obs.test/api/missing", status=404)
            srv.add_network_request(tid, "https://obs.test/api/crash", status=500)
            srv.add_network_request(tid, "https://obs.test/api/down", failed="net::ERR_FAILED")

            # Invalid regex must fail fast before hitting the socket
            before = len(srv.requests)
            with self.assertRaises(Refused):
                client.console(tab_id=tid, pattern="[bad")
            with self.assertRaises(Refused):
                client.network(tab_id=tid, pattern="(bad")
            self.assertEqual(len(srv.requests), before)

            # Console filters
            errs = client.console(tab_id=tid, only_errors=True)
            self.assertEqual(errs["count"], 2)
            self.assertIn("TypeError", errs["text"])
            self.assertIn("Unhandled rejection", errs["text"])
            self.assertNotIn("info boot", errs["text"])

            pat_c = client.console(tab_id=tid, pattern=r"slow|TypeError", limit=1)
            self.assertEqual(pat_c["count"], 1)
            self.assertIn("TypeError", pat_c["text"])

            cleared = client.console(tab_id=tid, clear=True)
            self.assertGreaterEqual(cleared["count"], 4)
            after_clear = client.console(tab_id=tid)
            self.assertEqual(after_clear["count"], 0)
            self.assertEqual(after_clear["text"], "no messages")

            # Network filters
            failed = client.network(tab_id=tid, failed_only=True)
            self.assertEqual(failed["count"], 3)
            self.assertIn("404", failed["text"])
            self.assertIn("500", failed["text"])
            self.assertIn("FAILED (net::ERR_FAILED)", failed["text"])
            self.assertNotIn("/api/ok", failed["text"])

            pat_n = client.network(tab_id=tid, pattern=r"/api/(missing|crash)", limit=2)
            self.assertEqual(pat_n["count"], 2)

            client.network(tab_id=tid, clear=True)
            self.assertEqual(client.network(tab_id=tid)["count"], 0)


class TestExecuteBatch(unittest.TestCase):
    def test_coalesces_contiguous_native_steps(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://batch.test/")["id"]
            srv.clear_requests()

            res = client.execute_batch(
                [
                    {"do": "fill", "ref": "r3", "value": "search term"},
                    {"do": "click", "ref": "r4"},
                    {"do": "key", "text": "Enter"},
                    {"do": "read"},
                ],
                tab_id=tid,
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["completed"], 4)
            # All 4 native steps must coalesce into ONE single a.batch wire request
            self.assertEqual(len(srv.requests), 1)
            self.assertEqual(srv.requests[0]["do"], "a.batch")
            self.assertEqual(len(srv.requests[0]["steps"]), 4)
            self.assertIn('value="search term"', res["text"])

    def test_open_tab_id_carry_over_and_mid_batch_sleep(self) -> None:
        # 1. Modern server: [open, fill, sleep, js, read] coalesces into ONE single a.batch call!
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            srv.clear_requests()

            t0 = time.monotonic()
            res = client.execute_batch(
                [
                    {"do": "open", "url": "https://carry.test/form"},
                    {"do": "fill", "ref": "r3", "value": "carried"},
                    {"do": "sleep", "seconds": 0.03},
                    {"do": "js", "code": "location.href"},
                    {"do": "read"},
                ]
            )
            elapsed = time.monotonic() - t0
            self.assertTrue(res["ok"])
            self.assertGreaterEqual(elapsed, 0.025)
            self.assertEqual(res["results"][3]["result"]["value"], "https://carry.test/form")
            self.assertIn('value="carried"', res["text"])
            self.assertIsNotNone(res["tab_id"])
            self.assertEqual([r["do"] for r in srv.requests], ["a.batch"])
            # User front tab must NOT have been mutated
            user_tab = srv.get_tab("user0001")
            assert user_tab is not None
            self.assertEqual(user_tab.find_element(ref="r3").value, "")  # type: ignore[union-attr]
            client.close_pool()

        # 2. Legacy server (no open carry-over & no a.sleep): transparently falls back to chunked execution!
        with MockSearchServer(propagate_batch_open=False, supports_batch_sleep=False, yours=False) as srv:
            self.assertFalse(srv.propagate_batch_open)
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            srv.clear_requests()

            t0 = time.monotonic()
            res = client.execute_batch(
                [
                    {"do": "open", "url": "https://legacy-carry.test/form"},
                    {"do": "fill", "ref": "r3", "value": "legacy-val"},
                    {"do": "sleep", "seconds": 0.03},
                    {"do": "js", "code": "location.href"},
                    {"do": "read"},
                ]
            )
            elapsed = time.monotonic() - t0
            self.assertTrue(res["ok"], res)
            self.assertGreaterEqual(elapsed, 0.025)
            self.assertEqual(res["results"][3]["result"]["value"], "https://legacy-carry.test/form")
            self.assertIn('value="legacy-val"', res["text"])
            self.assertIsNotNone(res["tab_id"])
            client.close_pool()

    def test_open_close_pattern_cleans_up_in_finally_on_error(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            initial_count = len(srv.tabs)

            res = client.execute_batch(
                [
                    {"do": "open", "url": "https://ephemeral.test/"},
                    {"do": "js", "code": "throw new Error('mid-batch boom')"},
                    {"do": "read"},
                    {"do": "close"},
                ],
                stop_on_error=True,
            )
            self.assertFalse(res["ok"])
            self.assertEqual(res["stopped"], 1)
            # #4: dead closed ephemeral tab ID must NEVER be returned
            self.assertIsNone(res["tab_id"])
            # Tab opened in step 0 MUST have been closed by finally despite step 1 error!
            self.assertEqual(len(srv.tabs), initial_count)
            self.assertEqual(len(srv.requests_for("a.close")), 1)

    def test_output_modes_and_stop_on_error(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://modes.test/")["id"]

            # compact: middle mutating steps become concise "ok", last step full
            compact = client.execute_batch(
                [{"do": "click", "ref": "r4"}, {"do": "fill", "ref": "r3", "value": "v"}, {"do": "js", "code": "1+1"}],
                tab_id=tid,
                output="compact",
            )
            self.assertIn("1. click: ok", compact["text"])
            self.assertIn("2. fill: ok", compact["text"])
            self.assertIn("3. js: 2", compact["text"])

            # all: full JSON for mutating steps too
            all_out = client.execute_batch(
                [{"do": "click", "ref": "r4"}, {"do": "js", "code": "1+1"}],
                tab_id=tid,
                output="all",
            )
            self.assertIn('"at":', all_out["text"])
            self.assertLess(len(compact["text"]), len(all_out["text"]) + 20)

            # last: returns only last step output + surfaces dialogs from earlier steps
            srv.queue_dialog(tid, kind="alert", message="Saved!")
            last_out = client.execute_batch(
                [{"do": "click", "ref": "r4"}, {"do": "js", "code": "document.title"}],
                tab_id=tid,
                output="last",
            )
            self.assertEqual(len(last_out["results"]), 1)
            self.assertIn("modes.test", last_out["text"])
            self.assertIn("Saved!", last_out["text"])

            # errors: 0 errors concise ack
            no_err = client.execute_batch(
                [{"do": "click", "ref": "r4"}, {"do": "js", "code": "1+1"}],
                tab_id=tid,
                output="errors",
            )
            self.assertIn("0 errors", no_err["text"])

            # stop_on_error=False keeps going past failure
            keep = client.execute_batch(
                [{"do": "js", "code": "throw fail"}, {"do": "js", "code": "1+1"}],
                tab_id=tid,
                output="errors",
                stop_on_error=False,
            )
            self.assertFalse(keep["ok"])
            self.assertIsNone(keep["stopped"])
            self.assertEqual(keep["completed"], 2)
            self.assertEqual(len(keep["results"]), 1)
            self.assertIn("error:", keep["text"])

            # Invalid output mode raises Refused
            with self.assertRaises(Refused):
                client.execute_batch([{"do": "read"}], tab_id=tid, output="bogus")


class TestBrowseSingleAndParallel(unittest.TestCase):
    def test_browse_single_modes_and_options(self) -> None:
        with MockSearchServer() as srv:
            srv.register_page(
                "https://single.test/article",
                title="Deep Article",
                body_text="A" * 500,
            )
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            base_tabs = len(srv.tabs)

            # read mode with viewport_only + mobile + private + wait
            r_read = client.browse(
                "https://single.test/article",
                mode="read",
                viewport_only=True,
                mobile=True,
                private=True,
                wait={"idle": True},
            )
            self.assertTrue(r_read["ok"])
            self.assertEqual(r_read["title"], "Deep Article")
            self.assertNotIn("(offscreen)", r_read["page"])
            self.assertIsNone(r_read["tab_id"])
            self.assertEqual(len(srv.tabs), base_tabs)
            open_req = srv.requests_for("a.open")[-1]
            self.assertTrue(open_req.get("mobile"))
            self.assertEqual((open_req.get("width"), open_req.get("height")), (390.0, 844.0))
            self.assertTrue(open_req.get("private"))

            # text mode with max_chars
            r_text = client.browse("https://single.test/article", mode="text", max_chars=50)
            self.assertTrue(r_text["ok"])
            self.assertTrue(r_text["truncated"])
            self.assertEqual(len(r_text["content"]), 50)

            # js mode
            r_js = client.browse("https://single.test/article", mode="js", js="document.title")
            self.assertEqual(r_js["value"], "Deep Article")
            with self.assertRaises(Refused):
                client.browse("https://single.test/article", mode="js")

            # shot mode saving valid JPEG to disk
            shot_file = os.path.join(srv.temp_dir, "out.jpg")
            r_shot = client.browse("https://single.test/article", mode="shot", scale=0.5, quality=0.7, path=shot_file)
            self.assertTrue(r_shot["ok"])
            self.assertTrue(os.path.exists(shot_file))
            with open(shot_file, "rb") as f:
                raw_jpg = f.read()
            self.assertEqual(raw_jpg[:3], b"\xff\xd8\xff")
            self.assertEqual(raw_jpg[-2:], b"\xff\xd9")

    def test_browse_audit_runs_3way_concurrently(self) -> None:
        with MockSearchServer() as srv:
            srv.register_page(
                "https://audit.test/",
                title="Audit Page",
                console=[
                    {"level": "info", "time": 1, "text": "ok"},
                    {"level": "error", "time": 2, "text": "Uncaught ReferenceError"},
                ],
                network=[
                    {"method": "GET", "url": "https://audit.test/", "type": "document", "status": 200, "ms": 10, "time": 1},
                    {"method": "GET", "url": "https://audit.test/broken.js", "type": "script", "status": 502, "ms": 20, "time": 2},
                ],
            )
            srv.set_delay("a.read", 0.045)
            srv.set_delay("a.console", 0.045)
            srv.set_delay("a.network", 0.045)
            srv.reset_concurrency()

            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            t0 = time.monotonic()
            res = client.browse("https://audit.test/", mode="audit")
            elapsed = time.monotonic() - t0

            self.assertTrue(res["ok"])
            self.assertEqual(len(res["console_errors"]), 1)
            self.assertEqual(len(res["failed_requests"]), 1)
            self.assertIn("ReferenceError", res["text"])
            self.assertIn("502", res["text"])
            # 3 x 45ms serial would take >= 135ms; parallel takes ~45-65ms and hits >= 2 concurrent connections
            self.assertGreaterEqual(srv.max_concurrent, 2, f"audit did not parallelize (max_concurrent={srv.max_concurrent})")
            self.assertLess(elapsed, 0.12, f"audit looked serial ({elapsed:.3f}s)")

    def test_browse_keep_open_and_error_cleanup(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            base_tabs = len(srv.tabs)

            # keep_open=False cleans up tab even when extraction fails
            with self.assertRaises(Refused):
                client.browse("https://err.test/", mode="js", js="throw boom", keep_open=False)
            self.assertEqual(len(srv.tabs), base_tabs)

            # keep_open=True leaves tab open and updates current_tab
            kept = client.browse("https://keep.test/", mode="read", keep_open=True)
            self.assertTrue(kept["kept_open"])
            self.assertIsNotNone(kept["tab_id"])
            self.assertEqual(client.current_tab, kept["tab_id"])
            self.assertEqual(len(srv.tabs), base_tabs + 1)
            client.close(kept["tab_id"])
            self.assertEqual(len(srv.tabs), base_tabs)

    def test_browse_keep_open_false_preserves_current_tab(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            orig_id = client.open("https://orig.test/")["id"]
            self.assertEqual(client.current_tab, orig_id)

            # Ephemeral single-URL browse across every mode must NOT clobber current_tab
            for kwargs in (
                {"mode": "read"},
                {"mode": "text"},
                {"mode": "js", "js": "1+1"},
                {"mode": "audit"},
                {"mode": "shot"},
                {"mode": "read", "wait": {"idle": True}},
            ):
                res = client.browse("https://ephem.test/", keep_open=False, **kwargs)
                self.assertTrue(res["ok"])
                self.assertEqual(client.current_tab, orig_id, f"browse({kwargs}) clobbered current_tab")

            # Ephemeral multi-URL browse must also preserve current_tab
            multi = client.browse(urls=["https://ephem.test/1", "https://ephem.test/2"], mode="text", keep_open=False)
            self.assertTrue(multi["ok"])
            self.assertEqual(client.current_tab, orig_id)

            # Single-URL browse with keep_open=True SHOULD update current_tab
            kept = client.browse("https://kept.test/", mode="read", keep_open=True)
            self.assertNotEqual(kept["tab_id"], orig_id)
            self.assertEqual(client.current_tab, kept["tab_id"])

            client.close(kept["tab_id"])
            client.close(orig_id)

    def test_format_answer_dialogs_preserves_entries(self) -> None:
        rendered = sc.format_answer(
            "a.dialogs",
            {
                "dialogs": [
                    {"kind": "alert", "message": "Hi", "accepted": True},
                    {"kind": "prompt", "message": "Name?", "accepted": True, "answered": "Ada"},
                    {"kind": "confirm", "message": "Delete?", "accepted": False},
                ]
            },
        )
        self.assertIn("alert: Hi — accepted", rendered)
        self.assertIn("prompt: Name? — accepted", rendered)
        self.assertIn("Ada", rendered)
        self.assertIn("confirm: Delete? — refused", rendered)
        self.assertEqual(sc.format_answer("a.dialogs", {"dialogs": []}), "nothing was asked")

    def test_browse_multi_url_parallel_order_isolation_and_cleanup(self) -> None:
        with MockSearchServer() as srv:
            urls = [f"https://multi.test/p{i}" for i in range(5)]
            for i, u in enumerate(urls):
                srv.register_page(u, title=f"Page {i}", body_text=f"Body {i}")

            # Fail only URL #2 during a.open to verify error isolation
            srv.inject_error(
                "a.open",
                "simulated DNS error",
                once=True,
                predicate=lambda req: req.get("url") == urls[2],
            )
            srv.set_delay("a.open", 0.04)
            srv.reset_concurrency()

            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            base_tabs = len(srv.tabs)

            t0 = time.monotonic()
            res = client.browse(urls=urls, mode="text", workers=5)
            elapsed = time.monotonic() - t0

            self.assertFalse(res["ok"])  # one URL failed
            self.assertEqual(res["count"], 5)
            # Exact input order preserved
            self.assertEqual([r["url"] for r in res["results"]], urls)
            for i, item in enumerate(res["results"]):
                if i == 2:
                    self.assertFalse(item["ok"])
                    self.assertIn("simulated DNS error", item["error"])
                else:
                    self.assertTrue(item["ok"])
                    self.assertEqual(item["title"], f"Page {i}")
                    self.assertIn(f"Body {i}", item["content"])

            # True parallel execution (5 * 40ms = 200ms serial; parallel ~50ms)
            self.assertGreaterEqual(srv.max_concurrent, 3, f"expected >=3 concurrent opens, got {srv.max_concurrent}")
            self.assertLess(elapsed, 0.16, f"multi-URL browse looked serial ({elapsed:.3f}s)")
            # Zero orphan tabs leaked
            self.assertEqual(len(srv.tabs), base_tabs)


class TestTabContextManagerAndExtras(unittest.TestCase):
    def test_tab_context_manager_normal_exception_and_keep(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            base_tabs = len(srv.tabs)

            # Normal exit closes tab
            with client.tab("https://ctx.test/") as t:
                self.assertIsNotNone(t.id)
                self.assertEqual(t.url, "https://ctx.test/")
                self.assertEqual(len(srv.tabs), base_tabs + 1)
                t.fill("ctx-val", ref="r3")
                page = t.read()["page"]
                self.assertIn('value="ctx-val"', page)
                self.assertEqual(t.js("1+1")["value"], 2)
                b = t.batch([{"do": "click", "ref": "r4"}, {"do": "js", "code": "document.title"}])
                self.assertTrue(b["ok"])
            self.assertEqual(len(srv.tabs), base_tabs)

            # Exception exit still closes tab
            with self.assertRaisesRegex(RuntimeError, "user boom"):
                with client.tab("https://ctx-err.test/") as t:
                    self.assertEqual(len(srv.tabs), base_tabs + 1)
                    raise RuntimeError("user boom")
            self.assertEqual(len(srv.tabs), base_tabs)

            # close=False retains tab
            with client.tab("https://ctx-keep.test/", close=False) as t:
                kept_id = t.id
            self.assertEqual(len(srv.tabs), base_tabs + 1)
            client.close(kept_id)
            self.assertEqual(len(srv.tabs), base_tabs)

    def test_private_tab_legacy_search_guard(self) -> None:
        with MockSearchServer() as srv:
            srv.simulate_legacy_no_private = True
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            base_tabs = len(srv.tabs)

            with self.assertRaisesRegex(Refused, "private tab"):
                client.open("https://secret.test/", private=True)
            # Guard must have closed the leaked non-private tab
            self.assertEqual(len(srv.tabs), base_tabs)

    def test_upload_dialog_and_truncate_helpers(self) -> None:
        self.assertEqual(truncate_text("abcdef", 10), "abcdef")
        self.assertIn("truncated: showing 3 of 6 chars", truncate_text("abcdef", 3))

        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://extras.test/")["id"]

            sample = os.path.join(srv.temp_dir, "hello.txt")
            with open(sample, "wb") as f:
                f.write(b"hello upload")
            up = client.upload([sample], tab_id=tid, ref="r9")
            self.assertEqual(up, {"ok": True, "files": 1, "into": "field"})

            with self.assertRaises(Refused):
                client.upload([os.path.join(srv.temp_dir, "missing.txt")], tab_id=tid, ref="r9")

            # Dialog accept/dismiss/list
            self.assertEqual(client.dialog("accept", tab_id=tid, text="yes")["ok"], True)
            srv.queue_dialog(tid, kind="prompt", message="Proceed?")
            dialogs = client.dialog(tab_id=tid)["dialogs"]
            self.assertEqual(len(dialogs), 1)
            self.assertEqual(dialogs[0]["answered"], "yes")

            with self.assertRaises(Refused):
                client.dialog("unknown_action", tab_id=tid)


class TestAuditFixRegressions(unittest.TestCase):
    def test_shot_mode_0600_and_atomic_symlink_replacement(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://shot-sec.test/")["id"]

            # #1: saved screenshot must have mode 0o600 (never world-readable 0o644)
            out_path = os.path.join(srv.temp_dir, "priv.jpg")
            client.shot(tab_id=tid, path=out_path)
            self.assertEqual(stat.S_IMODE(os.stat(out_path).st_mode), 0o600)

            # #1: pre-existing symlink must be atomically replaced, NEVER followed
            victim = os.path.join(srv.temp_dir, "victim.txt")
            with open(victim, "wb") as f:
                f.write(b"DO_NOT_TOUCH")
            link_path = os.path.join(srv.temp_dir, "sneaky.jpg")
            os.symlink(victim, link_path)

            client.shot(tab_id=tid, path=link_path)
            self.assertFalse(os.path.islink(link_path))
            self.assertEqual(stat.S_IMODE(os.stat(link_path).st_mode), 0o600)
            with open(victim, "rb") as f:
                self.assertEqual(f.read(), b"DO_NOT_TOUCH")
            with open(link_path, "rb") as f:
                self.assertEqual(f.read()[:3], b"\xff\xd8\xff")

    def test_read_seeds_snapshot_baseline_and_scoped_ref_does_not_poison(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://seed.test/")["id"]

            # #5: plain unscoped read(diff=False) seeds SnapshotCache
            r1 = client.read(tab_id=tid, diff=False)
            self.assertNotIn("diff", r1)

            # Immediate read(diff=True) returns delta (is_diff=True)
            r2 = client.read(tab_id=tid, diff=True)
            self.assertTrue(r2["diff"]["is_diff"])
            self.assertFalse(r2["diff"]["changed"])

            # Scoped read(ref="r1", diff=False) must NOT poison full-page baseline
            scoped = client.read(tab_id=tid, ref="r1", diff=False)
            self.assertIn("[r1]", scoped["page"])
            r3 = client.read(tab_id=tid, diff=True)
            self.assertTrue(r3["diff"]["is_diff"])
            self.assertFalse(r3["diff"]["changed"])

    def test_empty_eof_disconnect_raises_socket_unavailable(self) -> None:
        with MockSearchServer() as srv:
            # #6: 0-byte immediate disconnect must raise SocketUnavailable, never return {}
            srv.inject_disconnect(1)
            with self.assertRaisesRegex(SocketUnavailable, "closed connection without answering"):
                ask_socket(srv.socket_path, {"do": "a.tabs"}, check_ok=True, auto_launch=False)
            srv.inject_disconnect(1)
            with self.assertRaisesRegex(SocketUnavailable, "closed connection without answering"):
                ask_socket(srv.socket_path, {"do": "a.tabs"}, check_ok=False, auto_launch=False)

    def test_nonfinite_bool_and_string_urls_rejected(self) -> None:
        # #8: nan, inf, -inf, True, False rejected in sleep/wait normalize_step
        for bad in (float("nan"), float("inf"), float("-inf"), True, False):
            with self.subTest(bad=bad):
                with self.assertRaises(Refused):
                    normalize_step({"do": "sleep", "seconds": bad})
                with self.assertRaises(Refused):
                    normalize_step({"do": "wait", "seconds": bad})

        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://validate.test/")["id"]

            for bad in (float("nan"), float("inf"), float("-inf"), True, False):
                with self.subTest(client_bad=bad):
                    with self.assertRaises(Refused):
                        client.open("https://validate.test/2", seconds=bad)
                    with self.assertRaises(Refused):
                        client.navigate("https://validate.test/2", tab_id=tid, seconds=bad)
                    with self.assertRaises(Refused):
                        client.wait_for(tab_id=tid, idle=True, seconds=bad)
                    with self.assertRaises(Refused):
                        client.browse("https://validate.test/2", wait=bad)

            # #8: browse(urls=str) must raise Refused instead of iterating characters
            with self.assertRaises(Refused):
                client.browse(urls="https://single-string.test/")  # type: ignore[arg-type]

    def test_phase2_navigate_wait_read_selector_settle_and_12_workers(self) -> None:
        # #9 & #10 & Phase 2: navigate.wait, read/browse.selector, settle=False, MAX_PARALLEL_WORKERS=12
        self.assertEqual(sc.MAX_PARALLEL_WORKERS, 12)
        self.assertIn("wait", inspect.signature(SearchClient.navigate).parameters)
        self.assertIn("selector", inspect.signature(SearchClient.read).parameters)
        self.assertIn("selector", inspect.signature(SearchClient.browse).parameters)
        self.assertIn("settle", inspect.signature(SearchClient.execute_batch).parameters)

        # normalize_step accepts Phase 2 fields and rejects invalid types/verbs
        nav_nw = normalize_step({"do": "navigate", "url": "https://a.test/", "wait": False})
        self.assertIs(nav_nw["wait"], False)
        self.assertNotIn("wait", normalize_step({"do": "navigate", "url": "https://a.test/", "wait": True}))
        with self.assertRaises(Refused):
            normalize_step({"do": "navigate", "url": "https://a.test/", "wait": "no"})

        rd_sel = normalize_step({"do": "read", "selector": "#search-input"})
        self.assertEqual(rd_sel["selector"], "#search-input")
        with self.assertRaises(Refused):
            normalize_step({"do": "read", "selector": "   "})

        clk_ns = normalize_step({"do": "click", "ref": "r4", "settle": False})
        self.assertIs(clk_ns["settle"], False)
        with self.assertRaises(Refused):
            normalize_step({"do": "click", "ref": "r4", "settle": "no"})
        with self.assertRaises(Refused):
            normalize_step({"do": "read", "settle": False})

        with MockSearchServer(propagate_batch_open=True, settle_delay=0.05) as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            tid = client.open("https://p2.test/a")["id"]

            # 1. navigate(wait=False) skips mock navigate delay and sends wait=False
            srv.set_delay("a.navigate", 0.15)
            t0 = time.monotonic()
            client.navigate("https://p2.test/b", tab_id=tid, wait=False)
            self.assertLess(time.monotonic() - t0, 0.10)
            self.assertIs(srv.requests_for("a.navigate")[-1].get("wait"), False)
            client.navigate("https://p2.test/c", tab_id=tid, wait=True)
            self.assertNotIn("wait", srv.requests_for("a.navigate")[-1])
            with self.assertRaises(Refused):
                client.navigate("https://p2.test/d", tab_id=tid, wait="nope")  # type: ignore[arg-type]
            srv.clear_delays()

            # 2. read(selector=...) scopes elements, errors on missing, never poisons SnapshotCache diff baseline
            client.read(tab_id=tid, diff=False)  # seed full-page baseline
            scoped = client.read(tab_id=tid, selector="#search-input")
            self.assertIn("[r3] textbox", scoped["page"])
            self.assertNotIn("[r4] button", scoped["page"])
            scoped_diff = client.read(tab_id=tid, selector="#search-input", diff=True)
            self.assertFalse(scoped_diff["diff"]["is_diff"])
            # Full-page baseline must still be intact!
            unscoped_diff = client.read(tab_id=tid, diff=True)
            self.assertTrue(unscoped_diff["diff"]["is_diff"])
            self.assertFalse(unscoped_diff["diff"]["changed"])
            with self.assertRaisesRegex(Refused, "no element matches selector"):
                client.read(tab_id=tid, selector="#missing")

            # browse(selector=...) forwards selector
            b_sel = client.browse("https://p2.test/sel", mode="read", selector="#search-input")
            self.assertIn("[r3] textbox", b_sel["page"])
            self.assertNotIn("[r4] button", b_sel["page"])

            # 3. settle=False on click/type/key/drag + execute_batch propagation & per-step override
            srv.clear_requests()
            t0 = time.monotonic()
            client.click(tab_id=tid, ref="r4", settle=False)
            client.type("hi", tab_id=tid, ref="r3", settle=False)
            client.key("Enter", tab_id=tid, settle=False)
            client.drag(tab_id=tid, ref="r4", to_coordinate=[200, 200], settle=False)
            self.assertLess(time.monotonic() - t0, 0.12)
            for v in ("a.click", "a.type", "a.key", "a.drag"):
                self.assertIs(srv.requests_for(v)[-1].get("settle"), False)
            client.click(tab_id=tid, ref="r4")
            self.assertNotIn("settle", srv.requests_for("a.click")[-1])
            with self.assertRaises(Refused):
                client.click(tab_id=tid, ref="r4", settle=1)  # type: ignore[arg-type]

            srv.clear_requests()
            client.execute_batch(
                [
                    {"do": "click", "ref": "r4"},
                    {"do": "type", "ref": "r3", "text": "x", "settle": True},
                    {"do": "key", "keys": "Enter"},
                ],
                tab_id=tid,
                settle=False,
            )
            batch_steps = srv.requests_for("a.batch")[-1]["steps"]
            self.assertIs(batch_steps[0].get("settle"), False)
            self.assertIs(batch_steps[1].get("settle"), True)
            self.assertIs(batch_steps[2].get("settle"), False)

            # 4. Native Phase 2 a.batch open -> read -> close in 1 raw socket request
            base_tabs = len(srv.tabs)
            raw_b = client.ask(
                {
                    "do": "a.batch",
                    "steps": [
                        {"do": "a.open", "url": "https://p2.test/native"},
                        {"do": "a.read"},
                        {"do": "a.close"},
                    ],
                }
            )
            self.assertEqual(len(raw_b["results"]), 3)
            self.assertIn("https://p2.test/native", raw_b["results"][1]["page"])
            self.assertEqual(len(srv.tabs), base_tabs)

            # 5. Parallel browse up to MAX_PARALLEL_WORKERS=12
            client.close(tid)
            urls12 = [f"https://p2-12.test/u{i}" for i in range(12)]
            for i, u in enumerate(urls12):
                srv.register_page(u, title=f"P{i}", body_text=f"Body {i}")
            srv.set_delay("a.open", 0.045)
            srv.reset_concurrency()
            base_tabs = len(srv.tabs)
            res12 = client.browse(urls=urls12, mode="text", workers=12)
            self.assertTrue(res12["ok"])
            self.assertEqual([r["url"] for r in res12["results"]], urls12)
            self.assertGreaterEqual(srv.max_concurrent, 8, f"expected >=8 concurrent opens, got {srv.max_concurrent}")
            self.assertEqual(len(srv.tabs), base_tabs)


class TestContractV2AndP0Fixes(unittest.TestCase):
    def test_lost_reply_never_replays_actions(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            self.addCleanup(client.close_pool)
            for command in ({"do": "a.click", "ref": "r4"}, {"do": "a.batch"},
                            {"do": "a.console", "clear": True}, {"do": "a.read", "diff": True}):
                client.tabs()  # warm the connection
                srv.inject_disconnect()
                with self.assertRaisesRegex(SocketUnavailable, "outcome unknown"):
                    client.ask(command)
            client.tabs()
            srv.inject_disconnect()
            self.assertIn("tabs", client.tabs())

    def test_cancel_all_parallel_reads_and_cleanup(self) -> None:
        with MockSearchServer(delays={"a.read": 1.5}) as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            self.addCleanup(client.close_pool)
            key = "parallel-reads"
            self.addCleanup(sc._ACTIVE_SOCKETS.clear_aborted, key)
            tabs = len(srv.tabs)
            from concurrent.futures import ThreadPoolExecutor
            with ThreadPoolExecutor(1) as caller:
                job = caller.submit(client.browse, urls=["https://cancel.test/"] * 8, workers=4, cancel_key=key)
                deadline = time.monotonic() + 1
                while len(srv.requests_for("a.read")) < 4 and time.monotonic() < deadline:
                    time.sleep(0.005)
                self.assertEqual(len(srv.requests_for("a.read")), 4)
                self.assertTrue(client.abort_request(key))
                with self.assertRaisesRegex(Refused, "cancelled"):
                    job.result(timeout=0.75)
                self.assertEqual(len(srv.requests_for("a.open")), 4)
                self.assertTrue(all(req["closeOnCancel"] for req in srv.requests_for("a.open")))
                self.assertEqual(len(srv.tabs), tabs)

    def test_concurrent_audits_share_bounded_workers(self) -> None:
        from concurrent.futures import ThreadPoolExecutor
        with MockSearchServer() as srv, mock.patch.object(sc, "_BROWSE_SLOTS", 2):
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            self.addCleanup(client.close_pool)
            urls = [f"https://audit.test/{i}" for i in range(4)]
            threads = {"browse": set(), "audit": set()}
            lock = threading.Lock()
            original = client.ask

            def track(cmd, **kwargs):
                role = "audit" if cmd["do"] in ("a.network", "a.console") else "browse"
                with lock:
                    threads[role].add(threading.current_thread())
                return original(cmd, **kwargs)

            with mock.patch.object(client, "ask", side_effect=track), ThreadPoolExecutor(3) as callers:
                jobs = [callers.submit(client.browse, urls=urls, mode="audit") for _ in range(3)]
                for job in jobs:
                    result = job.result(timeout=5)
                    self.assertTrue(result["ok"], result["text"])
                    self.assertEqual([item["url"] for item in result["results"]], urls)
            for role, workers in threads.items():
                self.assertGreater(len(workers), 0)
                self.assertLessEqual(len(workers), 2 if role == "browse" else 4)
            self.assertTrue(threads["audit"].isdisjoint(threads["browse"]))

    def test_read_limit_and_coords_isolate_batch_snapshots(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            self.addCleanup(client.close_pool)
            tid = client.open("https://snapshot.test/")["id"]
            client.read(tid)
            client.execute_batch([{"do": "read", "max": 1}, {"do": "read", "coords": False}], tab_id=tid)
            for options in ({}, {"max_items": 1}, {"coords": False}):
                delta = client.read(tid, diff=True, **options)["diff"]
                self.assertTrue(delta["is_diff"])
                self.assertFalse(delta["changed"])

    def test_keepalive_connection_reuse_and_oneshot_fallback(self) -> None:
        # 1. Persistent keepalive reuses a single AF_UNIX connection across sequential requests
        with MockSearchServer(supports_keepalive=True) as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False, keepalive=True)
            try:
                for _ in range(5):
                    tabs = client.tabs()
                    self.assertIn("tabs", tabs)
                    self.assertNotIn("req_id", tabs)
                self.assertEqual(srv.total_connections, 1)
            finally:
                client.close_pool()

        # 2. Legacy one-shot server (closes after every reply) transparently reconnects with zero errors
        with MockSearchServer(supports_keepalive=False) as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False, keepalive=True)
            try:
                for _ in range(4):
                    tabs = client.tabs()
                    self.assertIn("tabs", tabs)
                self.assertGreaterEqual(srv.total_connections, 4)
            finally:
                client.close_pool()

    def test_abort_request_closes_inflight_socket_immediately(self) -> None:
        with MockSearchServer() as srv:
            srv.set_delay("a.read", 2.0)
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False, timeout=5.0)
            try:
                err_holder: list[BaseException] = []

                def _run() -> None:
                    try:
                        client.read(cancel_key="abort-me-1")
                    except BaseException as exc:
                        err_holder.append(exc)

                t0 = time.monotonic()
                worker = threading.Thread(target=_run)
                worker.start()
                time.sleep(0.06)
                self.assertTrue(client.abort_request("abort-me-1"))
                worker.join(timeout=1.0)
                elapsed = time.monotonic() - t0
                self.assertFalse(worker.is_alive())
                self.assertLess(elapsed, 0.5)
                self.assertEqual(len(err_holder), 1)
                self.assertIsInstance(err_holder[0], Refused)
                self.assertIn("cancelled", str(err_holder[0]).lower())
            finally:
                client.close_pool()

    def test_snapshot_cache_isolation_footer_handling_and_browse_seeding(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            try:
                # read() without tab_id must NOT hijack client.current_tab!
                self.assertIsNone(client.current_tab)
                client.read()
                self.assertIsNone(client.current_tab)

                # Separate filter & viewport_only baselines must never poison each other
                tid = client.open("https://iso.test/")["id"]
                full_r = client.read(tab_id=tid, viewport_only=False)
                self.assertIn("(offscreen)", full_r["page"])
                vp_r = client.read(tab_id=tid, viewport_only=True)
                self.assertNotIn("(offscreen)", vp_r["page"])
                self.assertIn("offscreen elements omitted", vp_r["page"])
                all_r = client.read(tab_id=tid, filter="all")
                self.assertIn("[r8] img", all_r["page"])

                # Diffs on each variant must report unchanged (no footer or cross-variant poisoning!)
                d_full = client.read(tab_id=tid, viewport_only=False, diff=True)
                self.assertTrue(d_full["diff"]["is_diff"])
                self.assertFalse(d_full["diff"]["changed"])
                d_vp = client.read(tab_id=tid, viewport_only=True, diff=True)
                self.assertTrue(d_vp["diff"]["is_diff"])
                self.assertFalse(d_vp["diff"]["changed"])
                d_all = client.read(tab_id=tid, filter="all", diff=True)
                self.assertTrue(d_all["diff"]["is_diff"])
                self.assertFalse(d_all["diff"]["changed"])

                # browse(urls=[...], keep_open=True) seeds snapshot cache for every kept tab
                multi_res = client.browse(
                    urls=["https://iso.test/a", "https://iso.test/b"],
                    mode="read",
                    keep_open=True,
                )
                self.assertTrue(multi_res["ok"])
                for item in multi_res["results"]:
                    mtid = item["tab_id"]
                    self.assertIsNotNone(mtid)
                    md = client.read(tab_id=mtid, diff=True)
                    self.assertTrue(md["diff"]["is_diff"])
                    self.assertFalse(md["diff"]["changed"])
                    client.close(mtid)
                client.close(tid)
            finally:
                client.close_pool()

    def test_contract_v2_semantic_norm_optional_observe_capture_reader_and_spill(self) -> None:
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            try:
                tid = client.open("https://v2.test/app")["id"]
                # Add a second button with similar label to verify role/nth disambiguation
                srv.add_element(tid, role="button", name="Submit Order", x=520, y=260)

                # Semantic match + role + optional banner skip + observe + norm coords in 1 batch
                batch = client.execute_batch(
                    [
                        {"do": "click", "match": "Nonexistent Cookie Banner", "optional": True},
                        {"do": "fill", "match": "Search", "role": "textbox", "value": "webkit"},
                        {"do": "click", "match": "Submit", "role": "button", "exact": True},
                        {"do": "click", "norm": [500, 300]},
                        {"do": "wait", "url": "v2.test"},
                        {"do": "wait", "text": "DefinitelyAbsent", "gone": True},
                    ],
                    tab_id=tid,
                    observe="viewport",
                )
                self.assertTrue(batch["ok"], batch)
                self.assertTrue(batch["results"][0]["result"].get("skipped"))
                self.assertIn("observation", batch)
                self.assertIn('value="webkit"', batch["text"])

                # Ambiguous substring match without exact/nth produces helpful candidate error
                srv.add_element(tid, role="button", name="Submit Draft", x=520, y=300)
                with self.assertRaisesRegex(Refused, "ambiguous match"):
                    client.click(tab_id=tid, match="Subm", role="button")

                # Native reader mode & native a.capture + legacy a.capture fallback
                rd = client.text(tab_id=tid, mode="reader")
                self.assertEqual(rd.get("mode"), "reader")
                self.assertTrue(rd["text"].startswith("# "))

                cap = client.capture(tab_id=tid, annotate=True)
                self.assertTrue(cap.get("annotated"))
                self.assertIn("page", cap)
                self.assertTrue(cap.get("jpeg"))

                srv.supports_capture = False
                cap_fb = client.capture(tab_id=tid, annotate=True)
                self.assertIn("page", cap_fb)
                self.assertTrue(cap_fb.get("jpeg"))

                # Batch with shot preserves images list; batch with open + output=last includes tabId header
                b_img = client.execute_batch(
                    [
                        {"do": "open", "url": "https://v2.test/shot"},
                        {"do": "shot", "scale": 0.5},
                    ],
                    output="last",
                )
                self.assertTrue(b_img["ok"])
                self.assertEqual(len(b_img["images"]), 1)
                self.assertIn(f"tabId: {b_img['tab_id']}", b_img["text"])
                client.close(b_img["tab_id"])
                client.close(tid)
            finally:
                client.close_pool()

        # Step 0 navigate(url) auto-open fallback when access < "Your tabs too"
        with MockSearchServer(yours=False) as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            try:
                res = client.execute_batch(
                    [
                        {"do": "navigate", "url": "https://auto-open.test/"},
                        {"do": "read"},
                    ],
                    auto_close=True,
                )
                self.assertTrue(res["ok"], res)
                self.assertIn("auto-open.test", res["text"])
                self.assertEqual(len(srv.tabs), 1)  # autoClosed cleanly
            finally:
                client.close_pool()

        # Shared spill_output creates 0600 file with head/tail preview
        big = "\n".join(f"line {i:04d} payload" for i in range(2500))
        rendered, spill_path = sc.spill_output(big, threshold=2000)
        self.assertIsNotNone(spill_path)
        assert spill_path is not None
        try:
            mode = stat.S_IMODE(os.stat(spill_path).st_mode)
            self.assertEqual(mode, 0o600)
            self.assertIn(spill_path, rendered)
            self.assertIn("line 0000", rendered)
            self.assertIn("line 2499", rendered)
        finally:
            os.unlink(spill_path)

    def test_legacy_bench_script_newline_framing_and_timeout(self) -> None:
        import subprocess

        repo_root = os.path.dirname(_MCP_DIR)
        bench_script = os.path.join(repo_root, "bench")
        with tempfile.TemporaryDirectory(prefix="smcp-bn-", dir="/tmp") as td:
            sock_path = os.path.join(td, "bench.sock")
            srv_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv_sock.bind(sock_path)
            srv_sock.listen(4)
            stop_evt = threading.Event()
            mode_flag = ["hold_open"]

            def _serve() -> None:
                srv_sock.settimeout(0.2)
                while not stop_evt.is_set():
                    try:
                        conn, _ = srv_sock.accept()
                    except socket.timeout:
                        continue
                    except OSError:
                        break
                    try:
                        conn.recv(4096)
                        if mode_flag[0] == "hold_open":
                            conn.sendall(b'{"tabs":[]}\n')
                            # Keep socket open for 1.5s without EOF — bench must break immediately on \n!
                            stop_evt.wait(1.5)
                        else:
                            # Stall silently to exercise SEARCH_BENCH_TIMEOUT
                            stop_evt.wait(1.5)
                    except OSError:
                        pass
                    finally:
                        conn.close()

            th = threading.Thread(target=_serve, daemon=True)
            th.start()
            try:
                # 1. Immediate newline return without waiting for peer EOF
                env = dict(os.environ)
                env["SEARCH_SOCKET"] = sock_path
                t0 = time.monotonic()
                proc = subprocess.run(
                    [sys.executable, bench_script, "tabs"],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=5,
                )
                elapsed = time.monotonic() - t0
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertLess(elapsed, 0.8, f"bench waited for EOF ({elapsed:.2f}s)")

                # 2. Bounded timeout when server stalls
                mode_flag[0] = "stall"
                env["SEARCH_BENCH_TIMEOUT"] = "0.2"
                t1 = time.monotonic()
                proc2 = subprocess.run(
                    [sys.executable, bench_script, "tabs"],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=5,
                )
                elapsed2 = time.monotonic() - t1
                self.assertNotEqual(proc2.returncode, 0)
                self.assertLess(elapsed2, 1.0)
                self.assertIn("within 0.2s", proc2.stderr.lower())
            finally:
                stop_evt.set()
                srv_sock.close()
                th.join(timeout=2.0)

    def test_format_answer_int_dialogs_and_webp_base64_key(self) -> None:
        # Regression: Agent.swift a.read returns "dialogs": <int> counter (must NOT crash _format_decorations!)
        rendered_int = sc.format_answer(
            "a.read",
            {"page": "Page — https://dlg.test/\n[r1] button \"OK\"", "dialogs": 2, "errors": 1, "opened": 0},
        )
        self.assertIn("Page — https://dlg.test/", rendered_int)
        self.assertIn("dialogs: 2", rendered_int)

        # Zero int dialogs should not emit decoration
        rendered_zero = sc.format_answer("a.read", {"page": "Clean — https://dlg.test/", "dialogs": 0})
        self.assertEqual(rendered_zero, "Clean — https://dlg.test/")

        # List form dialogs still formats full entries
        rendered_list = sc.format_answer(
            "a.click",
            {"ok": True, "dialogs": [{"kind": "alert", "message": "Saved!", "accepted": True}]},
        )
        self.assertIn("the page asked (alert): Saved! — accepted", rendered_list)

        # WebP base64 key parity across format_answer, format_observation, and shot(format="webp")
        webp_reply = {"webp": mock_server.FAKE_JPEG_B64, "width": 640, "height": 400, "format": "webp"}
        self.assertIn("640×400 webp", sc.format_answer("a.shot", webp_reply))
        self.assertIn("640×400 webp", sc.format_observation(webp_reply))
        with MockSearchServer() as srv:
            client = SearchClient(socket_path=srv.socket_path, auto_launch=False)
            try:
                tid = client.open("https://webp.test/")["id"]
                srv.queue_dialog(tid, kind="alert", message="Hello")
                rd = client.read(tab_id=tid)
                self.assertEqual(rd.get("dialogs"), 1)
                self.assertIn("dialogs: 1", sc.format_answer("a.read", rd))
                sh = client.shot(tab_id=tid, format="webp")
                self.assertIn("webp", sh)
                self.assertIn("webp", sc.format_answer("a.shot", sh))
                client.close(tid)
            finally:
                client.close_pool()


if __name__ == "__main__":
    unittest.main()
