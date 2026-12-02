---
name: gemini-in-search
description: >
  Drive the Search macOS browser fast from Gemini, Antigravity, or Gemini CLI
  using the 5-tool `search` MCP (`--profile gemini`) or native Swift `gweb`
  CLI (~2.8ms RTT). Use whenever asked to browse, read pages, fill forms,
  verify localhost apps, scrape URLs, or visually inspect web UIs in Search.
metadata:
  short-description: Fast browser automation in Search (MCP + gweb)
---

# Gemini in Search — Fast Browser Playbook

Search runs a warm local `AF_UNIX` daemon (`bench.sock`) with persistent keepalive connections. Pick the fastest path for your environment, then execute in **1–2 turns**.

## Fast Path Decision Table

| Runtime / Task | Best Path | Why |
|---|---|---|
| **Antigravity / sandboxed shell** (`AF_UNIX` blocked) | **`search` MCP (`--profile gemini`)**: `web_browse`, `web_run`, `web_inspect`, `web_eval`, `web_tab` | Zero sandbox prompts, ~5.6 KB schema, keepalive pooled |
| **Unsandboxed shell / Gemini CLI** | **`gweb`** native Swift CLI (`fetch`, `multi`, `run`, `cap --som`) | **~2.8 ms** cold RTT, zero schema tokens, compact Step DSL |
| **Multi-URL scraping / DOM loops** | `web_browse(urls=[...])`, `web_eval`, or `gweb multi` | Parallel tabs (up to 12) + single-turn JS extraction |

## Hard Turn Budget Rules

1. **Read in 1 turn:** Use `web_browse(url, mode="reader"|"read"|"audit")` or `gweb fetch URL --reader`. For multiple URLs, pass `urls=[...]` / `gweb multi`.
2. **Act in 1–2 turns:** Bundle multi-step flows into ONE `web_run` / `gweb run` call with semantic `match`, `optional: true` (for cookie banners), and `observe: "diff"` (default). Set `auto_close: true` for one-shot flows.
3. **Visual grounding in 1 turn:** Use `web_inspect(mode="capture")` / `gweb cap --som` (atomic Set-of-Mark `[rN]` image + compact DOM). Act with `[rN]`, `match`, or normalized `norm: [x, y]` (`0..1000`).
4. **Oversized outputs auto-spill:** Results `>24 KB` spill to `/tmp/gweb-out-*.txt` (`0600`) with head/tail preview — read slices from disk instead of re-fetching.

## Copy-Paste Recipes

**MCP (`--profile gemini`) — 1-turn read, form flow, or audit:**
```json
web_browse({"url": "https://example.com", "mode": "reader"})
web_run({
  "url": "http://localhost:3000", "auto_close": true, "observe": "diff",
  "steps": [
    {"do": "click", "match": "Accept", "optional": true},
    {"do": "fill", "match": "Email", "value": "ada@example.com"},
    {"do": "click", "match": "Sign in", "role": "button"},
    {"do": "wait", "text": "Dashboard"}
  ]
})
web_inspect({"mode": "capture", "inline": false})
```

**Native Swift CLI (`gweb`) — unsandboxed terminal:**
```bash
gweb fetch https://example.com --reader
gweb multi https://a.com https://b.com --reader --workers 6
gweb run http://localhost:3000 --close --observe diff \
  -s 'click? match="Accept"' -s 'fill match="Search" "WebKit"' -s 'key Enter' -s 'wait text="Results"'
gweb cap --som --webp && gweb do click norm=500,320 --observe diff
```

## Hard NEVER List

- **NEVER** ping-pong `read` → `click` → `read` → `fill` → `read` across separate turns; fuse with `web_run` + `observe:"diff"`.
- **NEVER** pass `inline: true` screenshots by default; keep pull-model disk paths (`inline: false`, `max_dim: 1280`) unless visual inspection is needed.
- **NEVER** guess `rN` refs on a fresh page when semantic `match` + `role` works in 1 shot.
- **NEVER** leak bench tabs; pass `auto_close: true` / `--close`, or close opened tabs via `web_tab(action="close")`.
- **NEVER** poll in a loop; use `wait` (`selector`, `text`, `url`, `gone`, `idle`) inside `web_run`.
- **NEVER** retry `gweb` after an `EPERM` sandbox error; switch straight to the `search` MCP tools.
