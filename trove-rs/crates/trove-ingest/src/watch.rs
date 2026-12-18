//! Single-stream Watch Folder engine:
//! - macOS direct-link `CoreServices` `FSEventStream` (zero extra crates, synchronous ready barrier)
//! - Non-macOS polling fallback
//! - Two-stage `StabilityGate` (excludes `.crdownload`/`.part`/temp suffixes + two consecutive
//!   quiet `(size, mtime_ns)` observations + 250ms batch coalescing)
//! - Persistent deduplication ledger at `<STATE_DIR>/watch-state/<lib_key>.json`
//! - `watch-rules.json` configuration (`importExisting: false` by default, recursive loop guard
//!   rejecting library self/descendant/ancestor directories, `copy`/`move` modes, `preserveSubdirs`,
//!   `autoTags`).

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex, RwLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};
use trove_core::cache::stat_mtime_ns;
use trove_core::platform::{
    canonicalize_best_effort, is_junk_name, norm_path_str, path_is_inside,
    resolve_library_identity_in, stable_library_key_in,
};
use trove_core::{detect_library_mode, Library, LibraryMode};
use trove_store::aux_db::WatchLedgerDb;
use trove_store::{is_default_ignored_name, probe_library, LibraryKind};
use trove_types::norm_ext;
use trove_write::atomic::{atomic_write_json, jload, now_ms, ts_name};
use trove_write::files::import_files_with_lib;
use trove_write::folder::ensure_folder_paths_in_meta;
use trove_write::journal::Journal;

#[cfg(unix)]
use std::os::unix::fs::MetadataExt;

const QUIET_CHECK_INTERVAL: Duration = Duration::from_millis(120);
const REQUIRED_QUIET_CHECKS: u8 = 2;
const BATCH_COALESCE_WINDOW: Duration = Duration::from_millis(250);
const COMPANION_COALESCE_WINDOW: Duration = Duration::from_millis(500);
const MAX_COALESCE_BATCH: usize = 64;
const TICK_INTERVAL: Duration = Duration::from_millis(80);
#[cfg(not(target_os = "macos"))]
const POLL_FALLBACK_INTERVAL: Duration = Duration::from_secs(2);

/// Returns `true` when `path` is a companion-eligible creative format (RAW+JPG+XMP, Live Photo,
/// font family weights, Sprite Atlas JSON, EXR/HDR/PBR/DPX/image-sequence frames, multi-track
/// audio stems, or design sources) that should hold the coalescing window to `500ms` so paired
/// exports land in one compound reconcile batch.
pub fn needs_companion_coalesce_window(path: &Path) -> bool {
    let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
        return false;
    };
    let ext_low = norm_ext(ext);
    if matches!(
        ext_low.as_str(),
        "raw"
            | "cr2"
            | "cr3"
            | "nef"
            | "arw"
            | "dng"
            | "orf"
            | "rw2"
            | "raf"
            | "pef"
            | "iiq"
            | "3fr"
            | "srw"
            | "gpr"
            | "x3f"
            | "xmp"
            | "ttf"
            | "otf"
            | "ttc"
            | "otc"
            | "woff"
            | "woff2"
            | "json"
            | "exr"
            | "hdr"
            | "tga"
            | "dpx"
            | "heic"
            | "heif"
            | "mov"
            | "psd"
            | "psb"
            | "ai"
            | "sketch"
            | "fig"
            | "procreate"
            | "clip"
            | "kra"
            | "gltf"
            | "obj"
            | "mtl"
            | "usd"
            | "usda"
            | "usdc"
            | "wav"
            | "flac"
            | "aiff"
            | "aif"
            | "aifc"
            | "caf"
            | "m4a"
            | "mp3"
            | "ogg"
            | "opus"
            | "alac"
    ) {
        return true;
    }
    // P3 numbered image sequences (`render_0001.png`, `shot.0120.jpg`) also get the 500ms window
    // while plain single raster images (`single.png`) keep the snappy 250ms window.
    if matches!(ext_low.as_str(), "png" | "jpg" | "jpeg" | "tif" | "tiff" | "webp") {
        if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
            if trove_store::compound::parse_sequence_stem(stem).is_some() {
                return true;
            }
        }
    }
    false
}

const TEMP_SUFFIXES: &[&str] = &[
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WatchMode {
    Copy,
    Move,
}

impl Default for WatchMode {
    fn default() -> Self {
        WatchMode::Copy
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchRule {
    pub id: String,
    pub dir: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub mode: WatchMode,
    #[serde(default, rename = "folderId", alias = "folder_id")]
    pub folder_id: Option<String>,
    #[serde(default, rename = "preserveSubdirs", alias = "preserve_subdirs")]
    pub preserve_subdirs: bool,
    #[serde(default, rename = "autoTags", alias = "tags", alias = "auto_tags")]
    pub auto_tags: Vec<String>,
    #[serde(default, rename = "importExisting", alias = "import_existing")]
    pub import_existing: bool,
    /// Optional owning library key (`TrovePaths.libraryKey` / `stable_library_key_in`, e.g. `lib_<16hex>`).
    /// `None` preserves backward compatibility with legacy global `watch-rules.json` entries.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        rename = "libraryId",
        alias = "library_id",
        alias = "libraryKey",
        alias = "library_key"
    )]
    pub library_id: Option<String>,
}

impl WatchRule {
    /// Returns `true` when this rule belongs to `current_library_id` (or is an unscoped legacy rule).
    pub fn matches_library_id(&self, current_library_id: Option<&str>) -> bool {
        let Some(owner) = self
            .library_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return true;
        };
        current_library_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .is_some_and(|cur| cur == owner)
    }
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct WatchConfig {
    #[serde(default)]
    pub enabled: bool,
    /// Optional per-library watch enable toggle keyed by `stable_library_key` (`lib_<16hex>`).
    #[serde(
        default,
        skip_serializing_if = "BTreeMap::is_empty",
        rename = "enabledByLibraryKey",
        alias = "enabledByLibraryId",
        alias = "enabled_by_library_key",
        alias = "enabled_by_library_id"
    )]
    pub enabled_by_library_key: BTreeMap<String, bool>,
    #[serde(default, rename = "collectDefaultFolderId", alias = "defaultFolderId")]
    pub collect_default_folder_id: Option<String>,
    #[serde(default, rename = "collectDefaultTags", alias = "defaultTags")]
    pub collect_default_tags: Vec<String>,
    #[serde(default)]
    pub rules: Vec<WatchRule>,
    /// Optional per-library rule map preserved losslessly if persisted by external callers.
    #[serde(
        default,
        skip_serializing_if = "BTreeMap::is_empty",
        rename = "rulesByLibraryKey",
        alias = "rulesByLibraryId",
        alias = "rules_by_library_key",
        alias = "rules_by_library_id"
    )]
    pub rules_by_library_key: BTreeMap<String, Vec<WatchRule>>,
}

/// Check whether a filename is an in-progress temporary download / junk / unsupported file.
/// Allows valid iCloud Drive `.icloud` placeholders (`parse_icloud_placeholder_name`) through
/// so cloud hydration/eviction events remain observable.
pub fn is_excluded_temp_or_junk(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
        return true;
    };
    if trove_core::platform::parse_icloud_placeholder_name(name).is_some() {
        return false;
    }
    if name.is_empty() || name.starts_with('.') || name.ends_with('~') || is_junk_name(name) {
        return true;
    }
    let low = name.to_ascii_lowercase();
    for suf in TEMP_SUFFIXES {
        if low.ends_with(suf) {
            return true;
        }
    }
    false
}

/// Import extensions recognized by the unified `trove_types` SSoT (including 3D and creative formats).
/// Skips cloud-evicted (`SF_DATALESS`) files until hydrated so watch-folder imports do not trigger
/// background download storms.
pub fn is_supported_watch_file(path: &Path) -> bool {
    if is_excluded_temp_or_junk(path) {
        return false;
    }
    if trove_core::platform::is_file_dataless(path) {
        return false;
    }
    let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
        return false;
    };
    let n = norm_ext(ext);
    if n.is_empty() {
        return false;
    }
    n == "dpx" || trove_types::is_supported_creative_ext(&n)
}

/// Validate that a watch directory is an existing absolute directory and does NOT overlap
/// with the bound library (neither equal, nor inside library, nor an ancestor of library).
pub fn validate_watch_dir(dir: &str, lib_path: Option<&Path>) -> Result<PathBuf, String> {
    let trimmed = dir.trim();
    if trimmed.is_empty() {
        return Err("监视目录不能为空".into());
    }
    let p = PathBuf::from(trimmed);
    if !p.is_absolute() {
        return Err(format!("监视目录必须是绝对路径：{trimmed}"));
    }
    if !p.is_dir() {
        return Err(format!("监视目录不存在或不是目录：{trimmed}"));
    }
    let canon = canonicalize_best_effort(&p);
    if let Some(lib) = lib_path {
        if path_is_inside(&canon, lib) {
            return Err(format!(
                "拒绝递归监视：目录位于当前资源库内或等于资源库自身（{}）",
                canon.display()
            ));
        }
        if path_is_inside(lib, &canon) {
            return Err(format!(
                "拒绝递归监视：目录是当前资源库的祖先目录（{}）",
                canon.display()
            ));
        }
    }
    Ok(canon)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileFingerprint {
    pub dev: u64,
    pub ino: u64,
    pub size: u64,
    pub mtime_ns: i128,
}

fn stat_fingerprint(path: &Path) -> Option<FileFingerprint> {
    let md = fs::metadata(path).ok()?;
    if !md.is_file() {
        return None;
    }
    #[cfg(unix)]
    let (dev, ino) = (md.dev(), md.ino());
    #[cfg(not(unix))]
    let (dev, ino) = (0u64, 0u64);
    Some(FileFingerprint {
        dev,
        ino,
        size: md.len(),
        mtime_ns: stat_mtime_ns(&md),
    })
}

const WATCH_LEDGER_MAX_ENTRIES: usize = 200_000;

/// Persistent dedup ledger stored in SQLite WAL at `<STATE_DIR>/watch-state/<lib_key>.sqlite`
/// with smooth LRU eviction (seamless one-time migration from legacy `.json`).
#[derive(Default, Serialize, Deserialize)]
pub struct WatchLedger {
    #[serde(default = "default_ledger_version")]
    pub version: u32,
    /// In-memory cache of normalized absolute path -> last seen `(dev, ino, size, mtime_ns)`.
    #[serde(default)]
    pub entries: HashMap<String, FileFingerprint>,
    /// In-memory set of `"dev:ino:size:mtime_ns"` fingerprints.
    #[serde(default)]
    pub fingerprints: HashSet<String>,
    #[serde(skip)]
    db: Option<WatchLedgerDb>,
    #[serde(skip)]
    pending_db_rows: Vec<(String, u64, i64)>,
}

impl std::fmt::Debug for WatchLedger {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WatchLedger")
            .field("version", &self.version)
            .field("entries_len", &self.entries.len())
            .field("has_db", &self.db.is_some())
            .finish()
    }
}

fn default_ledger_version() -> u32 {
    2
}

impl WatchLedger {
    fn fp_key(fp: &FileFingerprint) -> String {
        format!("fp:{}:{}:{}:{}", fp.dev, fp.ino, fp.size, fp.mtime_ns)
    }

    fn sqlite_path_for(path: &Path) -> PathBuf {
        if path
            .extension()
            .and_then(|s| s.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("sqlite"))
        {
            path.to_path_buf()
        } else {
            path.with_extension("sqlite")
        }
    }

    pub fn load(path: &Path) -> Self {
        let db_path = Self::sqlite_path_for(path);
        let mut db = WatchLedgerDb::open(&db_path).ok();

        // Seamless one-time import from legacy `.json` ledger if SQLite is empty
        if let Some(ref mut conn) = db {
            if conn.count().unwrap_or(0) == 0 && path != db_path && path.is_file() {
                if let Ok(raw) = fs::read_to_string(path) {
                    if let Ok(legacy) = serde_json::from_str::<Self>(&raw) {
                        let mut rows = Vec::with_capacity(legacy.entries.len() * 2);
                        for (p, fp) in &legacy.entries {
                            let mt = fp.mtime_ns.clamp(0, i64::MAX as i128) as i64;
                            rows.push((p.clone(), fp.size, mt));
                            if fp.ino != 0 {
                                rows.push((Self::fp_key(fp), fp.size, mt));
                            }
                        }
                        let _ = conn.record_batch(&rows, WATCH_LEDGER_MAX_ENTRIES);
                    }
                }
            }
        }

        if db.is_some() {
            return Self {
                version: 2,
                entries: HashMap::new(),
                fingerprints: HashSet::new(),
                db,
                pending_db_rows: Vec::new(),
            };
        }

        // Fallback if SQLite cannot be opened
        if !path.is_file() {
            return Self::default();
        }
        fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str::<Self>(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&mut self, path: &Path) {
        if self.db.is_none() {
            let db_path = Self::sqlite_path_for(path);
            if let Ok(conn) = WatchLedgerDb::open(&db_path) {
                self.db = Some(conn);
                if !self.entries.is_empty() {
                    for (p, fp) in &self.entries {
                        let mt = fp.mtime_ns.clamp(0, i64::MAX as i128) as i64;
                        self.pending_db_rows.push((p.clone(), fp.size, mt));
                        if fp.ino != 0 {
                            self.pending_db_rows.push((Self::fp_key(fp), fp.size, mt));
                        }
                    }
                }
            }
        }
        if let Some(ref mut conn) = self.db {
            if !self.pending_db_rows.is_empty() {
                let batch = std::mem::take(&mut self.pending_db_rows);
                let _ = conn.record_batch(&batch, WATCH_LEDGER_MAX_ENTRIES);
            }
            return;
        }
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(v) = serde_json::to_value(&*self) {
            let _ = atomic_write_json(&v, path);
        }
    }

    pub fn is_seen(&self, norm_path: &str, fp: &FileFingerprint) -> bool {
        if let Some(prev) = self.entries.get(norm_path) {
            if prev.size == fp.size && prev.mtime_ns == fp.mtime_ns {
                return true;
            }
        }
        let fpk = if fp.ino != 0 { Some(Self::fp_key(fp)) } else { None };
        if let Some(ref k) = fpk {
            if self.fingerprints.contains(k) {
                return true;
            }
        }
        if let Some(ref conn) = self.db {
            let mt = fp.mtime_ns.clamp(0, i64::MAX as i128) as i64;
            if conn.contains(norm_path, fp.size, mt).unwrap_or(false) {
                return true;
            }
            if let Some(ref k) = fpk {
                if conn.contains(k, fp.size, mt).unwrap_or(false) {
                    return true;
                }
            }
        }
        false
    }

    pub fn record(&mut self, norm_path: String, fp: FileFingerprint) {
        let mt = fp.mtime_ns.clamp(0, i64::MAX as i128) as i64;
        if fp.ino != 0 {
            let fpk = Self::fp_key(&fp);
            self.pending_db_rows.push((fpk.clone(), fp.size, mt));
            self.fingerprints.insert(fpk);
        }
        self.pending_db_rows.push((norm_path.clone(), fp.size, mt));
        self.entries.insert(norm_path, fp);

        // Flush batch to SQLite WAL periodically and cap hot RAM map smoothly (no 200k full wipe!).
        if self.pending_db_rows.len() >= 512 {
            if let Some(ref mut conn) = self.db {
                let batch = std::mem::take(&mut self.pending_db_rows);
                let _ = conn.record_batch(&batch, WATCH_LEDGER_MAX_ENTRIES);
            }
        }
        if self.entries.len() > 16_384 && self.db.is_some() {
            // Authoritative state is in SQLite WAL (LRU-bounded at 200k); trim hot RAM shadow cache.
            self.entries.clear();
            self.fingerprints.clear();
        } else if self.entries.len() > WATCH_LEDGER_MAX_ENTRIES {
            // Pure in-memory fallback without DB: evict oldest 10% by mtime instead of full clear.
            let mut by_mt: Vec<(i128, String)> = self
                .entries
                .iter()
                .map(|(k, v)| (v.mtime_ns, k.clone()))
                .collect();
            by_mt.sort_unstable_by_key(|(m, _)| *m);
            let drop_n = (self.entries.len() / 10).max(1);
            for (_, k) in by_mt.into_iter().take(drop_n) {
                if let Some(old) = self.entries.remove(&k) {
                    if old.ino != 0 {
                        self.fingerprints.remove(&Self::fp_key(&old));
                    }
                }
            }
        }
    }
}

/// Shared quiet-file settling tracker used by both `StabilityGate` and `InPlaceDebounceQueue`.
#[derive(Debug, Clone)]
struct SettlingState {
    size: u64,
    mtime_ns: i128,
    last_checked: Instant,
    quiet_checks: u8,
    ready_since: Option<Instant>,
}

enum SettlePoll {
    Ready(FileFingerprint, Instant),
    ReadyCached(Instant),
    StillSettling,
    Missing,
}

impl SettlingState {
    fn new(fp: &FileFingerprint, now: Instant) -> Self {
        Self {
            size: fp.size,
            mtime_ns: fp.mtime_ns,
            last_checked: now,
            quiet_checks: 0,
            ready_since: None,
        }
    }

    fn reset_if_changed(&mut self, fp: &FileFingerprint, now: Instant) {
        if self.size != fp.size || self.mtime_ns != fp.mtime_ns {
            self.size = fp.size;
            self.mtime_ns = fp.mtime_ns;
            self.quiet_checks = 0;
            self.ready_since = None;
            self.last_checked = now;
        }
    }

    /// Advance one quiet-check tick. When `restat_cached_ready` is true, re-verifies fingerprint
    /// before reporting an already-ready entry within `QUIET_CHECK_INTERVAL` (used by `StabilityGate`).
    fn poll(&mut self, path: &Path, now: Instant, restat_cached_ready: bool) -> SettlePoll {
        if now.duration_since(self.last_checked) < QUIET_CHECK_INTERVAL {
            if let Some(rs) = self.ready_since {
                if !restat_cached_ready {
                    return SettlePoll::ReadyCached(rs);
                }
                if let Some(fp) = stat_fingerprint(path) {
                    if fp.size == self.size && fp.mtime_ns == self.mtime_ns {
                        return SettlePoll::Ready(fp, rs);
                    }
                }
            }
            return SettlePoll::StillSettling;
        }
        self.last_checked = now;
        let Some(fp) = stat_fingerprint(path) else {
            return SettlePoll::Missing;
        };
        if fp.size != self.size || fp.mtime_ns != self.mtime_ns {
            self.size = fp.size;
            self.mtime_ns = fp.mtime_ns;
            self.quiet_checks = 0;
            self.ready_since = None;
            SettlePoll::StillSettling
        } else {
            self.quiet_checks = self.quiet_checks.saturating_add(1);
            if self.quiet_checks >= REQUIRED_QUIET_CHECKS {
                let rs = *self.ready_since.get_or_insert(now);
                SettlePoll::Ready(fp, rs)
            } else {
                SettlePoll::StillSettling
            }
        }
    }
}

#[derive(Debug, Clone)]
struct PendingEntry {
    rule_id: String,
    settling: SettlingState,
}

/// Two-stage debounce & batch coalescing gate.
#[derive(Debug, Default)]
pub struct StabilityGate {
    pending: HashMap<PathBuf, PendingEntry>,
}

impl StabilityGate {
    pub fn new() -> Self {
        Self {
            pending: HashMap::new(),
        }
    }

    pub fn pending_count(&self) -> usize {
        self.pending.len()
    }

    pub fn clear(&mut self) {
        self.pending.clear();
    }

    pub fn observe(&mut self, rule_id: &str, path: PathBuf, now: Instant) {
        if !is_supported_watch_file(&path) {
            self.pending.remove(&path);
            return;
        }
        let Some(fp) = stat_fingerprint(&path) else {
            self.pending.remove(&path);
            return;
        };
        match self.pending.get_mut(&path) {
            Some(entry) => {
                entry.settling.reset_if_changed(&fp, now);
                entry.rule_id = rule_id.to_string();
            }
            None => {
                self.pending.insert(
                    path,
                    PendingEntry {
                        rule_id: rule_id.to_string(),
                        settling: SettlingState::new(&fp, now),
                    },
                );
            }
        }
    }

    /// Poll all pending items; returns coalesced ready batches `(rule_id -> Vec<(PathBuf, FileFingerprint)>)`.
    pub fn poll_ready(&mut self, now: Instant) -> BTreeMap<String, Vec<(PathBuf, FileFingerprint)>> {
        let mut to_remove = Vec::new();
        let mut ready_by_rule: BTreeMap<String, Vec<(PathBuf, FileFingerprint, Instant)>> =
            BTreeMap::new();

        for (p, entry) in self.pending.iter_mut() {
            if !is_supported_watch_file(p) {
                to_remove.push(p.clone());
                continue;
            }
            match entry.settling.poll(p, now, true) {
                SettlePoll::Ready(fp, rs) => {
                    ready_by_rule
                        .entry(entry.rule_id.clone())
                        .or_default()
                        .push((p.clone(), fp, rs));
                }
                SettlePoll::Missing => to_remove.push(p.clone()),
                SettlePoll::ReadyCached(_) | SettlePoll::StillSettling => {}
            }
        }

        for p in to_remove {
            self.pending.remove(&p);
        }

        let mut flush: BTreeMap<String, Vec<(PathBuf, FileFingerprint)>> = BTreeMap::new();
        for (rule_id, items) in ready_by_rule {
            // Flush a rule's ready items once the coalescing window has elapsed since the latest
            // item became ready (or batch hit MAX_COALESCE_BATCH, or oldest waited > 1.5s).
            let latest_ready = items.iter().map(|x| x.2).max().unwrap_or(now);
            let oldest_ready = items.iter().map(|x| x.2).min().unwrap_or(now);
            let effective_window = if items.iter().any(|(p, _, _)| needs_companion_coalesce_window(p)) {
                COMPANION_COALESCE_WINDOW
            } else {
                BATCH_COALESCE_WINDOW
            };
            let window_done = now.duration_since(latest_ready) >= effective_window
                || items.len() >= MAX_COALESCE_BATCH
                || now.duration_since(oldest_ready) >= Duration::from_millis(1500);
            if window_done {
                let mut vec = Vec::with_capacity(items.len());
                for (p, fp, _) in items {
                    self.pending.remove(&p);
                    vec.push((p, fp));
                }
                vec.sort_by(|a, b| a.0.cmp(&b.0));
                flush.insert(rule_id, vec);
            }
        }
        flush
    }
}

/// Two-stage debounce & coalescing queue dedicated to `LibraryMode::InPlace` root watching.
/// Shares `StabilityGate` timing constants (`QUIET_CHECK_INTERVAL`, `REQUIRED_QUIET_CHECKS`,
/// `BATCH_COALESCE_WINDOW`) while preserving deleted/moved-away paths so L1/L2 move tracking
/// observes both source and destination in the same reconcile batch.
#[derive(Debug)]
struct InPlaceDebounceQueue {
    root_dir: PathBuf,
    entries: HashMap<PathBuf, InPlacePending>,
    pending_full_scan: bool,
    full_scan_requested_at: Option<Instant>,
}

#[derive(Debug, Clone)]
enum InPlacePending {
    SettlingFile(SettlingState),
    ReadyImmediate { ready_since: Instant },
}

impl InPlaceDebounceQueue {
    fn new(root_dir: PathBuf) -> Self {
        Self {
            root_dir,
            entries: HashMap::new(),
            pending_full_scan: false,
            full_scan_requested_at: None,
        }
    }

    fn pending_count(&self) -> usize {
        self.entries.len() + if self.pending_full_scan { 1 } else { 0 }
    }

    fn is_ignored_inplace_event(&self, path: &Path) -> bool {
        let Ok(rel) = path.strip_prefix(&self.root_dir) else {
            return false;
        };
        if rel.as_os_str().is_empty() {
            return false;
        }
        let comps: Vec<&std::ffi::OsStr> = rel
            .components()
            .filter_map(|c| match c {
                std::path::Component::Normal(seg) => Some(seg),
                _ => None,
            })
            .collect();
        for (idx, seg) in comps.iter().enumerate() {
            if let Some(s) = seg.to_str() {
                let is_leaf = idx + 1 == comps.len();
                if is_leaf && trove_core::platform::parse_icloud_placeholder_name(s).is_some() {
                    continue;
                }
                if is_default_ignored_name(s) {
                    return true;
                }
            }
        }
        false
    }

    fn request_full_scan(&mut self, now: Instant) {
        self.pending_full_scan = true;
        self.full_scan_requested_at.get_or_insert(now);
    }

    /// Resolve primary asset sibling path(s) for an `.xmp` sidecar change event
    /// (`photo.cr3.xmp` -> `photo.cr3`; `photo.xmp` -> any supported sibling `photo.<ext>`).
    fn resolve_xmp_sibling_assets(xmp_path: &Path) -> Vec<PathBuf> {
        let mut out = Vec::new();
        let Some(parent) = xmp_path.parent() else {
            return out;
        };
        let Some(stem_os) = xmp_path.file_stem().and_then(|s| s.to_str()) else {
            return out;
        };
        // Case 1: `foo.ext.xmp` -> direct sibling `foo.ext`
        let direct = parent.join(stem_os);
        if direct.is_file() {
            let ext_l = direct
                .extension()
                .and_then(|s| s.to_str())
                .map(norm_ext)
                .unwrap_or_default();
            if trove_store::is_supported_inplace_ext(&ext_l) {
                out.push(direct);
                return out;
            }
        }
        // Case 2: `foo.xmp` -> scan parent directory for matching stem `foo.<supported_ext>`
        let stem_low = stem_os.to_lowercase();
        if let Ok(rd) = fs::read_dir(parent) {
            for e in rd.flatten() {
                let p = e.path();
                if p == xmp_path || !p.is_file() {
                    continue;
                }
                let p_ext = p
                    .extension()
                    .and_then(|s| s.to_str())
                    .map(norm_ext)
                    .unwrap_or_default();
                if p_ext == "xmp" || !trove_store::is_supported_inplace_ext(&p_ext) {
                    continue;
                }
                if p.file_stem()
                    .and_then(|s| s.to_str())
                    .is_some_and(|st| st.to_lowercase() == stem_low)
                {
                    out.push(p);
                }
            }
        }
        out
    }

    fn observe(&mut self, path: PathBuf, now: Instant) {
        if self.is_ignored_inplace_event(&path) {
            self.entries.remove(&path);
            return;
        }
        // Handle `.xmp` sidecar modifications/deletions by scheduling sibling primary asset re-parse!
        let ext_lower_raw = path
            .extension()
            .and_then(|s| s.to_str())
            .map(norm_ext)
            .unwrap_or_default();
        if ext_lower_raw == "xmp" {
            let siblings = Self::resolve_xmp_sibling_assets(&path);
            for sib in siblings {
                self.entries
                    .insert(sib, InPlacePending::ReadyImmediate { ready_since: now });
            }
            return;
        }
        if let Some(fp) = stat_fingerprint(&path) {
            if !trove_store::is_supported_inplace_ext(&ext_lower_raw) {
                self.entries.remove(&path);
                return;
            }
            match self.entries.get_mut(&path) {
                Some(InPlacePending::SettlingFile(s)) => s.reset_if_changed(&fp, now),
                _ => {
                    self.entries
                        .insert(path, InPlacePending::SettlingFile(SettlingState::new(&fp, now)));
                }
            }
        } else {
            // Disappeared file (deleted/moved away) or directory event -> ready after coalesce window
            self.entries
                .insert(path, InPlacePending::ReadyImmediate { ready_since: now });
        }
    }

    fn poll_ready(&mut self, now: Instant) -> Option<(Vec<PathBuf>, bool)> {
        if self.entries.is_empty() && !self.pending_full_scan {
            return None;
        }

        let mut still_settling = false;
        let mut ready_times: Vec<Instant> = Vec::with_capacity(self.entries.len());

        for (p, state) in self.entries.iter_mut() {
            match state {
                InPlacePending::ReadyImmediate { ready_since } => {
                    ready_times.push(*ready_since);
                }
                InPlacePending::SettlingFile(settling) => match settling.poll(p, now, false) {
                    SettlePoll::Ready(_, rs) | SettlePoll::ReadyCached(rs) => {
                        ready_times.push(rs);
                    }
                    SettlePoll::StillSettling => still_settling = true,
                    SettlePoll::Missing => {
                        // File disappeared while settling -> transition to ReadyImmediate
                        *state = InPlacePending::ReadyImmediate { ready_since: now };
                        ready_times.push(now);
                    }
                },
            }
        }

        if let Some(fs_at) = self.full_scan_requested_at {
            ready_times.push(fs_at);
        }
        if ready_times.is_empty() {
            return None;
        }

        let oldest = ready_times.iter().copied().min().unwrap_or(now);
        let latest = ready_times.iter().copied().max().unwrap_or(now);
        let timed_out = now.duration_since(oldest) >= Duration::from_millis(1500);

        // Hold flush while a companion file in the same rename/copy batch is still settling
        // unless the 1.5s ceiling is reached.
        if still_settling && !timed_out {
            return None;
        }

        let effective_window = if self.entries.keys().any(|p| needs_companion_coalesce_window(p)) {
            COMPANION_COALESCE_WINDOW
        } else {
            BATCH_COALESCE_WINDOW
        };
        let window_done = now.duration_since(latest) >= effective_window
            || ready_times.len() >= MAX_COALESCE_BATCH
            || timed_out;
        if !window_done {
            return None;
        }

        let full_scan = self.pending_full_scan;
        self.pending_full_scan = false;
        self.full_scan_requested_at = None;

        let mut flushed = Vec::with_capacity(self.entries.len());
        let mut keep = HashMap::new();
        for (p, st) in self.entries.drain() {
            match st {
                InPlacePending::ReadyImmediate { .. } => flushed.push(p),
                InPlacePending::SettlingFile(SettlingState {
                    ready_since: Some(_),
                    ..
                }) => flushed.push(p),
                other => {
                    keep.insert(p, other);
                }
            }
        }
        self.entries = keep;
        flushed.sort();
        flushed.dedup();
        if flushed.is_empty() && !full_scan {
            return None;
        }
        Some((flushed, full_scan))
    }
}

/// Batch of stabilized files ready for import under a single `WatchRule`.
#[derive(Debug, Clone)]
pub struct WatchImportBatch {
    pub rule: WatchRule,
    pub files: Vec<PathBuf>,
}

/// Callback invoked by the watch engine when a stabilized batch is ready to be imported,
/// or when stabilized filesystem changes occur inside a bound `LibraryMode::InPlace` root.
/// Returns `Ok(failed_paths)` where any path NOT in `failed_paths` is marked seen in the ledger.
pub trait WatchBatchHandler: Send + Sync + 'static {
    fn on_stable_batch(&self, batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String>;
    fn on_error(&self, rule_id: &str, dir: &str, message: &str);

    /// Called when stabilized filesystem changes occur inside a bound `LibraryMode::InPlace` root.
    /// `changed_paths` contains coalesced absolute paths (creations, edits, moves, deletions);
    /// `full_scan` is `true` on manual `scan_now()` or FSEvents `MustScanSubDirs`/`RootChanged`.
    fn on_inplace_changes(
        &self,
        _root_dir: &Path,
        _changed_paths: Vec<PathBuf>,
        _full_scan: bool,
    ) -> Result<usize, String> {
        Ok(0)
    }
}

#[derive(Debug, Clone, Default)]
pub struct WatchRuntimeStatus {
    pub enabled: bool,
    pub running: bool,
    pub backend: &'static str,
    pub rules_count: usize,
    pub active_rules: usize,
    pub pending_files: usize,
    pub last_scan_at: Option<i64>,
    pub last_imported: usize,
    pub last_error: Option<String>,
    pub inplace_watching: bool,
    pub inplace_root: Option<String>,
    pub config: WatchConfig,
}

enum EngineCmd {
    EventBatch {
        paths: Vec<PathBuf>,
        rescan_dirs: Vec<PathBuf>,
    },
    ScanNow,
    Stop,
}

struct ActiveStream {
    stop_flag: Arc<AtomicBool>,
    #[cfg(target_os = "macos")]
    run_loop: Arc<Mutex<Option<usize>>>,
    thread: Option<JoinHandle<()>>,
}

impl ActiveStream {
    fn stop(&mut self) {
        self.stop_flag.store(true, Ordering::Release);
        #[cfg(target_os = "macos")]
        {
            if let Some(ptr_val) = *self.run_loop.lock().unwrap_or_else(|e| e.into_inner()) {
                unsafe {
                    macos_fsevents::CFRunLoopStop(ptr_val as *mut std::ffi::c_void);
                }
            }
        }
        if let Some(h) = self.thread.take() {
            let _ = h.join();
        }
    }
}

impl Drop for ActiveStream {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(target_os = "macos")]
mod macos_fsevents {
    use super::*;
    use std::ffi::{c_void, CStr};
    use std::os::raw::c_char;

    pub type CFAllocatorRef = *const c_void;
    pub type CFArrayRef = *const c_void;
    pub type CFStringRef = *const c_void;
    pub type CFRunLoopRef = *mut c_void;
    pub type FSEventStreamRef = *mut c_void;
    pub type FSEventStreamEventId = u64;
    pub type FSEventStreamCreateFlags = u32;
    pub type FSEventStreamEventFlags = u32;
    pub type CFTimeInterval = f64;
    pub type CFIndex = isize;

    pub const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    pub const K_FS_EVENT_STREAM_EVENT_ID_SINCE_NOW: u64 = u64::MAX;
    pub const K_FS_EVENT_STREAM_CREATE_FLAG_NO_DEFER: u32 = 0x0000_0002;
    pub const K_FS_EVENT_STREAM_CREATE_FLAG_WATCH_ROOT: u32 = 0x0000_0004;
    pub const K_FS_EVENT_STREAM_CREATE_FLAG_FILE_EVENTS: u32 = 0x0000_0010;
    pub const K_FS_EVENT_STREAM_EVENT_FLAG_MUST_SCAN_SUBDIRS: u32 = 0x0000_0001;
    pub const K_FS_EVENT_STREAM_EVENT_FLAG_USER_DROPPED: u32 = 0x0000_0002;
    pub const K_FS_EVENT_STREAM_EVENT_FLAG_KERNEL_DROPPED: u32 = 0x0000_0004;
    pub const K_FS_EVENT_STREAM_EVENT_FLAG_ROOT_CHANGED: u32 = 0x0000_0020;

    #[repr(C)]
    pub struct FSEventStreamContext {
        pub version: CFIndex,
        pub info: *mut c_void,
        pub retain: Option<extern "C" fn(*const c_void) -> *const c_void>,
        pub release: Option<extern "C" fn(*const c_void)>,
        pub copy_description: Option<extern "C" fn(*const c_void) -> CFStringRef>,
    }

    pub type FSEventStreamCallback = extern "C" fn(
        stream_ref: FSEventStreamRef,
        client_callback_info: *mut c_void,
        num_events: usize,
        event_paths: *mut c_void,
        event_flags: *const FSEventStreamEventFlags,
        event_ids: *const FSEventStreamEventId,
    );

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        pub static kCFRunLoopDefaultMode: CFStringRef;
        pub static kCFTypeArrayCallBacks: c_void;
        pub fn CFStringCreateWithBytes(
            alloc: CFAllocatorRef,
            bytes: *const u8,
            num_bytes: CFIndex,
            encoding: u32,
            is_external_representation: u8,
        ) -> CFStringRef;
        pub fn CFArrayCreate(
            alloc: CFAllocatorRef,
            values: *const *const c_void,
            num_values: CFIndex,
            call_backs: *const c_void,
        ) -> CFArrayRef;
        pub fn CFRetain(cf: *const c_void) -> *const c_void;
        pub fn CFRelease(cf: *const c_void);
        pub fn CFRunLoopGetCurrent() -> CFRunLoopRef;
        pub fn CFRunLoopRunInMode(mode: CFStringRef, seconds: CFTimeInterval, return_after_source_handled: u8) -> i32;
        pub fn CFRunLoopStop(rl: CFRunLoopRef);
    }

    #[link(name = "CoreServices", kind = "framework")]
    extern "C" {
        pub fn FSEventStreamCreate(
            allocator: CFAllocatorRef,
            callback: FSEventStreamCallback,
            context: *mut FSEventStreamContext,
            paths_to_watch: CFArrayRef,
            since_when: FSEventStreamEventId,
            latency: CFTimeInterval,
            flags: FSEventStreamCreateFlags,
        ) -> FSEventStreamRef;
        pub fn FSEventStreamScheduleWithRunLoop(
            stream_ref: FSEventStreamRef,
            run_loop: CFRunLoopRef,
            run_loop_mode: CFStringRef,
        );
        pub fn FSEventStreamStart(stream_ref: FSEventStreamRef) -> u8;
        pub fn FSEventStreamStop(stream_ref: FSEventStreamRef);
        pub fn FSEventStreamInvalidate(stream_ref: FSEventStreamRef);
        pub fn FSEventStreamRelease(stream_ref: FSEventStreamRef);
    }

    struct CallbackBox {
        tx: mpsc::Sender<EngineCmd>,
    }

    extern "C" fn fsevents_cb(
        _stream: FSEventStreamRef,
        info: *mut c_void,
        num_events: usize,
        event_paths: *mut c_void,
        event_flags: *const FSEventStreamEventFlags,
        _event_ids: *const FSEventStreamEventId,
    ) {
        if info.is_null() || event_paths.is_null() || num_events == 0 {
            return;
        }
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let cb_box = unsafe { &*(info as *const CallbackBox) };
            let c_paths = unsafe {
                std::slice::from_raw_parts(event_paths as *const *const c_char, num_events)
            };
            let flags_slice = if !event_flags.is_null() {
                Some(unsafe { std::slice::from_raw_parts(event_flags, num_events) })
            } else {
                None
            };
            const FULL_RESCAN_MASK: u32 = K_FS_EVENT_STREAM_EVENT_FLAG_MUST_SCAN_SUBDIRS
                | K_FS_EVENT_STREAM_EVENT_FLAG_USER_DROPPED
                | K_FS_EVENT_STREAM_EVENT_FLAG_KERNEL_DROPPED
                | K_FS_EVENT_STREAM_EVENT_FLAG_ROOT_CHANGED;

            let mut paths = Vec::with_capacity(num_events);
            let mut rescan_dirs = Vec::new();
            for (idx, &p_ptr) in c_paths.iter().enumerate() {
                if !p_ptr.is_null() {
                    if let Ok(s) = unsafe { CStr::from_ptr(p_ptr) }.to_str() {
                        let pb = PathBuf::from(s);
                        if let Some(fs) = flags_slice {
                            if (fs[idx] & FULL_RESCAN_MASK) != 0 {
                                rescan_dirs.push(pb.clone());
                            }
                        }
                        paths.push(pb);
                    }
                }
            }
            if !paths.is_empty() || !rescan_dirs.is_empty() {
                let _ = cb_box.tx.send(EngineCmd::EventBatch { paths, rescan_dirs });
            }
        }));
    }

    pub fn spawn_stream(
        dirs: Vec<PathBuf>,
        tx: mpsc::Sender<EngineCmd>,
    ) -> Result<ActiveStream, String> {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let run_loop_slot: Arc<Mutex<Option<usize>>> = Arc::new(Mutex::new(None));
        let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), String>>(1);

        let stop_c = stop_flag.clone();
        let rl_c = run_loop_slot.clone();

        let handle = thread::Builder::new()
            .name("trove-fsevents".into())
            .spawn(move || unsafe {
                let mut cf_strs: Vec<CFStringRef> = Vec::with_capacity(dirs.len());
                for d in &dirs {
                    let s = d.to_string_lossy();
                    let bytes = s.as_bytes();
                    let cf_s = CFStringCreateWithBytes(
                        std::ptr::null(),
                        bytes.as_ptr(),
                        bytes.len() as CFIndex,
                        K_CF_STRING_ENCODING_UTF8,
                        0,
                    );
                    if !cf_s.is_null() {
                        cf_strs.push(cf_s);
                    }
                }
                if cf_strs.is_empty() {
                    let _ = ready_tx.send(Err("无有效监视目录".into()));
                    return;
                }
                let cf_arr = CFArrayCreate(
                    std::ptr::null(),
                    cf_strs.as_ptr() as *const *const c_void,
                    cf_strs.len() as CFIndex,
                    &kCFTypeArrayCallBacks as *const c_void,
                );
                for cf_s in cf_strs {
                    CFRelease(cf_s);
                }
                if cf_arr.is_null() {
                    let _ = ready_tx.send(Err("CFArrayCreate 失败".into()));
                    return;
                }

                let cb_box = Box::new(CallbackBox { tx });
                let cb_ptr = Box::into_raw(cb_box);
                let mut ctx = FSEventStreamContext {
                    version: 0,
                    info: cb_ptr as *mut c_void,
                    retain: None,
                    release: None,
                    copy_description: None,
                };
                let flags = K_FS_EVENT_STREAM_CREATE_FLAG_NO_DEFER
                    | K_FS_EVENT_STREAM_CREATE_FLAG_WATCH_ROOT
                    | K_FS_EVENT_STREAM_CREATE_FLAG_FILE_EVENTS;
                let stream = FSEventStreamCreate(
                    std::ptr::null(),
                    fsevents_cb,
                    &mut ctx,
                    cf_arr,
                    K_FS_EVENT_STREAM_EVENT_ID_SINCE_NOW,
                    0.15,
                    flags,
                );
                CFRelease(cf_arr);
                if stream.is_null() {
                    drop(Box::from_raw(cb_ptr));
                    let _ = ready_tx.send(Err("FSEventStreamCreate 失败".into()));
                    return;
                }

                let rl = CFRunLoopGetCurrent();
                CFRetain(rl as *const c_void);
                {
                    let mut g = rl_c.lock().unwrap_or_else(|e| e.into_inner());
                    *g = Some(rl as usize);
                }
                FSEventStreamScheduleWithRunLoop(stream, rl, kCFRunLoopDefaultMode);
                let started = FSEventStreamStart(stream) != 0;
                if !started {
                    {
                        let mut g = rl_c.lock().unwrap_or_else(|e| e.into_inner());
                        *g = None;
                    }
                    FSEventStreamInvalidate(stream);
                    FSEventStreamRelease(stream);
                    CFRelease(rl as *const c_void);
                    drop(Box::from_raw(cb_ptr));
                    let _ = ready_tx.send(Err("FSEventStreamStart 失败".into()));
                    return;
                }

                let _ = ready_tx.send(Ok(()));

                while !stop_c.load(Ordering::Acquire) {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, 0);
                }

                {
                    let mut g = rl_c.lock().unwrap_or_else(|e| e.into_inner());
                    *g = None;
                }
                FSEventStreamStop(stream);
                FSEventStreamInvalidate(stream);
                FSEventStreamRelease(stream);
                CFRelease(rl as *const c_void);
                drop(Box::from_raw(cb_ptr));
            })
            .map_err(|e| format!("启动 FSEventStream 线程失败：{e}"))?;

        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(())) => Ok(ActiveStream {
                stop_flag,
                run_loop: run_loop_slot,
                thread: Some(handle),
            }),
            Ok(Err(e)) => {
                let _ = handle.join();
                Err(e)
            }
            Err(_) => {
                stop_flag.store(true, Ordering::Release);
                let _ = handle.join();
                Err("FSEventStream 启动超时".into())
            }
        }
    }
}

#[cfg(not(target_os = "macos"))]
fn spawn_poll_stream(tx: mpsc::Sender<EngineCmd>) -> Result<ActiveStream, String> {
    let stop_flag = Arc::new(AtomicBool::new(false));
    let stop_c = stop_flag.clone();
    let handle = thread::Builder::new()
        .name("trove-watch-poll".into())
        .spawn(move || {
            while !stop_c.load(Ordering::Acquire) {
                thread::sleep(POLL_FALLBACK_INTERVAL);
                if stop_c.load(Ordering::Acquire) {
                    break;
                }
                if tx.send(EngineCmd::ScanNow).is_err() {
                    break;
                }
            }
        })
        .map_err(|e| format!("启动轮询监视线程失败：{e}"))?;
    Ok(ActiveStream {
        stop_flag,
        thread: Some(handle),
    })
}

fn walk_supported_files(root: &Path, lib_path: Option<&Path>, out: &mut Vec<PathBuf>) {
    let Ok(canon_root) = fs::canonicalize(root) else {
        return;
    };
    let mut stack = vec![canon_root.clone()];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            let nm = entry.file_name();
            let Some(ns) = nm.to_str() else { continue };
            if ns.starts_with('.') || is_junk_name(ns) {
                continue;
            }
            let p = entry.path();
            let Ok(ft) = entry.file_type() else { continue };
            if ft.is_dir() {
                // `entry.file_type()` never follows symlinks; still verify canonical dir boundary.
                let Ok(canon_dir) = fs::canonicalize(&p) else {
                    continue;
                };
                if !path_is_inside(&canon_dir, &canon_root)
                    || lib_path.is_some_and(|lp| path_is_inside(&canon_dir, lp))
                {
                    continue;
                }
                stack.push(canon_dir);
            } else if ft.is_file() || ft.is_symlink() {
                // Reject dangling symlinks, symlink escapes outside watched root, or library-internal files.
                let Ok(canon_file) = fs::canonicalize(&p) else {
                    continue;
                };
                if !canon_file.is_file()
                    || !path_is_inside(&canon_file, &canon_root)
                    || lib_path.is_some_and(|lp| path_is_inside(&canon_file, lp))
                {
                    continue;
                }
                if is_supported_watch_file(&p) && is_supported_watch_file(&canon_file) {
                    out.push(p);
                }
            }
        }
    }
}

/// Validate that a directory event target is a real (non-symlink) directory strictly inside
/// an active watch rule and outside the library root before reading its entries.
fn safe_watch_event_dir<'a>(
    dir: &Path,
    rules: &'a [(WatchRule, PathBuf)],
    lib_path: &Path,
) -> Option<(&'a WatchRule, PathBuf)> {
    let meta = fs::symlink_metadata(dir).ok()?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return None;
    }
    let canon = fs::canonicalize(dir).ok()?;
    if path_is_inside(&canon, lib_path) {
        return None;
    }
    let rule = match_rule_for_path(&canon, rules)?;
    Some((rule, canon))
}

/// Validate that a file event target (regular file or in-root symlink) resolves cleanly inside
/// an active watch rule directory, does not escape via symlink, and is outside the library root.
fn safe_watch_event_file<'a>(
    path: &Path,
    rules: &'a [(WatchRule, PathBuf)],
    lib_path: &Path,
) -> Option<&'a WatchRule> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_file() && !meta.file_type().is_symlink() {
        return None;
    }
    let canon = fs::canonicalize(path).ok()?;
    if !canon.is_file() || path_is_inside(&canon, lib_path) || path_is_inside(path, lib_path) {
        return None;
    }
    if !is_supported_watch_file(path) || !is_supported_watch_file(&canon) {
        return None;
    }
    // Canonical target MUST stay inside an active watched rule directory (blocks symlink escape).
    let canon_rule = match_rule_for_path(&canon, rules)?;
    // Also require the observed path itself to belong to a watched rule.
    let _ = match_rule_for_path(path, rules)?;
    Some(canon_rule)
}

fn match_rule_for_path<'a>(path: &Path, rules: &'a [(WatchRule, PathBuf)]) -> Option<&'a WatchRule> {
    // Prefer the most specific (deepest) matching rule directory.
    let mut best: Option<(&WatchRule, usize)> = None;
    for (rule, canon_dir) in rules {
        if path_is_inside(path, canon_dir) {
            let depth = canon_dir.components().count();
            if best.is_none_or(|(_, d)| depth > d) {
                best = Some((rule, depth));
            }
        }
    }
    best.map(|(r, _)| r)
}

struct WorkerState {
    pending_files: usize,
    last_scan_at: Option<i64>,
    last_imported: usize,
    last_error: Option<String>,
}

#[derive(Debug, Clone, Default)]
struct BoundLibraryIds {
    stable_key: String,
    legacy_key: String,
    manifest_id: Option<String>,
}

impl BoundLibraryIds {
    fn resolve(state_dir: &Path, lib_path: &Path) -> Self {
        let ident = resolve_library_identity_in(state_dir, lib_path);
        let manifest_id = probe_library(lib_path, Some(state_dir))
            .library_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        Self {
            stable_key: ident.library_key,
            legacy_key: ident.legacy_library_key,
            manifest_id,
        }
    }

    fn matches_key(&self, raw: &str) -> bool {
        let key = raw.trim();
        if key.is_empty() {
            return true;
        }
        key == self.stable_key
            || (!self.legacy_key.is_empty() && key == self.legacy_key)
            || self.manifest_id.as_deref().is_some_and(|m| m == key)
    }

    fn lookup_bool(&self, map: &BTreeMap<String, bool>) -> Option<bool> {
        if let Some(&v) = map.get(&self.stable_key) {
            return Some(v);
        }
        if !self.legacy_key.is_empty() {
            if let Some(&v) = map.get(&self.legacy_key) {
                return Some(v);
            }
        }
        if let Some(ref mid) = self.manifest_id {
            if let Some(&v) = map.get(mid) {
                return Some(v);
            }
        }
        None
    }
}

/// Manages `watch-rules.json`, persistent dedup ledger, single `FSEventStream`
/// (shared between Watch Folder rules and bound `LibraryMode::InPlace` root), and `StabilityGate`.
pub struct WatchEngine {
    state_dir: PathBuf,
    config: WatchConfig,
    lib_path: Option<PathBuf>,
    lib_mode: Option<LibraryMode>,
    bound_ids: Option<BoundLibraryIds>,
    handler: Arc<dyn WatchBatchHandler>,
    cmd_tx: Option<mpsc::Sender<EngineCmd>>,
    stream: Option<ActiveStream>,
    worker: Option<JoinHandle<()>>,
    stats: Arc<Mutex<WorkerState>>,
}

impl WatchEngine {
    pub fn new(state_dir: PathBuf, handler: Arc<dyn WatchBatchHandler>) -> Self {
        let cfg = Self::load_config_file(&state_dir);
        Self {
            state_dir,
            config: cfg,
            lib_path: None,
            lib_mode: None,
            bound_ids: None,
            handler,
            cmd_tx: None,
            stream: None,
            worker: None,
            stats: Arc::new(Mutex::new(WorkerState {
                pending_files: 0,
                last_scan_at: None,
                last_imported: 0,
                last_error: None,
            })),
        }
    }

    pub fn rules_file_path(state_dir: &Path) -> PathBuf {
        state_dir.join("watch-rules.json")
    }

    pub fn ledger_path_for(state_dir: &Path, lib_path: &Path) -> PathBuf {
        let key = stable_library_key_in(state_dir, lib_path);
        state_dir.join("watch-state").join(format!("{key}.json"))
    }

    pub fn load_config_file(state_dir: &Path) -> WatchConfig {
        let p = Self::rules_file_path(state_dir);
        if !p.is_file() {
            return WatchConfig::default();
        }
        jload(&p)
            .ok()
            .and_then(|v| serde_json::from_value::<WatchConfig>(v).ok())
            .unwrap_or_default()
    }

    fn save_config_file(&self) {
        let p = Self::rules_file_path(&self.state_dir);
        if let Some(parent) = p.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(v) = serde_json::to_value(&self.config) {
            let _ = atomic_write_json(&v, &p);
        }
    }

    pub fn config(&self) -> &WatchConfig {
        &self.config
    }

    pub fn bound_library_id(&self) -> Option<&str> {
        self.bound_ids.as_ref().map(|ids| ids.stable_key.as_str())
    }

    fn rule_matches_bound_ids(rule: &WatchRule, bound_ids: Option<&BoundLibraryIds>) -> bool {
        let Some(owner) = rule
            .library_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            // Legacy unscoped watch rule without `libraryId`: keep backward-compatible matching.
            return true;
        };
        bound_ids.is_some_and(|ids| ids.matches_key(owner))
    }

    fn effective_enabled_for_bound(&self) -> bool {
        if let Some(ref ids) = self.bound_ids {
            if let Some(v) = ids.lookup_bool(&self.config.enabled_by_library_key) {
                return v;
            }
        }
        self.config.enabled
    }

    fn matching_rules_for_bound(&self) -> Vec<WatchRule> {
        let bound_ids = self.bound_ids.as_ref();
        let mut out: Vec<WatchRule> = Vec::new();
        let mut seen_ids: HashSet<String> = HashSet::new();
        for r in &self.config.rules {
            if bound_ids.is_none() || Self::rule_matches_bound_ids(r, bound_ids) {
                if seen_ids.insert(r.id.clone()) {
                    out.push(r.clone());
                }
            }
        }
        if let Some(ids) = bound_ids {
            for (k, list) in &self.config.rules_by_library_key {
                if !ids.matches_key(k) {
                    continue;
                }
                for r in list {
                    if !Self::rule_matches_bound_ids(r, bound_ids) {
                        continue;
                    }
                    if seen_ids.insert(r.id.clone()) {
                        let mut stamped = r.clone();
                        if stamped
                            .library_id
                            .as_deref()
                            .map(str::trim)
                            .is_none_or(str::is_empty)
                        {
                            stamped.library_id = Some(ids.stable_key.clone());
                        }
                        out.push(stamped);
                    }
                }
            }
        }
        out
    }

    fn inplace_watch_root(&self) -> Option<PathBuf> {
        if self.lib_mode != Some(LibraryMode::InPlace) {
            return None;
        }
        let lp = self.lib_path.as_ref()?;
        if !lp.is_dir() {
            return None;
        }
        Some(canonicalize_best_effort(lp))
    }

    fn should_run_workers(&self) -> bool {
        (self.effective_enabled_for_bound() && self.lib_path.is_some())
            || self.inplace_watch_root().is_some()
    }

    pub fn bind_library(&mut self, lib_path: Option<PathBuf>) {
        let detected_mode = lib_path.as_deref().and_then(|p| {
            detect_library_mode(p).or_else(|| {
                if probe_library(p, Some(&self.state_dir)).library_kind == LibraryKind::InPlace {
                    Some(LibraryMode::InPlace)
                } else {
                    None
                }
            })
        });
        self.bind_library_with_mode(lib_path, detected_mode);
    }

    /// Bind a library along with its explicit `LibraryMode`.
    /// When `mode == Some(LibraryMode::InPlace)`, the single `CoreServices` `FSEventStream`
    /// automatically watches the In-Place root directory (even when Watch Folder rules are off),
    /// debounces changes via `InPlaceDebounceQueue` (`StabilityGate` semantics), and dispatches
    /// `WatchBatchHandler::on_inplace_changes`.
    pub fn bind_library_with_mode(
        &mut self,
        lib_path: Option<PathBuf>,
        mode: Option<LibraryMode>,
    ) {
        self.stop();
        self.bound_ids = lib_path
            .as_deref()
            .map(|p| BoundLibraryIds::resolve(&self.state_dir, p));
        self.lib_path = lib_path;
        self.lib_mode = mode;
        if self.should_run_workers() {
            let _ = self.restart_workers();
        }
    }

    /// Validate, persist, and apply a new `WatchConfig`.
    /// Enforces strict directory & loop-guard validation on enabled rules matching the currently
    /// bound library while tolerating disabled rules or rules scoped to other libraries (e.g.
    /// temporarily offline external drives or directories bound as another In-Place library).
    pub fn configure(&mut self, mut cfg: WatchConfig) -> Result<WatchConfig, String> {
        let bound_ids = self.bound_ids.as_ref();
        let mut seen_ids = HashSet::new();
        for (i, rule) in cfg.rules.iter_mut().enumerate() {
            if rule.id.trim().is_empty() {
                rule.id = format!("rule-{}", i + 1);
            }
            while !seen_ids.insert(rule.id.clone()) {
                rule.id.push_str("_x");
            }
            rule.auto_tags = rule
                .auto_tags
                .iter()
                .map(|t| t.trim().to_string())
                .filter(|t| !t.is_empty())
                .collect();
            if let Some(ref f) = rule.folder_id {
                if f.trim().is_empty() {
                    rule.folder_id = None;
                }
            }
            rule.library_id = rule
                .library_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            let applies_to_bound = Self::rule_matches_bound_ids(rule, bound_ids);
            if rule.enabled && applies_to_bound {
                let canon = validate_watch_dir(&rule.dir, self.lib_path.as_deref())?;
                rule.dir = canon.to_string_lossy().into_owned();
            } else if applies_to_bound {
                // Skip strict existence check on disabled rules (e.g. unplugged external drives)
                // so one offline drive never blocks editing/saving other rules.
                let trimmed = rule.dir.trim();
                if let Ok(canon) = validate_watch_dir(trimmed, self.lib_path.as_deref()) {
                    rule.dir = canon.to_string_lossy().into_owned();
                } else {
                    rule.dir = trimmed.to_string();
                }
            } else {
                // Rule belongs to another library: preserve path without validating against current library.
                rule.dir = rule.dir.trim().to_string();
            }
        }

        self.config = cfg.clone();
        self.save_config_file();
        self.stop();
        if self.should_run_workers() {
            self.restart_workers()?;
        }
        Ok(cfg)
    }

    pub fn scan_now(&self) -> bool {
        if let Some(ref tx) = self.cmd_tx {
            tx.send(EngineCmd::ScanNow).is_ok()
        } else {
            false
        }
    }

    pub fn status(&self) -> WatchRuntimeStatus {
        let st = self.stats.lock().unwrap_or_else(|e| e.into_inner());
        let effective_enabled = self.effective_enabled_for_bound();
        let scoped_rules = self.matching_rules_for_bound();
        let active_rules = if effective_enabled && self.lib_path.is_some() {
            scoped_rules
                .iter()
                .filter(|r| {
                    r.enabled && validate_watch_dir(&r.dir, self.lib_path.as_deref()).is_ok()
                })
                .count()
        } else {
            0
        };
        let inplace_root = self
            .inplace_watch_root()
            .map(|p| p.to_string_lossy().into_owned());
        let inplace_watching = inplace_root.is_some() && self.worker.is_some();
        let mut scoped_cfg = self.config.clone();
        scoped_cfg.enabled = effective_enabled;
        scoped_cfg.rules = scoped_rules;
        WatchRuntimeStatus {
            enabled: effective_enabled,
            running: self.worker.is_some(),
            backend: if cfg!(target_os = "macos") {
                "fsevents"
            } else {
                "poll"
            },
            rules_count: scoped_cfg.rules.len(),
            active_rules,
            pending_files: st.pending_files,
            last_scan_at: st.last_scan_at,
            last_imported: st.last_imported,
            last_error: st.last_error.clone(),
            inplace_watching,
            inplace_root,
            config: scoped_cfg,
        }
    }

    pub fn stop(&mut self) {
        if let Some(mut stream) = self.stream.take() {
            stream.stop();
        }
        if let Some(tx) = self.cmd_tx.take() {
            let _ = tx.send(EngineCmd::Stop);
        }
        if let Some(h) = self.worker.take() {
            let _ = h.join();
        }
        let mut st = self.stats.lock().unwrap_or_else(|e| e.into_inner());
        st.pending_files = 0;
    }

    fn restart_workers(&mut self) -> Result<(), String> {
        let Some(ref lib_path) = self.lib_path else {
            return Ok(());
        };
        let inplace_root = self.inplace_watch_root();

        let mut active: Vec<(WatchRule, PathBuf)> = Vec::new();
        if self.effective_enabled_for_bound() {
            for rule in self.matching_rules_for_bound() {
                if !rule.enabled {
                    continue;
                }
                if let Ok(canon) = validate_watch_dir(&rule.dir, Some(lib_path)) {
                    active.push((rule, canon));
                }
            }
        }
        if active.is_empty() && inplace_root.is_none() {
            return Ok(());
        }

        let ledger_path = Self::ledger_path_for(&self.state_dir, lib_path);
        let mut ledger = if !active.is_empty() {
            WatchLedger::load(&ledger_path)
        } else {
            WatchLedger::default()
        };
        let mut initial_candidates: Vec<(String, PathBuf)> = Vec::new();
        let mut ledger_dirty = false;

        // Seed baseline for `importExisting: false` rules BEFORE starting FSEvents,
        // and queue unseen files for `importExisting: true` rules.
        for (rule, canon_dir) in &active {
            let mut found = Vec::new();
            walk_supported_files(canon_dir, Some(lib_path), &mut found);
            for fpath in found {
                let norm = norm_path_str(&fpath);
                let Some(fp) = stat_fingerprint(&fpath) else {
                    continue;
                };
                if ledger.is_seen(&norm, &fp) {
                    continue;
                }
                if rule.import_existing {
                    initial_candidates.push((rule.id.clone(), fpath));
                } else {
                    ledger.record(norm, fp);
                    ledger_dirty = true;
                }
            }
        }
        if ledger_dirty {
            ledger.save(&ledger_path);
        }

        let (tx, rx) = mpsc::channel::<EngineCmd>();
        let mut watch_dirs: Vec<PathBuf> = active.iter().map(|(_, d)| d.clone()).collect();
        if let Some(ref ir) = inplace_root {
            if !watch_dirs.iter().any(|d| d == ir) {
                watch_dirs.push(ir.clone());
            }
        }

        // Single CoreServices FSEventStream serving BOTH Watch Folder rules AND In-Place root!
        #[cfg(target_os = "macos")]
        let stream = macos_fsevents::spawn_stream(watch_dirs, tx.clone())?;
        #[cfg(not(target_os = "macos"))]
        let stream = spawn_poll_stream(tx.clone())?;

        let handler = self.handler.clone();
        let stats = self.stats.clone();
        let lib_path_clone = lib_path.clone();

        let worker = thread::Builder::new()
            .name("trove-watch-gate".into())
            .spawn(move || {
                let mut gate = StabilityGate::new();
                let mut inplace_gate = inplace_root.clone().map(InPlaceDebounceQueue::new);
                let now = Instant::now();
                for (rid, p) in initial_candidates {
                    gate.observe(&rid, p, now);
                }

                let rule_by_id: HashMap<String, WatchRule> = active
                    .iter()
                    .map(|(r, _)| (r.id.clone(), r.clone()))
                    .collect();

                let observe_if_unseen = |gate: &mut StabilityGate,
                                         ledger: &WatchLedger,
                                         rule_id: &str,
                                         path: PathBuf,
                                         now: Instant| {
                    if let Some(fp) = stat_fingerprint(&path) {
                        if !ledger.is_seen(&norm_path_str(&path), &fp) {
                            gate.observe(rule_id, path, now);
                        }
                    }
                };
                let record_outcome = |stats: &Arc<Mutex<WorkerState>>,
                                      handler: &Arc<dyn WatchBatchHandler>,
                                      imported: Option<usize>,
                                      err: Option<(&str, &str, String, String)>| {
                    let mut st = stats.lock().unwrap_or_else(|e| e.into_inner());
                    st.last_scan_at = Some(now_ms());
                    if let Some(n) = imported {
                        st.last_imported = n;
                    }
                    if let Some((rid, dir, raw_err, display_err)) = err {
                        st.last_error = Some(raw_err);
                        drop(st);
                        handler.on_error(rid, dir, &display_err);
                    } else {
                        st.last_error = None;
                    }
                };

                loop {
                    match rx.recv_timeout(TICK_INTERVAL) {
                        Ok(EngineCmd::Stop) => break,
                        Ok(EngineCmd::EventBatch { paths, rescan_dirs }) => {
                            let now = Instant::now();
                            for ev_path in paths {
                                // Route In-Place root events into InPlaceDebounceQueue first
                                if let (Some(ref ir), Some(ref mut ig)) =
                                    (&inplace_root, &mut inplace_gate)
                                {
                                    if path_is_inside(&ev_path, ir) {
                                        ig.observe(ev_path, now);
                                        continue;
                                    }
                                }
                                if active.is_empty() || path_is_inside(&ev_path, &lib_path_clone) {
                                    continue;
                                }
                                if let Some((_dir_rule, canon_ev_dir)) =
                                    safe_watch_event_dir(&ev_path, &active, &lib_path_clone)
                                {
                                    let mut found = Vec::new();
                                    walk_supported_files(
                                        &canon_ev_dir,
                                        Some(&lib_path_clone),
                                        &mut found,
                                    );
                                    for cp in found {
                                        if let Some(rule) =
                                            safe_watch_event_file(&cp, &active, &lib_path_clone)
                                        {
                                            observe_if_unseen(&mut gate, &ledger, &rule.id, cp, now);
                                        }
                                    }
                                } else if let Some(rule) =
                                    safe_watch_event_file(&ev_path, &active, &lib_path_clone)
                                {
                                    observe_if_unseen(&mut gate, &ledger, &rule.id, ev_path, now);
                                }
                            }
                            if let (Some(ref ir), Some(ref mut ig)) =
                                (&inplace_root, &mut inplace_gate)
                            {
                                for rd in rescan_dirs {
                                    if path_is_inside(&rd, ir) || path_is_inside(ir, &rd) {
                                        ig.request_full_scan(now);
                                        break;
                                    }
                                }
                            }
                        }
                        Ok(EngineCmd::ScanNow) => {
                            let now = Instant::now();
                            for (rule, canon_dir) in &active {
                                let mut found = Vec::new();
                                walk_supported_files(canon_dir, Some(&lib_path_clone), &mut found);
                                for fpath in found {
                                    if !path_is_inside(&fpath, &lib_path_clone) {
                                        observe_if_unseen(&mut gate, &ledger, &rule.id, fpath, now);
                                    }
                                }
                            }
                            if let Some(ref ir) = inplace_root {
                                match handler.on_inplace_changes(ir, Vec::new(), true) {
                                    Ok(touched) => record_outcome(&stats, &handler, Some(touched), None),
                                    Err(err_msg) => {
                                        let dir_s = ir.to_string_lossy().into_owned();
                                        let msg = format!("原位全量对账失败：{err_msg}");
                                        record_outcome(&stats, &handler, None, Some(("inplace", &dir_s, err_msg, msg)));
                                    }
                                }
                            } else {
                                stats.lock().unwrap_or_else(|e| e.into_inner()).last_scan_at = Some(now_ms());
                            }
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => {}
                        Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    }

                    let tick_now = Instant::now();
                    let ready = gate.poll_ready(tick_now);
                    let inplace_ready = inplace_gate
                        .as_mut()
                        .and_then(|ig| ig.poll_ready(tick_now));
                    {
                        let mut st = stats.lock().unwrap_or_else(|e| e.into_inner());
                        st.pending_files = gate.pending_count()
                            + inplace_gate.as_ref().map_or(0, InPlaceDebounceQueue::pending_count);
                    }

                    if let (Some(ref ir), Some((changed_paths, full_scan))) =
                        (&inplace_root, inplace_ready)
                    {
                        match handler.on_inplace_changes(ir, changed_paths, full_scan) {
                            Ok(touched) => record_outcome(
                                &stats,
                                &handler,
                                (touched > 0).then_some(touched),
                                None,
                            ),
                            Err(err_msg) => {
                                let dir_s = ir.to_string_lossy().into_owned();
                                let msg = format!("原位增量对账失败：{err_msg}");
                                record_outcome(&stats, &handler, None, Some(("inplace", &dir_s, err_msg, msg)));
                            }
                        }
                    }

                    if ready.is_empty() {
                        continue;
                    }

                    let mut dirty = false;
                    for (rule_id, entries) in ready {
                        let Some(rule) = rule_by_id.get(&rule_id) else {
                            continue;
                        };
                        let mut to_import = Vec::new();
                        let mut fps_by_path: HashMap<PathBuf, FileFingerprint> = HashMap::new();
                        for (p, fp) in entries {
                            let norm = norm_path_str(&p);
                            if !ledger.is_seen(&norm, &fp) {
                                to_import.push(p.clone());
                                fps_by_path.insert(p, fp);
                            }
                        }
                        if to_import.is_empty() {
                            continue;
                        }
                        let batch_len = to_import.len();
                        match handler.on_stable_batch(WatchImportBatch {
                            rule: rule.clone(),
                            files: to_import.clone(),
                        }) {
                            Ok(failed_set) => {
                                let mut ok_count = 0usize;
                                for p in &to_import {
                                    if !failed_set.contains(p) {
                                        if let Some(fp) = fps_by_path.remove(p) {
                                            ledger.record(norm_path_str(p), fp);
                                            dirty = true;
                                            ok_count += 1;
                                        }
                                    }
                                }
                                record_outcome(&stats, &handler, Some(ok_count), None);
                            }
                            Err(err_msg) => {
                                let msg = format!("监视自动导入 {batch_len} 个文件失败：{err_msg}");
                                record_outcome(&stats, &handler, None, Some((&rule.id, &rule.dir, err_msg, msg)));
                            }
                        }
                    }
                    if dirty {
                        ledger.save(&ledger_path);
                    }
                }
            })
            .map_err(|e| format!("启动监视防抖线程失败：{e}"))?;

        self.cmd_tx = Some(tx);
        self.stream = Some(stream);
        self.worker = Some(worker);
        Ok(())
    }
}

impl Drop for WatchEngine {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Outcome returned by [`import_stable_watch_batch`].
#[derive(Debug, Default)]
pub struct WatchBatchImportResult {
    pub imported_ids: Vec<String>,
    pub failed_paths: HashSet<PathBuf>,
    pub meta_changed: bool,
}

/// Shared stable watch batch importer used by both `trove-ffi` (`RuntimeWatchHandler`) and
/// `trove-server` (`ServerWatchHandler`).
///
/// Caller MUST hold its serialized write lock (and inter-process flock where required).
pub fn import_stable_watch_batch(
    lib: &RwLock<Library>,
    lib_path: &Path,
    batch: &WatchImportBatch,
    journal_dir: Option<&Path>,
    journal_legacy_folders: bool,
    on_self_write: &dyn Fn(),
) -> Result<WatchBatchImportResult, String> {
    let rule = &batch.rule;
    let rule_root = PathBuf::from(&rule.dir);
    let move_src = rule.mode == WatchMode::Move;

    let (is_managed, base_folder_id): (bool, Option<String>) = {
        let rlib = lib.read().unwrap_or_else(|e| e.into_inner());
        let fid = rule
            .folder_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && rlib.folder_nodes.contains_key(*s))
            .map(str::to_string);
        (rlib.mode != LibraryMode::EagleLegacy, fid)
    };

    // Group files by relative subdir chain under `rule_root` when `preserve_subdirs == true`.
    let mut buckets: BTreeMap<Vec<String>, Vec<PathBuf>> = BTreeMap::new();
    for f in &batch.files {
        let rel_chain = if rule.preserve_subdirs {
            f.parent()
                .and_then(|p| p.strip_prefix(&rule_root).ok())
                .map(|rel| {
                    rel.components()
                        .filter_map(|c| c.as_os_str().to_str().map(str::to_string))
                        .filter(|s| !s.is_empty())
                        .collect::<Vec<_>>()
                })
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        buckets.entry(rel_chain).or_default().push(f.clone());
    }

    let mut meta_changed = false;
    let mut rel_to_fid: HashMap<Vec<String>, String> = HashMap::new();
    let non_empty_rels: Vec<Vec<String>> = buckets.keys().filter(|k| !k.is_empty()).cloned().collect();

    if !non_empty_rels.is_empty() {
        if is_managed {
            on_self_write();
            let (made, created_rows) = {
                let rlib = lib.read().unwrap_or_else(|e| e.into_inner());
                let mtx = rlib
                    .store
                    .as_ref()
                    .ok_or_else(|| "managed store unavailable".to_string())?;
                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                let (made, rows, _) = store
                    .ensure_folder_paths(
                        base_folder_id.as_deref(),
                        &non_empty_rels,
                        true,
                        "监听目录建文件夹",
                    )
                    .map_err(|e| e.to_string())?;
                (made, rows)
            };
            rel_to_fid = made;
            if !created_rows.is_empty() {
                meta_changed = true;
                on_self_write();
            }
        } else {
            let meta_path = lib_path.join("metadata.json");
            let mut meta = jload(&meta_path).map_err(|e| e.to_string())?;
            let (made, _, any_created) = ensure_folder_paths_in_meta(
                &mut meta,
                base_folder_id.as_deref(),
                &non_empty_rels,
                now_ms(),
            )
            .map_err(|e| e.to_string())?;
            rel_to_fid = made;
            if any_created {
                if journal_legacy_folders {
                    let jdir = journal_dir.map(Path::to_path_buf).unwrap_or_else(|| {
                        lib_path.parent().unwrap_or(lib_path).join("m2-journal")
                    });
                    let _ = fs::create_dir_all(&jdir);
                    let mut j = Journal::new(jdir.join(format!("{}-watch-folders.json", ts_name())));
                    let _ = j.backup(&meta_path, lib_path);
                    let _ = j.save_with_state(
                        lib_path,
                        "watch-folders",
                        &["metadata.json".into()],
                        "pending",
                    );
                    on_self_write();
                    atomic_write_json(&meta, &meta_path).map_err(|e| e.to_string())?;
                    let _ = j.save(lib_path, "watch-folders", &["metadata.json".into()]);
                    on_self_write();
                } else {
                    on_self_write();
                    atomic_write_json(&meta, &meta_path).map_err(|e| e.to_string())?;
                    on_self_write();
                }
                meta_changed = true;
            }
        }
    }

    if meta_changed {
        let mut w = lib.write().unwrap_or_else(|e| e.into_inner());
        if is_managed {
            w.sync_from_store_delta(&[], true, None)
                .map_err(|e| format!("文件夹已提交，内存刷新失败。{e}"))?;
        } else {
            w.load_meta();
        }
    }

    let mut imported_ids = Vec::new();
    let mut failed_paths = HashSet::new();
    for (rel_chain, files) in buckets {
        let target_fid = if rel_chain.is_empty() {
            base_folder_id.as_deref()
        } else {
            rel_to_fid
                .get(&rel_chain)
                .map(String::as_str)
                .or(base_folder_id.as_deref())
        };
        let str_paths: Vec<String> = files
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        on_self_write();
        let imp_res = {
            let rlib = lib.read().unwrap_or_else(|e| e.into_inner());
            import_files_with_lib(
                lib_path,
                Some(&*rlib),
                &str_paths,
                target_fid,
                Some(&rule.auto_tags),
                journal_dir,
                false,
                move_src,
                true,
                None,
            )
        }
        .map_err(|e| e.to_string())?;
        on_self_write();

        if let Some(arr) = imp_res.get("ids").and_then(|v| v.as_array()) {
            for idv in arr {
                if let Some(s) = idv.as_str() {
                    imported_ids.push(s.to_string());
                }
            }
        }
        if let Some(arr) = imp_res.get("skipped").and_then(|v| v.as_array()) {
            for sk in arr {
                if let Some(ps) = sk.get("path").and_then(|v| v.as_str()) {
                    failed_paths.insert(PathBuf::from(ps));
                }
            }
        }
    }

    Ok(WatchBatchImportResult {
        imported_ids,
        failed_paths,
        meta_changed,
    })
}

/// JSON representation of `WatchRuntimeStatus` suitable for FFI & HTTP responses.
pub fn watch_status_value(st: &WatchRuntimeStatus) -> Value {
    json!({
        "enabled": st.enabled,
        "running": st.running,
        "backend": st.backend,
        "rulesCount": st.rules_count,
        "activeRules": st.active_rules,
        "pendingFiles": st.pending_files,
        "lastScanAt": st.last_scan_at,
        "lastImported": st.last_imported,
        "lastError": st.last_error,
        "inplaceWatching": st.inplace_watching,
        "inplaceRoot": st.inplace_root,
        "collectDefaultFolderId": st.config.collect_default_folder_id,
        "collectDefaultTags": st.config.collect_default_tags,
        "rules": st.config.rules,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temp_suffixes_and_loop_guard() {
        assert!(is_excluded_temp_or_junk(Path::new("/tmp/a.crdownload")));
        assert!(is_excluded_temp_or_junk(Path::new("/tmp/a.part")));
        assert!(is_excluded_temp_or_junk(Path::new("/tmp/.hidden.png")));
        assert!(!is_supported_watch_file(Path::new("/tmp/a.crdownload")));
        assert!(!is_supported_watch_file(Path::new("/tmp/readme.xyzunknown")));
        assert!(is_supported_watch_file(Path::new("/tmp/photo.png")));

        let base = std::env::temp_dir().join(format!("trove_watch_guard_{}", std::process::id()));
        let lib = base.join("My.library");
        let inside = lib.join("images");
        let outside = base.join("Downloads");
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&inside).unwrap();
        fs::create_dir_all(&outside).unwrap();

        // Reject self, child, and ancestor
        assert!(validate_watch_dir(&lib.to_string_lossy(), Some(&lib)).is_err());
        assert!(validate_watch_dir(&inside.to_string_lossy(), Some(&lib)).is_err());
        assert!(validate_watch_dir(&base.to_string_lossy(), Some(&lib)).is_err());
        // Allow sibling directory
        assert!(validate_watch_dir(&outside.to_string_lossy(), Some(&lib)).is_ok());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn fsevents_watch_ignores_crdownload_then_imports_renamed_png() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_watch_e2e_{}_{nanos}",
            std::process::id()
        ));
        let state_dir = base.join("state");
        let lib_dir = base.join("Demo.library");
        let watch_dir = base.join("Inbox");
        fs::create_dir_all(lib_dir.join("images")).unwrap();
        fs::write(lib_dir.join("metadata.json"), r#"{"folders":[]}"#).unwrap();
        fs::create_dir_all(&watch_dir).unwrap();

        // Pre-existing file MUST NOT be imported when importExisting == false
        fs::write(watch_dir.join("old.png"), b"\x89PNG\r\n\x1a\nOLD").unwrap();

        let received: Arc<Mutex<Vec<PathBuf>>> = Arc::new(Mutex::new(Vec::new()));
        struct RecHandler(Arc<Mutex<Vec<PathBuf>>>);
        impl WatchBatchHandler for RecHandler {
            fn on_stable_batch(&self, batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String> {
                self.0.lock().unwrap().extend(batch.files);
                Ok(HashSet::new())
            }
            fn on_error(&self, _rule_id: &str, _dir: &str, _msg: &str) {}
        }

        let mut engine = WatchEngine::new(state_dir.clone(), Arc::new(RecHandler(received.clone())));
        engine.bind_library(Some(lib_dir.clone()));
        engine
            .configure(WatchConfig {
                enabled: true,
                collect_default_folder_id: None,
                collect_default_tags: vec![],
                rules: vec![WatchRule {
                    id: "r1".into(),
                    dir: watch_dir.to_string_lossy().into_owned(),
                    enabled: true,
                    mode: WatchMode::Copy,
                    folder_id: None,
                    preserve_subdirs: false,
                    auto_tags: vec!["watched".into()],
                    import_existing: false,
                    library_id: None,
                }],
                ..Default::default()
            })
            .unwrap();

        // Write .crdownload -> must NOT trigger import
        let cr = watch_dir.join("fresh.png.crdownload");
        fs::write(&cr, b"\x89PNG\r\n\x1a\nDATA").unwrap();
        thread::sleep(Duration::from_millis(500));
        assert!(
            received.lock().unwrap().is_empty(),
            "temporary .crdownload and pre-existing old.png must not trigger import"
        );

        // Atomic rename to .png -> should trigger after StabilityGate debounce
        let final_png = watch_dir.join("fresh.png");
        fs::rename(&cr, &final_png).unwrap();

        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline {
            if !received.lock().unwrap().is_empty() {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        let got = received.lock().unwrap().clone();
        assert_eq!(got.len(), 1, "expected exactly 1 imported file, got {got:?}");
        assert_eq!(got[0].file_name().and_then(|s| s.to_str()), Some("fresh.png"));

        engine.stop();
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn fsevents_single_stream_drives_inplace_reconcile_zero_pollution() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_watch_inplace_e2e_{}_{nanos}",
            std::process::id()
        ));
        let state_dir = base.join("state");
        let inplace_root = base.join("PhotosRoot");
        fs::create_dir_all(inplace_root.join("Archive")).unwrap();

        let store = Arc::new(Mutex::new(
            trove_store::Store::open_inplace_in_state_dir(
                &inplace_root,
                &state_dir,
                &trove_store::InPlaceOpenOptions::default(),
            )
            .unwrap(),
        ));
        store.lock().unwrap().reconcile_paths(&[], true).unwrap();

        struct InPlaceHandler {
            store: Arc<Mutex<trove_store::Store>>,
            events: Arc<Mutex<Vec<(usize, bool)>>>,
        }
        impl WatchBatchHandler for InPlaceHandler {
            fn on_stable_batch(&self, _batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String> {
                Ok(HashSet::new())
            }
            fn on_error(&self, _rule_id: &str, _dir: &str, _msg: &str) {}
            fn on_inplace_changes(
                &self,
                _root_dir: &Path,
                changed_paths: Vec<PathBuf>,
                full_scan: bool,
            ) -> Result<usize, String> {
                let strs: Vec<String> = changed_paths
                    .iter()
                    .map(|p| p.to_string_lossy().into_owned())
                    .collect();
                let rep = self
                    .store
                    .lock()
                    .unwrap()
                    .reconcile_paths(&strs, full_scan)
                    .map_err(|e| e.to_string())?;
                self.events
                    .lock()
                    .unwrap()
                    .push((rep.touched_ids.len(), full_scan));
                Ok(rep.touched_ids.len())
            }
        }

        let events = Arc::new(Mutex::new(Vec::new()));
        let mut engine = WatchEngine::new(
            state_dir.clone(),
            Arc::new(InPlaceHandler {
                store: store.clone(),
                events: events.clone(),
            }),
        );
        // Watch Folder rules are DISABLED (`enabled: false`), yet binding InPlace MUST start FSEventStream!
        engine.bind_library_with_mode(Some(inplace_root.clone()), Some(LibraryMode::InPlace));
        let st = engine.status();
        assert!(st.running, "single FSEventStream must run for InPlace root");
        assert!(st.inplace_watching);

        // 1) Write temporary .crdownload -> ignored by InPlaceDebounceQueue
        let tmp_dl = inplace_root.join("shot.png.crdownload");
        fs::write(&tmp_dl, b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x01\x00\x00\x00\x01\x00\x08\x02\x00\x00\x00\x00\x00\x00\x00").unwrap();
        thread::sleep(Duration::from_millis(450));
        assert_eq!(
            store.lock().unwrap().load_projection().unwrap().assets.len(),
            0,
            "temp .crdownload must not be indexed"
        );

        // 2) Rename .crdownload -> shot.png -> single FSEventStream reconciles automatically!
        let shot = inplace_root.join("shot.png");
        fs::rename(&tmp_dl, &shot).unwrap();
        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline {
            if store.lock().unwrap().load_projection().unwrap().assets.len() == 1 {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        let proj1 = store.lock().unwrap().load_projection().unwrap();
        assert_eq!(proj1.assets.len(), 1, "shot.png must be auto-reconciled");
        let orig_id = proj1.assets[0].id.clone();

        // 3) Move shot.png -> Archive/shot_moved.png -> same asset_id preserved via L1!
        let moved = inplace_root.join("Archive/shot_moved.png");
        fs::rename(&shot, &moved).unwrap();
        let deadline2 = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline2 {
            let p = store.lock().unwrap().load_projection().unwrap();
            if p.assets.iter().any(|a| a.rel_path == "Archive/shot_moved.png") {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        let proj2 = store.lock().unwrap().load_projection().unwrap();
        assert_eq!(proj2.assets.len(), 1);
        assert_eq!(proj2.assets[0].id, orig_id, "asset_id MUST be preserved on move");
        assert_eq!(proj2.assets[0].rel_path, "Archive/shot_moved.png");

        // Verify zero private `.trove*` files inside user root
        for entry in fs::read_dir(&inplace_root).unwrap().flatten() {
            let nm = entry.file_name().to_string_lossy().into_owned();
            assert!(!nm.starts_with(".trove"), "found forbidden private file {nm}");
        }

        engine.stop();
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v080_watch_xmp_sidecar_creative_ssot_and_sqlite_ledger() {
        let base = std::env::temp_dir().join(format!("trove_v080_watch_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        // 1. SSoT creative/3D formats recognized by Watch Folder
        for name in ["model.glb", "scene.usdz", "raw.r3d", "clip.braw", "photo.jxl", "font.ttc"] {
            assert!(
                is_supported_watch_file(&base.join(name)),
                "Watch SSoT must accept {name}"
            );
        }

        // 2. InPlaceDebounceQueue observes `.xmp` sidecar and schedules primary sibling asset!
        let photo = base.join("frame.png");
        let sidecar = base.join("frame.png.xmp");
        fs::write(&photo, b"\x89PNG\r\n\x1a\n").unwrap();
        fs::write(&sidecar, b"<x:xmpmeta/>").unwrap();

        let mut q = InPlaceDebounceQueue::new(base.clone());
        let t0 = Instant::now();
        q.observe(sidecar.clone(), t0);
        let ready = q
            .poll_ready(t0 + Duration::from_millis(400))
            .expect("xmp sidecar change must flush primary asset");
        assert!(
            ready.0.contains(&photo),
            "expected primary asset {photo:?} in flushed paths, got {:?}",
            ready.0
        );

        // 3. WatchLedger migrates legacy JSON to SQLite WAL seamlessly!
        let legacy_json = base.join("ledger.json");
        let fp = FileFingerprint {
            dev: 1,
            ino: 42,
            size: 1024,
            mtime_ns: 999999,
        };
        let legacy_doc = json!({
            "version": 1,
            "entries": { "/tmp/demo.png": fp },
            "fingerprints": ["1:42:1024:999999"]
        });
        fs::write(&legacy_json, serde_json::to_vec(&legacy_doc).unwrap()).unwrap();

        let mut ledger = WatchLedger::load(&legacy_json);
        assert!(base.join("ledger.sqlite").is_file(), "SQLite ledger must be created");
        assert!(ledger.is_seen("/tmp/demo.png", &fp));
        let fp2 = FileFingerprint {
            dev: 1,
            ino: 43,
            size: 2048,
            mtime_ns: 1000000,
        };
        ledger.record("/tmp/new.glb".into(), fp2.clone());
        ledger.save(&legacy_json);
        drop(ledger);

        let reloaded = WatchLedger::load(&legacy_json);
        assert!(reloaded.is_seen("/tmp/demo.png", &fp));
        assert!(reloaded.is_seen("/tmp/new.glb", &fp2));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn watch_allows_icloud_placeholders_for_hydration_visibility() {
        assert!(!is_excluded_temp_or_junk(Path::new("/tmp/.photo.jpg.icloud")));
        assert!(is_excluded_temp_or_junk(Path::new("/tmp/..icloud")));
        assert!(is_excluded_temp_or_junk(Path::new("/tmp/.hidden.jpg")));
        // Placeholders are NOT directly auto-imported as supported watch media files until hydrated
        assert!(!is_supported_watch_file(Path::new("/tmp/.photo.jpg.icloud")));

        let root = PathBuf::from("/tmp/inplace_root");
        let q = InPlaceDebounceQueue::new(root.clone());
        assert!(!q.is_ignored_inplace_event(&root.join(".photo.jpg.icloud")));
        assert!(q.is_ignored_inplace_event(&root.join(".hidden.jpg")));
        assert!(q.is_ignored_inplace_event(&root.join(".git/.photo.jpg.icloud")));
    }

    #[test]
    fn companion_coalesce_window_holds_500ms_while_plain_images_flush_at_250ms() {
        let base = std::env::temp_dir().join(format!(
            "trove_watch_companion_win_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let png_p = base.join("single.png");
        let cr3_p = base.join("shot.cr3");
        let jpg_p = base.join("shot.jpg");
        fs::write(&png_p, b"pngdata").unwrap();
        fs::write(&cr3_p, b"cr3data").unwrap();
        fs::write(&jpg_p, b"jpgdata").unwrap();

        assert!(!needs_companion_coalesce_window(&png_p));
        assert!(needs_companion_coalesce_window(&cr3_p));
        assert!(needs_companion_coalesce_window(Path::new("/tmp/Inter.otf")));
        assert!(needs_companion_coalesce_window(Path::new("/tmp/hero.json")));
        // Phase 2 P3 image sequences & P7 audio stems hold the 500ms companion window
        assert!(needs_companion_coalesce_window(Path::new("/tmp/song_full.wav")));
        assert!(needs_companion_coalesce_window(Path::new("/tmp/song_drums.flac")));
        assert!(needs_companion_coalesce_window(Path::new("/tmp/render_0001.png")));
        assert!(needs_companion_coalesce_window(Path::new("/tmp/plate_0001.dpx")));
        assert!(needs_companion_coalesce_window(Path::new("/tmp/IMG_1001.MOV")));

        // 1. Plain PNG flushes after 250ms coalesce window
        let mut gate_plain = StabilityGate::new();
        let t0 = Instant::now();
        gate_plain.observe("r1", png_p.clone(), t0);
        assert!(gate_plain.poll_ready(t0 + Duration::from_millis(130)).is_empty());
        assert!(gate_plain.poll_ready(t0 + Duration::from_millis(260)).is_empty()); // becomes ready at t0+260
        let flushed_plain = gate_plain.poll_ready(t0 + Duration::from_millis(520)); // +260ms after ready
        assert_eq!(flushed_plain.get("r1").map(|v| v.len()), Some(1));

        // 2. Companion CR3 holds at +300ms (still < 500ms) and flushes together with late JPG at +520ms!
        let mut gate_comp = StabilityGate::new();
        gate_comp.observe("r2", cr3_p.clone(), t0);
        assert!(gate_comp.poll_ready(t0 + Duration::from_millis(130)).is_empty());
        assert!(gate_comp.poll_ready(t0 + Duration::from_millis(260)).is_empty()); // ready at t0+260
        // At t0+560 (+300ms after ready): must still hold because CR3 uses 500ms companion window!
        assert!(
            gate_comp.poll_ready(t0 + Duration::from_millis(560)).is_empty(),
            "companion RAW must hold past 250ms up to 500ms"
        );
        // At t0+780 (+520ms after ready): flushes!
        let flushed_comp = gate_comp.poll_ready(t0 + Duration::from_millis(780));
        assert_eq!(flushed_comp.get("r2").map(|v| v.len()), Some(1));

        // 3. InPlaceDebounceQueue holds companion ReadyImmediate events for 500ms
        let mut q = InPlaceDebounceQueue::new(base.clone());
        q.observe(base.join("deleted.cr3"), t0);
        assert!(q.poll_ready(t0 + Duration::from_millis(300)).is_none());
        let (paths, _) = q.poll_ready(t0 + Duration::from_millis(520)).expect("flush after 500ms");
        assert_eq!(paths.len(), 1);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn configure_tolerates_disabled_offline_rule_while_rejecting_enabled_offline_rule() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_watch_offline_{}_{nanos}",
            std::process::id()
        ));
        let state_dir = base.join("state");
        let lib_dir = base.join("Demo.library");
        let online_dir = base.join("OnlineInbox");
        let offline_dir = base.join("UnpluggedExternalSSD_DoesNotExist/Inbox");
        fs::create_dir_all(lib_dir.join("images")).unwrap();
        fs::write(lib_dir.join("metadata.json"), r#"{"folders":[]}"#).unwrap();
        fs::create_dir_all(&online_dir).unwrap();

        struct NoopHandler;
        impl WatchBatchHandler for NoopHandler {
            fn on_stable_batch(&self, _batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String> {
                Ok(HashSet::new())
            }
            fn on_error(&self, _rule_id: &str, _dir: &str, _msg: &str) {}
        }

        let mut engine = WatchEngine::new(state_dir, Arc::new(NoopHandler));
        engine.bind_library(Some(lib_dir));

        let offline_str = offline_dir.to_string_lossy().into_owned();
        let saved = engine
            .configure(WatchConfig {
                enabled: true,
                collect_default_folder_id: None,
                collect_default_tags: vec![],
                rules: vec![
                    WatchRule {
                        id: "online".into(),
                        dir: online_dir.to_string_lossy().into_owned(),
                        enabled: true,
                        mode: WatchMode::Copy,
                        folder_id: None,
                        preserve_subdirs: false,
                        auto_tags: vec![],
                        import_existing: false,
                        library_id: None,
                    },
                    WatchRule {
                        id: "offline_disabled".into(),
                        dir: offline_str.clone(),
                        enabled: false,
                        mode: WatchMode::Copy,
                        folder_id: None,
                        preserve_subdirs: false,
                        auto_tags: vec![],
                        import_existing: false,
                        library_id: None,
                    },
                ],
                ..Default::default()
            })
            .expect("disabled offline rule must not block saving other rules");

        assert_eq!(saved.rules.len(), 2);
        assert_eq!(saved.rules[1].dir, offline_str);
        assert!(!saved.rules[1].enabled);
        assert_eq!(engine.status().active_rules, 1);

        // Re-enabling the missing external drive rule MUST still fail loudly!
        let err = engine
            .configure(WatchConfig {
                enabled: true,
                collect_default_folder_id: None,
                collect_default_tags: vec![],
                rules: vec![WatchRule {
                    id: "offline_enabled".into(),
                    dir: offline_str,
                    enabled: true,
                    mode: WatchMode::Copy,
                    folder_id: None,
                    preserve_subdirs: false,
                    auto_tags: vec![],
                    import_existing: false,
                    library_id: None,
                }],
                ..Default::default()
            })
            .expect_err("enabled missing rule must still be rejected");
        assert!(err.contains("不存在"), "{err}");

        engine.stop();
        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn watch_scan_blocks_symlink_escape_and_library_internal_targets() {
        use std::os::unix::fs::symlink;

        let base = std::env::temp_dir().join(format!(
            "trove_watch_symlink_guard_{}_{}",
            std::process::id(),
            now_ms()
        ));
        let watch_dir = base.join("watch");
        let outside_dir = base.join("outside");
        let lib_dir = base.join("lib.trovelib");
        fs::create_dir_all(&watch_dir).unwrap();
        fs::create_dir_all(&outside_dir).unwrap();
        fs::create_dir_all(&lib_dir).unwrap();

        let good_file = watch_dir.join("ok.png");
        fs::write(&good_file, b"\x89PNG\r\n\x1a\n").unwrap();
        let inside_sub = watch_dir.join("nested");
        fs::create_dir_all(&inside_sub).unwrap();
        let nested_file = inside_sub.join("sub.png");
        fs::write(&nested_file, b"\x89PNG\r\n\x1a\n").unwrap();

        let outside_file = outside_dir.join("secret.png");
        fs::write(&outside_file, b"\x89PNG\r\n\x1a\n").unwrap();
        let lib_file = lib_dir.join("internal.png");
        fs::write(&lib_file, b"\x89PNG\r\n\x1a\n").unwrap();

        // Symlink escaping outside watch_dir (file & dir) and symlink into library
        let escape_file_link = watch_dir.join("escape.png");
        let escape_dir_link = watch_dir.join("escape_dir");
        let lib_file_link = watch_dir.join("lib_ref.png");
        let in_root_link = watch_dir.join("local_alias.png");
        symlink(&outside_file, &escape_file_link).unwrap();
        symlink(&outside_dir, &escape_dir_link).unwrap();
        symlink(&lib_file, &lib_file_link).unwrap();
        symlink(&nested_file, &in_root_link).unwrap();

        let canon_watch = fs::canonicalize(&watch_dir).unwrap();
        let canon_lib = fs::canonicalize(&lib_dir).unwrap();
        let rules = vec![(
            WatchRule {
                id: "r1".into(),
                dir: canon_watch.to_string_lossy().into_owned(),
                enabled: true,
                mode: WatchMode::Copy,
                folder_id: None,
                preserve_subdirs: false,
                auto_tags: vec![],
                import_existing: true,
                library_id: None,
            },
            canon_watch.clone(),
        )];

        // walk_supported_files must skip escaping file/dir symlinks and library-internal symlinks
        let mut found = Vec::new();
        walk_supported_files(&canon_watch, Some(&canon_lib), &mut found);
        let found_names: Vec<String> = found
            .iter()
            .filter_map(|p| p.file_name().and_then(|s| s.to_str()).map(str::to_string))
            .collect();
        assert!(found_names.contains(&"ok.png".to_string()), "{found_names:?}");
        assert!(found_names.contains(&"sub.png".to_string()), "{found_names:?}");
        assert!(found_names.contains(&"local_alias.png".to_string()), "{found_names:?}");
        assert!(!found_names.contains(&"escape.png".to_string()), "{found_names:?}");
        assert!(!found_names.contains(&"secret.png".to_string()), "{found_names:?}");
        assert!(!found_names.contains(&"lib_ref.png".to_string()), "{found_names:?}");

        // Event helpers must reject symlinked dirs, escaping symlinks, and library-internal targets
        assert!(safe_watch_event_dir(&escape_dir_link, &rules, &canon_lib).is_none());
        assert!(safe_watch_event_dir(&inside_sub, &rules, &canon_lib).is_some());
        assert!(safe_watch_event_file(&escape_file_link, &rules, &canon_lib).is_none());
        assert!(safe_watch_event_file(&lib_file_link, &rules, &canon_lib).is_none());
        assert!(safe_watch_event_file(&lib_file, &rules, &canon_lib).is_none());
        assert!(safe_watch_event_file(&good_file, &rules, &canon_lib).is_some());
        assert!(safe_watch_event_file(&in_root_link, &rules, &canon_lib).is_some());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v095_watch_rules_isolated_per_library_with_legacy_compat() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_v095_watch_iso_{}_{nanos}",
            std::process::id()
        ));
        let state_dir = base.join("state");
        let lib_a = base.join("LibA.trovelib");
        let lib_b = base.join("LibB.trovelib");
        let watch_a = base.join("InboxA");
        let watch_b = base.join("InboxB");
        let watch_legacy = base.join("InboxLegacy");
        fs::create_dir_all(&state_dir).unwrap();
        fs::create_dir_all(&watch_a).unwrap();
        fs::create_dir_all(&watch_b).unwrap();
        fs::create_dir_all(&watch_legacy).unwrap();
        let _ = trove_store::Store::create_managed(&lib_a, "LibA").unwrap();
        let _ = trove_store::Store::create_managed(&lib_b, "LibB").unwrap();

        let key_a = stable_library_key_in(&state_dir, &lib_a);
        let key_b = stable_library_key_in(&state_dir, &lib_b);
        assert_ne!(key_a, key_b);

        // 1) JSON deserialization supports camelCase `libraryId`, snake_case `library_id`,
        //    `libraryKey`, and legacy configs omitting `libraryId`.
        let parsed: WatchConfig = serde_json::from_value(json!({
            "enabled": true,
            "enabledByLibraryKey": { key_a.clone(): true, key_b.clone(): true },
            "rules": [
                { "id": "a1", "dir": watch_a.to_string_lossy(), "libraryId": key_a },
                { "id": "b1", "dir": watch_b.to_string_lossy(), "library_id": key_b },
                { "id": "b2", "dir": watch_b.to_string_lossy(), "libraryKey": key_b, "enabled": false },
                { "id": "legacy1", "dir": watch_legacy.to_string_lossy() }
            ]
        }))
        .unwrap();
        assert_eq!(parsed.rules[0].library_id.as_deref(), Some(key_a.as_str()));
        assert_eq!(parsed.rules[1].library_id.as_deref(), Some(key_b.as_str()));
        assert_eq!(parsed.rules[2].library_id.as_deref(), Some(key_b.as_str()));
        assert_eq!(parsed.rules[3].library_id, None);
        assert!(parsed.rules[0].matches_library_id(Some(&key_a)));
        assert!(!parsed.rules[0].matches_library_id(Some(&key_b)));
        assert!(parsed.rules[3].matches_library_id(Some(&key_a)));
        assert!(parsed.rules[3].matches_library_id(Some(&key_b)));

        // 2) Live WatchEngine strict isolation: bind LibA -> only LibA + legacy rules activate;
        //    files dropped in InboxB MUST NOT trigger import while LibA is bound!
        let received: Arc<Mutex<Vec<(String, PathBuf)>>> = Arc::new(Mutex::new(Vec::new()));
        struct RecHandler(Arc<Mutex<Vec<(String, PathBuf)>>>);
        impl WatchBatchHandler for RecHandler {
            fn on_stable_batch(&self, batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String> {
                let mut g = self.0.lock().unwrap();
                for f in batch.files {
                    g.push((batch.rule.id.clone(), f));
                }
                Ok(HashSet::new())
            }
            fn on_error(&self, _rule_id: &str, _dir: &str, _msg: &str) {}
        }

        let mut engine = WatchEngine::new(state_dir.clone(), Arc::new(RecHandler(received.clone())));
        engine.bind_library(Some(lib_a.clone()));

        // Include an enabled rule on LibB pointing to a missing dir -> MUST NOT fail configuring LibA!
        let mut cfg = parsed.clone();
        cfg.rules.push(WatchRule {
            id: "b_offline".into(),
            dir: base.join("MissingOnLibB").to_string_lossy().into_owned(),
            enabled: true,
            mode: WatchMode::Copy,
            folder_id: None,
            preserve_subdirs: false,
            auto_tags: vec![],
            import_existing: false,
            library_id: Some(key_b.clone()),
        });
        engine
            .configure(cfg)
            .expect("other library's offline watch dir must not block configuring LibA");

        let st_a = engine.status();
        assert_eq!(st_a.rules_count, 2, "LibA should see a1 + legacy1: {:?}", st_a.config.rules);
        assert_eq!(st_a.active_rules, 2);
        let ids_a: HashSet<String> = st_a.config.rules.iter().map(|r| r.id.clone()).collect();
        assert!(ids_a.contains("a1") && ids_a.contains("legacy1") && !ids_a.contains("b1"));

        // Drop a file into InboxB (owned by LibB) AND InboxA (owned by LibA)
        fs::write(watch_b.join("for_b_only.png"), b"\x89PNG\r\n\x1a\nB").unwrap();
        fs::write(watch_a.join("for_a.png"), b"\x89PNG\r\n\x1a\nA").unwrap();

        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline {
            if !received.lock().unwrap().is_empty() {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        // Wait an extra settle beat to confirm InboxB never fires on LibA.
        thread::sleep(Duration::from_millis(450));
        let got_a = received.lock().unwrap().clone();
        assert_eq!(got_a.len(), 1, "only InboxA file must trigger on LibA, got {got_a:?}");
        assert_eq!(got_a[0].0, "a1");
        assert_eq!(got_a[0].1.file_name().and_then(|s| s.to_str()), Some("for_a.png"));

        // 3) Switch to LibB: status now exposes b1/b2/b_offline/legacy1 (NOT a1),
        //    and per-library `enabledByLibraryKey[key_b] = false` cleanly disables LibB while keeping LibA enabled.
        let mut cfg2 = engine.config().clone();
        cfg2.enabled_by_library_key.insert(key_b.clone(), false);
        engine.configure(cfg2).unwrap();
        engine.bind_library(Some(lib_b.clone()));
        let st_b = engine.status();
        assert!(!st_b.enabled, "enabledByLibraryKey[key_b]=false must disable LibB watch");
        assert_eq!(st_b.active_rules, 0);
        let ids_b: HashSet<String> = st_b.config.rules.iter().map(|r| r.id.clone()).collect();
        assert!(ids_b.contains("b1") && ids_b.contains("legacy1") && !ids_b.contains("a1"));

        // 4) Reload watch-rules.json from disk and verify full multi-library persistence.
        let reloaded = WatchEngine::load_config_file(&state_dir);
        assert_eq!(reloaded.rules.len(), 5);
        assert_eq!(reloaded.enabled_by_library_key.get(&key_b), Some(&false));

        engine.stop();
        let _ = fs::remove_dir_all(&base);
    }
}
