//! In-Place Mode (M3) zero-pollution storage engine, registry, and deterministic
//! filesystem reconciliation (`reconcile_paths` / `reconcile_paths_with_probe`).
//!
//! Hard invariants enforced unconditionally:
//! - In-Place mode NEVER writes any `.trove*`, SQLite DB, lock, or cache files into
//!   the mounted user directory. All metadata lives under `<STATE_DIR>/inplace/<library_id>/`
//!   and `<STATE_DIR>/inplace_registry.json`.
//! - Reconcile scans ALWAYS preserve `assets.is_deleted = 1` (user-hidden entries never reappear).
//! - Reconcile scans ALWAYS preserve user-created `folders(source = 'virtual')` and their
//!   `asset_folders` links while syncing physical subdirs to `folders(source = 'fs', fs_rel_dir = ...)`.
//! - Three-level move/rename tracking:
//!   - L1: Same-volume move/rename via `(fs_dev, fs_ino)` index (and atomic-save inode swap at same `rel_path`).
//!   - L2: Cross-volume move via unique `(size_bytes, content_prefix_sha1[8 KiB])` 1-to-1 match.
//!   - L3: Missing file marked `is_missing = 1` (never deleted); offline/unmounted root volume opens
//!         in read-only preview state and NEVER clears or marks catalog records missing.

use rand::Rng;
use rayon::prelude::*;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use sha1::{Digest, Sha1};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use crate::compound::{split_rel_dir_and_stem, CompoundHint};
use crate::compound_reconcile::{
    mark_member_missing_in_tx, promote_primary_if_needed_in_tx, reconcile_dirs_in_tx,
    refresh_bundle_after_member_loss_in_tx, upsert_audio_waveform_in_tx, upsert_domain_meta_in_tx,
    upsert_text_content_in_tx, AudioWaveformPayload,
};
use crate::read::{
    map_asset_row, AssetAiMetaRow, AssetDomainMetaRow, AssetExifRow, AssetRow, FolderRow,
    InPlaceRootRow, ASSET_SELECT_COLS,
};
use crate::undo::{
    ensure_tag_id_cached, write_asset_ai_meta, write_asset_exif, write_asset_row, write_folder_row,
};
use crate::xmp::{read_xmp_file, sidecar_mtime_ns_for_asset, XmpMode, XmpSidecarData};
use crate::{
    generate_library_id, guess_mime_from_ext, now_ms, path_dev_ino, write_atomic_bytes, Store,
    StoreError, StoreMode, StoreResult,
};

pub const PREFIX_HASH_BYTES: usize = 8192;

/// Reserved `thumb_rel_path` prefix for out-of-library attachments (e.g., bookmark covers or
/// virtual thumbnails in In-Place mode). Resolves to `<STATE_DIR>/inplace/<library_id>/attachments/<rest>`,
/// guaranteeing 100% zero file pollution inside the mounted user directory.
pub const STATE_ATTACHMENTS_PREFIX: &str = "state_attachments/";

/// Out-of-library attachments directory for an In-Place library (`<STATE_DIR>/inplace/<library_id>/attachments/`).
pub fn inplace_attachments_dir(state_dir: &Path, library_id: &str) -> PathBuf {
    state_dir.join("inplace").join(library_id).join("attachments")
}

/// Resolve a `state_attachments/<rel>` path relative to `catalog.sqlite`'s parent state directory,
/// fail-closed against `..` / absolute traversal escapes.
pub fn resolve_state_attachment_path(db_path: &Path, rel: &str) -> Option<PathBuf> {
    let sub = rel.strip_prefix(STATE_ATTACHMENTS_PREFIX)?;
    if sub.is_empty() {
        return None;
    }
    let mut clean = PathBuf::new();
    for comp in Path::new(sub).components() {
        match comp {
            Component::Normal(s) => clean.push(s),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    if clean.as_os_str().is_empty() {
        return None;
    }
    Some(db_path.parent()?.join("attachments").join(clean))
}

const DEFAULT_IGNORED_NAMES: &[&str] = &[
    ".git",
    "node_modules",
    "target",
    ".ds_store",
    ".svn",
    ".hg",
    "__pycache__",
    ".trash",
    ".trashes",
    ".spotlight-v100",
    ".fseventsd",
    ".temporaryitems",
    ".documentrevisions-v100",
    "thumbs.db",
    "desktop.ini",
];

const TEMP_DOWNLOAD_SUFFIXES: &[&str] = &[
    ".crdownload",
    ".part",
    ".partial",
    ".download",
    ".tmp",
    ".temp",
    ".uploading",
    ".swp",
    ".swx",
    ".opdownload",
];

/// macOS directory package bundles treated as a single leaf asset (NEVER recursed into).
const ASSET_PACKAGE_EXTS: &[&str] = &[
    "sketch",
    "pages",
    "key",
    "numbers",
    "rtfd",
    "graffle",
    "omniplan",
    "band",
    "logicx",
    "fcpbundle",
    "pxd",
    "pxm",
    "motion",
    "fcpx",
];

/// macOS non-asset directory bundles skipped completely (neither indexed nor recursed into).
const SKIPPED_BUNDLE_EXTS: &[&str] = &[
    "app",
    "bundle",
    "framework",
    "plugin",
    "kext",
    "pkg",
    "mpkg",
    "xcodeproj",
    "xcworkspace",
    "playground",
    "photoslibrary",
    "tvlibrary",
    "musiclibrary",
    "trovelib",
    "library",
    "lrcat-data",
    "lrdata",
    "theater",
    "imovielibrary",
];

/// Re-export unified creative / 3D / photography extensions from `trove_types`.
#[allow(dead_code)]
const EXTRA_CREATIVE_EXTS: &[&str] = trove_types::EXTRA_CREATIVE_EXTS;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InPlaceRootConfig {
    pub root_id: String,
    pub label: String,
    pub abs_path: PathBuf,
    pub ignore_globs: Vec<String>,
    pub xmp_mode: String,
}

/// Options accepted by `Store::open_inplace_in_state_dir`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InPlaceOpenOptions {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default, alias = "ignore_globs")]
    pub ignore_globs: Option<Vec<String>>,
    #[serde(default, alias = "xmp_mode")]
    pub xmp_mode: Option<String>,
    #[serde(default, alias = "initial_scan", alias = "fullScan", alias = "full_scan")]
    pub initial_scan: Option<bool>,
    #[serde(default, alias = "library_id")]
    pub library_id: Option<String>,
}

fn default_registry_version() -> u32 {
    1
}

/// Persistent out-of-library registry entry in `<STATE_DIR>/inplace_registry.json`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InPlaceRegistryEntry {
    pub library_id: String,
    #[serde(default)]
    pub name: Option<String>,
    pub abs_path: String,
    #[serde(default)]
    pub norm_path: String,
    #[serde(default)]
    pub volume_uuid: Option<String>,
    #[serde(default)]
    pub root_dev: Option<i64>,
    #[serde(default)]
    pub root_ino: Option<i64>,
    #[serde(default)]
    pub ignore_globs: Vec<String>,
    #[serde(default)]
    pub xmp_mode: Option<String>,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// Persistent registry document at `<STATE_DIR>/inplace_registry.json`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct InPlaceRegistryDoc {
    #[serde(default = "default_registry_version")]
    pub version: u32,
    #[serde(default)]
    pub roots: Vec<InPlaceRegistryEntry>,
}

/// Media metadata extracted for newly discovered or modified In-Place files.
/// Returned by caller-injected probes (e.g. `trove_core::asset` + `trove_core::meta_probe`)
/// without creating a circular dependency between `trove-store` and `trove-core`.
#[derive(Debug, Clone, Default)]
pub struct InPlaceFileProbe {
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub duration_sec: Option<f64>,
    pub dominant_rgb: Option<i64>,
    pub palettes_json: Option<String>,
    pub mime: Option<String>,
    pub exif: Option<AssetExifRow>,
    pub ai_meta: Option<AssetAiMetaRow>,
    pub media_flags: u32,
    pub frame_count: u32,
    pub raw_preview_offset: Option<i64>,
    pub raw_preview_len: Option<i64>,
    pub color_profile: Option<String>,
    /// Schema v3 optional probe overrides (0 = derive from `classify_ext_v3`).
    pub v3_domain: u8,
    pub v3_subtype: u8,
    pub v3_card_grammar: u8,
    pub v3_traits: u64,
    pub domain_meta: Option<AssetDomainMetaRow>,
    pub audio_waveform: Option<AudioWaveformPayload>,
    pub extracted_text: Option<String>,
    pub text_source_kind: Option<String>,
    pub text_segments: Vec<crate::compound_reconcile::TextSegmentPayload>,
    pub compound_hint: Option<CompoundHint>,
}

/// Deterministic summary returned by `reconcile_paths` / `reconcile_paths_with_probe`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReconcileReport {
    pub scanned: usize,
    pub added: usize,
    pub updated: usize,
    pub moved: usize,
    pub relinked: usize,
    pub restored: usize,
    pub missing: usize,
    pub unchanged: usize,
    pub skipped_ignored: usize,
    #[serde(default)]
    pub skipped_cloud_evicted: usize,
    pub folders_added: usize,
    pub folders_removed: usize,
    pub offline: bool,
    pub full_scan: bool,
    pub elapsed_ms: u64,
    pub touched_ids: Vec<String>,
    pub touched_folder_ids: Vec<String>,
    pub folders_changed: bool,
}

/// Backward-compatible alias preserved for M1/M2 callers.
pub type ReconcileStats = ReconcileReport;

/// Compute a 20-byte SHA-1 digest of the first 8 KiB of a file (used for L2 cross-volume move tracking).
/// Refuses to open macOS `SF_DATALESS` files so passive indexing never triggers an iCloud download.
pub fn prefix_sha1_8kb(path: &Path) -> std::io::Result<[u8; 20]> {
    if crate::is_file_dataless(path) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::WouldBlock,
            "skipped cloud-evicted dataless file",
        ));
    }
    let mut f = File::open(path)?;
    let mut buf = [0u8; PREFIX_HASH_BYTES];
    let mut total = 0usize;
    while total < buf.len() {
        let n = f.read(&mut buf[total..])?;
        if n == 0 {
            break;
        }
        total += n;
    }
    let digest = Sha1::digest(&buf[..total]);
    let mut out = [0u8; 20];
    out.copy_from_slice(&digest[..20]);
    Ok(out)
}

/// Path to `<STATE_DIR>/inplace_registry.json`.
pub fn inplace_registry_path(state_dir: &Path) -> PathBuf {
    state_dir.join("inplace_registry.json")
}

/// Path to `<STATE_DIR>/inplace/<library_id>/catalog.sqlite`.
pub fn inplace_catalog_path(state_dir: &Path, library_id: &str) -> PathBuf {
    state_dir
        .join("inplace")
        .join(library_id)
        .join("catalog.sqlite")
}

/// Load `<STATE_DIR>/inplace_registry.json` (returns empty doc if missing/unreadable).
pub fn load_inplace_registry(state_dir: &Path) -> InPlaceRegistryDoc {
    let path = inplace_registry_path(state_dir);
    let Ok(raw) = fs::read_to_string(&path) else {
        return InPlaceRegistryDoc {
            version: 1,
            roots: Vec::new(),
        };
    };
    serde_json::from_str::<InPlaceRegistryDoc>(&raw).unwrap_or(InPlaceRegistryDoc {
        version: 1,
        roots: Vec::new(),
    })
}

/// Atomically persist `<STATE_DIR>/inplace_registry.json`.
pub fn save_inplace_registry(state_dir: &Path, doc: &InPlaceRegistryDoc) -> StoreResult<()> {
    let path = inplace_registry_path(state_dir);
    let bytes = serde_json::to_vec_pretty(doc)?;
    write_atomic_bytes(&path, &bytes)
}

/// Normalize a path string without requiring the final component to exist on disk.
/// On macOS this resolves `/var` -> `/private/var` and `/tmp` -> `/private/tmp` even for deleted paths
/// by canonicalizing the longest existing ancestor directory.
pub fn normalize_path_best_effort(path: &Path) -> PathBuf {
    if let Ok(c) = fs::canonicalize(path) {
        return c;
    }
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = path;
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        if parent.as_os_str().is_empty() {
            break;
        }
        if let Ok(mut canon) = fs::canonicalize(parent) {
            for seg in tail.into_iter().rev() {
                canon.push(seg);
            }
            return canon;
        }
        cur = parent;
    }
    path.to_path_buf()
}

fn norm_path_string(path: &Path) -> String {
    let norm = normalize_path_best_effort(path);
    let s = norm.to_string_lossy().replace('\\', "/");
    if s.len() > 1 {
        s.trim_end_matches('/').to_string()
    } else {
        s
    }
}

/// Query the persistent filesystem Volume UUID for `path` (native macOS `statfs` + `getattrlist`,
/// zero subprocess overhead). Returns `None` on unsupported filesystems or non-macOS targets.
pub fn volume_uuid_for_path(path: &Path) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::{c_void, CString};
        use std::os::unix::ffi::OsStrExt;

        #[repr(C)]
        struct AttrList {
            bitmapcount: u16,
            reserved: u16,
            commonattr: u32,
            volattr: u32,
            dirattr: u32,
            fileattr: u32,
            forkattr: u32,
        }

        #[repr(C)]
        struct VolUuidBuf {
            length: u32,
            uuid: [u8; 16],
        }

        extern "C" {
            fn getattrlist(
                path: *const libc::c_char,
                attr_list: *mut c_void,
                attr_buf: *mut c_void,
                attr_buf_size: libc::size_t,
                options: libc::c_uint,
            ) -> libc::c_int;
        }

        const ATTR_BIT_MAP_COUNT: u16 = 5;
        const ATTR_VOL_UUID: u32 = 0x0004_0000;
        const ATTR_VOL_INFO: u32 = 0x8000_0000;

        let c_path = CString::new(path.as_os_str().as_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(c_path.as_ptr(), &mut st) } != 0 {
            return None;
        }

        let mut al = AttrList {
            bitmapcount: ATTR_BIT_MAP_COUNT,
            reserved: 0,
            commonattr: 0,
            volattr: ATTR_VOL_INFO | ATTR_VOL_UUID,
            dirattr: 0,
            fileattr: 0,
            forkattr: 0,
        };
        let mut buf = VolUuidBuf {
            length: 0,
            uuid: [0u8; 16],
        };
        let rc = unsafe {
            getattrlist(
                st.f_mntonname.as_ptr(),
                &mut al as *mut AttrList as *mut c_void,
                &mut buf as *mut VolUuidBuf as *mut c_void,
                std::mem::size_of::<VolUuidBuf>(),
                0,
            )
        };
        if rc != 0 || buf.length < 20 || buf.uuid == [0u8; 16] {
            return None;
        }
        let u = buf.uuid;
        Some(format!(
            "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
            u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]
        ))
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        None
    }
}

/// Find a registered In-Place root entry matching `root_dir` by:
/// 1. `(volume_uuid, root_ino)` — survives root directory renames, moves on the same volume, and reboots;
/// 2. `(root_dev, root_ino)` — survives same-session moves/renames;
/// 3. Normalized path (`norm_path` / `abs_path`) — works even when the volume is currently unmounted/offline.
pub fn find_inplace_registry_entry<'a>(
    doc: &'a InPlaceRegistryDoc,
    root_dir: &Path,
) -> Option<&'a InPlaceRegistryEntry> {
    let norm = norm_path_string(root_dir);
    let raw_trimmed = root_dir
        .to_string_lossy()
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_string();

    if root_dir.is_dir() {
        let canon = fs::canonicalize(root_dir).unwrap_or_else(|_| root_dir.to_path_buf());
        let (dev, ino) = path_dev_ino(&canon);
        let vol_uuid = volume_uuid_for_path(&canon);

        // Priority 1: (volume_uuid, root_ino)
        if let (Some(ref vu), Some(ri)) = (&vol_uuid, ino) {
            if let Some(entry) = doc
                .roots
                .iter()
                .find(|e| e.volume_uuid.as_deref() == Some(vu.as_str()) && e.root_ino == Some(ri))
            {
                return Some(entry);
            }
        }
        // Priority 2: (root_dev, root_ino)
        if let (Some(rd), Some(ri)) = (dev, ino) {
            if let Some(entry) = doc
                .roots
                .iter()
                .find(|e| e.root_dev == Some(rd) && e.root_ino == Some(ri))
            {
                return Some(entry);
            }
        }
    }

    // Priority 3: normalized or raw path string (works offline!)
    doc.roots.iter().find(|e| {
        let e_norm = if !e.norm_path.is_empty() {
            e.norm_path.trim_end_matches('/').to_string()
        } else {
            norm_path_string(Path::new(&e.abs_path))
        };
        let e_abs = e.abs_path.replace('\\', "/").trim_end_matches('/').to_string();
        e_norm == norm || e_abs == norm || e_abs == raw_trimmed || e_norm == raw_trimmed
    })
}

/// Returns `true` if `name` is excluded by default In-Place ignore rules (dot-files/dirs,
/// `.git`, `node_modules`, `target`, `.DS_Store`, OS junk, temp download files).
pub fn is_default_ignored_name(name: &str) -> bool {
    if name.is_empty() || name.starts_with('.') || name.ends_with('~') {
        return true;
    }
    let low = name.to_ascii_lowercase();
    if DEFAULT_IGNORED_NAMES.contains(&low.as_str()) {
        return true;
    }
    for suf in TEMP_DOWNLOAD_SUFFIXES {
        if low.ends_with(suf) {
            return true;
        }
    }
    false
}

/// Returns `true` if a directory path is a macOS asset package bundle (indexed as a single asset,
/// NEVER recursed into).
pub fn is_asset_package_dir(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .map(trove_types::norm_ext)
        .is_some_and(|e| ASSET_PACKAGE_EXTS.contains(&e.as_str()))
}

/// Returns `true` if a directory path is a macOS non-asset bundle (skipped without recursion).
pub fn is_skipped_bundle_dir(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .map(trove_types::norm_ext)
        .is_some_and(|e| SKIPPED_BUNDLE_EXTS.contains(&e.as_str()))
}

/// Returns `true` if a directory path is any recognized macOS bundle (asset or non-asset).
pub fn is_package_bundle_dir(path: &Path) -> bool {
    is_asset_package_dir(path) || is_skipped_bundle_dir(path)
}

/// Returns `true` if the normalized lowercase extension is indexable in In-Place mode.
pub fn is_supported_inplace_ext(ext_lower: &str) -> bool {
    if ext_lower.is_empty() {
        return false;
    }
    trove_types::is_supported_creative_ext(ext_lower)
        || ASSET_PACKAGE_EXTS.contains(&ext_lower)
        || matches!(
            ext_lower,
            "dpx" | "bin" | "mtlx" | "sbsar" | "3dl" | "clr" | "swatches" | "brush" | "brushset" | "ass" | "srt" | "vtt" | "safetensors" | "cube" | "abr" | "aco" | "ase" | "cbz" | "epub"
        )
}

#[derive(Clone, Copy)]
enum GlobTok {
    /// `**` (crosses `/`)
    Any,
    /// `**/` (matches zero directories or any prefix ending in `/`)
    AnyDirPrefix,
    /// `*` (stops at `/`)
    SegWild,
    /// `?` (matches single non-`/` char)
    OneNonSlash,
    /// Exact ASCII-lowercased char literal
    Lit(char),
}

fn compile_glob_tokens(pat_low: &str) -> Vec<GlobTok> {
    let chars: Vec<char> = pat_low.chars().collect();
    let mut out = Vec::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '*' => {
                if i + 1 < chars.len() && chars[i + 1] == '*' {
                    i += 2;
                    while i < chars.len() && chars[i] == '*' {
                        i += 1;
                    }
                    if i < chars.len() && chars[i] == '/' {
                        i += 1;
                        if !matches!(out.last(), Some(GlobTok::AnyDirPrefix | GlobTok::Any)) {
                            out.push(GlobTok::AnyDirPrefix);
                        }
                    } else if !matches!(out.last(), Some(GlobTok::Any)) {
                        out.push(GlobTok::Any);
                    }
                } else {
                    if !matches!(out.last(), Some(GlobTok::SegWild | GlobTok::Any)) {
                        out.push(GlobTok::SegWild);
                    }
                    i += 1;
                }
            }
            '?' => {
                out.push(GlobTok::OneNonSlash);
                i += 1;
            }
            c => {
                out.push(GlobTok::Lit(c));
                i += 1;
            }
        }
    }
    out
}

/// Zero-HashMap 2-row DP glob matcher. Uses stack storage (0 heap allocations) for ASCII paths < 256 bytes.
fn glob_match_tokens_rows<'a, C: Copy>(
    tokens: &[GlobTok],
    text: &[C],
    mut next: &'a mut [bool],
    mut cur: &'a mut [bool],
    is_slash: impl Fn(C) -> bool,
    eq_low_char: impl Fn(C, char) -> bool,
) -> bool {
    let n = text.len();
    next[..n].fill(false);
    next[n] = true;
    for &tok in tokens.iter().rev() {
        match tok {
            GlobTok::Any => {
                cur[n] = next[n];
                for ti in (0..n).rev() {
                    cur[ti] = next[ti] || cur[ti + 1];
                }
            }
            GlobTok::AnyDirPrefix => {
                cur[n] = next[n];
                let mut any_after_slash = false;
                for ti in (0..n).rev() {
                    if is_slash(text[ti]) && next[ti + 1] {
                        any_after_slash = true;
                    }
                    cur[ti] = next[ti] || any_after_slash;
                }
            }
            GlobTok::SegWild => {
                cur[n] = next[n];
                for ti in (0..n).rev() {
                    cur[ti] = next[ti] || (!is_slash(text[ti]) && cur[ti + 1]);
                }
            }
            GlobTok::OneNonSlash => {
                cur[n] = false;
                for ti in 0..n {
                    cur[ti] = !is_slash(text[ti]) && next[ti + 1];
                }
            }
            GlobTok::Lit(c) => {
                cur[n] = false;
                for ti in 0..n {
                    cur[ti] = eq_low_char(text[ti], c) && next[ti + 1];
                }
            }
        }
        std::mem::swap(&mut cur, &mut next);
    }
    next[0]
}

fn glob_match_tokens(tokens: &[GlobTok], text: &str) -> bool {
    if text.is_ascii() {
        let bytes = text.as_bytes();
        let n = bytes.len();
        if n < 256 {
            let mut row_a = [false; 256];
            let mut row_b = [false; 256];
            return glob_match_tokens_rows(
                tokens,
                bytes,
                &mut row_a[..=n],
                &mut row_b[..=n],
                |b| b == b'/',
                |b, c| (b.to_ascii_lowercase() as char) == c,
            );
        }
        let mut row_a = vec![false; n + 1];
        let mut row_b = vec![false; n + 1];
        return glob_match_tokens_rows(
            tokens,
            bytes,
            &mut row_a,
            &mut row_b,
            |b| b == b'/',
            |b, c| (b.to_ascii_lowercase() as char) == c,
        );
    }
    let chars: Vec<char> = text.chars().collect();
    let n = chars.len();
    let mut row_a = vec![false; n + 1];
    let mut row_b = vec![false; n + 1];
    glob_match_tokens_rows(
        tokens,
        &chars,
        &mut row_a,
        &mut row_b,
        |ch| ch == '/',
        |ch, c| ch.to_ascii_lowercase() == c,
    )
}

fn ends_with_ignore_ascii_case(haystack: &str, suffix_low: &str) -> bool {
    let hb = haystack.as_bytes();
    let sb = suffix_low.as_bytes();
    hb.len() >= sb.len() && hb[hb.len() - sb.len()..].eq_ignore_ascii_case(sb)
}

struct CompiledGlobEntry {
    has_slash: bool,
    dir_base_low: Option<String>,
    slash_dir_base_low: Option<String>,
    dir_base_tokens: Option<Vec<GlobTok>>,
    pat_tokens: Vec<GlobTok>,
    any_prefix_tokens: Option<Vec<GlobTok>>,
}

/// Pre-normalized, pre-tokenized ignore glob set compiled once per root reconcile.
struct CompiledIgnoreGlobs {
    entries: Vec<CompiledGlobEntry>,
}

impl CompiledIgnoreGlobs {
    fn compile(globs: &[String]) -> Self {
        let mut entries = Vec::with_capacity(globs.len());
        for raw in globs {
            let pat = raw.trim().replace('\\', "/");
            let pat_low = pat.trim_matches('/').to_ascii_lowercase();
            if pat_low.is_empty() {
                continue;
            }
            let has_slash = pat_low.contains('/');
            let (dir_base_low, slash_dir_base_low, dir_base_tokens, any_prefix_tokens) =
                if has_slash {
                    let (db, sdb, dbt) = match pat_low.strip_suffix("/**") {
                        Some(base) if !base.is_empty() => (
                            Some(base.to_string()),
                            Some(format!("/{base}")),
                            Some(compile_glob_tokens(base)),
                        ),
                        _ => (None, None, None),
                    };
                    let mut ap = Vec::new();
                    ap.push(GlobTok::AnyDirPrefix);
                    ap.extend(compile_glob_tokens(&pat_low));
                    (db, sdb, dbt, Some(ap))
                } else {
                    (None, None, None, None)
                };
            entries.push(CompiledGlobEntry {
                has_slash,
                dir_base_low,
                slash_dir_base_low,
                dir_base_tokens,
                pat_tokens: compile_glob_tokens(&pat_low),
                any_prefix_tokens,
            });
        }
        Self { entries }
    }

    fn matches(&self, rel_path: &str, name: &str) -> bool {
        if self.entries.is_empty() {
            return false;
        }
        for e in &self.entries {
            if e.has_slash {
                if let (Some(ref db), Some(ref sdb), Some(ref dbt)) =
                    (&e.dir_base_low, &e.slash_dir_base_low, &e.dir_base_tokens)
                {
                    if rel_path.eq_ignore_ascii_case(db)
                        || ends_with_ignore_ascii_case(rel_path, sdb)
                        || glob_match_tokens(dbt, rel_path)
                    {
                        return true;
                    }
                }
                if glob_match_tokens(&e.pat_tokens, rel_path)
                    || e.any_prefix_tokens
                        .as_deref()
                        .is_some_and(|toks| glob_match_tokens(toks, rel_path))
                {
                    return true;
                }
            } else if glob_match_tokens(&e.pat_tokens, name)
                || glob_match_tokens(&e.pat_tokens, rel_path)
            {
                return true;
            }
        }
        false
    }
}

/// Returns `true` if `rel_path` or its basename `name` matches any user-configured `ignore_globs`.
pub fn matches_ignore_globs(rel_path: &str, name: &str, globs: &[String]) -> bool {
    if globs.is_empty() {
        return false;
    }
    CompiledIgnoreGlobs::compile(globs).matches(rel_path, name)
}

/// Returns `true` if any component of `rel_path` is ignored by default rules or `ignore_globs`.
fn is_rel_path_ignored(rel_path: &str, compiled_globs: &CompiledIgnoreGlobs) -> bool {
    if rel_path.is_empty() {
        return true;
    }
    let mut prefix = String::with_capacity(rel_path.len());
    for part in rel_path.split('/') {
        if part.is_empty() || part == "." || part == ".." {
            return true;
        }
        if is_default_ignored_name(part) {
            return true;
        }
        if !prefix.is_empty() {
            prefix.push('/');
        }
        prefix.push_str(part);
        if compiled_globs.matches(&prefix, part) {
            return true;
        }
    }
    false
}

fn rel_parent_dir(rel_path: &str) -> Option<&str> {
    let idx = rel_path.rfind('/')?;
    if idx == 0 {
        None
    } else {
        Some(&rel_path[..idx])
    }
}

fn rel_file_stem_and_ext(rel_path: &str) -> (String, String) {
    let fname = rel_path.rsplit('/').next().unwrap_or(rel_path);
    let p = Path::new(fname);
    let ext = p
        .extension()
        .and_then(|s| s.to_str())
        .map(trove_types::norm_ext)
        .unwrap_or_default();
    let stem = p
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(fname)
        .to_string();
    (stem, ext)
}

/// Fast built-in header-only image dimension probe (fallback when `reconcile_paths` is invoked
/// without an external `trove-core` probe closure). Never opens cloud-evicted files.
pub fn basic_file_probe(path: &Path, ext_lower: &str, is_package: bool) -> InPlaceFileProbe {
    let mime = guess_mime_from_ext(ext_lower);
    if is_package || crate::is_cloud_evicted_path(path) {
        return InPlaceFileProbe {
            mime,
            ..Default::default()
        };
    }
    let dims = probe_image_dims_header(path);
    InPlaceFileProbe {
        width: dims.map(|(w, _)| w as f64),
        height: dims.map(|(_, h)| h as f64),
        mime,
        ..Default::default()
    }
}

fn probe_image_dims_header(path: &Path) -> Option<(u32, u32)> {
    if crate::is_cloud_evicted_path(path) {
        return None;
    }
    let mut f = File::open(path).ok()?;
    let mut buf = [0u8; 64];
    let n = f.read(&mut buf).ok()?;
    if n < 10 {
        return None;
    }
    // PNG: 8-byte sig + 4-byte len + "IHDR" + 4-byte w + 4-byte h
    if n >= 24 && &buf[0..8] == b"\x89PNG\r\n\x1a\n" && &buf[12..16] == b"IHDR" {
        let w = u32::from_be_bytes([buf[16], buf[17], buf[18], buf[19]]);
        let h = u32::from_be_bytes([buf[20], buf[21], buf[22], buf[23]]);
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // GIF
    if n >= 10 && (&buf[0..6] == b"GIF87a" || &buf[0..6] == b"GIF89a") {
        let w = u16::from_le_bytes([buf[6], buf[7]]) as u32;
        let h = u16::from_le_bytes([buf[8], buf[9]]) as u32;
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // BMP
    if n >= 26 && &buf[0..2] == b"BM" {
        let w = i32::from_le_bytes([buf[18], buf[19], buf[20], buf[21]]).unsigned_abs();
        let h = i32::from_le_bytes([buf[22], buf[23], buf[24], buf[25]]).unsigned_abs();
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // WebP
    if n >= 30 && &buf[0..4] == b"RIFF" && &buf[8..12] == b"WEBP" {
        if &buf[12..16] == b"VP8X" {
            let w = (1 + (buf[24] as u32 | ((buf[25] as u32) << 8) | ((buf[26] as u32) << 16))) as u32;
            let h = (1 + (buf[27] as u32 | ((buf[28] as u32) << 8) | ((buf[29] as u32) << 16))) as u32;
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        } else if &buf[12..16] == b"VP8 " && n >= 30 && &buf[23..26] == b"\x9d\x01\x2a" {
            let w = (u16::from_le_bytes([buf[26], buf[27]]) & 0x3FFF) as u32;
            let h = (u16::from_le_bytes([buf[28], buf[29]]) & 0x3FFF) as u32;
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        } else if &buf[12..16] == b"VP8L" && n >= 25 && buf[20] == 0x2F {
            let bits = u32::from_le_bytes([buf[21], buf[22], buf[23], buf[24]]);
            let w = (bits & 0x3FFF) + 1;
            let h = ((bits >> 14) & 0x3FFF) + 1;
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        }
    }
    // JPEG: scan SOF markers within first 64 KiB
    if buf[0] == 0xFF && buf[1] == 0xD8 {
        let mut data = Vec::with_capacity(4096);
        data.extend_from_slice(&buf[..n]);
        let mut extra = vec![0u8; 65_536 - n];
        if let Ok(m) = f.read(&mut extra) {
            data.extend_from_slice(&extra[..m]);
        }
        let mut pos = 2usize;
        while pos + 4 <= data.len() {
            if data[pos] != 0xFF {
                pos += 1;
                continue;
            }
            while pos < data.len() && data[pos] == 0xFF {
                pos += 1;
            }
            if pos >= data.len() {
                break;
            }
            let marker = data[pos];
            pos += 1;
            if marker == 0xD9 || marker == 0xDA {
                break;
            }
            if (0xD0..=0xD7).contains(&marker) || marker == 0x01 {
                continue;
            }
            if pos + 2 > data.len() {
                break;
            }
            let seg_len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
            if seg_len < 2 || pos + seg_len > data.len() {
                break;
            }
            let is_sof = matches!(
                marker,
                0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF
            );
            if is_sof && seg_len >= 7 {
                let h = u16::from_be_bytes([data[pos + 3], data[pos + 4]]) as u32;
                let w = u16::from_be_bytes([data[pos + 5], data[pos + 6]]) as u32;
                if w > 0 && h > 0 {
                    return Some((w, h));
                }
            }
            pos += seg_len;
        }
    }
    None
}

fn md_timestamps_ms_ns(md: &fs::Metadata) -> (i64, i64, i64) {
    let mtime_ns: i64 = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    let mtime_ms = if mtime_ns > 0 {
        mtime_ns / 1_000_000
    } else {
        now_ms()
    };
    let btime_ms = md
        .created()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(mtime_ms);
    (btime_ms, mtime_ms, mtime_ns)
}

fn stat_disk_entry(abs_path: &Path, rel_path: String, is_package: bool) -> Option<DiskEntry> {
    let is_cloud_evicted = crate::is_file_dataless(abs_path);
    let md = fs::metadata(abs_path).ok()?;
    let (btime_ms, mut mtime_ms, mut file_mtime_ns) = md_timestamps_ms_ns(&md);
    #[cfg(unix)]
    let (fs_dev, fs_ino) = {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64))
    };
    #[cfg(not(unix))]
    let (fs_dev, fs_ino) = (None, None);

    let size_bytes: i64 = if is_package && !is_cloud_evicted {
        let (sz, max_ns) = package_size_and_mtime_ns(abs_path, file_mtime_ns);
        file_mtime_ns = max_ns;
        if max_ns > 0 {
            mtime_ms = max_ns / 1_000_000;
        }
        sz.min(i64::MAX as u64) as i64
    } else {
        md.len().min(i64::MAX as u64) as i64
    };

    let (stem, ext) = rel_file_stem_and_ext(&rel_path);
    Some(DiskEntry {
        rel_path,
        abs_path: abs_path.to_path_buf(),
        stem,
        ext,
        is_package,
        is_cloud_evicted,
        is_placeholder: false,
        fs_dev,
        fs_ino,
        size_bytes,
        btime_ms,
        mtime_ms,
        file_mtime_ns,
    })
}

fn stat_icloud_placeholder_entry(
    placeholder_abs: &Path,
    logical_abs: PathBuf,
    logical_rel: String,
) -> Option<DiskEntry> {
    let md = fs::symlink_metadata(placeholder_abs).ok()?;
    let (btime_ms, mtime_ms, file_mtime_ns) = md_timestamps_ms_ns(&md);
    #[cfg(unix)]
    let (fs_dev, fs_ino) = {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64))
    };
    #[cfg(not(unix))]
    let (fs_dev, fs_ino) = (None, None);
    let size_bytes = md.len().min(i64::MAX as u64) as i64;
    let (stem, ext) = rel_file_stem_and_ext(&logical_rel);
    Some(DiskEntry {
        rel_path: logical_rel,
        abs_path: logical_abs,
        stem,
        ext,
        is_package: false,
        is_cloud_evicted: true,
        is_placeholder: true,
        fs_dev,
        fs_ino,
        size_bytes,
        btime_ms,
        mtime_ms,
        file_mtime_ns,
    })
}

fn insert_disk_entry(disk_entries: &mut HashMap<String, DiskEntry>, de: DiskEntry) {
    if de.is_placeholder && disk_entries.contains_key(&de.rel_path) {
        return;
    }
    disk_entries.insert(de.rel_path.clone(), de);
}

fn normalize_icloud_placeholder_rel(rel: &str) -> String {
    if let Some((dir, fname)) = rel.rsplit_once('/') {
        if let Some(real) = crate::parse_icloud_placeholder_name(fname) {
            return format!("{dir}/{real}");
        }
    } else if let Some(real) = crate::parse_icloud_placeholder_name(rel) {
        return real.to_string();
    }
    rel.to_string()
}

fn package_size_and_mtime_ns(pkg_root: &Path, base_mtime_ns: i64) -> (u64, i64) {
    let mut total = 0u64;
    let mut max_ns = base_mtime_ns;
    let mut stack = vec![pkg_root.to_path_buf()];
    let mut visited = 0usize;
    while let Some(dir) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            visited += 1;
            if visited > 4096 {
                return (total, max_ns);
            }
            let Ok(ft) = entry.file_type() else { continue };
            let p = entry.path();
            if ft.is_dir() && !ft.is_symlink() {
                stack.push(p);
            } else if ft.is_file() {
                if let Ok(md) = entry.metadata() {
                    total = total.saturating_add(md.len());
                    let (_, _, ns) = md_timestamps_ms_ns(&md);
                    if ns > max_ns {
                        max_ns = ns;
                    }
                }
            }
        }
    }
    (total, max_ns)
}

#[derive(Debug, Clone)]
struct DiskEntry {
    rel_path: String,
    abs_path: PathBuf,
    stem: String,
    ext: String,
    is_package: bool,
    is_cloud_evicted: bool,
    is_placeholder: bool,
    fs_dev: Option<i64>,
    fs_ino: Option<i64>,
    size_bytes: i64,
    btime_ms: i64,
    mtime_ms: i64,
    file_mtime_ns: i64,
}

/// Generate a collision-free 13-char asset ID using O(1) indexed PRIMARY KEY check
/// (eliminates loading all 500k asset IDs into memory on incremental adds!).
fn gen_unique_asset_id_in_tx(
    tx: &Transaction<'_>,
    batch_used: &mut HashSet<String>,
) -> StoreResult<String> {
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let mut rng = rand::thread_rng();
    let mut stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
    loop {
        let mut s = String::with_capacity(13);
        for _ in 0..13 {
            s.push(ALPHABET[rng.gen_range(0..ALPHABET.len())] as char);
        }
        if batch_used.contains(&s) {
            continue;
        }
        let exists: bool = stmt.query_row(params![s], |_| Ok(true)).optional()?.unwrap_or(false);
        if !exists {
            batch_used.insert(s.clone());
            return Ok(s);
        }
    }
}

fn deterministic_fs_folder_id(fs_rel_dir: &str, used: &mut HashSet<String>) -> String {
    let mut salt = 0u32;
    loop {
        let mut h = Sha1::new();
        h.update(b"fs:");
        h.update(fs_rel_dir.as_bytes());
        if salt > 0 {
            h.update(format!("#{salt}").as_bytes());
        }
        let d = h.finalize();
        let mut id = String::with_capacity(19);
        id.push_str("fs_");
        for b in &d[..8] {
            use std::fmt::Write as _;
            let _ = write!(&mut id, "{b:02x}");
        }
        if used.insert(id.clone()) {
            return id;
        }
        salt += 1;
    }
}

/// Ensure a physical directory chain (`"a"`, `"a/b"`, ...) exists in `folders(source='fs')`,
/// returning the leaf folder ID while leaving existing privacy/blueprint/icon attributes intact.
pub(crate) fn ensure_fs_folder_chain(
    tx: &Transaction<'_>,
    fs_rel_dir: &str,
    fs_map: &mut HashMap<String, String>,
    used_ids: &mut HashSet<String>,
    now: i64,
    touched_folder_ids: &mut Vec<String>,
    folders_added: &mut usize,
) -> StoreResult<Option<String>> {
    let clean = fs_rel_dir.trim().trim_matches('/');
    if clean.is_empty() {
        return Ok(None);
    }
    if let Some(existing) = fs_map.get(clean) {
        return Ok(Some(existing.clone()));
    }

    let mut parent_id: Option<String> = None;
    let mut prefix = String::new();
    for seg in clean.split('/') {
        if seg.is_empty() {
            continue;
        }
        if !prefix.is_empty() {
            prefix.push('/');
        }
        prefix.push_str(seg);

        if let Some(eid) = fs_map.get(&prefix) {
            parent_id = Some(eid.clone());
            continue;
        }

        let fid = deterministic_fs_folder_id(&prefix, used_ids);
        let row = FolderRow {
            id: fid.clone(),
            parent_id: parent_id.clone(),
            name: seg.to_string(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "fs".to_string(),
            fs_rel_dir: Some(prefix.clone()),
            sort_order: 0,
            order_by: "GLOBAL".to_string(),
            sort_increase: true,
            password_hash: String::new(),
            password_tips: String::new(),
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            created_at_ms: now,
            updated_at_ms: now,
            extra_json: None,
        };
        write_folder_row(tx, &row)?;
        fs_map.insert(prefix.clone(), fid.clone());
        touched_folder_ids.push(fid.clone());
        *folders_added += 1;
        parent_id = Some(fid);
    }
    Ok(parent_id)
}

/// Synchronize an In-Place asset's physical `source = 'fs'` folder membership from its `rel_path`
/// WITHOUT touching any `source = 'virtual'` folder memberships.
pub(crate) fn sync_asset_fs_folder_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    rel_path: &str,
    fs_map: &mut HashMap<String, String>,
    used_folder_ids: &mut HashSet<String>,
    now: i64,
    touched_folder_ids: &mut Vec<String>,
    folders_added: &mut usize,
) -> StoreResult<()> {
    {
        let mut del = tx.prepare_cached(
            "DELETE FROM asset_folders
             WHERE asset_id = ?1
               AND folder_id IN (SELECT id FROM folders WHERE source = 'fs')",
        )?;
        del.execute(params![asset_id])?;
    }
    if let Some(pdir) = rel_parent_dir(rel_path) {
        if let Some(fid) = ensure_fs_folder_chain(
            tx,
            pdir,
            fs_map,
            used_folder_ids,
            now,
            touched_folder_ids,
            folders_added,
        )? {
            let mut ins = tx.prepare_cached(
                "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms)
                 VALUES (?1, ?2, ?3)",
            )?;
            ins.execute(params![asset_id, fid, now])?;
        }
    }
    Ok(())
}

/// Convenience helper for `tx.rs` operations (`relink_missing_asset`, `move_asset_file`) to update
/// an In-Place asset's `source='fs'` folder link while preserving `source='virtual'` links.
pub(crate) fn sync_single_asset_fs_folder(
    tx: &Transaction<'_>,
    asset_id: &str,
    rel_path: &str,
    now: i64,
) -> StoreResult<Vec<String>> {
    let mut fs_map = HashMap::new();
    let mut used_ids = HashSet::new();
    {
        let mut stmt = tx.prepare_cached("SELECT id, source, fs_rel_dir FROM folders")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let src: String = r.get(1)?;
            let rel: Option<String> = r.get(2)?;
            used_ids.insert(id.clone());
            if src == "fs" {
                if let Some(rd) = rel {
                    fs_map.insert(rd, id);
                }
            }
        }
    }
    let mut touched = Vec::new();
    let mut added = 0usize;
    sync_asset_fs_folder_in_tx(
        tx,
        asset_id,
        rel_path,
        &mut fs_map,
        &mut used_ids,
        now,
        &mut touched,
        &mut added,
    )?;
    Ok(touched)
}

/// Convert a user- or FSEvents-supplied path (absolute or relative) to a clean relative path inside `root_abs`.
fn to_clean_rel_path(raw: &str, root_abs: &Path, root_norm_str: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let p = Path::new(trimmed);
    let rel_path_buf = if p.is_absolute() {
        let norm_p = normalize_path_best_effort(p);
        if let Ok(stripped) = norm_p.strip_prefix(root_abs) {
            stripped.to_path_buf()
        } else {
            let ns = norm_p.to_string_lossy().replace('\\', "/");
            let ns_trim = ns.trim_end_matches('/');
            if ns_trim == root_norm_str {
                PathBuf::new()
            } else if let Some(rest) = ns_trim
                .strip_prefix(root_norm_str)
                .and_then(|r| r.strip_prefix('/'))
            {
                PathBuf::from(rest)
            } else {
                return None;
            }
        }
    } else {
        p.to_path_buf()
    };

    let mut parts: Vec<String> = Vec::new();
    for comp in rel_path_buf.components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if !s.is_empty() {
                    parts.push(s.into_owned());
                }
            }
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    Some(parts.join("/"))
}

fn walk_inplace_tree(
    root_abs: &Path,
    start_rel: &str,
    ignore_globs: &CompiledIgnoreGlobs,
    fs_dirs: &mut BTreeSet<String>,
    disk_entries: &mut HashMap<String, DiskEntry>,
    skipped_ignored: &mut usize,
) {
    let start_abs = if start_rel.is_empty() {
        root_abs.to_path_buf()
    } else {
        root_abs.join(start_rel)
    };
    let mut stack: Vec<(PathBuf, String)> = vec![(start_abs, start_rel.to_string())];

    while let Some((dir_abs, dir_rel)) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir_abs) else {
            continue;
        };
        for entry in rd.flatten() {
            let fname_os = entry.file_name();
            let Some(fname) = fname_os.to_str() else {
                continue;
            };
            // Recognize legacy macOS iCloud Drive `.<name>.icloud` placeholders as present-but-evicted!
            if let Some(real_name) = crate::parse_icloud_placeholder_name(fname) {
                let real_rel = if dir_rel.is_empty() {
                    real_name.to_string()
                } else {
                    format!("{dir_rel}/{real_name}")
                };
                if is_default_ignored_name(real_name)
                    || ignore_globs.matches(&real_rel, real_name)
                {
                    *skipped_ignored += 1;
                    continue;
                }
                let (_, ext) = rel_file_stem_and_ext(&real_rel);
                if !is_supported_inplace_ext(&ext) {
                    continue;
                }
                if let Some(de) = stat_icloud_placeholder_entry(
                    &entry.path(),
                    root_abs.join(&real_rel),
                    real_rel,
                ) {
                    insert_disk_entry(disk_entries, de);
                }
                continue;
            }
            let rel = if dir_rel.is_empty() {
                fname.to_string()
            } else {
                format!("{dir_rel}/{fname}")
            };
            if is_default_ignored_name(fname) || ignore_globs.matches(&rel, fname) {
                *skipped_ignored += 1;
                continue;
            }
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            let p = entry.path();
            if ft.is_dir() && !ft.is_symlink() {
                if is_skipped_bundle_dir(&p) {
                    *skipped_ignored += 1;
                    continue;
                }
                if is_asset_package_dir(&p) {
                    if let Some(de) = stat_disk_entry(&p, rel.clone(), true) {
                        insert_disk_entry(disk_entries, de);
                    }
                    continue;
                }
                fs_dirs.insert(rel.clone());
                stack.push((p, rel));
            } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                let (_, ext) = rel_file_stem_and_ext(&rel);
                if !is_supported_inplace_ext(&ext) {
                    continue;
                }
                if let Some(de) = stat_disk_entry(&p, rel.clone(), false) {
                    insert_disk_entry(disk_entries, de);
                }
            }
        }
    }
}

fn dir_prefix_bounds(dir_rel: &str) -> (String, String) {
    // ASCII '/' == 47, '0' == 48 => exact range scan on UNIQUE(root_id, rel_path)
    (format!("{dir_rel}/"), format!("{dir_rel}0"))
}

/// Apply parsed XMP 2.0 sidecar metadata (`xmp:Rating`, `xmp:Label`, `xmpDM:good`/`triage`,
/// `dc:title`, `dc:description`, `dc:subject` with exact diff sync, `lr:hierarchicalSubject`
/// mapped to `tag_parents`, plus `xmp_mtime_ns`) into SQLite.
/// Returns `Ok(true)` if any asset field or tag membership actually changed.
pub(crate) fn apply_xmp_sidecar_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    xmp: &XmpSidecarData,
    xmp_mtime_ns: i64,
    now: i64,
    tag_cache: &mut HashMap<String, i64>,
) -> StoreResult<bool> {
    let cur: Option<(String, i64, i64, String, i64)> = tx
        .query_row(
            "SELECT name, star, triage, annotation, xmp_mtime_ns FROM assets WHERE id = ?1",
            params![asset_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()?;
    let Some((old_name, old_star, old_triage, old_annotation, old_xmp_mtime)) = cur else {
        return Ok(false);
    };

    let mut changed = false;
    let final_star = xmp
        .rating
        .map(|r| r.min(5) as i64)
        .unwrap_or(old_star);
    let final_triage = xmp
        .triage
        .map(|t| t.min(2) as i64)
        .unwrap_or(old_triage);
    let final_ann = xmp
        .description
        .as_deref()
        .unwrap_or(&old_annotation);
    let final_name = xmp
        .title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&old_name);

    if final_star != old_star
        || final_triage != old_triage
        || final_ann != old_annotation
        || final_name != old_name
        || (xmp_mtime_ns > 0 && xmp_mtime_ns != old_xmp_mtime)
    {
        let fields_changed = final_star != old_star
            || final_triage != old_triage
            || final_ann != old_annotation
            || final_name != old_name;
        let mut upd = tx.prepare_cached(
            "UPDATE assets SET name = ?1, star = ?2, triage = ?3, annotation = ?4, xmp_mtime_ns = ?5, mtime_ms = CASE WHEN ?6 THEN ?7 ELSE mtime_ms END WHERE id = ?8",
        )?;
        upd.execute(params![
            final_name,
            final_star,
            final_triage,
            final_ann,
            if xmp_mtime_ns > 0 { xmp_mtime_ns } else { old_xmp_mtime },
            fields_changed,
            now,
            asset_id
        ])?;
        if fields_changed {
            changed = true;
        }
    }

    // Collect combined target tags from `dc:subject` and leaf segments of `lr:hierarchicalSubject`
    let mut target_tags: Vec<String> = Vec::new();
    let mut target_lower: HashSet<String> = HashSet::new();
    for raw_tag in &xmp.subjects {
        let trimmed = raw_tag.trim();
        if !trimmed.is_empty() && target_lower.insert(trimmed.to_lowercase()) {
            target_tags.push(trimmed.to_string());
        }
    }
    if let Some(ref lbl) = xmp.label {
        let trimmed = lbl.trim();
        if !trimmed.is_empty() {
            // Preserve xmp:Label in extra_json without overwriting unrelated keys
            let cur_extra: Option<String> = tx
                .query_row(
                    "SELECT extra_json FROM assets WHERE id = ?1",
                    params![asset_id],
                    |r| r.get(0),
                )
                .optional()?
                .flatten();
            let mut obj = cur_extra
                .as_deref()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
                .and_then(|v| v.as_object().cloned())
                .unwrap_or_default();
            if obj.get("xmpLabel").and_then(|v| v.as_str()) != Some(trimmed) {
                obj.insert("xmpLabel".into(), serde_json::Value::String(trimmed.to_string()));
                if let Ok(s) = serde_json::to_string(&serde_json::Value::Object(obj)) {
                    let _ = tx.execute(
                        "UPDATE assets SET extra_json = ?1 WHERE id = ?2",
                        params![s, asset_id],
                    );
                    changed = true;
                }
            }
        }
    }

    // Populate `tag_parents` ontology from `lr:hierarchicalSubject` (`Parent|Child|Leaf`)
    if !xmp.hierarchical_subjects.is_empty() {
        let mut ins_parent = tx.prepare_cached(
            "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
        )?;
        for path_str in &xmp.hierarchical_subjects {
            let segs: Vec<&str> = path_str
                .split('|')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .collect();
            for pair in segs.windows(2) {
                let parent = pair[0];
                let child = pair[1];
                let _ = ins_parent.execute(params![child.to_lowercase(), parent]);
            }
            if let Some(&leaf) = segs.last() {
                if target_lower.insert(leaf.to_lowercase()) {
                    target_tags.push(leaf.to_string());
                }
            }
        }
    }

    if xmp.has_subjects_block || !target_tags.is_empty() {
        let mut existing: HashMap<String, i64> = HashMap::new();
        {
            let mut stmt = tx.prepare_cached(
                "SELECT t.name_lower, t.id FROM asset_tags at JOIN tags t ON t.id = at.tag_id
                 WHERE at.asset_id = ?1 AND at.is_shadow = 0",
            )?;
            let mut rows = stmt.query(params![asset_id])?;
            while let Some(r) = rows.next()? {
                existing.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
            }
        }
        let mut ins_link = tx.prepare_cached(
            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, 0)",
        )?;
        for tag in &target_tags {
            let low = tag.to_lowercase();
            if !existing.contains_key(&low) {
                let tid = ensure_tag_id_cached(tx, tag, now, tag_cache)?;
                if ins_link.execute(params![asset_id, tid])? > 0 {
                    changed = true;
                }
            }
        }
        // Exact tag diff sync when XMP explicitly contains a `dc:subject` block
        if xmp.has_subjects_block {
            let mut del_link = tx.prepare_cached(
                "DELETE FROM asset_tags WHERE asset_id = ?1 AND tag_id = ?2 AND is_shadow = 0",
            )?;
            for (low, tid) in &existing {
                if !target_lower.contains(low) {
                    if del_link.execute(params![asset_id, tid])? > 0 {
                        changed = true;
                    }
                }
            }
        }
    }

    Ok(changed)
}

/// Given an `.xmp` sidecar relative path (`sub/photo.xmp` or `sub/photo.jpg.xmp`),
/// discover any sibling supported asset files in the same directory so incremental
/// reconcile picks up external `.xmp` edits.
fn collect_xmp_sibling_assets(
    root_abs: &Path,
    xmp_rel: &str,
    ignore_globs: &CompiledIgnoreGlobs,
    disk_entries: &mut HashMap<String, DiskEntry>,
    rels_to_load: &mut Vec<String>,
    explicit_xmp_rels: &mut HashSet<String>,
) {
    let parent_rel = rel_parent_dir(xmp_rel).unwrap_or("");
    let xmp_fname = xmp_rel.rsplit('/').next().unwrap_or(xmp_rel);
    let Some(xmp_stem) = Path::new(xmp_fname).file_stem().and_then(|s| s.to_str()) else {
        return;
    };
    if xmp_stem.is_empty() {
        return;
    }
    let parent_abs = if parent_rel.is_empty() {
        root_abs.to_path_buf()
    } else {
        root_abs.join(parent_rel)
    };
    let Ok(rd) = fs::read_dir(&parent_abs) else {
        return;
    };
    for entry in rd.flatten() {
        let Some(fname) = entry.file_name().to_str().map(str::to_string) else {
            continue;
        };
        if fname.eq_ignore_ascii_case(xmp_fname) {
            continue;
        }
        let child_rel = if parent_rel.is_empty() {
            fname.clone()
        } else {
            format!("{parent_rel}/{fname}")
        };
        if is_default_ignored_name(&fname) || ignore_globs.matches(&child_rel, &fname) {
            continue;
        }
        let (c_stem, c_ext) = rel_file_stem_and_ext(&child_rel);
        if !is_supported_inplace_ext(&c_ext) {
            continue;
        }
        // Match both `<file>.xmp` (fname == xmp_stem) and `<stem>.xmp` (c_stem == xmp_stem)
        if !fname.eq_ignore_ascii_case(xmp_stem) && !c_stem.eq_ignore_ascii_case(xmp_stem) {
            continue;
        }
        let cp = entry.path();
        let Ok(ft) = entry.file_type() else { continue };
        if ft.is_file() || (ft.is_symlink() && cp.is_file()) {
            if let Some(de) = stat_disk_entry(&cp, child_rel.clone(), false) {
                rels_to_load.push(child_rel.clone());
                explicit_xmp_rels.insert(child_rel.clone());
                disk_entries.insert(child_rel, de);
            }
        }
    }
}

impl Store {
    /// Open or initialize an In-Place catalog stored strictly out-of-library under
    /// `<state_dir>/inplace/<library_id>/catalog.sqlite` and registered in
    /// `<state_dir>/inplace_registry.json`.
    ///
    /// - Automatically reconnects renamed or moved root directories on the same volume via
    ///   `(volume_uuid, root_ino)` / `(root_dev, root_ino)`.
    /// - If `root_dir` is currently inaccessible/unmounted (e.g. external drive offline) but
    ///   already registered with an existing `catalog.sqlite`, opens in **offline read-only
    ///   preview mode** (`store.is_offline() == true`) without clearing any records!
    /// - NEVER writes any private files into `root_dir`.
    pub fn open_inplace_in_state_dir(
        root_dir: &Path,
        state_dir: &Path,
        opts: &InPlaceOpenOptions,
    ) -> StoreResult<Self> {
        fs::create_dir_all(state_dir)?;
        let mut reg = load_inplace_registry(state_dir);
        let root_accessible = root_dir.is_dir() && fs::read_dir(root_dir).is_ok();

        let matched_idx: Option<usize> = if let Some(ref wanted_id) = opts
            .library_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            reg.roots
                .iter()
                .position(|e| e.library_id == *wanted_id)
                .or_else(|| {
                    find_inplace_registry_entry(&reg, root_dir)
                        .and_then(|m| reg.roots.iter().position(|e| e.library_id == m.library_id))
                })
        } else {
            find_inplace_registry_entry(&reg, root_dir)
                .and_then(|m| reg.roots.iter().position(|e| e.library_id == m.library_id))
        };

        if !root_accessible {
            // L3 Offline volume protection: if already registered and catalog exists, open in offline preview mode!
            let Some(idx) = matched_idx else {
                return Err(StoreError::NotFound(format!(
                    "in-place root directory is not accessible and not registered: {}",
                    root_dir.display()
                )));
            };
            let entry = &reg.roots[idx];
            let db_path = inplace_catalog_path(state_dir, &entry.library_id);
            if !db_path.is_file() {
                return Err(StoreError::NotFound(format!(
                    "in-place catalog missing for offline root {}: {}",
                    root_dir.display(),
                    db_path.display()
                )));
            }
            return Self::open_inplace_offline(&db_path, Path::new(&entry.abs_path));
        }

        let canon_root = fs::canonicalize(root_dir).unwrap_or_else(|_| root_dir.to_path_buf());
        let abs_str = canon_root.to_string_lossy().into_owned();
        let norm_str = norm_path_string(&canon_root);
        let (rdev, rino) = path_dev_ino(&canon_root);
        let vol_uuid = volume_uuid_for_path(&canon_root);
        let now = now_ms();

        let (library_id, is_new) = if let Some(idx) = matched_idx {
            (reg.roots[idx].library_id.clone(), false)
        } else {
            let id = opts
                .library_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(generate_library_id);
            (id, true)
        };

        let db_path = inplace_catalog_path(state_dir, &library_id);
        let effective_globs = opts.ignore_globs.as_deref();
        let effective_xmp = opts.xmp_mode.as_deref();

        let mut store = Self::open_inplace_with_identity(
            &db_path,
            &canon_root,
            Some(&library_id),
            opts.name.as_deref(),
            effective_globs,
            effective_xmp,
            vol_uuid.as_deref(),
        )?;

        // Update registry atomically in STATE_DIR (NEVER in root_dir!)
        let stored_globs: Vec<String> = store
            .in_place_roots()?
            .first()
            .and_then(|r| serde_json::from_str::<Vec<String>>(&r.ignore_globs_json).ok())
            .unwrap_or_default();
        let stored_xmp = store
            .in_place_roots()?
            .first()
            .map(|r| r.xmp_mode.clone());

        if let Some(idx) = matched_idx {
            let e = &mut reg.roots[idx];
            e.abs_path = abs_str;
            e.norm_path = norm_str;
            e.volume_uuid = vol_uuid.or_else(|| e.volume_uuid.clone());
            e.root_dev = rdev;
            e.root_ino = rino;
            if opts.name.as_deref().map(str::trim).is_some_and(|s| !s.is_empty()) {
                e.name = Some(store.name().to_string());
            } else if e.name.is_none() {
                e.name = Some(store.name().to_string());
            }
            if opts.ignore_globs.is_some() {
                e.ignore_globs = stored_globs;
            }
            if opts.xmp_mode.is_some() {
                e.xmp_mode = stored_xmp;
            }
            e.updated_at_ms = now;
        } else {
            reg.roots.push(InPlaceRegistryEntry {
                library_id: store.library_id().to_string(),
                name: Some(store.name().to_string()),
                abs_path: abs_str,
                norm_path: norm_str,
                volume_uuid: vol_uuid,
                root_dev: rdev,
                root_ino: rino,
                ignore_globs: stored_globs,
                xmp_mode: stored_xmp,
                created_at_ms: now,
                updated_at_ms: now,
            });
        }
        save_inplace_registry(state_dir, &reg)?;

        // Optional initial full scan when caller requested it (default false for explicit control
        // when callers inject a richer trove-core probe via `reconcile_paths_with_probe`).
        // Never attempt write-reconciliation when catalog conflict protection locked the store RO.
        if !store.has_sync_conflict()
            && (opts.initial_scan == Some(true) || (is_new && opts.initial_scan == Some(true)))
        {
            let _ = store.reconcile_paths(&[], true)?;
        }

        Ok(store)
    }

    /// Deterministic synchronous reconcile primitive for In-Place libraries using the built-in
    /// lightweight header/8KiB-SHA1 probe.
    pub fn reconcile_paths(
        &mut self,
        changed_paths: &[String],
        full_scan: bool,
    ) -> StoreResult<ReconcileReport> {
        self.reconcile_paths_with_probe(changed_paths, full_scan, basic_file_probe)
    }
}

/// Minimum age (2 seconds) before trusting `prev_mtime_ns == mtime_ns` to skip
/// reparsing a sidecar. Guards against same-tick / coarse-clock filesystem writes
/// (e.g. Linux coarse timer, FAT/HFS 1s granularity, or rapid back-to-back edits)
/// silently bypassing XMP reconciliation.
const XMP_MTIME_RACY_WINDOW_NS: u64 = 2_000_000_000;

fn read_sidecar_with_mtime(asset_path: &Path, prev_mtime_ns: Option<i64>) -> Option<(XmpSidecarData, i64)> {
    let (sp_opt, mtime_ns) = sidecar_mtime_ns_for_asset(asset_path);
    let sp = sp_opt?;
    if let Some(prev) = prev_mtime_ns {
        if prev > 0 && prev == mtime_ns {
            let now_ns = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .ok()
                .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
                .unwrap_or(0);
            let is_racy = now_ns > 0
                && mtime_ns > 0
                && now_ns.abs_diff(mtime_ns) < XMP_MTIME_RACY_WINDOW_NS;
            if !is_racy {
                return None;
            }
        }
    }
    let data = read_xmp_file(&sp).ok().flatten()?;
    Some((data, mtime_ns))
}

struct MoveMatch {
    old_row: AssetRow,
    disk: DiskEntry,
    needs_reprobe: bool,
    was_missing: bool,
    is_l2_relink: bool,
    prefix_sha1: Option<Vec<u8>>,
}

struct ReconcileRootPlan {
    root_id: String,
    root_abs: PathBuf,
    xmp_mode: XmpMode,
    offline: bool,
    empty_noop: bool,
    scanned: usize,
    unchanged: usize,
    skipped_ignored: usize,
    skipped_cloud_evicted: usize,
    fs_dirs: BTreeSet<String>,
    removed_dir_hints: Vec<String>,
    probed_moves: Vec<(MoveMatch, Option<Vec<u8>>, Option<InPlaceFileProbe>, Option<(XmpSidecarData, i64)>)>,
    probed_updates: Vec<(AssetRow, DiskEntry, bool, Option<Vec<u8>>, Option<InPlaceFileProbe>, Option<(XmpSidecarData, i64)>)>,
    probed_new: Vec<(DiskEntry, Option<Vec<u8>>, InPlaceFileProbe, Option<(XmpSidecarData, i64)>)>,
    unchanged_xmp_hits: Vec<(AssetRow, XmpSidecarData, i64)>,
    missing_candidates: HashMap<String, AssetRow>,
    missing_member_rels: Vec<String>,
}

/// Output of Phase 1 (lock-free disk walk + metadata probing) ready for brief write-lock Phase 2 commit.
pub struct ReconcileBatchPlan {
    full_scan: bool,
    started: Instant,
    roots: Vec<ReconcileRootPlan>,
}

fn load_xmp_mtimes_for_ids(conn: &Connection, ids: &[String]) -> HashMap<String, i64> {
    let mut out = HashMap::new();
    for chunk in ids.chunks(250) {
        let placeholders: String = std::iter::repeat_n("?", chunk.len())
            .collect::<Vec<_>>()
            .join(",");
        let sql = format!("SELECT id, xmp_mtime_ns FROM assets WHERE id IN ({placeholders})");
        let Ok(mut stmt) = conn.prepare(&sql) else { continue };
        let dyn_params: Vec<&dyn rusqlite::ToSql> = chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
        if let Ok(mut rows) = stmt.query(rusqlite::params_from_iter(dyn_params)) {
            while let Ok(Some(r)) = rows.next() {
                if let (Ok(id), Ok(mt)) = (r.get::<_, String>(0), r.get::<_, i64>(1)) {
                    out.insert(id, mt);
                }
            }
        };
    }
    out
}

fn prepare_single_root_plan<F>(
    conn: &Connection,
    root: &InPlaceRootRow,
    fallback_root_dir: &Path,
    changed_paths: &[String],
    full_scan: bool,
    probe: &F,
) -> StoreResult<ReconcileRootPlan>
where
    F: Fn(&Path, &str, bool) -> InPlaceFileProbe + Send + Sync,
{
    let root_id = root.root_id.clone();
    let root_abs = fs::canonicalize(&root.abs_path)
        .or_else(|_| fs::canonicalize(fallback_root_dir))
        .unwrap_or_else(|_| PathBuf::from(&root.abs_path));
    let ignore_globs_raw: Vec<String> =
        serde_json::from_str(&root.ignore_globs_json).unwrap_or_default();
    let ignore_globs = CompiledIgnoreGlobs::compile(&ignore_globs_raw);
    let xmp_mode = XmpMode::parse(&root.xmp_mode).unwrap_or(XmpMode::Off);
    let read_xmp = matches!(xmp_mode, XmpMode::Read | XmpMode::ReadWrite);

    let make_offline = || ReconcileRootPlan {
        root_id: root_id.clone(),
        root_abs: root_abs.clone(),
        xmp_mode,
        offline: true,
        empty_noop: false,
        scanned: 0,
        unchanged: 0,
        skipped_ignored: 0,
        skipped_cloud_evicted: 0,
        fs_dirs: BTreeSet::new(),
        removed_dir_hints: Vec::new(),
        probed_moves: Vec::new(),
        probed_updates: Vec::new(),
        probed_new: Vec::new(),
        unchanged_xmp_hits: Vec::new(),
        missing_candidates: HashMap::new(),
        missing_member_rels: Vec::new(),
    };

    // Offline / unmounted volume check (L3 protection: NEVER clear records!)
    let root_readable = root_abs.is_dir() && fs::read_dir(&root_abs).is_ok();
    if !root_readable {
        return Ok(make_offline());
    }
    if let Some(ref stored_vu) = root.volume_uuid {
        if let Some(cur_vu) = volume_uuid_for_path(&root_abs) {
            if &cur_vu != stored_vu {
                let is_empty_dir = fs::read_dir(&root_abs)
                    .map(|mut rd| rd.next().is_none())
                    .unwrap_or(false);
                let existing_count: i64 = conn
                    .query_row(
                        "SELECT COUNT(*) FROM assets WHERE root_id = ?1 AND is_deleted = 0",
                        params![root_id],
                        |r| r.get(0),
                    )
                    .unwrap_or(0);
                if is_empty_dir && existing_count > 0 {
                    return Ok(make_offline());
                }
            }
        }
    }

    let root_norm_str = norm_path_string(&root_abs);
    let mut fs_dirs: BTreeSet<String> = BTreeSet::new();
    let mut disk_entries: HashMap<String, DiskEntry> = HashMap::new();
    let mut skipped_ignored = 0usize;
    let mut skipped_cloud_evicted = 0usize;
    let mut db_by_id: HashMap<String, AssetRow> = HashMap::new();
    let mut db_id_by_rel: HashMap<String, String> = HashMap::new();
    let mut db_member_by_rel: HashMap<String, (String, i64, i64, bool)> = HashMap::new();
    let mut missing_rel_hints: HashSet<String> = HashSet::new();
    let mut explicit_xmp_rels: HashSet<String> = HashSet::new();
    let mut removed_dir_hints: Vec<String> = Vec::new();
    let mut existing_fs_dirs_db: HashSet<String> = HashSet::new();

    {
        let mut stmt = conn
            .prepare_cached("SELECT fs_rel_dir FROM folders WHERE source = 'fs' AND fs_rel_dir IS NOT NULL")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let d: String = r.get(0)?;
            existing_fs_dirs_db.insert(d);
        }
    }

    if full_scan {
        walk_inplace_tree(
            &root_abs,
            "",
            &ignore_globs,
            &mut fs_dirs,
            &mut disk_entries,
            &mut skipped_ignored,
        );
        let sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1");
        let mut stmt = conn.prepare(&sql)?;
        let mut rows = stmt.query(params![root_id])?;
        while let Some(r) = rows.next()? {
            let row = map_asset_row(r)?;
            db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
            db_by_id.insert(row.id.clone(), row);
        }
        if let Ok(mut mstmt) = conn.prepare(
            "SELECT rel_path, parent_asset_id, size_bytes, file_mtime_ns, is_missing
             FROM asset_members WHERE root_id = ?1 AND is_primary = 0",
        ) {
            if let Ok(mut mrows) = mstmt.query(params![root_id]) {
                while let Ok(Some(r)) = mrows.next() {
                    if let (Ok(mrel), Ok(pid), Ok(sz), Ok(mt), Ok(miss)) = (
                        r.get::<_, String>(0),
                        r.get::<_, String>(1),
                        r.get::<_, i64>(2),
                        r.get::<_, i64>(3),
                        r.get::<_, i64>(4),
                    ) {
                        db_member_by_rel.insert(mrel, (pid, sz, mt, miss != 0));
                    }
                }
            }
        }
    } else {
        let mut norm_rels: BTreeSet<String> = BTreeSet::new();
        for raw in changed_paths {
            if let Some(rel) = to_clean_rel_path(raw, &root_abs, &root_norm_str) {
                let logical = normalize_icloud_placeholder_rel(&rel);
                norm_rels.insert(logical);
            }
        }
        if norm_rels.is_empty() {
            return Ok(ReconcileRootPlan {
                root_id,
                root_abs,
                xmp_mode,
                offline: false,
                empty_noop: true,
                scanned: 0,
                unchanged: 0,
                skipped_ignored: 0,
                skipped_cloud_evicted: 0,
                fs_dirs,
                removed_dir_hints,
                probed_moves: Vec::new(),
                probed_updates: Vec::new(),
                probed_new: Vec::new(),
                unchanged_xmp_hits: Vec::new(),
                missing_candidates: HashMap::new(),
                missing_member_rels: Vec::new(),
            });
        }

        let mut dir_prefixes_to_load: Vec<String> = Vec::new();
        let mut rels_to_load: Vec<String> = Vec::new();

        for rel in norm_rels {
            if rel.is_empty() {
                if let Ok(rd) = fs::read_dir(&root_abs) {
                    for entry in rd.flatten() {
                        let Some(fname) = entry.file_name().to_str().map(str::to_string) else {
                            continue;
                        };
                        if let Some(real_name) = crate::parse_icloud_placeholder_name(&fname) {
                            if !is_default_ignored_name(real_name)
                                && !ignore_globs.matches(real_name, real_name)
                            {
                                let (_, ext) = rel_file_stem_and_ext(real_name);
                                if is_supported_inplace_ext(&ext) {
                                    if let Some(de) = stat_icloud_placeholder_entry(
                                        &entry.path(),
                                        root_abs.join(real_name),
                                        real_name.to_string(),
                                    ) {
                                        rels_to_load.push(real_name.to_string());
                                        insert_disk_entry(&mut disk_entries, de);
                                    }
                                }
                            } else {
                                skipped_ignored += 1;
                            }
                            continue;
                        }
                        if is_default_ignored_name(&fname)
                            || ignore_globs.matches(&fname, &fname)
                        {
                            skipped_ignored += 1;
                            continue;
                        }
                        let Ok(ft) = entry.file_type() else { continue };
                        let p = entry.path();
                        if ft.is_dir() && !ft.is_symlink() {
                            if is_skipped_bundle_dir(&p) {
                                skipped_ignored += 1;
                            } else if is_asset_package_dir(&p) {
                                if let Some(de) = stat_disk_entry(&p, fname.clone(), true) {
                                    rels_to_load.push(fname.clone());
                                    insert_disk_entry(&mut disk_entries, de);
                                }
                            } else {
                                fs_dirs.insert(fname.clone());
                                if !existing_fs_dirs_db.contains(&fname) {
                                    walk_inplace_tree(
                                        &root_abs,
                                        &fname,
                                        &ignore_globs,
                                        &mut fs_dirs,
                                        &mut disk_entries,
                                        &mut skipped_ignored,
                                    );
                                }
                            }
                        } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                            let (_, ext) = rel_file_stem_and_ext(&fname);
                            if is_supported_inplace_ext(&ext) {
                                if let Some(de) = stat_disk_entry(&p, fname.clone(), false) {
                                    rels_to_load.push(fname.clone());
                                    insert_disk_entry(&mut disk_entries, de);
                                }
                            }
                        }
                    }
                }
                continue;
            }

            if is_rel_path_ignored(&rel, &ignore_globs) {
                skipped_ignored += 1;
                continue;
            }

            let abs = root_abs.join(&rel);
            match fs::symlink_metadata(&abs) {
                Ok(smd) => {
                    let is_dir = smd.file_type().is_dir() && !smd.file_type().is_symlink();
                    let is_file = smd.file_type().is_file()
                        || (smd.file_type().is_symlink() && abs.is_file());
                    if is_dir {
                        if is_skipped_bundle_dir(&abs) {
                            skipped_ignored += 1;
                            continue;
                        }
                        if is_asset_package_dir(&abs) {
                            if let Some(de) = stat_disk_entry(&abs, rel.clone(), true) {
                                rels_to_load.push(rel.clone());
                                insert_disk_entry(&mut disk_entries, de);
                            }
                        } else {
                            fs_dirs.insert(rel.clone());
                            dir_prefixes_to_load.push(rel.clone());
                            if !existing_fs_dirs_db.contains(&rel) {
                                walk_inplace_tree(
                                    &root_abs,
                                    &rel,
                                    &ignore_globs,
                                    &mut fs_dirs,
                                    &mut disk_entries,
                                    &mut skipped_ignored,
                                );
                            } else if let Ok(rd) = fs::read_dir(&abs) {
                                for entry in rd.flatten() {
                                    let Some(fname) =
                                        entry.file_name().to_str().map(str::to_string)
                                    else {
                                        continue;
                                    };
                                    if let Some(real_name) =
                                        crate::parse_icloud_placeholder_name(&fname)
                                    {
                                        let child_rel = format!("{rel}/{real_name}");
                                        if !is_default_ignored_name(real_name)
                                            && !ignore_globs.matches(&child_rel, real_name)
                                        {
                                            let (_, ext) = rel_file_stem_and_ext(&child_rel);
                                            if is_supported_inplace_ext(&ext) {
                                                if let Some(de) = stat_icloud_placeholder_entry(
                                                    &entry.path(),
                                                    root_abs.join(&child_rel),
                                                    child_rel.clone(),
                                                ) {
                                                    rels_to_load.push(child_rel);
                                                    insert_disk_entry(&mut disk_entries, de);
                                                }
                                            }
                                        } else {
                                            skipped_ignored += 1;
                                        }
                                        continue;
                                    }
                                    let child_rel = format!("{rel}/{fname}");
                                    if is_default_ignored_name(&fname)
                                        || ignore_globs.matches(&child_rel, &fname)
                                    {
                                        skipped_ignored += 1;
                                        continue;
                                    }
                                    let Ok(ft) = entry.file_type() else { continue };
                                    let cp = entry.path();
                                    if ft.is_dir() && !ft.is_symlink() {
                                        if is_skipped_bundle_dir(&cp) {
                                            skipped_ignored += 1;
                                        } else if is_asset_package_dir(&cp) {
                                            if let Some(de) =
                                                stat_disk_entry(&cp, child_rel.clone(), true)
                                            {
                                                rels_to_load.push(child_rel.clone());
                                                insert_disk_entry(&mut disk_entries, de);
                                            }
                                        } else {
                                            fs_dirs.insert(child_rel.clone());
                                            if !existing_fs_dirs_db.contains(&child_rel) {
                                                walk_inplace_tree(
                                                    &root_abs,
                                                    &child_rel,
                                                    &ignore_globs,
                                                    &mut fs_dirs,
                                                    &mut disk_entries,
                                                    &mut skipped_ignored,
                                                );
                                            }
                                        }
                                    } else if ft.is_file() || (ft.is_symlink() && cp.is_file()) {
                                        let (_, ext) = rel_file_stem_and_ext(&child_rel);
                                        if is_supported_inplace_ext(&ext) {
                                            if let Some(de) =
                                                stat_disk_entry(&cp, child_rel.clone(), false)
                                            {
                                                rels_to_load.push(child_rel.clone());
                                                insert_disk_entry(&mut disk_entries, de);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else if is_file {
                        let (_, ext) = rel_file_stem_and_ext(&rel);
                        if is_supported_inplace_ext(&ext) {
                            if let Some(de) = stat_disk_entry(&abs, rel.clone(), false) {
                                rels_to_load.push(rel.clone());
                                insert_disk_entry(&mut disk_entries, de);
                            }
                        } else if read_xmp && ext == "xmp" {
                            collect_xmp_sibling_assets(
                                &root_abs,
                                &rel,
                                &ignore_globs,
                                &mut disk_entries,
                                &mut rels_to_load,
                                &mut explicit_xmp_rels,
                            );
                        }
                    }
                }
                Err(_) => {
                    // Check for legacy iCloud Drive `.<name>.icloud` placeholder before marking missing!
                    let mut handled_evicted = false;
                    if let Some(ph) = crate::icloud_placeholder_path_for(&abs) {
                        if ph.is_file() {
                            let (_, ext) = rel_file_stem_and_ext(&rel);
                            if is_supported_inplace_ext(&ext) {
                                if let Some(de) =
                                    stat_icloud_placeholder_entry(&ph, abs.clone(), rel.clone())
                                {
                                    rels_to_load.push(rel.clone());
                                    insert_disk_entry(&mut disk_entries, de);
                                    handled_evicted = true;
                                }
                            }
                        }
                    }
                    if !handled_evicted {
                        missing_rel_hints.insert(rel.clone());
                        rels_to_load.push(rel.clone());
                        if existing_fs_dirs_db.contains(&rel)
                            || existing_fs_dirs_db
                                .iter()
                                .any(|d| d.starts_with(&format!("{rel}/")))
                        {
                            dir_prefixes_to_load.push(rel.clone());
                            removed_dir_hints.push(rel);
                        }
                    }
                }
            }
        }

        for rel in disk_entries.keys() {
            rels_to_load.push(rel.clone());
        }
        rels_to_load.sort();
        rels_to_load.dedup();

        // Indexed lookup 1: exact `rel_path` matches
        for chunk in rels_to_load.chunks(250) {
            let placeholders: String = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND rel_path IN ({placeholders})"
            );
            let mut stmt = conn.prepare(&sql)?;
            let mut dyn_params: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
            dyn_params.push(&root_id);
            for s in chunk {
                dyn_params.push(s);
            }
            let mut rows = stmt.query(rusqlite::params_from_iter(dyn_params))?;
            while let Some(r) = rows.next()? {
                let row = map_asset_row(r)?;
                db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                db_by_id.insert(row.id.clone(), row);
            }
            let msql = format!(
                "SELECT rel_path, parent_asset_id, size_bytes, file_mtime_ns, is_missing \
                 FROM asset_members WHERE root_id = ?1 AND is_primary = 0 AND rel_path IN ({placeholders})"
            );
            if let Ok(mut mstmt) = conn.prepare(&msql) {
                let mut mdyn: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
                mdyn.push(&root_id);
                for s in chunk {
                    mdyn.push(s);
                }
                if let Ok(mut mrows) = mstmt.query(rusqlite::params_from_iter(mdyn)) {
                    while let Ok(Some(r)) = mrows.next() {
                        if let (Ok(mrel), Ok(pid), Ok(sz), Ok(mt), Ok(miss)) = (
                            r.get::<_, String>(0),
                            r.get::<_, String>(1),
                            r.get::<_, i64>(2),
                            r.get::<_, i64>(3),
                            r.get::<_, i64>(4),
                        ) {
                            db_member_by_rel.insert(mrel, (pid, sz, mt, miss != 0));
                        }
                    }
                }
            }
        }

        // Indexed lookup 2: directory prefix range scan
        if !dir_prefixes_to_load.is_empty() {
            dir_prefixes_to_load.sort();
            dir_prefixes_to_load.dedup();
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND rel_path >= ?2 AND rel_path < ?3"
            );
            let mut stmt = conn.prepare(&sql)?;
            for drel in &dir_prefixes_to_load {
                let (lo, hi) = dir_prefix_bounds(drel);
                let mut rows = stmt.query(params![root_id, lo, hi])?;
                while let Some(r) = rows.next()? {
                    let row = map_asset_row(r)?;
                    if !disk_entries.contains_key(&row.rel_path) {
                        let check_abs = root_abs.join(&row.rel_path);
                        if !check_abs.exists() && !crate::is_cloud_evicted_path(&check_abs) {
                            missing_rel_hints.insert(row.rel_path.clone());
                        }
                    }
                    db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                    db_by_id.insert(row.id.clone(), row);
                }
            }
        }

        // Indexed lookup 3: L1 `(fs_dev, fs_ino)` move/swap detection
        {
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND fs_dev = ?2 AND fs_ino = ?3"
            );
            let mut stmt = conn.prepare_cached(&sql)?;
            for (rel, de) in &disk_entries {
                let already_same_ino = db_id_by_rel
                    .get(rel)
                    .and_then(|aid| db_by_id.get(aid))
                    .is_some_and(|r| r.fs_dev == de.fs_dev && r.fs_ino == de.fs_ino);
                if already_same_ino {
                    continue;
                }
                if let (Some(dev), Some(ino)) = (de.fs_dev, de.fs_ino) {
                    let mut rows = stmt.query(params![root_id, dev, ino])?;
                    while let Some(r) = rows.next()? {
                        let row = map_asset_row(r)?;
                        if !db_by_id.contains_key(&row.id) {
                            let old_still_same_ino = fs::metadata(root_abs.join(&row.rel_path))
                                .ok()
                                .map(|md| {
                                    #[cfg(unix)]
                                    {
                                        use std::os::unix::fs::MetadataExt;
                                        Some(md.dev() as i64) == row.fs_dev
                                            && Some(md.ino() as i64) == row.fs_ino
                                    }
                                    #[cfg(not(unix))]
                                    {
                                        let _ = md;
                                        false
                                    }
                                })
                                .unwrap_or(false);
                            if !old_still_same_ino {
                                missing_rel_hints.insert(row.rel_path.clone());
                                db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                                db_by_id.insert(row.id.clone(), row);
                            }
                        }
                    }
                }
            }
        }
    }

    let scanned = disk_entries.len();

    // 4A. Exact (rel_path + same fs_dev/fs_ino) matches first
    let mut unchanged = 0usize;
    let mut unchanged_for_xmp: Vec<(AssetRow, PathBuf)> = Vec::new();
    let mut to_update_same_path: Vec<(AssetRow, DiskEntry, bool)> = Vec::new();
    let mut remaining_disk: Vec<DiskEntry> = Vec::new();
    let mut matched_db_ids: HashSet<String> = HashSet::new();
    let mut matched_member_rels: HashSet<String> = HashSet::new();

    for (rel, de) in disk_entries {
        if let Some(aid) = db_id_by_rel.get(&rel) {
            let old = db_by_id.get(aid).unwrap();
            if de.is_cloud_evicted {
                // Present-but-evicted on iCloud Drive: NEVER mark missing and NEVER open for probing!
                matched_db_ids.insert(aid.clone());
                skipped_cloud_evicted += 1;
                if !old.is_missing {
                    unchanged += 1;
                } else {
                    to_update_same_path.push((old.clone(), de, true));
                }
                continue;
            }
            let same_ino = old.fs_dev.is_some()
                && old.fs_ino.is_some()
                && old.fs_dev == de.fs_dev
                && old.fs_ino == de.fs_ino;
            if same_ino {
                matched_db_ids.insert(aid.clone());
                let same_stat =
                    old.size_bytes == de.size_bytes && old.file_mtime_ns == de.file_mtime_ns;
                if same_stat && !old.is_missing {
                    unchanged += 1;
                    if read_xmp {
                        unchanged_for_xmp.push((old.clone(), de.abs_path));
                    }
                } else {
                    to_update_same_path.push((old.clone(), de, old.is_missing));
                }
                continue;
            }
        } else if let Some((_, mem_sz, mem_mt, mem_missing)) = db_member_by_rel.get(&rel) {
            matched_member_rels.insert(rel.clone());
            if de.is_cloud_evicted {
                skipped_cloud_evicted += 1;
                if !*mem_missing {
                    unchanged += 1;
                    continue;
                }
            } else if !*mem_missing && *mem_sz == de.size_bytes && *mem_mt == de.file_mtime_ns {
                unchanged += 1;
                continue;
            }
        }
        remaining_disk.push(de);
    }

    let mut missing_member_rels: Vec<String> = Vec::new();
    for (mrel, (_, _, _, was_missing)) in &db_member_by_rel {
        if !matched_member_rels.contains(mrel)
            && !*was_missing
            && (full_scan || missing_rel_hints.contains(mrel))
        {
            missing_member_rels.push(mrel.clone());
        }
    }

    // O(1) HashSet replaces O(M*K) linear scan for path_changed_ino!
    let remaining_disk_rels: HashSet<&str> = remaining_disk
        .iter()
        .map(|de| de.rel_path.as_str())
        .collect();
    let mut candidate_db_rows: HashMap<String, AssetRow> = HashMap::new();
    for (aid, row) in &db_by_id {
        if matched_db_ids.contains(aid) {
            continue;
        }
        let path_changed_ino = remaining_disk_rels.contains(row.rel_path.as_str());
        if full_scan || missing_rel_hints.contains(&row.rel_path) || path_changed_ino {
            candidate_db_rows.insert(aid.clone(), row.clone());
        }
    }

    // 4B. L1 Same-Volume Move / Rename / Chain-Swap matching
    let mut dev_ino_to_db: HashMap<(i64, i64), Vec<String>> = HashMap::new();
    for (aid, row) in &candidate_db_rows {
        if let (Some(d), Some(i)) = (row.fs_dev, row.fs_ino) {
            dev_ino_to_db.entry((d, i)).or_default().push(aid.clone());
        }
    }

    let mut moves: Vec<MoveMatch> = Vec::new();
    let mut after_l1_disk: Vec<DiskEntry> = Vec::new();

    for de in remaining_disk {
        let matched_aid = if let (Some(d), Some(i)) = (de.fs_dev, de.fs_ino) {
            dev_ino_to_db
                .get(&(d, i))
                .and_then(|ids| if ids.len() == 1 { Some(ids[0].clone()) } else { None })
                .filter(|aid| candidate_db_rows.contains_key(aid))
        } else {
            None
        };

        if let Some(aid) = matched_aid {
            let old_row = candidate_db_rows.remove(&aid).unwrap();
            matched_db_ids.insert(aid);
            let needs_reprobe = old_row.size_bytes != de.size_bytes
                || old_row.file_mtime_ns != de.file_mtime_ns;
            let was_missing = old_row.is_missing;
            moves.push(MoveMatch {
                old_row,
                disk: de,
                needs_reprobe,
                was_missing,
                is_l2_relink: false,
                prefix_sha1: None,
            });
        } else {
            after_l1_disk.push(de);
        }
    }

    // 4C. Atomic-save inode swap at same `rel_path`
    let mut after_atomic_disk: Vec<DiskEntry> = Vec::new();
    for de in after_l1_disk {
        if let Some(aid) = db_id_by_rel.get(&de.rel_path) {
            if let Some(old_row) = candidate_db_rows.remove(aid) {
                matched_db_ids.insert(aid.clone());
                let was_missing = old_row.is_missing;
                to_update_same_path.push((old_row, de, was_missing));
                continue;
            }
        }
        after_atomic_disk.push(de);
    }

    let mut missing_candidates = candidate_db_rows;

    // 6. Compute 8 KiB prefix SHA-1 in parallel (skip packages and cloud-evicted items!)
    let disk_with_prefix: Vec<(DiskEntry, Option<Vec<u8>>)> = if after_atomic_disk.len() >= 4 {
        after_atomic_disk
            .into_par_iter()
            .map(|de| {
                let pref = if de.is_package || de.is_cloud_evicted {
                    None
                } else {
                    prefix_sha1_8kb(&de.abs_path).ok().map(|b| b.to_vec())
                };
                (de, pref)
            })
            .collect()
    } else {
        after_atomic_disk
            .into_iter()
            .map(|de| {
                let pref = if de.is_package || de.is_cloud_evicted {
                    None
                } else {
                    prefix_sha1_8kb(&de.abs_path).ok().map(|b| b.to_vec())
                };
                (de, pref)
            })
            .collect()
    };

    // 7. L2 Cross-Volume Move matching
    if !full_scan && !disk_with_prefix.is_empty() {
        let sql = format!(
            "SELECT {ASSET_SELECT_COLS} FROM assets \
             WHERE root_id = ?1 AND is_missing = 1 AND size_bytes = ?2 AND content_prefix_sha1 = ?3"
        );
        let mut stmt = conn.prepare_cached(&sql)?;
        for (de, pref_opt) in &disk_with_prefix {
            if de.size_bytes <= 0 {
                continue;
            }
            let Some(ref pref) = pref_opt else { continue };
            let mut rows = stmt.query(params![root_id, de.size_bytes, pref])?;
            while let Some(r) = rows.next()? {
                let row = map_asset_row(r)?;
                let old_abs = root_abs.join(&row.rel_path);
                if !matched_db_ids.contains(&row.id)
                    && !missing_candidates.contains_key(&row.id)
                    && !old_abs.exists()
                    && !crate::is_cloud_evicted_path(&old_abs)
                {
                    missing_candidates.insert(row.id.clone(), row);
                }
            }
        }
    }

    let mut l2_missing_map: HashMap<(i64, Vec<u8>), Vec<String>> = HashMap::new();
    for (aid, row) in &missing_candidates {
        if row.size_bytes > 0 {
            if let Some(ref pref) = row.content_prefix_sha1 {
                if pref.len() == 20 {
                    l2_missing_map
                        .entry((row.size_bytes, pref.clone()))
                        .or_default()
                        .push(aid.clone());
                }
            }
        }
    }

    let mut l2_new_counts: HashMap<(i64, Vec<u8>), usize> = HashMap::new();
    for (de, pref_opt) in &disk_with_prefix {
        if de.size_bytes > 0 {
            if let Some(ref pref) = pref_opt {
                *l2_new_counts.entry((de.size_bytes, pref.clone())).or_insert(0) += 1;
            }
        }
    }

    let mut truly_new: Vec<(DiskEntry, Option<Vec<u8>>)> = Vec::new();
    for (de, pref_opt) in disk_with_prefix {
        let mut l2_matched = None;
        if de.size_bytes > 0 {
            if let Some(ref pref) = pref_opt {
                let key = (de.size_bytes, pref.clone());
                if l2_new_counts.get(&key).copied() == Some(1) {
                    if let Some(aids) = l2_missing_map.get(&key) {
                        if aids.len() == 1 && missing_candidates.contains_key(&aids[0]) {
                            l2_matched = Some(aids[0].clone());
                        }
                    }
                }
            }
        }
        if let Some(aid) = l2_matched {
            let old_row = missing_candidates.remove(&aid).unwrap();
            let was_missing = old_row.is_missing;
            moves.push(MoveMatch {
                old_row,
                disk: de,
                needs_reprobe: false,
                was_missing,
                is_l2_relink: true,
                prefix_sha1: pref_opt,
            });
        } else {
            truly_new.push((de, pref_opt));
        }
    }

    // Load cached `xmp_mtime_ns` ONLY for `unchanged_for_xmp` so unchanged sidecars skip XML parse!
    let xmp_mtimes: HashMap<String, i64> = if read_xmp && !unchanged_for_xmp.is_empty() {
        let ids: Vec<String> = unchanged_for_xmp.iter().map(|(o, _)| o.id.clone()).collect();
        load_xmp_mtimes_for_ids(conn, &ids)
    } else {
        HashMap::new()
    };

    // 8. Off-lock parallel probing (strictly skip byte reads for cloud-evicted files!)
    let evicted_new_count = truly_new.iter().filter(|(de, _)| de.is_cloud_evicted).count();
    skipped_cloud_evicted += evicted_new_count;
    let probed_updates = if to_update_same_path.len() >= 4 {
        to_update_same_path
            .into_par_iter()
            .map(|(old, de, was_missing)| {
                let content_changed = !de.is_cloud_evicted
                    && (old.fs_ino != de.fs_ino
                        || old.size_bytes != de.size_bytes
                        || old.file_mtime_ns != de.file_mtime_ns);
                let pref = if content_changed && !de.is_package {
                    prefix_sha1_8kb(&de.abs_path).ok().map(|b| b.to_vec())
                } else {
                    old.content_prefix_sha1.clone()
                };
                let pr = if content_changed {
                    Some(probe(&de.abs_path, &de.ext, de.is_package))
                } else {
                    None
                };
                let xmp = if read_xmp {
                    read_sidecar_with_mtime(&de.abs_path, None)
                } else {
                    None
                };
                (old, de, was_missing, pref, pr, xmp)
            })
            .collect()
    } else {
        to_update_same_path
            .into_iter()
            .map(|(old, de, was_missing)| {
                let content_changed = !de.is_cloud_evicted
                    && (old.fs_ino != de.fs_ino
                        || old.size_bytes != de.size_bytes
                        || old.file_mtime_ns != de.file_mtime_ns);
                let pref = if content_changed && !de.is_package {
                    prefix_sha1_8kb(&de.abs_path).ok().map(|b| b.to_vec())
                } else {
                    old.content_prefix_sha1.clone()
                };
                let pr = if content_changed {
                    Some(probe(&de.abs_path, &de.ext, de.is_package))
                } else {
                    None
                };
                let xmp = if read_xmp {
                    read_sidecar_with_mtime(&de.abs_path, None)
                } else {
                    None
                };
                (old, de, was_missing, pref, pr, xmp)
            })
            .collect()
    };

    let probed_moves = if moves.iter().filter(|m| m.needs_reprobe).count() >= 4 {
        moves
            .into_par_iter()
            .map(|m| {
                let should_probe = m.needs_reprobe && !m.disk.is_cloud_evicted;
                let pref = if should_probe && !m.disk.is_package {
                    prefix_sha1_8kb(&m.disk.abs_path).ok().map(|b| b.to_vec())
                } else {
                    m.prefix_sha1
                        .clone()
                        .or_else(|| m.old_row.content_prefix_sha1.clone())
                };
                let pr = if should_probe {
                    Some(probe(&m.disk.abs_path, &m.disk.ext, m.disk.is_package))
                } else {
                    None
                };
                let xmp = if read_xmp {
                    read_sidecar_with_mtime(&m.disk.abs_path, None)
                } else {
                    None
                };
                (m, pref, pr, xmp)
            })
            .collect()
    } else {
        moves
            .into_iter()
            .map(|m| {
                let should_probe = m.needs_reprobe && !m.disk.is_cloud_evicted;
                let pref = if should_probe && !m.disk.is_package {
                    prefix_sha1_8kb(&m.disk.abs_path).ok().map(|b| b.to_vec())
                } else {
                    m.prefix_sha1
                        .clone()
                        .or_else(|| m.old_row.content_prefix_sha1.clone())
                };
                let pr = if should_probe {
                    Some(probe(&m.disk.abs_path, &m.disk.ext, m.disk.is_package))
                } else {
                    None
                };
                let xmp = if read_xmp {
                    read_sidecar_with_mtime(&m.disk.abs_path, None)
                } else {
                    None
                };
                (m, pref, pr, xmp)
            })
            .collect()
    };

    let probed_new = if truly_new.len() >= 4 {
        truly_new
            .into_par_iter()
            .map(|(de, pref)| {
                let pr = if de.is_cloud_evicted {
                    InPlaceFileProbe {
                        mime: guess_mime_from_ext(&de.ext),
                        ..Default::default()
                    }
                } else {
                    probe(&de.abs_path, &de.ext, de.is_package)
                };
                let xmp = if read_xmp {
                    read_sidecar_with_mtime(&de.abs_path, None)
                } else {
                    None
                };
                (de, pref, pr, xmp)
            })
            .collect()
    } else {
        truly_new
            .into_iter()
            .map(|(de, pref)| {
                let pr = if de.is_cloud_evicted {
                    InPlaceFileProbe {
                        mime: guess_mime_from_ext(&de.ext),
                        ..Default::default()
                    }
                } else {
                    probe(&de.abs_path, &de.ext, de.is_package)
                };
                let xmp = if read_xmp {
                    read_sidecar_with_mtime(&de.abs_path, None)
                } else {
                    None
                };
                (de, pref, pr, xmp)
            })
            .collect()
    };

    // Incremental `xmp_mtime_ns` skip: only parse sidecar XML when sidecar mtime changed,
    // bypassing the skip for explicitly dirty `.xmp` paths and within the racy-mtime window.
    let unchanged_xmp_hits: Vec<(AssetRow, XmpSidecarData, i64)> =
        if !read_xmp || unchanged_for_xmp.is_empty() {
            Vec::new()
        } else if unchanged_for_xmp.len() >= 16 {
            unchanged_for_xmp
                .into_par_iter()
                .filter_map(|(old, abs)| {
                    let prev_mt = if explicit_xmp_rels.contains(&old.rel_path) {
                        None
                    } else {
                        xmp_mtimes.get(&old.id).copied()
                    };
                    read_sidecar_with_mtime(&abs, prev_mt).map(|(d, mt)| (old, d, mt))
                })
                .collect()
        } else {
            unchanged_for_xmp
                .into_iter()
                .filter_map(|(old, abs)| {
                    let prev_mt = if explicit_xmp_rels.contains(&old.rel_path) {
                        None
                    } else {
                        xmp_mtimes.get(&old.id).copied()
                    };
                    read_sidecar_with_mtime(&abs, prev_mt).map(|(d, mt)| (old, d, mt))
                })
                .collect()
        };

    Ok(ReconcileRootPlan {
        root_id,
        root_abs,
        xmp_mode,
        offline: false,
        empty_noop: false,
        scanned,
        unchanged,
        skipped_ignored,
        skipped_cloud_evicted,
        fs_dirs,
        removed_dir_hints,
        probed_moves,
        probed_updates,
        probed_new,
        unchanged_xmp_hits,
        missing_candidates,
        missing_member_rels,
    })
}

fn load_roots_from_conn(
    conn: &Connection,
    fallback_root_dir: &Path,
    fallback_name: &str,
) -> StoreResult<Vec<InPlaceRootRow>> {
    let mut stmt = conn.prepare(
        "SELECT root_id, label, abs_path, volume_uuid, root_dev, root_ino, ignore_globs_json, xmp_mode \
         FROM in_place_roots ORDER BY root_id",
    )?;
    let mut roots: Vec<InPlaceRootRow> = stmt
        .query_map([], |r| {
            Ok(InPlaceRootRow {
                root_id: r.get(0)?,
                label: r.get(1)?,
                abs_path: r.get(2)?,
                volume_uuid: r.get(3)?,
                root_dev: r.get(4)?,
                root_ino: r.get(5)?,
                ignore_globs_json: r.get(6)?,
                xmp_mode: r.get(7)?,
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    if roots.is_empty() {
        roots.push(InPlaceRootRow {
            root_id: "rt_primary".to_string(),
            label: fallback_name.to_string(),
            abs_path: fallback_root_dir.to_string_lossy().into_owned(),
            volume_uuid: None,
            root_dev: None,
            root_ino: None,
            ignore_globs_json: "[]".to_string(),
            xmp_mode: "off".to_string(),
        });
    }
    Ok(roots)
}

/// Phase 1 (100% lock-free wrt `Library` RwLock & `Store` mutex): opens a short-lived read-only
/// SQLite snapshot on `db_path`, walks ALL mounted `in_place_roots`, computes 8KB prefix SHA-1,
/// and runs parallel `probe()` & incremental XMP parsing before returning a `ReconcileBatchPlan`
/// for Phase 2 brief write-lock commit.
pub fn reconcile_prepare_lockfree<F>(
    db_path: &Path,
    fallback_root_dir: &Path,
    fallback_name: &str,
    changed_paths: &[String],
    full_scan: bool,
    probe: F,
) -> StoreResult<ReconcileBatchPlan>
where
    F: Fn(&Path, &str, bool) -> InPlaceFileProbe + Send + Sync,
{
    let started = Instant::now();
    let ro_conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let _ = ro_conn.execute_batch("PRAGMA busy_timeout = 5000; PRAGMA query_only = ON;");
    if crate::apple_photos::is_apple_photos_conn(&ro_conn) {
        return Ok(ReconcileBatchPlan {
            full_scan,
            started,
            roots: Vec::new(),
        });
    }
    let roots = load_roots_from_conn(&ro_conn, fallback_root_dir, fallback_name)?;
    let mut plans = Vec::with_capacity(roots.len());
    for root in &roots {
        plans.push(prepare_single_root_plan(
            &ro_conn,
            root,
            fallback_root_dir,
            changed_paths,
            full_scan,
            &probe,
        )?);
    }
    drop(ro_conn);
    Ok(ReconcileBatchPlan {
        full_scan,
        started,
        roots: plans,
    })
}

fn merge_probed_asset_fields(
    old: &AssetRow,
    pr_opt: Option<&InPlaceFileProbe>,
) -> (Option<f64>, Option<f64>, Option<f64>, Option<i64>, Option<String>, Option<String>) {
    if let Some(pr) = pr_opt {
        (
            pr.width.or(old.width),
            pr.height.or(old.height),
            pr.duration_sec.or(old.duration_sec),
            pr.dominant_rgb.or(old.dominant_rgb),
            pr.palettes_json.clone().or_else(|| old.palettes_json.clone()),
            pr.mime.clone().or_else(|| old.mime.clone()),
        )
    } else {
        (
            old.width,
            old.height,
            old.duration_sec,
            old.dominant_rgb,
            old.palettes_json.clone(),
            old.mime.clone(),
        )
    }
}

#[allow(clippy::too_many_arguments)]
fn apply_probed_enrichment_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    de: &DiskEntry,
    pr_opt: Option<InPlaceFileProbe>,
    xmp_opt: Option<&(XmpSidecarData, i64)>,
    now: i64,
    xmp_tag_cache: &mut HashMap<String, i64>,
    new_compound_hints: &mut HashMap<String, CompoundHint>,
    mut touched_parent_dirs: Option<&mut BTreeSet<String>>,
) -> StoreResult<()> {
    if let Some(pr) = pr_opt {
        write_probe_v2_ext_in_tx(tx, asset_id, &de.ext, &pr)?;
        if let Some(hint) = pr.compound_hint {
            if let Some(dirs) = touched_parent_dirs.as_mut() {
                let (dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                dirs.insert(dir_rel);
            }
            new_compound_hints.insert(asset_id.to_string(), hint);
        }
        if let Some(mut exif) = pr.exif {
            exif.asset_id = asset_id.to_string();
            write_asset_exif(tx, &exif)?;
        }
        if let Some(mut ai) = pr.ai_meta {
            ai.asset_id = asset_id.to_string();
            write_asset_ai_meta(tx, &ai)?;
        }
    }
    if let Some((xmp, xmt)) = xmp_opt {
        let _ = apply_xmp_sidecar_in_tx(tx, asset_id, xmp, *xmt, now, xmp_tag_cache)?;
    }
    Ok(())
}

fn write_probe_v2_ext_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    ext: &str,
    pr: &InPlaceFileProbe,
) -> StoreResult<()> {
    let ext_l = trove_types::norm_ext(ext);
    let cls = trove_types::classify_ext_v3(&ext_l);
    let has_v3_override = pr.v3_domain != 0;
    let domain = if has_v3_override {
        pr.v3_domain
    } else {
        cls.domain as u8
    };
    let subtype = if pr.v3_subtype != 0 {
        pr.v3_subtype
    } else {
        cls.subtype as u8
    };
    let card_grammar = if has_v3_override {
        pr.v3_card_grammar
    } else {
        cls.card_grammar as u8
    };
    let traits = if has_v3_override {
        pr.v3_traits | (pr.media_flags as u64)
    } else {
        cls.default_traits | pr.v3_traits | (pr.media_flags as u64)
    };
    let mflags = (traits & 0xFFFF_FFFF) as u32;
    let mut stmt = tx.prepare_cached(
        "UPDATE assets SET
            media_flags = CASE WHEN ?10 != 0 THEN (media_flags & 3221225472) | ?1 ELSE media_flags | ?1 END,
            frame_count = ?2,
            raw_preview_offset = ?3,
            raw_preview_len = ?4,
            color_profile = ?5,
            domain = CASE WHEN ?10 != 0 OR domain = 0 THEN ?6 ELSE domain END,
            subtype = CASE WHEN ?10 != 0 OR subtype = 0 THEN ?7 ELSE subtype END,
            card_grammar = CASE WHEN ?10 != 0 OR card_grammar = 0 THEN ?8 ELSE card_grammar END,
            traits = CASE WHEN ?10 != 0 THEN (traits & 4611686019501129728) | ?9 ELSE traits | ?9 END
         WHERE id = ?11",
    )?;
    stmt.execute(params![
        mflags as i64,
        pr.frame_count.max(1) as i64,
        pr.raw_preview_offset,
        pr.raw_preview_len,
        pr.color_profile,
        domain as i64,
        subtype as i64,
        card_grammar as i64,
        traits as i64,
        i64::from(has_v3_override),
        asset_id,
    ])?;
    let now = now_ms();
    if let Some(ref dm) = pr.domain_meta {
        upsert_domain_meta_in_tx(tx, asset_id, dm, now)?;
    }
    if let Some(ref wf) = pr.audio_waveform {
        upsert_audio_waveform_in_tx(tx, asset_id, wf, now)?;
    }
    if !pr.text_segments.is_empty() {
        crate::compound_reconcile::upsert_text_segments_in_tx(tx, asset_id, &pr.text_segments, now)?;
    } else if let Some(ref txt) = pr.extracted_text {
        let kind = pr.text_source_kind.as_deref().unwrap_or_else(|| {
            if domain == trove_types::AssetDomain::TextCode as u8 {
                "code"
            } else {
                "body"
            }
        });
        upsert_text_content_in_tx(tx, asset_id, kind, txt, now)?;
    }
    Ok(())
}

impl Store {
    /// Phase 2 (brief write lock): atomically commits a pre-probed `ReconcileBatchPlan` across all
    /// `in_place_roots` in a single SQLite `IMMEDIATE` transaction + activates FTS5 if threshold reached.
    pub fn reconcile_commit_plan(&mut self, plan: ReconcileBatchPlan) -> StoreResult<ReconcileReport> {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "reconcile_commit_plan is only valid for In-Place libraries".into(),
            ));
        }
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let full_scan = plan.full_scan;
        let started = plan.started;

        if crate::apple_photos::is_apple_photos_conn(&self.conn) {
            self.offline = false;
            return Ok(ReconcileReport {
                offline: false,
                full_scan,
                elapsed_ms: started.elapsed().as_millis() as u64,
                ..Default::default()
            });
        }

        let any_online = plan.roots.iter().any(|r| !r.offline);
        if !any_online {
            self.offline = true;
            return Ok(ReconcileReport {
                offline: true,
                full_scan,
                elapsed_ms: started.elapsed().as_millis() as u64,
                ..Default::default()
            });
        }
        self.offline = false;
        if let Some(first) = plan.roots.first() {
            self.xmp_mode = first.xmp_mode;
        }

        let mut report = ReconcileReport {
            full_scan,
            offline: false,
            ..Default::default()
        };

        let has_work = plan.roots.iter().any(|r| !r.offline && !r.empty_noop);
        if !has_work {
            report.elapsed_ms = started.elapsed().as_millis() as u64;
            return Ok(report);
        }

        let multi_root = plan.roots.len() > 1;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let mut fs_folder_map: HashMap<String, String> = HashMap::new();
        let mut used_folder_ids: HashSet<String> = HashSet::new();
        {
            let mut stmt = tx.prepare_cached("SELECT id, source, fs_rel_dir FROM folders")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let src: String = r.get(1)?;
                let rel: Option<String> = r.get(2)?;
                used_folder_ids.insert(id.clone());
                if src == "fs" {
                    if let Some(rd) = rel {
                        fs_folder_map.insert(rd, id);
                    }
                }
            }
        }

        // O(1) indexed PK collision check replaces loading ALL 500k IDs!
        let mut batch_used_asset_ids: HashSet<String> = HashSet::new();
        let mut touched_ids_set: HashSet<String> = HashSet::new();
        let mut touched_folder_ids_vec: Vec<String> = Vec::new();
        let mut xmp_tag_cache: HashMap<String, i64> = HashMap::new();
        let mut all_online_fs_dirs: HashSet<String> = HashSet::new();

        for (root_idx, rp) in plan.roots.into_iter().enumerate() {
            if rp.offline || rp.empty_noop {
                continue;
            }
            let folder_prefix = if multi_root && root_idx > 0 {
                format!("{}::", rp.root_id)
            } else {
                String::new()
            };
            let qualify_dir = |d: &str| -> String {
                if folder_prefix.is_empty() {
                    d.to_string()
                } else {
                    format!("{folder_prefix}{d}")
                }
            };

            report.scanned += rp.scanned;
            report.unchanged += rp.unchanged;
            report.skipped_ignored += rp.skipped_ignored;
            report.skipped_cloud_evicted += rp.skipped_cloud_evicted;

            // 9a. Ensure physical directories (`source = 'fs'`) exist in `folders`
            for drel in &rp.fs_dirs {
                let qdir = qualify_dir(drel);
                all_online_fs_dirs.insert(qdir.clone());
                let _ = ensure_fs_folder_chain(
                    &tx,
                    &qdir,
                    &mut fs_folder_map,
                    &mut used_folder_ids,
                    now,
                    &mut touched_folder_ids_vec,
                    &mut report.folders_added,
                )?;
            }

            // 9b. Apply L1/L2 moves safely
            let mut touched_parent_dirs: BTreeSet<String> = BTreeSet::new();
            let mut new_compound_hints: HashMap<String, CompoundHint> = HashMap::new();
            {
                let mut occupied_targets: HashSet<&str> = HashSet::new();
                for (m, _, _, _) in &rp.probed_moves {
                    occupied_targets.insert(m.disk.rel_path.as_str());
                }
                for (de, _, _, _) in &rp.probed_new {
                    occupied_targets.insert(de.rel_path.as_str());
                }
                let mut tomb_stmt = tx.prepare_cached(
                    "UPDATE assets SET rel_path = ?1, is_missing = 1, mtime_ms = ?2 WHERE id = ?3",
                )?;
                for (aid, mrow) in &rp.missing_candidates {
                    if occupied_targets.contains(mrow.rel_path.as_str()) {
                        let tomb_rel = format!("{}__missing_{}", mrow.rel_path, aid);
                        tomb_stmt.execute(params![tomb_rel, now, aid])?;
                        touched_ids_set.insert(aid.clone());
                    }
                }
            }
            if rp.probed_moves.len() >= 2 {
                let mut tmp_stmt =
                    tx.prepare_cached("UPDATE assets SET rel_path = ?1 WHERE id = ?2")?;
                for (m, _, _, _) in &rp.probed_moves {
                    let tmp_rel = format!("__trove_reconcile_tmp__/{}", m.old_row.id);
                    tmp_stmt.execute(params![tmp_rel, m.old_row.id])?;
                }
            }
            for (m, pref_opt, pr_opt, xmp_opt) in rp.probed_moves {
                let old = m.old_row;
                let de = m.disk;
                let (old_stem, _) = rel_file_stem_and_ext(&old.rel_path);
                let new_name = if old.name == old_stem {
                    de.stem.clone()
                } else {
                    old.name.clone()
                };
                let (width, height, duration_sec, dominant_rgb, palettes_json, mime) =
                    merge_probed_asset_fields(&old, pr_opt.as_ref());
                {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET
                            rel_path = ?1, fs_dev = ?2, fs_ino = ?3, content_prefix_sha1 = ?4,
                            name = ?5, ext = ?6, mime = ?7, width = ?8, height = ?9,
                            size_bytes = ?10, duration_sec = ?11, mtime_ms = ?12, file_mtime_ns = ?13,
                            is_missing = 0, dominant_rgb = ?14, palettes_json = ?15
                         WHERE id = ?16",
                    )?;
                    upd.execute(params![
                        de.rel_path,
                        de.fs_dev,
                        de.fs_ino,
                        pref_opt,
                        new_name,
                        de.ext,
                        mime,
                        width,
                        height,
                        de.size_bytes,
                        duration_sec,
                        de.mtime_ms,
                        de.file_mtime_ns,
                        dominant_rgb,
                        palettes_json,
                        old.id,
                    ])?;
                }
                // Keep primary member's rel_path synced if this asset is a compound primary
                let _ = tx
                    .prepare_cached(
                        "UPDATE asset_members SET rel_path = ?1, size_bytes = ?2, file_mtime_ns = ?3, fs_dev = ?4, fs_ino = ?5, is_missing = 0
                         WHERE parent_asset_id = ?6 AND is_primary = 1",
                    )?
                    .execute(params![&de.rel_path, de.size_bytes, de.file_mtime_ns, de.fs_dev, de.fs_ino, &old.id]);
                let (moved_dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                touched_parent_dirs.insert(moved_dir_rel);
                apply_probed_enrichment_in_tx(
                    &tx,
                    &old.id,
                    &de,
                    pr_opt,
                    xmp_opt.as_ref(),
                    now,
                    &mut xmp_tag_cache,
                    &mut new_compound_hints,
                    None,
                )?;
                let folder_rel = if folder_prefix.is_empty() {
                    de.rel_path.clone()
                } else {
                    format!("{folder_prefix}{}", de.rel_path)
                };
                sync_asset_fs_folder_in_tx(
                    &tx,
                    &old.id,
                    &folder_rel,
                    &mut fs_folder_map,
                    &mut used_folder_ids,
                    now,
                    &mut touched_folder_ids_vec,
                    &mut report.folders_added,
                )?;
                report.moved += 1;
                if m.is_l2_relink {
                    report.relinked += 1;
                }
                if m.was_missing {
                    report.restored += 1;
                }
                touched_ids_set.insert(old.id);
            }

            // 9c. Apply same-path modifications / atomic-save inode swaps / missing->present restores
            for (old, de, was_missing, pref_opt, pr_opt, xmp_opt) in rp.probed_updates {
                let (width, height, duration_sec, dominant_rgb, palettes_json, mime) =
                    merge_probed_asset_fields(&old, pr_opt.as_ref());
                {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET
                            fs_dev = ?1, fs_ino = ?2, content_prefix_sha1 = ?3,
                            ext = ?4, mime = ?5, width = ?6, height = ?7,
                            size_bytes = ?8, duration_sec = ?9, mtime_ms = ?10, file_mtime_ns = ?11,
                            is_missing = 0, dominant_rgb = ?12, palettes_json = ?13
                         WHERE id = ?14",
                    )?;
                    let (eff_dev, eff_ino, eff_size, eff_mtime_ms, eff_mtime_ns) =
                        if de.is_placeholder && old.size_bytes > 0 {
                            (
                                old.fs_dev,
                                old.fs_ino,
                                old.size_bytes,
                                old.mtime_ms,
                                old.file_mtime_ns,
                            )
                        } else {
                            (
                                de.fs_dev,
                                de.fs_ino,
                                de.size_bytes,
                                de.mtime_ms,
                                de.file_mtime_ns,
                            )
                        };
                    upd.execute(params![
                        eff_dev,
                        eff_ino,
                        pref_opt,
                        de.ext,
                        mime,
                        width,
                        height,
                        eff_size,
                        duration_sec,
                        eff_mtime_ms,
                        eff_mtime_ns,
                        dominant_rgb,
                        palettes_json,
                        old.id,
                    ])?;
                }
                // Keep primary member's stat synced if this asset is a compound primary
                let _ = tx
                    .prepare_cached(
                        "UPDATE asset_members SET size_bytes = ?1, file_mtime_ns = ?2, fs_dev = ?3, fs_ino = ?4, is_missing = 0
                         WHERE parent_asset_id = ?5 AND is_primary = 1",
                    )?
                    .execute(params![de.size_bytes, de.file_mtime_ns, de.fs_dev, de.fs_ino, &old.id]);
                if was_missing {
                    let (upd_dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                    touched_parent_dirs.insert(upd_dir_rel);
                }
                apply_probed_enrichment_in_tx(
                    &tx,
                    &old.id,
                    &de,
                    pr_opt,
                    xmp_opt.as_ref(),
                    now,
                    &mut xmp_tag_cache,
                    &mut new_compound_hints,
                    Some(&mut touched_parent_dirs),
                )?;
                if was_missing {
                    report.restored += 1;
                }
                report.updated += 1;
                touched_ids_set.insert(old.id);
            }

            // 9d. Insert newly discovered assets (O(1) PK check! Skip files already bound as secondary compound members.)
            for (de, pref_opt, pr, xmp_opt) in rp.probed_new {
                let existing_member_parent: Option<String> = tx
                    .prepare_cached(
                        "SELECT parent_asset_id FROM asset_members WHERE root_id = ?1 AND rel_path = ?2",
                    )?
                    .query_row(params![&rp.root_id, &de.rel_path], |r| r.get(0))
                    .optional()?;
                if let Some(parent_id) = existing_member_parent {
                    tx.prepare_cached(
                        "UPDATE asset_members SET size_bytes = ?1, file_mtime_ns = ?2, fs_dev = ?3, fs_ino = ?4, is_missing = 0
                         WHERE root_id = ?5 AND rel_path = ?6",
                    )?
                    .execute(params![de.size_bytes, de.file_mtime_ns, de.fs_dev, de.fs_ino, &rp.root_id, &de.rel_path])?;
                    touched_ids_set.insert(parent_id);
                    report.unchanged += 1;
                    continue;
                }
                let aid = gen_unique_asset_id_in_tx(&tx, &mut batch_used_asset_ids)?;
                let (dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                let init_star = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.rating)
                    .map(|r| r.min(5) as i64)
                    .unwrap_or(0);
                let init_triage = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.triage)
                    .map(|t| t.min(2) as i64)
                    .unwrap_or(0);
                let init_annotation = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.description.clone())
                    .unwrap_or_default();
                let init_name = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.title.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or(de.stem);
                let ext_copy = de.ext.clone();
                let row = AssetRow {
                    id: aid.clone(),
                    root_id: rp.root_id.clone(),
                    rel_path: de.rel_path.clone(),
                    fs_dev: de.fs_dev,
                    fs_ino: de.fs_ino,
                    content_prefix_sha1: pref_opt,
                    content_sha256: None,
                    name: init_name,
                    ext: de.ext,
                    mime: pr.mime.clone(),
                    width: pr.width,
                    height: pr.height,
                    size_bytes: de.size_bytes,
                    duration_sec: pr.duration_sec,
                    btime_ms: de.btime_ms,
                    mtime_ms: de.mtime_ms,
                    file_mtime_ns: de.file_mtime_ns,
                    star: init_star,
                    triage: init_triage,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: String::new(),
                    annotation: init_annotation,
                    dominant_rgb: pr.dominant_rgb,
                    palettes_json: pr.palettes_json.clone(),
                    thumb_rel_path: None,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                };
                write_asset_row(&tx, &row)?;
                write_probe_v2_ext_in_tx(&tx, &aid, &ext_copy, &pr)?;
                let mut hint = pr.compound_hint.unwrap_or_default();
                if let Some(ref exif) = pr.exif {
                    if hint.taken_at_ms.is_none() {
                        hint.taken_at_ms = exif.taken_at_ms;
                    }
                    if exif.camera.as_deref().is_some_and(|c| !c.trim().is_empty()) {
                        hint.has_camera_make = true;
                    }
                }
                if hint.duration_sec.is_none() {
                    hint.duration_sec = pr.duration_sec;
                }
                new_compound_hints.insert(aid.clone(), hint);
                touched_parent_dirs.insert(dir_rel);
                if let Some(mut exif) = pr.exif {
                    exif.asset_id = aid.clone();
                    write_asset_exif(&tx, &exif)?;
                }
                if let Some(mut ai) = pr.ai_meta {
                    ai.asset_id = aid.clone();
                    write_asset_ai_meta(&tx, &ai)?;
                }
                if let Some((ref xmp, xmt)) = xmp_opt {
                    let _ = apply_xmp_sidecar_in_tx(&tx, &aid, xmp, xmt, now, &mut xmp_tag_cache)?;
                }
                let folder_rel = if folder_prefix.is_empty() {
                    de.rel_path.clone()
                } else {
                    format!("{folder_prefix}{}", de.rel_path)
                };
                sync_asset_fs_folder_in_tx(
                    &tx,
                    &aid,
                    &folder_rel,
                    &mut fs_folder_map,
                    &mut used_folder_ids,
                    now,
                    &mut touched_folder_ids_vec,
                    &mut report.folders_added,
                )?;
                report.added += 1;
                touched_ids_set.insert(aid);
            }
            if !touched_parent_dirs.is_empty() {
                if let Ok(crep) = reconcile_dirs_in_tx(
                    &tx,
                    &rp.root_id,
                    &touched_parent_dirs,
                    &new_compound_hints,
                ) {
                    for tid in crep.touched_asset_ids {
                        touched_ids_set.insert(tid);
                    }
                }
            }

            // 9d-bis. Merge external `.xmp` sidecar edits on stat-unchanged assets
            for (old, xmp, xmt) in rp.unchanged_xmp_hits {
                if apply_xmp_sidecar_in_tx(&tx, &old.id, &xmp, xmt, now, &mut xmp_tag_cache)? {
                    report.updated += 1;
                    report.unchanged = report.unchanged.saturating_sub(1);
                    touched_ids_set.insert(old.id);
                }
            }

            // 9e-1. Mark disappeared secondary compound members missing BEFORE primary promotion
            // so simultaneously deleted secondaries are never promoted.
            let mut parents_with_lost_secondary: BTreeSet<String> = BTreeSet::new();
            for mrel in rp.missing_member_rels {
                if let Some(parent_id) = mark_member_missing_in_tx(&tx, &rp.root_id, &mrel)? {
                    parents_with_lost_secondary.insert(parent_id);
                }
            }

            // 9e-2. L3 Missing marking + Compound Primary Auto-Promotion
            // (NEVER delete rows; preserve `is_deleted`, ID, tags, folders, stars & annotations!)
            for (aid, row) in rp.missing_candidates {
                let has_members: bool = tx
                    .query_row(
                        "SELECT EXISTS(SELECT 1 FROM asset_members WHERE parent_asset_id = ?1)",
                        params![&aid],
                        |r| r.get::<_, i64>(0),
                    )
                    .unwrap_or(0)
                    != 0;
                if has_members {
                    let _ = tx.execute(
                        "UPDATE asset_members SET is_missing = 1 WHERE parent_asset_id = ?1 AND rel_path = ?2",
                        params![&aid, &row.rel_path],
                    );
                    if promote_primary_if_needed_in_tx(&tx, &aid)? {
                        // A surviving companion was promoted to primary (retaining aid/tags/stars).
                        parents_with_lost_secondary.remove(&aid);
                        report.updated += 1;
                        touched_ids_set.insert(aid);
                        continue;
                    }
                }
                if !row.is_missing {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET is_missing = 1, mtime_ms = ?1 WHERE id = ?2",
                    )?;
                    upd.execute(params![now, aid])?;
                    report.missing += 1;
                    touched_ids_set.insert(aid);
                }
            }

            // 9e-3. Refresh compound_count (or demote to Atomic when <= 1 alive member remains)
            // for surviving bundles that lost a secondary member.
            for parent_id in parents_with_lost_secondary {
                if refresh_bundle_after_member_loss_in_tx(&tx, &parent_id)? {
                    report.updated += 1;
                    touched_ids_set.insert(parent_id);
                }
            }

            // 9f. Prune deleted physical `source = 'fs'` folders for this root
            if !full_scan && !rp.removed_dir_hints.is_empty() {
                let mut stale_fs: Vec<(String, String)> = fs_folder_map
                    .iter()
                    .filter(|(rel_d, _)| {
                        rp.removed_dir_hints.iter().any(|h| {
                            let qh = qualify_dir(h);
                            rel_d.as_str() == qh.as_str()
                                || rel_d.starts_with(&format!("{qh}/"))
                        }) && {
                            let raw_sub = rel_d.strip_prefix(&folder_prefix).unwrap_or(rel_d);
                            !rp.root_abs.join(raw_sub).is_dir()
                        }
                    })
                    .map(|(rel_d, fid)| (rel_d.clone(), fid.clone()))
                    .collect();
                stale_fs.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| a.0.cmp(&b.0)));
                let mut del_stmt =
                    tx.prepare_cached("DELETE FROM folders WHERE id = ?1 AND source = 'fs'")?;
                for (rel_d, fid) in stale_fs {
                    if del_stmt.execute(params![fid])? > 0 {
                        fs_folder_map.remove(&rel_d);
                        report.folders_removed += 1;
                        touched_folder_ids_vec.push(fid);
                    }
                }
            }
        }

        // Full-scan stale fs folder cleanup (only when ALL roots are online so offline roots' folders are preserved!)
        if full_scan {
            let mut stale_fs: Vec<(String, String)> = fs_folder_map
                .iter()
                .filter(|(rel_d, _)| !all_online_fs_dirs.contains(*rel_d))
                .map(|(rel_d, fid)| (rel_d.clone(), fid.clone()))
                .collect();
            if !stale_fs.is_empty() {
                stale_fs.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| a.0.cmp(&b.0)));
                let mut del_stmt =
                    tx.prepare_cached("DELETE FROM folders WHERE id = ?1 AND source = 'fs'")?;
                for (_, fid) in stale_fs {
                    if del_stmt.execute(params![fid])? > 0 {
                        report.folders_removed += 1;
                        touched_folder_ids_vec.push(fid);
                    }
                }
            }
        }

        if !touched_ids_set.is_empty() || !touched_folder_ids_vec.is_empty() {
            tx.execute(
                "INSERT INTO library_meta (key, value) VALUES ('updated_at_ms', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![now.to_string()],
            )?;
            Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            )?;
        }

        if self.fts_enabled && !touched_ids_set.is_empty() {
            let fts_ids: Vec<String> = touched_ids_set.iter().cloned().collect();
            Self::sync_fts_for_asset_ids_in_tx(&tx, true, &fts_ids)?;
        }

        tx.commit()?;
        self.note_local_write_committed(now);

        // Auto-activate FTS5 once asset count crosses FTS_AUTO_THRESHOLD (50,000)
        let _ = self.maybe_ensure_fts_index();

        let mut touched_ids: Vec<String> = touched_ids_set.into_iter().collect();
        touched_ids.sort();
        touched_folder_ids_vec.sort();
        touched_folder_ids_vec.dedup();
        report.folders_changed = report.folders_added > 0 || report.folders_removed > 0;
        report.touched_ids = touched_ids;
        report.touched_folder_ids = touched_folder_ids_vec;
        report.elapsed_ms = started.elapsed().as_millis() as u64;
        Ok(report)
    }

    /// Deterministic synchronous reconcile primitive for In-Place libraries with a caller-supplied
    /// parallel metadata probe across ALL mounted `in_place_roots`.
    pub fn reconcile_paths_with_probe<F>(
        &mut self,
        changed_paths: &[String],
        full_scan: bool,
        probe: F,
    ) -> StoreResult<ReconcileReport>
    where
        F: Fn(&Path, &str, bool) -> InPlaceFileProbe + Send + Sync,
    {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "reconcile_paths is only valid for In-Place libraries".into(),
            ));
        }
        if self.offline {
            return Ok(ReconcileReport {
                offline: true,
                full_scan,
                ..Default::default()
            });
        }
        self.ensure_not_conflicted()?;
        let started = Instant::now();
        if crate::apple_photos::is_apple_photos_conn(&self.conn) {
            return Ok(ReconcileReport {
                full_scan,
                elapsed_ms: started.elapsed().as_millis() as u64,
                ..Default::default()
            });
        }
        let roots = load_roots_from_conn(&self.conn, &self.root_dir, &self.name)?;
        let mut plans = Vec::with_capacity(roots.len());
        for root in &roots {
            plans.push(prepare_single_root_plan(
                &self.conn,
                root,
                &self.root_dir,
                changed_paths,
                full_scan,
                &probe,
            )?);
        }
        self.reconcile_commit_plan(ReconcileBatchPlan {
            full_scan,
            started,
            roots: plans,
        })
    }
}

/// Free-function wrapper delegating to `Store::reconcile_paths`.
pub fn reconcile_inplace_paths(
    store: &mut Store,
    changed_paths: &[PathBuf],
    full_scan: bool,
) -> StoreResult<ReconcileReport> {
    let strs: Vec<String> = changed_paths
        .iter()
        .map(|p| p.to_string_lossy().into_owned())
        .collect();
    store.reconcile_paths(&strs, full_scan)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{probe_library, AssetPatch, FolderCreate, LibraryKind, TagMutation};
    use serde_json::json;
    use std::sync::atomic::{AtomicU64, Ordering};

    static INPLACE_TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(tag: &str) -> PathBuf {
        let n = INPLACE_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_inplace_test_{}_{}_{}",
            tag,
            std::process::id(),
            n
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Minimal valid PNG header (8-byte sig + IHDR chunk) with chosen dimensions + unique payload.
    fn make_png_bytes(w: u32, h: u32, salt: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(64 + salt.len());
        out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
        out.extend_from_slice(&13u32.to_be_bytes());
        out.extend_from_slice(b"IHDR");
        out.extend_from_slice(&w.to_be_bytes());
        out.extend_from_slice(&h.to_be_bytes());
        out.extend_from_slice(&[8, 2, 0, 0, 0]); // 8-bit RGB
        out.extend_from_slice(&[0, 0, 0, 0]); // dummy CRC
        out.extend_from_slice(salt);
        out
    }

    fn collect_all_rel_entries(root: &Path) -> BTreeSet<String> {
        let mut out = BTreeSet::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(d) = stack.pop() {
            if let Ok(rd) = fs::read_dir(&d) {
                for e in rd.flatten() {
                    let p = e.path();
                    if let Ok(rel) = p.strip_prefix(root) {
                        out.insert(rel.to_string_lossy().replace('\\', "/"));
                    }
                    if e.file_type().is_ok_and(|t| t.is_dir()) {
                        stack.push(p);
                    }
                }
            }
        }
        out
    }

    #[test]
    fn inplace_zero_pollution_ignore_globs_packages_and_fs_vs_virtual_folders() {
        let base = temp_dir("zero_poll");
        let state_dir = base.join("state");
        let user_root = base.join("MyProject");

        // 3 nested subdirs + ignored dirs + package bundle + custom glob ignored dir
        fs::create_dir_all(user_root.join("2025/Portrait/Final")).unwrap();
        fs::create_dir_all(user_root.join(".git/objects")).unwrap();
        fs::create_dir_all(user_root.join("node_modules/pkg")).unwrap();
        fs::create_dir_all(user_root.join("target/debug")).unwrap();
        fs::create_dir_all(user_root.join("cache_tmp")).unwrap();
        fs::create_dir_all(user_root.join("MockUI.sketch/pages")).unwrap();
        fs::create_dir_all(user_root.join("Helper.app/Contents/Resources")).unwrap();

        fs::write(user_root.join("root_shot.png"), make_png_bytes(800, 600, b"root")).unwrap();
        fs::write(
            user_root.join("2025/Portrait/Final/hero.png"),
            make_png_bytes(1920, 1080, b"hero"),
        )
        .unwrap();
        fs::write(user_root.join(".git/objects/leak.png"), make_png_bytes(10, 10, b"git")).unwrap();
        fs::write(
            user_root.join("node_modules/pkg/icon.png"),
            make_png_bytes(16, 16, b"nm"),
        )
        .unwrap();
        fs::write(
            user_root.join("target/debug/out.png"),
            make_png_bytes(32, 32, b"tgt"),
        )
        .unwrap();
        fs::write(user_root.join(".DS_Store"), b"junk").unwrap();
        fs::write(user_root.join(".hidden.png"), make_png_bytes(10, 10, b"hid")).unwrap();
        fs::write(
            user_root.join("cache_tmp/skip.png"),
            make_png_bytes(10, 10, b"glob"),
        )
        .unwrap();
        fs::write(user_root.join("MockUI.sketch/document.json"), b"{}").unwrap();
        fs::write(
            user_root.join("MockUI.sketch/pages/preview.png"),
            make_png_bytes(100, 100, b"inner"),
        )
        .unwrap();
        fs::write(
            user_root.join("Helper.app/Contents/Resources/app.png"),
            make_png_bytes(64, 64, b"app"),
        )
        .unwrap();

        let snapshot_before = collect_all_rel_entries(&user_root);

        let opts = InPlaceOpenOptions {
            name: Some("MyProject".into()),
            ignore_globs: Some(vec!["cache_tmp/**".into()]),
            ..Default::default()
        };
        let mut store = Store::open_inplace_in_state_dir(&user_root, &state_dir, &opts).unwrap();
        assert!(!store.is_offline());
        let rep = store.reconcile_paths(&[], true).unwrap();

        // Hard invariant: ZERO files added/modified inside user_root!
        let snapshot_after = collect_all_rel_entries(&user_root);
        assert_eq!(
            snapshot_before, snapshot_after,
            "In-Place mode MUST write ZERO files inside user directory!"
        );
        assert!(state_dir.join("inplace_registry.json").is_file());
        assert!(inplace_catalog_path(&state_dir, store.library_id()).is_file());

        // Expect exactly 3 assets: root_shot.png, 2025/Portrait/Final/hero.png, MockUI.sketch
        assert_eq!(rep.added, 3, "rep={rep:?}");
        assert!(rep.skipped_ignored >= 6, "rep={rep:?}");

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.assets.len(), 3);
        let hero = proj
            .assets
            .iter()
            .find(|a| a.rel_path == "2025/Portrait/Final/hero.png")
            .unwrap();
        assert_eq!(hero.width, Some(1920.0));
        assert_eq!(hero.height, Some(1080.0));
        assert!(proj.assets.iter().any(|a| a.rel_path == "MockUI.sketch" && a.ext == "sketch"));
        assert!(!proj.assets.iter().any(|a| a.rel_path.contains("preview.png")));

        // Verify physical folder hierarchy projected (`2025` -> `2025/Portrait` -> `2025/Portrait/Final`)
        let fs_folders: Vec<&FolderRow> = proj.folders.iter().filter(|f| f.source == "fs").collect();
        assert_eq!(fs_folders.len(), 3);
        let final_fld = fs_folders
            .iter()
            .find(|f| f.fs_rel_dir.as_deref() == Some("2025/Portrait/Final"))
            .unwrap();
        assert_eq!(
            proj.asset_folders.get(&hero.id).unwrap(),
            &vec![final_fld.id.clone()]
        );

        // Create a virtual collection and assign hero to it -> rescan must preserve virtual folder & link!
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "virt_fav".into(),
                    parent_id: None,
                    name: "Favorites".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 0,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                }],
                "建虚拟合集",
            )
            .unwrap();
        store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: hero.id.clone(),
                    folder_ids: Some(vec![final_fld.id.clone(), "virt_fav".into()]),
                    ..Default::default()
                }],
                "加入合集",
            )
            .unwrap();

        let rep2 = store.reconcile_paths(&[], true).unwrap();
        assert_eq!(rep2.unchanged, 3);
        assert_eq!(rep2.added, 0);
        let proj2 = store.load_projection().unwrap();
        assert!(proj2.folders.iter().any(|f| f.id == "virt_fav" && f.source == "virtual"));
        assert!(proj2.asset_folders[&hero.id].contains(&"virt_fav".to_string()));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn inplace_l1_move_rename_chain_swap_and_atomic_save_inode_swap() {
        let base = temp_dir("l1_moves");
        let state_dir = base.join("state");
        let root = base.join("Photos");
        fs::create_dir_all(root.join("dir_a")).unwrap();
        fs::create_dir_all(root.join("dir_b")).unwrap();
        fs::write(root.join("dir_a/alpha.png"), make_png_bytes(400, 300, b"alpha_v1")).unwrap();
        fs::write(root.join("dir_a/beta.png"), make_png_bytes(500, 500, b"beta_v1")).unwrap();
        fs::write(root.join("dir_a/gamma.png"), make_png_bytes(600, 400, b"gamma_v1")).unwrap();

        let mut store =
            Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
                .unwrap();
        store.reconcile_paths(&[], true).unwrap();
        let p0 = store.load_projection().unwrap();
        let alpha_id = p0.assets.iter().find(|a| a.rel_path == "dir_a/alpha.png").unwrap().id.clone();
        let beta_id = p0.assets.iter().find(|a| a.rel_path == "dir_a/beta.png").unwrap().id.clone();
        let gamma_id = p0.assets.iter().find(|a| a.rel_path == "dir_a/gamma.png").unwrap().id.clone();

        // Add virtual collection + custom alias + tags + star + triage on alpha
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "v_board".into(),
                    parent_id: None,
                    name: "Mood".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 0,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                }],
                "建合集",
            )
            .unwrap();
        let dir_a_fid = p0
            .folders
            .iter()
            .find(|f| f.fs_rel_dir.as_deref() == Some("dir_a"))
            .unwrap()
            .id
            .clone();
        store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: alpha_id.clone(),
                    name: Some("Custom Alias Title".into()),
                    star: Some(5),
                    triage: Some(1),
                    tags: Some(vec!["hero".into(), "keep".into()]),
                    folder_ids: Some(vec![dir_a_fid, "v_board".into()]),
                    ..Default::default()
                }],
                "标记",
            )
            .unwrap();

        // L1 Move alpha across dirs -> test incremental reconcile with ONLY the new path!
        fs::rename(root.join("dir_a/alpha.png"), root.join("dir_b/alpha_moved.png")).unwrap();
        let rep_mv = store
            .reconcile_paths(&[root.join("dir_b/alpha_moved.png").to_string_lossy().into_owned()], false)
            .unwrap();
        assert_eq!(rep_mv.moved, 1, "rep={rep_mv:?}");
        assert_eq!(rep_mv.added, 0);

        let p1 = store.load_projection().unwrap();
        let alpha_after = p1.assets.iter().find(|a| a.id == alpha_id).unwrap();
        assert_eq!(alpha_after.rel_path, "dir_b/alpha_moved.png");
        assert_eq!(alpha_after.name, "Custom Alias Title", "custom alias must be preserved");
        assert_eq!(alpha_after.star, 5);
        assert_eq!(alpha_after.triage, 1);
        assert_eq!(p1.asset_tags[&alpha_id].len(), 2);
        let dir_b_fid = p1
            .folders
            .iter()
            .find(|f| f.fs_rel_dir.as_deref() == Some("dir_b"))
            .unwrap()
            .id
            .clone();
        assert!(p1.asset_folders[&alpha_id].contains(&dir_b_fid));
        assert!(p1.asset_folders[&alpha_id].contains(&"v_board".to_string()));

        // Chain rename: gamma -> tmp, beta -> gamma, tmp -> beta (swap in one batch!)
        fs::rename(root.join("dir_a/gamma.png"), root.join("dir_a/swap_tmp.png")).unwrap();
        fs::rename(root.join("dir_a/beta.png"), root.join("dir_a/gamma.png")).unwrap();
        fs::rename(root.join("dir_a/swap_tmp.png"), root.join("dir_a/beta.png")).unwrap();
        let rep_swap = store
            .reconcile_paths(
                &["dir_a/beta.png".into(), "dir_a/gamma.png".into()],
                false,
            )
            .unwrap();
        // Because both paths existed in DB, swapping inodes at existing paths updates both in place cleanly!
        assert_eq!(rep_swap.added, 0);
        assert_eq!(rep_swap.missing, 0);

        // Chain rename to brand new path: dir_a/gamma.png -> dir_b/gamma2.png AND dir_a/beta.png -> dir_a/gamma.png
        fs::rename(root.join("dir_a/gamma.png"), root.join("dir_b/gamma2.png")).unwrap();
        fs::rename(root.join("dir_a/beta.png"), root.join("dir_a/gamma.png")).unwrap();
        let rep_chain = store
            .reconcile_paths(
                &[
                    "dir_a/beta.png".into(),
                    "dir_a/gamma.png".into(),
                    "dir_b/gamma2.png".into(),
                ],
                false,
            )
            .unwrap();
        assert_eq!(rep_chain.added, 0, "chain={rep_chain:?}");
        assert_eq!(rep_chain.missing, 0, "chain={rep_chain:?}");
        let _ = (beta_id, gamma_id);

        // Atomic-save inode swap at same rel_path (write temp file then rename over alpha_moved.png)
        let old_ino = alpha_after.fs_ino;
        let tmp_save = base.join("atomic_save.tmp");
        fs::write(&tmp_save, make_png_bytes(2560, 1440, b"alpha_v2_bigger_payload")).unwrap();
        fs::rename(&tmp_save, root.join("dir_b/alpha_moved.png")).unwrap();

        let rep_atomic = store
            .reconcile_paths(&["dir_b/alpha_moved.png".into()], false)
            .unwrap();
        assert_eq!(rep_atomic.updated, 1, "rep={rep_atomic:?}");
        assert_eq!(rep_atomic.added, 0);
        let p2 = store.load_projection().unwrap();
        let alpha_v2 = p2.assets.iter().find(|a| a.id == alpha_id).unwrap();
        assert_ne!(alpha_v2.fs_ino, old_ino);
        assert_eq!(alpha_v2.width, Some(2560.0));
        assert_eq!(alpha_v2.height, Some(1440.0));
        assert_eq!(alpha_v2.star, 5);
        assert_eq!(p2.asset_tags[&alpha_id].len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn inplace_l2_cross_volume_unique_match_and_ambiguity_guard() {
        let base = temp_dir("l2_xvol");
        let state_dir = base.join("state");
        let root = base.join("CrossVol");
        fs::create_dir_all(root.join("dst")).unwrap();

        fs::write(root.join("unique.png"), make_png_bytes(640, 480, b"unique_content_xyz")).unwrap();
        fs::write(root.join("dup1.png"), make_png_bytes(320, 240, b"identical_dup_bytes")).unwrap();
        fs::write(root.join("dup2.png"), make_png_bytes(320, 240, b"identical_dup_bytes")).unwrap();

        let mut store =
            Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
                .unwrap();
        store.reconcile_paths(&[], true).unwrap();
        let p0 = store.load_projection().unwrap();
        let uniq_id = p0.assets.iter().find(|a| a.rel_path == "unique.png").unwrap().id.clone();
        store
            .mutate_tags(
                &TagMutation::AddToAssets {
                    asset_ids: vec![uniq_id.clone()],
                    tags: vec!["xvol_tag".into()],
                    is_shadow: false,
                },
                "加标签",
            )
            .unwrap();

        // Simulate cross-volume move of unique.png (copy -> new inode, then delete original)
        fs::copy(root.join("unique.png"), root.join("dst/unique_xvol.png")).unwrap();
        fs::remove_file(root.join("unique.png")).unwrap();

        let rep = store
            .reconcile_paths(&["unique.png".into(), "dst/unique_xvol.png".into()], false)
            .unwrap();
        assert_eq!(rep.moved, 1, "rep={rep:?}");
        assert_eq!(rep.relinked, 1, "rep={rep:?}");
        assert_eq!(rep.added, 0);
        assert_eq!(rep.missing, 0);
        let p1 = store.load_projection().unwrap();
        let uniq_after = p1.assets.iter().find(|a| a.id == uniq_id).unwrap();
        assert_eq!(uniq_after.rel_path, "dst/unique_xvol.png");
        assert_eq!(p1.asset_tags[&uniq_id], vec!["xvol_tag".to_string()]);

        // Ambiguity guard: both identical dup1 & dup2 cross-volume moved -> MUST NOT mis-match
        fs::copy(root.join("dup1.png"), root.join("dst/dup_a.png")).unwrap();
        fs::copy(root.join("dup2.png"), root.join("dst/dup_b.png")).unwrap();
        fs::remove_file(root.join("dup1.png")).unwrap();
        fs::remove_file(root.join("dup2.png")).unwrap();

        let rep_dup = store
            .reconcile_paths(
                &[
                    "dup1.png".into(),
                    "dup2.png".into(),
                    "dst/dup_a.png".into(),
                    "dst/dup_b.png".into(),
                ],
                false,
            )
            .unwrap();
        assert_eq!(rep_dup.relinked, 0, "ambiguous L2 match must not relink");
        assert_eq!(rep_dup.missing, 2);
        assert_eq!(rep_dup.added, 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn inplace_l3_missing_relink_offline_root_rename_and_is_deleted_iron_law() {
        let base = temp_dir("l3_iron_law");
        let state_dir = base.join("state");
        let root = base.join("CameraRoll");
        fs::create_dir_all(root.join("sub")).unwrap();
        fs::write(root.join("keep.png"), make_png_bytes(100, 100, b"keep")).unwrap();
        fs::write(root.join("hide_me.png"), make_png_bytes(100, 100, b"hide")).unwrap();
        fs::write(root.join("vanish.png"), make_png_bytes(100, 100, b"vanish")).unwrap();

        let mut store =
            Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
                .unwrap();
        let lib_id = store.library_id().to_string();
        store.reconcile_paths(&[], true).unwrap();
        let p0 = store.load_projection().unwrap();
        let hide_id = p0.assets.iter().find(|a| a.rel_path == "hide_me.png").unwrap().id.clone();
        let vanish_id = p0.assets.iter().find(|a| a.rel_path == "vanish.png").unwrap().id.clone();

        // Iron law: mark hide_me.png as is_deleted = 1 (hide from Trove index without touching disk)
        store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: hide_id.clone(),
                    is_deleted: Some(true),
                    deleted_at_ms: Some(Some(now_ms())),
                    ..Default::default()
                }],
                "仅从 Trove 隐藏",
            )
            .unwrap();
        assert!(root.join("hide_me.png").is_file(), "disk file must remain untouched");

        // Full rescan + incremental rescan MUST preserve is_deleted = 1!
        store.reconcile_paths(&[], true).unwrap();
        store.reconcile_paths(&["hide_me.png".into()], false).unwrap();
        let p1 = store.load_projection().unwrap();
        assert!(
            p1.assets.iter().find(|a| a.id == hide_id).unwrap().is_deleted,
            "is_deleted=1 MUST survive full and incremental rescans!"
        );

        // Undo restores hide_me.png cleanly
        store.undo().unwrap();
        assert!(
            !store
                .load_projection()
                .unwrap()
                .assets
                .iter()
                .find(|a| a.id == hide_id)
                .unwrap()
                .is_deleted
        );

        // L3 missing + relink_missing_asset + boundary guard
        fs::remove_file(root.join("vanish.png")).unwrap();
        let rep_miss = store.reconcile_paths(&["vanish.png".into()], false).unwrap();
        assert_eq!(rep_miss.missing, 1);
        assert!(
            store
                .load_projection()
                .unwrap()
                .assets
                .iter()
                .find(|a| a.id == vanish_id)
                .unwrap()
                .is_missing
        );

        // Reject relink outside root boundary
        let outside = base.join("outside.png");
        fs::write(&outside, make_png_bytes(50, 50, b"out")).unwrap();
        assert!(store
            .relink_missing_asset(&vanish_id, &outside.to_string_lossy(), "越界重连")
            .is_err());

        // Valid relink inside root
        fs::write(root.join("sub/found.png"), make_png_bytes(120, 120, b"found")).unwrap();
        store
            .relink_missing_asset(&vanish_id, "sub/found.png", "重定位缺失文件")
            .unwrap();
        let p_rel = store.load_projection().unwrap();
        let v_row = p_rel.assets.iter().find(|a| a.id == vanish_id).unwrap();
        assert!(!v_row.is_missing);
        assert_eq!(v_row.rel_path, "sub/found.png");
        drop(store);

        // Root directory rename/move auto-reconnection via (volume_uuid/dev, root_ino)!
        let renamed_root = base.join("CameraRoll_Renamed");
        fs::rename(&root, &renamed_root).unwrap();
        let probe_moved = probe_library(&renamed_root, Some(&state_dir));
        assert_eq!(probe_moved.library_kind, LibraryKind::InPlace);
        assert_eq!(probe_moved.library_id.as_deref(), Some(lib_id.as_str()));

        let reopened = Store::open_inplace_in_state_dir(
            &renamed_root,
            &state_dir,
            &InPlaceOpenOptions::default(),
        )
        .unwrap();
        assert_eq!(reopened.library_id(), lib_id);
        assert!(!reopened.is_offline());
        assert_eq!(reopened.load_projection().unwrap().assets.len(), 3);
        drop(reopened);

        // Offline volume simulation: move root away so registered path is unreachable!
        let hidden_away = base.join("DetachedVolume");
        fs::rename(&renamed_root, &hidden_away).unwrap();
        let probe_off = probe_library(&renamed_root, Some(&state_dir));
        assert_eq!(probe_off.library_kind, LibraryKind::InPlace);
        assert!(!probe_off.exists);

        let mut offline_store = Store::open_inplace_in_state_dir(
            &renamed_root,
            &state_dir,
            &InPlaceOpenOptions::default(),
        )
        .unwrap();
        assert!(offline_store.is_offline(), "unmounted root must open offline");
        let rep_off = offline_store.reconcile_paths(&[], true).unwrap();
        assert!(rep_off.offline);
        assert_eq!(rep_off.missing, 0);
        // All 3 records MUST remain intact and NOT marked missing!
        let p_off = offline_store.load_projection().unwrap();
        assert_eq!(p_off.assets.len(), 3);
        assert!(p_off.assets.iter().all(|a| !a.is_missing));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn workflow_json_crud_undo_redo_snapshot_and_delta_exif_ai() {
        let base = temp_dir("workflow_json");
        let state_dir = base.join("state");
        let root = base.join("StudioDir");
        fs::create_dir_all(&root).unwrap();
        for i in 0..20 {
            fs::write(
                root.join(format!("img_{i:02}.png")),
                make_png_bytes(1024, 768, format!("img_{i}").as_bytes()),
            )
            .unwrap();
        }

        let mut store =
            Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
                .unwrap();
        // Use reconcile_paths_with_probe to inject synthetic EXIF & AI meta
        let rep = store
            .reconcile_paths_with_probe(&[], true, |path, ext, is_pkg| {
                let mut pr = basic_file_probe(path, ext, is_pkg);
                pr.exif = Some(AssetExifRow {
                    asset_id: String::new(),
                    camera: Some("Leica Q3".into()),
                    lens: Some("Summilux 28mm f/1.7".into()),
                    iso: Some(100.0),
                    aperture: Some(1.7),
                    focal_length: Some(28.0),
                    shutter_sec: Some(0.002),
                    taken_at_ms: Some(1_710_000_000_000),
                    orientation: Some(1),
                    color_space: Some("Display P3".into()),
                    gps_lat: None,
                    gps_lon: None,
                    raw_exif_json: None,
                });
                pr.ai_meta = Some(AssetAiMetaRow {
                    asset_id: String::new(),
                    generator: Some("ComfyUI".into()),
                    prompt: "cinematic studio portrait lighting".into(),
                    negative_prompt: "blurry, watermark".into(),
                    model_name: Some("flux1-dev".into()),
                    model_hash: None,
                    sampler: Some("euler".into()),
                    scheduler: None,
                    seed: Some("42".into()),
                    steps: Some(28),
                    cfg_scale: Some(3.5),
                    loras_json: None,
                    workflow_json: None,
                    raw_params_text: None,
                });
                pr
            })
            .unwrap();
        assert_eq!(rep.added, 20);

        // Verify load_asset_deltas_by_ids populates exif & ai_meta in BOTH <=16 and >16 paths!
        let all_ids = rep.touched_ids.clone();
        let (small_deltas, _) = store.load_asset_deltas_by_ids(&all_ids[..3]).unwrap();
        assert_eq!(small_deltas.len(), 3);
        assert_eq!(
            small_deltas[0].exif.as_ref().unwrap().camera.as_deref(),
            Some("Leica Q3")
        );
        assert_eq!(
            small_deltas[0].ai_meta.as_ref().unwrap().prompt,
            "cinematic studio portrait lighting"
        );
        let (bulk_deltas, _) = store.load_asset_deltas_by_ids(&all_ids).unwrap();
        assert_eq!(bulk_deltas.len(), 20);
        assert!(bulk_deltas.iter().all(|d| d.exif.is_some() && d.ai_meta.is_some()));

        let a1 = all_ids[0].clone();
        let a2 = all_ids[1].clone();
        let a3 = all_ids[2].clone();

        // 1. Triage + Undo/Redo
        store
            .workflow_mutate_json(
                "triage.set",
                &json!({"itemIds": [&a1, &a2], "triage": 1}).to_string(),
            )
            .unwrap();
        let t_get = store.workflow_get_json("triage").unwrap();
        assert_eq!(t_get["triageFlags"][&a1], 1);
        assert_eq!(t_get["triageFlags"][&a2], 1);
        store.undo().unwrap();
        assert!(store.workflow_get_json("triage").unwrap()["triageFlags"]
            .as_object()
            .unwrap()
            .is_empty());
        store.redo().unwrap();
        assert_eq!(store.workflow_get_json("triage").unwrap()["triageFlags"][&a1], 1);

        // 2. Stacks + member stealing + Undo/Redo
        store
            .workflow_mutate_json(
                "stack.upsert",
                &json!({"id": "stk_1", "name": "Burst", "leadItemId": &a1, "memberIds": [&a1, &a2]})
                    .to_string(),
            )
            .unwrap();
        assert_eq!(
            store.workflow_get_json("stacks").unwrap()["stacks"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        // Stealing a1 into stk_2 leaves stk_1 with <2 members -> stk_1 auto-dissolved!
        store
            .workflow_mutate_json(
                "stack.upsert",
                &json!({"id": "stk_2", "name": "NewBurst", "leadItemId": &a3, "memberIds": [&a3, &a1]})
                    .to_string(),
            )
            .unwrap();
        let stacks_now = store.workflow_get_json("stacks").unwrap();
        assert_eq!(stacks_now["stacks"].as_array().unwrap().len(), 1);
        assert_eq!(stacks_now["stacks"][0]["id"], "stk_2");
        store.undo().unwrap();
        let stacks_undo = store.workflow_get_json("stacks").unwrap();
        assert_eq!(stacks_undo["stacks"].as_array().unwrap().len(), 1);
        assert_eq!(stacks_undo["stacks"][0]["id"], "stk_1");

        // 3. Tag synonyms, parents, shadow tags, exclusive groups, blueprints, auto rules, moodboards, people, ocr
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "vf1".into(),
                    parent_id: None,
                    name: "Drafts".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 0,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                }],
                "建夹",
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "tag_synonym.set",
                &json!({"alias": "ux", "canonical": "UI"}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "tag_parent.add",
                &json!({"child": "button", "parent": "UI"}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "shadow_tags.add",
                &json!({"itemId": &a1, "tags": ["auto_dark"]}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "exclusive_group.upsert",
                &json!({"id": "eg1", "name": "Status", "folderIds": ["vf1"]}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "folder_blueprint.set",
                &json!({"folderId": "vf1", "blueprint": {"autoTags": ["draft"], "autoStar": 3}})
                    .to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "auto_triage_rule.upsert",
                &json!({"id": "ar1", "name": "HiRes", "enabled": true, "minWidth": 1000, "addTags": ["hd"]})
                    .to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "moodboard.upsert",
                &json!({"id": "mb1", "name": "Board 1", "items": [{"id": "n1", "itemId": &a1, "x": 10.0, "y": 20.0, "w": 200.0, "h": 150.0, "zIndex": 1, "note": "hero"}]})
                    .to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "people.upsert",
                &json!({"id": "p1", "name": "Alice", "seq": 1, "favorite": true}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "people.set_assets",
                &json!({"personId": "p1", "assetIds": [&a1]}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "ocr.merge",
                &json!({"entries": {&a1: "Hello Trove OCR"}}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "ocr.merge_empty",
                &json!({"entries": {&a2: "123:456"}}).to_string(),
            )
            .unwrap();

        let all = store.workflow_get_json("all").unwrap();
        assert_eq!(all["version"], 7);
        assert_eq!(all["tagSynonyms"]["ux"], "UI");
        assert_eq!(all["tagParents"]["button"], json!(["UI"]));
        assert_eq!(all["shadowTags"][&a1], json!(["auto_dark"]));
        assert_eq!(all["exclusiveFolderGroups"][0]["folderIds"], json!(["vf1"]));
        assert_eq!(all["folderBlueprints"]["vf1"]["autoStar"], 3);
        assert_eq!(all["autoTriageRules"][0]["minWidth"], 1000);
        assert_eq!(all["moodboards"][0]["items"][0]["itemId"], a1);
        assert_eq!(all["people"][0]["name"], "Alice");
        assert_eq!(all["assetPeople"][&a1], json!(["p1"]));
        assert_eq!(all["ocr"][&a1], "Hello Trove OCR");
        assert_eq!(all["ocrEmpty"][&a2], "123:456");

        // 4. Atomic VACUUM INTO snapshot
        let snap_path = base.join("snapshots/snap_v1.sqlite");
        store.create_snapshot_vacuum_into(&snap_path).unwrap();
        assert!(snap_path.is_file());
        let snap_conn = rusqlite::Connection::open(&snap_path).unwrap();
        let snap_count: i64 = snap_conn
            .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
            .unwrap();
        assert_eq!(snap_count, 20);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn inplace_xmp_sidecar_readwrite_and_off_roundtrip() {
        let base = std::env::temp_dir().join(format!(
            "trove_inplace_xmp_test_{}",
            generate_library_id()
        ));
        let root_dir = base.join("photos");
        let state_dir = base.join("state");
        fs::create_dir_all(&root_dir).unwrap();
        fs::create_dir_all(&state_dir).unwrap();

        let img_path = root_dir.join("hero.png");
        fs::write(&img_path, make_png_bytes(32, 24, b"xmp-hero")).unwrap();

        // 1. Default xmp_mode = Off: mutating star/tags/annotation writes ZERO .xmp files!
        let mut store = Store::open_inplace_in_state_dir(
            &root_dir,
            &state_dir,
            &InPlaceOpenOptions::default(),
        )
        .unwrap();
        assert_eq!(store.xmp_mode(), XmpMode::Off);
        let r0 = store.reconcile_paths(&[], true).unwrap();
        assert_eq!(r0.added, 1);
        let aid = r0.touched_ids[0].clone();

        store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: aid.clone(),
                    star: Some(3),
                    annotation: Some("no xmp yet".into()),
                    ..Default::default()
                }],
                "rate-off",
            )
            .unwrap();
        assert!(
            !root_dir.join("hero.xmp").exists() && !root_dir.join("hero.png.xmp").exists(),
            "xmp_mode=off must NEVER create sidecar files"
        );

        // 2. Switch to xmp_mode = ReadWrite via workflow_mutate_json
        store
            .workflow_mutate_json("library.set_xmp_mode", r#"{"mode":"readwrite"}"#)
            .unwrap();
        assert_eq!(store.xmp_mode(), XmpMode::ReadWrite);

        store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: aid.clone(),
                    star: Some(4),
                    annotation: Some("Lightroom 互通注释".into()),
                    tags: Some(vec!["设计".into(), "hero".into()]),
                    ..Default::default()
                }],
                "rate-4",
            )
            .unwrap();

        let xmp_path = root_dir.join("hero.xmp");
        assert!(xmp_path.is_file(), "readwrite mode must write hero.xmp");
        let xml = fs::read_to_string(&xmp_path).unwrap();
        assert!(xml.contains("xmp:Rating=\"4\""));
        assert!(xml.contains("dc:subject"));
        assert!(xml.contains("设计"));
        assert!(xml.contains("dc:description"));
        assert!(xml.contains("Lightroom 互通注释"));

        // 3. Externally edit hero.xmp (simulate Adobe Lightroom updating rating to 5 + adding a tag)
        let edited = xml
            .replace("xmp:Rating=\"4\"", "xmp:Rating=\"5\"")
            .replace(
                "<rdf:li>hero</rdf:li>",
                "<rdf:li>hero</rdf:li>\n        <rdf:li>lr_picked</rdf:li>",
            );
        fs::write(&xmp_path, edited).unwrap();

        // Incremental reconcile triggered by the .xmp path alone!
        let r1 = store.reconcile_paths(&["hero.xmp".to_string()], false).unwrap();
        assert_eq!(r1.updated, 1);
        assert!(r1.touched_ids.contains(&aid));

        let proj = store.load_projection().unwrap();
        let row = proj.assets.iter().find(|a| a.id == aid).unwrap();
        assert_eq!(row.star, 5);
        let tags = proj.asset_tags.get(&aid).cloned().unwrap_or_default();
        assert!(tags.iter().any(|t| t == "lr_picked"));
        assert!(tags.iter().any(|t| t == "设计"));

        // 4. Full scan with external rating change to 2
        let xml2 = fs::read_to_string(&xmp_path)
            .unwrap()
            .replace("xmp:Rating=\"5\"", "xmp:Rating=\"2\"");
        fs::write(&xmp_path, xml2).unwrap();
        let r2 = store.reconcile_paths(&[], true).unwrap();
        assert_eq!(r2.updated, 1);
        let proj2 = store.load_projection().unwrap();
        assert_eq!(
            proj2.assets.iter().find(|a| a.id == aid).unwrap().star,
            2
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn inplace_evicted_icloud_placeholder_preserves_metadata_and_never_sets_missing() {
        let nanos = std::time::SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_inplace_icloud_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("Photos");
        let state = base.join("state");
        fs::create_dir_all(&root).unwrap();

        // 1. Seed a valid minimal 16x12 PNG file and reconcile
        let mut png = Vec::new();
        png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
        png.extend_from_slice(&13u32.to_be_bytes());
        png.extend_from_slice(b"IHDR");
        png.extend_from_slice(&16u32.to_be_bytes());
        png.extend_from_slice(&12u32.to_be_bytes());
        png.extend_from_slice(&[8, 2, 0, 0, 0]);
        png.extend_from_slice(&[0u8; 4]);
        let img_path = root.join("shot.png");
        fs::write(&img_path, &png).unwrap();

        let mut store =
            Store::open_inplace_in_state_dir(&root, &state, &InPlaceOpenOptions::default()).unwrap();
        let r1 = store.reconcile_paths(&[], true).unwrap();
        assert_eq!(r1.added, 1);
        let p1 = store.load_projection().unwrap();
        assert_eq!(p1.assets.len(), 1);
        let a1 = &p1.assets[0];
        assert_eq!(a1.width, Some(16.0));
        assert_eq!(a1.height, Some(12.0));
        assert!(!a1.is_missing);
        let orig_size = a1.size_bytes;

        // 2. Evict shot.png -> replace with legacy `.shot.png.icloud` AND add a brand-new `.remote.jpg.icloud`
        fs::remove_file(&img_path).unwrap();
        fs::write(root.join(".shot.png.icloud"), b"bplist").unwrap();
        fs::write(root.join(".remote.jpg.icloud"), b"bplist-remote").unwrap();

        // Full scan with probe counter MUST NOT invoke probe on evicted items and MUST NOT mark missing!
        let probe_calls = std::sync::atomic::AtomicUsize::new(0);
        let r2 = store
            .reconcile_paths_with_probe(&[], true, |p, ext, is_pkg| {
                probe_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                basic_file_probe(p, ext, is_pkg)
            })
            .unwrap();
        assert_eq!(probe_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
        assert_eq!(r2.missing, 0);
        assert_eq!(r2.added, 1);
        assert_eq!(r2.skipped_cloud_evicted, 2);

        let p2 = store.load_projection().unwrap();
        assert_eq!(p2.assets.len(), 2);
        let shot = p2.assets.iter().find(|a| a.rel_path == "shot.png").unwrap();
        assert!(!shot.is_missing, "evicted file MUST NEVER be marked missing");
        assert_eq!(shot.width, Some(16.0), "existing dims must be preserved");
        assert_eq!(shot.height, Some(12.0));
        assert_eq!(shot.size_bytes, orig_size);

        let remote = p2.assets.iter().find(|a| a.rel_path == "remote.jpg").unwrap();
        assert!(!remote.is_missing);
        assert_eq!(remote.ext, "jpg");
        assert_eq!(remote.mime.as_deref(), Some("image/jpeg"));

        // 3. Incremental event referencing `.shot.png.icloud` also preserves non-missing state!
        let r3 = store
            .reconcile_paths(
                &[root.join(".shot.png.icloud").to_string_lossy().into_owned()],
                false,
            )
            .unwrap();
        assert_eq!(r3.missing, 0);
        assert_eq!(r3.skipped_cloud_evicted, 1);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn phase1_inplace_p2_p5_p6_bundling_primary_promotion_and_suppression() {
        let base = temp_dir("phase1_compound");
        let root = base.join("library_dir");
        let state = base.join("state");
        fs::create_dir_all(root.join("shoot")).unwrap();
        fs::create_dir_all(root.join("fonts")).unwrap();
        fs::create_dir_all(root.join("sprites")).unwrap();
        fs::create_dir_all(&state).unwrap();

        // P2 RAW+JPG pair + P5 2-weight Font family + P6 Sprite Atlas JSON (image arrives in batch 2!)
        fs::write(root.join("shoot/DSCF010.RAF"), b"FUJIFILMCCD-RAW placeholder").unwrap();
        fs::write(root.join("shoot/DSCF010.JPG"), b"\xFF\xD8\xFF\xE0fakejpg\xFF\xD9").unwrap();
        fs::write(root.join("fonts/Inter-Regular.otf"), b"OTTOregular").unwrap();
        fs::write(root.join("fonts/Inter-Bold.otf"), b"OTTObold").unwrap();
        fs::write(root.join("sprites/hero.json"), br#"{"frames":{"a":{}},"meta":{"image":"hero.png"}}"#).unwrap();

        let opts = InPlaceOpenOptions {
            initial_scan: Some(false),
            ..Default::default()
        };
        let mut store = Store::open_inplace_in_state_dir(&root, &state, &opts).unwrap();

        let v3_probe = |p: &Path, ext: &str, is_pkg: bool| -> InPlaceFileProbe {
            let mut pr = basic_file_probe(p, ext, is_pkg);
            let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
            if name == "Inter-Regular.otf" {
                pr.v3_domain = trove_types::AssetDomain::Typography as u8;
                pr.v3_subtype = trove_types::AssetSubtype::FontFile as u8;
                pr.v3_card_grammar = trove_types::CardGrammar::FontSpecimen as u8;
                pr.v3_traits = trove_types::trait_bits::FONT_ACTIVATABLE | trove_types::trait_bits::FONT_COMMERCIAL_OK;
                pr.domain_meta = Some(AssetDomainMetaRow {
                    font_family: Some("Inter".into()),
                    font_subfamily: Some("Regular".into()),
                    font_style_cls: Some("sans".into()),
                    font_license: Some("OFL-1.1".into()),
                    meta_json: Some(r#"{"weightClass":400,"isItalic":false}"#.into()),
                    ..Default::default()
                });
                pr.compound_hint = Some(CompoundHint {
                    font_family: Some("Inter".into()),
                    font_weight: Some(400),
                    font_italic: Some(false),
                    ..Default::default()
                });
            } else if name == "Inter-Bold.otf" {
                pr.v3_domain = trove_types::AssetDomain::Typography as u8;
                pr.v3_subtype = trove_types::AssetSubtype::FontFile as u8;
                pr.v3_card_grammar = trove_types::CardGrammar::FontSpecimen as u8;
                pr.v3_traits = trove_types::trait_bits::FONT_ACTIVATABLE | trove_types::trait_bits::FONT_COMMERCIAL_OK;
                pr.domain_meta = Some(AssetDomainMetaRow {
                    font_family: Some("Inter".into()),
                    font_subfamily: Some("Bold".into()),
                    font_style_cls: Some("sans".into()),
                    font_license: Some("OFL-1.1".into()),
                    meta_json: Some(r#"{"weightClass":700,"isItalic":false}"#.into()),
                    ..Default::default()
                });
                pr.compound_hint = Some(CompoundHint {
                    font_family: Some("Inter".into()),
                    font_weight: Some(700),
                    font_italic: Some(false),
                    ..Default::default()
                });
            } else if name == "hero.json" {
                pr.v3_domain = trove_types::AssetDomain::Visual2d as u8;
                pr.v3_subtype = trove_types::AssetSubtype::SpriteAtlas as u8;
                pr.v3_card_grammar = trove_types::CardGrammar::VisualCanvas as u8;
                pr.v3_traits = trove_types::trait_bits::SPRITE_SHEET;
                pr.domain_meta = Some(AssetDomainMetaRow {
                    meta_json: Some(r#"{"format":"sprite_atlas","image":"hero.png","frameCount":1}"#.into()),
                    ..Default::default()
                });
                pr.compound_hint = Some(CompoundHint {
                    referenced_rel_paths: vec!["hero.png".into()],
                    ..Default::default()
                });
            }
            pr
        };

        // 1. Initial scan forms P2 RAW+JPG and P5 FontFamily (Regular=primary), leaves hero.json atomic
        store.reconcile_paths_with_probe(&[], true, &v3_probe).unwrap();
        let raw_row: (String, i64, i64, i64) = store
            .conn()
            .query_row(
                "SELECT id, representation, compound_kind, compound_count FROM assets WHERE rel_path = 'shoot/DSCF010.RAF'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(raw_row.1, trove_types::AssetRepresentation::Compound as i64);
        assert_eq!(raw_row.2, trove_types::CompoundKind::RawJpgPair as i64);
        assert_eq!(raw_row.3, 2);

        let font_row: (String, i64, i64, i64) = store
            .conn()
            .query_row(
                "SELECT id, representation, compound_kind, compound_count FROM assets WHERE rel_path = 'fonts/Inter-Regular.otf'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(font_row.1, trove_types::AssetRepresentation::Compound as i64);
        assert_eq!(font_row.2, trove_types::CompoundKind::FontFamily as i64);
        assert_eq!(font_row.3, 2);

        // Attach a star + tag onto the RAW+JPG bundle before deleting primary RAW!
        store
            .conn()
            .execute("UPDATE assets SET star = 5 WHERE id = ?1", params![&raw_row.0])
            .unwrap();

        // 2. Split-batch arrival: `hero.png` arrives later -> hydrates `hero.json`'s sprite_atlas ref from SQLite!
        fs::write(root.join("sprites/hero.png"), b"\x89PNG\r\n\x1a\nfake").unwrap();
        store
            .reconcile_paths_with_probe(
                &[root.join("sprites/hero.png").to_string_lossy().into_owned()],
                false,
                &v3_probe,
            )
            .unwrap();
        let sp_row: (i64, i64, i64) = store
            .conn()
            .query_row(
                "SELECT representation, compound_kind, compound_count FROM assets WHERE rel_path = 'sprites/hero.png'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(sp_row.0, trove_types::AssetRepresentation::Compound as i64);
        assert_eq!(sp_row.1, trove_types::CompoundKind::SpriteSheet as i64);
        assert_eq!(sp_row.2, 2);

        // 3. Delete primary RAW on disk -> JPG auto-promotes to primary keeping exact `asset_id` & `star = 5`!
        fs::remove_file(root.join("shoot/DSCF010.RAF")).unwrap();
        store
            .reconcile_paths_with_probe(
                &[root.join("shoot/DSCF010.RAF").to_string_lossy().into_owned()],
                false,
                &v3_probe,
            )
            .unwrap();
        let promoted: (String, String, i64, i64, i64) = store
            .conn()
            .query_row(
                "SELECT id, rel_path, star, is_missing, representation FROM assets WHERE id = ?1",
                params![&raw_row.0],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(promoted.0, raw_row.0, "asset_id must stay identical on primary promotion");
        assert_eq!(promoted.1, "shoot/DSCF010.JPG");
        assert_eq!(promoted.2, 5, "star metadata must be preserved on primary promotion");
        assert_eq!(promoted.3, 0, "promoted asset must NOT be missing");
        assert_eq!(promoted.4, trove_types::AssetRepresentation::Atomic as i64);

        // 4. Suppression exemption: add bundle_suppression for `raw_jpg:dscf010`, restore RAF, rescan -> MUST NOT re-merge!
        let root_id = store.primary_root_id().unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO bundle_suppressions (root_id, dir_rel, group_key, created_at_ms)
                 VALUES (?1, 'shoot', 'raw_jpg:dscf010', 1000)",
                params![&root_id],
            )
            .unwrap();
        fs::write(root.join("shoot/DSCF010.RAF"), b"FUJIFILMCCD-RAW restored").unwrap();
        store
            .reconcile_paths_with_probe(
                &[root.join("shoot/DSCF010.RAF").to_string_lossy().into_owned()],
                false,
                &v3_probe,
            )
            .unwrap();
        let shoot_count: i64 = store
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM assets WHERE rel_path LIKE 'shoot/%' AND representation = 0",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(shoot_count, 2, "suppressed pair must remain two separate atomic assets");

        // 5. IRON LAW: ZERO private files inside user's mounted directory!
        assert!(!root.join("catalog.sqlite").exists());
        assert!(!root.join("manifest.json").exists());
        assert!(!root.join(".trovelib").exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn phase2_inplace_p1_p3_p7_bundling_burst_guard_and_waveforms() {
        let base = temp_dir("phase2_compound");
        let root = base.join("media_root");
        let state = base.join("state");
        fs::create_dir_all(root.join("seq_pass")).unwrap();
        fs::create_dir_all(root.join("vacation")).unwrap();
        fs::create_dir_all(root.join("stems")).unwrap();
        fs::create_dir_all(root.join("live")).unwrap();
        fs::create_dir_all(&state).unwrap();

        // P3 valid 6-frame PNG sequence
        for i in 1..=6 {
            fs::write(root.join(format!("seq_pass/render_{i:04}.png")), b"\x89PNG\r\n\x1a\nfake").unwrap();
        }
        // Camera burst JPGs with EXIF camera Make/Model -> MUST NOT auto-bundle
        for i in 1..=5 {
            fs::write(root.join(format!("vacation/beach_{i:04}.jpg")), b"\xFF\xD8\xFF\xE0fake\xFF\xD9").unwrap();
        }
        // P7 stems: 3 equal-duration + 1 unequal outlier
        fs::write(root.join("stems/song_full.wav"), b"RIFF0000WAVE").unwrap();
        fs::write(root.join("stems/song_drums.wav"), b"RIFF0000WAVE").unwrap();
        fs::write(root.join("stems/song_bass.wav"), b"RIFF0000WAVE").unwrap();
        fs::write(root.join("stems/song_fx.wav"), b"RIFF0000WAVE").unwrap();
        // P1 Live Photo: still arrives in scan 1, motion MOV arrives in scan 2!
        fs::write(root.join("live/IMG_9001.heic"), b"fakeheic").unwrap();

        let opts = InPlaceOpenOptions {
            initial_scan: Some(false),
            ..Default::default()
        };
        let mut store = Store::open_inplace_in_state_dir(&root, &state, &opts).unwrap();

        let probe = |p: &Path, ext: &str, is_pkg: bool| -> InPlaceFileProbe {
            let mut pr = basic_file_probe(p, ext, is_pkg);
            let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
            if name.starts_with("render_") {
                pr.width = Some(1920.0);
                pr.height = Some(1080.0);
            } else if name.starts_with("beach_") {
                pr.width = Some(4000.0);
                pr.height = Some(3000.0);
                pr.exif = Some(AssetExifRow {
                    asset_id: String::new(),
                    camera: Some("Sony ILCE-7M4".into()),
                    lens: None,
                    iso: None,
                    aperture: None,
                    focal_length: None,
                    shutter_sec: None,
                    taken_at_ms: None,
                    orientation: None,
                    color_space: None,
                    gps_lat: None,
                    gps_lon: None,
                    raw_exif_json: None,
                });
                pr.compound_hint = Some(CompoundHint {
                    has_camera_make: true,
                    ..Default::default()
                });
            } else if name.starts_with("song_") {
                let dur = if name == "song_fx.wav" { 1.0 } else { 4.0 };
                pr.duration_sec = Some(dur);
                pr.audio_waveform = Some(AudioWaveformPayload {
                    peaks: vec![128u8; 144],
                    sample_rate: Some(48_000),
                    bitrate_kbps: Some(1536),
                    bpm: Some(124.0),
                });
                pr.domain_meta = Some(AssetDomainMetaRow {
                    audio_bpm: Some(124.0),
                    audio_key: Some("8A".into()),
                    audio_lufs: Some(-14.2),
                    audio_ucs_cat: Some("MUSCLoop".into()),
                    ..Default::default()
                });
                pr.compound_hint = Some(CompoundHint {
                    duration_sec: Some(dur),
                    ..Default::default()
                });
            } else if name == "IMG_9001.heic" {
                pr.domain_meta = Some(AssetDomainMetaRow {
                    meta_json: Some(r#"{"livePhotoContentId":"ABCD-1234"}"#.into()),
                    ..Default::default()
                });
                pr.compound_hint = Some(CompoundHint {
                    live_photo_content_id: Some("ABCD-1234".into()),
                    ..Default::default()
                });
            } else if name == "IMG_9001.mov" {
                pr.duration_sec = Some(2.6);
                pr.domain_meta = Some(AssetDomainMetaRow {
                    meta_json: Some(r#"{"livePhotoContentId":"ABCD-1234"}"#.into()),
                    ..Default::default()
                });
                pr.compound_hint = Some(CompoundHint {
                    live_photo_content_id: Some("ABCD-1234".into()),
                    duration_sec: Some(2.6),
                    ..Default::default()
                });
            }
            pr
        };

        store.reconcile_paths_with_probe(&[], true, &probe).unwrap();

        // Check P3 sequence bundled with frame_count = 6 and ordered frame_index
        let (seq_id, seq_repr, seq_ck, seq_mc, seq_fc): (String, i64, i64, i64, i64) = store
            .conn()
            .query_row(
                "SELECT id, representation, compound_kind, compound_count, frame_count
                 FROM assets WHERE rel_path = 'seq_pass/render_0001.png'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(seq_repr, trove_types::AssetRepresentation::Compound as i64);
        assert_eq!(seq_ck, trove_types::CompoundKind::ImageSequence as i64);
        assert_eq!(seq_mc, 6);
        assert_eq!(seq_fc, 6, "P3 primary asset frame_count must equal 6");
        let frame_indices: Vec<i64> = {
            let mut st = store
                .conn()
                .prepare("SELECT frame_index FROM asset_members WHERE parent_asset_id = ?1 ORDER BY sort_order ASC")
                .unwrap();
            st.query_map(params![&seq_id], |r| r.get::<_, i64>(0))
                .unwrap()
                .map(|x| x.unwrap())
                .collect()
        };
        assert_eq!(frame_indices, vec![1, 2, 3, 4, 5, 6]);

        // Check camera burst was NOT bundled (5 separate atomic assets)
        let burst_atomic: i64 = store
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM assets WHERE rel_path LIKE 'vacation/%' AND representation = 0",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(burst_atomic, 5, "camera EXIF burst must remain 5 atomic assets");

        // Check P7 stems: song_full primary with 3 members; song_fx remains separate atomic; waveform persisted!
        let (stem_id, stem_ck, stem_mc): (String, i64, i64) = store
            .conn()
            .query_row(
                "SELECT id, compound_kind, compound_count FROM assets WHERE rel_path = 'stems/song_full.wav'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(stem_ck, trove_types::CompoundKind::AudioStems as i64);
        assert_eq!(stem_mc, 3);
        let fx_repr: i64 = store
            .conn()
            .query_row(
                "SELECT representation FROM assets WHERE rel_path = 'stems/song_fx.wav'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(fx_repr, 0, "unequal 1.0s outlier track must stay atomic");
        let peaks = store.load_audio_waveform_peaks(&stem_id).unwrap().unwrap();
        assert_eq!(peaks.len(), 144);

        // Split-batch P1 Live Photo: MOV arrives later -> hydrates HEIC ContentIdentifier from SQLite!
        fs::write(root.join("live/IMG_9001.mov"), b"fakemov").unwrap();
        store
            .reconcile_paths_with_probe(
                &[root.join("live/IMG_9001.mov").to_string_lossy().into_owned()],
                false,
                &probe,
            )
            .unwrap();
        let (lp_repr, lp_ck, lp_mc): (i64, i64, i64) = store
            .conn()
            .query_row(
                "SELECT representation, compound_kind, compound_count FROM assets WHERE rel_path = 'live/IMG_9001.heic'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(lp_repr, trove_types::AssetRepresentation::Compound as i64);
        assert_eq!(lp_ck, trove_types::CompoundKind::LivePhoto as i64);
        assert_eq!(lp_mc, 2);

        // Zero pollution in mounted directory
        assert!(!root.join("catalog.sqlite").exists());
        let _ = fs::remove_dir_all(&base);
    }
}
