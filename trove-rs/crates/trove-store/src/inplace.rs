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
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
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

mod commit;
mod prepare;
mod scan;

pub(crate) use commit::{apply_xmp_sidecar_in_tx, sync_single_asset_fs_folder};
use prepare::load_roots_from_conn;
pub use prepare::reconcile_prepare_lockfree;
#[cfg(test)]
use prepare::resolve_net_reconcile_concurrency;
pub use scan::{
    basic_file_probe, is_asset_package_dir, is_default_ignored_name, is_package_bundle_dir,
    is_skipped_bundle_dir, is_supported_inplace_ext, matches_ignore_globs,
};
use scan::{md_timestamps_ms_ns, CompiledIgnoreGlobs};

pub const PREFIX_HASH_BYTES: usize = 8192;

/// `library_meta` key for bounding parallel network-volume reconciliation threads (`4..=8`, default `6`).
pub const NET_RECONCILE_CONCURRENCY_META_KEY: &str = "net_reconcile_concurrency";
pub const DEFAULT_NET_RECONCILE_CONCURRENCY: usize = 6;
pub const MIN_NET_RECONCILE_CONCURRENCY: usize = 4;
pub const MAX_NET_RECONCILE_CONCURRENCY: usize = 8;
/// SMB / network filesystem timestamp rounding tolerance (2 seconds) for stat-only unchanged detection.
pub const NET_MTIME_TOLERANCE_NS: u64 = 2_000_000_000;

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
    pub mount_subpath: Option<String>,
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
    #[serde(default)]
    pub prefix_hash_reads: usize,
    #[serde(default)]
    pub probed_files: usize,
    #[serde(default)]
    pub xmp_stat_calls: usize,
    pub folders_added: usize,
    pub folders_removed: usize,
    pub offline: bool,
    pub full_scan: bool,
    pub elapsed_ms: u64,
    pub touched_ids: Vec<String>,
    pub touched_folder_ids: Vec<String>,
    pub folders_changed: bool,
}

/// Result returned by `scan_changed_dirs_mtime` and `Store::scan_network_changes`.
/// Used for low-RTT directory mtime polling on network volumes lacking OS FSEvents.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct NetworkDirScanReport {
    pub changed_paths: Vec<String>,
    pub full_scan: bool,
    pub scanned_dirs: usize,
    pub offline: bool,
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

/// Path to `<STATE_DIR>/inplace/<library_id>/net_dir_mtimes.json`.
pub fn inplace_net_dir_mtimes_path(state_dir: &Path, library_id: &str) -> PathBuf {
    state_dir
        .join("inplace")
        .join(library_id)
        .join("net_dir_mtimes.json")
}

fn default_net_dir_mtimes_version() -> u32 {
    1
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct NetDirMtimesDoc {
    #[serde(default = "default_net_dir_mtimes_version")]
    version: u32,
    #[serde(default)]
    dirs: BTreeMap<String, i64>,
}

fn scan_changed_dirs_mtime_at_cache_path(
    root_abs: &Path,
    cache_path: &Path,
    ignore_globs: &[String],
) -> StoreResult<NetworkDirScanReport> {
    if !root_abs.is_dir() || fs::read_dir(root_abs).is_err() {
        return Ok(NetworkDirScanReport {
            changed_paths: Vec::new(),
            full_scan: false,
            scanned_dirs: 0,
            offline: true,
        });
    }

    let prev_doc: Option<NetDirMtimesDoc> = fs::read_to_string(cache_path)
        .ok()
        .and_then(|raw| serde_json::from_str::<NetDirMtimesDoc>(&raw).ok());

    let compiled_globs = CompiledIgnoreGlobs::compile(ignore_globs);
    let mut cur_dirs: BTreeMap<String, i64> = BTreeMap::new();
    let root_mtime_ns = fs::metadata(root_abs)
        .ok()
        .map(|md| md_timestamps_ms_ns(&md).1)
        .unwrap_or(0);
    cur_dirs.insert(String::new(), root_mtime_ns);

    let mut stack: Vec<(PathBuf, String)> = vec![(root_abs.to_path_buf(), String::new())];
    while let Some((dir_abs, dir_rel)) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir_abs) else {
            continue;
        };
        for entry in rd.flatten() {
            let fname_os = entry.file_name();
            let Some(fname) = fname_os.to_str() else {
                continue;
            };
            let rel = if dir_rel.is_empty() {
                fname.to_string()
            } else {
                format!("{dir_rel}/{fname}")
            };
            if is_default_ignored_name(fname) || compiled_globs.matches(&rel, fname) {
                continue;
            }
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if !ft.is_dir() || ft.is_symlink() {
                continue;
            }
            let p = entry.path();
            if is_skipped_bundle_dir(&p) || is_asset_package_dir(&p) {
                continue;
            }
            let mtime_ns = entry
                .metadata()
                .or_else(|_| fs::metadata(&p))
                .ok()
                .map(|md| md_timestamps_ms_ns(&md).1)
                .unwrap_or(0);
            cur_dirs.insert(rel.clone(), mtime_ns);
            stack.push((p, rel));
        }
    }

    let scanned_dirs = cur_dirs.len();
    let (changed_paths, full_scan, should_persist) = match prev_doc {
        None => (Vec::new(), true, true),
        Some(prev) => {
            let mut changed: BTreeSet<String> = BTreeSet::new();
            for (dir_rel, &cur_mt) in &cur_dirs {
                let is_changed = match prev.dirs.get(dir_rel) {
                    None => true,
                    Some(&prev_mt) => prev_mt != cur_mt,
                };
                if is_changed {
                    changed.insert(if dir_rel.is_empty() {
                        ".".to_string()
                    } else {
                        dir_rel.clone()
                    });
                }
            }
            for prev_rel in prev.dirs.keys() {
                if !cur_dirs.contains_key(prev_rel) {
                    changed.insert(if prev_rel.is_empty() {
                        ".".to_string()
                    } else {
                        prev_rel.clone()
                    });
                }
            }
            let dirty = !changed.is_empty();
            (changed.into_iter().collect(), false, dirty)
        }
    };

    if should_persist {
        let doc = NetDirMtimesDoc {
            version: default_net_dir_mtimes_version(),
            dirs: cur_dirs,
        };
        let bytes = serde_json::to_vec(&doc)?;
        write_atomic_bytes(cache_path, &bytes)?;
    }

    Ok(NetworkDirScanReport {
        changed_paths,
        full_scan,
        scanned_dirs,
        offline: false,
    })
}

/// Walk directories under `root_abs`, diff directory mtimes against the persisted snapshot at
/// `<state_dir>/inplace/<library_id>/net_dir_mtimes.json` (atomic write, zero writes inside
/// `root_abs`), and return changed relative directories (`"."` for root) plus `full_scan`.
pub fn scan_changed_dirs_mtime(
    root_abs: &Path,
    state_dir: &Path,
    library_id: &str,
    ignore_globs: &[String],
) -> StoreResult<NetworkDirScanReport> {
    let cache_path = inplace_net_dir_mtimes_path(state_dir, library_id);
    scan_changed_dirs_mtime_at_cache_path(root_abs, &cache_path, ignore_globs)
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
/// zero subprocess overhead). When `ATTR_VOL_UUID` is absent or all-zero on a network mount
/// (SMB/NFS/WebDAV/macFUSE), falls back to deterministic `network_volume_identity` (`netvol:<fs>:<hex16>`).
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
            if let Some(info) = crate::volume_mount_info(path) {
                if info.is_network {
                    return crate::network_volume_identity(&info);
                }
            }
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
        if let Some(info) = crate::volume_mount_info(path) {
            if info.is_network {
                return crate::network_volume_identity(&info);
            }
        }
        None
    }
}

fn compute_mount_subpath(path: &Path, mount_point: &Path) -> Option<String> {
    let norm_p = normalize_path_best_effort(path);
    let norm_m = normalize_path_best_effort(mount_point);
    let rel = norm_p.strip_prefix(&norm_m).ok()?;
    let mut parts: Vec<String> = Vec::new();
    for comp in rel.components() {
        if let Component::Normal(seg) = comp {
            let s = seg.to_string_lossy();
            if !s.is_empty() {
                parts.push(s.into_owned());
            }
        }
    }
    Some(parts.join("/"))
}

/// Compute `path`'s normalized path relative to its volume mount point (e.g. `"Design/Photos"`
/// or `""` for the mount root itself). Used to reconnect network volumes across remounts even
/// when macOS shifts `/Volumes/NAS` -> `/Volumes/NAS-1` and reassigns `root_dev`/`root_ino`.
pub fn mount_subpath_for_path(path: &Path) -> Option<String> {
    let info = crate::volume_mount_info(path)?;
    compute_mount_subpath(path, &info.mount_point)
}

/// Core registry lookup helper separated for deterministic testing with synthetic volume identities.
///
/// Priority order:
/// 1. `(volume_uuid, root_ino)` — survives root directory renames, moves on the same volume, and reboots
///    (for `netvol:*` entries, rejects conflicting `mount_subpath` so synthetic inode reuse cannot mis-match);
/// 1b. `(netvol:* identity, mount_subpath)` — reconnects SMB/NFS shares after remounts that change
///     both `root_dev` and synthetic `root_ino` (and even mountpoint suffix `/Volumes/NAS-1`);
/// 2. `(root_dev, root_ino)` — survives same-session moves/renames;
/// 3. Normalized path (`norm_path` / `abs_path`) — works even when the volume is currently unmounted/offline.
pub fn find_inplace_registry_entry_with_identity<'a>(
    doc: &'a InPlaceRegistryDoc,
    root_dir: &Path,
    vol_uuid: Option<&str>,
    mount_subpath: Option<&str>,
    dev: Option<i64>,
    ino: Option<i64>,
) -> Option<&'a InPlaceRegistryEntry> {
    let norm = norm_path_string(root_dir);
    let raw_trimmed = root_dir
        .to_string_lossy()
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_string();

    let is_netvol = vol_uuid.is_some_and(|vu| vu.starts_with("netvol:"));

    // Priority 1: (volume_uuid, root_ino)
    if let (Some(vu), Some(ri)) = (vol_uuid, ino) {
        if let Some(entry) = doc.roots.iter().find(|e| {
            if e.volume_uuid.as_deref() != Some(vu) || e.root_ino != Some(ri) {
                return false;
            }
            if is_netvol {
                if let (Some(cur_sub), Some(entry_sub)) = (mount_subpath, e.mount_subpath.as_deref()) {
                    return cur_sub == entry_sub;
                }
            }
            true
        }) {
            return Some(entry);
        }
    }

    // Priority 1b: (netvol:* identity, mount_subpath) — survives SMB/NFS remount changing dev/ino/mountpoint
    if is_netvol {
        if let (Some(vu), Some(cur_sub)) = (vol_uuid, mount_subpath) {
            if let Some(entry) = doc.roots.iter().find(|e| {
                e.volume_uuid.as_deref() == Some(vu)
                    && e.mount_subpath.as_deref() == Some(cur_sub)
            }) {
                return Some(entry);
            }
        }
    }

    // Priority 2: (root_dev, root_ino)
    if let (Some(rd), Some(ri)) = (dev, ino) {
        if let Some(entry) = doc.roots.iter().find(|e| {
            if e.root_dev != Some(rd) || e.root_ino != Some(ri) {
                return false;
            }
            if is_netvol {
                if let (Some(cur_sub), Some(entry_sub)) = (mount_subpath, e.mount_subpath.as_deref()) {
                    if cur_sub != entry_sub {
                        return false;
                    }
                }
            }
            true
        }) {
            return Some(entry);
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

/// Find a registered In-Place root entry matching `root_dir` by:
/// 1. `(volume_uuid, root_ino)` — survives root directory renames, moves on the same volume, and reboots;
/// 1b. `(netvol:* identity, mount_subpath)` — survives SMB/NFS remounts changing `root_dev`/`root_ino`;
/// 2. `(root_dev, root_ino)` — survives same-session moves/renames;
/// 3. Normalized path (`norm_path` / `abs_path`) — works even when the volume is currently unmounted/offline.
pub fn find_inplace_registry_entry<'a>(
    doc: &'a InPlaceRegistryDoc,
    root_dir: &Path,
) -> Option<&'a InPlaceRegistryEntry> {
    if root_dir.is_dir() {
        let canon = fs::canonicalize(root_dir).unwrap_or_else(|_| root_dir.to_path_buf());
        let (dev, ino) = path_dev_ino(&canon);
        let vol_uuid = volume_uuid_for_path(&canon);
        let mount_subpath = mount_subpath_for_path(&canon);
        find_inplace_registry_entry_with_identity(
            doc,
            root_dir,
            vol_uuid.as_deref(),
            mount_subpath.as_deref(),
            dev,
            ino,
        )
    } else {
        find_inplace_registry_entry_with_identity(doc, root_dir, None, None, None, None)
    }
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
        let mount_subpath = mount_subpath_for_path(&canon_root);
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
            if mount_subpath.is_some() {
                e.mount_subpath = mount_subpath;
            }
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
                mount_subpath,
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

    /// Low-RTT directory-mtime polling scan across all registered `in_place_roots` for network
    /// volumes lacking OS FSEvents. Persists per-directory mtime snapshots exclusively in
    /// `<STATE_DIR>/inplace/<library_id>/net_dir_mtimes.json` (100% zero writes in user roots).
    ///
    /// Returns absolute directory paths in `changed_paths` (`root_abs` for root-dir changes,
    /// `root_abs.join(rel_dir)` for subdirectories) so multi-root libraries route cleanly into
    /// `reconcile_prepare_lockfree` / `reconcile_paths`.
    pub fn scan_network_changes(&self) -> StoreResult<NetworkDirScanReport> {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "scan_network_changes is only valid for In-Place libraries".into(),
            ));
        }
        if self.offline {
            return Ok(NetworkDirScanReport {
                changed_paths: Vec::new(),
                full_scan: false,
                scanned_dirs: 0,
                offline: true,
            });
        }
        if crate::apple_photos::is_apple_photos_conn(&self.conn) {
            return Ok(NetworkDirScanReport::default());
        }
        let Some(cache_dir) = self.db_path().parent() else {
            return Err(StoreError::InvalidArgument(
                "in-place catalog has no parent state directory".into(),
            ));
        };
        let roots = load_roots_from_conn(&self.conn, &self.root_dir, &self.name)?;
        let mut any_online = false;
        let mut full_scan = false;
        let mut scanned_dirs = 0usize;
        let mut changed_paths: Vec<String> = Vec::new();

        for (idx, root) in roots.iter().enumerate() {
            let root_abs = fs::canonicalize(&root.abs_path)
                .or_else(|_| fs::canonicalize(&self.root_dir))
                .unwrap_or_else(|_| PathBuf::from(&root.abs_path));
            let root_readable = root_abs.is_dir() && fs::read_dir(&root_abs).is_ok();
            if !root_readable {
                continue;
            }
            // Same offline mountpoint shadowing guard as `prepare_single_root_plan`:
            // never overwrite cached mtimes or report changes when a local dir shadows a `netvol:`.
            if let Some(ref stored_vu) = root.volume_uuid {
                if stored_vu.starts_with("netvol:") && !crate::is_network_mount(&root_abs) {
                    continue;
                }
            }
            let ignore_globs: Vec<String> =
                serde_json::from_str(&root.ignore_globs_json).unwrap_or_default();
            let cache_path = if idx == 0 {
                cache_dir.join("net_dir_mtimes.json")
            } else {
                cache_dir.join(format!("net_dir_mtimes_{}.json", root.root_id))
            };
            let rep = scan_changed_dirs_mtime_at_cache_path(&root_abs, &cache_path, &ignore_globs)?;
            if rep.offline {
                continue;
            }
            any_online = true;
            scanned_dirs += rep.scanned_dirs;
            if rep.full_scan {
                full_scan = true;
            } else {
                for rel in rep.changed_paths {
                    let abs = if rel == "." || rel.is_empty() {
                        root_abs.clone()
                    } else {
                        root_abs.join(&rel)
                    };
                    changed_paths.push(abs.to_string_lossy().into_owned());
                }
            }
        }

        if !any_online {
            return Ok(NetworkDirScanReport {
                changed_paths: Vec::new(),
                full_scan: false,
                scanned_dirs: 0,
                offline: true,
            });
        }
        if full_scan {
            changed_paths.clear();
        }
        Ok(NetworkDirScanReport {
            changed_paths,
            full_scan,
            scanned_dirs,
            offline: false,
        })
    }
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
    prefix_hash_reads: usize,
    probed_files: usize,
    xmp_stat_calls: usize,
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
mod tests;
