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
pub mod dynamic_schema;
pub mod inplace;
pub mod read;
pub mod remote_cache;
pub mod remote_inference;
pub mod remote_providers;
pub mod revisions;
pub mod schema;
pub mod storage_provider;
pub mod tx;
pub mod undo;
pub mod volume_guard;
pub mod xmp;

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
    inplace_registry_path, is_asset_package_dir, is_default_ignored_name, is_package_bundle_dir,
    is_skipped_bundle_dir, is_supported_inplace_ext, load_inplace_registry, matches_ignore_globs,
    normalize_path_best_effort, prefix_sha1_8kb, reconcile_inplace_paths,
    reconcile_prepare_lockfree, resolve_state_attachment_path, save_inplace_registry,
    volume_uuid_for_path, InPlaceFileProbe, InPlaceOpenOptions, InPlaceRegistryDoc,
    InPlaceRegistryEntry, InPlaceRootConfig, ReconcileBatchPlan, ReconcileReport, ReconcileStats,
    STATE_ATTACHMENTS_PREFIX,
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
    revision_media_rel_path, CreateRevisionRequest, CreateRevisionResult, DeleteRevisionRequest,
    DeleteRevisionResult, RestoreRevisionRequest, RestoreRevisionResult, RevisionEntry,
    RevisionListResult, REVISION_MEMBER_ROLE,
};
pub use schema::{
    apply_connection_pragmas, default_backups_dir, init_or_validate_schema,
    init_or_validate_schema_with_backup, validate_schema_readonly, COMMON_SAFE_PRAGMAS,
    FTS5_CREATE_DDL, FTS_AUTO_THRESHOLD, INIT_PRAGMAS_WAL, MIN_SUPPORTED_SCHEMA_VERSION,
    READONLY_CONFLICT_PRAGMAS, SCHEMA_V1_DDL, SCHEMA_V2_TABLES_DDL, SCHEMA_V3_TABLES_DDL,
    SCHEMA_VERSION, SYNC_SAFE_PRAGMAS,
};
pub use dynamic_schema::{
    apply_human_schema_correction, ensure_dynamic_schema_tables, eval_formula,
    list_metadata_schemas, load_metadata_schema, preset_jewelry_taxonomy_schema,
    preset_media_rating_schema, preset_portrait_style_schema, query_asset_schema_values,
    upsert_asset_schema_values, upsert_metadata_schema, validate_and_score, AssetSchemaValueRow,
    MetadataSchemaDef, SchemaFieldDef, SchemaFieldKind, SchemaQueryFilter, DYNAMIC_SCHEMA_DDL,
};
pub use remote_cache::{LocalMediaCacheManager, RemoteCacheConfig, RemoteCacheStats};
pub use remote_inference::{
    FallbackPolicy, InferenceJobRequest, InferenceJobResponse, InferenceJobType, JobItemInput,
    JobItemResult, JobSourceRef, RemoteInferenceClient, RemoteInferenceConfig, SemanticHit,
    SemanticSearchRequest, SemanticSearchResponse, WorkerHealthResponse, WorkerMode,
};
pub use remote_providers::{
    GoogleDriveConfig, GoogleDriveProvider, RemoteHttpRequest, RemoteHttpResponse,
    RemoteHttpTransport, SmbNasConfig, SmbNasProvider, WebDavConfig, WebDavProvider,
};
pub use storage_provider::{
    AssetLocator, ByteRange, EnumerationBatch, ICloudDriveProvider, LocalFsProvider,
    ProviderEntry, ProviderReadResult, ReconcileDelta, StorageCapabilities, StorageKind,
    StorageProvider, StorageProviderRegistry,
};
pub use volume_guard::{
    classify_volume_locality, ensure_local_state_dir, is_network_volume,
    network_fs_type_for_path, VolumeLocality, NETWORK_FS_TYPES,
};
pub use tx::{
    topo_sort_folders, AssetPatch, AssetUpsert, FolderCreate, FolderPatch, FolderPrivacyUpdate,
    MutationReport, TagMutation, VirtualAssetCreate, VirtualAssetUpdate, WorkflowMutation,
    DEFAULT_MAX_UNDO_BYTES, DEFAULT_MAX_UNDO_STEPS, MAX_VIRTUAL_PAYLOAD_BYTES,
};
pub use undo::{AssetAggregate, HistoryState, UndoOp, UndoRedoResult};
pub use xmp::{
    find_existing_sidecar, full_sidecar_path_for, merge_or_build_xmp_xml, parse_xmp_str,
    read_sidecar_for_asset, read_xmp_file, sidecar_mtime_ns_for_asset, sidecar_path_for,
    target_sidecar_path_for_write, write_sidecar_for_asset, xml_escape, XmpMode, XmpSidecarData,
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

/// On-disk `manifest.json` header inside `<Name>.trovelib/`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ManifestDoc {
    pub format_version: u32,
    pub library_id: String,
    pub mode: String,
    pub name: String,
    pub created_at_ms: i64,
    #[serde(default)]
    pub app_version: String,
}

/// Result of `probe_library(path, state_dir)` for Day-0 / open / migration routing.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeResult {
    pub path: String,
    pub exists: bool,
    pub library_kind: LibraryKind,
    pub library_id: Option<String>,
    pub name: Option<String>,
    pub format_version: Option<u32>,
    pub sync_safe_mode: Option<bool>,
    pub has_sync_conflict: bool,
    pub conflict_files: Vec<String>,
    pub is_cloud_synced_path: bool,
    pub cloud_provider: Option<String>,
    pub is_catalog_dataless: bool,
    pub store_suspended: bool,
    pub data_version: Option<i64>,
    pub last_writer_device: Option<String>,
    pub last_writer_host: Option<String>,
    pub last_writer_ts_ms: Option<i64>,
    pub writable: bool,
    pub xmp_mode: Option<String>,
    pub catalog_path: Option<String>,
    pub item_count: Option<usize>,
    pub folder_count: Option<usize>,
    pub tag_count: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_provider: Option<String>,
}

/// Snapshot of catalog file identity captured when `Store::suspend` closes its SQLite handle.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SuspendSnapshot {
    pub db_path: String,
    pub dev: Option<i64>,
    pub ino: Option<i64>,
    pub mtime_ms: Option<i64>,
    pub data_version: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_change_counter: Option<u32>,
}

/// Outcome returned by `Store::resume` after reopening `catalog.sqlite` and re-scanning conflicts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResumeOutcome {
    pub resumed: bool,
    pub inode_changed: bool,
    pub data_version_changed: bool,
    pub has_sync_conflict: bool,
    pub conflict_files: Vec<String>,
    pub data_version: i64,
}

/// Lightweight status returned by `Store::check_external_change`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExternalChangeStatus {
    pub changed: bool,
    pub inode_changed: bool,
    pub data_version_changed: bool,
    pub suspended: bool,
    pub data_version: i64,
    pub ino: Option<i64>,
    pub mtime_ms: Option<i64>,
}

/// Result returned by `Store::checkpoint`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CheckpointStats {
    pub busy: i64,
    pub log_frames: i64,
    pub checkpointed_frames: i64,
}

/// Shared batch-write interface pre-reserved for `trove-ingest` (M2/M3).
pub trait IngestSink {
    fn sink_upsert_assets_batch(
        &mut self,
        assets: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport>;

    fn sink_create_folders_batch(
        &mut self,
        folders: &[FolderCreate],
        label: &str,
    ) -> StoreResult<MutationReport>;

    fn sink_reconcile_inplace_paths(
        &mut self,
        changed_paths: &[PathBuf],
        full_scan: bool,
    ) -> StoreResult<ReconcileStats>;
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

/// Fixed prefix size (8 KiB) hashed into `assets.content_prefix_sha1`.
pub const CAS_PREFIX_BYTES: usize = 8192;

/// Streaming file I/O buffer size (64 KiB constant memory).
pub const STREAM_IO_BUF_BYTES: usize = 64 * 1024;

/// Format raw bytes as lowercase hexadecimal.
pub fn hex_lower(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

/// Zero-dependency, constant-memory streaming FIPS 180-4 SHA-256 hasher.
#[derive(Clone)]
pub struct Sha256Hasher {
    state: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_bytes: u64,
}

impl Default for Sha256Hasher {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha256Hasher {
    const INIT: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];

    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    #[inline]
    pub fn new() -> Self {
        Self {
            state: Self::INIT,
            buf: [0u8; 64],
            buf_len: 0,
            total_bytes: 0,
        }
    }

    fn compress(state: &mut [u32; 8], block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            let o = i * 4;
            w[i] = u32::from_be_bytes([block[o], block[o + 1], block[o + 2], block[o + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(Self::K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }

    pub fn update(&mut self, mut data: &[u8]) {
        self.total_bytes = self.total_bytes.wrapping_add(data.len() as u64);
        if self.buf_len > 0 {
            let need = 64 - self.buf_len;
            let take = data.len().min(need);
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let blk = self.buf;
                Self::compress(&mut self.state, &blk);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let mut blk = [0u8; 64];
            blk.copy_from_slice(&data[..64]);
            Self::compress(&mut self.state, &blk);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    pub fn finalize(mut self) -> [u8; 32] {
        let bit_len = self.total_bytes.wrapping_mul(8);
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 56 {
            self.buf[self.buf_len..64].fill(0);
            let blk = self.buf;
            Self::compress(&mut self.state, &blk);
            self.buf.fill(0);
        } else {
            self.buf[self.buf_len..56].fill(0);
        }
        self.buf[56..64].copy_from_slice(&bit_len.to_be_bytes());
        let blk = self.buf;
        Self::compress(&mut self.state, &blk);

        let mut out = [0u8; 32];
        for (i, word) in self.state.iter().enumerate() {
            out[i * 4..(i + 1) * 4].copy_from_slice(&word.to_be_bytes());
        }
        out
    }
}

/// Compute SHA-256 digest of an in-memory slice.
pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256Hasher::new();
    h.update(data);
    h.finalize()
}

/// Compute SHA-256 digest of a regular local file in 64 KiB streaming chunks.
pub fn sha256_file_streaming(path: &Path) -> std::io::Result<[u8; 32]> {
    use std::io::Read as _;
    let mut f = fs::File::open(path)?;
    let mut hasher = Sha256Hasher::new();
    let mut buf = vec![0u8; STREAM_IO_BUF_BYTES];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize())
}

/// Compute `(content_prefix_sha1[20], content_sha256[32])` in a single 64 KiB streaming pass.
///
/// Safety guarantees:
/// - Immediately returns `Ok(None)` for cloud-evicted (`SF_DATALESS` or `.icloud`) placeholders
///   without opening the file (never triggers iCloud download).
/// - Returns `Ok(None)` for non-regular files (directories, packages, sockets).
pub fn compute_cas_hashes_streaming(path: &Path) -> std::io::Result<Option<(Vec<u8>, Vec<u8>)>> {
    use std::io::Read as _;
    if is_cloud_evicted_path(path) {
        return Ok(None);
    }
    let meta = match fs::metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    if !meta.is_file() {
        return Ok(None);
    }
    let mut f = fs::File::open(path)?;
    let mut prefix_sha1 = Sha1::new();
    let mut full_sha256 = Sha256Hasher::new();
    let mut prefix_rem = CAS_PREFIX_BYTES;
    let mut buf = vec![0u8; STREAM_IO_BUF_BYTES];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        if prefix_rem > 0 {
            let take = n.min(prefix_rem);
            prefix_sha1.update(&buf[..take]);
            prefix_rem -= take;
        }
        full_sha256.update(&buf[..n]);
    }
    let p_digest = prefix_sha1.finalize().to_vec();
    let s_digest = full_sha256.finalize().to_vec();
    Ok(Some((p_digest, s_digest)))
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

fn is_cloud_suffix_variant(rest: &str, allow_sqlite_sidecar_names: bool) -> bool {
    let r = rest.trim();
    let is_icloud_num =
        rest.starts_with(' ') && !r.is_empty() && r.chars().all(|c| c.is_ascii_digit());
    let is_gdrive_num = r.starts_with('(')
        && r.ends_with(')')
        && r.len() >= 3
        && r[1..r.len() - 1].chars().all(|c| c.is_ascii_digit());
    let is_onedrive_host = rest.starts_with('-')
        && rest.len() >= 2
        && (allow_sqlite_sidecar_names
            || (!rest.starts_with("-shm")
                && !rest.starts_with("-wal")
                && !rest.starts_with("-journal")));
    is_icloud_num || is_gdrive_num || is_onedrive_host
}

pub(crate) fn is_cloud_conflict_filename(name: &str, depth: usize) -> bool {
    let low = name.to_ascii_lowercase();
    if low.starts_with('.') || low.ends_with(".tmp") || low.contains(".tmp-") {
        return false;
    }
    // 1. Syncthing / Dropbox / Trove explicit conflict patterns anywhere in tree
    if low.contains("sync-conflict")
        || low.contains("conflicted copy")
        || low.contains(".sqlite-conflict")
        || low.contains("conflict copy")
    {
        return true;
    }
    // 2. Top-level catalog/manifest cloud numbered or host-suffixed copies (including -wal/-shm/-journal):
    //    - iCloud Drive: `catalog 2.sqlite`, `catalog 2.sqlite-wal`, `catalog 2.sqlite-shm`, `manifest 2.json`
    //    - Google Drive: `catalog (1).sqlite`, `catalog (1).sqlite-wal`, `manifest (1).json`
    //    - OneDrive:     `catalog-MacBookPro.sqlite`, `catalog-MacBookPro.sqlite-wal`, `manifest-DESKTOP.json`
    if depth == 0 {
        const SQLITE_SUFFIXES: [&str; 4] = [
            ".sqlite-journal",
            ".sqlite-wal",
            ".sqlite-shm",
            ".sqlite",
        ];
        for suf in SQLITE_SUFFIXES {
            if let Some(stem) = low.strip_suffix(suf) {
                if stem != "catalog" {
                    if let Some(rest) = stem.strip_prefix("catalog") {
                        if is_cloud_suffix_variant(rest, false) {
                            return true;
                        }
                    }
                }
                break;
            }
        }
        if low.ends_with(".json") && low != "manifest.json" {
            let stem = &low[..low.len() - ".json".len()];
            if let Some(rest) = stem.strip_prefix("manifest") {
                if is_cloud_suffix_variant(rest, true) {
                    return true;
                }
            }
        }
    }
    false
}

/// Detect numbered cloud conflict copies inside `.trovelib/media/<shard2>/` (e.g. `ID__stem 2.png`
/// or `ID__stem (1).png`) ONLY when the canonical sibling (`ID__stem.png`) also exists in the same
/// shard directory, guaranteeing zero false positives on user-named files like `Photo 2.jpg`.
fn is_numbered_media_conflict_in_dir(cur: &Path, root: &Path, name: &str) -> bool {
    if name.starts_with('.') {
        return false;
    }
    let Ok(rel_dir) = cur.strip_prefix(root) else {
        return false;
    };
    let in_media = rel_dir
        .components()
        .next()
        .and_then(|c| match c {
            std::path::Component::Normal(s) => s.to_str(),
            _ => None,
        })
        .is_some_and(|first| first.eq_ignore_ascii_case("media"));
    if !in_media {
        return false;
    }
    let (stem, ext) = match name.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && !e.is_empty() => (s, Some(e)),
        _ => (name, None),
    };
    if !stem.contains("__") {
        return false;
    }
    let base_stem = if let Some((prefix, tail)) = stem.rsplit_once(' ') {
        let is_num = !tail.is_empty() && tail.chars().all(|c| c.is_ascii_digit());
        let is_paren_num = tail.starts_with('(')
            && tail.ends_with(')')
            && tail.len() >= 3
            && tail[1..tail.len() - 1].chars().all(|c| c.is_ascii_digit());
        if (is_num || is_paren_num) && prefix.contains("__") {
            Some(prefix)
        } else {
            None
        }
    } else {
        None
    };
    let Some(base) = base_stem else {
        return false;
    };
    let sibling_name = match ext {
        Some(e) => format!("{base}.{e}"),
        None => base.to_string(),
    };
    let sibling_path = cur.join(&sibling_name);
    sibling_path.exists() || is_cloud_evicted_path(&sibling_path)
}

fn scan_sync_conflict_files_recursive(
    root: &Path,
    cur: &Path,
    depth: usize,
    max_depth: usize,
    out: &mut Vec<String>,
) {
    let Ok(rd) = fs::read_dir(cur) else {
        return;
    };
    for entry in rd.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_dir() {
            if depth < max_depth {
                let low = name.to_ascii_lowercase();
                if !matches!(
                    low.as_str(),
                    ".git" | ".trashes" | ".spotlight-v100" | "node_modules" | "backups"
                ) && !low.starts_with('.')
                {
                    scan_sync_conflict_files_recursive(root, &entry.path(), depth + 1, max_depth, out);
                }
            }
            continue;
        }
        if is_cloud_conflict_filename(&name, depth)
            || (depth >= 1 && is_numbered_media_conflict_in_dir(cur, root, &name))
        {
            if depth == 0 {
                out.push(name);
            } else if let Ok(rel) = entry.path().strip_prefix(root) {
                out.push(rel.to_string_lossy().replace('\\', "/"));
            } else {
                out.push(name);
            }
        }
    }
}

/// Detect cloud-sync conflict copy filenames recursively (up to depth 4) covering Syncthing,
/// Dropbox, Trove explicit `.sqlite-conflict*`, iCloud numbered (`catalog 2.sqlite`),
/// Google Drive (`catalog (1).sqlite`), and OneDrive host-suffixed (`catalog-HOST.sqlite`).
pub fn scan_sync_conflict_files(dir: &Path) -> Vec<String> {
    let mut out = Vec::new();
    scan_sync_conflict_files_recursive(dir, dir, 0, 4, &mut out);
    out.sort();
    out.dedup();
    out
}

pub(crate) fn scan_sync_conflicts_in_dirs(dirs: &[&Path]) -> Vec<String> {
    let mut out = Vec::new();
    for d in dirs {
        out.extend(scan_sync_conflict_files(d));
    }
    out.sort();
    out.dedup();
    out
}

/// APFS / macOS FileProvider `SF_DATALESS` flag (`<sys/stat.h>`).
pub const MACOS_SF_DATALESS: u32 = 0x4000_0000;

/// Fast `<1 µs` zero-I/O check for macOS APFS/iCloud `SF_DATALESS` files via `libc::lstat`.
/// NEVER opens file content and NEVER triggers an iCloud download.
/// Always returns `false` on non-macOS targets or when `lstat` fails.
pub fn is_file_dataless(path: &Path) -> bool {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
            return false;
        };
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::lstat(c_path.as_ptr(), &mut st) };
        rc == 0 && (st.st_flags & MACOS_SF_DATALESS) != 0
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        false
    }
}

/// Parse a legacy macOS iCloud Drive evicted placeholder filename (`.foo.jpg.icloud` -> `Some("foo.jpg")`).
/// Rejects bare `.icloud`, `..icloud`, empty stems, path separators, or nested `.icloud` suffixes.
pub fn parse_icloud_placeholder_name(file_name: &str) -> Option<&str> {
    let rest = file_name.strip_prefix('.')?;
    let real = rest.strip_suffix(".icloud")?;
    if real.is_empty()
        || real == "."
        || real == ".."
        || real.starts_with('.')
        || real.ends_with(".icloud")
        || real.contains('/')
        || real.contains('\\')
    {
        return None;
    }
    Some(real)
}

/// Return the legacy sibling `.icloud` placeholder path for `path` (`/dir/foo.jpg` -> `/dir/.foo.jpg.icloud`).
pub fn icloud_placeholder_path_for(path: &Path) -> Option<PathBuf> {
    let fname = path.file_name()?.to_str()?;
    if fname.is_empty() || fname.starts_with('.') {
        return None;
    }
    let parent = path.parent()?;
    Some(parent.join(format!(".{fname}.icloud")))
}

/// Returns `true` if `path` is currently cloud-evicted (macOS `SF_DATALESS`, a legacy
/// `.<name>.icloud` placeholder itself, or missing locally while sibling `.<name>.icloud` exists).
/// Zero content opens — guaranteed never to trigger iCloud download.
pub fn is_cloud_evicted_path(path: &Path) -> bool {
    if is_file_dataless(path) {
        return true;
    }
    if let Some(fname) = path.file_name().and_then(|s| s.to_str()) {
        if parse_icloud_placeholder_name(fname).is_some() {
            return fs::symlink_metadata(path).is_ok();
        }
    }
    if fs::symlink_metadata(path).is_err() {
        if let Some(ph) = icloud_placeholder_path_for(path) {
            return fs::symlink_metadata(&ph).is_ok();
        }
    }
    false
}

fn path_cloud_provider_heuristic(path: &Path) -> Option<&'static str> {
    let comps: Vec<String> = path
        .components()
        .filter_map(|c| match c {
            std::path::Component::Normal(os) => Some(os.to_string_lossy().to_ascii_lowercase()),
            _ => None,
        })
        .collect();

    // 1. macOS iCloud Drive (`~/Library/Mobile Documents`) & File Provider (`~/Library/CloudStorage`)
    for (idx, win) in comps.windows(2).enumerate() {
        if win[0] == "library" && win[1] == "mobile documents" {
            return Some("icloud");
        }
        if win[0] == "library" && win[1] == "cloudstorage" {
            if let Some(provider_dir) = comps.get(idx + 2) {
                if provider_dir.contains("icloud") {
                    return Some("icloud");
                }
                if provider_dir.contains("dropbox") {
                    return Some("dropbox");
                }
                if provider_dir.contains("onedrive") {
                    return Some("onedrive");
                }
                if provider_dir.contains("googledrive") || provider_dir.contains("google drive") {
                    return Some("google_drive");
                }
                if provider_dir.contains("box") {
                    return Some("box");
                }
                if provider_dir.contains("pcloud") {
                    return Some("pcloud");
                }
                if provider_dir.contains("mega") {
                    return Some("mega");
                }
                if provider_dir.contains("nextcloud") || provider_dir.contains("owncloud") {
                    return Some("nextcloud");
                }
            }
            return Some("cloud_storage");
        }
    }

    // 2. Well-known cloud sync root folder names (Dropbox, OneDrive, Google Drive, iCloud Drive,
    //    Box, pCloud, MEGA, Nextcloud/ownCloud, Nutstore/坚果云, etc.)
    for c in &comps {
        if c == "icloud drive" {
            return Some("icloud");
        }
        if c == "dropbox" || c.starts_with("dropbox (") {
            return Some("dropbox");
        }
        if c == "onedrive" || c.starts_with("onedrive - ") {
            return Some("onedrive");
        }
        if c == "google drive" {
            return Some("google_drive");
        }
        if c == "box sync" || c == "box drive" {
            return Some("box");
        }
        if c == "pcloud drive" || c == "pcloud" {
            return Some("pcloud");
        }
        if c == "mega" || c == "megasync" || c == "mega drive" {
            return Some("mega");
        }
        if c == "nextcloud" || c.starts_with("nextcloud ") || c == "owncloud" {
            return Some("nextcloud");
        }
        if c == "nutstore" || c == "坚果云" {
            return Some("nutstore");
        }
    }

    // 3. Syncthing marker `.stfolder` in `path` or any ancestor directory
    let mut cur = Some(path);
    let mut depth = 0usize;
    while let Some(p) = cur {
        if depth >= 64 {
            break;
        }
        if p.join(".stfolder").exists() {
            return Some("syncthing");
        }
        cur = p.parent();
        depth += 1;
    }
    None
}

/// Detect the cloud sync provider hosting `path` (`"icloud"`, `"dropbox"`, `"onedrive"`,
/// `"google_drive"`, `"syncthing"`, `"box"`, `"pcloud"`, `"nutstore"`, `"cloud_storage"`), or `None`.
pub fn cloud_provider_for_path(path: &Path) -> Option<&'static str> {
    if let Some(p) = path_cloud_provider_heuristic(path) {
        return Some(p);
    }
    if let Ok(canon) = fs::canonicalize(path) {
        if canon != path {
            return path_cloud_provider_heuristic(&canon);
        }
    }
    None
}

/// Heuristic detection of whether `path` resides inside a cloud-synced directory
/// (iCloud Drive `~/Library/Mobile Documents`, macOS `~/Library/CloudStorage`,
/// Syncthing `.stfolder` ancestor, or Dropbox / OneDrive / Google Drive directories).
pub fn is_cloud_synced_path(path: &Path) -> bool {
    cloud_provider_for_path(path).is_some()
}

fn open_connection_conflict_readonly(db_path: &Path) -> StoreResult<Connection> {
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
    validate_schema_readonly(&conn)?;
    Ok(conn)
}

pub(crate) fn detect_fts_table(conn: &Connection) -> bool {
    conn.query_row(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'fts_assets'",
        [],
        |_| Ok(true),
    )
    .optional()
    .ok()
    .flatten()
    .unwrap_or(false)
}

fn load_store_xmp_mode(conn: &Connection, mode: StoreMode, meta: &HashMap<String, String>) -> XmpMode {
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

pub(crate) fn path_dev_ino(path: &Path) -> (Option<i64>, Option<i64>) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        match fs::metadata(path) {
            Ok(md) => (Some(md.dev() as i64), Some(md.ino() as i64)),
            Err(_) => (None, None),
        }
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        (None, None)
    }
}

fn stat_db_file_info(db_path: &Path) -> (Option<i64>, Option<i64>, Option<i64>) {
    let Ok(md) = fs::symlink_metadata(db_path) else {
        return (None, None, None);
    };
    let mtime_ms = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64), mtime_ms)
    }
    #[cfg(not(unix))]
    {
        (None, None, mtime_ms)
    }
}

/// Read SQLite's persistent 4-byte `file_change_counter` at offset 24..28 of the DB header.
/// Skips cloud-evicted (`SF_DATALESS` / `.icloud`) files without triggering download.
fn read_sqlite_change_counter(db_path: &Path) -> Option<u32> {
    if is_cloud_evicted_path(db_path) {
        return None;
    }
    use std::io::Read;
    let mut f = fs::File::open(db_path).ok()?;
    let mut hdr = [0u8; 28];
    f.read_exact(&mut hdr).ok()?;
    if &hdr[0..16] != b"SQLite format 3\0" {
        return None;
    }
    Some(u32::from_be_bytes([hdr[24], hdr[25], hdr[26], hdr[27]]))
}

fn query_data_version(conn: &Connection) -> i64 {
    conn.query_row("PRAGMA data_version", [], |r| r.get::<_, i64>(0))
        .unwrap_or(0)
}

fn parse_last_writer_from_meta(
    meta: &HashMap<String, String>,
) -> (Option<String>, Option<String>, Option<i64>) {
    let dev = meta
        .get("last_writer_device_id")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let host = meta
        .get("last_writer_host")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let ts = meta
        .get("last_writer_ts_ms")
        .and_then(|s| s.trim().parse::<i64>().ok());
    (dev, host, ts)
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
    /// suspended for cloud coordination OR when cloud-sync conflict copies are present so
    /// Trove NEVER silently overwrites conflicted/syncing state.
    pub(crate) fn ensure_not_conflicted(&self) -> StoreResult<()> {
        if self.offline {
            return Err(StoreError::Conflict(
                "拒绝写入：原位库处于离线只读预览模式（offline），请重新挂载原位目录后再写入"
                    .into(),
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
    /// If sync-conflict files are detected, opens in strict read-only protection mode
    /// (`has_sync_conflict() == true`, `is_writable() == false`) with zero disk writes.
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
        if manifest.format_version > SCHEMA_VERSION as u32 {
            return Err(StoreError::UnsupportedSchemaVersion(
                manifest.format_version as i32,
            ));
        }

        let conflicts = scan_sync_conflict_files(path);
        let conn = if !conflicts.is_empty() {
            open_connection_conflict_readonly(&db_path)?
        } else {
            let c = Connection::open_with_flags(&db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            c.execute_batch(COMMON_SAFE_PRAGMAS)?;
            let ver: i32 = c.query_row("PRAGMA user_version", [], |r| r.get(0))?;
            if ver == 0 {
                apply_connection_pragmas(&c)?;
                init_or_validate_schema_with_backup(&c, Some(&db_path), None)?;
            } else {
                init_or_validate_schema_with_backup(&c, Some(&db_path), None)?;
            }
            if manifest.format_version < SCHEMA_VERSION as u32 {
                let mut updated = manifest.clone();
                updated.format_version = SCHEMA_VERSION as u32;
                if let Ok(bytes) = serde_json::to_vec_pretty(&updated) {
                    let _ = write_atomic_bytes(&manifest_path, &bytes);
                }
            }
            c
        };

        let meta = load_meta_map(&conn)?;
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
        if conflicts.is_empty() {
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
            let conn = open_connection_conflict_readonly(db_path)?;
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
            init_or_validate_schema_with_backup(&conn, Some(db_path), None)?;
        } else {
            init_or_validate_schema_with_backup(&conn, Some(db_path), None)?;
        }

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

        if sync_safe {
            conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
        } else {
            conn.execute_batch(INIT_PRAGMAS_WAL)?;
        }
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
        let conn = open_connection_conflict_readonly(db_path)?;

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
        let entries: [(&str, String); 8] = [
            ("schema_version", SCHEMA_VERSION.to_string()),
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

    /// Run `PRAGMA wal_checkpoint(TRUNCATE | PASSIVE)` to fold WAL frames into the main DB.
    pub fn checkpoint(&self, truncate: bool) -> StoreResult<CheckpointStats> {
        self.ensure_not_conflicted()?;
        let sql = if truncate {
            "PRAGMA wal_checkpoint(TRUNCATE)"
        } else {
            "PRAGMA wal_checkpoint(PASSIVE)"
        };
        let stats = self.conn.query_row(sql, [], |row| {
            Ok(CheckpointStats {
                busy: row.get(0)?,
                log_frames: row.get(1)?,
                checkpointed_frames: row.get(2)?,
            })
        })?;
        Ok(stats)
    }

    /// Toggle Sync-Safe Mode (`DELETE` single-file journal for iCloud / Syncthing) vs `WAL`.
    /// Always enforces `fullfsync=OFF; checkpoint_fullfsync=OFF;`.
    pub fn set_sync_safe_mode(&mut self, enabled: bool) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val = if enabled { "1" } else { "0" };
        if enabled {
            // 1. Fold all WAL frames into catalog.sqlite and truncate the WAL file.
            let _ = self.checkpoint(true);
            // 2. Switch to DELETE journal mode (still fullfsync=OFF; checkpoint_fullfsync=OFF;).
            self.conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            // 3. Persist setting in library_meta (DELETE rollback journal disappears on commit).
            self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![val],
            )?;
            // 4. Clean up any residual 0-byte -wal or -shm files left over from prior WAL mode.
            let mode_now: String = self
                .conn
                .query_row("PRAGMA journal_mode", [], |r| r.get(0))
                .unwrap_or_default();
            if mode_now.eq_ignore_ascii_case("delete") {
                let mut wal_os = self.db_path.as_os_str().to_os_string();
                wal_os.push("-wal");
                let wal_p = PathBuf::from(wal_os);
                if wal_p.metadata().map(|m| m.len() == 0).unwrap_or(false) {
                    let _ = fs::remove_file(&wal_p);
                }
                let mut shm_os = self.db_path.as_os_str().to_os_string();
                shm_os.push("-shm");
                let shm_p = PathBuf::from(shm_os);
                if shm_p.exists() {
                    let _ = fs::remove_file(&shm_p);
                }
            }
        } else {
            self.conn.execute_batch(INIT_PRAGMAS_WAL)?;
            self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![val],
            )?;
            self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode_explicit', '1')
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [],
            )?;
        }
        self.sync_safe_mode = enabled;
        self.refresh_file_fingerprint();
        Ok(())
    }

    /// Return current XMP sidecar sync mode (`Off`, `Read`, or `ReadWrite`).
    pub fn xmp_mode(&self) -> XmpMode {
        self.xmp_mode
    }

    /// Persist XMP sidecar sync mode (`'off'` | `'read'` | `'readwrite'`) to
    /// `in_place_roots.xmp_mode` (all roots) and `library_meta['xmp_mode']`.
    pub fn set_xmp_mode(&mut self, mode: XmpMode) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val = mode.as_str();
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute("UPDATE in_place_roots SET xmp_mode = ?1", params![val])?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('xmp_mode', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![val],
        )?;
        tx.commit()?;
        self.xmp_mode = mode;
        self.refresh_file_fingerprint();
        Ok(())
    }

    /// Returns `true` when the store is online, not suspended, and free of cloud-sync conflict locks.
    pub fn is_writable(&self) -> bool {
        !self.offline && !self.suspended && self.sync_conflict_files.is_empty()
    }

    /// Returns `true` when the SQLite OS file descriptor is currently closed for cloud coordination.
    pub fn is_suspended(&self) -> bool {
        self.suspended
    }

    /// Return the current SQLite `PRAGMA data_version` (or last captured version while suspended).
    pub fn data_version(&self) -> i64 {
        if self.suspended {
            self.last_seen_data_version
        } else {
            query_data_version(&self.conn)
        }
    }

    /// Register runtime device identity in memory (zero DB writes; persisted to `library_meta`
    /// only when an actual write transaction commits).
    pub fn set_device_info(&mut self, device_id: Option<String>, host_name: Option<String>) {
        self.device_id = device_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        self.device_host = host_name
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
    }

    pub fn device_info(&self) -> (Option<&str>, Option<&str>) {
        (self.device_id.as_deref(), self.device_host.as_deref())
    }

    pub fn last_writer_info(&self) -> (Option<String>, Option<String>, Option<i64>) {
        (
            self.last_writer_device.clone(),
            self.last_writer_host.clone(),
            self.last_writer_ts_ms,
        )
    }

    pub(crate) fn refresh_file_fingerprint(&mut self) {
        if self.suspended {
            return;
        }
        let (dev, ino, mtime_ms) = stat_db_file_info(&self.db_path);
        self.last_seen_dev = dev;
        self.last_seen_ino = ino;
        self.last_seen_mtime_ms = mtime_ms;
        self.last_seen_change_counter = read_sqlite_change_counter(&self.db_path);
        self.last_seen_data_version = query_data_version(&self.conn);
    }

    /// Record `last_writer_device_id`, `last_writer_host`, `last_writer_ts_ms` inside an open
    /// write transaction when runtime device info has been registered. No-op when unset.
    pub(crate) fn record_last_writer_in_tx(
        tx: &rusqlite::Transaction<'_>,
        device_id: Option<&str>,
        device_host: Option<&str>,
        ts_ms: i64,
    ) -> StoreResult<()> {
        if device_id.is_none() && device_host.is_none() {
            return Ok(());
        }
        let mut stmt = tx.prepare_cached(
            "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        )?;
        if let Some(dev) = device_id {
            stmt.execute(params!["last_writer_device_id", dev])?;
        }
        if let Some(host) = device_host {
            stmt.execute(params!["last_writer_host", host])?;
        }
        stmt.execute(params!["last_writer_ts_ms", ts_ms.to_string()])?;
        Ok(())
    }

    /// Update in-memory file fingerprint and cached last-writer fields after a local write commits.
    pub(crate) fn note_local_write_committed(&mut self, ts_ms: i64) {
        if self.device_id.is_some() || self.device_host.is_some() {
            if let Some(ref d) = self.device_id {
                self.last_writer_device = Some(d.clone());
            }
            if let Some(ref h) = self.device_host {
                self.last_writer_host = Some(h.clone());
            }
            self.last_writer_ts_ms = Some(ts_ms);
        }
        self.refresh_file_fingerprint();
    }

    /// Best-effort write of `last_writer_*` metadata after a standalone statement mutation
    /// (no-op on disk when device info is unset; always refreshes local file fingerprint).
    pub(crate) fn record_last_writer_best_effort(&mut self, ts_ms: i64) {
        if !self.suspended && self.is_writable() && (self.device_id.is_some() || self.device_host.is_some()) {
            if let Some(ref dev) = self.device_id {
                let _ = self.conn.execute(
                    "INSERT INTO library_meta (key, value) VALUES ('last_writer_device_id', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    params![dev],
                );
            }
            if let Some(ref host) = self.device_host {
                let _ = self.conn.execute(
                    "INSERT INTO library_meta (key, value) VALUES ('last_writer_host', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    params![host],
                );
            }
            let _ = self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('last_writer_ts_ms', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![ts_ms.to_string()],
            );
        }
        self.note_local_write_committed(ts_ms);
    }

    fn conflict_scan_dirs(&self) -> Vec<PathBuf> {
        if self.mode == StoreMode::InPlace {
            // In-Place iron law: NEVER scan or mutate files inside `self.root_dir`;
            // only scan the out-of-library `STATE_DIR/inplace/<id>/` catalog directory.
            return self
                .db_path
                .parent()
                .map(|p| vec![p.to_path_buf()])
                .unwrap_or_default();
        }
        let mut dirs = Vec::with_capacity(2);
        dirs.push(self.root_dir.clone());
        if let Some(p) = self.db_path.parent() {
            if p != self.root_dir.as_path() {
                dirs.push(p.to_path_buf());
            }
        }
        dirs
    }

    /// Suspend SQLite file access cleanly for cloud coordination (`NSFilePresenter` relinquish):
    /// checkpoints WAL if active, captures `(dev, ino, mtime_ms, data_version, file_change_counter)`,
    /// and swaps `self.conn` with an in-memory dummy connection so the OS fd on `catalog.sqlite` is
    /// released immediately while the in-memory `Library` remains readable.
    pub fn suspend(&mut self) -> StoreResult<SuspendSnapshot> {
        if self.suspended {
            if let Some(ref snap) = self.suspend_snapshot {
                return Ok(snap.clone());
            }
        }
        if !self.sync_safe_mode && !self.offline && self.sync_conflict_files.is_empty() {
            let _ = self.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        let (dev, ino, mtime_ms) = stat_db_file_info(&self.db_path);
        let cc = read_sqlite_change_counter(&self.db_path);
        let dv = query_data_version(&self.conn);
        let snap = SuspendSnapshot {
            db_path: self.db_path.to_string_lossy().into_owned(),
            dev,
            ino,
            mtime_ms,
            data_version: dv,
            file_change_counter: cc,
        };
        let dummy = Connection::open_in_memory()?;
        let old_conn = std::mem::replace(&mut self.conn, dummy);
        drop(old_conn);
        self.suspended = true;
        self.last_seen_dev = dev;
        self.last_seen_ino = ino;
        self.last_seen_mtime_ms = mtime_ms;
        self.last_seen_change_counter = cc;
        self.last_seen_data_version = dv;
        self.suspend_snapshot = Some(snap.clone());
        Ok(snap)
    }

    /// Reopen `catalog.sqlite` after suspension (or external change), respecting `sync_safe_mode`,
    /// re-scanning cloud conflict copies, and reporting whether the underlying inode or DB content changed.
    pub fn resume(&mut self) -> StoreResult<ResumeOutcome> {
        if !self.db_path.is_file() {
            return Err(StoreError::NotFound(format!(
                "catalog database unavailable for resume: {}",
                self.db_path.display()
            )));
        }
        if is_cloud_evicted_path(&self.db_path) {
            return Err(StoreError::Io(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                format!(
                    "catalog database is cloud-evicted (dataless), hydrate before resume: {}",
                    self.db_path.display()
                ),
            )));
        }
        let prev_dev = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.dev)
            .unwrap_or(self.last_seen_dev);
        let prev_ino = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.ino)
            .unwrap_or(self.last_seen_ino);
        let prev_mtime = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.mtime_ms)
            .unwrap_or(self.last_seen_mtime_ms);
        let prev_cc = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.file_change_counter)
            .unwrap_or(self.last_seen_change_counter);
        let prev_dv = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.data_version)
            .unwrap_or(self.last_seen_data_version);

        // Close any still-open handle first so we see a fresh file descriptor if replaced.
        if !self.suspended {
            let dummy = Connection::open_in_memory()?;
            let old_conn = std::mem::replace(&mut self.conn, dummy);
            drop(old_conn);
            self.suspended = true;
        }

        // Capture on-disk identity BEFORE reopening so our own connection pragmas never skew detection.
        let (new_dev, new_ino, new_mtime) = stat_db_file_info(&self.db_path);
        let new_cc = read_sqlite_change_counter(&self.db_path);

        let scan_dirs = self.conflict_scan_dirs();
        let scan_refs: Vec<&Path> = scan_dirs.iter().map(PathBuf::as_path).collect();
        let conflicts = scan_sync_conflicts_in_dirs(&scan_refs);

        let conn = if !conflicts.is_empty() {
            open_connection_conflict_readonly(&self.db_path)?
        } else {
            let c = Connection::open_with_flags(&self.db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            c.execute_batch(COMMON_SAFE_PRAGMAS)?;
            init_or_validate_schema_with_backup(&c, Some(&self.db_path), None)?;
            c
        };

        let meta = load_meta_map(&conn)?;
        let sync_safe = meta
            .get("sync_safe_mode")
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        if conflicts.is_empty() {
            if sync_safe {
                conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                conn.execute_batch(INIT_PRAGMAS_WAL)?;
            }
        }
        let xmp_mode = load_store_xmp_mode(&conn, self.mode, &meta);
        let fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        let new_dv = query_data_version(&conn);

        let inode_changed =
            (prev_ino.is_some() && new_ino != prev_ino) || (prev_dev.is_some() && new_dev != prev_dev);
        let cc_changed = prev_cc.is_some() && new_cc.is_some() && new_cc != prev_cc;
        let mtime_changed = prev_mtime.is_some() && new_mtime != prev_mtime;
        // Note: `PRAGMA data_version` resets to 1 on a newly opened connection; rely on
        // persistent SQLite `file_change_counter` + `mtime_ms` (and inode) across reopen!
        let data_version_changed =
            cc_changed || mtime_changed || (new_dv > 1 && new_dv != prev_dv);

        self.conn = conn;
        self.sync_safe_mode = sync_safe;
        self.sync_conflict_files = conflicts.clone();
        self.xmp_mode = xmp_mode;
        self.fts_enabled = fts_enabled;
        self.last_writer_device = lw_dev;
        self.last_writer_host = lw_host;
        self.last_writer_ts_ms = lw_ts;
        self.suspended = false;
        self.suspend_snapshot = None;
        self.refresh_file_fingerprint();

        Ok(ResumeOutcome {
            resumed: true,
            inode_changed,
            data_version_changed,
            has_sync_conflict: !conflicts.is_empty(),
            conflict_files: conflicts,
            data_version: new_dv,
        })
    }

    /// Check whether `catalog.sqlite` was replaced (new inode) or externally modified
    /// (`PRAGMA data_version` / SQLite `file_change_counter` / `mtime_ms`) without reopening.
    pub fn check_external_change(&self) -> StoreResult<ExternalChangeStatus> {
        let (cur_dev, cur_ino, cur_mtime) = stat_db_file_info(&self.db_path);
        let cur_cc = read_sqlite_change_counter(&self.db_path);
        let cur_dv = if self.suspended {
            self.last_seen_data_version
        } else {
            query_data_version(&self.conn)
        };
        let inode_changed = (self.last_seen_ino.is_some() && cur_ino != self.last_seen_ino)
            || (self.last_seen_dev.is_some() && cur_dev != self.last_seen_dev);
        let dv_changed = (!self.suspended && cur_dv != self.last_seen_data_version)
            || (self.last_seen_change_counter.is_some()
                && cur_cc.is_some()
                && cur_cc != self.last_seen_change_counter)
            || (self.last_seen_mtime_ms.is_some() && cur_mtime != self.last_seen_mtime_ms);
        Ok(ExternalChangeStatus {
            changed: inode_changed || dv_changed,
            inode_changed,
            data_version_changed: dv_changed,
            suspended: self.suspended,
            data_version: cur_dv,
            ino: cur_ino,
            mtime_ms: cur_mtime,
        })
    }

    /// Returns `true` when the on-demand `fts_assets` FTS5 trigram index is present.
    pub fn has_fts_index(&self) -> bool {
        self.fts_enabled
    }

    /// Explicitly create and populate the on-demand FTS5 `trigram` index (`fts_assets`).
    /// Returns `Ok(true)` if newly created and populated, `Ok(false)` if already active.
    pub fn ensure_fts_index(&mut self) -> StoreResult<bool> {
        self.ensure_not_conflicted()?;
        if self.fts_enabled && detect_fts_table(&self.conn) {
            return Ok(false);
        }
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute_batch(FTS5_CREATE_DDL)?;
        schema::rebuild_fts_in_tx(&tx)?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('fts_enabled', '1')
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [],
        )?;
        tx.commit()?;
        self.fts_enabled = true;
        Ok(true)
    }

    /// Auto-enable `fts_assets` ONLY when `assets >= FTS_AUTO_THRESHOLD` (50,000) or
    /// `library_meta['fts_enabled'] == '1'`. Small libraries incur 0 DB size & 0 write overhead.
    pub fn maybe_ensure_fts_index(&mut self) -> StoreResult<bool> {
        if self.fts_enabled {
            return Ok(false);
        }
        if !self.is_writable() {
            return Ok(false);
        }
        let explicit: bool = self
            .conn
            .query_row(
                "SELECT value FROM library_meta WHERE key = 'fts_enabled'",
                [],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        if explicit {
            return self.ensure_fts_index();
        }
        let count: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
        if (count.max(0) as usize) >= FTS_AUTO_THRESHOLD {
            self.ensure_fts_index()
        } else {
            Ok(false)
        }
    }

    /// Query `fts_assets` (`trigram`) to obtain a candidate superset of matching `asset_id`s.
    ///
    /// **HARD RED-TEAM INVARIANT**:
    /// - Any term with `< 3` Unicode chars (e.g. 1–2 char CJK `"设计"`) is NEVER sent to FTS5.
    /// - If `fts_assets` is absent, or NO term qualifies (`>= 3` chars without non-ASCII case folding
    ///   ambiguity), returns `Ok(None)` so the caller runs Rust in-memory substring search.
    /// - Even when returning `Ok(Some(ids))`, callers MUST verify all terms (especially `< 3` char
    ///   terms) in Rust memory so zero hits can ever be lost.
    pub fn fts_search_ids(&self, terms: &[&str]) -> StoreResult<Option<Vec<String>>> {
        if !self.fts_enabled || terms.is_empty() {
            return Ok(None);
        }
        let eligible: Vec<String> = terms
            .iter()
            .map(|t| t.trim())
            .filter(|t| {
                t.chars().count() >= 3
                    && t.chars()
                        .all(|c| c.is_ascii() || (!c.is_uppercase() && !c.is_lowercase()))
            })
            .map(|t| format!("\"{}\"", t.replace('"', "\"\"")))
            .collect();
        if eligible.is_empty() {
            return Ok(None);
        }
        let match_expr = eligible.join(" AND ");
        let mut stmt = self
            .conn
            .prepare_cached("SELECT asset_id FROM fts_assets WHERE fts_assets MATCH ?1")?;
        let ids: Vec<String> = stmt
            .query_map(params![match_expr], |r| r.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Some(ids))
    }

    /// Indexed FTS5 lookup restricted to `body_text` (`asset_text_content` + `asset_payloads`),
    /// avoiding O(N_chunks) full-table SQLite scans for `>= 3`-char terms on 500k libraries.
    /// Returns `Ok(None)` when FTS5 is unavailable or the term is `< 3` chars (caller uses fallback).
    pub fn fts_search_body_text_ids(&self, term: &str) -> StoreResult<Option<Vec<String>>> {
        if !self.fts_enabled {
            return Ok(None);
        }
        let t = term.trim();
        if t.chars().count() < 3
            || !t
                .chars()
                .all(|c| c.is_ascii() || (!c.is_uppercase() && !c.is_lowercase()))
        {
            return Ok(None);
        }
        let match_expr = format!("body_text : \"{}\"", t.replace('"', "\"\""));
        let mut stmt = self
            .conn
            .prepare_cached("SELECT asset_id FROM fts_assets WHERE fts_assets MATCH ?1")?;
        let ids: Vec<String> = stmt
            .query_map(params![match_expr], |r| r.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Some(ids))
    }

    /// Incrementally synchronize `fts_assets` rows for modified/inserted/deleted `asset_ids`
    /// inside an open transaction. O(1) immediate no-op when `fts_enabled == false`.
    pub(crate) fn sync_fts_for_asset_ids_in_tx(
        tx: &rusqlite::Transaction<'_>,
        fts_enabled: bool,
        asset_ids: &[String],
    ) -> StoreResult<()> {
        if !fts_enabled || asset_ids.is_empty() {
            return Ok(());
        }
        let mut find_rowid = tx.prepare_cached("SELECT rowid FROM assets WHERE id = ?1")?;
        let mut del_by_rowid = tx.prepare_cached("DELETE FROM fts_assets WHERE rowid = ?1")?;
        let mut del_by_id = tx.prepare_cached("DELETE FROM fts_assets WHERE asset_id = ?1")?;
        let ins_sql = format!("{} WHERE a.id = ?1", schema::FTS5_V3_INSERT_SELECT_SQL);
        let mut ins = tx.prepare_cached(&ins_sql)?;
        for aid in asset_ids {
            if let Some(rid) = find_rowid
                .query_row(params![aid], |r| r.get::<_, i64>(0))
                .optional()?
            {
                del_by_rowid.execute(params![rid])?;
                ins.execute(params![aid])?;
            } else {
                del_by_id.execute(params![aid])?;
            }
        }
        Ok(())
    }

    fn build_hierarchical_subjects_with_parents(
        tags: &[String],
        parents: &HashMap<String, Vec<String>>,
    ) -> Vec<String> {
        if tags.is_empty() || parents.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for tag in tags {
            let mut cur = tag.clone();
            let mut chain = vec![cur.clone()];
            let mut visited = std::collections::HashSet::new();
            visited.insert(cur.to_lowercase());
            while let Some(ps) = parents.get(&cur.to_lowercase()) {
                let Some(p) = ps.first() else { break };
                if !visited.insert(p.to_lowercase()) {
                    break;
                }
                chain.push(p.clone());
                cur = p.clone();
            }
            if chain.len() >= 2 {
                chain.reverse();
                let joined = chain.join("|");
                if seen.insert(joined.to_lowercase()) {
                    out.push(joined);
                }
            }
        }
        out
    }

    /// Export XMP sidecars for `asset_ids` with a single hoisted ontology load, cached statements,
    /// and a single batched transaction for `xmp_mtime_ns` writeback.
    fn export_xmp_sidecars_inner(
        &self,
        asset_ids: &[String],
        mut errors_out: Option<&mut Vec<String>>,
    ) -> usize {
        if asset_ids.is_empty()
            || self.mode != StoreMode::InPlace
            || self.xmp_mode != XmpMode::ReadWrite
        {
            return 0;
        }
        let (_, parents) = self.load_tag_ontology().unwrap_or_default();
        let mut stmt_asset = match self.conn.prepare_cached(
            "SELECT root_id, rel_path, name, star, triage, annotation, is_deleted, is_missing, extra_json
             FROM assets WHERE id = ?1",
        ) {
            Ok(s) => s,
            Err(_) => return 0,
        };
        let mut stmt_tags = match self.conn.prepare_cached(
            "SELECT t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id
             WHERE at.asset_id = ?1 AND at.is_shadow = 0 ORDER BY t.name_lower ASC",
        ) {
            Ok(s) => s,
            Err(_) => return 0,
        };

        let mut exported = 0usize;
        let mut mtime_updates: Vec<(&str, i64)> = Vec::new();
        for aid in asset_ids {
            let Ok(Some((
                root_id,
                rel_path,
                name,
                star,
                triage,
                annotation,
                is_deleted,
                is_missing,
                extra_json,
            ))) = stmt_asset
                .query_row(params![aid], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, i64>(3)?,
                        r.get::<_, i64>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, i64>(6)? != 0,
                        r.get::<_, i64>(7)? != 0,
                        r.get::<_, Option<String>>(8)?,
                    ))
                })
                .optional()
            else {
                continue;
            };
            if is_deleted || is_missing || rel_path.trim().is_empty() {
                continue;
            }
            let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                continue;
            };
            if !abs_path.exists() {
                continue;
            }
            let tags: Vec<String> = stmt_tags
                .query_map(params![aid], |r| r.get::<_, String>(0))
                .ok()
                .map(|rows| rows.filter_map(Result::ok).collect())
                .unwrap_or_default();
            let hier = Self::build_hierarchical_subjects_with_parents(&tags, &parents);
            let stem_name = Path::new(&rel_path)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("");
            let title = if !name.trim().is_empty() && name != stem_name {
                Some(name)
            } else {
                None
            };
            let label = extra_json
                .as_deref()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
                .and_then(|v| {
                    v.get("xmpLabel")
                        .and_then(|x| x.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                });
            let data = XmpSidecarData {
                rating: Some(star.clamp(0, 5) as u8),
                subjects: tags,
                description: if annotation.is_empty() { None } else { Some(annotation) },
                label,
                triage: if triage > 0 { Some(triage.clamp(0, 2) as u8) } else { None },
                hierarchical_subjects: hier,
                title,
                has_subjects_block: true,
            };
            match xmp::write_sidecar_for_asset(&abs_path, &data) {
                Ok(_) => {
                    exported += 1;
                    let (_, mtime_ns) = xmp::sidecar_mtime_ns_for_asset(&abs_path);
                    if mtime_ns > 0 {
                        mtime_updates.push((aid.as_str(), mtime_ns));
                    }
                }
                Err(e) => {
                    if let Some(ref mut errs) = errors_out {
                        errs.push(format!("{aid}: {e}"));
                    }
                }
            }
        }
        drop(stmt_asset);
        drop(stmt_tags);

        if !mtime_updates.is_empty() && self.conn.execute_batch("BEGIN IMMEDIATE;").is_ok() {
            let ok = (|| -> StoreResult<()> {
                let mut upd = self
                    .conn
                    .prepare_cached("UPDATE assets SET xmp_mtime_ns = ?1 WHERE id = ?2")?;
                for (aid, mtime_ns) in &mtime_updates {
                    let _ = upd.execute(params![mtime_ns, aid]);
                }
                Ok(())
            })();
            if ok.is_ok() {
                let _ = self.conn.execute_batch("COMMIT;");
            } else {
                let _ = self.conn.execute_batch("ROLLBACK;");
            }
        }
        exported
    }

    /// Best-effort atomic XMP sidecar writeback after SQLite commits when `xmp_mode == ReadWrite`.
    /// O(1) immediate no-op when `xmp_mode != ReadWrite`.
    pub(crate) fn sync_xmp_sidecars_for_assets(&self, asset_ids: &[String]) {
        if self.xmp_mode != XmpMode::ReadWrite || asset_ids.is_empty() || !self.is_writable() {
            return;
        }
        let _ = self.export_xmp_sidecars_inner(asset_ids, None);
    }

    /// Configure `PRAGMA wal_autocheckpoint` (e.g. `0` during bulk migration, `1000` default).
    pub fn set_wal_autocheckpoint(&self, pages: i32) -> StoreResult<()> {
        self.conn
            .execute_batch(&format!("PRAGMA wal_autocheckpoint = {pages};"))?;
        Ok(())
    }

    /// Create a consistent hot online SQLite backup via `VACUUM INTO`.
    pub fn snapshot_to(&self, dst_sqlite: &Path) -> StoreResult<()> {
        if let Some(parent) = dst_sqlite.parent() {
            fs::create_dir_all(parent)?;
        }
        if dst_sqlite.exists() {
            fs::remove_file(dst_sqlite)?;
        }
        let dst_str = dst_sqlite.to_string_lossy().into_owned();
        self.conn.execute("VACUUM INTO ?1", params![dst_str])?;
        Ok(())
    }

    /// Create an atomic single-statement SQLite snapshot via `VACUUM INTO`.
    pub fn create_snapshot_vacuum_into(&self, dst_sqlite_path: &Path) -> StoreResult<()> {
        self.snapshot_to(dst_sqlite_path)
    }

    /// Safely restore this catalog database from an external SQLite snapshot file.
    ///
    /// Steps:
    /// 1. Validate `src_sqlite_path` exists, passes `PRAGMA quick_check`, has `assets`/`folders` tables,
    ///    and has a supported schema version.
    /// 2. Take an automatic pre-restore hot backup (`VACUUM INTO`) into `backup_dir` (default `STATE_DIR/backups/`).
    /// 3. Close the active connection, atomically replace `catalog.sqlite`, clean `-wal`/`-shm`,
    ///    reopen and run any v1→v2 migration & pragma setup.
    pub fn restore_from_snapshot(
        &mut self,
        src_sqlite_path: &Path,
        backup_dir: Option<&Path>,
    ) -> StoreResult<SnapshotRestoreReport> {
        self.ensure_not_conflicted()?;
        if !src_sqlite_path.is_file() {
            return Err(StoreError::NotFound(format!(
                "snapshot file does not exist: {}",
                src_sqlite_path.display()
            )));
        }
        // 1. Validate snapshot integrity and schema.
        {
            let probe_conn =
                Connection::open_with_flags(src_sqlite_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let qc: String = probe_conn
                .query_row("PRAGMA quick_check(1)", [], |r| r.get(0))
                .unwrap_or_else(|_| "error".into());
            if !qc.eq_ignore_ascii_case("ok") {
                return Err(StoreError::InvalidArgument(format!(
                    "snapshot failed SQLite quick_check: {qc}"
                )));
            }
            let has_assets: i64 = probe_conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('assets','folders','library_meta')",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            if has_assets < 3 {
                return Err(StoreError::InvalidArgument(
                    "snapshot is not a valid Trove catalog database (missing core tables)".into(),
                ));
            }
            let ver: i32 = probe_conn
                .query_row("PRAGMA user_version", [], |r| r.get(0))
                .unwrap_or(0);
            if ver < MIN_SUPPORTED_SCHEMA_VERSION || ver > SCHEMA_VERSION {
                return Err(StoreError::UnsupportedSchemaVersion(ver));
            }
            // Verify snapshot identity (`library_id` and `mode`) matches the target library.
            let snap_meta = load_meta_map(&probe_conn)?;
            let snap_lib_id = snap_meta
                .get("library_id")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    StoreError::InvalidArgument(
                        "snapshot missing library_id in library_meta".into(),
                    )
                })?;
            if snap_lib_id != self.library_id {
                return Err(StoreError::InvalidArgument(format!(
                    "snapshot library_id mismatch: snapshot={snap_lib_id}, target={}",
                    self.library_id
                )));
            }
            let snap_mode = snap_meta
                .get("mode")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    StoreError::InvalidArgument("snapshot missing mode in library_meta".into())
                })?;
            if !snap_mode.eq_ignore_ascii_case(self.mode.as_str()) {
                return Err(StoreError::InvalidArgument(format!(
                    "snapshot mode mismatch: snapshot={snap_mode}, target={}",
                    self.mode.as_str()
                )));
            }
        }

        // 2. Pre-restore automatic safety backup.
        let bdir = backup_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(default_backups_dir);
        fs::create_dir_all(&bdir)?;
        let backup_path = bdir.join(format!(
            "pre_restore_{}_{}.sqlite",
            self.library_id,
            now_ms()
        ));
        self.snapshot_to(&backup_path)?;

        // 3. Stage snapshot copy next to db_path (with fsync) before closing current connection.
        let parent = self
            .db_path
            .parent()
            .ok_or_else(|| StoreError::InvalidArgument("invalid db_path".into()))?;
        let tmp_restore = parent.join(format!(".catalog.restore.{}.tmp", std::process::id()));
        let stage_res = (|| -> std::io::Result<()> {
            let mut src_f = fs::File::open(src_sqlite_path)?;
            let mut dst_f = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&tmp_restore)?;
            std::io::copy(&mut src_f, &mut dst_f)?;
            dst_f.sync_all()?;
            Ok(())
        })();
        if let Err(e) = stage_res {
            let _ = fs::remove_file(&tmp_restore);
            return Err(StoreError::Io(e));
        }

        let remove_sidecars = |db_path: &Path| {
            for suffix in ["-wal", "-shm", "-journal"] {
                let mut os = db_path.as_os_str().to_os_string();
                os.push(suffix);
                let p = PathBuf::from(os);
                if p.exists() {
                    let _ = fs::remove_file(&p);
                }
            }
        };
        let reopen_with_pragmas = |db_path: &Path, sync_safe: bool| -> StoreResult<Connection> {
            let c = Connection::open(db_path)?;
            c.execute_batch(COMMON_SAFE_PRAGMAS)?;
            if sync_safe {
                c.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                c.execute_batch(INIT_PRAGMAS_WAL)?;
            }
            Ok(c)
        };

        // Release current SQLite handle before replacing file on disk.
        let _ = self.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        let dummy = Connection::open_in_memory()?;
        let old_conn = std::mem::replace(&mut self.conn, dummy);
        drop(old_conn);

        remove_sidecars(&self.db_path);
        if let Err(e) = fs::rename(&tmp_restore, &self.db_path) {
            let _ = fs::remove_file(&tmp_restore);
            if let Ok(reopen) = reopen_with_pragmas(&self.db_path, self.sync_safe_mode) {
                self.conn = reopen;
            }
            return Err(StoreError::Io(e));
        }

        // 4. Reopen, migrate if needed, and reload cached metadata; on ANY failure, restore
        //    the pre-restore safety backup so `self.conn` NEVER remains on the dummy in-memory DB!
        let reopen_res = (|| -> StoreResult<(Connection, HashMap<String, String>, bool, i64)> {
            let conn = Connection::open(&self.db_path)?;
            conn.execute_batch(COMMON_SAFE_PRAGMAS)?;
            init_or_validate_schema_with_backup(&conn, Some(&self.db_path), Some(&bdir))?;
            let meta = load_meta_map(&conn)?;
            let next_sync_safe = meta
                .get("sync_safe_mode")
                .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
            if next_sync_safe {
                conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                conn.execute_batch(INIT_PRAGMAS_WAL)?;
            }
            let asset_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
                .unwrap_or(0);
            Ok((conn, meta, next_sync_safe, asset_count))
        })();

        let (conn, meta, next_sync_safe, asset_count) = match reopen_res {
            Ok(v) => v,
            Err(e) => {
                // Recover from pre-restore hot backup so live Store handle stays valid!
                remove_sidecars(&self.db_path);
                let _ = fs::copy(&backup_path, &self.db_path);
                if let Ok(recovered) = reopen_with_pragmas(&self.db_path, self.sync_safe_mode) {
                    self.conn = recovered;
                }
                return Err(e);
            }
        };

        if let Some(lid) = meta.get("library_id").filter(|s| !s.trim().is_empty()) {
            self.library_id = lid.clone();
        }
        if let Some(nm) = meta.get("name").filter(|s| !s.trim().is_empty()) {
            self.name = nm.clone();
        }
        self.sync_safe_mode = next_sync_safe;
        self.xmp_mode = load_store_xmp_mode(&conn, self.mode, &meta);
        self.fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        self.last_writer_device = lw_dev;
        self.last_writer_host = lw_host;
        self.last_writer_ts_ms = lw_ts;
        self.conn = conn;
        if self.is_writable() {
            let _ = self.maybe_ensure_fts_index();
        }
        self.refresh_file_fingerprint();
        Ok(SnapshotRestoreReport {
            restored_from: src_sqlite_path.to_string_lossy().into_owned(),
            backup_path: backup_path.to_string_lossy().into_owned(),
            asset_count: asset_count.max(0) as usize,
            library_id: self.library_id.clone(),
        })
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
        tx.execute("DELETE FROM assets WHERE root_id = ?1", params![root_id])?;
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
        if !self.is_writable() {
            return Err(StoreError::InvalidArgument(
                "refusing CAS hash write on read-only store".into(),
            ));
        }
        let changed = self.conn.execute(
            "UPDATE assets
             SET content_prefix_sha1 = COALESCE(?1, content_prefix_sha1),
                 content_sha256 = COALESCE(?2, content_sha256)
             WHERE id = ?3",
            params![prefix_sha1, sha256, asset_id],
        )?;
        Ok(changed > 0)
    }

    /// Record durable deletion tombstones (`(kind, id)` e.g. `("asset", "A1")`) in
    /// `workflow_kv(section = 'sync_tombstones')` so cloud conflict merges never resurrect
    /// permanently deleted entities even after `undo_log` compaction.
    pub fn record_sync_tombstones(
        &mut self,
        entries: &[(&str, &str)],
        deleted_at_ms: i64,
    ) -> StoreResult<usize> {
        if entries.is_empty() || !self.is_writable() || self.has_sync_conflict() {
            return Ok(0);
        }
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut ups = tx.prepare_cached(
            "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(section, key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms
             WHERE excluded.updated_at_ms >= workflow_kv.updated_at_ms",
        )?;
        let mut written = 0usize;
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
        drop(ups);
        tx.commit()?;
        Ok(written)
    }

    /// Run full catalog integrity & health check (`PRAGMA quick_check`, `foreign_key_check`,
    /// orphan media scan, undo_log footprint, DB size & freelist stats).
    pub fn health_check(&self) -> StoreResult<HealthCheckReport> {
        self.health_check_ex(None)
    }

    /// Run catalog integrity & health check with optional incremental SHA-256 bit-rot verification.
    pub fn health_check_ex(
        &self,
        bit_rot_opts: Option<&BitRotCheckOptions>,
    ) -> StoreResult<HealthCheckReport> {
        let mut quick_check_messages = Vec::new();
        {
            let mut stmt = self.conn.prepare("PRAGMA quick_check;")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            for item in rows {
                let s = item?;
                if !s.eq_ignore_ascii_case("ok") {
                    quick_check_messages.push(s);
                }
            }
        }
        let mut fk_violations = 0usize;
        {
            let mut stmt = self.conn.prepare("PRAGMA foreign_key_check;")?;
            let mut rows = stmt.query([])?;
            while rows.next()?.is_some() {
                fk_violations += 1;
            }
        }
        let schema_version: i32 = self.conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        let page_count: i64 = self.conn.query_row("PRAGMA page_count", [], |r| r.get(0))?;
        let page_size: i64 = self.conn.query_row("PRAGMA page_size", [], |r| r.get(0))?;
        let freelist_count: i64 = self.conn.query_row("PRAGMA freelist_count", [], |r| r.get(0))?;
        let asset_count: i64 = self.conn.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
        let missing_count: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM assets WHERE is_missing = 1 AND is_deleted = 0",
            [],
            |r| r.get(0),
        )?;
        let (undo_entries, undo_bytes): (i64, i64) = self.conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(LENGTH(undo_ops_json) + LENGTH(redo_ops_json)), 0) FROM undo_log",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;

        let mut orphan_media_files: Vec<String> = Vec::new();
        if self.mode == StoreMode::Managed {
            let media_dir = self.root_dir.join("media");
            if media_dir.is_dir() {
                let mut known_rels = std::collections::HashSet::new();
                for sql in [
                    "SELECT rel_path FROM assets WHERE root_id = 'managed'",
                    "SELECT rel_path FROM asset_members WHERE root_id = 'managed'",
                ] {
                    if let Ok(mut stmt) = self.conn.prepare(sql) {
                        if let Ok(mut rows) = stmt.query([]) {
                            while let Ok(Some(r)) = rows.next() {
                                if let Ok(rel) = r.get::<_, String>(0) {
                                    known_rels.insert(rel);
                                }
                            }
                        }
                    }
                }
                if let Ok(shards) = fs::read_dir(&media_dir) {
                    'outer: for shard_ent in shards.flatten() {
                        if !shard_ent.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                            continue;
                        }
                        let shard_name = shard_ent.file_name().to_string_lossy().into_owned();
                        if let Ok(files) = fs::read_dir(shard_ent.path()) {
                            for f in files.flatten() {
                                if !f.file_type().map(|t| t.is_file()).unwrap_or(false) {
                                    continue;
                                }
                                let fname = f.file_name().to_string_lossy().into_owned();
                                if fname.starts_with('.') {
                                    continue;
                                }
                                let rel = format!("{shard_name}/{fname}");
                                if !known_rels.contains(&rel) {
                                    orphan_media_files.push(rel);
                                    if orphan_media_files.len() >= 500 {
                                        break 'outer;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let db_size_bytes = fs::metadata(&self.db_path)
            .map(|m| m.len())
            .unwrap_or((page_count.max(0) as u64) * (page_size.max(0) as u64));

        let bit_rot = match bit_rot_opts {
            Some(opts) if opts.verify_sha256 => Some(self.run_bit_rot_check(opts)?),
            _ => None,
        };
        let bit_rot_ok = bit_rot.as_ref().is_none_or(|br| br.corrupted.is_empty());

        Ok(HealthCheckReport {
            ok: quick_check_messages.is_empty()
                && fk_violations == 0
                && self.sync_conflict_files.is_empty()
                && bit_rot_ok,
            schema_version,
            quick_check_ok: quick_check_messages.is_empty(),
            quick_check_messages,
            foreign_key_violations: fk_violations,
            asset_count: asset_count.max(0) as usize,
            missing_assets: missing_count.max(0) as usize,
            orphan_media_count: orphan_media_files.len(),
            orphan_media_sample: orphan_media_files.into_iter().take(50).collect(),
            undo_entries: undo_entries.max(0) as usize,
            undo_bytes: undo_bytes.max(0) as u64,
            db_size_bytes,
            freelist_bytes: (freelist_count.max(0) as u64) * (page_size.max(0) as u64),
            fts_enabled: self.fts_enabled,
            sync_safe_mode: self.sync_safe_mode,
            sync_conflict_files: self.sync_conflict_files.clone(),
            bit_rot,
        })
    }

    /// Incrementally verify stored `content_sha256` against on-disk bytes in 64 KiB streaming chunks
    /// to detect silent bit-rot while never opening cloud-evicted (`SF_DATALESS` / `.icloud`) files.
    fn run_bit_rot_check(&self, opts: &BitRotCheckOptions) -> StoreResult<BitRotCheckReport> {
        let mut rep = BitRotCheckReport {
            enabled: true,
            completed_full_pass: true,
            ..Default::default()
        };
        let limit = opts.sample_limit.filter(|&n| n > 0);
        let max_bytes = opts.max_bytes.filter(|&n| n > 0);
        let cursor = opts
            .after_asset_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut rows_vec: Vec<(String, String, String, i64, Option<Vec<u8>>)> = Vec::new();
        {
            if let Some(after) = cursor {
                let mut stmt = self.conn.prepare(
                    "SELECT id, root_id, rel_path, size_bytes, content_sha256
                     FROM assets
                     WHERE is_deleted = 0 AND is_missing = 0 AND root_id != 'virtual' AND id > ?1
                     ORDER BY id ASC",
                )?;
                let mut rows = stmt.query(params![after])?;
                while let Some(r) = rows.next()? {
                    rows_vec.push((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?));
                }
            } else {
                let mut stmt = self.conn.prepare(
                    "SELECT id, root_id, rel_path, size_bytes, content_sha256
                     FROM assets
                     WHERE is_deleted = 0 AND is_missing = 0 AND root_id != 'virtual'
                     ORDER BY id ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    rows_vec.push((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?));
                }
            }
        }

        let mut last_processed_id: Option<String> = None;
        for (id, root_id, rel_path, expected_size, expected_sha_opt) in rows_vec {
            let Some(expected_sha) = expected_sha_opt.filter(|b| b.len() == 32) else {
                rep.skipped_no_hash += 1;
                continue;
            };
            if let Some(lim) = limit {
                if rep.checked >= lim {
                    rep.completed_full_pass = false;
                    rep.next_cursor_asset_id = last_processed_id;
                    break;
                }
            }
            if let Some(budget) = max_bytes {
                if rep.checked > 0 && rep.bytes_verified >= budget {
                    rep.completed_full_pass = false;
                    rep.next_cursor_asset_id = last_processed_id;
                    break;
                }
            }
            let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                rep.missing_on_disk += 1;
                last_processed_id = Some(id);
                continue;
            };
            if is_cloud_evicted_path(&abs_path) {
                rep.skipped_cloud_evicted += 1;
                last_processed_id = Some(id);
                continue;
            }
            let meta = match fs::metadata(&abs_path) {
                Ok(m) => m,
                Err(_) => {
                    rep.missing_on_disk += 1;
                    last_processed_id = Some(id);
                    continue;
                }
            };
            if !meta.is_file() {
                last_processed_id = Some(id);
                continue;
            }
            let actual_size = meta.len();
            match sha256_file_streaming(&abs_path) {
                Ok(actual_sha) => {
                    rep.checked += 1;
                    rep.bytes_verified = rep.bytes_verified.saturating_add(actual_size);
                    if actual_sha.as_slice() == expected_sha.as_slice() {
                        rep.passed += 1;
                    } else {
                        rep.corrupted.push(BitRotCorruptedItem {
                            asset_id: id.clone(),
                            rel_path,
                            expected_sha256: hex_lower(&expected_sha),
                            actual_sha256: hex_lower(&actual_sha),
                            expected_size,
                            actual_size,
                        });
                    }
                }
                Err(_) => {
                    rep.missing_on_disk += 1;
                }
            }
            last_processed_id = Some(id);
        }

        if rep.completed_full_pass {
            rep.next_cursor_asset_id = None;
        }
        Ok(rep)
    }

    /// Compact and optimize the catalog database (prune `undo_log`, `PRAGMA optimize`, WAL truncate, `VACUUM`).
    pub fn compact(&mut self) -> StoreResult<CompactReport> {
        self.ensure_not_conflicted()?;
        let before_bytes = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(0);
        let pruned_undo = {
            let tx = self
                .conn
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let n = tx::prune_undo_log_in_tx(&tx, DEFAULT_MAX_UNDO_STEPS, DEFAULT_MAX_UNDO_BYTES)?;
            tx.commit()?;
            n
        };
        let _ = self.conn.execute_batch("PRAGMA optimize;");
        if !self.sync_safe_mode {
            let _ = self.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        self.conn.execute_batch("VACUUM;")?;
        let after_bytes = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(before_bytes);
        self.refresh_file_fingerprint();
        Ok(CompactReport {
            before_bytes,
            after_bytes,
            freed_bytes: before_bytes.saturating_sub(after_bytes),
            pruned_undo_entries: pruned_undo,
        })
    }

    /// Explicit batch XMP sidecar synchronization (`direction`: `"import"` | `"export"` | `"both"`).
    /// Reports exact counts and per-asset errors instead of silently swallowing write failures.
    pub fn sync_xmp_batch(
        &mut self,
        direction: &str,
        asset_ids: Option<&[String]>,
    ) -> StoreResult<XmpSyncReport> {
        self.ensure_not_conflicted()?;
        let dir_norm = direction.trim().to_ascii_lowercase();
        let do_import = matches!(dir_norm.as_str(), "import" | "read" | "both");
        let do_export = matches!(dir_norm.as_str(), "export" | "write" | "both");
        if !do_import && !do_export {
            return Err(StoreError::InvalidArgument(format!(
                "invalid xmp sync direction: {direction} (expected import|export|both)"
            )));
        }
        if do_export && (self.mode != StoreMode::InPlace || self.xmp_mode != XmpMode::ReadWrite) {
            return Err(StoreError::InvalidArgument(
                "refusing XMP sidecar export: requires In-Place mode with xmp_mode=\"readwrite\""
                    .into(),
            ));
        }

        let target_ids: Vec<String> = if let Some(ids) = asset_ids {
            ids.to_vec()
        } else {
            let mut stmt = self
                .conn
                .prepare("SELECT id FROM assets WHERE is_deleted = 0 AND is_missing = 0")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };

        let mut report = XmpSyncReport {
            direction: dir_norm,
            scanned: target_ids.len(),
            ..Default::default()
        };

        if do_import {
            let now = now_ms();
            let mut pairs: Vec<(String, PathBuf, XmpSidecarData, i64)> = Vec::new();
            for aid in &target_ids {
                let row: Option<(String, String)> = self
                    .conn
                    .query_row(
                        "SELECT root_id, rel_path FROM assets WHERE id = ?1 AND is_deleted = 0 AND is_missing = 0",
                        params![aid],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?;
                let Some((root_id, rel_path)) = row else { continue };
                let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else { continue };
                let (sidecar_opt, mtime_ns) = xmp::sidecar_mtime_ns_for_asset(&abs_path);
                let Some(sp) = sidecar_opt else { continue };
                match xmp::read_xmp_file(&sp) {
                    Ok(Some(data)) => pairs.push((aid.clone(), abs_path, data, mtime_ns)),
                    Ok(None) => {}
                    Err(e) => report.errors.push(format!("{aid}: {e}")),
                }
            }
            if !pairs.is_empty() {
                let tx = self
                    .conn
                    .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
                let mut tag_cache: HashMap<String, i64> = HashMap::new();
                let mut touched = Vec::new();
                for (aid, _, xmp_data, mtime_ns) in &pairs {
                    if inplace::apply_xmp_sidecar_in_tx(&tx, aid, xmp_data, *mtime_ns, now, &mut tag_cache)? {
                        report.imported += 1;
                        touched.push(aid.clone());
                    } else {
                        let _ = tx.execute(
                            "UPDATE assets SET xmp_mtime_ns = ?1 WHERE id = ?2",
                            params![mtime_ns, aid],
                        );
                    }
                }
                Self::sync_fts_for_asset_ids_in_tx(&tx, self.fts_enabled, &touched)?;
                tx.commit()?;
                report.touched_asset_ids.extend(touched);
            }
        }

        if do_export {
            report.exported += self.export_xmp_sidecars_inner(&target_ids, Some(&mut report.errors));
        }

        report.touched_asset_ids.sort();
        report.touched_asset_ids.dedup();
        Ok(report)
    }

    /// Inspect cloud-sync conflict copies inside a `.trovelib` directory (or In-Place catalog dir),
    /// returning a 3-way semantic SQLite comparison between primary `catalog.sqlite` and each conflicting SQLite copy.
    pub fn inspect_sync_conflicts(lib_dir: &Path) -> StoreResult<ConflictInspectReport> {
        Self::inspect_sync_conflicts_ex(&[lib_dir], &lib_dir.join("catalog.sqlite"), &[])
    }

    /// Extended conflict inspection across one or more `scan_dirs` (strictly excluding user
    /// In-Place mount roots — for In-Place libraries ONLY the out-of-library `primary_db.parent()`
    /// catalog directory is ever scanned) plus optional external conflict DB paths staged from
    /// macOS `NSFileVersion` (`extra_conflict_paths`).
    pub fn inspect_sync_conflicts_ex(
        scan_dirs: &[&Path],
        primary_db: &Path,
        extra_conflict_paths: &[PathBuf],
    ) -> StoreResult<ConflictInspectReport> {
        let effective_scan_dirs = filter_conflict_scan_dirs(scan_dirs, primary_db);
        let mut fs_entries: Vec<(String, PathBuf)> = Vec::new();
        let mut seen_canon: std::collections::HashSet<PathBuf> = std::collections::HashSet::new();
        for dir in &effective_scan_dirs {
            for rel in scan_sync_conflict_files(dir) {
                let abs = dir.join(&rel);
                let canon = fs::canonicalize(&abs).unwrap_or_else(|_| abs.clone());
                if seen_canon.insert(canon) {
                    fs_entries.push((rel, abs));
                }
            }
        }
        let mut extra_entries: Vec<(String, PathBuf)> = Vec::new();
        for ep in extra_conflict_paths {
            if !ep.is_file() {
                continue;
            }
            let canon = fs::canonicalize(ep).unwrap_or_else(|_| ep.clone());
            if seen_canon.insert(canon) {
                extra_entries.push((ep.to_string_lossy().into_owned(), ep.clone()));
            }
        }

        let mut conflict_files: Vec<String> = fs_entries
            .iter()
            .map(|(r, _)| r.clone())
            .chain(extra_entries.iter().map(|(r, _)| r.clone()))
            .collect();
        conflict_files.sort();
        conflict_files.dedup();

        let mut sqlite_diffs = Vec::new();
        if primary_db.is_file() && !is_cloud_evicted_path(primary_db) {
            let pconn = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let primary_map = load_conflict_asset_summary_map(&pconn)?;

            let candidates = fs_entries
                .iter()
                .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                .chain(extra_entries.iter());

            for (label, cp) in candidates {
                if !cp.is_file() || is_cloud_evicted_path(cp) {
                    continue;
                }
                let Ok(cconn) = Connection::open_with_flags(cp, OpenFlags::SQLITE_OPEN_READ_ONLY) else {
                    continue;
                };
                let Ok(conflict_map) = load_conflict_asset_summary_map(&cconn) else {
                    continue;
                };
                let mut only_in_primary = 0usize;
                let mut only_in_conflict = 0usize;
                let mut newer_in_conflict = 0usize;
                let mut newer_in_primary = 0usize;
                let mut diverged_same_ts = 0usize;
                let mut samples = Vec::new();
                for (id, p) in &primary_map {
                    match conflict_map.get(id) {
                        None => only_in_primary += 1,
                        Some(c) => {
                            if p != c {
                                if c.mtime_ms > p.mtime_ms {
                                    newer_in_conflict += 1;
                                } else if p.mtime_ms > c.mtime_ms {
                                    newer_in_primary += 1;
                                } else {
                                    diverged_same_ts += 1;
                                }
                                if samples.len() < 30 {
                                    samples.push(ConflictDiffSample {
                                        asset_id: id.clone(),
                                        name: c.name.clone(),
                                        primary_mtime_ms: p.mtime_ms,
                                        conflict_mtime_ms: c.mtime_ms,
                                        primary_star: p.star,
                                        conflict_star: c.star,
                                        primary_triage: p.triage,
                                        conflict_triage: c.triage,
                                    });
                                }
                            }
                        }
                    }
                }
                for (id, c) in &conflict_map {
                    if !primary_map.contains_key(id) {
                        only_in_conflict += 1;
                        if samples.len() < 30 {
                            samples.push(ConflictDiffSample {
                                asset_id: id.clone(),
                                name: c.name.clone(),
                                primary_mtime_ms: 0,
                                conflict_mtime_ms: c.mtime_ms,
                                primary_star: 0,
                                conflict_star: c.star,
                                primary_triage: 0,
                                conflict_triage: c.triage,
                            });
                        }
                    }
                }
                sqlite_diffs.push(ConflictSqliteDiff {
                    conflict_file: label.clone(),
                    primary_assets: primary_map.len(),
                    conflict_assets: conflict_map.len(),
                    only_in_primary,
                    only_in_conflict,
                    newer_in_conflict,
                    newer_in_primary,
                    diverged_same_ts,
                    samples,
                });
            }
        }

        Ok(ConflictInspectReport {
            has_conflict: !conflict_files.is_empty(),
            conflict_files,
            sqlite_diffs,
        })
    }

    /// Resolve cloud-sync conflicts safely (`strategy`: `"keep_primary"` | `"keep_conflict"` | `"merge_latest"` | `"keep_both"`).
    /// ALWAYS archives displaced/conflicting files into out-of-library `archive_dir` (never deletes data blindly!).
    pub fn resolve_sync_conflicts(
        lib_dir: &Path,
        strategy: &str,
        preferred_conflict_file: Option<&str>,
        archive_dir: Option<&Path>,
    ) -> StoreResult<ConflictResolveReport> {
        Self::resolve_sync_conflicts_ex(
            &[lib_dir],
            &lib_dir.join("catalog.sqlite"),
            strategy,
            preferred_conflict_file,
            &[],
            archive_dir,
        )
    }

    /// Extended conflict resolver supporting multi-directory scan (`scan_dirs`), external macOS
    /// `NSFileVersion` conflict DB copies (`extra_conflict_paths`), all 4 strategies
    /// (`keep_primary`, `keep_conflict`, `merge_latest`, `keep_both`), full Schema v1+v2 merge
    /// with FTS5 rebuild, `-wal`/`-shm` cleanup on replacement, and mandatory `PRAGMA integrity_check`.
    pub fn resolve_sync_conflicts_ex(
        scan_dirs: &[&Path],
        primary_db: &Path,
        strategy: &str,
        preferred_conflict_file: Option<&str>,
        extra_conflict_paths: &[PathBuf],
        archive_dir: Option<&Path>,
    ) -> StoreResult<ConflictResolveReport> {
        let strat = strategy.trim().to_ascii_lowercase();
        if !matches!(
            strat.as_str(),
            "keep_primary" | "keep_conflict" | "merge_latest" | "keep_both"
        ) {
            return Err(StoreError::InvalidArgument(format!(
                "invalid conflict resolve strategy: {strategy} (expected keep_primary|keep_conflict|merge_latest|keep_both)"
            )));
        }

        let effective_scan_dirs = filter_conflict_scan_dirs(scan_dirs, primary_db);
        let mut fs_entries: Vec<(String, PathBuf)> = Vec::new();
        let mut seen_canon: std::collections::HashSet<PathBuf> = std::collections::HashSet::new();
        for dir in &effective_scan_dirs {
            for rel in scan_sync_conflict_files(dir) {
                let abs = dir.join(&rel);
                let canon = fs::canonicalize(&abs).unwrap_or_else(|_| abs.clone());
                if seen_canon.insert(canon) {
                    fs_entries.push((rel, abs));
                }
            }
        }
        let mut extra_entries: Vec<(String, PathBuf)> = Vec::new();
        for ep in extra_conflict_paths {
            if !ep.is_file() {
                continue;
            }
            let canon = fs::canonicalize(ep).unwrap_or_else(|_| ep.clone());
            if seen_canon.insert(canon) {
                extra_entries.push((ep.to_string_lossy().into_owned(), ep.clone()));
            }
        }

        if fs_entries.is_empty() && extra_entries.is_empty() {
            return Ok(ConflictResolveReport {
                strategy: strat,
                archived_files: Vec::new(),
                archive_dir: String::new(),
                merged_inserted: 0,
                merged_updated: 0,
                remaining_conflicts: Vec::new(),
            });
        }

        let ts = now_ms();
        let arch_base = archive_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| default_backups_dir().join("conflict-archive"));
        let arch_dir = arch_base.join(format!("resolve_{ts}_{}", std::process::id()));
        fs::create_dir_all(&arch_dir)?;

        if primary_db.is_file() {
            let backup_dst = arch_dir.join("catalog.primary.backup.sqlite");
            let backup_dst_s = backup_dst.to_string_lossy().into_owned();
            // Hot-backup via `VACUUM INTO` so uncheckpointed `-wal` frames are captured atomically.
            let vacuum_ok = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_WRITE)
                .or_else(|_| Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY))
                .and_then(|bconn| {
                    let _ = bconn.execute_batch("PRAGMA busy_timeout = 5000;");
                    bconn.execute("VACUUM INTO ?1", params![backup_dst_s])?;
                    Ok(())
                })
                .is_ok()
                && backup_dst.is_file()
                && fs::metadata(&backup_dst).map(|m| m.len() > 0).unwrap_or(false);
            if !vacuum_ok {
                let _ = fs::remove_file(&backup_dst);
                let _ = fs::copy(primary_db, &backup_dst);
            }
        }

        let mut merged_inserted = 0usize;
        let mut merged_updated = 0usize;

        if strat == "keep_conflict" {
            let chosen_path = if let Some(pref) = preferred_conflict_file
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let pref_canon = fs::canonicalize(pref).ok();
                fs_entries
                    .iter()
                    .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                    .find(|(rel, abs)| {
                        rel == pref
                            || abs.to_string_lossy() == pref
                            || abs.file_name().and_then(|s| s.to_str()) == Some(pref)
                            || pref_canon.as_ref().is_some_and(|pc| {
                                fs::canonicalize(abs).ok().as_ref() == Some(pc)
                            })
                    })
                    .map(|(_, p)| p.clone())
                    .or_else(|| {
                        extra_entries
                            .iter()
                            .find(|(lbl, abs)| {
                                lbl == pref
                                    || abs.to_string_lossy() == pref
                                    || abs.file_name().and_then(|s| s.to_str()) == Some(pref)
                                    || pref_canon.as_ref().is_some_and(|pc| {
                                        fs::canonicalize(abs).ok().as_ref() == Some(pc)
                                    })
                            })
                            .map(|(_, p)| p.clone())
                    })
            } else {
                fs_entries
                    .iter()
                    .find(|(rel, _)| is_sqlite_conflict_db_path(rel))
                    .map(|(_, p)| p.clone())
                    .or_else(|| extra_entries.first().map(|(_, p)| p.clone()))
            }
            .ok_or_else(|| {
                StoreError::NotFound(
                    "no matching discovered sqlite conflict candidate to promote".into(),
                )
            })?;

            if !chosen_path.is_file() {
                return Err(StoreError::NotFound(format!(
                    "conflict sqlite not found: {}",
                    chosen_path.display()
                )));
            }
            // Validate conflict DB opens cleanly and passes integrity check before promoting
            {
                let check =
                    Connection::open_with_flags(&chosen_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                validate_schema_readonly(&check)?;
                let ic: String = check
                    .query_row("PRAGMA integrity_check", [], |r| r.get(0))
                    .unwrap_or_else(|_| "error".into());
                if !ic.eq_ignore_ascii_case("ok") {
                    return Err(StoreError::Conflict(format!(
                        "conflict sqlite failed integrity_check: {ic}"
                    )));
                }
            }
            let db_parent = primary_db
                .parent()
                .ok_or_else(|| StoreError::InvalidArgument("invalid primary_db parent".into()))?;
            // Stage and fsync `tmp_dst` BEFORE deleting `-wal`/`-shm`/`-journal` so a failed
            // copy never discards live primary WAL frames!
            let tmp_dst = db_parent.join(format!(".catalog.promote.tmp-{}", std::process::id()));
            let stage_res = (|| -> std::io::Result<()> {
                let mut src_f = fs::File::open(&chosen_path)?;
                let mut dst_f = OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .open(&tmp_dst)?;
                std::io::copy(&mut src_f, &mut dst_f)?;
                dst_f.sync_all()?;
                Ok(())
            })();
            if let Err(e) = stage_res {
                let _ = fs::remove_file(&tmp_dst);
                return Err(StoreError::Io(e));
            }
            for suffix in ["-wal", "-shm", "-journal"] {
                let mut os = primary_db.as_os_str().to_os_string();
                os.push(suffix);
                let sidecar = PathBuf::from(os);
                if sidecar.exists() {
                    let _ = fs::remove_file(&sidecar);
                }
            }
            if let Err(e) = fs::rename(&tmp_dst, primary_db) {
                let _ = fs::remove_file(&tmp_dst);
                return Err(StoreError::Io(e));
            }
        } else if strat == "merge_latest" && primary_db.is_file() {
            let mut pconn =
                Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            pconn.execute_batch(COMMON_SAFE_PRAGMAS)?;
            init_or_validate_schema_with_backup(&pconn, Some(primary_db), None)?;

            let sqlite_paths: Vec<PathBuf> = fs_entries
                .iter()
                .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                .map(|(_, p)| p.clone())
                .chain(extra_entries.iter().map(|(_, p)| p.clone()))
                .collect();

            for cp in sqlite_paths {
                if !cp.is_file() {
                    continue;
                }
                let Ok(cconn) = Connection::open_with_flags(&cp, OpenFlags::SQLITE_OPEN_READ_ONLY)
                else {
                    continue;
                };
                if !conflict_merge::sqlite_has_table(&cconn, "assets") {
                    continue;
                }
                let (ins, upd) = conflict_merge::merge_conflict_db_into_primary(&mut pconn, &cconn, ts)?;
                merged_inserted += ins;
                merged_updated += upd;
            }
        } else if strat == "keep_both" {
            // Preserve every conflicting SQLite DB as an explicit standalone snapshot copy in arch_dir
            // while keeping primary_db untouched and clearing conflicts from the library directory.
            for (idx, (_, cp)) in fs_entries
                .iter()
                .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                .chain(extra_entries.iter())
                .enumerate()
            {
                if cp.is_file() {
                    let fname = cp
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("conflict.sqlite");
                    let _ = fs::copy(cp, arch_dir.join(format!("kept_conflict_{idx}_{fname}")));
                }
            }
        }

        // Archive all filesystem conflict files out of scan_dirs and copy extra NSFileVersion paths into arch_dir
        let mut archived_files = Vec::new();
        for (idx, (rel, src)) in fs_entries.iter().enumerate() {
            if !src.exists() {
                continue;
            }
            let flat = rel.replace('/', "__");
            let mut dst = arch_dir.join(&flat);
            if dst.exists() {
                dst = arch_dir.join(format!("{idx}__{flat}"));
            }
            if fs::rename(src, &dst).is_err() {
                fs::copy(src, &dst)?;
                fs::remove_file(src)?;
            }
            archived_files.push(rel.clone());
        }
        for (idx, (lbl, src)) in extra_entries.iter().enumerate() {
            if !src.exists() {
                continue;
            }
            let base_name = src
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("version.sqlite");
            let dst = arch_dir.join(format!("version_{idx}__{base_name}"));
            let _ = fs::copy(src, &dst);
            archived_files.push(lbl.clone());
        }

        // Mandatory post-resolution PRAGMA integrity_check on primary_db
        if primary_db.is_file() {
            let check = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let ic: String = check
                .query_row("PRAGMA integrity_check", [], |r| r.get(0))
                .unwrap_or_else(|_| "error".into());
            if !ic.eq_ignore_ascii_case("ok") {
                return Err(StoreError::Conflict(format!(
                    "post-resolution integrity_check failed: {ic}"
                )));
            }
        }

        let remaining_conflicts = scan_sync_conflicts_in_dirs(&effective_scan_dirs);
        Ok(ConflictResolveReport {
            strategy: strat,
            archived_files,
            archive_dir: arch_dir.to_string_lossy().into_owned(),
            merged_inserted,
            merged_updated,
            remaining_conflicts,
        })
    }
}

fn is_inplace_catalog_db(primary_db: &Path) -> bool {
    if !primary_db.is_file() || is_cloud_evicted_path(primary_db) {
        return false;
    }
    let Ok(conn) = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY) else {
        return false;
    };
    let mode: Option<String> = conn
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'mode'",
            [],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten();
    mode.as_deref().is_some_and(|m| {
        m.eq_ignore_ascii_case(StoreMode::InPlace.as_str())
            || m.eq_ignore_ascii_case("in_place")
            || m.eq_ignore_ascii_case("in-place")
    })
}

/// Defense-in-depth boundary guard: for In-Place catalogs (`library_meta.mode = 'in_place'`),
/// restrict conflict scanning & archival strictly to the out-of-library `primary_db.parent()`
/// directory (`STATE_DIR/inplace/<id>/`), ensuring `inspect_sync_conflicts_ex` and
/// `resolve_sync_conflicts_ex` NEVER scan, rename, or remove files inside the user's mounted folder.
fn filter_conflict_scan_dirs<'a>(scan_dirs: &[&'a Path], primary_db: &'a Path) -> Vec<&'a Path> {
    if is_inplace_catalog_db(primary_db) {
        return primary_db.parent().into_iter().collect();
    }
    scan_dirs.to_vec()
}

fn is_sqlite_conflict_db_path(rel_or_name: &str) -> bool {
    let low = rel_or_name.to_ascii_lowercase();
    if low.ends_with("-wal") || low.ends_with("-shm") || low.ends_with("-journal") {
        return false;
    }
    low.ends_with(".sqlite") || low.contains(".sqlite-") || low.contains(".sqlite.")
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ConflictAssetSummary {
    name: String,
    star: i64,
    triage: i64,
    annotation: String,
    is_deleted: bool,
    mtime_ms: i64,
}

fn load_conflict_asset_summary_map(conn: &Connection) -> StoreResult<HashMap<String, ConflictAssetSummary>> {
    let mut map = HashMap::new();
    let mut stmt = conn.prepare(
        "SELECT id, name, star, triage, annotation, is_deleted, mtime_ms FROM assets",
    )?;
    let mut rows = stmt.query([])?;
    while let Some(r) = rows.next()? {
        map.insert(
            r.get::<_, String>(0)?,
            ConflictAssetSummary {
                name: r.get(1)?,
                star: r.get(2)?,
                triage: r.get(3)?,
                annotation: r.get(4)?,
                is_deleted: r.get::<_, i64>(5)? != 0,
                mtime_ms: r.get(6)?,
            },
        );
    }
    Ok(map)
}

/// Indexed CAS hashes loaded from `assets.{content_prefix_sha1, content_sha256}`.
#[derive(Debug, Clone, Default)]
pub struct AssetCasHash {
    pub prefix_sha1: Option<Vec<u8>>,
    pub sha256: Option<Vec<u8>>,
}

/// Optional incremental SHA-256 bit-rot verification controls for `Store::health_check_ex`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BitRotCheckOptions {
    #[serde(default, alias = "verify_sha256")]
    pub verify_sha256: bool,
    #[serde(default, alias = "sample_limit")]
    pub sample_limit: Option<usize>,
    #[serde(default, alias = "after_asset_id")]
    pub after_asset_id: Option<String>,
    #[serde(default, alias = "max_bytes")]
    pub max_bytes: Option<u64>,
}

/// One asset whose on-disk SHA-256 diverged from the stored `assets.content_sha256`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BitRotCorruptedItem {
    pub asset_id: String,
    pub rel_path: String,
    pub expected_sha256: String,
    pub actual_sha256: String,
    pub expected_size: i64,
    pub actual_size: u64,
}

/// Incremental SHA-256 bit-rot verification summary embedded in `HealthCheckReport`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BitRotCheckReport {
    pub enabled: bool,
    pub checked: usize,
    pub passed: usize,
    pub corrupted: Vec<BitRotCorruptedItem>,
    pub missing_on_disk: usize,
    pub skipped_cloud_evicted: usize,
    pub skipped_no_hash: usize,
    pub bytes_verified: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor_asset_id: Option<String>,
    pub completed_full_pass: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HealthCheckReport {
    pub ok: bool,
    pub schema_version: i32,
    pub quick_check_ok: bool,
    pub quick_check_messages: Vec<String>,
    pub foreign_key_violations: usize,
    pub asset_count: usize,
    pub missing_assets: usize,
    pub orphan_media_count: usize,
    pub orphan_media_sample: Vec<String>,
    pub undo_entries: usize,
    pub undo_bytes: u64,
    pub db_size_bytes: u64,
    pub freelist_bytes: u64,
    pub fts_enabled: bool,
    pub sync_safe_mode: bool,
    pub sync_conflict_files: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bit_rot: Option<BitRotCheckReport>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotRestoreReport {
    pub restored_from: String,
    pub backup_path: String,
    pub asset_count: usize,
    pub library_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompactReport {
    pub before_bytes: u64,
    pub after_bytes: u64,
    pub freed_bytes: u64,
    pub pruned_undo_entries: usize,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpSyncReport {
    pub direction: String,
    pub scanned: usize,
    pub imported: usize,
    pub exported: usize,
    pub touched_asset_ids: Vec<String>,
    pub errors: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictDiffSample {
    pub asset_id: String,
    pub name: String,
    pub primary_mtime_ms: i64,
    pub conflict_mtime_ms: i64,
    pub primary_star: i64,
    pub conflict_star: i64,
    pub primary_triage: i64,
    pub conflict_triage: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictSqliteDiff {
    pub conflict_file: String,
    pub primary_assets: usize,
    pub conflict_assets: usize,
    pub only_in_primary: usize,
    pub only_in_conflict: usize,
    pub newer_in_conflict: usize,
    pub newer_in_primary: usize,
    pub diverged_same_ts: usize,
    pub samples: Vec<ConflictDiffSample>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictInspectReport {
    pub has_conflict: bool,
    pub conflict_files: Vec<String>,
    pub sqlite_diffs: Vec<ConflictSqliteDiff>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictResolveReport {
    pub strategy: String,
    pub archived_files: Vec<String>,
    pub archive_dir: String,
    pub merged_inserted: usize,
    pub merged_updated: usize,
    pub remaining_conflicts: Vec<String>,
}

impl IngestSink for Store {
    fn sink_upsert_assets_batch(
        &mut self,
        assets: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.upsert_assets_batch(assets, label)
    }

    fn sink_create_folders_batch(
        &mut self,
        folders: &[FolderCreate],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.create_folders_batch(folders, label)
    }

    fn sink_reconcile_inplace_paths(
        &mut self,
        changed_paths: &[PathBuf],
        full_scan: bool,
    ) -> StoreResult<ReconcileStats> {
        reconcile_inplace_paths(self, changed_paths, full_scan)
    }
}

pub(crate) fn load_meta_map(conn: &Connection) -> StoreResult<HashMap<String, String>> {
    let mut stmt = conn.prepare("SELECT key, value FROM library_meta")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
    let mut map = HashMap::new();
    for item in rows {
        let (k, v) = item?;
        map.insert(k, v);
    }
    Ok(map)
}

fn count_eagle_folders(nodes: &[serde_json::Value]) -> usize {
    let mut total = 0usize;
    for n in nodes {
        total += 1;
        if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
            total += count_eagle_folders(ch);
        }
    }
    total
}

#[derive(Default)]
struct SqliteProbeInfo {
    sync_safe: Option<bool>,
    xmp_mode: Option<String>,
    items: Option<usize>,
    folders: Option<usize>,
    tags: Option<usize>,
    data_version: Option<i64>,
    last_writer_device: Option<String>,
    last_writer_host: Option<String>,
    last_writer_ts_ms: Option<i64>,
    source_provider: Option<String>,
}

fn query_sqlite_probe_info(catalog_path: &Path) -> SqliteProbeInfo {
    if is_cloud_evicted_path(catalog_path) {
        return SqliteProbeInfo::default();
    }
    let Ok(conn) = Connection::open_with_flags(catalog_path, OpenFlags::SQLITE_OPEN_READ_ONLY) else {
        return SqliteProbeInfo::default();
    };
    let meta = load_meta_map(&conn).unwrap_or_default();
    let sync_safe = meta
        .get("sync_safe_mode")
        .map(|val| val == "1" || val.eq_ignore_ascii_case("true"));
    let xmp_mode = conn
        .query_row::<String, _, _>(
            "SELECT xmp_mode FROM in_place_roots ORDER BY root_id LIMIT 1",
            [],
            |r| r.get(0),
        )
        .ok()
        .or_else(|| meta.get("xmp_mode").cloned())
        .and_then(|raw| XmpMode::parse(&raw).map(|m| m.as_str().to_string()));
    let items = conn
        .query_row::<i64, _, _>("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
        .ok()
        .map(|v| v.max(0) as usize);
    let folders = conn
        .query_row::<i64, _, _>("SELECT COUNT(*) FROM folders", [], |r| r.get(0))
        .ok()
        .map(|v| v.max(0) as usize);
    let tags = conn
        .query_row::<i64, _, _>("SELECT COUNT(*) FROM tags", [], |r| r.get(0))
        .ok()
        .map(|v| v.max(0) as usize);
    let data_version = conn
        .query_row::<i64, _, _>("PRAGMA data_version", [], |r| r.get(0))
        .ok();
    let (last_writer_device, last_writer_host, last_writer_ts_ms) =
        parse_last_writer_from_meta(&meta);
    let source_provider = meta
        .get("source_provider")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    SqliteProbeInfo {
        sync_safe,
        xmp_mode,
        items,
        folders,
        tags,
        data_version,
        last_writer_device,
        last_writer_host,
        last_writer_ts_ms,
        source_provider,
    }
}

fn is_path_writable_best_effort(p: &Path) -> bool {
    let Ok(md) = fs::metadata(p) else {
        return false;
    };
    if md.permissions().readonly() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        if let Ok(c) = CString::new(p.as_os_str().as_bytes()) {
            return unsafe { libc::access(c.as_ptr(), libc::W_OK) } == 0;
        }
    }
    true
}

/// Probe any local directory to classify it as `trove_managed`, `eagle_legacy`, `in_place`, or `plain_dir`.
/// Never opens cloud-evicted (`SF_DATALESS` or `.icloud`) catalog/manifest files!
pub fn probe_library(path: &Path, state_dir: Option<&Path>) -> ProbeResult {
    let exists = path.exists();
    let canon = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let path_str = canon.to_string_lossy().into_owned();
    let cloud_provider = cloud_provider_for_path(&canon)
        .or_else(|| cloud_provider_for_path(path))
        .map(str::to_string);
    let cloud_synced = cloud_provider.is_some();

    if !exists || !canon.is_dir() {
        // Check whether this offline/unmounted path is a registered In-Place root!
        if let Some(sdir) = state_dir {
            let reg = load_inplace_registry(sdir);
            if let Some(entry) = find_inplace_registry_entry(&reg, path) {
                let cat = inplace_catalog_path(sdir, &entry.library_id);
                let cat_dataless = is_cloud_evicted_path(&cat);
                let conflicts = cat
                    .parent()
                    .map(scan_sync_conflict_files)
                    .unwrap_or_default();
                let info = if cat.is_file() && !cat_dataless {
                    query_sqlite_probe_info(&cat)
                } else {
                    SqliteProbeInfo {
                        xmp_mode: entry.xmp_mode.clone(),
                        ..Default::default()
                    }
                };
                return ProbeResult {
                    path: path_str,
                    exists,
                    library_kind: LibraryKind::InPlace,
                    library_id: Some(entry.library_id.clone()),
                    name: entry.name.clone().or_else(|| {
                        path.file_name().and_then(|s| s.to_str()).map(str::to_string)
                    }),
                    format_version: Some(SCHEMA_VERSION as u32),
                    sync_safe_mode: info.sync_safe,
                    has_sync_conflict: !conflicts.is_empty(),
                    conflict_files: conflicts,
                    is_cloud_synced_path: cloud_synced,
                    cloud_provider,
                    is_catalog_dataless: cat_dataless,
                    store_suspended: false,
                    data_version: info.data_version,
                    last_writer_device: info.last_writer_device,
                    last_writer_host: info.last_writer_host,
                    last_writer_ts_ms: info.last_writer_ts_ms,
                    writable: false,
                    xmp_mode: info.xmp_mode,
                    catalog_path: Some(cat.to_string_lossy().into_owned()),
                    item_count: info.items,
                    folder_count: info.folders,
                    tag_count: info.tags,
                    source_provider: info.source_provider,
                };
            }
        }
        return ProbeResult {
            path: path_str,
            exists,
            library_kind: LibraryKind::PlainDir,
            library_id: None,
            name: None,
            format_version: None,
            sync_safe_mode: None,
            has_sync_conflict: false,
            conflict_files: Vec::new(),
            is_cloud_synced_path: cloud_synced,
            cloud_provider,
            is_catalog_dataless: false,
            store_suspended: false,
            data_version: None,
            last_writer_device: None,
            last_writer_host: None,
            last_writer_ts_ms: None,
            writable: false,
            xmp_mode: None,
            catalog_path: None,
            item_count: None,
            folder_count: None,
            tag_count: None,
            source_provider: None,
        };
    }

    // 1. Managed `.trovelib` package (including when manifest.json or catalog.sqlite is cloud-evicted!)
    let manifest_path = canon.join("manifest.json");
    let catalog_path = canon.join("catalog.sqlite");
    let manifest_dataless = is_cloud_evicted_path(&manifest_path);
    let catalog_dataless = is_cloud_evicted_path(&catalog_path);
    let has_manifest = manifest_path.is_file() || manifest_dataless;
    let has_catalog = catalog_path.is_file() || catalog_dataless;
    if has_manifest && has_catalog {
        let conflicts = scan_sync_conflict_files(&canon);
        let manifest: Option<ManifestDoc> = if manifest_dataless {
            None
        } else {
            fs::read_to_string(&manifest_path)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
        };
        let info = if catalog_dataless {
            SqliteProbeInfo::default()
        } else {
            query_sqlite_probe_info(&catalog_path)
        };
        let has_conflict = !conflicts.is_empty();
        let is_cat_dataless = manifest_dataless || catalog_dataless;
        let writable =
            !has_conflict && !is_cat_dataless && is_path_writable_best_effort(&catalog_path);
        return ProbeResult {
            path: path_str,
            exists: true,
            library_kind: LibraryKind::TroveManaged,
            library_id: manifest.as_ref().map(|m| m.library_id.clone()),
            name: manifest
                .as_ref()
                .map(|m| m.name.clone())
                .or_else(|| canon.file_stem().and_then(|s| s.to_str()).map(str::to_string)),
            format_version: manifest.as_ref().map(|m| m.format_version),
            sync_safe_mode: info.sync_safe,
            has_sync_conflict: has_conflict,
            conflict_files: conflicts,
            is_cloud_synced_path: cloud_synced,
            cloud_provider,
            is_catalog_dataless: is_cat_dataless,
            store_suspended: false,
            data_version: info.data_version,
            last_writer_device: info.last_writer_device,
            last_writer_host: info.last_writer_host,
            last_writer_ts_ms: info.last_writer_ts_ms,
            writable,
            xmp_mode: info.xmp_mode,
            catalog_path: Some(catalog_path.to_string_lossy().into_owned()),
            item_count: info.items,
            folder_count: info.folders,
            tag_count: info.tags,
            source_provider: info.source_provider,
        };
    }

    // 2. Legacy Eagle `.library`
    let eagle_images = canon.join("images");
    let eagle_meta = canon.join("metadata.json");
    let eagle_meta_dataless = is_cloud_evicted_path(&eagle_meta);
    if eagle_images.is_dir() && (eagle_meta.is_file() || eagle_meta_dataless) {
        let conflicts = scan_sync_conflict_files(&canon);
        let has_conflict = !conflicts.is_empty();
        let meta_val: Option<serde_json::Value> = if eagle_meta_dataless {
            None
        } else {
            fs::read_to_string(&eagle_meta)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
        };
        let name = meta_val
            .as_ref()
            .and_then(|v| v.get("name").and_then(|n| n.as_str()).map(str::to_string))
            .filter(|s| !s.is_empty())
            .or_else(|| canon.file_stem().and_then(|s| s.to_str()).map(str::to_string));
        let folder_count = meta_val
            .as_ref()
            .and_then(|v| v.get("folders").and_then(|f| f.as_array()))
            .map(|arr| count_eagle_folders(arr));
        let item_count = fs::read_dir(&eagle_images).ok().map(|rd| {
            rd.flatten()
                .filter(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|n| n.ends_with(".info"))
                })
                .count()
        });
        let tags_json_path = canon.join("tags.json");
        let tag_count = if is_cloud_evicted_path(&tags_json_path) {
            None
        } else {
            fs::read_to_string(tags_json_path)
                .ok()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
                .and_then(|v| v.get("historyTags").and_then(|a| a.as_array()).map(|a| a.len()))
        };
        let writable = !has_conflict && !eagle_meta_dataless && is_path_writable_best_effort(&canon);
        return ProbeResult {
            path: path_str,
            exists: true,
            library_kind: LibraryKind::EagleLegacy,
            library_id: None,
            name,
            format_version: None,
            sync_safe_mode: None,
            has_sync_conflict: has_conflict,
            conflict_files: conflicts,
            is_cloud_synced_path: cloud_synced,
            cloud_provider,
            is_catalog_dataless: eagle_meta_dataless,
            store_suspended: false,
            data_version: None,
            last_writer_device: None,
            last_writer_host: None,
            last_writer_ts_ms: None,
            writable,
            xmp_mode: None,
            catalog_path: None,
            item_count,
            folder_count,
            tag_count,
            source_provider: None,
        };
    }

    // 3. Registered In-Place directory in `<state_dir>/inplace_registry.json`
    if let Some(sdir) = state_dir {
        let reg = load_inplace_registry(sdir);
        if let Some(entry) = find_inplace_registry_entry(&reg, &canon) {
            let cat = inplace_catalog_path(sdir, &entry.library_id);
            let cat_dataless = is_cloud_evicted_path(&cat);
            // In-Place iron law: only inspect the out-of-library `STATE_DIR/inplace/<id>/` catalog dir,
            // never the user's original mounted folder `canon`.
            let conflicts = cat
                .parent()
                .map(scan_sync_conflict_files)
                .unwrap_or_default();
            let has_conflict = !conflicts.is_empty();
            let info = if cat.is_file() && !cat_dataless {
                query_sqlite_probe_info(&cat)
            } else {
                SqliteProbeInfo {
                    xmp_mode: entry.xmp_mode.clone(),
                    ..Default::default()
                }
            };
            let writable = !has_conflict
                && !cat_dataless
                && is_path_writable_best_effort(&canon)
                && (!cat.is_file() || is_path_writable_best_effort(&cat));
            return ProbeResult {
                path: path_str,
                exists: true,
                library_kind: LibraryKind::InPlace,
                library_id: Some(entry.library_id.clone()),
                name: entry.name.clone().or_else(|| {
                    canon.file_name().and_then(|s| s.to_str()).map(str::to_string)
                }),
                format_version: Some(SCHEMA_VERSION as u32),
                sync_safe_mode: info.sync_safe,
                has_sync_conflict: has_conflict,
                conflict_files: conflicts,
                is_cloud_synced_path: cloud_synced,
                cloud_provider,
                is_catalog_dataless: cat_dataless,
                store_suspended: false,
                data_version: info.data_version,
                last_writer_device: info.last_writer_device,
                last_writer_host: info.last_writer_host,
                last_writer_ts_ms: info.last_writer_ts_ms,
                writable,
                xmp_mode: info.xmp_mode,
                catalog_path: Some(cat.to_string_lossy().into_owned()),
                item_count: info.items,
                folder_count: info.folders,
                tag_count: info.tags,
                source_provider: info.source_provider,
            };
        }
    }

    // 4. Plain directory
    ProbeResult {
        path: path_str,
        exists: true,
        library_kind: LibraryKind::PlainDir,
        library_id: None,
        name: canon.file_name().and_then(|s| s.to_str()).map(str::to_string),
        format_version: None,
        sync_safe_mode: None,
        has_sync_conflict: false,
        conflict_files: Vec::new(),
        is_cloud_synced_path: cloud_synced,
        cloud_provider,
        is_catalog_dataless: false,
        store_suspended: false,
        data_version: None,
        last_writer_device: None,
        last_writer_host: None,
        last_writer_ts_ms: None,
        writable: is_path_writable_best_effort(&canon),
        xmp_mode: None,
        catalog_path: None,
        item_count: None,
        folder_count: None,
        tag_count: None,
        source_provider: None,
    }
}

#[cfg(test)]
mod m4_sync_fts_tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let d = std::env::temp_dir().join(format!("trove_m4_store_{tag}_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn cloud_path_heuristics_detect_icloud_syncthing_dropbox_onedrive() {
        let base = tmp_dir("cloud_heur");
        assert!(!is_cloud_synced_path(&base));

        // Ancestor `.stfolder` (Syncthing)
        let st_root = base.join("SyncRoot");
        let nested = st_root.join("Sub/MyLib.trovelib");
        fs::create_dir_all(&nested).unwrap();
        fs::create_dir_all(st_root.join(".stfolder")).unwrap();
        assert!(is_cloud_synced_path(&nested));

        // Virtual paths for iCloud Drive / Dropbox / OneDrive
        assert!(is_cloud_synced_path(Path::new(
            "/Users/alice/Library/Mobile Documents/com~apple~CloudDocs/Assets.trovelib"
        )));
        assert!(is_cloud_synced_path(Path::new(
            "/Users/alice/Library/CloudStorage/Dropbox/Design.trovelib"
        )));
        assert!(is_cloud_synced_path(Path::new(
            "/Users/alice/Dropbox/Studio.trovelib"
        )));
        assert!(is_cloud_synced_path(Path::new(
            "/Users/alice/OneDrive - Acme/Ref.trovelib"
        )));
        assert!(!is_cloud_synced_path(Path::new("/Users/alice/Pictures/Local.trovelib")));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn sync_safe_mode_and_conflict_readonly_protection() {
        let base = tmp_dir("sync_safe");
        let lib_dir = base.join("Studio.trovelib");
        let mut st = Store::create_managed(&lib_dir, "Studio").unwrap();
        assert!(!st.is_sync_safe_mode());
        assert!(!st.has_sync_conflict());
        assert!(st.is_writable());

        // Switch ON Sync-Safe Mode: DELETE journal, no residual -wal, fullfsync=OFF
        st.set_sync_safe_mode(true).unwrap();
        assert!(st.is_sync_safe_mode());
        let jm: String = st
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm.to_ascii_lowercase(), "delete");
        let ff: i64 = st
            .conn()
            .query_row("PRAGMA fullfsync", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ff, 0);
        assert!(!lib_dir.join("catalog.sqlite-wal").exists());

        // Toggle OFF back to WAL
        st.set_sync_safe_mode(false).unwrap();
        assert!(!st.is_sync_safe_mode());
        let jm2: String = st
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm2.to_ascii_lowercase(), "wal");

        // Re-enable Sync-Safe before dropping and simulate Syncthing/Dropbox conflict copy
        st.set_sync_safe_mode(true).unwrap();
        drop(st);

        fs::write(lib_dir.join("catalog.sqlite.sync-conflict-20261130-120000"), b"dup").unwrap();
        fs::write(lib_dir.join("catalog (Alice's conflicted copy).sqlite"), b"dup2").unwrap();
        fs::write(lib_dir.join("data.sqlite-conflict-1"), b"dup3").unwrap();

        let probed = probe_library(&lib_dir, None);
        assert!(probed.has_sync_conflict);
        assert!(!probed.writable);
        assert_eq!(probed.conflict_files.len(), 3);
        assert_eq!(probed.sync_safe_mode, Some(true));

        let mut st2 = Store::open_managed(&lib_dir).unwrap();
        assert!(st2.has_sync_conflict());
        assert!(!st2.is_writable());
        assert_eq!(st2.sync_conflict_files().len(), 3);
        // Every mutating operation MUST be refused with StoreError::Conflict
        assert!(matches!(
            st2.set_sync_safe_mode(false),
            Err(StoreError::Conflict(_))
        ));
        assert!(matches!(
            st2.set_xmp_mode(XmpMode::ReadWrite),
            Err(StoreError::Conflict(_))
        ));
        assert!(matches!(
            st2.ensure_fts_index(),
            Err(StoreError::Conflict(_))
        ));
        // Integrity check passes (0 corruption)
        let integrity: String = st2
            .conn()
            .query_row("PRAGMA integrity_check", [], |r| r.get(0))
            .unwrap();
        assert_eq!(integrity, "ok");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn fts5_on_demand_and_short_term_fallback_invariant() {
        let base = tmp_dir("fts5");
        let lib_dir = base.join("FtsLib.trovelib");
        let mut st = Store::create_managed(&lib_dir, "FtsLib").unwrap();
        // Small library must NOT auto-create fts_assets
        assert!(!st.has_fts_index());
        assert!(!st.maybe_ensure_fts_index().unwrap());
        assert!(!st.has_fts_index());

        let up = AssetUpsert {
            asset: AssetRow {
                id: "A_CN1".into(),
                root_id: "managed".into(),
                rel_path: "00/A_CN1__design.png".into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: "界面设计稿_cyberpunk".into(),
                ext: "png".into(),
                mime: Some("image/png".into()),
                width: Some(800.0),
                height: Some(600.0),
                size_bytes: 1024,
                duration_sec: None,
                btime_ms: 1000,
                mtime_ms: 1000,
                file_mtime_ns: 0,
                star: 4,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: "赛博朋克霓虹参考".into(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec!["设计".into(), "poster".into()],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        st.upsert_assets_batch(&[up], "seed").unwrap();

        // Explicit ensure_fts_index builds fts_assets
        assert!(st.ensure_fts_index().unwrap());
        assert!(st.has_fts_index());
        assert!(!st.ensure_fts_index().unwrap());

        // >= 3 char ASCII and CJK terms hit via FTS5
        let hits_en = st.fts_search_ids(&["cyberpunk"]).unwrap().unwrap();
        assert_eq!(hits_en, vec!["A_CN1"]);
        let hits_cn3 = st.fts_search_ids(&["赛博朋"]).unwrap().unwrap();
        assert_eq!(hits_cn3, vec!["A_CN1"]);

        // HARD IRON RULE: < 3 char CJK ("设计") MUST return None so caller falls back to Rust memory!
        assert!(st.fts_search_ids(&["设计"]).unwrap().is_none());
        assert!(st.fts_search_ids(&["ui"]).unwrap().is_none());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v080_schema_v1_to_v2_hot_backup_undo_prune_conflict_merge_and_multiroot() {
        let base = std::env::temp_dir().join(format!(
            "trove_store_v080_{}_{}",
            std::process::id(),
            now_ms()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        // 1. Construct a genuine Schema v1 SQLite database and verify v1 -> v2 upgrade creates VACUUM INTO backup
        let v1_db = base.join("legacy_v1.sqlite");
        let backup_dir = base.join("backups");
        {
            let conn = Connection::open(&v1_db).unwrap();
            apply_connection_pragmas(&conn).unwrap();
            conn.execute_batch(SCHEMA_V1_DDL).unwrap();
            conn.execute_batch("PRAGMA user_version = 1;").unwrap();
            conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('library_id', 'trv_test_v1')",
                [],
            )
            .unwrap();
            let bkp = init_or_validate_schema_with_backup(&conn, Some(&v1_db), Some(&backup_dir))
                .unwrap()
                .expect("v1->v2 migration MUST create automatic VACUUM INTO backup");
            assert!(bkp.is_file(), "hot backup file must exist");
            let uv: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
            assert_eq!(uv, SCHEMA_VERSION);
            // Backup itself remains intact at v1
            let bconn = Connection::open(&bkp).unwrap();
            let buv: i32 = bconn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
            assert_eq!(buv, 1);
            // Verify v2 tables exist
            for tbl in [
                "asset_quality",
                "asset_ai_enrichment",
                "video_keyframes",
                "dup_ignore_pairs",
                "audio_waveforms",
                "workflow_kv",
            ] {
                let exists: i64 = conn
                    .query_row(
                        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
                        params![tbl],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(exists, 1, "missing v2 table {tbl}");
            }
            // Reject future schema version cleanly
            conn.execute_batch("PRAGMA user_version = 99;").unwrap();
            assert!(matches!(
                init_or_validate_schema_with_backup(&conn, Some(&v1_db), Some(&backup_dir)),
                Err(StoreError::UnsupportedSchemaVersion(99))
            ));
        }

        // 2. Managed library: undo_log pruning cap, health_check, compact, v2 workflow sections
        let lib_dir = base.join("Demo.trovelib");
        let mut st = Store::create_managed(&lib_dir, "Demo").unwrap();
        // Configure tiny step cap (3) to test pruning deterministically
        st.conn()
            .execute(
                "INSERT OR REPLACE INTO library_meta (key, value) VALUES ('undo_max_steps', '3')",
                [],
            )
            .unwrap();
        for i in 0..6 {
            let aid = format!("A{i}");
            let up = AssetUpsert {
                asset: AssetRow {
                    id: aid.clone(),
                    root_id: "managed".into(),
                    rel_path: format!("00/{aid}__pic.png"),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: Some(vec![i as u8; 32]),
                    name: format!("Pic {i}"),
                    ext: "png".into(),
                    mime: Some("image/png".into()),
                    width: Some(100.0),
                    height: Some(100.0),
                    size_bytes: 512,
                    duration_sec: None,
                    btime_ms: 1000 + i as i64,
                    mtime_ms: 1000 + i as i64,
                    file_mtime_ns: 0,
                    star: 3,
                    triage: 0,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: String::new(),
                    annotation: String::new(),
                    dominant_rgb: None,
                    palettes_json: None,
                    thumb_rel_path: None,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                },
                folder_ids: vec![],
                tags: vec![],
                shadow_tags: vec![],
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: vec![],
            };
            st.upsert_assets_batch(&[up], &format!("add {i}")).unwrap();
        }
        let undo_cnt: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM undo_log", [], |r| r.get(0))
            .unwrap();
        assert!(undo_cnt <= 3, "undo_log must be pruned to cap=3, got {undo_cnt}");
        assert!(st.find_asset_id_by_sha256(&[2u8; 32]).unwrap().is_some());

        // v2 workflow mutations & getters
        st.workflow_mutate_json("shelf.set", r#"{"items":["A0","A1"]}"#).unwrap();
        st.workflow_mutate_json(
            "video_bookmarks.set",
            r#"{"assetId":"A0","bookmarks":[{"id":"bm1","ts":1.5,"endTs":4.25,"endTimestampSeconds":4.25,"label":"Intro","note":"opening beat","color":"amber"}]}"#,
        )
        .unwrap();
        st.workflow_mutate_json("dup_ignore.add", r#"{"assetA":"A0","assetB":"A1"}"#).unwrap();
        st.workflow_mutate_json("asset.set_rotation", r#"{"assetId":"A0","rotationDeg":90}"#).unwrap();
        st.workflow_mutate_json("asset.set_focal", r#"{"assetId":"A0","focalX":0.25,"focalY":0.75}"#).unwrap();
        let all_wf = st.workflow_get_json("all").unwrap();
        assert_eq!(all_wf["shelf"]["default"][0], "A0");
        assert_eq!(all_wf["videoBookmarks"]["A0"][0]["label"], "Intro");
        assert_eq!(all_wf["videoBookmarks"]["A0"][0]["endTs"], 4.25);
        assert_eq!(all_wf["videoBookmarks"]["A0"][0]["endTimestampSeconds"], 4.25);
        assert_eq!(all_wf["videoBookmarks"]["A0"][0]["note"], "opening beat");
        assert_eq!(all_wf["videoBookmarks"]["A0"][0]["color"], "amber");
        let loaded_bm = st.load_all_video_bookmarks().unwrap();
        assert_eq!(loaded_bm["A0"][0]["endTs"], 4.25);
        assert_eq!(loaded_bm["A0"][0]["note"], "opening beat");
        assert_eq!(loaded_bm["A0"][0]["color"], "amber");
        assert_eq!(all_wf["dupIgnorePairs"].as_array().unwrap().len(), 1);
        assert_eq!(all_wf["assetRotations"]["A0"], 90);
        assert_eq!(all_wf["assetFocals"]["A0"]["x"], 0.25);

        let hc = st.health_check().unwrap();
        assert!(hc.ok);
        assert_eq!(hc.schema_version, SCHEMA_VERSION);
        let cmp = st.compact().unwrap();
        assert!(cmp.after_bytes > 0);
        drop(st);

        // 3. Recursive cloud conflict scan (iCloud + OneDrive + Google Drive + nested media) + 3-way semantic merge
        let conflict_copy = lib_dir.join("catalog 2.sqlite");
        fs::copy(lib_dir.join("catalog.sqlite"), &conflict_copy).unwrap();
        // Modify conflict DB with newer star on A0 and brand-new asset A_NEW
        {
            let future_ms = now_ms() + 60_000;
            let cconn = Connection::open(&conflict_copy).unwrap();
            cconn
                .execute(
                    "UPDATE assets SET star = 5, mtime_ms = ?1 WHERE id = 'A0'",
                    params![future_ms],
                )
                .unwrap();
            cconn
                .execute(
                    "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star, triage)
                     VALUES ('A_NEW', 'managed', 'ff/A_NEW__extra.png', 'Extra', 'png', 100, 5000, 5000, 4, 1)",
                    [],
                )
                .unwrap();
        }
        fs::create_dir_all(lib_dir.join("media/aa")).unwrap();
        fs::write(lib_dir.join("media/aa/pic.sync-conflict-20260101.png"), b"x").unwrap();
        let detected = scan_sync_conflict_files(&lib_dir);
        assert!(detected.iter().any(|f| f == "catalog 2.sqlite"));
        assert!(detected.iter().any(|f| f == "media/aa/pic.sync-conflict-20260101.png"));

        let inspect = Store::inspect_sync_conflicts(&lib_dir).unwrap();
        assert!(inspect.has_conflict);
        assert_eq!(inspect.sqlite_diffs.len(), 1);
        assert_eq!(inspect.sqlite_diffs[0].only_in_conflict, 1);
        assert_eq!(inspect.sqlite_diffs[0].newer_in_conflict, 1);

        let resolved = Store::resolve_sync_conflicts(
            &lib_dir,
            "merge_latest",
            None,
            Some(&base.join("conflict-archive")),
        )
        .unwrap();
        assert!(resolved.remaining_conflicts.is_empty());
        assert_eq!(resolved.merged_inserted, 1);
        assert_eq!(resolved.merged_updated, 1);
        let reopened = Store::open_managed(&lib_dir).unwrap();
        assert!(reopened.is_writable());
        let a0_star: i64 = reopened
            .conn()
            .query_row("SELECT star FROM assets WHERE id = 'A0'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(a0_star, 5);
        assert_eq!(reopened.asset_count().unwrap(), 7);
        drop(reopened);

        // 4. Multi-root In-Place + lock-free two-phase reconcile
        let r1 = base.join("root1");
        let r2 = base.join("root2");
        let state_dir = base.join("state");
        fs::create_dir_all(&r1).unwrap();
        fs::create_dir_all(&r2).unwrap();
        fs::write(r1.join("one.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();
        fs::write(r2.join("two.glb"), b"glTF\x02\x00\x00\x00").unwrap();

        let mut ip = Store::open_inplace_in_state_dir(&r1, &state_dir, &InPlaceOpenOptions::default()).unwrap();
        ip.add_in_place_root(&r2, Some("Root 2"), None, None).unwrap();
        let plan = reconcile_prepare_lockfree(
            ip.db_path(),
            ip.root_dir(),
            ip.name(),
            &[],
            true,
            basic_file_probe,
        )
        .unwrap();
        let rep = ip.reconcile_commit_plan(plan).unwrap();
        assert_eq!(rep.added, 2, "must index assets across BOTH mounted in-place roots");
        assert_eq!(ip.asset_count().unwrap(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn icloud_suspend_resume_auto_sync_safe_device_writer_and_full_v2_conflict_merge() {
        let base = tmp_dir("icloud_full");

        // 1. Auto Sync-Safe on iCloud Drive path (`Library/Mobile Documents/com~apple~CloudDocs/...`) + explicit opt-out
        let icloud_root = base
            .join("Library")
            .join("Mobile Documents")
            .join("com~apple~CloudDocs")
            .join("Trove");
        fs::create_dir_all(&icloud_root).unwrap();
        assert_eq!(cloud_provider_for_path(&icloud_root), Some("icloud"));
        let auto_lib = icloud_root.join("AutoSync.trovelib");
        let st_auto = Store::create_managed(&auto_lib, "AutoSync").unwrap();
        assert!(st_auto.is_sync_safe_mode());
        let jm: String = st_auto
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm.to_ascii_lowercase(), "delete");
        assert!(!auto_lib.join("catalog.sqlite-wal").exists());
        drop(st_auto);

        let optout_lib = icloud_root.join("OptOut.trovelib");
        let st_optout = Store::create_managed_with_options(&optout_lib, "OptOut", Some(false)).unwrap();
        assert!(!st_optout.is_sync_safe_mode());
        drop(st_optout);

        // 2. Suspend / Resume, suspended write guard, inode & data_version external change detection, last_writer_*
        let lib_dir = base.join("SyncLife.trovelib");
        let mut st = Store::create_managed(&lib_dir, "SyncLife").unwrap();
        st.set_sync_safe_mode(true).unwrap();

        // Register device info in memory: zero DB write yet!
        st.set_device_info(Some("dev-mac-a".into()), Some("Rain-MacBook".into()));
        assert_eq!(st.last_writer_info(), (None, None, None));

        // Actual write mutation persists last_writer_* in library_meta
        let seed_asset = AssetUpsert {
            asset: AssetRow {
                id: "A1".into(),
                root_id: "managed".into(),
                rel_path: "00/A1__hero.png".into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: "Hero".into(),
                ext: "png".into(),
                mime: Some("image/png".into()),
                width: Some(800.0),
                height: Some(600.0),
                size_bytes: 2048,
                duration_sec: None,
                btime_ms: 1000,
                mtime_ms: 1000,
                file_mtime_ns: 0,
                star: 2,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: "https://old.example".into(),
                annotation: "initial".into(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec!["Alpha".into()],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        st.upsert_assets_batch(&[seed_asset], "seed").unwrap();
        let (lw_dev, lw_host, lw_ts) = st.last_writer_info();
        assert_eq!(lw_dev.as_deref(), Some("dev-mac-a"));
        assert_eq!(lw_host.as_deref(), Some("Rain-MacBook"));
        assert!(lw_ts.is_some());

        // No external change after our own local write
        let chk0 = st.check_external_change().unwrap();
        assert!(!chk0.changed);

        // Suspend -> mutations refused while suspended -> resume with no change -> unchanged!
        let snap = st.suspend().unwrap();
        assert!(st.is_suspended());
        assert!(!st.is_writable());
        assert!(snap.ino.is_some());
        assert!(matches!(
            st.set_sync_safe_mode(false),
            Err(StoreError::Conflict(_))
        ));
        let res_noop = st.resume().unwrap();
        assert!(res_noop.resumed);
        assert!(!res_noop.inode_changed);
        assert!(!res_noop.data_version_changed);
        assert!(st.is_writable());

        // Suspend -> external in-place SQLite UPDATE -> resume detects data_version_changed!
        st.suspend().unwrap();
        {
            let ext_conn = Connection::open(lib_dir.join("catalog.sqlite")).unwrap();
            ext_conn
                .execute("UPDATE assets SET star = 4 WHERE id = 'A1'", [])
                .unwrap();
        }
        let res_upd = st.resume().unwrap();
        assert!(res_upd.resumed);
        assert!(!res_upd.inode_changed);
        assert!(res_upd.data_version_changed);

        // Suspend -> external atomic file replacement (new inode) -> resume detects inode_changed!
        st.suspend().unwrap();
        {
            let replacement = lib_dir.join(".tmp_replace.sqlite");
            fs::copy(lib_dir.join("catalog.sqlite"), &replacement).unwrap();
            fs::rename(&replacement, lib_dir.join("catalog.sqlite")).unwrap();
        }
        let res_ino = st.resume().unwrap();
        assert!(res_ino.resumed);
        assert!(res_ino.inode_changed);

        // Enable FTS5 on primary before conflict merge test
        st.ensure_fts_index().unwrap();
        drop(st);

        // 3. Extended conflict detection: WAL/SHM conflicts + numbered media conflicts (with vs without sibling!)
        assert!(is_cloud_conflict_filename("catalog 2.sqlite-wal", 0));
        assert!(is_cloud_conflict_filename("catalog 2.sqlite-shm", 0));
        assert!(!is_cloud_conflict_filename("catalog.sqlite-wal", 0));
        assert!(!is_cloud_conflict_filename("catalog.sqlite-shm", 0));

        fs::create_dir_all(lib_dir.join("media/00")).unwrap();
        fs::write(lib_dir.join("media/00/A1__hero.png"), b"orig").unwrap();
        fs::write(lib_dir.join("media/00/A1__hero 2.png"), b"dup").unwrap(); // genuine sibling conflict
        fs::write(lib_dir.join("media/00/B9__Design 2.png"), b"user").unwrap(); // NO sibling -> NOT a conflict!
        fs::write(lib_dir.join("catalog 2.sqlite-wal"), b"wal").unwrap();
        let det = scan_sync_conflict_files(&lib_dir);
        assert!(det.iter().any(|f| f == "catalog 2.sqlite-wal"));
        assert!(det.iter().any(|f| f == "media/00/A1__hero 2.png"));
        assert!(!det.iter().any(|f| f.contains("B9__Design 2.png")));

        // 4. External NSFileVersion staged conflict DB + full Schema v2 `merge_latest` + FTS rebuild
        let staged_dir = base.join("staged_versions");
        fs::create_dir_all(&staged_dir).unwrap();
        let staged_conflict_db = staged_dir.join("nsfileversion_v2.sqlite");
        fs::copy(lib_dir.join("catalog.sqlite"), &staged_conflict_db).unwrap();
        {
            let cconn = Connection::open(&staged_conflict_db).unwrap();
            let future = now_ms() + 120_000;
            // Update A1 with v1 + v2 columns
            cconn
                .execute(
                    "UPDATE assets SET star = 5, url = 'https://merged.example', ai_privacy = 2, \
                     extra_json = '{\"src\":\"macB\"}', rotation_deg = 90, focal_x = 0.3, focal_y = 0.7, \
                     media_flags = 7, color_profile = 'Display P3', mtime_ms = ?1 WHERE id = 'A1'",
                    params![future],
                )
                .unwrap();
            // Insert brand-new asset A2, folder F1, smart_folder SF1, tag_group TG1, saved_filter SVF1,
            // stack ST1, moodboard MB1, person P1, EXIF, AI meta, OCR, workflow_kv, asset_quality, tag 'Beta'
            cconn
                .execute(
                    "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star, triage, url, rotation_deg) \
                     VALUES ('A2', 'managed', 'ff/A2__cloud.png', 'CloudArt', 'png', 512, 2000, ?1, 4, 1, 'https://a2.example', 180)",
                    params![future],
                )
                .unwrap();
            cconn
                .execute(
                    "INSERT INTO folders (id, parent_id, name, created_at_ms, updated_at_ms) VALUES ('F1', NULL, 'CloudFolder', 1000, ?1)",
                    params![future],
                )
                .unwrap();
            cconn
                .execute("INSERT INTO asset_folders (asset_id, folder_id, added_at_ms) VALUES ('A2', 'F1', ?1)", params![future])
                .unwrap();
            cconn
                .execute("INSERT INTO tags (name, name_lower, is_starred, in_history, updated_at_ms) VALUES ('Beta', 'beta', 1, 1, ?1)", params![future])
                .unwrap();
            let beta_id: i64 = cconn.query_row("SELECT id FROM tags WHERE name_lower = 'beta'", [], |r| r.get(0)).unwrap();
            cconn.execute("INSERT INTO asset_tags (asset_id, tag_id, is_shadow) VALUES ('A1', ?1, 0)", params![beta_id]).unwrap();
            cconn.execute("INSERT INTO smart_folders (id, name, conditions_json, updated_at_ms) VALUES ('SF1', 'FiveStar', '[]', ?1)", params![future]).unwrap();
            cconn.execute("INSERT INTO saved_filters (id, name, rule_json, updated_at_ms) VALUES ('SVF1', 'Top', '{}', ?1)", params![future]).unwrap();
            cconn.execute("INSERT INTO tag_groups (id, name) VALUES ('TG1', 'Colors')", []).unwrap();
            cconn.execute("INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES ('ST1', 'Burst', 'A1', ?1)", params![future]).unwrap();
            cconn.execute("INSERT INTO stack_members (stack_id, asset_id, position) VALUES ('ST1', 'A1', 0)", []).unwrap();
            cconn.execute("INSERT INTO moodboards (id, name, updated_at_ms) VALUES ('MB1', 'Board', ?1)", params![future]).unwrap();
            cconn.execute("INSERT INTO moodboard_nodes (id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind) VALUES ('N1', 'MB1', 'A1', 10, 20, 100, 100, 1, 'hi', 15.0, 1, 'asset')", []).unwrap();
            cconn.execute("INSERT INTO people (id, name, seq, favorite, hidden) VALUES ('P1', 'Alice', 1, 1, 0)", []).unwrap();
            cconn.execute("INSERT INTO asset_people (asset_id, person_id) VALUES ('A1', 'P1')", []).unwrap();
            cconn.execute("INSERT INTO asset_exif (asset_id, camera, lens) VALUES ('A2', 'Leica Q3', '28mm')", []).unwrap();
            cconn.execute("INSERT INTO asset_ai_meta (asset_id, generator, prompt) VALUES ('A2', 'Flux', 'neon skyline')", []).unwrap();
            cconn.execute("INSERT INTO asset_ocr (asset_id, text, updated_at_ms) VALUES ('A2', 'UniqueCloudOcrToken', ?1)", params![future]).unwrap();
            cconn.execute("INSERT INTO workflow_kv (section, key, value_json, updated_at_ms) VALUES ('shelf', 'default', '[\"A1\",\"A2\"]', ?1)", params![future]).unwrap();
            cconn.execute("INSERT INTO asset_quality (asset_id, aesthetic_score, updated_at_ms) VALUES ('A2', 0.92, ?1)", params![future]).unwrap();
        }

        let inspect_ex = Store::inspect_sync_conflicts_ex(
            &[lib_dir.as_path()],
            &lib_dir.join("catalog.sqlite"),
            std::slice::from_ref(&staged_conflict_db),
        )
        .unwrap();
        assert!(inspect_ex.has_conflict);
        assert_eq!(inspect_ex.sqlite_diffs.len(), 1);
        assert_eq!(inspect_ex.sqlite_diffs[0].only_in_conflict, 1);
        assert_eq!(inspect_ex.sqlite_diffs[0].newer_in_conflict, 1);

        let arch_dir = base.join("arch");
        let resolved = Store::resolve_sync_conflicts_ex(
            &[lib_dir.as_path()],
            &lib_dir.join("catalog.sqlite"),
            "merge_latest",
            None,
            std::slice::from_ref(&staged_conflict_db),
            Some(&arch_dir),
        )
        .unwrap();
        assert!(resolved.remaining_conflicts.is_empty());
        assert_eq!(resolved.merged_inserted, 1);
        assert_eq!(resolved.merged_updated, 1);

        let reopened = Store::open_managed(&lib_dir).unwrap();
        assert!(reopened.is_writable());
        let (url, priv_v, rot, fx, cp): (String, i64, i64, Option<f64>, Option<String>) = reopened
            .conn()
            .query_row(
                "SELECT url, ai_privacy, rotation_deg, focal_x, color_profile FROM assets WHERE id = 'A1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(url, "https://merged.example");
        assert_eq!(priv_v, 2);
        assert_eq!(rot, 90);
        assert_eq!(fx, Some(0.3));
        assert_eq!(cp.as_deref(), Some("Display P3"));
        // Verify child tables & FTS rebuild!
        assert_eq!(reopened.asset_count().unwrap(), 2);
        let fts_hits = reopened.fts_search_ids(&["UniqueCloudOcrToken"]).unwrap().unwrap();
        assert_eq!(fts_hits, vec!["A2"]);
        let shelf_kv: String = reopened
            .conn()
            .query_row(
                "SELECT value_json FROM workflow_kv WHERE section='shelf' AND key='default'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(shelf_kv.contains("A2"));
        drop(reopened);

        // 5. `keep_both` strategy archives conflict and creates explicit standalone copy without touching primary
        let c_both = lib_dir.join("catalog 3.sqlite");
        fs::copy(lib_dir.join("catalog.sqlite"), &c_both).unwrap();
        let res_both = Store::resolve_sync_conflicts_ex(
            &[lib_dir.as_path()],
            &lib_dir.join("catalog.sqlite"),
            "keep_both",
            None,
            &[],
            Some(&arch_dir),
        )
        .unwrap();
        assert_eq!(res_both.strategy, "keep_both");
        assert!(res_both.remaining_conflicts.is_empty());
        assert!(Path::new(&res_both.archive_dir)
            .join("kept_conflict_0_catalog 3.sqlite")
            .is_file());

        // 6. Probe detects dataless catalog placeholder without opening/blocking
        let evicted_lib = base.join("Evicted.trovelib");
        fs::create_dir_all(&evicted_lib).unwrap();
        fs::write(evicted_lib.join(".manifest.json.icloud"), b"ph").unwrap();
        fs::write(evicted_lib.join(".catalog.sqlite.icloud"), b"ph").unwrap();
        let probed_ev = probe_library(&evicted_lib, None);
        assert_eq!(probed_ev.library_kind, LibraryKind::TroveManaged);
        assert!(probed_ev.is_catalog_dataless);
        assert!(!probed_ev.writable);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn schema_v3_migration_virtual_compound_and_undo_e2e() {
        let base = std::env::temp_dir().join(format!(
            "trove_store_v3_{}_{}",
            std::process::id(),
            now_ms()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        // 1. Genuine Schema v2 -> v3 upgrade creates non-empty VACUUM INTO backup & preserves v2 flags
        let v2_db = base.join("legacy_v2.sqlite");
        let bkp_dir = base.join("backups");
        {
            let conn = Connection::open(&v2_db).unwrap();
            apply_connection_pragmas(&conn).unwrap();
            conn.execute_batch(SCHEMA_V1_DDL).unwrap();
            conn.execute_batch(SCHEMA_V2_TABLES_DDL).unwrap();
            conn.execute_batch("ALTER TABLE assets ADD COLUMN media_flags INTEGER NOT NULL DEFAULT 0;").unwrap();
            conn.execute_batch("PRAGMA user_version = 2;").unwrap();
            conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('library_id', 'trv_test_v2')",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO assets (id, root_id, rel_path, name, ext, btime_ms, mtime_ms, media_flags)
                 VALUES ('A_HDR', 'managed', '00/a.exr', 'HDR Shot', 'exr', 1, 1, 6)",
                [],
            )
            .unwrap();
            // Verify conflict readonly allows v2 with ZERO writes
            validate_schema_readonly(&conn).unwrap();
            let bkp = init_or_validate_schema_with_backup(&conn, Some(&v2_db), Some(&bkp_dir))
                .unwrap()
                .expect("v2->v3 must create VACUUM INTO hot backup");
            assert!(bkp.is_file() && fs::metadata(&bkp).unwrap().len() > 0);
            let uv: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
            assert_eq!(uv, 3);
            let traits: i64 = conn
                .query_row("SELECT traits FROM assets WHERE id = 'A_HDR'", [], |r| r.get(0))
                .unwrap();
            assert_eq!(traits, 6, "v2 media_flags must be preserved into v3 traits");
            // Backup stays untouched at v2
            let bconn = Connection::open(&bkp).unwrap();
            let buv: i32 = bconn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
            assert_eq!(buv, 2);
            // Must NOT create fts_assets for small library
            let fts_n: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE name='fts_assets'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(fts_n, 0);
        }

        // 2. Virtual asset CRUD + true Undo/Redo + 2 MiB ceiling
        let lib_dir = base.join("V3.trovelib");
        let mut st = Store::create_managed(&lib_dir, "V3").unwrap();
        let (vid, rep) = st
            .create_virtual_asset(
                VirtualAssetCreate {
                    payload_kind: "prompt_template".into(),
                    name: "Hero Lighting".into(),
                    body_text: "Cinematic {{subject}} in {{mood}} light".into(),
                    tags: vec!["prompt".into()],
                    ..Default::default()
                },
                "新建提示词",
            )
            .unwrap();
        assert_eq!(rep.touched_asset_ids, vec![vid.clone()]);
        let p = st.load_asset_payload(&vid).unwrap().unwrap();
        assert_eq!(p.payload_kind, "prompt_template");
        let v3 = st.load_asset_v3_ext(&vid).unwrap().unwrap();
        assert_eq!(v3.domain, trove_types::AssetDomain::TextCode as u8);
        assert_eq!(v3.representation, trove_types::AssetRepresentation::Virtual as u8);

        // Reject > 2 MiB payload
        assert!(st
            .create_virtual_asset(
                VirtualAssetCreate {
                    payload_kind: "markdown_note".into(),
                    body_text: "x".repeat(MAX_VIRTUAL_PAYLOAD_BYTES + 1),
                    ..Default::default()
                },
                "oversize"
            )
            .is_err());

        // Update + Undo + Redo
        st.update_virtual_asset(
            VirtualAssetUpdate {
                asset_id: vid.clone(),
                body_text: Some("Updated {{subject}}".into()),
                ..Default::default()
            },
            "更新提示词",
        )
        .unwrap();
        assert_eq!(
            st.load_asset_payload(&vid).unwrap().unwrap().body_text,
            "Updated {{subject}}"
        );
        st.undo().unwrap();
        assert_eq!(
            st.load_asset_payload(&vid).unwrap().unwrap().body_text,
            "Cinematic {{subject}} in {{mood}} light"
        );
        st.redo().unwrap();
        assert_eq!(
            st.load_asset_payload(&vid).unwrap().unwrap().body_text,
            "Updated {{subject}}"
        );

        // 3. Compound group -> set_primary -> dissolve (clears COMPOUND_LOCKED, sets split_exempt + suppression) -> Undo
        let up = |id: &str, rel: &str, ext: &str| AssetUpsert {
            asset: AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: rel.into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: id.into(),
                ext: ext.into(),
                mime: None,
                width: Some(1000.0),
                height: Some(800.0),
                size_bytes: 2048,
                duration_sec: None,
                btime_ms: 100,
                mtime_ms: 100,
                file_mtime_ns: 0,
                star: 4,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: String::new(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec!["shoot".into()],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        st.upsert_assets_batch(
            &[up("R1", "00/shot.raf", "raf"), up("J1", "00/shot.jpg", "jpg")],
            "add pair",
        )
        .unwrap();
        st.group_compound_assets(
            "R1",
            &["J1".into()],
            trove_types::CompoundKind::RawJpgPair,
            None,
            "合并 RAW+JPG",
        )
        .unwrap();
        assert_eq!(st.load_asset_members("R1").unwrap().len(), 2);
        let gv3 = st.load_asset_v3_ext("R1").unwrap().unwrap();
        assert_eq!(gv3.bundle_policy, BundlePolicy::Locked as u8);
        assert_ne!(gv3.traits & trove_types::trait_bits::COMPOUND_LOCKED, 0);

        let (restored, _) = st.dissolve_compound_asset("R1", "拆散复合包").unwrap();
        assert_eq!(restored.len(), 2);
        let dv3 = st.load_asset_v3_ext("R1").unwrap().unwrap();
        assert_eq!(dv3.representation, trove_types::AssetRepresentation::Atomic as u8);
        assert_eq!(dv3.bundle_policy, BundlePolicy::SplitExempt as u8);
        assert_eq!(
            dv3.traits & trove_types::trait_bits::COMPOUND_LOCKED,
            0,
            "compound.dissolve MUST clear COMPOUND_LOCKED"
        );
        let sup_count: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM bundle_suppressions", [], |r| r.get(0))
            .unwrap();
        assert_eq!(sup_count, 1);

        // Undo dissolve restores compound bundle & removes suppression!
        st.undo().unwrap();
        assert_eq!(st.load_asset_members("R1").unwrap().len(), 2);
        let sup_after_undo: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM bundle_suppressions", [], |r| r.get(0))
            .unwrap();
        assert_eq!(sup_after_undo, 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1_compound_preservation_demotion_json_patch_subtitles_3d_subdirs_and_archive_entries() {
        use crate::compound_reconcile::TextSegmentPayload;
        use serde_json::json;
        use std::collections::BTreeSet;

        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_store_w1_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("W1Store.trovelib");
        let mut st = Store::create_managed(&lib_dir, "W1Store").unwrap();

        let mk = |id: &str, rel: &str, name: &str, ext: &str, ann: &str, exif: Option<AssetExifRow>, ai: Option<AssetAiMetaRow>, ocr: Option<AssetOcrRow>| AssetUpsert {
            asset: AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: rel.into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: name.into(),
                ext: ext.into(),
                mime: None,
                width: Some(1024.0),
                height: Some(1024.0),
                size_bytes: 1024,
                duration_sec: None,
                btime_ms: 1000,
                mtime_ms: 1000,
                file_mtime_ns: 0,
                star: 3,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: ann.into(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif,
            ai_meta: ai,
            ocr,
            person_ids: vec![],
        };

        // 1. Archive entries workflow_get("archive_entries:<id>") + json_patch preserving fontActivated + stale subtitle cleanup
        st.upsert_assets_batch(
            &[
                mk("ARC1", "00/pack.zip", "pack", "zip", "", None, None, None),
                mk("FNT1", "00/Inter.ttf", "Inter", "ttf", "", None, None, None),
                mk("SUB1", "00/demo.srt", "demo", "srt", "", None, None, None),
            ],
            "seed meta",
        )
        .unwrap();
        st.apply_v3_import_enrichments(
            "managed",
            &[
                crate::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "ARC1".into(),
                    domain: trove_types::AssetDomain::WebArchive as u8,
                    subtype: trove_types::AssetSubtype::ArchivePackage as u8,
                    card_grammar: trove_types::CardGrammar::ArchiveContainer as u8,
                    traits: trove_types::trait_bits::ARCHIVE_INSPECTABLE,
                    frame_count: 1,
                    domain_meta: Some(AssetDomainMetaRow {
                        asset_id: "ARC1".into(),
                        meta_json: Some(
                            json!({
                                "archiveEntries": [
                                    {"path": "docs/readme.md", "size": 120, "isDir": false},
                                    {"path": "icon.png", "size": 512, "isDir": false}
                                ],
                                "entryCount": 2,
                                "fileCount": 2,
                                "extCounts": {"md": 1, "png": 1}
                            })
                            .to_string(),
                        ),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                crate::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "FNT1".into(),
                    domain: trove_types::AssetDomain::Typography as u8,
                    subtype: trove_types::AssetSubtype::FontFile as u8,
                    card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                    traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                    frame_count: 1,
                    domain_meta: Some(AssetDomainMetaRow {
                        asset_id: "FNT1".into(),
                        font_family: Some("Inter".into()),
                        meta_json: Some(json!({"fontActivated": true, "glyphCount": 800}).to_string()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                crate::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "SUB1".into(),
                    domain: trove_types::AssetDomain::TextCode as u8,
                    subtype: trove_types::AssetSubtype::MarkdownNote as u8,
                    card_grammar: trove_types::CardGrammar::TypoText as u8,
                    traits: trove_types::trait_bits::TIMED_SUBTITLE,
                    frame_count: 1,
                    text_segments: vec![
                        TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 0, ts_start_sec: Some(0.0), ts_end_sec: Some(1.0), lang: None, text: "line 0".into() },
                        TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 1, ts_start_sec: Some(1.0), ts_end_sec: Some(2.0), lang: None, text: "line 1".into() },
                        TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 2, ts_start_sec: Some(2.0), ts_end_sec: Some(3.0), lang: None, text: "stale line 2".into() },
                    ],
                    ..Default::default()
                },
            ],
            &[],
        )
        .unwrap();

        let arc_resp = st.workflow_get_json("archive_entries:ARC1").unwrap();
        assert_eq!(arc_resp["assetId"], json!("ARC1"));
        assert_eq!(arc_resp["entryCount"], json!(2));
        assert_eq!(arc_resp["entries"].as_array().unwrap().len(), 2);

        // Re-probe FNT1 with new key & shorter SUB1 -> fontActivated MUST survive and stale chunk 2 MUST be deleted!
        st.apply_v3_import_enrichments(
            "managed",
            &[
                crate::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "FNT1".into(),
                    domain: trove_types::AssetDomain::Typography as u8,
                    subtype: trove_types::AssetSubtype::FontFile as u8,
                    card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                    traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                    frame_count: 1,
                    domain_meta: Some(AssetDomainMetaRow {
                        asset_id: "FNT1".into(),
                        font_family: Some("Inter".into()),
                        meta_json: Some(json!({"glyphCount": 900}).to_string()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                crate::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "SUB1".into(),
                    domain: trove_types::AssetDomain::TextCode as u8,
                    subtype: trove_types::AssetSubtype::MarkdownNote as u8,
                    card_grammar: trove_types::CardGrammar::TypoText as u8,
                    traits: trove_types::trait_bits::TIMED_SUBTITLE,
                    frame_count: 1,
                    text_segments: vec![
                        TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 0, ts_start_sec: Some(0.0), ts_end_sec: Some(1.0), lang: None, text: "new line 0".into() },
                    ],
                    ..Default::default()
                },
            ],
            &[],
        )
        .unwrap();
        let fnt_dm = st.load_asset_domain_meta("FNT1").unwrap().unwrap();
        let fnt_mj: serde_json::Value = serde_json::from_str(fnt_dm.meta_json.as_deref().unwrap()).unwrap();
        assert_eq!(fnt_mj["fontActivated"], json!(true), "json_patch must preserve fontActivated");
        assert_eq!(fnt_mj["glyphCount"], json!(900));
        let sub_cnt: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM asset_text_content WHERE asset_id = 'SUB1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(sub_cnt, 1, "stale subtitle chunks must be pruned");

        // 2. Compound absorption preserves secondary EXIF/AI/OCR/annotation/people/links/moodboard_nodes,
        //    AND demotion clears compound-derived traits & restores clean subtype!
        st.upsert_assets_batch(
            &[
                mk("RAW1", "shoot/A001.dng", "A001", "dng", "", None, None, None),
                mk(
                    "JPG1",
                    "shoot/A001.jpg",
                    "A001",
                    "jpg",
                    "secondary note",
                    Some(AssetExifRow {
                        asset_id: "JPG1".into(),
                        camera: Some("Leica Q3".into()),
                        lens: Some("28mm".into()),
                        iso: Some(400.0),
                        aperture: Some(2.0),
                        shutter_sec: None,
                        focal_length: Some(28.0),
                        taken_at_ms: None,
                        gps_lat: Some(35.68),
                        gps_lon: Some(139.76),
                        color_space: Some("Display P3".into()),
                        orientation: Some(1),
                        raw_exif_json: None,
                    }),
                    Some(AssetAiMetaRow {
                        asset_id: "JPG1".into(),
                        generator: Some("Flux".into()),
                        prompt: "preserved secondary prompt".into(),
                        negative_prompt: String::new(),
                        model_name: None,
                        model_hash: None,
                        sampler: None,
                        scheduler: None,
                        steps: None,
                        cfg_scale: None,
                        seed: Some("777".into()),
                        loras_json: None,
                        workflow_json: None,
                        raw_params_text: None,
                    }),
                    Some(AssetOcrRow {
                        asset_id: "JPG1".into(),
                        text: "preserved ocr text".into(),
                        empty_stamp: None,
                        lang: Some("en".into()),
                        updated_at_ms: 1000,
                    }),
                ),
            ],
            "seed raw+jpg",
        )
        .unwrap();
        st.conn()
            .execute(
                "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms) VALUES ('JPG1', 'FNT1', 'related', 1000)",
                [],
            )
            .unwrap();
        let shoot_dirs: BTreeSet<String> = ["shoot".to_string()].into_iter().collect();
        let rec_rep = st
            .reconcile_compound_dirs("managed", &shoot_dirs, &HashMap::new())
            .unwrap();
        assert_eq!(rec_rep.bundles_formed, 1);

        // Verify surviving primary RAW1 inherited JPG1's EXIF, AI, OCR, annotation, and link!
        let (deltas, _) = st.load_asset_deltas_by_ids(&["RAW1".to_string()]).unwrap();
        assert_eq!(deltas.len(), 1);
        assert_eq!(deltas[0].asset.annotation, "secondary note");
        assert_eq!(deltas[0].exif.as_ref().unwrap().camera.as_deref(), Some("Leica Q3"));
        assert_eq!(deltas[0].ai_meta.as_ref().unwrap().prompt, "preserved secondary prompt");
        assert_eq!(deltas[0].ocr_text.as_deref(), Some("preserved ocr text"));
        let links = st.load_asset_links("RAW1").unwrap();
        assert!(links.iter().any(|l| l.dst_asset_id == "FNT1"));

        // 3. P6a 3D model + `textures/` child-subdir texture bundling + clean demotion
        st.upsert_assets_batch(
            &[
                mk("M3D1", "scene/chair.obj", "chair", "obj", "", None, None, None),
                mk("TEX1", "scene/textures/wood_albedo.png", "wood_albedo", "png", "", None, None, None),
            ],
            "seed 3d subdir",
        )
        .unwrap();
        st.apply_v3_import_enrichments(
            "managed",
            &[crate::compound_reconcile::V3ProbeEnrichment {
                asset_id: "M3D1".into(),
                domain: trove_types::AssetDomain::Spatial3d as u8,
                subtype: trove_types::AssetSubtype::MeshModel as u8,
                card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                traits: trove_types::trait_bits::SCENE_3D,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "M3D1".into(),
                    meta_json: Some(json!({"referencedRelPaths": ["textures/wood_albedo.png"]}).to_string()),
                    ..Default::default()
                }),
                ..Default::default()
            }],
            &[],
        )
        .unwrap();
        let scene_dirs: BTreeSet<String> = ["scene".to_string()].into_iter().collect();
        let rec_3d = st
            .reconcile_compound_dirs("managed", &scene_dirs, &HashMap::new())
            .unwrap();
        assert_eq!(rec_3d.bundles_formed, 1, "P6a must bundle textures/ child subdir");
        let members_3d = st.load_asset_members("M3D1").unwrap();
        assert_eq!(members_3d.len(), 2);

        // Remove member TEX1 from bundle -> demotion must strip IS_COMPOUND & restore clean MeshModel
        let tx = st.conn_mut().transaction().unwrap();
        tx.execute("DELETE FROM asset_members WHERE parent_asset_id = 'M3D1' AND rel_path = 'scene/textures/wood_albedo.png'", []).unwrap();
        crate::compound_reconcile::refresh_bundle_after_member_loss_in_tx(&tx, "M3D1").unwrap();
        tx.commit().unwrap();
        let demoted = st.load_asset_v3_ext("M3D1").unwrap().unwrap();
        assert_eq!(demoted.representation, trove_types::AssetRepresentation::Atomic as u8);
        assert_eq!(demoted.compound_kind, trove_types::CompoundKind::None as u8);
        assert_eq!(demoted.traits & trove_types::trait_bits::IS_COMPOUND, 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn collector_watch_stats_and_vault_folders_roundtrip_without_undo_churn() {
        use serde_json::json;
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_store_collector_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("Collector.trovelib");
        let mut st = Store::create_managed(&lib_dir, "Collector").unwrap();

        let hist_before = st.history_state().unwrap();
        assert_eq!(hist_before.cursor, 0);

        // 1. watch_stats.record accumulates pc/ws/lv with ZERO undo_log churn!
        let r1 = st
            .workflow_mutate_json(
                "watch_stats.record",
                r#"{"itemId":"VID1","deltaSeconds":12.4,"viewedAtMs":1700000001000,"incrementPlay":true}"#,
            )
            .unwrap();
        assert_eq!(r1.seq, 0);
        assert_eq!(r1.touched_asset_ids, vec!["VID1"]);
        assert_eq!(r1.history.cursor, 0, "watch_stats.record must NOT record an Undo entry");

        let r2 = st
            .workflow_mutate_json(
                "watch_stats.record",
                r#"{"itemId":"VID1","deltaSeconds":8.6,"viewedAtMs":1700000009000,"incrementPlay":false}"#,
            )
            .unwrap();
        assert_eq!(r2.history.cursor, 0);

        let ws_get = st.workflow_get_json("watch_stats").unwrap();
        assert_eq!(ws_get["ok"], json!(true));
        assert_eq!(ws_get["stats"]["VID1"]["pc"], json!(1));
        assert_eq!(ws_get["stats"]["VID1"]["ws"], json!(21));
        assert_eq!(ws_get["stats"]["VID1"]["lv"], json!(1700000009000i64));

        let loaded = st.load_all_watch_stats().unwrap();
        assert_eq!(
            loaded.get("VID1"),
            Some(&WatchStat {
                pc: 1,
                lv: 1700000009000,
                ws: 21,
            })
        );

        // 2. watch_stats.reset removes item cleanly without Undo churn
        let r_rst = st
            .workflow_mutate_json("watch_stats.reset", r#"{"itemId":"VID1"}"#)
            .unwrap();
        assert_eq!(r_rst.history.cursor, 0);
        assert!(st.load_watch_stat_for_asset("VID1").unwrap().is_none());
        let ws_after = st.workflow_get_json("watch_stats").unwrap();
        assert_eq!(ws_after["ok"], json!(true));
        assert!(ws_after["stats"].as_object().unwrap().is_empty());

        // 3. vault_folders.set persists sorted deduplicated array & workflow_get("vault_folders")
        let vf_rep = st
            .workflow_mutate_json(
                "vault_folders.set",
                r#"{"folderIds":["F_B","F_A","F_B","  ","F_C"]}"#,
            )
            .unwrap();
        assert_eq!(vf_rep.history.cursor, 0);
        assert_eq!(vf_rep.touched_folder_ids, vec!["F_A", "F_B", "F_C"]);
        let vf_get = st.workflow_get_json("vault_folders").unwrap();
        assert_eq!(vf_get, json!({"ok": true, "folderIds": ["F_A", "F_B", "F_C"]}));
        assert_eq!(st.load_vault_folders().unwrap(), vec!["F_A", "F_B", "F_C"]);

        // Clearing vault_folders.set works cleanly
        st.workflow_mutate_json("vault_folders.set", r#"{"folderIds":[]}"#)
            .unwrap();
        assert_eq!(
            st.workflow_get_json("vault_folders").unwrap(),
            json!({"ok": true, "folderIds": []})
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p1_4_xmp_preserves_label_and_enforces_zero_pollution_guard() {
        let base = tmp_dir("p1_4_xmp");

        // 1. merge_or_build_xmp_xml with label: None preserves existing xmp:Label untouched
        let existing_attr = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="2" xmp:Label="Purple"/>
 </rdf:RDF>
</x:xmpmeta>"#;
        let merged = xmp::merge_or_build_xmp_xml(
            Some(existing_attr),
            &xmp::XmpSidecarData {
                rating: Some(5),
                label: None,
                ..Default::default()
            },
        );
        assert!(merged.contains("xmp:Rating=\"5\""));
        assert!(merged.contains("xmp:Label=\"Purple\""), "existing xmp:Label attr must not be wiped: {merged}");

        // 2. Managed .trovelib refuses sync_xmp_batch("export") and ("both") (zero-pollution guard)
        let m_dir = base.join("Managed.trovelib");
        let mut m_store = Store::create_managed(&m_dir, "Managed").unwrap();
        assert!(m_store.sync_xmp_batch("export", None).is_err());
        assert!(m_store.sync_xmp_batch("both", None).is_err());
        drop(m_store);

        // 3. In-Place xmp_mode=Off/Read refuses export; ReadWrite exports AND preserves xmpLabel from extra_json
        let root = base.join("PhotoRoot");
        let state = base.join("state");
        fs::create_dir_all(&root).unwrap();
        let img = root.join("IMG_001.jpg");
        fs::write(&img, b"\xFF\xD8\xFF\xD9").unwrap();
        let sidecar = root.join("IMG_001.xmp");
        fs::write(&sidecar, existing_attr).unwrap();

        let mut ip_off = Store::open_inplace_in_state_dir(
            &root,
            &state,
            &InPlaceOpenOptions {
                xmp_mode: Some("off".into()),
                ..Default::default()
            },
        )
        .unwrap();
        ip_off.reconcile_paths(&[], true).unwrap();
        assert!(ip_off.sync_xmp_batch("export", None).is_err(), "xmp_mode=off must refuse export");
        drop(ip_off);

        let mut ip_rw = Store::open_inplace_in_state_dir(
            &root,
            &state,
            &InPlaceOpenOptions {
                xmp_mode: Some("readwrite".into()),
                ..Default::default()
            },
        )
        .unwrap();
        let proj = ip_rw.load_projection().unwrap();
        let aid = proj.assets[0].id.clone();
        ip_rw.sync_xmp_batch("import", Some(&[aid.clone()])).unwrap();
        // Edit star -> triggers export_xmp_sidecars_inner -> MUST preserve xmp:Label="Purple"!
        ip_rw
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: aid.clone(),
                    star: Some(4),
                    ..Default::default()
                }],
                "star 4",
            )
            .unwrap();
        let after_xml = fs::read_to_string(&sidecar).unwrap();
        assert!(after_xml.contains("xmp:Rating=\"4\""));
        assert!(
            after_xml.contains("xmp:Label=\"Purple\""),
            "Lightroom color label must survive Trove star edit: {after_xml}"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p1_5_conflict_resolve_hot_backup_restricts_preferred_and_merges_folder_parent_and_vault_password() {
        let base = tmp_dir("p1_5_conflict");
        let lib_dir = base.join("ConflictLib.trovelib");
        let mut store = Store::create_managed(&lib_dir, "ConflictLib").unwrap();
        let now = now_ms();

        // Create parent folder F_P and child folder F_C
        let mk_folder = |id: &str, name: &str| FolderCreate {
            id: id.into(),
            parent_id: None,
            name: name.into(),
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
        };
        store
            .create_folders_batch(&[mk_folder("F_P", "Parent"), mk_folder("F_C", "Child")], "create folders")
            .unwrap();
        store.checkpoint(true).unwrap();

        // Snapshot into a cloud conflict copy & modify F_C in the conflict copy:
        // reparent under F_P + set Private Vault password_hash & password_tips with newer updated_at_ms!
        let conflict_db = lib_dir.join("catalog (sync-conflict-2026).sqlite");
        store.snapshot_to(&conflict_db).unwrap();
        {
            let cconn = Connection::open(&conflict_db).unwrap();
            cconn
                .execute(
                    "UPDATE folders SET parent_id = 'F_P', password_hash = 'sha256:vault_secret',
                        password_tips = 'my vault hint', updated_at_ms = ?1
                     WHERE id = 'F_C'",
                    params![now + 50_000],
                )
                .unwrap();
        }

        // Write a WAL-only row into primary DB (without checkpointing!) to verify VACUUM INTO hot backup
        store
            .conn()
            .execute(
                "INSERT INTO library_meta (key, value) VALUES ('wal_only_marker', 'present_in_wal')",
                [],
            )
            .unwrap();

        // 1. Arbitrary external DB passed as preferred_conflict_file MUST be rejected!
        let evil_db = base.join("arbitrary_outside.sqlite");
        let evil_store = Store::create_managed(&base.join("Evil.trovelib"), "Evil").unwrap();
        evil_store.snapshot_to(&evil_db).unwrap();
        drop(evil_store);

        let arch_dir = base.join("archive");
        let err = Store::resolve_sync_conflicts_ex(
            &[&lib_dir],
            &lib_dir.join("catalog.sqlite"),
            "keep_conflict",
            Some(&evil_db.to_string_lossy()),
            &[],
            Some(&arch_dir),
        )
        .expect_err("arbitrary outside path in preferred_conflict_file MUST be rejected");
        assert!(err.to_string().contains("no matching discovered"));

        // Verify hot backup created via VACUUM INTO captured the WAL-only marker!
        let mut found_wal_marker = false;
        for entry in fs::read_dir(&arch_dir).unwrap().flatten() {
            let bp = entry.path().join("catalog.primary.backup.sqlite");
            if bp.is_file() {
                let bc = Connection::open_with_flags(&bp, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
                let val: Option<String> = bc
                    .query_row(
                        "SELECT value FROM library_meta WHERE key = 'wal_only_marker'",
                        [],
                        |r| r.get(0),
                    )
                    .optional()
                    .unwrap();
                if val.as_deref() == Some("present_in_wal") {
                    found_wal_marker = true;
                }
            }
        }
        assert!(found_wal_marker, "primary backup must capture uncheckpointed WAL frames via VACUUM INTO");
        drop(store);

        // 2. merge_latest MUST merge folder parent_id, password_hash, and password_tips!
        let rep = Store::resolve_sync_conflicts_ex(
            &[&lib_dir],
            &lib_dir.join("catalog.sqlite"),
            "merge_latest",
            None,
            &[],
            Some(&arch_dir),
        )
        .unwrap();
        assert!(rep.remaining_conflicts.is_empty());

        let reopened = Store::open_managed(&lib_dir).unwrap();
        let (pid, phash, ptips): (Option<String>, Option<String>, Option<String>) = reopened
            .conn()
            .query_row(
                "SELECT parent_id, password_hash, password_tips FROM folders WHERE id = 'F_C'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(pid.as_deref(), Some("F_P"));
        assert_eq!(phash.as_deref(), Some("sha256:vault_secret"));
        assert_eq!(ptips.as_deref(), Some("my vault hint"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p2_4_p2_5_and_14_offline_query_only_snapshot_identity_health_check_and_indexes() {
        let base = tmp_dir("p2_4_5_14");
        let now = now_ms();

        // 1. Offline In-Place store MUST have PRAGMA query_only = ON and refuse mutations
        let ip_root = base.join("OfflineRoot");
        let state = base.join("state");
        fs::create_dir_all(&ip_root).unwrap();
        fs::write(ip_root.join("one.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();
        let mut ip = Store::open_inplace_in_state_dir(&ip_root, &state, &InPlaceOpenOptions::default()).unwrap();
        ip.reconcile_paths(&[], true).unwrap();
        let aid = ip.load_projection().unwrap().assets[0].id.clone();
        drop(ip);
        fs::remove_dir_all(&ip_root).unwrap();

        let mut off = Store::open_inplace_in_state_dir(&ip_root, &state, &InPlaceOpenOptions::default()).unwrap();
        assert!(off.is_offline());
        let qonly: i64 = off.conn().query_row("PRAGMA query_only", [], |r| r.get(0)).unwrap();
        assert_eq!(qonly, 1, "offline store must enforce PRAGMA query_only = ON");
        let mut_err = off
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: aid,
                    star: Some(5),
                    ..Default::default()
                }],
                "offline edit",
            )
            .expect_err("offline store must refuse write mutations");
        assert!(mut_err.to_string().contains("offline"));
        drop(off);

        // 2. restore_from_snapshot validates library_id & mode, and reloads name/sync_safe_mode
        let lib_a = base.join("LibA.trovelib");
        let lib_b = base.join("LibB.trovelib");
        let mut sa = Store::create_managed(&lib_a, "Alpha").unwrap();
        let sb = Store::create_managed(&lib_b, "Beta").unwrap();
        let snap_b = base.join("snap_b.sqlite");
        sb.snapshot_to(&snap_b).unwrap();
        let err = sa
            .restore_from_snapshot(&snap_b, Some(&base.join("bkp")))
            .expect_err("snapshot from different library_id must be rejected");
        assert!(err.to_string().contains("library_id mismatch"));

        // Take valid snapshot of LibA with name "Alpha", then mutate name + sync_safe_mode, then restore
        let snap_a = base.join("snap_a.sqlite");
        sa.snapshot_to(&snap_a).unwrap();
        sa.conn()
            .execute("UPDATE library_meta SET value = 'RenamedAlpha' WHERE key = 'name'", [])
            .unwrap();
        sa.name = "RenamedAlpha".into();
        sa.set_sync_safe_mode(true).unwrap();
        assert!(sa.is_sync_safe_mode());
        sa.restore_from_snapshot(&snap_a, Some(&base.join("bkp"))).unwrap();
        assert_eq!(sa.name(), "Alpha", "restore_from_snapshot must reload cached name");
        assert!(!sa.is_sync_safe_mode(), "restore_from_snapshot must reload cached sync_safe_mode");

        // 3. health_check must NOT flag compound asset_members companions as orphans, AND
        //    set_compound_primary + promote_primary_if_needed_in_tx must copy fs_dev/fs_ino/hashes!
        let p1 = lib_a.join("media/0a/p.jpg");
        let p2 = lib_a.join("media/0a/p.cr3");
        fs::create_dir_all(p1.parent().unwrap()).unwrap();
        fs::write(&p1, b"JPG").unwrap();
        fs::write(&p2, b"CR3").unwrap();
        let make_a = |id: &str, rel: &str, ext: &str, ino: i64, sha: u8| AssetUpsert {
            asset: AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: rel.into(),
                fs_dev: Some(77),
                fs_ino: Some(ino),
                content_prefix_sha1: Some(vec![sha; 4]),
                content_sha256: Some(vec![sha; 8]),
                name: id.into(),
                ext: ext.into(),
                mime: None,
                width: Some(100.0),
                height: Some(100.0),
                size_bytes: 3,
                duration_sec: None,
                btime_ms: now,
                mtime_ms: now,
                file_mtime_ns: 55,
                star: 0,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: String::new(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        sa.upsert_assets_batch(
            &[
                make_a("CP1", "0a/p.jpg", "jpg", 1001, 0x11),
                make_a("CP2", "0a/p.cr3", "cr3", 2002, 0x22),
            ],
            "seed cp",
        )
        .unwrap();
        sa.group_compound_assets("CP1", &["CP2".into()], trove_types::CompoundKind::RawJpgPair, None, "group")
            .unwrap();

        let hc = sa.health_check().unwrap();
        assert_eq!(hc.orphan_media_count, 0, "compound companion must not be flagged as orphan: {:?}", hc.orphan_media_sample);

        // set_compound_primary copies fs_dev/fs_ino/hashes to assets
        sa.set_compound_primary("CP1", "0a/p.cr3", "promote cr3").unwrap();
        let promoted = sa.load_asset_aggregate_by_id("CP1").unwrap().unwrap();
        assert_eq!(promoted.asset.fs_dev, Some(77));
        assert_eq!(promoted.asset.fs_ino, Some(2002));
        assert_eq!(promoted.asset.content_prefix_sha1, Some(vec![0x22; 4]));
        assert_eq!(promoted.asset.content_sha256, Some(vec![0x22; 8]));

        // promote_primary_if_needed_in_tx also copies fs_dev/fs_ino/hashes when primary goes missing
        {
            let tx = sa.conn_mut().transaction().unwrap();
            tx.execute(
                "UPDATE asset_members SET is_missing = 1 WHERE parent_asset_id = 'CP1' AND rel_path = '0a/p.cr3'",
                [],
            )
            .unwrap();
            let changed = compound_reconcile::promote_primary_if_needed_in_tx(&tx, "CP1").unwrap();
            assert!(changed);
            tx.commit().unwrap();
        }
        let demoted = sa.load_asset_aggregate_by_id("CP1").unwrap().unwrap();
        assert_eq!(demoted.asset.rel_path, "0a/p.jpg");
        assert_eq!(demoted.asset.fs_ino, Some(1001));
        assert_eq!(demoted.asset.content_sha256, Some(vec![0x11; 8]));

        // 4. #14 SQLite indexes: verify new indexes exist, redundant idx_atc_asset is dropped,
        //    and reopening an older v3 DB self-heals indexes idempotently!
        sa.conn()
            .execute_batch(
                "DROP INDEX IF EXISTS idx_assets_root_del;
                 DROP INDEX IF EXISTS idx_adm_font_fam_lower;
                 CREATE INDEX IF NOT EXISTS idx_atc_asset ON asset_text_content(asset_id);",
            )
            .unwrap();
        drop(sa);
        let sa2 = Store::open_managed(&lib_a).unwrap();
        let idxs: Vec<String> = {
            let mut stmt = sa2
                .conn()
                .prepare("SELECT name FROM sqlite_master WHERE type = 'index'")
                .unwrap();
            stmt.query_map([], |r| r.get::<_, String>(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap()
        };
        assert!(idxs.iter().any(|n| n == "idx_assets_root_del"));
        assert!(idxs.iter().any(|n| n == "idx_adm_font_fam_lower"));
        assert!(!idxs.iter().any(|n| n == "idx_atc_asset"), "redundant idx_atc_asset must be dropped");

        // 5. Boxed UndoOp variants remain 100% serde backward compatible with unboxed JSON
        let legacy_json = r#"{"kind":"upsert_asset_payload","payload":{"assetId":"V1","payloadKind":"markdown_note","schemaVersion":1,"mime":"text/markdown","bodyText":"hi","bodyJson":null,"previewText":"hi","contentSha256":null,"updatedAtMs":123}}"#;
        let parsed: UndoOp = serde_json::from_str(legacy_json).unwrap();
        let reserialized = serde_json::to_string(&parsed).unwrap();
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&reserialized).unwrap(),
            serde_json::from_str::<serde_json::Value>(legacy_json).unwrap()
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v095_p0_inplace_conflict_scan_and_resolve_never_touch_user_root() {
        let base = tmp_dir("v095_inplace_conflict_boundary");
        let ip_root = base.join("UserWorkFolder");
        let state = base.join("state");
        fs::create_dir_all(&ip_root).unwrap();
        fs::write(ip_root.join("photo.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();

        let opts = InPlaceOpenOptions::default();
        let mut st = Store::open_inplace_in_state_dir(&ip_root, &state, &opts).unwrap();
        st.reconcile_paths(&[], true).unwrap();
        let db_path = st.db_path().to_path_buf();
        let db_dir = db_path.parent().unwrap().to_path_buf();
        drop(st);

        // Place Dropbox/Syncthing conflict-named user files directly inside `ip_root`
        let user_conflict_a = ip_root.join("draft (Alice's conflicted copy 2026-12-06).psd");
        let user_conflict_b = ip_root.join("notes.sync-conflict-20261206-120000.txt");
        fs::write(&user_conflict_a, b"PSD_USER_CONTENT").unwrap();
        fs::write(&user_conflict_b, b"TXT_USER_CONTENT").unwrap();

        // 1. Opening & probing In-Place MUST remain writable with zero false-positive conflicts
        let probed = probe_library(&ip_root, Some(&state));
        assert_eq!(probed.library_kind, LibraryKind::InPlace);
        assert!(!probed.has_sync_conflict);
        assert!(probed.conflict_files.is_empty());
        assert!(probed.writable);

        let mut reopened = Store::open_inplace_in_state_dir(&ip_root, &state, &opts).unwrap();
        assert!(!reopened.has_sync_conflict());
        assert!(reopened.is_writable());
        assert!(reopened.sync_conflict_files().is_empty());

        // Suspend/resume also stays clean
        reopened.suspend().unwrap();
        let res = reopened.resume().unwrap();
        assert!(!res.has_sync_conflict);
        assert!(reopened.is_writable());
        drop(reopened);

        // 2. Even if `resolve_sync_conflicts_ex` / `inspect_sync_conflicts_ex` is called directly
        //    with `ip_root` passed in `scan_dirs` alongside `db_dir`, it MUST ONLY touch `db_dir`
        //    and NEVER move or delete user files in `ip_root`!
        let cat_conflict = db_dir.join("catalog 2.sqlite");
        fs::copy(&db_path, &cat_conflict).unwrap();

        let insp = Store::inspect_sync_conflicts_ex(
            &[ip_root.as_path(), db_dir.as_path()],
            &db_path,
            &[],
        )
        .unwrap();
        assert!(insp.has_conflict);
        assert_eq!(insp.conflict_files, vec!["catalog 2.sqlite"]);

        let arch = base.join("arch");
        let rep = Store::resolve_sync_conflicts_ex(
            &[ip_root.as_path(), db_dir.as_path()],
            &db_path,
            "keep_primary",
            None,
            &[],
            Some(&arch),
        )
        .unwrap();
        assert!(rep.remaining_conflicts.is_empty());
        assert!(!cat_conflict.exists(), "catalog dir conflict copy must be archived");
        assert_eq!(
            fs::read(&user_conflict_a).unwrap(),
            b"PSD_USER_CONTENT",
            "In-Place user file MUST NOT be moved or deleted"
        );
        assert_eq!(
            fs::read(&user_conflict_b).unwrap(),
            b"TXT_USER_CONTENT",
            "In-Place user file MUST NOT be moved or deleted"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v095_p0_compound_reconcile_preserves_stack_lead_and_v2_v3_child_tables() {
        let base = tmp_dir("v095_compound_cascade_fix");
        let lib_dir = base.join("CompoundStack.trovelib");
        let mut st = Store::create_managed(&lib_dir, "CompoundStack").unwrap();
        let now = now_ms();

        let make_asset = |id: &str, rel: &str, name: &str, ext: &str| AssetUpsert {
            asset: AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: rel.into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: name.into(),
                ext: ext.into(),
                mime: None,
                width: Some(4000.0),
                height: Some(3000.0),
                size_bytes: 1024,
                duration_sec: None,
                btime_ms: now,
                mtime_ms: now,
                file_mtime_ns: now * 1_000_000,
                star: 0,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: String::new(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };

        // Case A: Secondary `JPG1` is `stacks.lead_asset_id` of `ST_LEAD` (JPG1 + OTHER1) and holds
        //         all v2/v3 child rows; `RAW1` is primary and NOT in any stack.
        // Case B: Secondary `JPG2` is `stacks.lead_asset_id` of `ST_CONFLICT` (JPG2 + OTHER2),
        //         while `RAW2` already belongs to a DIFFERENT stack `ST_RAW2` (RAW2 + OTHER3).
        st.upsert_assets_batch(
            &[
                make_asset("RAW1", "shoot/IMG_0001.cr3", "IMG_0001", "cr3"),
                make_asset("JPG1", "shoot/IMG_0001.jpg", "IMG_0001", "jpg"),
                make_asset("OTHER1", "shoot/OTHER_1.jpg", "OTHER_1", "jpg"),
                make_asset("RAW2", "shoot/IMG_0002.cr3", "IMG_0002", "cr3"),
                make_asset("JPG2", "shoot/IMG_0002.jpg", "IMG_0002", "jpg"),
                make_asset("OTHER2", "shoot/OTHER_2.jpg", "OTHER_2", "jpg"),
                make_asset("OTHER3", "shoot/OTHER_3.jpg", "OTHER_3", "jpg"),
            ],
            "seed compound cascade test",
        )
        .unwrap();

        {
            let c = st.conn();
            // Stack where secondary JPG1 is the lead_asset_id!
            c.execute(
                "INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES ('ST_LEAD', 'LeadStack', 'JPG1', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO stack_members (stack_id, asset_id, position) VALUES ('ST_LEAD', 'JPG1', 0), ('ST_LEAD', 'OTHER1', 1)",
                [],
            )
            .unwrap();

            // Two distinct stacks for Case B
            c.execute(
                "INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES ('ST_RAW2', 'Raw2Stack', 'RAW2', ?1), ('ST_CONFLICT', 'Jpg2Stack', 'JPG2', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO stack_members (stack_id, asset_id, position)
                 VALUES ('ST_RAW2', 'RAW2', 0), ('ST_RAW2', 'OTHER3', 1),
                        ('ST_CONFLICT', 'JPG2', 0), ('ST_CONFLICT', 'OTHER2', 1)",
                [],
            )
            .unwrap();

            // Populate all 5 v2/v3 child tables on secondary `JPG1`
            c.execute(
                "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                 VALUES ('JPG1', 0.91, 0, 0.12, 0, 0.88, ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
                 VALUES ('JPG1', 'golden coastline', 'editorial', 'backlit', 'serene', '[\"coast\"]', 'vlm-1', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
                 VALUES ('JPG1', ?1, 48000, 320, 120.0, ?2)",
                params![vec![10u8, 20, 30, 40], now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
                 VALUES ('JPG1', 0, 0.5, 'kf0.jpg', NULL), ('JPG1', 1, 1.5, 'kf1.jpg', NULL)",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms)
                 VALUES ('JPG1', 'transcript', 0, 0.0, 2.0, 'en', 'live photo speech', ?1)",
                params![now],
            )
            .unwrap();
        }

        let mut dirs = std::collections::BTreeSet::new();
        dirs.insert("shoot".to_string());
        let rep = st
            .reconcile_compound_dirs("managed", &dirs, &HashMap::new())
            .unwrap();
        assert_eq!(rep.bundles_formed, 2);
        assert_eq!(rep.members_absorbed, 2);

        // Verify Case A: ST_LEAD survived CASCADE and migrated lead_asset_id -> RAW1!
        let lead_a: String = st
            .conn()
            .query_row("SELECT lead_asset_id FROM stacks WHERE id = 'ST_LEAD'", [], |r| r.get(0))
            .expect("ST_LEAD must NOT be cascade-deleted when secondary lead is absorbed");
        assert_eq!(lead_a, "RAW1");
        let members_a: Vec<String> = {
            let mut stmt = st
                .conn()
                .prepare("SELECT asset_id FROM stack_members WHERE stack_id = 'ST_LEAD' ORDER BY asset_id")
                .unwrap();
            stmt.query_map([], |r| r.get(0))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap()
        };
        assert_eq!(members_a, vec!["OTHER1", "RAW1"]);

        // Verify Case B: BOTH stacks survived without UNIQUE(asset_id) violation; ST_CONFLICT promoted OTHER2!
        let lead_b: String = st
            .conn()
            .query_row("SELECT lead_asset_id FROM stacks WHERE id = 'ST_CONFLICT'", [], |r| r.get(0))
            .expect("ST_CONFLICT must survive when primary is already in another stack");
        assert_eq!(lead_b, "OTHER2");
        let lead_r2: String = st
            .conn()
            .query_row("SELECT lead_asset_id FROM stacks WHERE id = 'ST_RAW2'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(lead_r2, "RAW2");

        // Verify all 5 v2/v3 child tables were preserved onto primary `RAW1`!
        let agg = st.load_asset_aggregate_by_id("RAW1").unwrap().unwrap();
        assert!((agg.quality.as_ref().unwrap().aesthetic_score.unwrap() - 0.91).abs() < 1e-6);
        assert_eq!(agg.ai_enrichment.as_ref().unwrap().caption, "golden coastline");
        assert_eq!(agg.ai_enrichment.as_ref().unwrap().mood, "serene");
        let wf_peaks: Vec<u8> = st
            .conn()
            .query_row("SELECT peaks FROM audio_waveforms WHERE asset_id = 'RAW1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(wf_peaks, vec![10u8, 20, 30, 40]);
        let kf_count: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM video_keyframes WHERE asset_id = 'RAW1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(kf_count, 2);
        assert_eq!(agg.text_chunks.len(), 1);
        assert_eq!(agg.text_chunks[0].text, "live photo speech");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v095_p1_all_cloud_providers_auto_enable_sync_safe_delete_mode() {
        let base = tmp_dir("v095_all_cloud_sync_safe");

        let provider_cases: &[(&[&str], &str)] = &[
            (&["Library", "Mobile Documents", "com~apple~CloudDocs"], "icloud"),
            (&["Dropbox"], "dropbox"),
            (&["OneDrive - Studio"], "onedrive"),
            (&["Google Drive"], "google_drive"),
            (&["Box Sync"], "box"),
            (&["pCloud Drive"], "pcloud"),
            (&["MEGAsync"], "mega"),
            (&["Nextcloud"], "nextcloud"),
            (&["坚果云"], "nutstore"),
            (&["Library", "CloudStorage", "Box-Box"], "box"),
            (&["Library", "CloudStorage", "MEGA"], "mega"),
            (&["Library", "CloudStorage", "Nextcloud-Work"], "nextcloud"),
        ];

        for (idx, (segs, expected_provider)) in provider_cases.iter().enumerate() {
            let mut dir = base.join(format!("p_{idx}"));
            for s in *segs {
                dir = dir.join(s);
            }
            fs::create_dir_all(&dir).unwrap();
            assert_eq!(
                cloud_provider_for_path(&dir),
                Some(*expected_provider),
                "provider detection mismatch for {}",
                dir.display()
            );
            assert!(is_cloud_synced_path(&dir));

            let lib_path = dir.join("CloudLib.trovelib");
            let st = Store::create_managed(&lib_path, "CloudLib").unwrap();
            assert!(
                st.is_sync_safe_mode(),
                "Sync-Safe must auto-enable for provider `{expected_provider}`"
            );
            let jm: String = st
                .conn()
                .query_row("PRAGMA journal_mode", [], |r| r.get(0))
                .unwrap();
            assert_eq!(jm.to_ascii_lowercase(), "delete");
            assert!(!lib_path.join("catalog.sqlite-wal").exists());
            drop(st);
        }

        // Syncthing (`.stfolder` ancestor) must also auto-enable Sync-Safe (`DELETE`) so WAL never conflicts with `.stignore`
        let st_dir = base.join("SyncthingShare");
        fs::create_dir_all(st_dir.join(".stfolder")).unwrap();
        assert_eq!(cloud_provider_for_path(&st_dir), Some("syncthing"));
        let st_lib = st_dir.join("Synced.trovelib");
        let st_store = Store::create_managed(&st_lib, "Synced").unwrap();
        assert!(st_store.is_sync_safe_mode());
        let st_jm: String = st_store
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(st_jm.to_ascii_lowercase(), "delete");
        assert!(!st_lib.join("catalog.sqlite-wal").exists());
        drop(st_store);

        // Moving an existing local WAL `.trovelib` into a Dropbox folder auto-upgrades to Sync-Safe on open!
        let local_lib = base.join("LocalFirst.trovelib");
        let local_st = Store::create_managed(&local_lib, "LocalFirst").unwrap();
        assert!(!local_st.is_sync_safe_mode());
        drop(local_st);
        let moved_into_dropbox = base.join("Dropbox").join("MovedFromLocal.trovelib");
        fs::create_dir_all(moved_into_dropbox.parent().unwrap()).unwrap();
        fs::rename(&local_lib, &moved_into_dropbox).unwrap();
        let opened_moved = Store::open_managed(&moved_into_dropbox).unwrap();
        assert!(opened_moved.is_sync_safe_mode());
        let moved_jm: String = opened_moved
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(moved_jm.to_ascii_lowercase(), "delete");
        drop(opened_moved);

        // Explicit opt-out (`Some(false)`) persists across reopen even inside Dropbox
        let optout_lib = base.join("Dropbox").join("ExplicitWal.trovelib");
        let optout_st = Store::create_managed_with_options(&optout_lib, "ExplicitWal", Some(false)).unwrap();
        assert!(!optout_st.is_sync_safe_mode());
        drop(optout_st);
        let optout_reopen = Store::open_managed(&optout_lib).unwrap();
        assert!(!optout_reopen.is_sync_safe_mode());

        let _ = fs::remove_dir_all(&base);
    }
}
