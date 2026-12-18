//! `trove-store` — Trove Native Library v1 (`.trovelib`) & In-Place SQLite storage engine.
//!
//! Core guarantees:
//! - Links macOS system `/usr/lib/libsqlite3` by default (`bundled-sqlite` feature for fallback).
//! - Every connection unconditionally enforces `WAL`, `synchronous=NORMAL`, `fullfsync=OFF`,
//!   `checkpoint_fullfsync=OFF`, `busy_timeout=5000`, `foreign_keys=ON`.
//! - M1–M3 creates NO `fts_assets` virtual table (1–2 char CJK trigram returns 0 hits).
//! - Single-transaction ACID batch writes with symmetric row-level Undo + Redo logs.

pub mod apple_photos;
pub mod aux_db;
pub mod compound;
pub mod compound_reconcile;
mod conflict_merge;
pub mod inplace;
pub mod read;
pub mod revisions;
pub mod schema;
pub mod tx;
pub mod undo;
pub mod work_records;
pub mod xmp;

mod cas_hash;
mod catalog_read;
pub use catalog_read::TrashEntry;
mod conflict_ops;
mod fts;
mod ingest_sink;
mod maintenance;
mod snapshot;
mod sync_lifecycle;
mod text_search;
pub use text_search::{TextCandidate, TextSource};
use rand::RngCore;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde::{Deserialize, Serialize};
use sha1::{Digest, Sha1};
use std::collections::HashMap;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub use apple_photos::{
    is_apple_photos_conn, is_apple_photos_uri, is_apple_photos_uri_str,
    source_provider_from_conn, ApplePhotosCloudStats, APPLE_PHOTOS_FOLDER_PREFIX,
    APPLE_PHOTOS_ROOT_ID, APPLE_PHOTOS_SOURCE_PROVIDER, APPLE_PHOTOS_URI_PREFIX,
};
pub use compound::{
    detect_bundles_in_dir, parse_audio_stem_suffix, parse_pbr_suffix, parse_sequence_stem,
    pbr_slot_name_to_bits, primary_promotion_score, split_rel_dir_and_stem, strip_pbr_qualifiers,
    BundlePolicy, CandidateAsset, CompoundHint, PlannedBundle, PlannedMember, PBR_SLOT_ALBEDO,
    PBR_SLOT_AO, PBR_SLOT_EMISSIVE, PBR_SLOT_HEIGHT, PBR_SLOT_METALLIC, PBR_SLOT_NORMAL,
    PBR_SLOT_OPACITY, PBR_SLOT_ROUGHNESS, PBR_STRONG_PHYSICAL_MASK,
};
pub use compound_reconcile::{
    is_managed_shard_dir, managed_source_context_for_dir, merge_source_context_into_extra_json,
    parse_source_context_from_extra, promote_primary_if_needed_in_tx, reconcile_dirs_in_tx,
    resolve_managed_logical_dir_and_stem, strip_managed_id_prefix, upsert_audio_waveform_in_tx,
    upsert_text_segments_in_tx, AudioWaveformPayload, CompoundReconcileReport, TextSegmentPayload,
    EXTRA_KEY_SOURCE_CONTEXT, EXTRA_KEY_SOURCE_STEM,
};
pub use conflict_merge::SYNC_TOMBSTONES_SECTION;
pub use inplace::{
    basic_file_probe, find_inplace_registry_entry, inplace_attachments_dir, inplace_catalog_path,
    inplace_net_dir_mtimes_path, inplace_registry_path, is_asset_package_dir,
    is_default_ignored_name, is_package_bundle_dir, is_skipped_bundle_dir,
    is_supported_inplace_ext, load_inplace_registry, matches_ignore_globs,
    normalize_path_best_effort, prefix_sha1_8kb, reconcile_inplace_paths,
    reconcile_prepare_lockfree, resolve_state_attachment_path, save_inplace_registry,
    scan_changed_dirs_mtime, volume_uuid_for_path, InPlaceFileProbe, InPlaceOpenOptions,
    InPlaceRegistryDoc, InPlaceRegistryEntry, InPlaceRootConfig, NetworkDirScanReport,
    ReconcileBatchPlan, ReconcileReport, ReconcileStats, STATE_ATTACHMENTS_PREFIX,
};
pub use read::{
    AssetAiMetaRow, AssetAiMetaSummary, AssetDeltaProjection, AssetDomainMetaRow, AssetExifRow,
    AssetLinkRow, AssetMemberRow, AssetOcrRow, AssetPayloadRow, AssetRow, AssetTextChunkRow,
    AssetV2ExtRow, AssetV3ExtRow, AutoTriageRuleRow, BundleSuppressionRow, CardMetaBatchRow,
    ExclusiveFolderGroupRow, FolderPrivacyFlags, FolderRow, InPlaceRootRow, MoodboardNodeRow,
    MoodboardRow, PersonRow, SavedFilterRow, SmartFolderRow, StackRow, StoreMetaSnapshot,
    StoreProjection, TagGroupRow, TagRow, WatchStat,
};
pub use revisions::{
    revision_media_rel_path, revision_media_rel_path_hlc, CreateRevisionRequest,
    CreateRevisionResult, DeleteRevisionRequest, DeleteRevisionResult, RestoreRevisionRequest,
    RestoreRevisionResult, RevisionEntry, RevisionListResult, REVISION_MEMBER_ROLE,
};
pub use schema::{
    apply_connection_pragmas, check_or_migrate_schema_with_hint, default_backups_dir,
    init_or_validate_schema, init_or_validate_schema_with_backup, is_reserved_attachment_rel,
    validate_schema_readonly, validate_schema_readonly_with_hint, SchemaCheckOutcome,
    COMMON_SAFE_PRAGMAS, FTS5_CREATE_DDL, FTS_AUTO_THRESHOLD, INIT_PRAGMAS_WAL,
    MANAGED_ATTACHMENTS_ALLOWED_SUBDIRS, MANAGED_ATTACHMENTS_RESERVED_SUBDIRS,
    MIN_SUPPORTED_SCHEMA_VERSION, READONLY_CONFLICT_PRAGMAS, SCHEMA_V1_DDL,
    SCHEMA_V2_TABLES_DDL, SCHEMA_V3_TABLES_DDL, SCHEMA_V4_TABLES_DDL, SCHEMA_VERSION,
    SYNC_SAFE_PRAGMAS,
};
pub use tx::{
    format_hlc_b32, hlc_b32_to_ts_ms, next_hlc_b32, topo_sort_folders, AssetAppearances,
    AssetLinkAppearance, AssetMoodboardAppearance, AssetPatch, AssetPreservationRow, AssetRefRow,
    AssetTrailAppearance, AssetUpsert, FolderCreate, FolderPatch, FolderPrivacyUpdate,
    MoodboardEdgeMigrateReport, MoodboardEdgeRow, MoodboardEdgeUpsertResult, MutationReport,
    PreservationFormatRiskEntry, PreservationScrubInput, PreservationScrubReport,
    PreservationSummary, PreservationTierStats, SyncTombstoneRow, TagMutation, TrailStepPatch,
    TrailStepRow, TrailStepTreeNode, VirtualAssetCreate, VirtualAssetUpdate, VisualTrailDetail,
    VisualTrailRow, VisualTrailSummary, WorkflowMutation, DEFAULT_MAX_UNDO_BYTES,
    DEFAULT_MAX_UNDO_STEPS, MAX_VIRTUAL_PAYLOAD_BYTES,
};
pub use undo::{AssetAggregate, HistoryState, UndoOp, UndoRedoResult};
pub use xmp::{
    find_existing_sidecar, full_sidecar_path_for, merge_or_build_xmp_xml, parse_xmp_str,
    read_sidecar_for_asset, read_xmp_file, sidecar_mtime_ns_for_asset, sidecar_path_for,
    target_sidecar_path_for_write, write_sidecar_for_asset, xml_escape, XmpMode, XmpSidecarData,
};

pub use cas_hash::{
    compute_cas_hashes_streaming, hex_lower, sha256_bytes, sha256_file_streaming, Sha256Hasher,
    CAS_PREFIX_BYTES, STREAM_IO_BUF_BYTES,
};
#[doc(hidden)]
pub use conflict_ops::is_cloud_conflict_filename;
pub use conflict_ops::{
    scan_sync_conflict_files, ConflictDiffSample, ConflictInspectReport, ConflictResolveReport,
    ConflictSqliteDiff,
};
pub(crate) use conflict_ops::scan_sync_conflicts_in_dirs;
pub(crate) use fts::detect_fts_table;
pub(crate) use ingest_sink::load_meta_map;
pub use ingest_sink::{probe_library, IngestSink, ProbeResult};
pub use maintenance::{
    AssetCasHash, BitRotCheckOptions, BitRotCheckReport, BitRotCorruptedItem, CompactReport,
    HealthCheckReport, XmpSyncReport,
};
pub use snapshot::SnapshotRestoreReport;
pub(crate) use sync_lifecycle::{
    parse_last_writer_from_meta, path_dev_ino, query_data_version, read_sqlite_change_counter,
    stat_db_file_info,
};
pub use sync_lifecycle::{
    cloud_provider_for_path, effective_is_network_mount, icloud_placeholder_path_for,
    is_cloud_evicted_path, is_cloud_synced_path, is_file_dataless,
    is_managed_network_readonly_path, is_network_mount, is_network_mount_or_ancestor,
    load_net_profile_from_conn, load_net_profile_from_meta, network_fs_type_for_path,
    network_volume_identity, parse_icloud_placeholder_name, peek_net_profile_readonly,
    resolve_safe_state_dir_override, sanitize_mount_from, unsafe_local_state_dir_reason,
    validate_managed_create_mount_info, volume_mount_info, volume_mount_info_or_ancestor,
    CheckpointStats, ExternalChangeStatus, NetProfile, ResumeOutcome, SuspendSnapshot,
    VolumeMountInfo, MACOS_SF_DATALESS, NETWORK_FS_TYPES, NET_PROFILE_META_KEY,
};

#[derive(Debug)]
pub enum StoreError {
    Sql(rusqlite::Error),
    Io(std::io::Error),
    Json(serde_json::Error),
    InvalidArgument(String),
    UnsupportedSchemaVersion(i32),
    NotFound(String),
    Conflict(String),
}

impl fmt::Display for StoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sql(e) => write!(f, "sqlite error: {e}"),
            Self::Io(e) => write!(f, "io error: {e}"),
            Self::Json(e) => write!(f, "json error: {e}"),
            Self::InvalidArgument(m) => write!(f, "invalid argument: {m}"),
            Self::UnsupportedSchemaVersion(v) => write!(
                f,
                "unsupported schema version: {v}（此资源库需要更新版本 Trove，当前支持 Schema v{MIN_SUPPORTED_SCHEMA_VERSION}..=v{SCHEMA_VERSION}）"
            ),
            Self::NotFound(m) => write!(f, "not found: {m}"),
            Self::Conflict(m) => write!(f, "conflict: {m}"),
        }
    }
}

impl std::error::Error for StoreError {}

impl From<rusqlite::Error> for StoreError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sql(e)
    }
}

impl From<std::io::Error> for StoreError {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

impl From<serde_json::Error> for StoreError {
    fn from(e: serde_json::Error) -> Self {
        Self::Json(e)
    }
}

pub type StoreResult<T> = Result<T, StoreError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StoreMode {
    Managed,
    InPlace,
}

impl StoreMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Managed => "managed",
            Self::InPlace => "inplace",
        }
    }
}

/// Unified library kind string contract shared with `trove-ffi` and Swift `LibraryKind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LibraryKind {
    TroveManaged,
    InPlace,
    EagleLegacy,
    PlainDir,
}

impl LibraryKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::TroveManaged => "trove_managed",
            Self::InPlace => "in_place",
            Self::EagleLegacy => "eagle_legacy",
            Self::PlainDir => "plain_dir",
        }
    }
}

/// Default capability flags written to Schema v4 `manifest.json`.
pub fn default_v4_manifest_capabilities() -> Vec<String> {
    vec![
        "schema_v4".to_string(),
        "open_enums".to_string(),
        "sync_tombstones".to_string(),
        "revisions_hlc".to_string(),
        "attachments_reserved_v1".to_string(),
    ]
}

/// On-disk `manifest.json` header inside `<Name>.trovelib/`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ManifestDoc {
    pub format_version: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_reader_schema: Option<u32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub capabilities: Vec<String>,
    pub library_id: String,
    pub mode: String,
    pub name: String,
    pub created_at_ms: i64,
    #[serde(default)]
    pub app_version: String,
}

const DEFAULT_STIGNORE: &str = "\
// Auto-generated by Trove — prevents cloud/Syncthing sync of volatile SQLite lock & journal files
// Tip: enable Sync-Safe Mode (DELETE journal) in Trove settings when syncing over iCloud/Syncthing.
*.sqlite-shm
*.sqlite-wal
*.sqlite-journal
*.tmp
.*.tmp-*
.DS_Store
";

/// Current Unix timestamp in milliseconds (shared single source of truth across `trove-*` crates).
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Read `(fs_dev, fs_ino, file_mtime_ns)` for a file/dir via `symlink_metadata`.
pub fn stat_dev_ino_mtime_ns(path: &Path) -> (Option<i64>, Option<i64>, i64) {
    let Ok(md) = fs::symlink_metadata(path) else {
        return (None, None, 0);
    };
    let mtime_ns = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64), mtime_ns)
    }
    #[cfg(not(unix))]
    {
        (None, None, mtime_ns)
    }
}

/// Recursively copy a directory tree (files and subdirectories).
pub fn copy_dir_recursive(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let dst_path = dst.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir_recursive(&entry.path(), &dst_path)?;
        } else {
            fs::copy(entry.path(), dst_path)?;
        }
    }
    Ok(())
}

/// Best-effort canonicalization that resolves existing ancestors and symlink targets
/// (including dangling symlinks) up to a bounded depth so `path_is_inside` cannot be
/// bypassed by `..` segments or dangling symlinks.
pub(crate) fn canonicalize_best_effort(path: &Path) -> PathBuf {
    fn resolve_inner(p: &Path, depth: u8) -> PathBuf {
        if depth > 16 {
            return p.to_path_buf();
        }
        if let Ok(c) = fs::canonicalize(p) {
            return c;
        }
        let mut cur = p.to_path_buf();
        let mut suffix: Vec<std::ffi::OsString> = Vec::new();
        loop {
            match fs::symlink_metadata(&cur) {
                Ok(meta) => {
                    if meta.file_type().is_symlink() {
                        if let Ok(target) = fs::read_link(&cur) {
                            let mut next = if target.is_absolute() {
                                target
                            } else {
                                cur.parent().unwrap_or_else(|| Path::new("")).join(target)
                            };
                            for seg in suffix.into_iter().rev() {
                                next.push(seg);
                            }
                            return resolve_inner(&next, depth + 1);
                        }
                    }
                    let mut base = fs::canonicalize(&cur).unwrap_or(cur);
                    for seg in suffix.into_iter().rev() {
                        if seg == "." {
                            continue;
                        } else if seg == ".." {
                            base.pop();
                        } else {
                            base.push(seg);
                        }
                    }
                    return base;
                }
                Err(_) => {
                    if let Some(name) = cur.file_name() {
                        suffix.push(name.to_os_string());
                    }
                    if !cur.pop() {
                        break;
                    }
                }
            }
        }
        let mut out = PathBuf::new();
        for comp in p.components() {
            match comp {
                std::path::Component::CurDir => {}
                std::path::Component::ParentDir => {
                    out.pop();
                }
                other => out.push(other.as_os_str()),
            }
        }
        out
    }
    resolve_inner(path, 0)
}

/// Component-wise boundary check verifying `child` stays within `root`.
pub(crate) fn path_is_inside(child: &Path, root: &Path) -> bool {
    let c = canonicalize_best_effort(child);
    let r = canonicalize_best_effort(root);
    c == r || c.starts_with(&r)
}

/// Returns `true` when `a` and `b` both exist and refer to the exact same inode `(dev, ino)`
/// (e.g. a case-only rename on a case-insensitive APFS/HFS+ volume).
pub(crate) fn is_same_inode(a: &Path, b: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        match (fs::symlink_metadata(a), fs::symlink_metadata(b)) {
            (Ok(ma), Ok(mb)) => ma.dev() == mb.dev() && ma.ino() == mb.ino(),
            _ => false,
        }
    }
    #[cfg(not(unix))]
    {
        canonicalize_best_effort(a) == canonicalize_best_effort(b)
    }
}

fn is_cross_device_err(e: &std::io::Error) -> bool {
    #[cfg(unix)]
    {
        e.raw_os_error() == Some(libc::EXDEV)
    }
    #[cfg(not(unix))]
    {
        e.kind() == std::io::ErrorKind::CrossesDevices
    }
}

fn copy_dir_recursive_fsync(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let dst_path = dst.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir_recursive_fsync(&entry.path(), &dst_path)?;
        } else {
            let mut src_f = fs::File::open(entry.path())?;
            let mut dst_f = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&dst_path)?;
            std::io::copy(&mut src_f, &mut dst_f)?;
            dst_f.sync_all()?;
        }
    }
    Ok(())
}

/// Cross-device safe move (`copy + fsync + no-overwrite atomic place + remove`) that refuses
/// to clobber an existing distinct destination path.
pub(crate) fn copy_fsync_remove_no_overwrite(from: &Path, to: &Path) -> StoreResult<()> {
    let from_meta = fs::symlink_metadata(from).map_err(|_| {
        StoreError::NotFound(format!("move source missing: {}", from.display()))
    })?;
    if fs::symlink_metadata(to).is_ok() && !is_same_inode(from, to) {
        return Err(StoreError::Io(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            format!("refusing to overwrite existing destination: {}", to.display()),
        )));
    }
    let parent = to.parent().ok_or_else(|| {
        StoreError::InvalidArgument(format!("destination has no parent dir: {}", to.display()))
    })?;
    fs::create_dir_all(parent)?;
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let nonce = u32::from_le_bytes(rnd);
    let fname = to.file_name().and_then(|s| s.to_str()).unwrap_or("file");
    let tmp = parent.join(format!(".{fname}.mvtmp-{}-{nonce:08x}", std::process::id()));

    if from_meta.is_dir() {
        if let Err(e) = copy_dir_recursive_fsync(from, &tmp) {
            let _ = fs::remove_dir_all(&tmp);
            return Err(StoreError::Io(e));
        }
        if fs::symlink_metadata(to).is_ok() {
            let _ = fs::remove_dir_all(&tmp);
            return Err(StoreError::Io(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                format!("refusing to overwrite existing destination: {}", to.display()),
            )));
        }
        if let Err(e) = fs::rename(&tmp, to) {
            let _ = fs::remove_dir_all(&tmp);
            return Err(StoreError::Io(e));
        }
        if let Err(e) = fs::remove_dir_all(from) {
            let _ = fs::remove_dir_all(to);
            return Err(StoreError::Io(e));
        }
    } else {
        let copy_res = (|| -> std::io::Result<()> {
            let mut src_f = fs::File::open(from)?;
            let mut dst_f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
            std::io::copy(&mut src_f, &mut dst_f)?;
            dst_f.sync_all()?;
            Ok(())
        })();
        if let Err(e) = copy_res {
            let _ = fs::remove_file(&tmp);
            return Err(StoreError::Io(e));
        }
        // Atomic no-overwrite placement via hard_link (EEXIST on race); fall back when
        // target filesystem does not support hard links (e.g. exFAT/FAT32).
        match fs::hard_link(&tmp, to) {
            Ok(()) => {
                let _ = fs::remove_file(&tmp);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                let _ = fs::remove_file(&tmp);
                return Err(StoreError::Io(std::io::Error::new(
                    std::io::ErrorKind::AlreadyExists,
                    format!("refusing to overwrite existing destination: {}", to.display()),
                )));
            }
            Err(_) => {
                if fs::symlink_metadata(to).is_ok() {
                    let _ = fs::remove_file(&tmp);
                    return Err(StoreError::Io(std::io::Error::new(
                        std::io::ErrorKind::AlreadyExists,
                        format!("refusing to overwrite existing destination: {}", to.display()),
                    )));
                }
                if let Err(e) = fs::rename(&tmp, to) {
                    let _ = fs::remove_file(&tmp);
                    return Err(StoreError::Io(e));
                }
            }
        }
        if let Err(e) = fs::remove_file(from) {
            let _ = fs::remove_file(to);
            return Err(StoreError::Io(e));
        }
    }
    Ok(())
}

/// Move `from` to `to` while:
/// 1. Refusing to overwrite any existing distinct-inode target (allows same-inode case-only rename).
/// 2. Falling back to `copy + fsync + atomic no-overwrite place + remove` on `EXDEV` (cross-volume).
pub(crate) fn move_path_no_overwrite_exdev(from: &Path, to: &Path) -> StoreResult<()> {
    if from == to {
        return Ok(());
    }
    if fs::symlink_metadata(from).is_err() {
        return Err(StoreError::NotFound(format!(
            "move source missing: {}",
            from.display()
        )));
    }
    if fs::symlink_metadata(to).is_ok() && !is_same_inode(from, to) {
        return Err(StoreError::Io(std::io::Error::new(
            std::io::ErrorKind::AlreadyExists,
            format!("refusing to overwrite existing destination: {}", to.display()),
        )));
    }
    if let Some(parent) = to.parent() {
        fs::create_dir_all(parent)?;
    }
    match fs::rename(from, to) {
        Ok(()) => Ok(()),
        Err(e) if is_cross_device_err(&e) => copy_fsync_remove_no_overwrite(from, to),
        Err(e) => Err(StoreError::Io(e)),
    }
}

/// Attempt macOS APFS `clonefile(2)` copy-on-write clone.
/// Returns `Ok(true)` if cloned, `Ok(false)` if unsupported/cross-volume (`EXDEV`/`ENOTSUP`/non-macOS)
/// so callers can transparently fall back to byte copy, or `Err(e)` for real I/O errors.
pub fn try_clonefile_macos(src: &Path, dst: &Path) -> std::io::Result<bool> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;

        extern "C" {
            fn clonefile(
                src: *const libc::c_char,
                dst: *const libc::c_char,
                flags: u32,
            ) -> libc::c_int;
        }

        let c_src = CString::new(src.as_os_str().as_bytes()).map_err(|_| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "interior NUL in src path")
        })?;
        let c_dst = CString::new(dst.as_os_str().as_bytes()).map_err(|_| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "interior NUL in dst path")
        })?;

        let rc = unsafe { clonefile(c_src.as_ptr(), c_dst.as_ptr(), 0) };
        if rc == 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        match err.raw_os_error() {
            Some(code)
                if code == libc::EXDEV
                    || code == libc::ENOTSUP
                    || code == libc::EOPNOTSUPP
                    || code == libc::EINVAL
                    || code == libc::ENOSYS
                    || code == libc::EPERM =>
            {
                Ok(false)
            }
            _ => Err(err),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (src, dst);
        Ok(false)
    }
}

/// Map a file extension to an optional MIME string via `trove_types::ext_to_mime`
/// (`None` when the extension falls back to generic `application/octet-stream`).
#[inline]
pub fn guess_mime_from_ext(ext: &str) -> Option<String> {
    let m = trove_types::ext_to_mime(ext);
    if m == "application/octet-stream" {
        None
    } else {
        Some(m.to_string())
    }
}

/// Sanitize a single filename/path segment by replacing illegal path/control characters with `_`,
/// trimming leading/trailing dots & whitespace, capping length to `max_chars` (0 = unlimited),
/// and substituting `fallback` if empty.
pub fn sanitize_filename_segment(raw: &str, fallback: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(raw.len().min(if max_chars > 0 { max_chars } else { raw.len() }));
    for (n, ch) in raw.trim().chars().enumerate() {
        if max_chars > 0 && n >= max_chars {
            break;
        }
        let bad = matches!(ch, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') || ch.is_control();
        out.push(if bad { '_' } else { ch });
    }
    let trimmed = out.trim_matches(|c: char| c == '.' || c.is_whitespace());
    if trimmed.is_empty() {
        fallback.to_string()
    } else {
        trimmed.to_string()
    }
}

/// Generate an immutable UUIDv7-based library ID (`trv_<32 lowercase hex>`).
pub fn generate_library_id() -> String {
    let ts_ms = now_ms().max(0) as u64;
    let mut rnd = [0u8; 10];
    rand::thread_rng().fill_bytes(&mut rnd);

    let mut b = [0u8; 16];
    // 48-bit big-endian Unix ms timestamp
    b[0] = ((ts_ms >> 40) & 0xFF) as u8;
    b[1] = ((ts_ms >> 32) & 0xFF) as u8;
    b[2] = ((ts_ms >> 24) & 0xFF) as u8;
    b[3] = ((ts_ms >> 16) & 0xFF) as u8;
    b[4] = ((ts_ms >> 8) & 0xFF) as u8;
    b[5] = (ts_ms & 0xFF) as u8;
    // Version 7 (0111) + 12 random bits
    b[6] = 0x70 | (rnd[0] & 0x0F);
    b[7] = rnd[1];
    // Variant 10 + 62 random bits
    b[8] = 0x80 | (rnd[2] & 0x3F);
    b[9..16].copy_from_slice(&rnd[3..10]);

    let mut hex = String::with_capacity(36);
    hex.push_str("trv_");
    for byte in b {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

/// Compute a uniform 2-hex-digit shard (`00`..`ff`) and relative path inside `media/`:
/// `<shard2>/<asset_id>__<safe_stem>.<ext>`.
pub fn managed_media_rel_path(asset_id: &str, name: &str, ext: &str) -> String {
    let digest = Sha1::digest(asset_id.as_bytes());
    let shard = digest[0];
    let safe_stem = sanitize_filename_segment(name, "asset", 80);
    let clean_ext = trove_types::norm_ext(ext);
    if clean_ext.is_empty() {
        format!("{shard:02x}/{asset_id}__{safe_stem}")
    } else {
        format!("{shard:02x}/{asset_id}__{safe_stem}.{clean_ext}")
    }
}

pub(crate) fn write_atomic_bytes(path: &Path, data: &[u8]) -> StoreResult<()> {
    let parent = path
        .parent()
        .ok_or_else(|| StoreError::InvalidArgument(format!("no parent for {}", path.display())))?;
    fs::create_dir_all(parent)?;
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let nonce = u32::from_le_bytes(rnd);
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("file");
    let tmp = parent.join(format!(".{fname}.tmp-{}-{nonce:08x}", std::process::id()));
    let write_res = (|| -> std::io::Result<()> {
        let mut f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(data)?;
        f.sync_data()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(StoreError::Io(e));
    }
    if let Err(e) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(StoreError::Io(e));
    }
    Ok(())
}

pub(crate) fn open_connection_conflict_readonly_with_hint(
    db_path: &Path,
    manifest_min_reader_schema: Option<i32>,
) -> StoreResult<(Connection, bool)> {
    let conn = match Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
        Ok(c) => {
            c.execute_batch(READONLY_CONFLICT_PRAGMAS)?;
            // Probe readability; if an uncheckpointed WAL lacks -shm on a read-only open,
            // fall back to opening without writes and immediately locking `PRAGMA query_only = ON`.
            if c.query_row("PRAGMA user_version", [], |r| r.get::<_, i32>(0))
                .is_ok()
            {
                c
            } else {
                drop(c);
                let rw = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
                rw.execute_batch(READONLY_CONFLICT_PRAGMAS)?;
                rw
            }
        }
        Err(_) => {
            let rw = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            rw.execute_batch(READONLY_CONFLICT_PRAGMAS)?;
            rw
        }
    };
    let forward_compat = validate_schema_readonly_with_hint(&conn, manifest_min_reader_schema)?;
    Ok((conn, forward_compat))
}

pub(crate) fn sqlite_immutable_uri(db_path: &Path) -> String {
    let raw = db_path.to_string_lossy();
    let mut encoded = String::with_capacity(raw.len() + 24);
    encoded.push_str("file:");
    for ch in raw.chars() {
        match ch {
            '%' => encoded.push_str("%25"),
            '?' => encoded.push_str("%3F"),
            '#' => encoded.push_str("%23"),
            _ => encoded.push(ch),
        }
    }
    encoded.push_str("?immutable=1");
    encoded
}

/// Strictly read-only SQLite open for `.trovelib` packages located on network mounts
/// (SMB/NFS/WebDAV/FUSE) or with `net_profile = on`.
///
/// Never opens with `SQLITE_OPEN_READ_WRITE`, never runs schema migrations, and performs
/// zero disk writes. Falls back to URI `?immutable=1` if SMB/NFS byte-range locking or
/// WAL `-shm` creation fails under read-only open.
pub(crate) fn open_connection_network_readonly_with_hint(
    db_path: &Path,
    manifest_min_reader_schema: Option<i32>,
) -> StoreResult<(Connection, bool)> {
    let open_immutable = || -> StoreResult<Connection> {
        let uri = sqlite_immutable_uri(db_path);
        let imm = Connection::open_with_flags(
            &uri,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI,
        )?;
        imm.execute_batch(READONLY_CONFLICT_PRAGMAS)?;
        let _ = imm.execute_batch("PRAGMA foreign_keys = ON;");
        Ok(imm)
    };

    let conn = match Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
        Ok(c) => {
            let ok = c.execute_batch(READONLY_CONFLICT_PRAGMAS).is_ok()
                && c.execute_batch("PRAGMA foreign_keys = ON;").is_ok()
                && c.query_row("PRAGMA user_version", [], |r| r.get::<_, i32>(0))
                    .is_ok();
            if ok {
                c
            } else {
                drop(c);
                open_immutable()?
            }
        }
        Err(_) => open_immutable()?,
    };
    let forward_compat = validate_schema_readonly_with_hint(&conn, manifest_min_reader_schema)?;
    Ok((conn, forward_compat))
}

pub(crate) fn load_store_xmp_mode(conn: &Connection, mode: StoreMode, meta: &HashMap<String, String>) -> XmpMode {
    if mode == StoreMode::InPlace {
        if let Ok(Some(raw)) = conn
            .query_row("SELECT xmp_mode FROM in_place_roots ORDER BY root_id LIMIT 1", [], |r| {
                r.get::<_, String>(0)
            })
            .optional()
        {
            if let Some(parsed) = XmpMode::parse(&raw) {
                return parsed;
            }
        }
    }
    meta.get("xmp_mode")
        .and_then(|s| XmpMode::parse(s))
        .unwrap_or(XmpMode::Off)
}


/// Main handle to a Trove Native SQLite catalog (Managed `.trovelib` or In-Place).
pub struct Store {
    pub(crate) conn: Connection,
    pub(crate) mode: StoreMode,
    library_id: String,
    pub(crate) name: String,
    pub(crate) root_dir: PathBuf,
    db_path: PathBuf,
    sync_safe_mode: bool,
    sync_conflict_files: Vec<String>,
    pub(crate) xmp_mode: XmpMode,
    pub(crate) fts_enabled: bool,
    pub(crate) offline: bool,
    pub(crate) forward_compat_readonly: bool,
    pub(crate) network_mount_readonly: bool,
    pub(crate) net_profile: NetProfile,
    suspended: bool,
    suspend_snapshot: Option<SuspendSnapshot>,
    last_seen_dev: Option<i64>,
    last_seen_ino: Option<i64>,
    last_seen_mtime_ms: Option<i64>,
    last_seen_change_counter: Option<u32>,
    last_seen_data_version: i64,
    pub(crate) device_id: Option<String>,
    pub(crate) device_host: Option<String>,
    last_writer_device: Option<String>,
    last_writer_host: Option<String>,
    last_writer_ts_ms: Option<i64>,
    pub(crate) quarantine_roots: Vec<PathBuf>,
}

impl Store {
    /// Guard invoked by every mutating `Store` API: refuses all writes when the store is
    /// suspended for cloud coordination, forward-compat read-only, OR when cloud-sync conflict
    /// copies are present so Trove NEVER silently overwrites conflicted/syncing/newer-schema state.
    pub(crate) fn ensure_not_conflicted(&self) -> StoreResult<()> {
        if self.offline {
            return Err(StoreError::Conflict(
                "拒绝写入：原位库处于离线只读预览模式（offline），请重新挂载原位目录后再写入"
                    .into(),
            ));
        }
        if self.forward_compat_readonly {
            return Err(StoreError::Conflict(
                "拒绝写入：此资源库由更新版本的 Trove 创建，当前版本已自动降级为只读预览模式".into(),
            ));
        }
        if self.network_mount_readonly {
            return Err(StoreError::Conflict(
                "拒绝写入：.trovelib 资源库位于网络挂载卷（SMB/NFS/WebDAV），已自动锁定为只读保护模式；请改用原位挂载（In-Place）或移至本地磁盘后再写入（Refused: .trovelib on network volume is read-only; use In-Place mount or move to a local disk）".into(),
            ));
        }
        if self.suspended {
            return Err(StoreError::Conflict(
                "拒绝写入：数据库句柄已为云同步挂起（suspended），请等待同步恢复后再写入".into(),
            ));
        }
        if !self.sync_conflict_files.is_empty() {
            return Err(StoreError::Conflict(format!(
                "拒绝写入：检测到云同步冲突副本（{}），当前库已自动锁定为只读保护态，请先手工核对并移走冲突文件后再重开",
                self.sync_conflict_files.join(", ")
            )));
        }
        Ok(())
    }

    /// Create a brand-new Managed `.trovelib` package at `path`.
    /// Auto-enables Sync-Safe Mode (`journal_mode=DELETE`) when `path` resides in a cloud-synced directory.
    pub fn create_managed(path: &Path, name: &str) -> StoreResult<Self> {
        Self::create_managed_with_options(path, name, None)
    }

    /// Create a brand-new Managed `.trovelib` package at `path` with optional explicit `sync_safe_mode`.
    /// When `sync_safe_mode` is `None`, auto-enables Sync-Safe Mode (`journal_mode=DELETE`) for ALL
    /// recognized cloud-synced directories (iCloud, Dropbox, OneDrive, Google Drive, Syncthing,
    /// Box, pCloud, MEGA, Nextcloud, Nutstore/坚果云, macOS CloudStorage).
    pub fn create_managed_with_options(
        path: &Path,
        name: &str,
        sync_safe_mode: Option<bool>,
    ) -> StoreResult<Self> {
        let mount_info = volume_mount_info_or_ancestor(path);
        validate_managed_create_mount_info(mount_info.as_ref(), NetProfile::Auto, path)?;

        let clean_name = name.trim();
        let display_name = if clean_name.is_empty() {
            path.file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("Trove Library")
                .to_string()
        } else {
            clean_name.to_string()
        };

        let manifest_path = path.join("manifest.json");
        let db_path = path.join("catalog.sqlite");
        if manifest_path.exists() || db_path.exists() {
            return Err(StoreError::Conflict(format!(
                "managed library already exists at {}",
                path.display()
            )));
        }

        fs::create_dir_all(path.join("media"))?;
        fs::create_dir_all(path.join("attachments"))?;
        write_atomic_bytes(&path.join(".stignore"), DEFAULT_STIGNORE.as_bytes())?;

        let created_at = now_ms();
        let library_id = generate_library_id();
        let manifest = ManifestDoc {
            format_version: SCHEMA_VERSION as u32,
            min_reader_schema: Some(SCHEMA_VERSION as u32),
            capabilities: default_v4_manifest_capabilities(),
            library_id: library_id.clone(),
            mode: StoreMode::Managed.as_str().to_string(),
            name: display_name.clone(),
            created_at_ms: created_at,
            app_version: env!("CARGO_PKG_VERSION").to_string(),
        };
        let manifest_bytes = serde_json::to_vec_pretty(&manifest)?;
        write_atomic_bytes(&manifest_path, &manifest_bytes)?;

        let conn = Connection::open_with_flags(
            &db_path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
        )?;
        apply_connection_pragmas(&conn)?;
        init_or_validate_schema(&conn)?;

        let canon_root = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let canon_db = fs::canonicalize(&db_path).unwrap_or(db_path);
        let (dev, ino, mtime_ms) = stat_db_file_info(&canon_db);
        let cc = read_sqlite_change_counter(&canon_db);
        let dv = query_data_version(&conn);

        let mut store = Self {
            conn,
            mode: StoreMode::Managed,
            library_id: library_id.clone(),
            name: display_name.clone(),
            root_dir: canon_root.clone(),
            db_path: canon_db,
            sync_safe_mode: false,
            sync_conflict_files: Vec::new(),
            xmp_mode: XmpMode::Off,
            fts_enabled: false,
            offline: false,
            forward_compat_readonly: false,
            network_mount_readonly: false,
            net_profile: NetProfile::Auto,
            suspended: false,
            suspend_snapshot: None,
            last_seen_dev: dev,
            last_seen_ino: ino,
            last_seen_mtime_ms: mtime_ms,
            last_seen_change_counter: cc,
            last_seen_data_version: dv,
            device_id: None,
            device_host: None,
            last_writer_device: None,
            last_writer_host: None,
            last_writer_ts_ms: None,
            quarantine_roots: Vec::new(),
        };
        store.seed_library_meta(&library_id, StoreMode::Managed, &display_name, created_at)?;
        let effective_sync_safe = sync_safe_mode.unwrap_or_else(|| {
            is_cloud_synced_path(path) || is_cloud_synced_path(&canon_root)
        });
        if effective_sync_safe {
            store.set_sync_safe_mode(true)?;
        } else if sync_safe_mode == Some(false) {
            store.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode_explicit', '1')
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [],
            )?;
        }
        store.refresh_file_fingerprint();
        Ok(store)
    }

    /// Open an existing Managed `.trovelib` package at `path`.
    /// - If sync-conflict files are detected, opens in strict read-only protection mode
    ///   (`has_sync_conflict() == true`, `is_writable() == false`) with zero disk writes.
    /// - If `format_version > SCHEMA_VERSION` (or `user_version > SCHEMA_VERSION`) while
    ///   `min_reader_schema <= SCHEMA_VERSION`, automatically downgrades to strict read-only
    ///   forward-compatible preview mode (`is_forward_compat_readonly() == true`, `is_writable() == false`).
    pub fn open_managed(path: &Path) -> StoreResult<Self> {
        let manifest_path = path.join("manifest.json");
        let db_path = path.join("catalog.sqlite");
        if !manifest_path.is_file() || !db_path.is_file() {
            return Err(StoreError::NotFound(format!(
                "not a valid .trovelib package: {}",
                path.display()
            )));
        }
        let manifest_raw = fs::read_to_string(&manifest_path)?;
        let manifest: ManifestDoc = serde_json::from_str(&manifest_raw)?;
        let manifest_newer_schema = manifest.format_version > SCHEMA_VERSION as u32;
        let manifest_min_reader_i32 = if manifest_newer_schema {
            manifest.min_reader_schema.map(|v| v as i32)
        } else {
            None
        };
        if manifest_newer_schema {
            if let Some(min_r) = manifest.min_reader_schema {
                if min_r > SCHEMA_VERSION as u32 {
                    return Err(StoreError::UnsupportedSchemaVersion(
                        manifest.format_version as i32,
                    ));
                }
            }
        }

        let conflicts = scan_sync_conflict_files(path);
        let net_mount_ro = is_network_mount(path)
            || is_network_mount(&db_path)
            || peek_net_profile_readonly(&db_path) == NetProfile::On;
        let (conn, forward_compat_readonly, network_mount_readonly) = if net_mount_ro {
            let (c, db_fc) =
                open_connection_network_readonly_with_hint(&db_path, manifest_min_reader_i32)?;
            if manifest_newer_schema && !db_fc && manifest.min_reader_schema.is_none() {
                return Err(StoreError::UnsupportedSchemaVersion(
                    manifest.format_version as i32,
                ));
            }
            (c, db_fc || manifest_newer_schema, true)
        } else if !conflicts.is_empty() || manifest_newer_schema {
            let (c, db_fc) =
                open_connection_conflict_readonly_with_hint(&db_path, manifest_min_reader_i32)?;
            if manifest_newer_schema && !db_fc && manifest.min_reader_schema.is_none() {
                return Err(StoreError::UnsupportedSchemaVersion(
                    manifest.format_version as i32,
                ));
            }
            (c, db_fc || manifest_newer_schema, false)
        } else {
            let c = Connection::open_with_flags(&db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            c.execute_batch(COMMON_SAFE_PRAGMAS)?;
            let ver: i32 = c.query_row("PRAGMA user_version", [], |r| r.get(0))?;
            if ver == 0 {
                apply_connection_pragmas(&c)?;
            }
            let outcome = check_or_migrate_schema_with_hint(
                &c,
                Some(&db_path),
                None,
                manifest_min_reader_i32,
            )?;
            let fc = matches!(outcome, SchemaCheckOutcome::ForwardCompatReadOnly { .. });
            if !fc
                && (manifest.format_version < SCHEMA_VERSION as u32
                    || manifest.min_reader_schema.is_none()
                    || manifest.capabilities.is_empty())
            {
                let mut updated = manifest.clone();
                updated.format_version = SCHEMA_VERSION as u32;
                if updated.min_reader_schema.is_none() {
                    updated.min_reader_schema = Some(SCHEMA_VERSION as u32);
                }
                if updated.capabilities.is_empty() {
                    updated.capabilities = default_v4_manifest_capabilities();
                }
                if let Ok(bytes) = serde_json::to_vec_pretty(&updated) {
                    let _ = write_atomic_bytes(&manifest_path, &bytes);
                }
            }
            (c, fc, false)
        };

        let meta = load_meta_map(&conn)?;
        let net_profile = load_net_profile_from_meta(&meta);
        let library_id = meta
            .get("library_id")
            .cloned()
            .filter(|s| !s.is_empty())
            .unwrap_or(manifest.library_id);
        let name = meta
            .get("name")
            .cloned()
            .filter(|s| !s.is_empty())
            .unwrap_or(manifest.name);
        let sync_safe = meta
            .get("sync_safe_mode")
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        if conflicts.is_empty() && !forward_compat_readonly && !network_mount_readonly {
            if sync_safe {
                conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                conn.execute_batch(INIT_PRAGMAS_WAL)?;
            }
        }
        let xmp_mode = load_store_xmp_mode(&conn, StoreMode::Managed, &meta);
        let fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        let canon_db = fs::canonicalize(&db_path).unwrap_or(db_path);
        let (dev, ino, mtime_ms) = stat_db_file_info(&canon_db);
        let cc = read_sqlite_change_counter(&canon_db);
        let dv = query_data_version(&conn);

        let sync_safe_explicit = meta
            .get("sync_safe_mode_explicit")
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        let mut store = Self {
            conn,
            mode: StoreMode::Managed,
            library_id,
            name,
            root_dir: fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf()),
            db_path: canon_db,
            sync_safe_mode: sync_safe,
            sync_conflict_files: conflicts,
            xmp_mode,
            fts_enabled,
            offline: false,
            forward_compat_readonly,
            network_mount_readonly,
            net_profile,
            suspended: false,
            suspend_snapshot: None,
            last_seen_dev: dev,
            last_seen_ino: ino,
            last_seen_mtime_ms: mtime_ms,
            last_seen_change_counter: cc,
            last_seen_data_version: dv,
            device_id: None,
            device_host: None,
            last_writer_device: lw_dev,
            last_writer_host: lw_host,
            last_writer_ts_ms: lw_ts,
            quarantine_roots: Vec::new(),
        };
        if store.is_writable() {
            // Auto-upgrade to Sync-Safe (`DELETE`) if a WAL library was moved into any cloud-synced
            // folder (Dropbox/OneDrive/Google Drive/Syncthing/iCloud/Box/pCloud/MEGA/Nextcloud/坚果云),
            // unless the user explicitly opted out (`sync_safe_mode_explicit == '1'`).
            if !store.sync_safe_mode
                && !sync_safe_explicit
                && (is_cloud_synced_path(path) || is_cloud_synced_path(&store.root_dir))
            {
                store.set_sync_safe_mode(true)?;
            }
            let _ = store.maybe_ensure_fts_index();
            store.refresh_file_fingerprint();
        }
        Ok(store)
    }

    /// Open or initialize an In-Place catalog stored out-of-library at `db_path`
    /// while mounting `root_dir` with ZERO files written inside `root_dir`.
    /// If `root_dir` is offline/unmounted while `db_path` already exists, opens in offline preview mode.
    pub fn open_inplace(
        db_path: &Path,
        root_dir: &Path,
        name: Option<&str>,
        ignore_globs: Option<&[String]>,
        xmp_mode: Option<&str>,
    ) -> StoreResult<Self> {
        if !root_dir.is_dir() {
            if db_path.is_file() {
                return Self::open_inplace_offline(db_path, root_dir);
            }
            return Err(StoreError::NotFound(format!(
                "in-place root directory does not exist: {}",
                root_dir.display()
            )));
        }
        let vol_uuid = volume_uuid_for_path(root_dir);
        Self::open_inplace_with_identity(
            db_path,
            root_dir,
            None,
            name,
            ignore_globs,
            xmp_mode,
            vol_uuid.as_deref(),
        )
    }

    pub(crate) fn open_inplace_with_identity(
        db_path: &Path,
        root_dir: &Path,
        preferred_library_id: Option<&str>,
        name: Option<&str>,
        ignore_globs: Option<&[String]>,
        xmp_mode: Option<&str>,
        volume_uuid: Option<&str>,
    ) -> StoreResult<Self> {
        if !root_dir.is_dir() {
            return Err(StoreError::NotFound(format!(
                "in-place root directory does not exist: {}",
                root_dir.display()
            )));
        }
        let xmp = xmp_mode.unwrap_or("off");
        if XmpMode::parse(xmp).is_none() {
            return Err(StoreError::InvalidArgument(format!(
                "invalid xmp_mode: {xmp}"
            )));
        }
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent)?;
        }

        let canon_root = fs::canonicalize(root_dir).unwrap_or_else(|_| root_dir.to_path_buf());
        let display_name = name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| {
                canon_root
                    .file_name()
                    .and_then(|s| s.to_str())
                    .map(str::to_string)
            })
            .unwrap_or_else(|| "In-Place Folder".to_string());

        // In-Place iron law: NEVER scan the user's original directory (`canon_root`) for cloud
        // sync conflicts; only inspect the out-of-library `STATE_DIR/inplace/<id>/` catalog dir.
        let conflicts = db_path
            .parent()
            .map(scan_sync_conflict_files)
            .unwrap_or_default();

        if !conflicts.is_empty() && db_path.is_file() {
            let (conn, forward_compat_readonly) =
                open_connection_conflict_readonly_with_hint(db_path, None)?;
            let meta = load_meta_map(&conn)?;
            let library_id = meta
                .get("library_id")
                .cloned()
                .filter(|s| !s.is_empty())
                .or_else(|| preferred_library_id.map(str::to_string))
                .unwrap_or_else(generate_library_id);
            let final_name = meta
                .get("name")
                .cloned()
                .filter(|s| !s.is_empty())
                .unwrap_or(display_name);
            let sync_safe = meta
                .get("sync_safe_mode")
                .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
            let xmp_cur = load_store_xmp_mode(&conn, StoreMode::InPlace, &meta);
            let net_profile = load_net_profile_from_meta(&meta);
            let fts_enabled = detect_fts_table(&conn);
            let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
            let canon_db = fs::canonicalize(db_path).unwrap_or_else(|_| db_path.to_path_buf());
            let (dev, ino, mtime_ms) = stat_db_file_info(&canon_db);
            let cc = read_sqlite_change_counter(&canon_db);
            let dv = query_data_version(&conn);
            return Ok(Self {
                conn,
                mode: StoreMode::InPlace,
                library_id,
                name: final_name,
                root_dir: canon_root,
                db_path: canon_db,
                sync_safe_mode: sync_safe,
                sync_conflict_files: conflicts,
                xmp_mode: xmp_cur,
                fts_enabled,
                offline: false,
                forward_compat_readonly,
                network_mount_readonly: false,
                net_profile,
                suspended: false,
                suspend_snapshot: None,
                last_seen_dev: dev,
                last_seen_ino: ino,
                last_seen_mtime_ms: mtime_ms,
                last_seen_change_counter: cc,
                last_seen_data_version: dv,
                device_id: None,
                device_host: None,
                last_writer_device: lw_dev,
                last_writer_host: lw_host,
                last_writer_ts_ms: lw_ts,
                quarantine_roots: Vec::new(),
            });
        }

        let conn = Connection::open_with_flags(
            db_path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
        )?;
        conn.execute_batch(COMMON_SAFE_PRAGMAS)?;
        let ver: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if ver == 0 {
            apply_connection_pragmas(&conn)?;
        }
        let outcome = check_or_migrate_schema_with_hint(&conn, Some(db_path), None, None)?;
        let forward_compat_readonly =
            matches!(outcome, SchemaCheckOutcome::ForwardCompatReadOnly { .. });

        let meta = load_meta_map(&conn)?;
        let now = now_ms();
        let (library_id, final_name, sync_safe) = if let Some(existing_id) =
            meta.get("library_id").filter(|s| !s.is_empty())
        {
            let nm = name
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .or_else(|| meta.get("name").cloned().filter(|s| !s.is_empty()))
                .unwrap_or_else(|| display_name.clone());
            let ss = meta
                .get("sync_safe_mode")
                .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
            (existing_id.clone(), nm, ss)
        } else {
            let new_id = preferred_library_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(generate_library_id);
            (new_id, display_name.clone(), false)
        };

        if !forward_compat_readonly {
            if sync_safe {
                conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                conn.execute_batch(INIT_PRAGMAS_WAL)?;
            }
        }
        let net_profile = load_net_profile_from_meta(&meta);
        let fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        let canon_db = fs::canonicalize(db_path).unwrap_or_else(|_| db_path.to_path_buf());
        let (dev, ino, mtime_ms) = stat_db_file_info(&canon_db);
        let cc = read_sqlite_change_counter(&canon_db);
        let dv = query_data_version(&conn);

        let mut store = Self {
            conn,
            mode: StoreMode::InPlace,
            library_id: library_id.clone(),
            name: final_name.clone(),
            root_dir: canon_root.clone(),
            db_path: canon_db,
            sync_safe_mode: sync_safe,
            sync_conflict_files: conflicts,
            xmp_mode: XmpMode::Off,
            fts_enabled,
            offline: false,
            forward_compat_readonly,
            network_mount_readonly: false,
            net_profile,
            suspended: false,
            suspend_snapshot: None,
            last_seen_dev: dev,
            last_seen_ino: ino,
            last_seen_mtime_ms: mtime_ms,
            last_seen_change_counter: cc,
            last_seen_data_version: dv,
            device_id: None,
            device_host: None,
            last_writer_device: lw_dev,
            last_writer_host: lw_host,
            last_writer_ts_ms: lw_ts,
            quarantine_roots: Vec::new(),
        };

        if !forward_compat_readonly {
            if !meta.contains_key("library_id") {
                store.seed_library_meta(&library_id, StoreMode::InPlace, &final_name, now)?;
            } else if name.map(str::trim).is_some_and(|s| !s.is_empty()) {
                store.conn.execute(
                    "INSERT INTO library_meta (key, value) VALUES ('name', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    params![final_name],
                )?;
            }

            // Upsert primary in-place root record (root_id = "rt_primary" or existing primary root)
            let (rdev, rino) = path_dev_ino(&canon_root);
            let abs_str = canon_root.to_string_lossy().into_owned();
            let globs_json = serde_json::to_string(&ignore_globs.unwrap_or(&[]))?;
            let existing_root_id: Option<String> = store
                .conn
                .query_row("SELECT root_id FROM in_place_roots LIMIT 1", [], |r| r.get(0))
                .optional()?;
            let root_id = existing_root_id.unwrap_or_else(|| "rt_primary".to_string());
            store.conn.execute(
                "INSERT INTO in_place_roots (root_id, label, abs_path, volume_uuid, root_dev, root_ino, ignore_globs_json, xmp_mode)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(root_id) DO UPDATE SET
                   label = excluded.label,
                   abs_path = excluded.abs_path,
                   volume_uuid = COALESCE(excluded.volume_uuid, in_place_roots.volume_uuid),
                   root_dev = excluded.root_dev,
                   root_ino = excluded.root_ino,
                   ignore_globs_json = CASE WHEN ?9 THEN excluded.ignore_globs_json ELSE in_place_roots.ignore_globs_json END,
                   xmp_mode = CASE WHEN ?10 THEN excluded.xmp_mode ELSE in_place_roots.xmp_mode END",
                params![
                    root_id,
                    final_name,
                    abs_str,
                    volume_uuid,
                    rdev,
                    rino,
                    globs_json,
                    xmp,
                    ignore_globs.is_some(),
                    xmp_mode.is_some(),
                ],
            )?;
        }
        store.xmp_mode = load_store_xmp_mode(&store.conn, StoreMode::InPlace, &meta);
        if store.is_writable() {
            let _ = store.maybe_ensure_fts_index();
            store.refresh_file_fingerprint();
        }

        Ok(store)
    }

    /// Open an existing out-of-library In-Place catalog in offline read-only preview mode
    /// when its mounted root volume is disconnected or inaccessible.
    pub(crate) fn open_inplace_offline(db_path: &Path, fallback_root_dir: &Path) -> StoreResult<Self> {
        if !db_path.is_file() {
            return Err(StoreError::NotFound(format!(
                "in-place catalog not found: {}",
                db_path.display()
            )));
        }
        let conflicts = db_path
            .parent()
            .map(scan_sync_conflict_files)
            .unwrap_or_default();
        // Always open offline catalogs strictly read-only (`PRAGMA query_only = ON`) so no
        // schema writes, journal-mode changes, or accidental mutations can happen while offline.
        let (conn, forward_compat_readonly) =
            open_connection_conflict_readonly_with_hint(db_path, None)?;

        let meta = load_meta_map(&conn)?;
        let library_id = meta
            .get("library_id")
            .cloned()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(generate_library_id);
        let name = meta
            .get("name")
            .cloned()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                fallback_root_dir
                    .file_name()
                    .and_then(|s| s.to_str())
                    .map(str::to_string)
            })
            .unwrap_or_else(|| "Offline Folder".to_string());
        let sync_safe = meta
            .get("sync_safe_mode")
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        let stored_root: Option<String> = conn
            .query_row("SELECT abs_path FROM in_place_roots LIMIT 1", [], |r| r.get(0))
            .optional()?;
        let root_dir = stored_root
            .map(PathBuf::from)
            .unwrap_or_else(|| fallback_root_dir.to_path_buf());
        let xmp_mode = load_store_xmp_mode(&conn, StoreMode::InPlace, &meta);
        let net_profile = load_net_profile_from_meta(&meta);
        let fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        let canon_db = fs::canonicalize(db_path).unwrap_or_else(|_| db_path.to_path_buf());
        let (dev, ino, mtime_ms) = stat_db_file_info(&canon_db);
        let cc = read_sqlite_change_counter(&canon_db);
        let dv = query_data_version(&conn);

        Ok(Self {
            conn,
            mode: StoreMode::InPlace,
            library_id,
            name,
            root_dir,
            db_path: canon_db,
            sync_safe_mode: sync_safe,
            sync_conflict_files: conflicts,
            xmp_mode,
            fts_enabled,
            offline: true,
            forward_compat_readonly,
            network_mount_readonly: false,
            net_profile,
            suspended: false,
            suspend_snapshot: None,
            last_seen_dev: dev,
            last_seen_ino: ino,
            last_seen_mtime_ms: mtime_ms,
            last_seen_change_counter: cc,
            last_seen_data_version: dv,
            device_id: None,
            device_host: None,
            last_writer_device: lw_dev,
            last_writer_host: lw_host,
            last_writer_ts_ms: lw_ts,
            quarantine_roots: Vec::new(),
        })
    }

    fn seed_library_meta(
        &mut self,
        library_id: &str,
        mode: StoreMode,
        name: &str,
        created_at_ms: i64,
    ) -> StoreResult<()> {
        let tx = self.conn.transaction()?;
        let entries: [(&str, String); 9] = [
            ("schema_version", SCHEMA_VERSION.to_string()),
            ("min_reader_schema", SCHEMA_VERSION.to_string()),
            ("library_id", library_id.to_string()),
            ("mode", mode.as_str().to_string()),
            ("name", name.to_string()),
            ("created_at_ms", created_at_ms.to_string()),
            ("updated_at_ms", created_at_ms.to_string()),
            ("undo_cursor", "0".to_string()),
            ("sync_safe_mode", "0".to_string()),
        ];
        {
            let mut stmt = tx.prepare(
                "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            )?;
            for (k, v) in &entries {
                stmt.execute(params![k, v])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn is_offline(&self) -> bool {
        self.offline
    }

    /// Return the primary root ID (`"managed"` for Managed `.trovelib`, or the primary
    /// `in_place_roots.root_id` such as `"rt_primary"` for In-Place libraries).
    pub fn primary_root_id(&self) -> StoreResult<String> {
        if self.mode == StoreMode::Managed {
            return Ok("managed".to_string());
        }
        let rid: Option<String> = self
            .conn
            .query_row("SELECT root_id FROM in_place_roots ORDER BY root_id LIMIT 1", [], |r| {
                r.get(0)
            })
            .optional()?;
        Ok(rid.unwrap_or_else(|| "rt_primary".to_string()))
    }

    /// Load all registered `in_place_roots` rows from SQLite.
    pub fn in_place_roots(&self) -> StoreResult<Vec<InPlaceRootRow>> {
        let mut stmt = self.conn.prepare(
            "SELECT root_id, label, abs_path, volume_uuid, root_dev, root_ino, ignore_globs_json, xmp_mode \
             FROM in_place_roots ORDER BY root_id",
        )?;
        let rows = stmt.query_map([], |r| {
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
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn mode(&self) -> StoreMode {
        self.mode
    }

    pub fn library_kind(&self) -> LibraryKind {
        match self.mode {
            StoreMode::Managed => LibraryKind::TroveManaged,
            StoreMode::InPlace => LibraryKind::InPlace,
        }
    }

    pub fn library_id(&self) -> &str {
        &self.library_id
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn root_dir(&self) -> &Path {
        &self.root_dir
    }

    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    pub fn is_sync_safe_mode(&self) -> bool {
        self.sync_safe_mode
    }

    pub fn has_sync_conflict(&self) -> bool {
        !self.sync_conflict_files.is_empty()
    }

    pub fn sync_conflict_files(&self) -> &[String] {
        &self.sync_conflict_files
    }

    pub fn conn(&self) -> &Connection {
        &self.conn
    }

    pub fn conn_mut(&mut self) -> &mut Connection {
        &mut self.conn
    }

    /// Resolve an asset's absolute path for either Managed (`<root>/media/<rel_path>`)
    /// or In-Place (`<in_place_root>/<rel_path>`).
    pub fn resolve_asset_abs_path(&self, root_id: &str, rel_path: &str) -> StoreResult<PathBuf> {
        let rel = rel_path.trim_start_matches('/');
        if self.mode == StoreMode::Managed || root_id == "managed" {
            return Ok(self.root_dir.join("media").join(rel));
        }
        let base: Option<String> = self
            .conn
            .query_row(
                "SELECT abs_path FROM in_place_roots WHERE root_id = ?1",
                params![root_id],
                |r| r.get(0),
            )
            .optional()?;
        match base {
            Some(p) => Ok(PathBuf::from(p).join(rel)),
            None => Ok(self.root_dir.join(rel)),
        }
    }

    /// Add an additional mounted root directory to an In-Place library (multi-root support).
    pub fn add_in_place_root(
        &mut self,
        root_dir: &Path,
        label: Option<&str>,
        ignore_globs: Option<&[String]>,
        xmp_mode: Option<&str>,
    ) -> StoreResult<InPlaceRootRow> {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "add_in_place_root is only valid for In-Place libraries".into(),
            ));
        }
        self.ensure_not_conflicted()?;
        if !root_dir.is_dir() {
            return Err(StoreError::NotFound(format!(
                "root directory does not exist: {}",
                root_dir.display()
            )));
        }
        let canon = fs::canonicalize(root_dir).unwrap_or_else(|_| root_dir.to_path_buf());
        let abs_str = canon.to_string_lossy().into_owned();
        let existing = self.in_place_roots()?;
        if let Some(found) = existing.iter().find(|r| r.abs_path == abs_str) {
            return Ok(found.clone());
        }
        let mut rnd = [0u8; 4];
        rand::thread_rng().fill_bytes(&mut rnd);
        let root_id = format!("rt_{:08x}", u32::from_le_bytes(rnd));
        let lbl = label
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| canon.file_name().and_then(|s| s.to_str()).map(str::to_string))
            .unwrap_or_else(|| root_id.clone());
        let (rdev, rino) = path_dev_ino(&canon);
        let vol_uuid = volume_uuid_for_path(&canon);
        let globs_json = serde_json::to_string(&ignore_globs.unwrap_or(&[]))?;
        let xmp = xmp_mode
            .and_then(XmpMode::parse)
            .unwrap_or(self.xmp_mode)
            .as_str()
            .to_string();
        self.conn.execute(
            "INSERT INTO in_place_roots (root_id, label, abs_path, volume_uuid, root_dev, root_ino, ignore_globs_json, xmp_mode)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![root_id, lbl, abs_str, vol_uuid, rdev, rino, globs_json, xmp],
        )?;
        Ok(InPlaceRootRow {
            root_id,
            label: lbl,
            abs_path: abs_str,
            volume_uuid: vol_uuid,
            root_dev: rdev,
            root_ino: rino,
            ignore_globs_json: globs_json,
            xmp_mode: xmp,
        })
    }

    /// Remove a secondary mounted root from an In-Place library (cannot remove the last root).
    pub fn remove_in_place_root(&mut self, root_id: &str) -> StoreResult<bool> {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "remove_in_place_root is only valid for In-Place libraries".into(),
            ));
        }
        self.ensure_not_conflicted()?;
        let roots = self.in_place_roots()?;
        if roots.len() <= 1 {
            return Err(StoreError::InvalidArgument(
                "cannot remove the sole remaining in-place root".into(),
            ));
        }
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let victim_ids: Vec<String> = {
            let mut sel = tx.prepare("SELECT id FROM assets WHERE root_id = ?1")?;
            let rows = sel.query_map(params![root_id], |r| r.get::<_, String>(0))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };
        tx.execute("DELETE FROM assets WHERE root_id = ?1", params![root_id])?;
        if !victim_ids.is_empty() {
            crate::tx::assets::cleanup_workflow_kv_for_deleted_assets_in_tx(&tx, &victim_ids)?;
        }
        let deleted = tx.execute(
            "DELETE FROM in_place_roots WHERE root_id = ?1",
            params![root_id],
        )?;
        tx.commit()?;
        Ok(deleted > 0)
    }

    /// Load indexed CAS hashes (`content_prefix_sha1` 20B and `content_sha256` 32B) in one
    /// sequential scan for O(1) exact duplicate detection (including cloud-evicted assets).
    pub fn load_asset_cas_hashes(&self, min_size: u64) -> StoreResult<HashMap<String, AssetCasHash>> {
        let min_sz_i64 = min_size.min(i64::MAX as u64) as i64;
        let mut stmt = self.conn.prepare(
            "SELECT id, content_prefix_sha1, content_sha256
             FROM assets
             WHERE size_bytes >= ?1
               AND (content_prefix_sha1 IS NOT NULL OR content_sha256 IS NOT NULL)",
        )?;
        let mut rows = stmt.query(params![min_sz_i64])?;
        let mut out = HashMap::new();
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let pref = r
                .get::<_, Option<Vec<u8>>>(1)?
                .filter(|b| b.len() == 20);
            let sha = r
                .get::<_, Option<Vec<u8>>>(2)?
                .filter(|b| b.len() == 32);
            if pref.is_some() || sha.is_some() {
                out.insert(
                    id,
                    AssetCasHash {
                        prefix_sha1: pref,
                        sha256: sha,
                    },
                );
            }
        }
        Ok(out)
    }

    /// Persist computed `content_prefix_sha1` / `content_sha256` onto an asset row (non-undo metadata).
    pub fn update_asset_cas_hashes(
        &mut self,
        asset_id: &str,
        prefix_sha1: Option<&[u8]>,
        sha256: Option<&[u8]>,
    ) -> StoreResult<bool> {
        self.ensure_not_conflicted()?;
        let changed = self.conn.execute(
            "UPDATE assets
             SET content_prefix_sha1 = COALESCE(?1, content_prefix_sha1),
                 content_sha256 = COALESCE(?2, content_sha256)
             WHERE id = ?3",
            params![prefix_sha1, sha256, asset_id],
        )?;
        Ok(changed > 0)
    }

    /// Record durable deletion tombstones (`(kind, id)` e.g. `("asset", "A1")`) in Schema v4
    /// `sync_tombstones` (falling back to legacy `workflow_kv` only on pre-v4 databases) so
    /// cloud conflict merges never resurrect permanently deleted entities even after `undo_log` compaction.
    pub fn record_sync_tombstones(
        &mut self,
        entries: &[(&str, &str)],
        deleted_at_ms: i64,
    ) -> StoreResult<usize> {
        if entries.is_empty() || !self.is_writable() {
            return Ok(0);
        }
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let use_v4_table = crate::tx::sync::has_sync_tombstones_table(&tx);
        let mut written = 0usize;
        if use_v4_table {
            for &(kind, id) in entries {
                let k = kind.trim();
                let i = id.trim();
                if k.is_empty() || i.is_empty() {
                    continue;
                }
                crate::tx::sync::record_tombstone_in_tx(&tx, k, i, "", deleted_at_ms)?;
                written += 1;
            }
        } else {
            let mut ups = tx.prepare_cached(
                "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(section, key) DO UPDATE SET
                    value_json = excluded.value_json,
                    updated_at_ms = excluded.updated_at_ms
                 WHERE excluded.updated_at_ms >= workflow_kv.updated_at_ms",
            )?;
            for &(kind, id) in entries {
                let k = kind.trim();
                let i = id.trim();
                if k.is_empty() || i.is_empty() {
                    continue;
                }
                let key = format!("{k}:{i}");
                let val = serde_json::json!({ "kind": k, "deletedAtMs": deleted_at_ms }).to_string();
                written += ups.execute(params![SYNC_TOMBSTONES_SECTION, key, val, deleted_at_ms])?;
            }
        }
        tx.commit()?;
        Ok(written)
    }

}
