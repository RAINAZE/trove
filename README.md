<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/icons/icon-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/icons/icon.png" />
  <img src="assets/icons/icon.png" alt="Trove App Icon" width="96" height="96" />
</picture>

# Trove

**Organize, review and deliver your work from one Mac library.**

Trove is a native macOS app built with Swift, Metal and Rust. Keep originals in existing folders or manage them in the [open `.trovelib` format](docs/specs/trovelib-format-v1.md).

**English** · [简体中文](README.zh-CN.md)

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square&color=10B981)](https://github.com/RAINAZE/trove/releases/latest)
[![macOS 15+ Apple Silicon](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-arm64.dmg)
[![macOS 13+ Intel x86_64](https://img.shields.io/badge/macOS-13%2B%20Intel%20x86__64-374151?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-x86_64.dmg)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](LICENSE)

[**Download Apple Silicon (v1.0.0)**](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-arm64.dmg) · [**Download Intel x86_64 (v1.0.0)**](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-x86_64.dmg) · [Release Notes](https://github.com/RAINAZE/trove/releases/tag/v1.0.0) · [60 fps Showcase Reel](https://github.com/RAINAZE/trove/releases/download/v0.9.0/Trove-0.9.0-Showcase-60fps.mp4)

<br />

<img src="docs/media/hero-showcase.jpg" alt="Trove Cinema Video Lightbox on macOS" width="100%" />

</div>

---

## In Motion

Live Metal and GLSL shaders, cinema video with MKV/WebM hardware decode, and 5-map PBR material inspection. All running natively on Apple Silicon and Intel Macs.

<div align="center">
  <img src="docs/media/demo-live.gif" alt="Trove live motion showcase: Metal shaders, GLSL shaders, cinema video, and 3D PBR material sphere" width="100%" />
</div>

---

## A Closer Look

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-shader.jpg" alt="Live Metal and GLSL Shader Sandbox" width="100%" />
      <br />
      <strong>Live Metal &amp; GLSL Shaders.</strong> Run <code>.metal</code> and <code>.glsl</code> shaders directly inside the lightbox at 60 fps with exposure and source controls.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-lut.jpg" alt="3D LUT GPU Filter Wall" width="100%" />
      <br />
      <strong>3D LUT GPU Filter Wall &amp; Dual Compare.</strong> Preview <code>.cube</code> grades live on GPU, compare two LUTs side by side, and link grades back to reference shots.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-3d-pbr.jpg" alt="3D PBR Material Sphere Inspector" width="100%" />
      <br />
      <strong>3D, PBR &amp; HDRI Stage.</strong> Inspect rigged GLB meshes with skeletal skinning and morph targets, 5-map PBR sets, and HDRI lighting without launching a separate 3D suite.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-design-tokens.jpg" alt="Design Tokens, OKLCH Palettes, and WCAG Contrast Matrix" width="100%" />
      <br />
      <strong>Design Tokens &amp; OKLCH Palettes.</strong> Inspect swatches, copy CSS or SwiftUI code in one click, check WCAG contrast, or pin a floating reference board with <code>⌥⌘P</code>.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-inplace.jpg" alt="Zero-Pollution In-Place RAW + JPG Library" width="100%" />
      <br />
      <strong>Zero-Pollution In-Place Folders.</strong> Index local directories as they are with automatic RAW + JPG pairing, zero hidden dotfiles, and Trash-only deletion.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-video.jpg" alt="Cinema Video Mode and NFO Metadata" width="100%" />
      <br />
      <strong>Cinema Video &amp; HDR Stage.</strong> Scrub filmstrip walls, decode <code>.mkv</code> and <code>.webm</code> via VideoToolbox, inspect 16-bit HDR tiled pyramids, pin spatial video hotspots, and export FCPXML or EDL.
    </td>
  </tr>
</table>

---

## Working with Trove 1.0

### From a contact sheet to a delivery

- **Organize a batch.** Pin a group in the inbox while you rate and file it. Switch to Review without losing your selection or scroll position.
- **Make independent picks.** The same frame can be a pick for one brief and a reject for another. Apply the decisions to the library when you choose.
- **Collect feedback offline.** Export a proofing page and import the returned feedback as a separate review. Deliver only changed or failed items while keeping the original numbers.

### Find the right frame and keep your originals

- Check suggested face matches in People and combine keyword and semantic search. Resume interrupted indexing and keep the existing index available during a rebuild.
- In-place folders use display names and hide items in the index by default. Managed libraries use SQLite schema v4 and back up older catalogs outside the library before upgrading. You can also connect Apple Photos or an Eagle library.
- The Metal canvas supports Display P3 and HDR. Compare LUTs, fonts, audio or 3D models side by side. Scrolling and toggling the inspector can still drop frames in large libraries. See the [benchmark results](docs/benchmark.md).

### Connect your tools

Use the bundled `trove` CLI, [Raycast](integrations/raycast/) and the [Chromium clipper v5](extension/README.md). MCP 3.0 supports `propose_only` so you can inspect proposed changes before they run. See the [reference](docs/reference.md).

---

## Install

### Platform & System Support

| Platform | macOS Requirement | Release Package | Update Channel | Metal L0 & GPU Path | Local AI & Speech |
| --- | --- | --- | --- | --- | --- |
| **Apple Silicon (`arm64`)** | macOS 15.0+ (Sequoia and later) | [`Trove-1.0.0-arm64.dmg`](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-arm64.dmg) | `appcast.json` | ASTC 8×8 L0 (`TL04`), unified `.shared` textures, Tier-2 bindless canvas | CoreML ANE, Apple on-device Speech, Ollama / LM Studio / `mlx-vlm` |
| **Intel (`x86_64`, 2017–2020 Macs)** | macOS 13.0+ (Ventura and later) | [`Trove-1.0.0-x86_64.dmg`](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-x86_64.dmg) | `appcast-x86_64.json` | Pure-Swift BC7 Mode 6 L0 (`TLB4`), `.managed` GPU sync, Tier-1 instanced wall | CoreML `.all` (AMD dGPU / CPU), Ollama / LM Studio *(Apple Speech & `mlx-vlm` require Apple Silicon)* |

### Download DMG

1. Download the DMG for your Mac from [Releases (`v1.0.0`)](https://github.com/RAINAZE/trove/releases/tag/v1.0.0): `Trove-1.0.0-arm64.dmg` (Apple Silicon, macOS 15+) or `Trove-1.0.0-x86_64.dmg` (Intel x86_64, macOS 13+).
2. Open the DMG and drag `Trove.app` into **Applications**.
3. Community builds use ad-hoc signing and have no Apple notarization. Check the SHA-256 digest on the release page before opening the app.

### Homebrew Cask

The release Cask (`tools/trove.rb`, also attached to each GitHub Release) automatically selects the right build via `on_arm` / `on_intel` and links the bundled `trove` CLI into your `PATH`:

```bash
curl -fsSLO https://github.com/RAINAZE/trove/releases/download/v1.0.0/trove.rb
brew install --cask ./trove.rb
```

### Build from Source

Install Xcode Command Line Tools, Rust and Python 3.10 or later.

```bash
git clone https://github.com/RAINAZE/trove.git
cd trove

# Apple Silicon (macOS 15+, outputs dist/TroveNative.app)
./tools/build_native_mac_app.sh
open dist/TroveNative.app

# Legacy Intel x86_64 (macOS 13+, outputs dist/x86_64/TroveNative.app)
rustup target add x86_64-apple-darwin
./tools/build_native_mac_app.sh --legacy-intel
open dist/x86_64/TroveNative.app
```

---

## Common Commands

| Task | Command |
| --- | --- |
| Build Apple Silicon app (`arm64`, macOS 15+) | `./tools/build_native_mac_app.sh` |
| Build Legacy Intel app (`x86_64`, macOS 13+) | `./tools/build_native_mac_app.sh --legacy-intel` |
| Check versions and translations | `python3 tools/sync_version.py --check` / `python3 tools/build_l10n.py --check` |
| Test the Rust workspace | `cargo test --locked --manifest-path trove-rs/Cargo.toml --workspace` |
| Test the clipper and Raycast | `node --test tools/extension.test.mjs tools/raycast.test.mjs` |
| Build `trove` CLI & servers | `(cd trove-rs && cargo build --release --workspace)` |
| Package community DMG (`arm64` / `x86_64`) | `./tools/release_mac_dmg.sh --adhoc --release-base-url https://github.com/RAINAZE/trove/releases` |

---

## Repository Layout

| Path | Description |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS native client in Swift and Metal (`arm64` macOS 15+ & `x86_64` macOS 13+), zero third-party dependencies |
| `native/TroveMac/Resources/` | English and Simplified Chinese `Strings/*.json` translations, 1:1 key parity |
| `native/TroveMac/Sources/CTroveFFI/` | Rust C-ABI bridge headers, synced automatically during builds |
| `native/TroveMac/Verify/` | Verification, E2E, and 500k stress probes excluded from release builds |
| `trove-rs/crates/` | 11-crate Rust workspace covering storage, query, ingest, CLI, MCP, HTTP, and FFI |
| `extension/` | Chromium Manifest V3 web clipper v5 in plain ES and CSS (21 site adapters) |
| `integrations/raycast/` | Official 3-command Raycast extension backed by bundled `trove` CLI & `trove://` |
| `tools/` | Build, dual-arch DMG packaging, Homebrew Cask, version sync, and test scripts |
| `docs/` | Architecture, reference, benchmark docs, and showcase media |
| `src/` | Legacy Python / Web / Electron prototype, frozen for security fixes only |

---

## Documentation & Community

- [Architecture & Code Map](docs/architecture.md) · [API, CLI, MCP & Shortcuts Reference](docs/reference.md) · [500k Benchmarks](docs/benchmark.md)
- [Engineering Guidelines](AGENTS.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Code of Conduct](CODE_OF_CONDUCT.md)

Released under the [MIT License](LICENSE).
