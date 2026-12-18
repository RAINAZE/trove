# Contributing to Trove

**English** · [简体中文](CONTRIBUTING.zh-CN.md)

Thank you for contributing to Trove. Whether you are fixing a subtle edge case, adding a web clipper site adapter, or tuning 500k-scale Metal canvas performance, pull requests are welcome.

---

## Active Directories

| Path | Scope |
| --- | --- |
| `native/TroveMac/` | Native macOS client in Swift and Metal (`arm64` macOS 15+ & `x86_64` macOS 13+), pure Command Line Tools compatible |
| `trove-rs/` | 11-crate Rust engine, bundled `trove` CLI, `trove-server` HTTP API, `trove-mcp`, and `trove-ffi` C-ABI |
| `extension/` | Chromium Manifest V3 web clipper v5 in plain ES and CSS with zero build step (21 site adapters) |
| `integrations/raycast/` | Official 3-command Raycast extension backed by bundled `trove` CLI & `trove://` |
| `tools/` | Build, dual-arch packaging, SSoT checks, and targeted tests |
| `src/` | Legacy Python / Web / Electron prototype — **frozen**, security and regression fixes only |

---

## Prerequisites

- macOS 15 or later on Apple Silicon (`arm64`), or macOS 13 or later on Intel (`x86_64`)
- Xcode Command Line Tools via `xcode-select --install`, no full Xcode required
- Rust stable toolchain (plus `rustup target add x86_64-apple-darwin` when cross-compiling Legacy Intel on Apple Silicon)
- Python 3.10 or later, standard library only
- Node.js 20 or later for extension syntax checks

---

## Building and Verification

Choose checks that cover your changes.

```bash
python3 -X utf8 tools/sync_version.py --check
python3 -X utf8 tools/build_l10n.py --check
node --test tools/extension.test.mjs tools/raycast.test.mjs
cargo test --locked --manifest-path trove-rs/Cargo.toml --workspace
./tools/build_native_mac_app.sh --dev-app --dev-ffi
./tools/build_native_mac_app.sh --legacy-intel
```

> On machines without full Xcode, do not run `swift build`. Use `./tools/build_native_mac_app.sh` instead.

---

## Non-Negotiable Principles

Read [AGENTS.md](AGENTS.md) before making architectural changes. Every review checks five invariants:

1. **Zero third-party Swift dependencies.** `TroveNative.app` links only Apple system frameworks, system `/usr/lib/*`, and `libtrove_ffi.dylib`, with zero Python runtime dependency.
2. **Pure Command Line Tools compatibility.** Do not use `@Observable` macros in Swift; use `ObservableObject`, `@Published`, or `@ViewState` instead. Keep `en.lproj` and `zh-Hans.lproj` strings 1:1 aligned and avoid `.xcstrings`.
3. **Strict test isolation.** Keep all verification and stress probes inside `native/TroveMac/Verify/`. Production builds must contain zero verification symbols.
4. **C-ABI single source of truth.** Maintain C declarations in `trove-rs/crates/trove-ffi/include/`. The build script syncs `CTroveFFI` automatically.
5. **User data safety.**
   - Switch to read-only protection whenever cloud sync conflicts are detected, and never overwrite silently.
   - Delete In-Place files on disk only through `FileManager.default.trashItem`. Fail closed if Trash is unavailable; never fall back to `removeItem` or `unlink`.
   - Store all caches, indexes, locks, and models in external `STATE_DIR`, leaving In-Place folders and `.library` packages free of private files.

---

## Pull Request Workflow

1. Fork the repository and branch from `main`.
2. Keep each pull request focused on a single topic. Update bilingual `Resources/Strings/*.json` entries and docs whenever user-facing behavior changes.
3. Include the results of the relevant checks.
4. Fill in the PR template with context and verification results.
