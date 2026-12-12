# Changelog

All notable changes to Trove are documented in this file.

## [Unreleased] (Fork Architecture Iteration) — 2026-12-11

End-to-end 5-phase architecture iteration (`feat/phase1-p0-foundation`) covering face avatar crop fixes, local-only `STATE_DIR` safety guards, unified remote storage providers (SMB NAS / WebDAV / Google Drive), local LRU streaming cache, external GPU Worker offloading (LAN / Docker / Google Colab L4 24 GB), dynamic SQLite metadata schemas, closed-set product taxonomy classification, and native macOS Settings UI for Google Drive OAuth & remote worker management.

### Phase 1 (P0) — Face Avatar Fix, Local `STATE_DIR` Guard & `StorageProvider` Abstraction
- **Face Portrait Crop Fix (`FaceDetectionAligner.swift`, `PersonFacesDetailSheet.swift`)**: Added `computePortraitCropRect(...)` enforcing strict 1:1 in-bounds square cropping clamped to `min(imageWidth, imageHeight)` and switched portrait crops from `kvImageEdgeExtend` to `kvImageBackgroundColorFill` to eliminate edge-pixel stretching/smearing on boundary and close-up faces (preserving ArcFace 112×112 alignment). Enforced `.scaledToFill()` + centered `.clipped()` in `PersonAvatarView`.
- **Local High-Speed `STATE_DIR` Guard (`trove-store/src/volume_guard.rs`, `Core/TrovePaths.swift`)**: Added cross-platform volume locality detection (macOS `statfs`/`MNT_LOCAL`, Linux `statfs` magic, Windows UNC, and cloud sync heuristics) refusing SQLite catalogs, mmap vector indexes, and thumbnail caches on SMB/NFS/WebDAV network mounts or iCloud/CloudStorage directories, with safe automatic fallback to local `Application Support/Trove`.
- **Unified `StorageProvider` Layer (`trove-store/src/storage_provider.rs`)**: Introduced transport-independent `StorageProvider` trait (`list_entries`, `stat_entry`, `read_range`, `quick_fingerprint`, `sha256_hex`, `diff_since`), `StorageProviderRegistry`, `LocalFsProvider` (root-confined), and `ICloudDriveProvider` (enforcing Download-Storm Gate on `.icloud` / `SF_DATALESS` placeholders).

### Phase 2 (P0) — LAN NAS (SMB/WebDAV), Google Drive & Local LRU Cache
- **Remote Cold-Source Providers (`trove-store/src/remote_providers.rs`)**: Implemented `SmbNasProvider` (offline-safe, concurrency-bounded, polling incremental reconcile bypassing unreliable SMB FSEvents), `WebDavProvider` (`PROPFIND` XML parser, ETag diff, HTTP `Range` reads), and `GoogleDriveProvider` (Drive API v3 `files.list`, `changes.list` Change-Token incremental sync, and `alt=media` Byte-Range streaming).
- **Local Thumbnail/Sprite Pre-Cache & Bounded LRU Stream Cache (`trove-store/src/remote_cache.rs`)**: Added `LocalMediaCacheManager` (strictly guarded by `ensure_local_state_dir`) providing zero-network local thumbnail & timeline sprite-sheet caching plus capacity-bounded aligned-chunk LRU Byte-Range caching for remote video playback.

### Phase 3 & 4 (P1) — Remote GPU Offloading, Chinese Two-Stage Search & Dynamic Schema Engine
- **Remote Inference Client Protocol (`trove-store/src/remote_inference.rs`, `Core/RemoteWorkerSettings.swift`)**: Added `RemoteInferenceClient` and persisted client config supporting 1-click switching between `Colab L4 / LAN Worker`, `Cloud API`, and `Disabled`, automatic LAN→Cloud fallback, and two-stage Chinese semantic search (external multilingual Embedding recall + Rerank).
- **Dynamic Metadata Schema Engine (`trove-store/src/dynamic_schema.rs`)**: Added SQLite `STRICT` tables (`metadata_schemas`, `asset_schema_values`), a safe zero-`eval` arithmetic weighted-score formula parser, closed-set enum/multi-tag validation, indexed `computed_score DESC` querying, human-correction locking (`source = "manual"`, `confidence = 1.0`, `needs_review = 0`), and 3 built-in preset templates (cinema/story multi-axis rating, commercial jewelry taxonomy, and portrait outfit/visual attributes).

### Phase 5 (P2) & Colab L4 24/7 GPU Worker (`worker/`)
- **Standalone Zero-Dependency GPU Worker (`worker/server.py`, `worker/backends.py`, `worker/Dockerfile`, `worker/docker-compose.yml`)**: Persistent SQLite async job queue with crash resume, Bearer auth, OpenAI Vision base64 multi-keyframe input, vLLM `guided_json` schema enforcement, and optional Cloud API fallback.
- **Intelligent Video Keyframe Extraction (`worker/video_keyframes.py`)**: `ffmpeg` scene-change extraction with uniform fallback, 64-bit dHash Hamming deduplication, and strict `max_frames` cap.
- **Closed-Set Product Taxonomy & Correction Loop (`worker/taxonomy.py`, `worker/correction_loop.py`)**: Dual-path verification combining VLM closed-set whitelist predictions with cosine nearest-neighbor reference anchor embeddings (`>= 0.80` auto-accept, drift/disagreement routed to `needsReview`), plus `POST /v1/feedback/correct` persisting human corrections as Few-Shot examples and visual anchors.
- **Google Colab L4 (24 GB VRAM) Ready-to-Run Pack (`worker/colab_sync.py`, `worker/colab_l4_worker.ipynb`)**: Runs SQLite on local Colab SSD `/content/trove_worker_data` with startup restore and periodic 3-minute atomic `sqlite3.Connection.backup()` hot-backups to Google Drive (never WAL on Drive FUSE), tuned for concurrent `Qwen3-VL-8B-Instruct` (FP8) + `Qwen3-VL-Embedding-2B` + `BGE-Reranker-v2-M3` on 1× L4 with Cloudflare Named/Quick Tunnel support.

### Native macOS Settings UI, Remote Taxonomy Workbench, Localization & Build Compatibility
- **Remote GPU Taxonomy & Tagging Workbench (`Core/RemoteTaxonomyDispatchService.swift`, `Views/RemoteTaxonomyWorkbenchSheet.swift`, `Views/AIStudioSheet.swift`, `Views/RemoteStorageAndWorkerSettingsSections.swift`)**: Wired end-to-end macOS frontend dispatch connecting Trove directly to the Colab L4 / LAN GPU Worker (`POST /v1/jobs`, `GET /v1/jobs/{id}`, `POST /v1/feedback/correct`). Compresses images & up to 3 video keyframes locally to `≤768px` JPEG base64 payloads (never uploading raw originals), supports 3 presets (19-class commercial jewelry closed-set whitelist with inline editor, portrait outfit/visual attributes, cinema/video multi-axis rating), displays confidence & `待复核` review badges, applies tags and auto-matches existing nested folders (e.g., `Colar/18K`) back into `.trovelib`, and supports 1-click human correction & reference anchor seeding back to the Worker. Also updated `worker/server.py` so `vlm_schema_tag` forwards base64 keyframes via OpenAI Vision `image_url` blocks.
- **Google Drive OAuth PKCE Sign-In & Cold-Source Mount UI (`Core/RemoteStorageMountService.swift`, `Views/RemoteStorageAndWorkerSettingsSections.swift`)**: Added native macOS Settings sections inside **Sync & iCloud** (Google Drive OAuth 2.0 PKCE loopback browser sign-in with Keychain persistence, Drive folder mounting, SMB volume picker, WebDAV probe & mount list) and **Intelligence** (Colab L4 / LAN GPU Worker settings, live `/v1/health` probe, and 1-click workbench launcher), with 90 new 1:1 aligned bilingual localization keys (`en.lproj` / `zh-Hans.lproj`: 6,578 keys).
- **Xcode 16.4 / macOS 15.5 & macOS 27.2 SDK Compatibility**: Fixed 4 Xcode 16.4 compilation incompatibilities (`AppState+LibraryIO.swift`, `BackgroundOperationsController.swift`, `IngestManager.swift`, `AtlasTileRasterizer.swift`) and 2 macOS 27.2 SDK symbols (`BackgroundOperationsController.swift`, `LibraryManagerSheet.swift`), and published architecture handoff docs (`docs/handoff/PROTOCOL_CONTRACTS.md`, `docs/handoff/HANDOFF_WINDOWS.md`).

## v0.9.5 — 2026-12-06

Major feature and platform expansion release adding native macOS 13+ Intel (`x86_64`) support, APFS version chains, Apple Photos zero-copy sync, C2PA Content Credentials, multimodal compare, deterministic local VLM copilots, MCP 2.5, Browser Clipper v4, bundled CLI, and an official Raycast extension.

### Legacy Intel (`x86_64`, macOS 13.0+) & Cross-Architecture Metal Engine
- Added dedicated Intel `x86_64` release channel (`Trove-0.9.5-x86_64.dmg`, `appcast-x86_64.json`, `minOS 13.0` Ventura+) alongside the flagship Apple Silicon `arm64` channel (`Trove-0.9.5-arm64.dmg`, `appcast.json`, `minOS 15.0` Sequoia+).
- Built a pure-Swift **BC7 Mode 6 L0 (`TLB4`/`TIB4`)** Metal texture compression fallback isolated cleanly from Apple Silicon ASTC (`TL04`/`TI04`), paired with `.managed` GPU readback synchronization, Tier-1 instanced wall rendering, and VRAM-bounded budgets for Intel UHD/Iris iGPUs and AMD Radeon Pro dGPUs.
- Added macOS 13–15 SwiftUI/AppKit compatibility shims (`MacOSCompatHelpers.swift`), CoreML `.all` compute units on Intel Macs, `--legacy-intel` build mode, `./tools/gate.sh intel [--simulate-non-apple]`, and architecture-aware Homebrew Cask (`on_arm` / `on_intel`).

### Storage, Revisions, CAS Deduplication, C2PA & Apple Photos Sync
- **APFS Copy-on-Write Version Chains**: Create, preview, and restore zero-copy `clonefile(2)` historical snapshots in `.trovelib` libraries, with automatic snapshots on external editor saves via `ExternalEditWatcher` and automatic `pre_restore` safety backups (strictly fail-closed on In-Place libraries).
- **O(1) CAS SHA-256 & Bit-Rot Verification**: Dual-hash ingest (`content_prefix_sha1` + `content_sha256`) enables zero-rehash exact duplicate detection (including dataless `.icloud` placeholders) and `library.health_check` / `trove health --verify-sha256` silent bit-rot checks.
- **Pure-Rust C2PA Content Credentials**: Zero-dependency ISO 19566-5 JUMBF, CBOR, `COSE_Sign1`, and X.509 chain parsing wired into `#78 card_meta_slab` bit 10, 82 condition properties, and `c2pa:` / `has:c2pa` search DSL.
- **Apple Photos Zero-Copy Incremental Sync**: `PHPersistentChangeToken`-driven virtual `apple-photos://` indexing without duplicating originals or causing iCloud download storms.
- **Export 2.0, Managed Compound Reconcile & Conflict Isolation**: 16-bit HDR / `heic10` / `avif` / animated `heics` & APNG export; safe `compound.reconcile` preserving `stacks.lead_asset_id` and v2/v3 child tables; strict `STATE_DIR`-only In-Place conflict scanning; zero-leak `.trovepack` subset export pruning.

### Rendering, Multimodal Compare & Workbench UX
- **16-bit HDR Tiled Pyramid & Pure-Swift MKV/WebM Decode**: Viewport-driven tiled EDR image streaming and zero-dependency EBML + `VideoToolbox` H.264/HEVC/AV1/VP9 decoding for `.mkv` and `.webm` wall thumbnails and stages.
- **GLB Skeletal Skinning, Morph Targets & Spatial Video Hotspots**: Expanded 3D/PBR stage rigging support and frame-pinned spatial video annotations.
- **4-Modality Side-by-Side Compare**: Dual LUT live GPU grading compare, audio A-B blind compare with Camelot harmonic matching, dual font pairing stage, and synchronized dual 3D model orbit compare (all enforcing Private Vault defense-in-depth filtering).
- **Workbench Productivity**: Action-first `⌘K` Command Palette, single-key `M` (file) / `T` (tag) / `B` (Drop-Shelf), DSL 2.0 assist popover with bilingual relative dates and 82 attributes, persistent workspace presets, context-aware `⌘/` shortcut cheat sheet, detached dual-screen stages, first-run onboarding, and ZIP diagnostics export.

### Local AI, VLM Copilots & Partitioned `VecIndex`
- Persisted quality scores, VLM enrichments, timecoded transcripts, video keyframes, and AIGC lineage into SQLite projected onto `#78 card_meta_slab` sparse RAM bits `7..=10` with zero per-frame SQLite I/O.
- Migrated video keyframes and AuraFace vectors into partitioned pure-Rust `mmap` `VecIndex` with `OP_DELETE` tombstones, `compact()`, `recipe_search`, and `cluster_uids`.
- Added **4 deterministic local VLM copilots** (`127.0.0.1` only via Ollama / LM Studio / `mlx-vlm` — natural-language 82-property filter, alias-safe semantic batch rename, moodboard art-direction brief, long-media summary) and the **Visual Recipe Radar** (`w₁·A + w₂·B − w₃·C`).

### MCP 2.5, Bundled CLI, Browser Clipper v4, Raycast & macOS System Ops
- **Unified MCP 2.5**: Expanded to **23 read-only / 68 full tools** with `--toolset core|curate|full` token budgets, bidirectional `roots/list` + `--allow-root` delivery, 4×4 `item_contact_sheet`, `list_libraries`/`switch_library`, workflow writes, and Streamable HTTP `Mcp-Session-Id`.
- **Single-Bundle `trove` CLI (14 subcommands)** embedded inside `Trove.app/Contents/MacOS/trove` and linked automatically by Homebrew Cask, alongside the official 3-command **Raycast extension** (`integrations/raycast/`).
- **Browser Clipper v4**: 21 site adapters (+7: Cosmos, Are.na, ZCOOL, YouTube, Vimeo, Sketchfab, Poly Haven), full-page scroll capture, MSE video frame capture, Reader Clean Markdown, and high-fidelity offline web archives.
- **macOS System Integration**: 4 `NSServices`, 8 `trove://` deep links, zero-leak CoreSpotlight incremental indexing, zero-Sparkle signed Appcast v2 updater, and **6,488** 1:1 aligned bilingual localization keys (`en.lproj` / `zh-Hans.lproj`).

## v0.9.0 — 2026-12-06

Initial open-source release of Trove for macOS 15+ Apple Silicon.

### Native Client & Canvas
- Built in Swift and Metal (~23 MiB app bundle, 12.6 MiB DMG) with zero third-party Swift dependencies and zero Python runtime.
- Display P3 Metal canvas with V4 `f64` camera-relative layout, paged ASTC L0/L1/HDR L2 texture pools, and sub-millisecond delta rebinding verified at 500,000+ assets at 120 Hz.
- Full English (default) and Simplified Chinese localization (5,556 1:1 aligned keys), independent multi-window support, and a PureRef-style floating reference board (`⌥⌘P`).

### Storage & iCloud Sync
- `.trovelib` managed libraries built on SQLite Schema v3 (`STRICT`) with WAL, transactional Undo and Redo, hot snapshots, health compaction, and automatic grouping for RAW + JPG + XMP, Live Photos, PBR material sets, and font families.
- Zero-pollution In-Place folder mode with optional Adobe `.xmp` sync, alias-first renaming, and Trash-only deletion via `FileManager.trashItem`.
- Direct read and write support for legacy Eagle `.library` packages with active process lock checks.
- Native Tier 1 and Tier 2 macOS iCloud Drive sync with `SF_DATALESS` anti-download-storm guards, `NSFileCoordinator` hot reload, and batch conflict merge.

### Multimodal Stages, Video Mode & Privacy
- Eight asset domains across 184 canonical extensions with 14 inspection stages, including live Metal and GLSL shaders, 3D/PBR/HDRI, 3D LUT filter wall, OKLCH design tokens, audio waveforms, fonts, books, and archives.
- Dedicated Video Mode with 5-frame filmstrip wall, 16-frame contact sheets, `.nfo` metadata, synchronized multi-video compare, and native FCPXML, EDL, GIF, and frame export.
- Touch ID Privacy Vault (`⌘⇧L`) and instant global privacy veil (`⌘⇧H`), enforcing fail-closed isolation across search, Quick Jump, deep links, vector duplicates, browser capture, and MCP.

### Local AI, MCP 2.0, CLI & Web Clipper
- On-device CoreML SigLIP 2 semantic search backed by a pure Rust `mmap` `VecIndex`, AuraFace clustering, Apple `SoundAnalysis` and `Speech`, and local Ollama, LM Studio, or `mlx-vlm` integration.
- Built-in `--mcp` and standalone `trove-mcp` unified MCP 2.0 server (19 read-only or 59 full tools, stdio and Streamable HTTP, strict `NO_MCP` isolation).
- Unified `trove` CLI (10 subcommands with `--json`), 72-route `trove-server` v2, and bundled Chromium MV3 extension (`TroveExtension.zip`, 14 site adapters).

### Distribution & Compatibility
- Standardized macOS `arm64` DMG (`Trove-0.9.0-arm64.dmg`), SHA-256 checksum, `appcast.json`, and Homebrew Cask (`tools/trove.rb`), licensed under MIT.
- Uses `PRAGMA busy_timeout` across all SQLite connections for clean macOS 15 system `libsqlite3` compatibility, with runtime Swift frontend flag probing in `tools/build_native_mac_app.sh`.
