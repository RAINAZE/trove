//! `trove-migrate` — Standalone Eagle `.library` → Trove Native `.trovelib` v1 converter.
//!
//! Guarantees:
//! - Source `.library` is strictly read-only (0 bytes modified).
//! - All outputs stage into `<dst>.migrating/`, disable `wal_autocheckpoint` during bulk ACID
//!   writes, execute a single `PRAGMA wal_checkpoint(TRUNCATE)` before commit, verify source vs
//!   target counts (items, folders, tags, smart folders, tag groups, saved filters), and then
//!   atomically `rename` to `<dst>.trovelib`.
//! - Cancellation or any error cleans up `<dst>.migrating/` completely with zero residue.

pub mod bagit;
pub mod cli;
pub mod clone_fs;
pub mod convert;
pub mod eaglepack;
pub mod mount;
pub mod state_migrate;
pub mod trovepack;
pub(crate) mod zip_io;

use rayon::prelude::*;
use rusqlite::{params, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs::{self, File};
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Instant, UNIX_EPOCH};
use trove_core::asset::image_dims_stdlib;
use trove_core::meta_probe::{probe_bytes, probe_file, AiMeta, ExifMeta, MediaMetaProbe};
use trove_core::platform::{path_is_inside, same_path, state_dir_default};
use trove_core::record::{resolve_child, valid_id};
use trove_store::{now_ms, Store};
use trove_types::{norm_ext, value_to_rgb};

pub use bagit::{
    export_library_to_bagit, verify_bagit_package, BagItExportOptions, BagItExportReport,
    BagItVerifyReport,
};
pub use cli::{cli_run, run_cli, run_cli_with_stdin, CliOutput};
pub use clone_fs::{managed_media_rel_path, CopyOutcome, CopyTreeStats, FileCopyMode};
pub use mount::{
    mount_library_projection, MountError, MountManifest, MountMode, MountOptions, MountReport,
    MountedEntry, MOUNT_MANIFEST_FILENAME,
};
pub use convert::{
    export_library_to_directory, export_trovelib_to_directory, export_trovelib_to_eagle,
    migrate_inplace_to_trovelib, DirExportOptions, DirExportReport, EagleExportOptions,
    EagleExportReport,
};
pub use eaglepack::{
    import_eaglepack_to_trovelib, inspect_eaglepack, is_eaglepack_file, EaglePackReport,
};
pub use state_migrate::{legacy_fnv64_library_key, StateMigrationReport};
pub use trovepack::{
    inspect_trovepack, is_trovepack_file, pack_trovelib_to_trovepack,
    unpack_trovepack_to_trovelib, PackEntryManifest, TrovePackManifest, TrovePackOptions,
    TrovePackReport, TroveUnpackOptions, TroveUnpackReport,
};

const ITEM_CHUNK_SIZE: usize = 256;
const HEADER_PROBE_BYTES: usize = 65_536;
const CHECKPOINT_FILENAME: &str = ".migration_checkpoint.json";

#[derive(Debug)]
pub enum MigrationError {
    Io(std::io::Error),
    Sql(rusqlite::Error),
    Json(serde_json::Error),
    Store(trove_store::StoreError),
    InvalidSource(String),
    InvalidDestination(String),
    VerificationFailed(String),
    Cancelled,
    Other(String),
}

impl fmt::Display for MigrationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "io error: {e}"),
            Self::Sql(e) => write!(f, "sqlite error: {e}"),
            Self::Json(e) => write!(f, "json error: {e}"),
            Self::Store(e) => write!(f, "store error: {e}"),
            Self::InvalidSource(m) => write!(f, "invalid source library: {m}"),
            Self::InvalidDestination(m) => write!(f, "invalid destination path: {m}"),
            Self::VerificationFailed(m) => write!(f, "migration verification failed: {m}"),
            Self::Cancelled => write!(f, "migration cancelled"),
            Self::Other(m) => write!(f, "{m}"),
        }
    }
}

impl std::error::Error for MigrationError {}

impl From<std::io::Error> for MigrationError {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

impl From<rusqlite::Error> for MigrationError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sql(e)
    }
}

impl From<serde_json::Error> for MigrationError {
    fn from(e: serde_json::Error) -> Self {
        Self::Json(e)
    }
}

impl From<trove_store::StoreError> for MigrationError {
    fn from(e: trove_store::StoreError) -> Self {
        Self::Store(e)
    }
}

pub type MigrateResult<T> = Result<T, MigrationError>;

fn default_true() -> bool {
    true
}

/// Options controlling Eagle `.library` / In-Place → `.trovelib` migration.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationOptions {
    #[serde(default, alias = "file_mode", alias = "mode")]
    pub file_mode: FileCopyMode,
    #[serde(
        default = "default_true",
        alias = "migrateAICache",
        alias = "migrate_ai_cache"
    )]
    pub migrate_ai_cache: bool,
    #[serde(default, alias = "verifySHA256", alias = "verify_sha256")]
    pub verify_sha256: bool,
    #[serde(default, alias = "dry_run")]
    pub dry_run: bool,
    /// Resume an interrupted migration from an existing `<dst>.migrating/.migration_checkpoint.json`.
    #[serde(default)]
    pub resume: bool,
    /// When `true` and cancelled mid-flight, keep `<dst>.migrating/` + checkpoint for later `--resume`.
    #[serde(default, alias = "keep_checkpoint_on_cancel")]
    pub keep_checkpoint_on_cancel: bool,
    /// Optional explicit Sync-Safe Mode override (`None` = auto-enable when destination is under iCloud Drive).
    #[serde(default, alias = "sync_safe_mode", alias = "syncSafeMode")]
    pub sync_safe_mode: Option<bool>,
}

impl Default for MigrationOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::CloneFile,
            migrate_ai_cache: true,
            verify_sha256: false,
            dry_run: false,
            resume: false,
            keep_checkpoint_on_cancel: false,
            sync_safe_mode: None,
        }
    }
}

/// Persistent chunk checkpoint stored inside `<dst>.migrating/.migration_checkpoint.json`
/// so large migrations can resume without re-copying already placed media files.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationCheckpoint {
    pub version: u32,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub completed_ids: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MigrationStatus {
    Running,
    Done,
    Cancelled,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MigrationPhase {
    Preparing,
    Scanning,
    CloningMedia,
    ProbingMetadata,
    WritingCatalog,
    MigratingState,
    Verifying,
    Committing,
    Completed,
    Cancelled,
    Failed,
}

/// Source vs target count parity verification summary.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationCounts {
    pub source_items: usize,
    pub target_items: usize,
    pub source_folders: usize,
    pub target_folders: usize,
    pub source_tags: usize,
    pub target_tags: usize,
    pub source_smart_folders: usize,
    pub target_smart_folders: usize,
    pub source_tag_groups: usize,
    pub target_tag_groups: usize,
    pub source_saved_filters: usize,
    pub target_saved_filters: usize,
    pub verified_ok: bool,
}

/// Final migration outcome report returned by `migrate_eagle_to_trovelib` and embedded
/// into `MigrationProgress.report` upon completion.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub library_name: String,
    pub file_mode: FileCopyMode,
    pub total_items: usize,
    pub migrated_items: usize,
    pub deleted_items: usize,
    pub skipped_items: usize,
    pub corrupt_items: Vec<String>,
    pub cloned_files: usize,
    pub hardlinked_files: usize,
    pub copied_files: usize,
    #[serde(default)]
    pub resumed_items: usize,
    pub thumb_files_migrated: usize,
    pub missing_files: usize,
    pub exif_probed: usize,
    pub ai_meta_probed: usize,
    pub sha256_verified: usize,
    pub total_bytes: u64,
    pub folders_migrated: usize,
    pub tags_migrated: usize,
    pub tag_groups_migrated: usize,
    pub smart_folders_migrated: usize,
    pub saved_filters_migrated: usize,
    pub state_migration: StateMigrationReport,
    pub verification: VerificationCounts,
    pub elapsed_ms: u64,
    pub warnings: Vec<String>,
}

/// Live progress snapshot serialized by `MigrationHandle::poll_json`.
/// Matches Swift `MigrationPollSnapshot` 1:1 in camelCase.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationProgress {
    pub status: MigrationStatus,
    pub phase: MigrationPhase,
    pub message: String,
    pub is_done: bool,
    pub succeeded: bool,
    pub cancelled: bool,
    pub error_message: Option<String>,
    pub total_items: usize,
    pub processed_items: usize,
    pub cloned_files: usize,
    pub copied_files: usize,
    pub hardlinked_files: usize,
    pub skipped_files: usize,
    pub missing_files: usize,
    pub folder_count: usize,
    pub tag_count: usize,
    pub smart_folder_count: usize,
    pub v7_meta_migrated: bool,
    pub ocr_migrated_count: usize,
    pub ai_cache_migrated: bool,
    pub dst_path: Option<String>,
    pub library_id: Option<String>,
    pub total_bytes: u64,
    pub processed_bytes: u64,
    pub elapsed_ms: u64,
    pub report: Option<MigrationReport>,
}

impl MigrationProgress {
    fn initial(dst_path: &Path) -> Self {
        Self {
            status: MigrationStatus::Running,
            phase: MigrationPhase::Preparing,
            message: "Preparing migration...".to_string(),
            is_done: false,
            succeeded: false,
            cancelled: false,
            error_message: None,
            total_items: 0,
            processed_items: 0,
            cloned_files: 0,
            copied_files: 0,
            hardlinked_files: 0,
            skipped_files: 0,
            missing_files: 0,
            folder_count: 0,
            tag_count: 0,
            smart_folder_count: 0,
            v7_meta_migrated: false,
            ocr_migrated_count: 0,
            ai_cache_migrated: false,
            dst_path: Some(dst_path.to_string_lossy().into_owned()),
            library_id: None,
            total_bytes: 0,
            processed_bytes: 0,
            elapsed_ms: 0,
            report: None,
        }
    }
}

/// Background-threaded migration job handle suitable for FFI polling and cancellation.
pub struct MigrationHandle {
    progress: Arc<Mutex<MigrationProgress>>,
    cancel_flag: Arc<AtomicBool>,
    worker: Option<JoinHandle<MigrateResult<MigrationReport>>>,
}

impl MigrationHandle {
    /// Start an asynchronous Eagle `.library` → `.trovelib` migration on a background thread.
    pub fn start(
        src_eagle_lib: &Path,
        dst_trovelib: &Path,
        state_dir: Option<&Path>,
        opts: MigrationOptions,
    ) -> MigrateResult<Self> {
        validate_paths_fast_opts(src_eagle_lib, dst_trovelib, opts.resume)?;
        let src = src_eagle_lib.to_path_buf();
        let dst = dst_trovelib.to_path_buf();
        let sdir: Option<PathBuf> = state_dir.map(Path::to_path_buf);

        let progress = Arc::new(Mutex::new(MigrationProgress::initial(&dst)));
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let p_clone = Arc::clone(&progress);
        let c_clone = Arc::clone(&cancel_flag);

        let worker = thread::Builder::new()
            .name("trove-migrate".to_string())
            .spawn(move || {
                let started = Instant::now();
                let res = run_migration(
                    &src,
                    &dst,
                    sdir.as_deref(),
                    opts,
                    Some(&p_clone),
                    Some(&c_clone),
                    started,
                );
                let elapsed = started.elapsed().as_millis() as u64;
                if let Ok(mut g) = p_clone.lock() {
                    g.elapsed_ms = elapsed;
                    g.is_done = true;
                    match &res {
                        Ok(report) => {
                            g.status = MigrationStatus::Done;
                            g.phase = MigrationPhase::Completed;
                            g.succeeded = true;
                            g.message = "Migration completed".to_string();
                            g.total_items = report.total_items;
                            g.processed_items = report.migrated_items;
                            g.cloned_files = report.cloned_files;
                            g.copied_files = report.copied_files;
                            g.hardlinked_files = report.hardlinked_files;
                            g.skipped_files = report.skipped_items;
                            g.missing_files = report.missing_files;
                            g.folder_count = report.folders_migrated;
                            g.tag_count = report.tags_migrated;
                            g.smart_folder_count = report.smart_folders_migrated;
                            g.v7_meta_migrated = report.state_migration.v7_meta_source.is_some();
                            g.ocr_migrated_count = report.state_migration.ocr_entries_migrated;
                            g.ai_cache_migrated = report.state_migration.semantic_files_migrated > 0
                                || report.state_migration.facecache_files_migrated > 0
                                || report.state_migration.vision_files_migrated > 0
                                || report.state_migration.l0_atlas_files_migrated > 0;
                            g.dst_path = Some(report.dst_path.clone());
                            g.library_id = Some(report.library_id.clone());
                            g.total_bytes = report.total_bytes;
                            g.processed_bytes = report.total_bytes;
                            g.report = Some(report.clone());
                        }
                        Err(MigrationError::Cancelled) => {
                            g.status = MigrationStatus::Cancelled;
                            g.phase = MigrationPhase::Cancelled;
                            g.succeeded = false;
                            g.cancelled = true;
                            g.message = "Migration cancelled".to_string();
                            g.error_message = Some("migration cancelled".to_string());
                        }
                        Err(err) => {
                            g.status = MigrationStatus::Failed;
                            g.phase = MigrationPhase::Failed;
                            g.succeeded = false;
                            g.message = format!("Migration failed: {err}");
                            g.error_message = Some(err.to_string());
                        }
                    }
                }
                res
            })?;

        Ok(Self {
            progress,
            cancel_flag,
            worker: Some(worker),
        })
    }

    /// Snapshot current migration progress.
    pub fn poll(&self) -> MigrationProgress {
        self.progress
            .lock()
            .map(|g| g.clone())
            .unwrap_or_else(|e| e.into_inner().clone())
    }

    /// Serialize current progress snapshot to JSON (for `trove_migrate_poll_json`).
    pub fn poll_json(&self) -> String {
        serde_json::to_string(&self.poll()).unwrap_or_else(|_| {
            r#"{"status":"failed","phase":"failed","message":"json serialize error","isDone":true,"succeeded":false,"cancelled":false,"errorMessage":"json serialize error"}"#
                .to_string()
        })
    }

    /// Request cooperative cancellation. The worker cleans up `<dst>.migrating/` promptly.
    pub fn cancel(&self) {
        self.cancel_flag.store(true, Ordering::SeqCst);
    }

    /// Returns `true` if the migration worker has finished (succeeded, failed, or cancelled).
    pub fn is_done(&self) -> bool {
        self.poll().is_done
    }

    /// Block until the background migration thread finishes and return its result.
    pub fn join(mut self) -> MigrateResult<MigrationReport> {
        match self.worker.take() {
            Some(handle) => match handle.join() {
                Ok(res) => res,
                Err(_) => Err(MigrationError::Other("migration thread panicked".into())),
            },
            None => Err(MigrationError::Other("migration worker already joined".into())),
        }
    }
}

impl Drop for MigrationHandle {
    fn drop(&mut self) {
        self.cancel_flag.store(true, Ordering::SeqCst);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

/// Synchronous Eagle `.library` → `.trovelib` v1 migration entry point for CLI and tests.
pub fn migrate_eagle_to_trovelib(
    src_eagle_lib: &Path,
    dst_trovelib: &Path,
    state_dir: Option<&Path>,
    opts: MigrationOptions,
) -> MigrateResult<MigrationReport> {
    validate_paths_fast_opts(src_eagle_lib, dst_trovelib, opts.resume)?;
    run_migration(
        src_eagle_lib,
        dst_trovelib,
        state_dir,
        opts,
        None,
        None,
        Instant::now(),
    )
}

mod staging;
pub use staging::{staging_path_for, checkpoint_path_for};
use staging::{load_checkpoint, remove_checkpoint_files, save_checkpoint_atomic, validate_paths_fast_opts, StagingGuard};

fn is_cancelled(flag: Option<&Arc<AtomicBool>>) -> bool {
    flag.is_some_and(|f| f.load(Ordering::Relaxed))
}

fn check_cancel(flag: Option<&Arc<AtomicBool>>) -> MigrateResult<()> {
    if is_cancelled(flag) {
        Err(MigrationError::Cancelled)
    } else {
        Ok(())
    }
}

fn update_progress(
    progress: Option<&Arc<Mutex<MigrationProgress>>>,
    started: Instant,
    f: impl FnOnce(&mut MigrationProgress),
) {
    if let Some(p) = progress {
        if let Ok(mut g) = p.lock() {
            f(&mut g);
            g.elapsed_ms = started.elapsed().as_millis() as u64;
        }
    }
}

// ============================================================================
// Eagle Root Metadata Parsing (`metadata.json`, `tags.json`, `saved-filters.json`)
// ============================================================================

struct ParsedFolder {
    id: String,
    parent_id: Option<String>,
    name: String,
    description: String,
    icon: String,
    icon_color: String,
    sort_order: i64,
    order_by: String,
    sort_increase: bool,
    password_hash: String,
    password_tips: String,
    created_at_ms: i64,
    updated_at_ms: i64,
    extra_json: Option<String>,
}

struct ParsedSmartFolder {
    id: String,
    parent_id: Option<String>,
    name: String,
    icon: String,
    icon_color: String,
    description: String,
    conditions_json: String,
    sort_order: i64,
    updated_at_ms: i64,
}

struct ParsedTagGroup {
    id: String,
    name: String,
    color: Option<String>,
    description: Option<String>,
    sort_order: i64,
    members_lower: Vec<String>,
}

struct ParsedSavedFilter {
    id: String,
    name: String,
    rule_json: String,
    sort_order: i64,
    updated_at_ms: i64,
}

struct EagleRootMeta {
    library_name: String,
    app_version: Option<String>,
    modification_time: Option<i64>,
    folders: Vec<ParsedFolder>,
    smart_folders: Vec<ParsedSmartFolder>,
    tag_groups: Vec<ParsedTagGroup>,
    history_tags: Vec<String>,
    starred_tags: Vec<String>,
    saved_filters: Vec<ParsedSavedFilter>,
    warnings: Vec<String>,
}

fn val_str(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn val_opt_str(v: Option<&Value>) -> Option<String> {
    match v {
        Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
        _ => None,
    }
}

pub(crate) fn val_f64(v: Option<&Value>) -> Option<f64> {
    match v {
        Some(Value::Number(n)) => n.as_f64().filter(|x| x.is_finite()),
        Some(Value::String(s)) => s.trim().parse::<f64>().ok().filter(|x| x.is_finite()),
        _ => None,
    }
}

pub(crate) fn val_i64(v: Option<&Value>) -> Option<i64> {
    match v {
        Some(Value::Number(n)) => n
            .as_i64()
            .or_else(|| n.as_f64().filter(|x| x.is_finite()).map(|x| x as i64)),
        Some(Value::String(s)) => s
            .trim()
            .parse::<f64>()
            .ok()
            .filter(|x| x.is_finite())
            .map(|x| x as i64),
        _ => None,
    }
}

fn val_str_list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| x.as_str().map(str::to_string))
            .collect(),
        Some(Value::String(s)) if !s.is_empty() => vec![s.clone()],
        _ => Vec::new(),
    }
}

fn walk_eagle_folders(
    nodes: &[Value],
    parent_id: Option<&str>,
    now: i64,
    seen: &mut HashSet<String>,
    out: &mut Vec<ParsedFolder>,
    warnings: &mut Vec<String>,
) {
    const KNOWN_KEYS: &[&str] = &[
        "id",
        "name",
        "description",
        "icon",
        "iconColor",
        "orderBy",
        "sortIncrease",
        "password",
        "passwordTips",
        "modificationTime",
        "children",
    ];
    for (idx, node) in nodes.iter().enumerate() {
        let Some(obj) = node.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() {
            warnings.push("skipped folder with empty id".to_string());
            continue;
        }
        if !seen.insert(id.clone()) {
            warnings.push(format!("skipped duplicate folder id: {id}"));
            continue;
        }
        let name = val_str(obj.get("name"));
        let description = val_str(obj.get("description"));
        let icon = val_str(obj.get("icon"));
        let icon_color = val_str(obj.get("iconColor"));
        let order_by = obj
            .get("orderBy")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("GLOBAL")
            .to_string();
        let sort_increase = obj
            .get("sortIncrease")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let password_hash = val_str(obj.get("password"));
        let password_tips = val_str(obj.get("passwordTips"));
        let mod_ms = val_i64(obj.get("modificationTime")).unwrap_or(now);

        let mut extra = Map::new();
        for (k, v) in obj {
            if !KNOWN_KEYS.contains(&k.as_str()) {
                extra.insert(k.clone(), v.clone());
            }
        }
        let extra_json = if extra.is_empty() {
            None
        } else {
            serde_json::to_string(&Value::Object(extra)).ok()
        };

        out.push(ParsedFolder {
            id: id.clone(),
            parent_id: parent_id.map(str::to_string),
            name,
            description,
            icon,
            icon_color,
            sort_order: idx as i64,
            order_by,
            sort_increase,
            password_hash,
            password_tips,
            created_at_ms: mod_ms,
            updated_at_ms: mod_ms,
            extra_json,
        });

        if let Some(children) = obj.get("children").and_then(|v| v.as_array()) {
            walk_eagle_folders(children, Some(&id), now, seen, out, warnings);
        }
    }
}

fn walk_eagle_smart_folders(
    nodes: &[Value],
    parent_id: Option<&str>,
    now: i64,
    seen: &mut HashSet<String>,
    out: &mut Vec<ParsedSmartFolder>,
) {
    for (idx, node) in nodes.iter().enumerate() {
        let Some(obj) = node.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() || !seen.insert(id.clone()) {
            continue;
        }
        let conditions_val = obj
            .get("conditions")
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        let conditions_json =
            serde_json::to_string(&conditions_val).unwrap_or_else(|_| "[]".to_string());
        let updated_at_ms = val_i64(obj.get("modificationTime")).unwrap_or(now);

        out.push(ParsedSmartFolder {
            id: id.clone(),
            parent_id: parent_id.map(str::to_string),
            name: val_str(obj.get("name")),
            icon: val_str(obj.get("icon")),
            icon_color: val_str(obj.get("iconColor")),
            description: val_str(obj.get("description")),
            conditions_json,
            sort_order: idx as i64,
            updated_at_ms,
        });

        if let Some(children) = obj.get("children").and_then(|v| v.as_array()) {
            walk_eagle_smart_folders(children, Some(&id), now, seen, out);
        }
    }
}

fn parse_tag_groups(raw: Option<&Value>) -> Vec<ParsedTagGroup> {
    let Some(arr) = raw.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    for (idx, item) in arr.iter().enumerate() {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() || !seen_ids.insert(id.clone()) {
            continue;
        }
        let mut seen_tags = HashSet::new();
        let mut members_lower = Vec::new();
        match obj.get("tags") {
            Some(Value::String(s)) => {
                let low = s.trim().to_lowercase();
                if !low.is_empty() && seen_tags.insert(low.clone()) {
                    members_lower.push(low);
                }
            }
            Some(Value::Array(ta)) => {
                for tv in ta {
                    if let Some(s) = tv.as_str() {
                        let low = s.trim().to_lowercase();
                        if !low.is_empty() && seen_tags.insert(low.clone()) {
                            members_lower.push(low);
                        }
                    }
                }
            }
            _ => {}
        }
        out.push(ParsedTagGroup {
            id,
            name: val_str(obj.get("name")),
            color: val_opt_str(obj.get("color")),
            description: val_opt_str(obj.get("description")),
            sort_order: idx as i64,
            members_lower,
        });
    }
    out
}

fn parse_saved_filters(src_lib: &Path, now: i64, warnings: &mut Vec<String>) -> Vec<ParsedSavedFilter> {
    let path = src_lib.join("saved-filters.json");
    if !path.is_file() {
        return Vec::new();
    }
    let val: Value = match File::open(&path)
        .ok()
        .and_then(|f| serde_json::from_reader(BufReader::new(f)).ok())
    {
        Some(v) => v,
        None => {
            warnings.push("failed parsing saved-filters.json".to_string());
            return Vec::new();
        }
    };
    // Real Eagle libraries may store `{}` for empty saved-filters.json; arrays hold filter items.
    let Some(arr) = val.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    for (idx, item) in arr.iter().enumerate() {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("sf_{idx}"));
        if !seen_ids.insert(id.clone()) {
            continue;
        }
        let name = val_str(obj.get("name"));
        let rule_val = match obj.get("rule") {
            Some(r) => r.clone(),
            None => Value::Object(obj.clone()),
        };
        let rule_json = serde_json::to_string(&rule_val).unwrap_or_else(|_| "{}".to_string());
        let updated_at_ms = val_i64(obj.get("modificationTime"))
            .or_else(|| val_i64(obj.get("updatedAt")))
            .or_else(|| val_i64(obj.get("mtime")))
            .unwrap_or(now);

        out.push(ParsedSavedFilter {
            id,
            name,
            rule_json,
            sort_order: idx as i64,
            updated_at_ms,
        });
    }
    out
}

fn load_eagle_root_meta(src_lib: &Path, now: i64) -> EagleRootMeta {
    let mut warnings = Vec::new();
    let default_name = src_lib
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("Trove Library")
        .to_string();

    let mut library_name = default_name;
    let mut app_version = None;
    let mut modification_time = None;
    let mut folders = Vec::new();
    let mut smart_folders = Vec::new();
    let mut tag_groups = Vec::new();

    let mp = src_lib.join("metadata.json");
    if mp.is_file() {
        match File::open(&mp)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, Value>(BufReader::new(f)).ok())
        {
            Some(Value::Object(obj)) => {
                if let Some(n) = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    library_name = n.to_string();
                }
                app_version = val_opt_str(obj.get("applicationVersion"));
                modification_time = val_i64(obj.get("modificationTime"));
                if let Some(arr) = obj.get("folders").and_then(|v| v.as_array()) {
                    let mut seen_f = HashSet::new();
                    walk_eagle_folders(arr, None, now, &mut seen_f, &mut folders, &mut warnings);
                }
                if let Some(arr) = obj.get("smartFolders").and_then(|v| v.as_array()) {
                    let mut seen_sf = HashSet::new();
                    walk_eagle_smart_folders(arr, None, now, &mut seen_sf, &mut smart_folders);
                }
                tag_groups = parse_tag_groups(obj.get("tagsGroups"));
            }
            _ => {
                warnings.push("failed parsing root metadata.json".to_string());
            }
        }
    }

    let mut history_tags = Vec::new();
    let mut starred_tags = Vec::new();
    let tp = src_lib.join("tags.json");
    if tp.is_file() {
        match File::open(&tp)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, Value>(BufReader::new(f)).ok())
        {
            Some(Value::Object(obj)) => {
                history_tags = val_str_list(obj.get("historyTags"));
                starred_tags = val_str_list(obj.get("starredTags"));
            }
            _ => {
                warnings.push("failed parsing root tags.json".to_string());
            }
        }
    }

    let saved_filters = parse_saved_filters(src_lib, now, &mut warnings);

    EagleRootMeta {
        library_name,
        app_version,
        modification_time,
        folders,
        smart_folders,
        tag_groups,
        history_tags,
        starred_tags,
        saved_filters,
        warnings,
    }
}

// ============================================================================
// Single-Item Preparation (Parallel Stage)
// ============================================================================

fn should_probe_meta(ext_clean: &str) -> bool {
    matches!(
        ext_clean,
        "jpg"
            | "jpeg"
            | "png"
            | "webp"
            | "tif"
            | "tiff"
            | "heic"
            | "heif"
            | "avif"
            | "dng"
            | "cr2"
            | "cr3"
            | "nef"
            | "arw"
            | "orf"
            | "rw2"
    )
}

/// Fast check for whether a JPEG header prefix already reached SOS (`0xFF 0xDA`) or EOI (`0xFF 0xD9`),
/// meaning no further APP1/COM metadata markers exist later in the file.
fn jpeg_reached_sos_or_eoi(bytes: &[u8]) -> bool {
    if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return false;
    }
    let mut pos = 2usize;
    let mut steps = 0usize;
    while pos + 2 <= bytes.len() && steps < 512 {
        steps += 1;
        if bytes[pos] != 0xFF {
            return false;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return false;
        }
        let marker = bytes[pos];
        pos += 1;
        if marker == 0xDA || marker == 0xD9 {
            return true;
        }
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        if pos + 2 > bytes.len() {
            return false;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        if seg_len < 2 || pos + seg_len > bytes.len() {
            return false;
        }
        pos += seg_len;
    }
    false
}

fn ext_to_mime(ext_clean: &str) -> Option<&'static str> {
    let mime = trove_types::ext_to_mime(ext_clean);
    (mime != "application/octet-stream").then_some(mime)
}

fn stat_file_identity(path: &Path) -> (Option<i64>, Option<i64>, i64, u64) {
    let Ok(md) = fs::metadata(path) else {
        return (None, None, 0, 0);
    };
    let size = md.len();
    let mtime_ns = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64), mtime_ns, size)
    }
    #[cfg(not(unix))]
    {
        (None, None, mtime_ns, size)
    }
}

pub(crate) fn clean_palettes(val: Option<&Value>) -> (Option<i64>, Option<String>) {
    let Some(arr) = val.and_then(|v| v.as_array()) else {
        return (None, None);
    };
    let mut cleaned: Vec<Value> = Vec::with_capacity(arr.len());
    let mut dominant_rgb: Option<i64> = None;

    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let rgb = obj.get("color").and_then(value_to_rgb);
        if dominant_rgb.is_none() {
            if let Some([r, g, b]) = rgb {
                dominant_rgb = Some(((r as i64) << 16) | ((g as i64) << 8) | (b as i64));
            }
        }
        let mut out_obj = Map::new();
        if let Some([r, g, b]) = rgb {
            out_obj.insert("color".into(), serde_json::json!([r, g, b]));
        } else if let Some(c) = obj.get("color") {
            out_obj.insert("color".into(), c.clone());
        }
        if let Some(ratio) = obj.get("ratio") {
            out_obj.insert("ratio".into(), ratio.clone());
        }
        // Strip AngularJS `$$hashKey` leak, preserve any other benign unknown palette keys.
        for (k, v) in obj {
            if k != "color" && k != "ratio" && k != "$$hashKey" {
                out_obj.insert(k.clone(), v.clone());
            }
        }
        if !out_obj.is_empty() {
            cleaned.push(Value::Object(out_obj));
        }
    }

    let palettes_json = if cleaned.is_empty() {
        None
    } else {
        serde_json::to_string(&Value::Array(cleaned)).ok()
    };
    (dominant_rgb, palettes_json)
}

struct PreparedItem {
    id: String,
    rel_path: String,
    fs_dev: Option<i64>,
    fs_ino: Option<i64>,
    content_prefix_sha1: Option<Vec<u8>>,
    content_sha256: Option<Vec<u8>>,
    name: String,
    ext: String,
    mime: Option<String>,
    width: Option<f64>,
    height: Option<f64>,
    size_bytes: i64,
    duration_sec: Option<f64>,
    btime_ms: i64,
    mtime_ms: i64,
    file_mtime_ns: i64,
    star: i64,
    is_deleted: bool,
    deleted_at_ms: Option<i64>,
    is_missing: bool,
    url: String,
    annotation: String,
    dominant_rgb: Option<i64>,
    palettes_json: Option<String>,
    thumb_rel_path: Option<String>,
    thumb_max_dim: i64,
    extra_json: Option<String>,
    folders: Vec<String>,
    tags: Vec<String>,
    exif: Option<ExifMeta>,
    ai_meta: Option<AiMeta>,
    domain_meta: Option<trove_store::AssetDomainMetaRow>,
    copy_outcome: Option<CopyOutcome>,
    reused_from_checkpoint: bool,
    thumb_migrated: bool,
    sha256_verified: bool,
    disk_bytes: u64,
}

enum ItemWorkResult {
    Ready(Box<PreparedItem>),
    Corrupt(String),
    Cancelled,
    Fatal(MigrationError),
}

#[allow(clippy::too_many_arguments)]
fn prepare_single_item(
    dir_name: &str,
    info_dir: &Path,
    staging_dir: Option<&Path>,
    valid_folder_ids: &HashSet<String>,
    resumed_ids: &HashSet<String>,
    opts: &MigrationOptions,
    now: i64,
    cancel_flag: Option<&Arc<AtomicBool>>,
) -> ItemWorkResult {
    if is_cancelled(cancel_flag) {
        return ItemWorkResult::Cancelled;
    }

    let mp = info_dir.join("metadata.json");
    let f = match File::open(&mp) {
        Ok(f) => f,
        Err(e) => return ItemWorkResult::Corrupt(format!("{dir_name}/metadata.json: {e}")),
    };
    let raw_val: Value = match serde_json::from_reader(BufReader::with_capacity(8192, f)) {
        Ok(v) => v,
        Err(e) => return ItemWorkResult::Corrupt(format!("{dir_name}/metadata.json: {e}")),
    };
    let Some(obj) = raw_val.as_object() else {
        return ItemWorkResult::Corrupt(format!("{dir_name}/metadata.json: root is not object"));
    };

    let fallback_id = dir_name.strip_suffix(".info").unwrap_or(dir_name);
    let id = obj
        .get("id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_id)
        .to_string();
    if !valid_id(&id) {
        return ItemWorkResult::Corrupt(format!("{dir_name}: invalid item id '{id}'"));
    }

    let name = val_str(obj.get("name"));
    let ext_orig = val_str(obj.get("ext"));
    let ext_clean = norm_ext(&ext_orig);
    let width = val_f64(obj.get("width"));
    let height = val_f64(obj.get("height"));
    let meta_size = val_i64(obj.get("size")).unwrap_or(0).max(0);
    let duration_sec = val_f64(obj.get("duration"));
    let mtime_raw = val_i64(obj.get("mtime")).or_else(|| val_i64(obj.get("lastModified")));
    let btime_raw = val_i64(obj.get("btime"));
    let btime_ms = btime_raw.or(mtime_raw).unwrap_or(now);
    let mtime_ms = mtime_raw.or(btime_raw).unwrap_or(now);
    let star = val_i64(obj.get("star")).unwrap_or(0).clamp(0, 5);
    let is_deleted = obj
        .get("isDeleted")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let deleted_at_ms = val_i64(obj.get("deletedTime"));
    let url = val_str(obj.get("url"));
    let annotation = val_str(obj.get("annotation"));
    let tags = val_str_list(obj.get("tags"));
    let raw_folders = val_str_list(obj.get("folders"));
    let (dominant_rgb, palettes_json) = clean_palettes(obj.get("palettes"));

    // Split valid vs dangling folder IDs so FK constraints stay 100% intact with zero data loss.
    let mut folders = Vec::with_capacity(raw_folders.len());
    let mut seen_f = HashSet::with_capacity(raw_folders.len());
    let mut dangling_folders = Vec::new();
    for fid in raw_folders {
        if valid_folder_ids.contains(&fid) {
            if seen_f.insert(fid.clone()) {
                folders.push(fid);
            }
        } else if !fid.is_empty() {
            dangling_folders.push(fid);
        }
    }

    // Collect unknown Eagle metadata fields into `extra_json`.
    const KNOWN_ITEM_KEYS: &[&str] = &[
        "id",
        "name",
        "ext",
        "width",
        "height",
        "size",
        "duration",
        "btime",
        "mtime",
        "star",
        "isDeleted",
        "deletedTime",
        "url",
        "annotation",
        "tags",
        "folders",
        "palettes",
    ];
    let mut extra = Map::new();
    for (k, v) in obj {
        if !KNOWN_ITEM_KEYS.contains(&k.as_str()) {
            extra.insert(k.clone(), v.clone());
        }
    }
    if !dangling_folders.is_empty() {
        extra.insert(
            "_danglingFolders".into(),
            Value::Array(dangling_folders.into_iter().map(Value::String).collect()),
        );
    }

    // List files inside `<id>.info` once (supports regular files and macOS package dirs).
    let dir_entries: HashSet<String> = fs::read_dir(info_dir)
        .ok()
        .map(|rd| {
            rd.flatten()
                .filter_map(|e| e.file_name().to_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();

    let orig_path = if ext_clean.is_empty() {
        None
    } else {
        resolve_child(info_dir, &format!("{name}.{ext_orig}"), Some(&dir_entries))
            .or_else(|| resolve_child(info_dir, &format!("{name}.{ext_clean}"), Some(&dir_entries)))
    };
    let thumb_path = resolve_child(info_dir, &format!("{name}_thumbnail.png"), Some(&dir_entries));

    let rel_path = managed_media_rel_path(&id, &name, &ext_clean);
    let mut fs_dev = None;
    let mut fs_ino = None;
    let mut file_mtime_ns = 0i64;
    let mut size_bytes = meta_size;
    let mut content_prefix_sha1 = None;
    let mut content_sha256 = None;
    let mut exif = None;
    let mut ai_meta = None;
    let mut domain_meta: Option<trove_store::AssetDomainMetaRow> = None;
    let mut copy_outcome = None;
    let mut reused_from_checkpoint = false;
    let mut sha256_verified = false;
    let mut disk_bytes = 0u64;
    let is_missing: bool;

    if let Some(ref src_orig) = orig_path {
        is_missing = false;
        let src_meta = fs::symlink_metadata(src_orig).ok();
        let src_is_dir = src_meta.as_ref().is_some_and(|m| m.is_dir());
        let src_file_len = src_meta.as_ref().map(|m| m.len()).unwrap_or(0);

        let placed_path = if let Some(stage_root) = staging_dir {
            let dst_media = stage_root.join("media").join(&rel_path);
            let can_reuse = resumed_ids.contains(&id)
                && dst_media.exists()
                && if src_is_dir {
                    dst_media.is_dir()
                } else {
                    fs::metadata(&dst_media)
                        .map(|m| m.is_file() && m.len() == src_file_len)
                        .unwrap_or(false)
                };
            if can_reuse {
                reused_from_checkpoint = true;
            } else {
                if dst_media.exists() {
                    if dst_media.is_dir() {
                        let _ = fs::remove_dir_all(&dst_media);
                    } else {
                        let _ = fs::remove_file(&dst_media);
                    }
                }
                match clone_fs::place_entry(src_orig, &dst_media, opts.file_mode) {
                    Ok(out) => copy_outcome = Some(out),
                    Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                }
            }
            Some(dst_media)
        } else {
            None
        };

        let stat_target = placed_path.as_deref().unwrap_or(src_orig.as_path());
        let (dev, ino, mt_ns, fsize) = stat_file_identity(stat_target);
        fs_dev = dev;
        fs_ino = ino;
        file_mtime_ns = mt_ns;
        if fsize > 0 {
            size_bytes = fsize.min(i64::MAX as u64) as i64;
            disk_bytes = fsize;
        }

        if !src_is_dir && !trove_store::is_cloud_evicted_path(src_orig) {
            // Single-pass header read (4–64 KiB) + streaming 64 KiB SHA-256:
            // populates `content_prefix_sha1` + `content_sha256` on all local migrated files
            // without reopening the source file; skips cloud-evicted placeholders.
            if let Ok(mut fh) = File::open(src_orig) {
                let want_probe = should_probe_meta(&ext_clean);
                let read_cap = if want_probe || opts.verify_sha256 {
                    HEADER_PROBE_BYTES
                } else {
                    8192
                };
                let mut buf = vec![0u8; read_cap];
                let mut filled = 0usize;
                while filled < read_cap {
                    match fh.read(&mut buf[filled..]) {
                        Ok(0) => break,
                        Ok(n) => filled += n,
                        Err(_) => break,
                    }
                }
                let head = &buf[..filled];
                content_prefix_sha1 = Some(clone_fs::prefix_sha1_from_slice(head));

                let read_whole_file = (filled as u64) >= fsize;

                if want_probe && filled >= 8 {
                    let mut probed: MediaMetaProbe = probe_bytes(head);
                    let jpeg_header_complete = matches!(ext_clean.as_str(), "jpg" | "jpeg")
                        && jpeg_reached_sos_or_eoi(head);
                    // For larger files where metadata chunks can sit beyond 64 KiB (e.g., PNG
                    // trailing tEXt after IDAT, HEIC/TIFF/WebP, or large APP1 JPEG), fall back
                    // to seeking `probe_file`.
                    if !read_whole_file
                        && !jpeg_header_complete
                        && ((ext_clean == "png" && probed.ai.is_none())
                            || (probed.exif.is_none() && probed.ai.is_none()))
                    {
                        let deep = probe_file(src_orig);
                        if probed.exif.is_none() {
                            probed.exif = deep.exif;
                        }
                        if probed.ai.is_none() {
                            probed.ai = deep.ai;
                        }
                    }
                    exif = probed.exif;
                    ai_meta = probed.ai;
                }

                // Always compute full CAS SHA-256 by continuing from the already-open file handle
                // in 64 KiB streaming chunks (0 extra open / 64 KiB constant memory).
                let src_hash_res: std::io::Result<[u8; 32]> = if read_whole_file {
                    Ok(clone_fs::sha256_from_slice(head))
                } else {
                    use sha2::Digest as _;
                    let mut hasher = sha2::Sha256::new();
                    hasher.update(head);
                    let mut stream_buf = [0u8; 65_536];
                    loop {
                        match fh.read(&mut stream_buf) {
                            Ok(0) => break,
                            Ok(n) => hasher.update(&stream_buf[..n]),
                            Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                        }
                    }
                    let d = hasher.finalize();
                    let mut out = [0u8; 32];
                    out.copy_from_slice(&d);
                    Ok(out)
                };
                match src_hash_res {
                    Ok(src_hash) => {
                        if opts.verify_sha256 {
                            if let Some(ref dst_media) = placed_path {
                                let dst_hash = match clone_fs::sha256_file(dst_media) {
                                    Ok(h) => h,
                                    Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                                };
                                if src_hash != dst_hash {
                                    return ItemWorkResult::Fatal(
                                        MigrationError::VerificationFailed(format!(
                                            "SHA-256 mismatch for item {id} ({rel_path})"
                                        )),
                                    );
                                }
                                sha256_verified = true;
                            }
                        }
                        content_sha256 = Some(src_hash.to_vec());
                    }
                    Err(e) if opts.verify_sha256 => {
                        return ItemWorkResult::Fatal(MigrationError::Io(e));
                    }
                    Err(_) => {}
                }
            }
            if matches!(
                ext_clean.as_str(),
                "ttf" | "otf" | "ttc" | "otc" | "woff" | "woff2"
            ) {
                let probe_path = placed_path.as_deref().unwrap_or(src_orig.as_path());
                let orig_fname = src_orig.file_name().and_then(|s| s.to_str());
                let v3 = trove_core::meta_probe::probe_file_v3_with_name(probe_path, orig_fname);
                if let Some(mut dm) = v3.domain_meta {
                    dm.asset_id = id.clone();
                    domain_meta = Some(dm);
                }
            }
        }
    } else {
        is_missing = !ext_clean.is_empty();
    }

    // Migrate custom Eagle thumbnail (`<name>_thumbnail.png`) -> `attachments/<shard2>/<id>_thumbnail.png`
    let mut thumb_rel_path = None;
    let mut thumb_max_dim = 0i64;
    let mut thumb_migrated = false;
    if let Some(ref src_thumb) = thumb_path {
        let shard = clone_fs::media_shard_hex(&id);
        let rel = format!("attachments/{shard}/{id}_thumbnail.png");
        let (tw, th) = image_dims_stdlib(src_thumb);
        thumb_max_dim = tw.max(th) as i64;
        if let Some(stage_root) = staging_dir {
            let dst_thumb = stage_root.join(&rel);
            let src_thumb_len = fs::metadata(src_thumb).map(|m| m.len()).unwrap_or(0);
            let can_reuse_thumb = resumed_ids.contains(&id)
                && fs::metadata(&dst_thumb)
                    .map(|m| m.is_file() && m.len() == src_thumb_len)
                    .unwrap_or(false);
            if can_reuse_thumb {
                thumb_rel_path = Some(rel);
                thumb_migrated = true;
            } else {
                if dst_thumb.exists() {
                    let _ = fs::remove_file(&dst_thumb);
                }
                match clone_fs::place_entry(src_thumb, &dst_thumb, opts.file_mode) {
                    Ok(_) => {
                        thumb_rel_path = Some(rel);
                        thumb_migrated = true;
                    }
                    Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                }
            }
        } else {
            thumb_rel_path = Some(rel);
            thumb_migrated = true;
        }
    }

    // Persist logical source context + original unprefixed stem so post-hoc `compound.reconcile`
    // can reconstruct RAW+JPG / PBR / image sequences / font families after Eagle migration.
    let source_stem = orig_path
        .as_ref()
        .and_then(|p| p.file_stem())
        .and_then(|s| s.to_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(name.as_str())
        .to_string();
    let source_ctx = if folders.is_empty() {
        "eagle:root".to_string()
    } else {
        let mut sorted = folders.clone();
        sorted.sort();
        sorted.dedup();
        format!("eagle:folder:{}", sorted.join(","))
    };
    extra
        .entry(trove_store::EXTRA_KEY_SOURCE_CONTEXT.to_string())
        .or_insert_with(|| Value::String(source_ctx));
    extra
        .entry(trove_store::EXTRA_KEY_SOURCE_STEM.to_string())
        .or_insert_with(|| Value::String(source_stem));

    let extra_json = if extra.is_empty() {
        None
    } else {
        serde_json::to_string(&Value::Object(extra)).ok()
    };

    ItemWorkResult::Ready(Box::new(PreparedItem {
        id,
        rel_path,
        fs_dev,
        fs_ino,
        content_prefix_sha1,
        content_sha256,
        name,
        ext: ext_clean.clone(),
        mime: ext_to_mime(&ext_clean).map(str::to_string),
        width,
        height,
        size_bytes,
        duration_sec,
        btime_ms,
        mtime_ms,
        file_mtime_ns,
        star,
        is_deleted,
        deleted_at_ms,
        is_missing,
        url,
        annotation,
        dominant_rgb,
        palettes_json,
        thumb_rel_path,
        thumb_max_dim,
        extra_json,
        folders,
        tags,
        exif,
        ai_meta,
        domain_meta,
        copy_outcome,
        reused_from_checkpoint,
        thumb_migrated,
        sha256_verified,
        disk_bytes,
    }))
}

mod execution;
use execution::run_migration;

/// Captured result of running the shared `trove-migrate` / `trove migrate` CLI driver.
#[derive(Debug, Clone)]
pub struct MigrateCliRun {
    pub exit_code: u8,
    pub stdout: String,
    pub stderr: String,
}

impl MigrateCliRun {
    fn ok(stdout: impl Into<String>) -> Self {
        Self {
            exit_code: 0,
            stdout: stdout.into(),
            stderr: String::new(),
        }
    }

    fn err(code: u8, msg: impl Into<String>, as_json: bool) -> Self {
        let m = msg.into();
        if as_json {
            Self {
                exit_code: code,
                stdout: serde_json::json!({ "ok": false, "error": m }).to_string(),
                stderr: String::new(),
            }
        } else {
            Self {
                exit_code: code,
                stdout: String::new(),
                stderr: m,
            }
        }
    }
}

/// Shared CLI argument parser and dispatcher used by both `trove-migrate` and `trove migrate`.
pub fn run_migrate_cli(args: &[String], prog_name: &str) -> MigrateCliRun {
    let usage = format!(
        "Usage: {prog_name} --from <Old.library|InPlaceDir|Pack.eaglepack|Pack.trovepack> --to <New.trovelib> [OPTIONS]\n\
         \n\
         Options:\n\
           --from <PATH>        Source Eagle .library, In-Place folder, .eaglepack, or .trovepack (read-only)\n\
           --to <PATH>          Destination .trovelib package path (creates new, or merges for .eaglepack/.trovepack)\n\
           --inplace            Treat --from as an In-Place folder library to archive into .trovelib\n\
           --mode <MODE>        File placement mode: clonefile (default) | hardlink | copy\n\
           --state-dir <PATH>   Override Trove STATE_DIR for v7_meta/OCR/AI/phash/watch-state cache inheritance\n\
           --no-ai-cache        Skip migrating semantic/facecache/vision/L0/phash/watch-state caches\n\
           --verify-sha256      Compute and verify SHA-256 digests of migrated media files\n\
           --resume             Resume an interrupted Eagle migration from existing .migrating checkpoint\n\
           --merge              For .trovepack, merge into an existing .trovelib destination\n\
           --dry-run            Scan and validate without writing destination files\n\
           --json               Print report as JSON to stdout\n\
           -h, --help           Show this help message"
    );

    if args.is_empty() {
        return MigrateCliRun {
            exit_code: 2,
            stdout: String::new(),
            stderr: usage,
        };
    }

    let take_val = |idx: &mut usize, inline: Option<&str>, flag: &str| -> Result<String, String> {
        if let Some(v) = inline {
            if v.is_empty() {
                return Err(format!("error: {flag} requires a non-empty value"));
            }
            return Ok(v.to_string());
        }
        *idx += 1;
        match args.get(*idx) {
            Some(v) => Ok(v.clone()),
            None => Err(format!("error: {flag} requires a value")),
        }
    };

    let mut from: Option<PathBuf> = None;
    let mut to: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut opts = MigrationOptions::default();
    let mut as_json = false;
    let mut force_inplace = false;
    let mut merge_pack = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].as_str();
        let (flag, inline) = match raw.split_once('=') {
            Some((k, v)) if k.starts_with("--") => (k, Some(v)),
            _ => (raw, None),
        };
        match flag {
            "-h" | "--help" => return MigrateCliRun::ok(usage),
            "--from" => match take_val(&mut i, inline, "--from") {
                Ok(v) => from = Some(PathBuf::from(v)),
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--to" => match take_val(&mut i, inline, "--to") {
                Ok(v) => to = Some(PathBuf::from(v)),
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--mode" => match take_val(&mut i, inline, "--mode") {
                Ok(v) => match FileCopyMode::parse(&v) {
                    Some(m) => opts.file_mode = m,
                    None => {
                        return MigrateCliRun::err(
                            2,
                            format!("error: invalid --mode '{v}' (expected clonefile|hardlink|copy)"),
                            as_json,
                        );
                    }
                },
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--state-dir" => match take_val(&mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--inplace" => force_inplace = true,
            "--no-ai-cache" => opts.migrate_ai_cache = false,
            "--verify-sha256" => opts.verify_sha256 = true,
            "--resume" => opts.resume = true,
            "--merge" => merge_pack = true,
            "--dry-run" => opts.dry_run = true,
            "--json" => as_json = true,
            other => {
                return MigrateCliRun::err(
                    2,
                    format!("error: unknown argument '{other}'\n\n{usage}"),
                    as_json,
                );
            }
        }
        i += 1;
    }

    let (Some(src), Some(dst)) = (from, to) else {
        return MigrateCliRun::err(
            2,
            format!("error: both --from and --to are required\n\n{usage}"),
            as_json,
        );
    };

    fn emit_json<T: Serialize>(val: &T) -> MigrateCliRun {
        match serde_json::to_string_pretty(val) {
            Ok(s) => MigrateCliRun::ok(s),
            Err(e) => MigrateCliRun::err(1, format!("error serializing report: {e}"), false),
        }
    }

    if is_trovepack_file(&src) {
        return match unpack_trovepack_to_trovelib(
            &src,
            &dst,
            TroveUnpackOptions {
                merge_into_existing: merge_pack,
                dry_run: opts.dry_run,
            },
        ) {
            Ok(report) => {
                if as_json {
                    emit_json(&report)
                } else {
                    MigrateCliRun::ok(format!(
                        "Unpacked trovepack '{}' -> '{}' ({} items, {} folders, {} SHA-256 verified) in {} ms",
                        report.src_path,
                        report.dst_path,
                        report.item_count,
                        report.folder_count,
                        report.sha256_verified,
                        report.elapsed_ms,
                    ))
                }
            }
            Err(err) => MigrateCliRun::err(1, format!("TrovePack unpack failed: {err}"), as_json),
        };
    }

    if is_eaglepack_file(&src) {
        return match import_eaglepack_to_trovelib(&src, &dst, opts) {
            Ok(report) => {
                if as_json {
                    emit_json(&report)
                } else {
                    MigrateCliRun::ok(format!(
                        "Imported eaglepack '{}' -> '{}' ({} items, {} folders, {} tags, {} missing) in {} ms",
                        report.src_path,
                        report.dst_path,
                        report.imported_items,
                        report.folders_created,
                        report.tags_imported,
                        report.missing_files,
                        report.elapsed_ms,
                    ))
                }
            }
            Err(err) => MigrateCliRun::err(1, format!("EaglePack import failed: {err}"), as_json),
        };
    }

    let is_eagle_dir = src.join("metadata.json").is_file() && src.join("images").is_dir();
    let res = if force_inplace || (!is_eagle_dir && src.is_dir()) {
        migrate_inplace_to_trovelib(&src, &dst, state_dir.as_deref(), opts)
    } else {
        migrate_eagle_to_trovelib(&src, &dst, state_dir.as_deref(), opts)
    };

    match res {
        Ok(report) => {
            if as_json {
                emit_json(&report)
            } else {
                MigrateCliRun::ok(format!(
                    "Migrated '{}' -> '{}' ({} items: {} cloned, {} hardlinked, {} copied, {} resumed, {} missing; {} folders, {} tags, {} smart folders) in {} ms",
                    report.src_path,
                    report.dst_path,
                    report.migrated_items,
                    report.cloned_files,
                    report.hardlinked_files,
                    report.copied_files,
                    report.resumed_items,
                    report.missing_files,
                    report.folders_migrated,
                    report.tags_migrated,
                    report.smart_folders_migrated,
                    report.elapsed_ms,
                ))
            }
        }
        Err(err) => MigrateCliRun::err(1, format!("Migration failed: {err}"), as_json),
    }
}

#[cfg(test)]
mod tests;
