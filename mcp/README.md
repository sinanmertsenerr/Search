# Claude in Search

Claude Code, Antigravity, and terminal agents can drive Search natively over its local Unix domain socket (`bench.sock`) — opening tabs, reading compact interactive element trees with refs, executing multi-step flows, running parallel multi-tab reads, and capturing scaled screenshots.

Everything in this folder (`search_client.py`, `search_mcp.py`, `search_cli.py`, and repo-root `./sweb`) uses **Python 3.9+ standard library only** — zero external dependencies.

## Set it up

In Search, turn on Settings › General › **Let Claude use Search** and pick how far it reaches (see [Access levels](#access-levels)). It stays as you set it from one launch to the next.

Under it, **Connect Claude Code** walks through the rest and checks each step as you go:

1. **Claude Code** — found on this Mac, or *Copy install command* for Claude Code's own installer (`curl -fsSL https://claude.ai/install.sh | bash`).
2. **Python 3** — the server and CLI need only the standard library. A Mac without Apple's command line tools gets *Install…*, Apple's own installer.
3. **Search in Claude Code** — *Add to Claude Code* runs `claude mcp add` for you, with the copy of the server inside the app (`Search.app/Contents/Resources/search_mcp.py`), for every project. One that points at another copy, or at a file that's gone (the app moved, say), gets *Update*. A server of someone else's under the name `search` is never replaced.
4. **Connection** — *Check connection* asks Claude Code to start the server, then goes through it to Search and back.

By hand, the same as the button does:

```sh
claude mcp add --scope user search -- python3 /Applications/Search.app/Contents/Resources/search_mcp.py
```

From a checkout, `mcp/search_mcp.py` works the same way. To drive a `SEARCH_PROBE` test world instead of your browser, add `-e SEARCH_WORLD=test` (or `-e SEARCH_SOCKET=/path/to/bench.sock`).

## Choosing the fastest interface

All three interfaces share `mcp/search_client.py` and speak Search's `a.*` protocol directly over `bench.sock` (~0.01 ms connect, <4 ms `read_page`):

| Interface | Best for | Speed / Ergonomics Advantage |
|---|---|---|
| **MCP server** (`mcp/search_mcp.py`) | Sandboxed agents (Antigravity default shell sandbox blocks `AF_UNIX`), Claude Desktop, or hosts without shell access | Zero approval prompts in sandboxed hosts; concurrent `ThreadPoolExecutor` dispatch, 1-call `browse`, expanded `batch`, MCP 2025 `annotations` (`readOnlyHint`), slim schemas (<12 KB) |
| **Fast CLI** (`./sweb` → `mcp/search_cli.py`) | Coding agents with shell access (Claude Code Bash, unsandboxed terminals) | Zero MCP schema-discovery turns; 1-shot `fetch`, parallel `multi`, declarative `flow`, cross-call `read --diff`, pull-model spill-to-disk |
| **Python SDK** (`mcp/search_client.py`) | "Code Mode" workflows with loops, filtering, conditionals, and assertions | 1 LLM turn for arbitrarily complex logic; intermediate DOMs never enter LLM context |

## The MCP tools

| Tool | What it does |
|---|---|
| `browse` | **One-shot & parallel compound tool:** pass `url` (or `urls: [...]` for up to 12 concurrent tabs, default `workers: 6`) with `mode: "read" \| "text" \| "js" \| "audit"` (`audit` runs `read` + console errors + failed network requests concurrently), optional `wait`, `selector` scoping, `mobile`, `private`, `viewportOnly`, `max`, `maxChars`, and `keepOpen` (default `false` — auto-closes tabs in `finally`) |
| `batch` | **Expanded multi-step runner:** executes any `a.*` verb (`open`, `close`, `tabs`, `navigate`, `wait`, `read`, `find`, `text`, `js`, `click`, `hover`, `type`, `fill`, `key`, `scroll`, `drag`, `shot`, `console`, `network`, `resize`, `show`, `dialog`, `upload`) plus local `sleep` in one call. Normalizes parameter aliases (`coordinate`, `modifiers`, `to_ref`, `scroll_direction`/`scroll_amount`, `key.text`), auto-carries `open` tab IDs into later steps, guarantees `close` cleanup on error, and supports `output: "compact" \| "last" \| "all" \| "errors"`, `stopOnError`, and `settle: false` (skips 120 ms post-action settle delay on `click`/`type`/`key`/`drag` steps) |
| `tabs_context` | Lists accessible tabs (only needed when inspecting existing tabs; `browse`, `tabs_create`, and `navigate` work without calling this first) |
| `tabs_create`, `tabs_close`, `tab_show` | Open a tab of Claude's (`mobile`, `private`, `wait: false`, `seconds`), close it, or bring it to the front |
| `navigate` | Go to a URL, or `back`, `forward`, `reload`, `hard` (as ⇧⌘R), `empty` (clears site cache first); supports `wait: false` and `seconds` timeout |
| `resize_page` | Resize a tab of Claude's (e.g. `390×844` with `mobile: true` for iPhone UA & layout) |
| `read_page` | Interactive (`filter: "interactive"`) or all labeled (`filter: "all"`) elements with stable refs (`r12`, `f1.r4`) and `@x,y` CSS coordinates. Supports `ref` or CSS `selector` scoping, `diff: true` (delta vs last unscoped snapshot, auto-invalidated on navigation), and `viewport_only: true` (drops `(offscreen)` elements) |
| `find` | Finds elements by text, label, placeholder, role, id, or name |
| `get_page_text` | Article/main text (or under one `ref`), with optional `max_chars` bound |
| `computer` | Real NSEvent clicks, drags, typing, key chords, scrolls, hovers, waits, and screenshots. Supports `settle: false` on `click`/`type`/`key`/`drag` to skip the 120 ms post-action settle pause. `screenshot` supports `scale`, `quality`, `save_to_disk`, and `inline: false` (disk pull-model returning path + `imageId` without inline base64) |
| `form_input` | Sets a field, `<select>`, checkbox, or radio directly (skips click/key settle pause) |
| `upload_file`, `upload_image` | Uploads Mac files (up to 24 MB) or a prior `imageId` screenshot into a file input or drop zone |
| `wait_for` | Waits for a CSS `selector`, `text`, or `idle: true` (loaded + no active fetch/XHR for 0.5 s) |
| `handle_dialog` | Pre-configures answers for alert/confirm/prompt/login dialogs or lists what was asked |
| `javascript_tool` | Runs JS in the page's own world (supports top-level `await`), bounded by `max_chars` (default 32,768) |
| `read_console_messages` | Console logs, uncaught errors, failed resources, CSP blocks (`onlyErrors`, `pattern`, `limit`, `clear`) |
| `read_network_requests` | Document, asset, fetch, and XHR timings/statuses (`failed_only` / `onlyFailed`, `pattern`, `limit`, `clear`) |
| `gif_creator` | Records browser actions as an animated GIF |

### MCP server performance & protocol upgrades

- **Concurrent dispatch + JSON-RPC 2.0 batching:** `search_mcp.py` executes `tools/call` requests on a bounded `ThreadPoolExecutor(max_workers=8)` with thread-safe stdout locking and supports JSON-RPC 2.0 batch arrays, so parallel LLM tool calls execute concurrently against `bench.sock` instead of serially.
- **MCP 2025 tool annotations:** Read-only tools declare `annotations: {"readOnlyHint": true, "idempotentHint": true}` so trusted MCP hosts can auto-approve inspection calls without interactive confirmation latency.
- **Slim schemas & newline framing:** Tool definitions are deduplicated to stay under 12 KB wire size, and socket reads break immediately on `\n` without waiting for peer EOF.

## Fast CLI (`./sweb`)

`./sweb` (wrapper around `mcp/search_cli.py`) speaks the `a.*` protocol directly from any directory with zero MCP schema-loading overhead:

```sh
# One-shot open -> wait -> extract -> close (supports --selector scoping)
./sweb fetch https://example.com --text
./sweb fetch http://localhost:3000 --audit --idle --viewport --selector 'main'
./sweb fetch https://example.com --js 'document.title' --json

# Parallel multi-URL fetch (positional args, --urls-file, or stdin; --workers up to 12)
./sweb multi https://a.example https://b.example https://c.example --text --workers 8
printf 'https://a.example\nhttps://b.example\n' | ./sweb multi --read

# Declarative multi-step flow in 1 shell call (--no-settle skips 120ms pauses)
./sweb flow --open https://example.com --close --no-settle --output last \
  --steps '[{"do":"find","query":"More information"},{"do":"click","ref":"r1"},{"do":"read","viewport_only":true}]'

# Stateful interactive loop with cross-call snapshot diffs
./sweb open http://localhost:3000
./sweb read --viewport                 # or --selector 'main' / --ref r1
./sweb act fill r2 "query"
./sweb act key Enter --no-settle
./sweb act navigate https://example.org --no-wait
./sweb read --diff                     # prints only +added / -removed lines
./sweb shot /tmp/check.jpg --scale 0.5 --quality 0.75
./sweb console --errors
./sweb network --failed
./sweb close
```

- **Global flags** (`--socket`, `--world`, `--timeout`, `--json`, `--spill-threshold`, `--no-spill`, `--state-file`) work before or after any subcommand.
- **Atomic per-world state:** Active `tab_id` and per-tab `(url, lines)` snapshots persist in `/tmp/sweb-state-<uid>-<world_or_default>.json` (`0600`), enabling cross-call `read --diff` without re-querying `tabs`.
- **Pull-model spill-to-disk:** Non-JSON output exceeding `--spill-threshold` (default 24,000 chars) automatically writes to `/tmp/sweb-out-<pid>-<ts>.txt` (`0600`) and prints the file path + char/line counts + head/tail preview.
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
