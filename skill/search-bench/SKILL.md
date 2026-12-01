---
name: search-bench
description: >
  Drive the Search macOS browser via ./sweb (fast zero-schema agent CLI),
  mcp/search_client.py (Python Code Mode), the search MCP server, or repo-root
  ./bench (browser chrome/extension testing). Use when the user asks to browse,
  fetch/scrape pages, test Search, drive the browser, run ./sweb or ./bench,
  screenshot a tab, check a panel, or exercise an extension, and when they run
  /search-bench.
metadata:
  short-description: Drive Search fast (./sweb, MCP, ./bench)
---

# Search Browser Automation

Search is a native Mac browser with a warm local Unix-socket daemon (`bench.sock`). Pick the fastest path for your runtime before calling any tool:

## Fast Path Decision Table

| Runtime / Task | Fastest Path | Why |
|---|---|---|
| **Sandboxed MCP agent** (Antigravity default shell sandbox blocks `AF_UNIX` `bench.sock`) | **`search` MCP**: `browse`, `batch(settle:false)`, `read_page(diff/selector)`, `computer(action="screenshot", scale=0.5, inline=false)` | Zero approval prompts; 1-turn compound calls eliminate schema & turn ping-pong |
| **Unsandboxed shell / Claude Code / terminal** (web reading, forms, scraping, dev audits) | **`./sweb`** (`fetch`, `multi`, `flow --no-settle`, `read --diff --selector`, `act`) | 0 MCP schema turns, `a.*` refs, cross-call diff, pull-model spill-to-disk |
| **Multi-step logic, loops, filtering, assertions** (unsandboxed Python) | **Code Mode**: `python3 -c "from mcp.search_client import SearchClient; ..."` | 1 LLM turn; intermediate DOMs stay in Python, never bloat context |
| **Browser UI / chrome / window / extensions** (`probe`, `ui`, `ext-*`, `resize`, `key`) | **`./bench --test`** (or `./bench --world NAME`) | Legacy dev-harness verbs live on `./bench` |

## Top 5 Copy-Paste Recipes

```bash
# 1. One-shot page read / text / JS / dev audit (opens -> waits -> extracts -> auto-closes)
./sweb fetch https://example.com --text
./sweb fetch http://localhost:3000 --audit --idle --viewport --selector 'main'

# 2. Parallel multi-URL fetch (up to 12 concurrent tabs on bench.sock, default 6)
./sweb multi https://a.example https://b.example https://c.example --text --workers 8

# 3. Declarative multi-step flow in 1 call (--no-settle skips 120ms pauses; auto-closes on error)
./sweb flow --open http://localhost:3000 --close --no-settle --output last --steps \
  '[{"do":"fill","ref":"r2","value":"hello"},{"do":"key","keys":"Enter"},{"do":"wait","text":"Results"},{"do":"read","viewport_only":true}]'

# 4. Interactive ref + cross-call diff loop (state persisted in /tmp/sweb-state-*)
./sweb open http://localhost:3000 && ./sweb read --viewport
./sweb act click r3 --no-settle && ./sweb read --diff
./sweb shot /tmp/page.jpg --scale 0.5 && ./sweb close

# 5. Python "Code Mode" (loops, filtering, assertions in 1 turn — zero DOM bloat)
python3 -c '
from mcp.search_client import SearchClient
c = SearchClient()
res = c.browse(urls=["https://example.com", "https://example.org"], mode="js", js="document.title")
print([r.get("value") for r in res["results"]])
'
```

*(Pass `--world test` to `./sweb` or `SearchClient(world="test")` to target a test world; run `./sweb --help` for all flags. Oversized text outputs auto-spill to `/tmp/sweb-out-*.txt` with head/tail preview.)*

---

# Search bench (`./bench` Dev & Chrome Harness)

Drive Search's chrome, panels, window, and extensions with `./bench` from the repo root. `./bench help` prints the full command syntax. This section covers worlds, safety, and `./bench` commands without touching the browser a person has open.

## Which process

Every command goes to one world. Pass the same flag on every call.

| Flag (`./bench` / `./sweb`) | Whose browser | Socket folder |
|---|---|---|
| `--test` / `--world test` | World `test` | `~/Library/Application Support/Search (test)/` |
| `--world NAME` | World `NAME` (lowercase letters, digits, hyphens) | `~/Library/Application Support/Search (NAME)/` |
| none | The installed browser they actually use | `~/Library/Application Support/Search/` |

Use a test world for any work that changes chrome, installs or removes extensions, resizes, sends real key events, or selects a tab. A `swift build` binary under `.build/` is always world `test`, even with no `SEARCH_PROBE`. `./fresh.sh` launches `build/Search.app` with `SEARCH_PROBE` set, which is also a test world.

`select`, `key`, `resize`, and `ext-answer` fail on the installed browser. `--yes` skips an extension's install dialog only on a test run.

On the installed browser, only when they asked you to drive that window: `tabs`, `probe`, and page commands against bench tabs (or `./sweb` / MCP). Leave `ui`, `select`, `key`, `resize`, and every `ext-*` command for a test world unless they named that change on their own browser. `look` and `sidebar` are saved preferences.

## Get a test world listening

One process per world. Quit a process only after its executable path is this repo's `build/Search.app` or a `.build/` binary, or its environment contains `SEARCH_PROBE`. Leave `/Applications/Search.app` alone. `killall`, quitting by the name Search, and `osascript` quit hit the installed app too: same bundle id, same process name.

1. `./bench --test tabs` (or `--world NAME`). A tab list means that world is listening. Do not launch another.
2. If it prints `Search isn't listening`:
   - Nothing running for that world: `defaults write SUITE bench -bool true` (Claude's access at "Your tabs too"; `defaults write SUITE claude.access -int N` for level N, 1–3), then `./fresh.sh again`. For a named world, `SEARCH_PROBE=NAME ./fresh.sh again`.
   - A test process is up but the socket is dead: write the default, terminate that pid, then `./fresh.sh again`. The switch is read at launch.
3. Retry `./bench --test tabs` until it prints. Launch takes a moment.
4. The suite is `com.officecommun.search.test`, or `com.officecommun.search.test.NAME` for a named world.

`./fresh.sh` with no argument deletes that world's folder, settings suite, and WebKit store, then opens it. The suite delete clears the `bench` switch, so a wipe has to be followed by the defaults write, a quit of the process it just opened, and `./fresh.sh again`. Wipe only when they asked for a clean browser.

`./bench --world NAME claude-setup [add|check]` drives Settings' Connect Claude Code in a test world; the world keeps Claude Code settings of its own (`claude-config` in its folder), so it never touches the person's.

If `./bench tabs` (no flag) is not listening, ask them to turn on **Settings › General › Let Claude use Search**. Do not write defaults for the installed app. On the installed browser `tabs` lists only what Claude's level lets it see.

`./fresh.sh` builds `build/Search.app` when that bundle is missing.

## Tabs that are not theirs

`./bench tabs` prints one row per tab. `⚗` is a bench tab. `●` is the tab they are on. A trailing `…` is still loading. A trailing `z` is asleep.

- `open` appends a bench tab and prints its id. Keep that id.
- Pass the id `tabs` printed. Matching is a prefix of the tab's UUID. The first match wins.
- `close ID` refuses anything except a bench tab. `close all` closes every bench tab, including ones another script opened. Close the ids you opened.
- `go`, `click`, `type`, `submit`, `eval`, `text`, `shot`, and `sleep` act on whichever tab id you pass. Pass a `⚗` id unless they named one of their tabs.
- Bench tabs are not selected, not stored in the session, and not written to history. A bench page you have not selected is laid out off-screen at 1280×800. That is the page `shot` captures.
- Close the ids you opened when you finish, including when a later command fails. Turning the socket off closes leftover bench tabs.
- **Concurrency:** `bench.sock` accepts multiple concurrent clients (`listen` backlog 64). Parallel reads and multi-URL fetches across *distinct* tabs work safely up to 12 workers (default 6) via `./sweb multi` or `SearchClient.browse(urls=...)`; serialize mutating actions (`click`, `type`, `fill`, `navigate`, `ui`, `resize`) targeting the *same* tab or window chrome. A command that never answers is cut off at about 25 seconds (`a.batch` 170 s; `wait` uses the seconds you pass plus a few).

## A page (legacy `./bench` syntax)

For page workflows, prefer `./sweb fetch|multi|flow` above (1 process, refs, auto-wait, auto-close). The legacy `./bench` commands remain useful for quick CSS-selector probes and full-PNG captures:

```bash
id=$(./bench --test open https://example.com)
./bench --test wait "$id" 20
./bench --test text "$id"
./bench --test shot "$id" /tmp/search-bench.png
./bench --test close "$id"
```

`open` and `go` take an address, not a search phrase. No spaces. Schemes: `http`, `https`, `file`, `about`, `data`. A host with no scheme becomes `https://`, except `localhost`, `*.localhost`, and LAN addresses, which become `http://`.

`wait` prints JSON. Continue when `loading` is false. `timeout: true` means it was still loading. `failure` is the load error. Give a slow page a larger second argument.

`text` is `document.body.innerText`, cut at 120000 characters. A cut sets `truncated` and prints `[… truncated]` on stderr. If the text is empty, `eval` `document.readyState` and `location.href` before treating the page as blank.

`eval ID JS` takes the script as one quoted argument. The printed value is JSON, or a string when the result is not JSON.

`click`, `type`, and `submit` take one CSS selector, resolved with `document.querySelector`. Quote it. `type` sets the control's value and fires `input` and `change` (a contenteditable gets `textContent` and an input event). `submit` submits the form around the element, or the element when it is a form. The reply is `{"ok": true}` or an error: nothing matched, or no form.

`shot` prints the PNG path. Read that file. It is the web view, not the tab bar or the window. Pass a path under `/tmp`. An optional last argument is the snapshot width in points.

`go ID URL` loads a new address in a bench tab you already have.

## Chrome

`probe` prints the window as JSON: panels (`settings`, `welcome`, `passwords`, `history`, `downloads`, `bookmarks`), whether the address field is open, modal title, `look`, `appearance`, the key window, every window's frame, and traffic-light positions. Use it for chrome. `shot` cannot see chrome.

`tap ID SELECTOR [MODS…]` (test only) is a real mouse click; `opt`, `cmd`, `shift`, `ctrl` hold keys through it. `probe` reports `glance`, the address glanced at over the page, if any.

`ui KEY VALUE` changes chrome and answers `{"ok": true}`. On a test world unless they asked for it on theirs.

| Key | Value |
|---|---|
| `settings` `passwords` `welcome` `history` `downloads` `bookmarks` `hidden` `sidebar` `extensions` | `on` or `off` |
| `look` | `light`, `dark`, or `system` |
| `glance` | `keep` (into a tab) or `off` |

`extensions on` opens the puzzle-button menu. `ext-menu PATH` writes that menu to a PNG. `look` and `sidebar` are remembered.

`resize WIDTH HEIGHT [STEPS]` (test only) drags the window to that size and returns the size and traffic-light positions. `key ID TEXT` (test only) sends real key events to a tab and returns how many the page did not use. `sleep ID` tries to sleep a tab now and reports the reason it stayed awake. A bench tab stays awake.

## Extensions

Needs macOS 15.4 or later. Do this on a test world. Ids here are extension ids from `./bench extensions`, not tab ids.

`ext-add` takes a Chrome Web Store link or id. `ext-folder` takes a folder that contains `manifest.json`. Both return `{"started": true}` before the install finishes. `--yes` is required on a test run or the app waits on a confirm dialog.

```bash
./bench --test ext-add 'https://chromewebstore.google.com/detail/…' --yes
./bench --test extensions
```

Poll `extensions` until `busy` is `""`. Then read `loaded`, `errors`, and `reported` for that id.

`ext-press ID` opens its popup. While that popup is the one open, `ext-popup ID JS` runs JavaScript in it and `ext-shot ID PATH` writes a PNG. `ext-page ID [PATH]` opens one of its own pages in a bench tab, prints that tab id, and `eval` there runs with the extension's APIs. `ext-reload ID` loads it again. A folder extension is copied in fresh. `ext-pin ID [on|off]`, `ext-enable ID on|off`, and `ext-remove ID` change that world. `ext-answer yes|no|ask` (test only) answers later permission questions and lists what was asked.

## Failures

Both `./bench` and `./sweb` exit non-zero (`1` runtime/refused, `2` usage) and print `error: …` on stderr. Trust that string.

- `isn't listening` — the process is down, or the switch is off. See above.
- `Permission denied connecting to Search socket` — you are inside a shell sandbox that blocks `AF_UNIX`; switch to the `search` MCP tools (`browse`/`batch`) or run outside the sandbox.
- `no tab` — the id is stale. Run `tabs`.
- `not a bench tab` — `close` was aimed at their tab.
- `only works on a --test run`, or `only in a test run` — `select`, `key`, `resize`, or `ext-answer` was aimed at the installed browser.
- `no popup open` — `ext-press` that id, then shot or eval the popup.
- `unknown command` — run `./bench help` or `./sweb --help`. The script is ahead of this file.
- `open needs a url` — the string was not an address. See the scheme rules above.
