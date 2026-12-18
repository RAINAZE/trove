# Trove for Raycast

Official lightweight Raycast extension for **Trove** (macOS 15+ Apple Silicon native visual asset manager).

Built with `@raycast/api` and Node.js built-ins only (zero heavy third-party runtime dependencies). Connects directly to the bundled thin `trove --privacy-safe --json` CLI (< 5 ms), the local `127.0.0.1` Trove loopback endpoint, and Canonical URI (`trove://a/<lib>/<id>?sha256=...`) deep links.

## Commands

| Command | Description |
| --- | --- |
| **Search Assets** (`search-assets`) | Instant visual grid / list search via keyword, DSL v3 (`tag:`, `ext:`, `star>=4`, `vlm:`, `c2pa:`, `aesthetic>=`), or local Apple Neural Engine (ANE) semantic search via `trove --privacy-safe --json`. Shows local thumbnails with one-click Reveal in Trove (`trove://a/<lib>/<id>?sha256=...`), Copy File, Reveal in Finder, Copy Canonical URI (`⌘⇧L`), Copy Markdown Transclusion (`⌥⇧⌘L`), and Copy Path. |
| **Collect URL or Text** (`collect-url`) | Auto-reads clipboard on open: collects remote `http(s)://` media URLs, saves lightweight web bookmarks (with offline catalog fallback via `trove --privacy-safe collect --bookmark`), or saves text clips via `POST /api/collect/asset`. Raycast confirms a text save only when Trove returns an asset ID. A `trove://clip` fallback reports dispatch only. Supports choosing a target folder from live non-vault folders. |
| **Quick Capture & Actions** (`quick-capture`) | One-keystroke launcher for Trove screenshot capture (`selection` / `window` / `screen`), clipboard paste (`trove://capture?mode=clipboard`), quick clipboard URL collect, instant GUI keyword/semantic search (`trove://search`), library scopes, and Settings / MCP configuration. |

## Local Security & Private Vault Isolation

- **Loopback-only (`127.0.0.1`)**: Reads `~/Library/Application Support/Trove/ingest-runtime.json` (or `TROVE_STATE_DIR`), enforces a strict `127.0.0.1` / `localhost` / `::1` host allowlist, sends explicit `Host` + `X-Trove-Token` headers with zero remote telemetry, and validates all collected URLs to `http://` or `https://`.
- **Engine-Enforced Fail-Closed Privacy (`--privacy-safe`, Zero `sqlite3` Bypass)**:
  - All CLI searches and offline bookmark writes pass `--privacy-safe` and `TROVE_PRIVACY_SAFE=1` directly to the Rust `trove` engine, which enforces Private Vault, descendant folder, and `NO_MCP` isolation as the Single Source of Truth.
  - Zero direct `/usr/bin/sqlite3` catalog reads in Raycast.
- **Zero Shell Injection**: Every CLI invocation and deep-link launch uses `execFile` with explicit argument arrays (never shell string interpolation).

## Development & Installation

1. Install Trove (which bundles `trove` CLI at `/Applications/Trove.app/Contents/MacOS/trove`, or symlinked to `~/.local/bin/trove` / `/opt/homebrew/bin/trove`).
2. Import this folder in Raycast via **Import Extension**, or run locally:

```bash
cd integrations/raycast
npm install
npm run dev
```

## Extension Preferences

- **Trove CLI Path**: Optional manual override; auto-discovers `/Applications/Trove.app/Contents/MacOS/trove`, `~/Applications/Trove.app/Contents/MacOS/trove`, `~/.local/bin/trove`, `/opt/homebrew/bin/trove`, `/usr/local/bin/trove`, and `PATH`.
- **Library Path**: Optional override for `--lib <PATH>`; defaults to Trove's active / recent library auto-discovery.
- **State Directory**: Optional override for `TROVE_STATE_DIR` (default `~/Library/Application Support/Trove`).
- **Search Layout**: Choose between **Visual Thumbnail Grid** (default) and **Compact List**.
