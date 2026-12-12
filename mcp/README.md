# AI Agents in Search (Gemini, Antigravity & Claude)

Gemini, Antigravity, Claude Code, and terminal agents can drive Search natively over its local Unix domain socket (`bench.sock`) with persistent keepalive connections — opening tabs, reading compact interactive element trees with refs, running semantic multi-step flows with fused diff observations, executing parallel multi-tab reads, and capturing Set-of-Mark screenshots.

Everything in this folder (`search_client.py`, `search_mcp.py`, `search_cli.py`, and repo-root `./sweb`) uses **Python 3.9+ standard library only** — zero external dependencies. For unsandboxed terminals, Search also ships a native Swift **`gweb`** binary (~2.8 ms cold RTT).

## Set it up

In Search, turn on Settings › General › **Let AI agents use Search** and pick how far agents reach (see [Access levels](#access-levels)). It stays as you set it from one launch to the next.

### Gemini / Antigravity / Gemini CLI (recommended 5-tool profile + `gweb`)

Under Settings › General › **Connect Gemini / Antigravity**, Search can install `gweb` (`~/.local/bin/gweb`), link the `gemini-in-search` skill (`skill/gemini-in-search/SKILL.md`), configure Antigravity or Gemini CLI with `--profile gemini`, and run a live round-trip check.

By hand — **Antigravity** (`~/.gemini/config/mcp_config.json` or `~/.gemini/antigravity/mcp_config.json`):

```json
{
  "mcpServers": {
    "search": {
      "command": "python3",
      "args": ["/Applications/Search.app/Contents/Resources/search_mcp.py", "--profile", "gemini"]
    }
  }
}
```

By hand — **Gemini CLI**:

```sh
gemini mcp add --scope user search python3 /Applications/Search.app/Contents/Resources/search_mcp.py -- --profile gemini
```

Or install the native Swift CLI (`~2.8 ms` cold start, zero schema tokens):

```sh
./gweb install   # symlinks ~/.local/bin/gweb
gweb doctor      # verifies socket & access level
```

### Claude Code (full 21-tool profile)

Under Settings › General › **Connect Claude Code**, or by hand:

```sh
claude mcp add --scope user search -- python3 /Applications/Search.app/Contents/Resources/search_mcp.py
```

From a checkout, `mcp/search_mcp.py` works the same way (`--profile gemini` or default `--profile full`, or `SEARCH_MCP_PROFILE=gemini`). To drive a `SEARCH_PROBE` test world instead of your browser, add `-e SEARCH_WORLD=test` (or `-e SEARCH_SOCKET=/path/to/bench.sock`).

## Choosing the fastest interface

| Interface | Best for | Speed / Ergonomics Advantage |
|---|---|---|
| **MCP server (`--profile gemini`)** (`mcp/search_mcp.py --profile gemini`) | Sandboxed Gemini / Antigravity hosts (where shell sandbox blocks `AF_UNIX`) | **5 strictly-typed compound tools (~5.6 KB total)**, `from="gemini"`, keepalive socket pooling, `notifications/cancelled` abort, 24 KB auto-spill |
| **Native Swift CLI (`gweb`)** (`./gweb` / `~/.local/bin/gweb`) | Unsandboxed shell, Gemini CLI, terminal workflows | **~2.8 ms** cold RTT, zero MCP schema overhead, compact Step DSL (`click? match="Accept"`), `pipe` NDJSON mode |
| **MCP server (`--profile full`)** (`mcp/search_mcp.py`) | Claude Code / Claude Desktop backward compatibility | 21 repaired, strictly-typed tools (`from="claude"`), concurrent `ThreadPoolExecutor` dispatch, MCP 2025 `annotations` |
| **Python Fast CLI (`./sweb`)** (`mcp/search_cli.py`) | Zero-build Python CLI with cross-call diff state | `fetch`, `multi`, `flow`, `read --compact --diff`, `capture`/`som`, `resize`, `dialog`, `upload` |
| **Python SDK** (`mcp/search_client.py`) | "Code Mode" scripts with loops, filtering, conditionals, and assertions | 1 LLM turn; keepalive pooling + `TabHandle` context manager; intermediate DOMs stay out of LLM context |

## The MCP tools

### Gemini 5-tool profile (`--profile gemini`)

Designed to eliminate turn ping-pong and schema bloat (5 tools, ~5.6 KB, 100% strictly typed JSON Schema):

| Tool | What it does |
|---|---|
| `web_browse` | **One-shot & parallel read:** `url` or `urls: [...]` (up to 12 concurrent tabs) with `mode: "read" \| "reader" \| "text" \| "js" \| "audit" \| "shot" \| "capture"`, optional `wait`, `selector`, `viewport_only` (default `true`), `coords` (default `false`), `keep_open` (default `false`), `private`, `mobile` |
| `web_run` | **Single-turn multi-step flow:** optional `url` + `steps: [...]` + `auto_close` + smart `observe` (defaults to `"diff"` after mutating flows) + `step_seconds`. Every step supports semantic `match` (`role`, `nth`, `exact`, `wait_ms`), CSS `selector`, `ref`, normalized `norm: [x, y]` (`0..1000`), and `optional: true` (skips missing popups/cookie banners without aborting) |
| `web_inspect` | **Read-only (`readOnlyHint: true`) page inspector:** `mode: "page" \| "diff" \| "find" \| "text" \| "reader" \| "console" \| "network" \| "audit" \| "shot" \| "capture" \| "tabs"`. `capture` returns an atomic Set-of-Mark (`[rN]`) image + compact DOM snapshot; `inline` defaults to `false` (disk pull-model) |
| `web_eval` | **Page-world JS execution:** top-level `await`, optional `url` + `auto_close` for 1-turn extraction, automatic 24 KB spill to `/tmp/gweb-out-*.txt` (`0600`) |
| `web_tab` | **Tab & browser control:** `action: "open" \| "close" \| "show" \| "resize" \| "dialog" \| "upload"` |

### Full 21-tool profile (`--profile full`, default)

| Tool | What it does |
|---|---|
| `browse` | **One-shot & parallel compound tool:** pass `url` (or `urls: [...]` for up to 12 concurrent tabs, default `workers: 6`) with `mode: "read" \| "reader" \| "text" \| "js" \| "audit" \| "shot" \| "capture"`, optional `wait`, `selector`, `mobile`, `private`, `viewportOnly`, `coords`, `max`, `maxChars`, and `keepOpen` (default `false` — auto-closes tabs in `finally`) |
| `batch` | **Expanded multi-step runner:** executes any `a.*` verb (`open`, `close`, `tabs`, `navigate`, `wait`, `read`, `find`, `text`, `js`, `click`, `hover`, `type`, `fill`, `key`, `scroll`, `drag`, `shot`, `capture`, `console`, `network`, `resize`, `show`, `dialog`, `upload`, `sleep`) in a single keepalive `a.batch` call (with legacy fallback). Supports semantic `match`/`role`/`nth`, `norm`, `optional: true`, `observe`, `autoClose`, `stepSeconds`, `output: "compact" \| "last" \| "all" \| "errors"`, `stopOnError`, and `settle: false`. Preserves shot images/paths and returns MCP `isError: true` on step failures |
| `tabs_context` | Lists accessible tabs (only needed when inspecting existing tabs; `browse`, `tabs_create`, and `navigate` work without calling this first) |
| `tabs_create`, `tabs_close`, `tab_show` | Open a tab (`mobile`, `private`, `wait: false`, `seconds`), close it, or bring it to the front |
| `navigate` | Go to a URL, or `back`, `forward`, `reload`, `hard` (as ⇧⌘R), `empty` (clears site cache first); supports `wait: false`, `seconds`, and `observe` |
| `resize_page` | Resize an agent tab (e.g. `390×844` with `mobile: true` for iPhone UA & layout) |
| `read_page` | Interactive (`filter: "interactive"`) or all labeled (`filter: "all"`) elements with stable refs (`r12`, `f1.r4`). Supports `ref` or CSS `selector` scoping, `diff: true` (separate baselines by tab, filter, viewport, coordinates and item limit; scoped reads do not replace the whole page), `viewport_only`, `coords`, and `compact` |
| `find` | Finds elements by text, label, placeholder, role, id, or name |
| `get_page_text` | Article/main text (`mode: "reader"` for cleaned Markdown, or under one `ref`), with optional `max_chars` bound |
| `computer` | Real NSEvent clicks, drags, typing, key chords (`keys`/`key`/`text`), scrolls, hovers, waits, and screenshots. Supports `ref`, `selector`, `match`, `coordinate`, `norm`, `observe`, and `settle: false`. `screenshot` defaults to `scale=0.5`, supports `max_dim`, `annotate` (Set-of-Mark), `save_to_disk`, and `inline: false` |
| `form_input` | Sets a field, `<select>`, checkbox, or radio directly (`ref`, `selector`, or `match`, plus optional `observe`) |
| `upload_file`, `upload_image` | Uploads Mac files (up to 24 MB) or a prior `imageId` screenshot into a file input (`ref`, `selector`, or `match`) |
| `wait_for` | Waits for a CSS `selector`, `text`, `url`, `gone: true`, or `idle: true` (loaded + no active fetch/XHR for 0.5 s) |
| `handle_dialog` | Pre-configures answers for alert/confirm/prompt/login dialogs or lists what was asked |
| `javascript_tool` | Runs JS in the page's own world (supports top-level `await`), bounded by `max_chars` (default 32,768) |
| `read_console_messages` | Console logs, uncaught errors, failed resources, CSP blocks (`onlyErrors`, `pattern`, `limit`, `clear`, `max_chars`) |
| `read_network_requests` | Document, asset, fetch, and XHR timings/statuses (`failed_only` / `onlyFailed`, `pattern`, `limit`, `clear`, `max_chars`) |
| `gif_creator` | Records browser actions as an animated GIF |

### MCP server performance & protocol upgrades

- **Keepalive socket pooling + `req_id` correlation:** `search_client.py` reuses persistent `AF_UNIX` connections (`"keepalive": true`) and retries a dropped connection once only for replay-safe queries. If an action loses its reply, check the page before retrying. A request ID correlates replies but does not deduplicate actions.
- **Shared workers:** Each Python client shares 18 multi-URL workers and up to 36 log workers across calls. Each multi-URL call still defaults to six tabs and accepts up to twelve. Standalone audits pin the tab and overlap slow page, console and network reads after measuring the first call.
- **Browse errors:** A failed navigation sets `ok: false` and MCP `isError: true`. Multi-URL results keep successful pages in input order. A page still loading at the deadline carries a warning and can return partial content.
- **Concurrent dispatch + `notifications/cancelled` socket abort:** `search_mcp.py` executes `tools/call` requests on a bounded `ThreadPoolExecutor(max_workers=8)`, supports JSON-RPC 2.0 batch arrays, aborts in-flight sockets immediately when the MCP host sends `notifications/cancelled`, and drains boundedly (`SHUTDOWN_GRACE_SECONDS`, default 5 s) on stdin EOF instead of hanging.
- **Strict Gemini-compatible schemas & MCP 2025 annotations:** Zero untyped `{}` or bare `{"type": "object"}` properties in either profile, plus `readOnlyHint: true` on inspection tools.
- **Auto-spill pull-model:** Oversized tool/CLI outputs (`>24 KB`) spill atomically to `/tmp/gweb-out-*.txt` (`0600`) with a compact head+tail preview.

## Fast CLI (`./gweb` & `./sweb`)

Use native **`./gweb`** for lowest latency (~2.8 ms cold RTT) or Python **`./sweb`** (zero build step):

```sh
# One-shot open -> wait -> extract -> close
./gweb fetch https://example.com --reader
./sweb fetch http://localhost:3000 --audit --idle --compact --selector 'main'

# Parallel multi-URL fetch (up to 12 concurrent tabs)
./gweb multi https://a.example https://b.example --reader --workers 8
./sweb multi https://a.example https://b.example --text --workers 8

# Single-call multi-step flow with semantic match, optional banner dismiss, and diff observation
./gweb run http://localhost:3000 --close --observe diff \
  -s 'click? match="Accept"' -s 'fill match="Email" "ada@example.com"' -s 'key Enter' -s 'wait text="Dashboard"'
./sweb flow --open https://example.com --auto-close --observe diff --no-settle \
  --steps '[{"do":"click","match":"More information"},{"do":"wait","url":"iana.org"}]'

# Stateful interactive loop with semantic targeting, Set-of-Mark capture, and cross-call diffs
./sweb open http://localhost:3000
./sweb capture /tmp/som.jpg --webp
./sweb act click --match "Sign in" --role button --observe diff
./sweb act fill --match "Search" "WebKit"
./sweb read --diff
./sweb resize 390 844 --mobile
./sweb dialog --accept --text "ok"
./sweb upload --match "Resume" /tmp/cv.pdf
./sweb close
```

- **Global flags (`./sweb`):** `--socket`, `--world`, `--timeout`, `--json`, `--spill-threshold`, `--no-spill`, `--state-file` work before or after any subcommand.
- **Atomic per-world state:** Active `tab_id` and per-tab snapshots persist in `/tmp/sweb-state-<uid>-<world_or_default>.json` (`0600`).
- **Pull-model spill-to-disk:** Non-JSON output exceeding `--spill-threshold` (default 24,000 chars) writes to `/tmp/gweb-out-*.txt` (`0600`) and prints path + char/line counts + head/tail preview.
- **Exit codes:** `0` success, `1` refused/runtime error (stderr), `2` usage error.

## Python SDK (`mcp/search_client.py` — Code Mode)

Import `SearchClient` directly for 1-turn scripted automation with loops, filtering, and guaranteed cleanup:

```python
from mcp.search_client import SearchClient

client = SearchClient()  # or SearchClient(world="test")

# Guaranteed tab cleanup via context manager
with client.tab("http://localhost:3000") as tab:
    tab.wait_for(idle=True)
    snap = tab.read(viewport_only=True)
    errors = tab.console(only_errors=True)
    assert errors["count"] == 0, errors["text"]

# Parallel multi-URL extraction (up to 12 concurrent tabs, default 6)
batch = client.browse(
    urls=["https://example.com", "https://example.org"],
    mode="audit",
    private=True,
    workers=4,
)
```

## Testing & benchmarking

The headless test and benchmark suite uses Python's `unittest` and an in-process mock `AF_UNIX` server (`mcp/tests/mock_server.py`) — no `Search.app` GUI required:

```sh
# Run all headless unit, mock-MCP, mock-CLI, and MCP conformance / schema-budget tests
python3 -m unittest discover -s mcp/tests -p 'test_*.py' -v

# Run latency & concurrency benchmarks (mock mode, CI-safe)
python3 mcp/tests/bench_latency.py

# Run live E2E access-level suite against a built Search.app bundle
python3 mcp/tests/access.py build/Search.app
```

*(Note: Under macOS shell sandboxes that block `AF_UNIX` `connect()`, run the socket-based test and benchmark commands outside the sandbox.)*

## Building web pages with it

- **From the first line.** Claude's own tabs and any page served from this Mac (`localhost`, `127.x`, `*.local`, `*.test`) have their console, errors, and requests recorded from the start of the page. Other pages are recorded from the first time Claude asks.
- **Nothing blocks.** An alert, confirm, prompt, login, or file chooser in a tab of Claude's is answered on the spot and reported with the next result. A pop-up the page opens becomes a tab of Claude's too.
- **Any size.** `resize_page` 390×844 with `mobile: true` (or `tabs_create` / `browse` / `./sweb fetch --mobile`) loads the site with an iPhone viewport and user agent.
- **As a visitor.** `private: true` (`./sweb fetch --private` / `./sweb open --private`) opens a tab in an ephemeral empty cookie jar with no extensions, leaving your sign-ins untouched.
- **Fresh after a change.** `navigate` with `hard` checks every file with the server and drops service-worker caches; `empty` clears the site's cache first.

## Access levels

One setting, **Let Claude use Search**, decides how far Claude reaches. Each level allows everything the one before it does, and more.

| Level | Claude's own tabs | Your tabs | Clipboard |
|---|---|---|---|
| **Off** | — the socket is closed, for `./bench` and `./sweb` too | — | — |
| **Its own tabs** (lowest risk) | Signed in to nothing of yours: a cookie store of Claude's own, kept between launches, with no extensions in it. *Forget Claude's sign-ins* empties it | Not seen, not even their addresses | No |
| **Signed in as you** | Share your cookies and sign-ins: what you are signed in to, Claude is too | Not seen | No |
| **Your tabs too** (highest risk) | As above | The one in front and the others — read, click, type, bring forward | ⌘C, ⌘X, ⌘V |

Changing the level closes Claude's tabs that don't fit the new one. A private tab of Claude's is signed in to nothing at every level, and stays.

The level is kept in Search's settings and, beside it, as a mark in the keychain that only Search itself can write. A level the settings file says without that mark isn't taken on its word: Search starts at the level the mark allows and asks at the bottom of the window, *Allow* or *Don't allow*.

## Safety

- Claude reaches only web pages — never a private tab of yours, an extension's page (such as a password manager's vault), or a `file:` address, at any level.
- Below *Your tabs too*, your tabs are off-limits through both MCP and the socket itself.
- Keys Claude presses never reach Search itself (`⌘W` can't close your tab, `⌘Q` can't quit).
- `<select>` elements are set via `form_input`, never clicked open; right-clicks are sent as page events.
- `javascript_tool` runs in the page's own world only, never in Search's.
- Any program running as you can use `bench.sock` while "Let Claude use Search" is on. Keep it off when not in use.
- A request that runs out of time or disconnects cancels remaining batch steps on the server.

## Native Swift optimizations (implemented in `Bench.swift` & `Agent.swift`)

The native macOS server in `Sources/Search/Bench.swift` and `Sources/Search/Agent.swift` pairs with the Python layer for minimal end-to-end latency:

1. **Higher socket concurrency & zero small-buffer stalls (`Bench.swift`):** `listen(fd, 64)` with burst non-blocking `accept()` draining up to 64 queued peers per wakeup, plus 256 KB `SO_SNDBUF`/`SO_RCVBUF` (eliminating macOS's default 8 KB `AF_UNIX` `EAGAIN`/`usleep` stalls on replies >8 KB).
2. **Event-driven `Bench.wait()` & `settle()` fix (`Bench.swift`):** Replaced 25 ms `tab.loading` polling with Combine `$loading` + `Ticket.onCancel` teardown, and fixed `settle()` to recognize `Agent.idle`'s `{idle: Bool}` dictionary reply (cutting static-page settle from ~250 ms to ~25 ms, saving ~225 ms per navigation).
3. **Cached `window.__claude` JS helper, iframe pruning, & `engage()` dedup (`Agent.swift`):** Bootstraps and caches the ~14 KB `Agent.page` script once per frame on `window.__claude` in `Web.world`; skips cross-origin `_frames:` IPC (`farFrames`) when the main frame reports no iframes; skips redundant `didChangeOcclusionStateNotification` posts when a tab is already engaged.
4. **Native `a.batch` tab-ID carry-over & `settle: false` (`Agent.swift`):** Propagates `a.open`'s newly created tab ID across subsequent `a.batch` steps (clearing on `a.close`) and supports optional `settle: false` on `a.click`/`a.type`/`a.key`/`a.drag` to skip the 120 ms `settled()` pause.
5. **Event-driven `a.wait`, non-spinning `a.navigate`, & `a.read` `selector` (`Agent.swift`):** Uses a `MutationObserver` for `a.wait` (`selector`/`text`) instead of 100 ms JS polling; adds `wait: false` and eliminates 1.5–5.0 s spin traps on hash/no-op navigations in `a.navigate`; adds CSS `selector` scoping to `a.read` alongside `ref`.
6. **Off-`@MainActor` media encoding (`Agent.swift`):** Captures snapshots on `@MainActor` and offloads resize, JPEG/GIF encoding, and base64 conversion onto `Task.detached`.
