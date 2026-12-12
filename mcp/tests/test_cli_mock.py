#!/usr/bin/env python3
"""Headless CLI integration tests invoking real `./sweb` subprocesses against `MockSearchServer`.

Covers all 15 subcommands, session state persistence (`0600` + corrupt recovery),
cross-process `read --diff`, pull-model spill-to-disk (`0600` + `--no-spill`),
exit codes (`0`/`1`/`2`), and cwd/symlink independence. Pure Python 3 stdlib only.

Run with:
    python3 -m unittest mcp/tests/test_cli_mock.py -v
"""

from __future__ import annotations

import glob
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from typing import Dict, List, Optional

_TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
_MCP_DIR = os.path.dirname(_TESTS_DIR)
_REPO_ROOT = os.path.dirname(_MCP_DIR)
_SWEB = os.path.join(_REPO_ROOT, "sweb")

for _p in (_MCP_DIR, _TESTS_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from mock_server import MockSearchServer  # noqa: E402


class TestSwebCliMock(unittest.TestCase):
    def setUp(self) -> None:
        self.srv = MockSearchServer()
        self.srv.start()
        self.state_file = os.path.join(self.srv.temp_dir, "state.json")
        self._cleanup_files: List[str] = []

    def tearDown(self) -> None:
        for path in self._cleanup_files:
            try:
                if os.path.exists(path):
                    os.unlink(path)
            except OSError:
                pass
        self.srv.stop()

    def run_sweb(
        self,
        args: List[str],
        *,
        stdin_text: Optional[str] = None,
        use_env_socket: bool = False,
        include_defaults: bool = True,
        cwd: Optional[str] = None,
        executable: Optional[str] = None,
        extra_env: Optional[Dict[str, str]] = None,
    ) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env.pop("SEARCH_WORLD", None)
        env.pop("SEARCH_PROBE", None)
        env.pop("SEARCH_SOCKET", None)
        env.pop("SWEB_STATE_FILE", None)
        if use_env_socket:
            env["SEARCH_SOCKET"] = self.srv.socket_path
        if extra_env:
            env.update(extra_env)

        cmd = [executable or _SWEB]
        if include_defaults:
            if not use_env_socket:
                cmd.extend(["--socket", self.srv.socket_path])
            cmd.extend(["--state-file", self.state_file])
        cmd.extend(args)

        return subprocess.run(
            cmd,
            input=stdin_text,
            capture_output=True,
            text=True,
            encoding="utf-8",
            cwd=cwd or _REPO_ROOT,
            env=env,
            timeout=15,
        )

    def test_fetch_modes_flags_and_keep_open(self) -> None:
        self.srv.register_page(
            "https://cli-fetch.test/doc",
            title="CLI Doc",
            body_text="CLI article body " * 20,
            console=[{"level": "error", "time": 1, "text": "ReferenceError: x"}],
            network=[{"method": "GET", "url": "https://cli-fetch.test/bad", "type": "fetch", "status": 500, "ms": 9, "time": 1}],
        )
        base_tabs = len(self.srv.tabs)

        # --read + --viewport + --mobile + --private + --idle
        r_read = self.run_sweb(
            ["fetch", "https://cli-fetch.test/doc", "--read", "--viewport", "--mobile", "--private", "--idle"]
        )
        self.assertEqual(r_read.returncode, 0, r_read.stderr)
        self.assertIn("CLI Doc", r_read.stdout)
        self.assertNotIn("(offscreen)", r_read.stdout)
        self.assertEqual(len(self.srv.tabs), base_tabs)
        open_req = self.srv.requests_for("a.open")[-1]
        self.assertTrue(open_req.get("mobile"))
        self.assertTrue(open_req.get("private"))

        # --text + --max-chars + --wait-text
        r_text = self.run_sweb(["fetch", "https://cli-fetch.test/doc", "--text", "--max-chars", "30", "--wait-text", "CLI Doc"])
        self.assertEqual(r_text.returncode, 0, r_text.stderr)
        self.assertIn("CLI article", r_text.stdout)

        # --js + --wait-sel
        r_js = self.run_sweb(["fetch", "https://cli-fetch.test/doc", "--js", "document.title", "--wait-sel", "#ok"])
        self.assertEqual(r_js.returncode, 0, r_js.stderr)
        self.assertEqual(r_js.stdout.strip(), "CLI Doc")

        # --audit
        r_audit = self.run_sweb(["fetch", "https://cli-fetch.test/doc", "--audit"])
        self.assertEqual(r_audit.returncode, 0, r_audit.stderr)
        self.assertIn("ReferenceError: x", r_audit.stdout)
        self.assertIn("500", r_audit.stdout)

        # --keep-open persists tab_id & seeds snapshot for immediate `read --diff`
        r_keep = self.run_sweb(["fetch", "https://cli-fetch.test/doc", "--keep-open", "--json"])
        self.assertEqual(r_keep.returncode, 0, r_keep.stderr)
        kept_data = json.loads(r_keep.stdout)
        kept_id = kept_data["tab_id"]
        self.assertTrue(kept_id)
        self.assertEqual(len(self.srv.tabs), base_tabs + 1)

        r_diff = self.run_sweb(["read", "--diff"])
        self.assertEqual(r_diff.returncode, 0, r_diff.stderr)
        self.assertIn("unchanged:", r_diff.stdout)

        self.assertEqual(self.run_sweb(["close"]).returncode, 0)
        self.assertEqual(len(self.srv.tabs), base_tabs)

    def test_fetch_failure_and_limited_read_state(self) -> None:
        self.srv.register_page("https://broken.test/", failure="navigation failed")
        failed = self.run_sweb(["fetch", "https://broken.test/"])
        self.assertEqual(failed.returncode, 1)
        self.assertIn("navigation failed", failed.stdout)
        opened = self.run_sweb(["fetch", "https://snapshot.test/", "--keep-open"])
        self.assertEqual(opened.returncode, 0, opened.stderr)
        limited = self.run_sweb(["read", "--max", "1"])
        self.assertEqual(limited.returncode, 0, limited.stderr)
        self.assertIn("unchanged:", self.run_sweb(["read", "--diff"]).stdout)

    def test_multi_positional_file_stdin_and_partial_error(self) -> None:
        urls = [f"https://cli-multi.test/p{i}" for i in range(4)]
        for i, u in enumerate(urls):
            self.srv.register_page(u, title=f"Multi {i}", body_text=f"Text {i}")
        base_tabs = len(self.srv.tabs)

        # Positional URLs
        r_pos = self.run_sweb(["multi", urls[0], urls[1], "--text", "--workers", "4"])
        self.assertEqual(r_pos.returncode, 0, r_pos.stderr)
        self.assertIn("Text 0", r_pos.stdout)
        self.assertIn("Text 1", r_pos.stdout)

        # --urls-file
        urls_file = os.path.join(self.srv.temp_dir, "urls.txt")
        with open(urls_file, "w", encoding="utf-8") as f:
            f.write(f"# comment line\n{urls[2]}\n\n{urls[3]}\n")
        r_file = self.run_sweb(["multi", "--urls-file", urls_file, "--text", "--json"])
        self.assertEqual(r_file.returncode, 0, r_file.stderr)
        parsed = json.loads(r_file.stdout)
        self.assertTrue(parsed["ok"])
        self.assertEqual([x["url"] for x in parsed["results"]], [urls[2], urls[3]])

        # Auto-piped stdin (no positional URLs)
        r_stdin = self.run_sweb(["multi", "--text"], stdin_text=f"{urls[0]}\n{urls[2]}\n")
        self.assertEqual(r_stdin.returncode, 0, r_stdin.stderr)
        self.assertIn("Text 0", r_stdin.stdout)
        self.assertIn("Text 2", r_stdin.stdout)

        # Partial failure returns exit code 1 while still printing all results in order
        self.srv.inject_error("a.open", "boom-url-1", once=True, predicate=lambda req: req.get("url") == urls[1])
        r_fail = self.run_sweb(["multi", "--urls-file", "-", "--text"], stdin_text="\n".join(urls[:3]) + "\n")
        self.assertEqual(r_fail.returncode, 1)
        self.assertIn("1/3 URL(s) failed", r_fail.stderr)
        self.assertIn("ERROR (https://cli-multi.test/p1): boom-url-1", r_fail.stdout)
        self.assertIn("Text 0", r_fail.stdout)
        self.assertIn("Text 2", r_fail.stdout)
        self.assertEqual(len(self.srv.tabs), base_tabs)

    def test_flow_inline_file_stdin_output_modes_and_preserves_prior_tab(self) -> None:
        self.srv.register_page("https://cli-flow.test/home", title="Home")
        self.srv.register_page("https://cli-flow.test/ephem", title="Ephem")

        # Establish an existing active tab first
        r_open = self.run_sweb(["open", "https://cli-flow.test/home", "--json"])
        self.assertEqual(r_open.returncode, 0, r_open.stderr)
        prior_tid = json.loads(r_open.stdout)["id"]

        # Ephemeral flow (--open ... --close) must preserve prior active tab in state file!
        steps_json = json.dumps([{"do": "fill", "ref": "r3", "value": "flowval"}, {"do": "read"}])
        r_inline = self.run_sweb(
            ["flow", "--open", "https://cli-flow.test/ephem", "--close", "--steps", steps_json, "--output", "compact"]
        )
        self.assertEqual(r_inline.returncode, 0, r_inline.stderr)
        self.assertIn('value="flowval"', r_inline.stdout)
        with open(self.state_file, "r", encoding="utf-8") as f:
            st = json.load(f)
        self.assertEqual(st["tab_id"], prior_tid)

        # --file with object payload + output=last
        flow_file = os.path.join(self.srv.temp_dir, "flow.json")
        with open(flow_file, "w", encoding="utf-8") as f:
            json.dump(
                {"steps": [{"do": "click", "ref": "r4"}, {"do": "js", "code": "document.title"}], "output": "last"},
                f,
            )
        r_file = self.run_sweb(["flow", "--file", flow_file])
        self.assertEqual(r_file.returncode, 0, r_file.stderr)
        self.assertEqual(r_file.stdout.strip(), "Home")

        # Piped stdin JSON array + --output all
        r_stdin = self.run_sweb(
            ["flow", "--output", "all"],
            stdin_text=json.dumps([{"do": "click", "ref": "r4"}, {"do": "js", "code": "1+1"}]),
        )
        self.assertEqual(r_stdin.returncode, 0, r_stdin.stderr)
        self.assertIn('"at":', r_stdin.stdout)
        self.assertIn("2. js: 2", r_stdin.stdout)

        # --continue-on-error + --output errors -> exits 1 with stderr summary
        r_err = self.run_sweb(
            [
                "flow",
                "--steps",
                json.dumps([{"do": "js", "code": "throw err1"}, {"do": "js", "code": "1+1"}]),
                "--output",
                "errors",
                "--continue-on-error",
            ]
        )
        self.assertEqual(r_err.returncode, 1)
        self.assertIn("flow failed", r_err.stderr)
        self.assertIn("error:", r_err.stdout)

        self.assertEqual(self.run_sweb(["close"]).returncode, 0)

    def test_stateful_tabs_open_show_read_diff_find_text_js_act_console_network_shot(self) -> None:
        self.srv.register_page("https://cli-state.test/p1", title="Page One", body_text="Alpha Beta Gamma " * 10)
        self.srv.register_page("https://cli-state.test/p2", title="Page Two", body_text="Second page body")

        # tabs via SEARCH_SOCKET env
        r_tabs = self.run_sweb(["tabs"], use_env_socket=True)
        self.assertEqual(r_tabs.returncode, 0, r_tabs.stderr)
        self.assertIn("example.com", r_tabs.stdout)

        # open
        r_open = self.run_sweb(["open", "https://cli-state.test/p1", "--json"])
        self.assertEqual(r_open.returncode, 0, r_open.stderr)
        tid = json.loads(r_open.stdout)["id"]

        # show
        r_show = self.run_sweb(["show"])
        self.assertEqual(r_show.returncode, 0, r_show.stderr)
        self.assertIn("in front:", r_show.stdout)

        # read (plain + --viewport) seeds snapshot across processes
        r_read1 = self.run_sweb(["read", "--viewport"])
        self.assertEqual(r_read1.returncode, 0, r_read1.stderr)
        self.assertIn("Page One", r_read1.stdout)
        self.assertNotIn("(offscreen)", r_read1.stdout)

        # Cross-process read --diff -> unchanged
        r_diff1 = self.run_sweb(["read", "--diff", "--viewport"])
        self.assertEqual(r_diff1.returncode, 0, r_diff1.stderr)
        self.assertIn("unchanged:", r_diff1.stdout)

        # act fill with negative value AND trailing global flags!
        r_fill = self.run_sweb(["act", "fill", "r3", "-42", "--json"])
        self.assertEqual(r_fill.returncode, 0, r_fill.stderr)
        self.assertTrue(json.loads(r_fill.stdout)["ok"])

        # Cross-process read --diff -> shows + / - delta for value="-42"
        r_diff2 = self.run_sweb(["read", "--diff", "--viewport"])
        self.assertEqual(r_diff2.returncode, 0, r_diff2.stderr)
        self.assertIn('value="-42"', r_diff2.stdout)
        self.assertIn("unchanged:", r_diff2.stdout)

        # find & js WITHOUT tab_id and WITH explicit tab_id
        self.assertIn("Submit", self.run_sweb(["find", "Submit"]).stdout)
        self.assertIn("Submit", self.run_sweb(["find", tid, "Submit"]).stdout)
        self.assertEqual(self.run_sweb(["js", "document.title"]).stdout.strip(), "Page One")
        self.assertEqual(self.run_sweb(["js", tid, "1+1"]).stdout.strip(), "2")

        # text with --max-chars
        r_txt = self.run_sweb(["text", "--max-chars", "25"])
        self.assertEqual(r_txt.returncode, 0, r_txt.stderr)
        self.assertIn("Alpha Beta", r_txt.stdout)

        # Other act verbs
        for act_args in (
            ["act", "click", "r4"],
            ["act", "hover", "r4"],
            ["act", "type", "--ref", "r3", "hello"],
            ["act", "key", "Enter"],
            ["act", "scroll", "down", "2"],
            ["act", "scroll_to", "r7"],
            ["act", "drag", "r4", "200,200"],
            ["act", "focus", "r3"],
            ["act", "wait", "--idle"],
            ["act", "sleep", "0.01"],
        ):
            r = self.run_sweb(act_args)
            self.assertEqual(r.returncode, 0, f"{act_args} failed: {r.stderr}")

        # act navigate resets cross-process diff baseline!
        r_nav = self.run_sweb(["act", "navigate", "https://cli-state.test/p2"])
        self.assertEqual(r_nav.returncode, 0, r_nav.stderr)
        r_diff3 = self.run_sweb(["read", "--diff"])
        self.assertEqual(r_diff3.returncode, 0, r_diff3.stderr)
        self.assertIn("Page Two — https://cli-state.test/p2", r_diff3.stdout)
        self.assertNotIn("unchanged:", r_diff3.stdout)

        # console + invalid regex -> exit 1
        self.srv.add_console_message(tid, "cli-err-msg", level="error")
        r_con = self.run_sweb(["console", "--errors"])
        self.assertEqual(r_con.returncode, 0, r_con.stderr)
        self.assertIn("cli-err-msg", r_con.stdout)

        r_bad_re = self.run_sweb(["console", "--pattern", "[bad"])
        self.assertEqual(r_bad_re.returncode, 1)
        self.assertIn("invalid regex", r_bad_re.stderr)

        # network --failed
        self.srv.add_network_request(tid, "https://cli-state.test/502", status=502)
        r_net = self.run_sweb(["network", "--failed"])
        self.assertEqual(r_net.returncode, 0, r_net.stderr)
        self.assertIn("502", r_net.stdout)

        # shot saves valid JPEG to disk & --json omits base64 blob
        shot_out = os.path.join(self.srv.temp_dir, "cli-shot.jpg")
        r_shot = self.run_sweb(["shot", shot_out, "--scale", "0.5", "--quality", "0.75", "--json"])
        self.assertEqual(r_shot.returncode, 0, r_shot.stderr)
        shot_data = json.loads(r_shot.stdout)
        self.assertNotIn("jpeg", shot_data)
        self.assertEqual(shot_data["path"], shot_out)
        self.assertGreater(shot_data["bytes"], 100)
        with open(shot_out, "rb") as f:
            jpg = f.read()
        self.assertEqual(jpg[:3], b"\xff\xd8\xff")
        self.assertEqual(jpg[-2:], b"\xff\xd9")

        # close clears active tab
        r_close = self.run_sweb(["close"])
        self.assertEqual(r_close.returncode, 0, r_close.stderr)
        self.assertIn(f"closed {tid}", r_close.stdout)

    def test_state_file_permissions_corrupt_recovery_spill_exit_codes_and_cwd(self) -> None:
        # 1. Corrupt state file recovers cleanly and rewrites valid 0600 JSON
        with open(self.state_file, "w", encoding="utf-8") as f:
            f.write("{corrupt json!!!")
        r_ok = self.run_sweb(["tabs"])
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
        mode = stat.S_IMODE(os.stat(self.state_file).st_mode)
        self.assertEqual(mode, 0o600, f"state file mode expected 0600, got {oct(mode)}")

        # 2. Spill-to-disk: --spill-threshold writes 0600 file + prints path/preview
        big_body = "LINE_DATA " * 200
        self.srv.register_page("https://cli-spill.test/", title="Spill Page", body_text=big_body)
        r_spill = self.run_sweb(["fetch", "https://cli-spill.test/", "--text", "--spill-threshold", "120"])
        self.assertEqual(r_spill.returncode, 0, r_spill.stderr)
        m = re.search(r"\[output spilled to (/tmp/sweb-out-\S+\.txt)", r_spill.stdout)
        self.assertIsNotNone(m, f"expected spill header, got: {r_spill.stdout[:200]!r}")
        assert m is not None
        spill_path = m.group(1)
        self._cleanup_files.append(spill_path)
        self.assertTrue(os.path.exists(spill_path))
        self.assertEqual(stat.S_IMODE(os.stat(spill_path).st_mode), 0o600)
        with open(spill_path, "r", encoding="utf-8") as f:
            self.assertIn(big_body, f.read())

        # --no-spill prints full output without spilling
        r_nospill = self.run_sweb(
            ["fetch", "https://cli-spill.test/", "--text", "--spill-threshold", "120", "--no-spill"]
        )
        self.assertEqual(r_nospill.returncode, 0, r_nospill.stderr)
        self.assertNotIn("[output spilled to", r_nospill.stdout)
        self.assertIn(big_body, r_nospill.stdout)

        # 3. Exit codes: 2 for usage errors, 1 for unavailable socket
        self.assertEqual(self.run_sweb([], include_defaults=False).returncode, 2)
        self.assertEqual(self.run_sweb(["unknown_subcmd"], include_defaults=False).returncode, 2)
        self.assertEqual(self.run_sweb(["--timeout", "abc", "tabs"], include_defaults=False).returncode, 2)
        self.assertEqual(
            self.run_sweb(
                ["--socket", "/tmp/smcp-missing-cli-99999.sock", "--state-file", self.state_file, "tabs"],
                include_defaults=False,
            ).returncode,
            1,
        )

        # 4. cwd=/tmp and symlink independence
        symlink_path = os.path.join(self.srv.temp_dir, "sweb-link")
        os.symlink(_SWEB, symlink_path)
        r_tmp = self.run_sweb(["tabs"], cwd="/tmp", executable=symlink_path)
        self.assertEqual(r_tmp.returncode, 0, r_tmp.stderr)
        self.assertIn("example.com", r_tmp.stdout)

    def test_audit_security_state_baseline_and_validation_regressions(self) -> None:
        # #1: auto-path shot in /tmp uses mkstemp (0o600) and cleans up on error
        r_open = self.run_sweb(["open", "https://cli-audit.test/", "--json"])
        self.assertEqual(r_open.returncode, 0, r_open.stderr)
        prior_tid = json.loads(r_open.stdout)["id"]

        r_auto_shot = self.run_sweb(["shot", "--json"])
        self.assertEqual(r_auto_shot.returncode, 0, r_auto_shot.stderr)
        auto_path = json.loads(r_auto_shot.stdout)["path"]
        self._cleanup_files.append(auto_path)
        self.assertTrue(os.path.exists(auto_path))
        self.assertEqual(stat.S_IMODE(os.stat(auto_path).st_mode), 0o600)

        # Failed auto-path shot must NOT leak an empty temp file
        tmp_dir = tempfile.gettempdir()
        before_shots = set(glob.glob(os.path.join(tmp_dir, "sweb-shot-*.jpg")))
        self.srv.inject_error("a.shot", "shot boom", once=True)
        r_shot_fail = self.run_sweb(["shot"])
        self.assertEqual(r_shot_fail.returncode, 1)
        after_shots = set(glob.glob(os.path.join(tmp_dir, "sweb-shot-*.jpg")))
        self.assertEqual(after_shots - before_shots, set(), "failed auto-shot leaked temp file")

        # #3: load_state ignores symlinked state file (O_NOFOLLOW) without following it
        poison_target = os.path.join(self.srv.temp_dir, "poison.json")
        with open(poison_target, "w", encoding="utf-8") as f:
            json.dump({"tab_id": "poisoned9999", "snapshots": {}}, f)
        sym_state = os.path.join(self.srv.temp_dir, "sym-state.json")
        os.symlink(poison_target, sym_state)
        r_sym = self.run_sweb(
            ["--socket", self.srv.socket_path, "--state-file", sym_state, "tabs"],
            include_defaults=False,
        )
        self.assertEqual(r_sym.returncode, 0, r_sym.stderr)
        # Target file was NOT modified and symlink was safely replaced
        with open(poison_target, "r", encoding="utf-8") as f:
            self.assertEqual(json.load(f)["tab_id"], "poisoned9999")
        self.assertFalse(os.path.islink(sym_state))
        with open(sym_state, "r", encoding="utf-8") as f:
            self.assertIsNone(json.load(f)["tab_id"])

        # #4: failing ephemeral flow --open ... --close preserves prior active tab in state
        r_fail_flow = self.run_sweb(
            [
                "flow",
                "--open",
                "https://cli-audit.test/ephem",
                "--close",
                "--steps",
                '[{"do":"js","code":"throw boom"}]',
            ]
        )
        self.assertEqual(r_fail_flow.returncode, 1)
        with open(self.state_file, "r", encoding="utf-8") as f:
            st_after = json.load(f)
        self.assertEqual(st_after["tab_id"], prior_tid)

        # #5: scoped `read --ref r1` and `read --selector #search-input` do NOT poison full-page `--diff` baseline
        self.assertEqual(self.run_sweb(["read"]).returncode, 0)
        r_scoped = self.run_sweb(["read", "--ref", "r1"])
        self.assertEqual(r_scoped.returncode, 0, r_scoped.stderr)
        self.assertIn("[r1]", r_scoped.stdout)
        r_sel = self.run_sweb(["read", "--selector", "#search-input"])
        self.assertEqual(r_sel.returncode, 0, r_sel.stderr)
        self.assertIn("[r3] textbox", r_sel.stdout)
        self.assertNotIn("[r4] button", r_sel.stdout)
        self.assertEqual(self.run_sweb(["read", "--selector", "#missing"]).returncode, 1)
        r_diff = self.run_sweb(["read", "--diff"])
        self.assertEqual(r_diff.returncode, 0, r_diff.stderr)
        self.assertIn("unchanged:", r_diff.stdout)

        # Phase 2 CLI flags: act navigate --no-wait, fetch/multi --selector & --workers 12, flow/act --no-settle
        r_nw = self.run_sweb(["act", "navigate", "https://cli-audit.test/2", "--no-wait"])
        self.assertEqual(r_nw.returncode, 0, r_nw.stderr)
        self.assertIs(self.srv.requests_for("a.navigate")[-1].get("wait"), False)

        r_fsel = self.run_sweb(["fetch", "https://cli-audit.test/", "--selector", "#search-input"])
        self.assertEqual(r_fsel.returncode, 0, r_fsel.stderr)
        self.assertIn("[r3] textbox", r_fsel.stdout)
        self.assertNotIn("[r4] button", r_fsel.stdout)

        r_msel = self.run_sweb(
            ["multi", "https://cli-audit.test/m1", "https://cli-audit.test/m2", "--selector", "#search-input", "--workers", "12"]
        )
        self.assertEqual(r_msel.returncode, 0, r_msel.stderr)
        self.assertIn("[r3] textbox", r_msel.stdout)

        self.srv.clear_requests()
        r_flow_ns = self.run_sweb(
            ["flow", "--no-settle", "--steps", '[{"do":"click","ref":"r4"},{"do":"type","ref":"r3","text":"hi"}]']
        )
        self.assertEqual(r_flow_ns.returncode, 0, r_flow_ns.stderr)
        flow_steps = self.srv.requests_for("a.batch")[-1]["steps"]
        self.assertIs(flow_steps[0].get("settle"), False)
        self.assertIs(flow_steps[1].get("settle"), False)

        for act_cmd, wire_verb in (
            (["act", "click", "r4", "--no-settle"], "a.click"),
            (["act", "type", "--ref", "r3", "hi", "--no-settle"], "a.type"),
            (["act", "key", "Enter", "--no-settle"], "a.key"),
            (["act", "drag", "r4", "200,200", "--no-settle"], "a.drag"),
        ):
            r_act = self.run_sweb(act_cmd)
            self.assertEqual(r_act.returncode, 0, f"{act_cmd}: {r_act.stderr}")
            self.assertIs(self.srv.requests_for(wire_verb)[-1].get("settle"), False)
        self.assertEqual(self.run_sweb(["act", "click", "r4"]).returncode, 0)
        self.assertNotIn("settle", self.srv.requests_for("a.click")[-1])

        # Non-finite durations rejected with exit code 2
        for bad_args in (
            ["--timeout", "nan", "tabs"],
            ["--timeout", "inf", "tabs"],
            ["act", "sleep", "inf"],
            ["act", "sleep", "nan"],
            ["act", "wait", "--seconds", "nan"],
        ):
            with self.subTest(bad_args=bad_args):
                r_bad = self.run_sweb(bad_args)
                self.assertEqual(r_bad.returncode, 2, f"expected exit 2 for {bad_args}, got {r_bad.returncode}: {r_bad.stderr}")

        self.assertEqual(self.run_sweb(["close"]).returncode, 0)

    def test_p0_fixes_numeric_queries_new_subcommands_and_contract_v2_flags(self) -> None:
        # 1. Numeric find & js queries must NEVER hijack first token as tab ID!
        self.srv.register_page(
            "https://cli-v2.test/report",
            title="Annual Report 2026",
            body_text="2026 report highlights.",
            elements=[
                {"ref": "r1", "role": "heading", "name": "2026 report", "x": 100, "y": 50},
                {"ref": "r2", "role": "textbox", "name": "Search", "x": 200, "y": 120, "el_id": "search-input"},
                {"ref": "r3", "role": "button", "name": "Submit", "x": 320, "y": 120, "el_id": "submit-btn"},
                {"ref": "r4", "role": "file", "name": "Upload", "x": 0, "y": 0, "hidden": True, "el_id": "file-upload"},
                {"ref": "r5", "role": "link", "name": "Footer", "x": 100, "y": 1500, "offscreen": True},
            ],
        )
        r_open = self.run_sweb(["open", "https://cli-v2.test/report"])
        self.assertEqual(r_open.returncode, 0, r_open.stderr)

        r_find = self.run_sweb(["find", "2026", "report"])
        self.assertEqual(r_find.returncode, 0, r_find.stderr)
        self.assertIn("2026 report", r_find.stdout)

        r_js = self.run_sweb(["js", "1", "+", "1"])
        self.assertEqual(r_js.returncode, 0, r_js.stderr)
        self.assertEqual(r_js.stdout.strip(), "2")

        # 2. --compact / --no-coords / --reader flags
        r_read_c = self.run_sweb(["read", "--compact"])
        self.assertEqual(r_read_c.returncode, 0, r_read_c.stderr)
        self.assertNotIn("@200,120", r_read_c.stdout)
        self.assertNotIn("(offscreen)", r_read_c.stdout)

        r_txt_r = self.run_sweb(["text", "--reader"])
        self.assertEqual(r_txt_r.returncode, 0, r_txt_r.stderr)
        self.assertIn("# Annual Report 2026", r_txt_r.stdout)

        # 3. New subcommands: capture (som), resize, dialog, upload
        cap_path = os.path.join(self.srv.temp_dir, "cap.webp")
        r_cap = self.run_sweb(["som", cap_path, "--webp"])
        self.assertEqual(r_cap.returncode, 0, r_cap.stderr)
        self.assertTrue(os.path.exists(cap_path))
        self.assertIn("Annual Report 2026", r_cap.stdout)

        r_res = self.run_sweb(["resize", "390", "844", "--mobile"])
        self.assertEqual(r_res.returncode, 0, r_res.stderr)
        self.assertIn("390×844", r_res.stdout)
        self.assertIn("phone", r_res.stdout)

        r_dlg = self.run_sweb(["dialog", "--accept", "--text", "yes"])
        self.assertEqual(r_dlg.returncode, 0, r_dlg.stderr)
        self.assertIn("accept", r_dlg.stdout)

        up_file = os.path.join(self.srv.temp_dir, "doc.txt")
        with open(up_file, "wb") as f:
            f.write(b"upload payload")
        r_up = self.run_sweb(["upload", "--match", "Upload", up_file])
        self.assertEqual(r_up.returncode, 0, r_up.stderr)
        self.assertIn("1 file", r_up.stdout)

        # 4. act semantic --match / --norm / --observe / wait --url & --gone
        r_fill = self.run_sweb(["act", "fill", "--match", "Search", "hello", "--observe", "viewport"])
        self.assertEqual(r_fill.returncode, 0, r_fill.stderr)
        self.assertIn('value="hello"', r_fill.stdout)

        r_clk = self.run_sweb(["act", "click", "--match", "Submit", "--role", "button", "--observe", "diff"])
        self.assertEqual(r_clk.returncode, 0, r_clk.stderr)

        r_norm = self.run_sweb(["act", "click", "--norm", "500,300"])
        self.assertEqual(r_norm.returncode, 0, r_norm.stderr)

        r_wurl = self.run_sweb(["act", "wait", "--url", "cli-v2.test"])
        self.assertEqual(r_wurl.returncode, 0, r_wurl.stderr)

        r_wgone = self.run_sweb(["act", "wait", "--text", "NoSuchBanner", "--gone"])
        self.assertEqual(r_wgone.returncode, 0, r_wgone.stderr)

        # 5. flow --open --auto-close --observe diff + fetch --reader
        r_flow = self.run_sweb(
            [
                "flow",
                "--open",
                "https://cli-v2.test/report",
                "--auto-close",
                "--observe",
                "viewport",
                "--steps",
                '[{"do":"fill","match":"Search","value":"flowed"}]',
            ]
        )
        self.assertEqual(r_flow.returncode, 0, r_flow.stderr)
        self.assertIn('value="flowed"', r_flow.stdout)

        r_fetch_r = self.run_sweb(["fetch", "https://cli-v2.test/report", "--reader"])
        self.assertEqual(r_fetch_r.returncode, 0, r_fetch_r.stderr)
        self.assertIn("# Annual Report 2026", r_fetch_r.stdout)

        self.assertEqual(self.run_sweb(["close"]).returncode, 0)


if __name__ == "__main__":
    unittest.main()
