//! Three-stage streaming batch / directory-tree importer:
//! - Stage 1 (Off-lock discovery): mixed files + macOS bundle packages + nested directory trees,
//!   self-library recursion guard, optional `(size, sha1)` deduplication, single-transaction folder
//!   tree creation.
//! - Stage 2 (Off-lock bounded parallel copy & probe): `CHUNK_SIZE = 64`, bounded rayon pool
//!   `min(cpus, 6)`, APFS `clonefile(2)` via `copy_entry_fast`, asset header/palette/video probing,
//!   item `metadata.json` write, and `ItemRecord` pre-loading.
//! - Stage 3 (Short-lock batch commit): single unified `Journal` (one `⌘Z` undoes the entire
//!   mixed/tree import), incremental `Library::apply_records_batch` per chunk, `AtomicBool` cancel,
//!   and `>= 250ms` throttled progress callbacks (never invoked while holding any lock).

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};
use trove_core::asset::{clean_name, mtime_path, new_item_meta, probe_asset_for_import, sha1_file, sha1_prefix};
use trove_core::library::{load_item_record, ItemRecord};
use trove_core::meta_probe::{probe_file_v3_with_name, MediaMetaProbeV3};
use trove_core::platform::{is_junk_name, norm_path_str, path_is_inside};
use trove_core::record::DomainMetaSummary;
use trove_core::{Library, LibraryMode};
use trove_store::compound_reconcile::{AudioWaveformPayload, V3ProbeEnrichment};
use trove_store::{
    detect_bundles_in_dir, managed_media_rel_path, AssetUpsert, BundlePolicy, CandidateAsset,
    CompoundHint, FolderRow, PlannedBundle, UndoOp,
};
use trove_types::{
    pack_domain_repr, pack_grammar_compound, AssetDomain, AssetRepresentation, CompoundKind,
};
use trove_write::atomic::{atomic_write_json, jload, new_id, now_ms, ts_name, WResult, WriteError};
use trove_write::files::{copy_entry_fast, load_mtime_map};
use trove_write::folder::ensure_folder_paths_in_meta;
use trove_write::guard::{acquire_write_lock, ensure_writable, rel_in_root};
use trove_write::journal::Journal;
use trove_write::store_ops::build_managed_asset_upsert_from_v3;

pub const CHUNK_SIZE: usize = 64;
const PROGRESS_THROTTLE: Duration = Duration::from_millis(250);
const PREFIX_HASH_BYTES: usize = 8192;

const KNOWN_PACKAGE_EXTS: &[&str] = &[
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
    "app",
    "bundle",
    "framework",
    "plugin",
    "kext",
    "pkg",
    "xcodeproj",
    "xcworkspace",
    "playground",
    "photoslibrary",
    "tvlibrary",
    "musiclibrary",
];

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct BatchImportRequest {
    #[serde(default)]
    pub paths: Vec<String>,
    #[serde(default, rename = "folderId", alias = "folder_id")]
    pub folder_id: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(
        default = "default_true",
        rename = "preserveHierarchy",
        alias = "preserve_hierarchy"
    )]
    pub preserve_hierarchy: bool,
    #[serde(default, rename = "moveSrc", alias = "move", alias = "move_src")]
    pub move_src: bool,
    #[serde(default, rename = "skipDuplicates", alias = "skip_duplicates")]
    pub skip_duplicates: bool,
    #[serde(
        default = "default_true",
        rename = "emulateBackup",
        alias = "emulate_backup"
    )]
    pub emulate_backup: bool,
    #[serde(default, rename = "packagePaths", alias = "package_paths")]
    pub package_paths: Vec<String>,
    #[serde(default)]
    pub overrides: HashMap<String, Value>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ImportJobSnapshot {
    #[serde(rename = "jobId")]
    pub job_id: String,
    pub phase: String,
    pub done: bool,
    pub cancelled: bool,
    #[serde(rename = "totalDiscovered")]
    pub total_discovered: usize,
    pub processed: usize,
    pub imported: usize,
    #[serde(rename = "foldersCreated")]
    pub folders_created: usize,
    #[serde(rename = "skippedDuplicates")]
    pub skipped_duplicates: usize,
    #[serde(rename = "skippedUnsupported")]
    pub skipped_unsupported: usize,
    pub failed: usize,
    #[serde(rename = "currentFile")]
    pub current_file: String,
    pub ids: Vec<String>,
    /// Final event only, aligned with committed asset ids (including mixed directory imports).
    #[serde(default, rename = "importedSources", skip_serializing_if = "Vec::is_empty")]
    pub imported_sources: Vec<String>,
    #[serde(rename = "createdFolders")]
    pub created_folders: Vec<Value>,
    pub skipped: Vec<Value>,
    pub notes: Vec<String>,
    pub journal: Option<String>,
    pub error: Option<String>,
    #[serde(rename = "libRev")]
    pub lib_rev: u64,
}

/// Snapshot of read-only library data taken under a brief read lock before Stage 1.
pub struct LibraryImportPreflight {
    pub lib_path: PathBuf,
    pub mode: LibraryMode,
    pub is_writable: bool,
    pub primary_root_id: String,
    pub fs_folder_rel_dirs: HashMap<String, String>,
    pub existing_ids: HashSet<String>,
    pub valid_folder_ids: HashSet<String>,
    /// Existing alive items grouped by byte size (lazy fallback for EagleLegacy or rows missing SQLite prefix hashes).
    pub size_to_orig_paths: HashMap<u64, Vec<PathBuf>>,
    /// Indexed SQLite `(size_bytes -> Set<content_prefix_sha1 hex>)` eliminating 500k `stat(2)` calls on Store-backed libraries.
    pub store_prefix_hashes: HashMap<u64, HashSet<String>>,
    /// Payload paths for Store rows with `size_bytes > PREFIX_HASH_BYTES` that have `content_prefix_sha1`
    /// but lack `content_sha256`, used for lazy full-hash confirmation on prefix hit (prevents 8 KiB prefix collisions).
    pub store_prefix_paths: HashMap<(u64, String), Vec<PathBuf>>,
    /// Indexed SQLite `content_sha256` hex set for O(1) dedup preflight.
    pub store_sha256s: HashSet<String>,
    /// Byte sizes of alive Store rows that have a valid `content_sha256` digest (gates full-file SHA-256 reads).
    pub store_sha256_sizes: HashSet<u64>,
    pub rev: u64,
}

fn decode_hash_bytes_to_hex(raw: &[u8], expected_raw_len: usize) -> Option<String> {
    if raw.is_empty() {
        return None;
    }
    if raw.len() == expected_raw_len {
        let mut out = String::with_capacity(raw.len() * 2);
        for &b in raw {
            use std::fmt::Write as _;
            let _ = write!(&mut out, "{b:02x}");
        }
        return Some(out);
    }
    // Backward compatibility if a legacy/test row stored ASCII hex text instead of raw digest BLOB.
    if raw.len() == expected_raw_len * 2 && raw.iter().all(|b| b.is_ascii_hexdigit()) {
        if let Ok(s) = std::str::from_utf8(raw) {
            return Some(s.to_ascii_lowercase());
        }
    }
    None
}

fn sha256_file_hex(path: &Path) -> Option<String> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    if trove_core::platform::is_file_dataless(path) {
        return None;
    }
    let mut f = fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        match f.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => hasher.update(&buf[..n]),
            Err(_) => return None,
        }
    }
    Some(format!("{:x}", hasher.finalize()))
}

fn resolve_item_payload_path_nostat(rec: &ItemRecord) -> Option<PathBuf> {
    if let Some(orig) = rec.original.as_ref() {
        return Some(orig.clone());
    }
    if rec.name.is_empty() || rec.ext.is_empty() {
        return None;
    }
    Some(rec.dir.join(format!("{}.{}", rec.name, rec.ext.as_str())))
}

impl LibraryImportPreflight {
    pub fn from_library(lib: &Library, need_dup_index: bool) -> Self {
        let mut size_to_orig_paths: HashMap<u64, Vec<PathBuf>> = HashMap::new();
        let mut store_prefix_hashes: HashMap<u64, HashSet<String>> = HashMap::new();
        let mut store_prefix_paths: HashMap<(u64, String), Vec<PathBuf>> = HashMap::new();
        let mut store_sha256s: HashSet<String> = HashSet::new();
        let mut store_sha256_sizes: HashSet<u64> = HashSet::new();
        let mut is_writable = !lib.has_sync_conflict;
        let mut primary_root_id = if lib.mode == LibraryMode::InPlace {
            "rt_primary".to_string()
        } else {
            "managed".to_string()
        };
        let mut fs_folder_rel_dirs: HashMap<String, String> = HashMap::new();
        for f in &lib.flat_folders {
            if f.source == "fs" {
                fs_folder_rel_dirs.insert(f.id.clone(), f.fs_rel_dir.clone().unwrap_or_default());
            }
        }

        let mut covered_by_store_hash: HashSet<String> = HashSet::new();
        if let Some(ref mtx) = lib.store {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            is_writable = is_writable && guard.is_writable();
            if let Ok(rid) = guard.primary_root_id() {
                primary_root_id = rid;
            }
            if need_dup_index {
                // Single indexed SQLite read — ZERO `stat(2)` syscalls even on 500k libraries!
                // Columns `content_prefix_sha1` (20-byte BLOB) and `content_sha256` (32-byte BLOB)
                // MUST be read as `Option<Vec<u8>>` (with TEXT fallback) so `InvalidColumnType`
                // never silently drops rows.
                if let Ok(mut stmt) = guard.conn().prepare(
                    "SELECT id, size_bytes, content_prefix_sha1, content_sha256
                     FROM assets WHERE is_deleted = 0 AND size_bytes > 0",
                ) {
                    if let Ok(rows) = stmt.query_map([], |r| {
                        let pref_bytes = r
                            .get::<_, Option<Vec<u8>>>(2)
                            .or_else(|_| {
                                r.get::<_, Option<String>>(2)
                                    .map(|o| o.map(String::into_bytes))
                            })?;
                        let sha256_bytes = r
                            .get::<_, Option<Vec<u8>>>(3)
                            .or_else(|_| {
                                r.get::<_, Option<String>>(3)
                                    .map(|o| o.map(String::into_bytes))
                            })?;
                        Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?, pref_bytes, sha256_bytes))
                    }) {
                        for row in rows.flatten() {
                            let (id, sz, pref_bytes, sha256_bytes) = row;
                            if sz <= 0 {
                                continue;
                            }
                            let sz_u = sz as u64;
                            let pref_hex = pref_bytes
                                .as_deref()
                                .and_then(|b| decode_hash_bytes_to_hex(b, 20));
                            let sha256_hex = sha256_bytes
                                .as_deref()
                                .and_then(|b| decode_hash_bytes_to_hex(b, 32));
                            let mut covered = false;
                            if let Some(h256) = sha256_hex {
                                store_sha256s.insert(h256);
                                store_sha256_sizes.insert(sz_u);
                                covered = true;
                            }
                            if let Some(p) = pref_hex {
                                store_prefix_hashes
                                    .entry(sz_u)
                                    .or_default()
                                    .insert(p.clone());
                                if sz_u <= PREFIX_HASH_BYTES as u64 {
                                    // File fits completely in the 8 KiB prefix; prefix hash == full SHA-1.
                                    covered = true;
                                } else if !covered {
                                    // Large file with prefix-only hash in SQLite: record payload path
                                    // (zero `stat`) for lazy full-file verification on prefix hit.
                                    if let Some(payload) = lib
                                        .id_to_idx
                                        .get(&id)
                                        .and_then(|&idx| lib.records.get(idx))
                                        .and_then(resolve_item_payload_path_nostat)
                                    {
                                        store_prefix_paths
                                            .entry((sz_u, p))
                                            .or_default()
                                            .push(payload);
                                        covered = true;
                                    }
                                }
                            }
                            if covered {
                                covered_by_store_hash.insert(id);
                            }
                        }
                    }
                }
            }
        }

        if need_dup_index {
            for rec in &lib.records {
                if rec.is_deleted || covered_by_store_hash.contains(&rec.id) {
                    continue;
                }
                let Some(payload) = resolve_item_payload_path_nostat(rec) else {
                    continue;
                };
                let sz = rec.size.filter(|&s| s > 0).map(|s| s as u64).unwrap_or(0);
                if sz > 0 {
                    size_to_orig_paths.entry(sz).or_default().push(payload);
                }
            }
        }
        Self {
            lib_path: lib.path.clone(),
            mode: lib.mode,
            is_writable,
            primary_root_id,
            fs_folder_rel_dirs,
            existing_ids: lib.id_to_idx.keys().cloned().collect(),
            valid_folder_ids: lib.folder_nodes.keys().cloned().collect(),
            size_to_orig_paths,
            store_prefix_hashes,
            store_prefix_paths,
            store_sha256s,
            store_sha256_sizes,
            rev: lib.rev,
        }
    }
}

/// Host bridge supplied by `trove-ffi` (or standalone callers) to keep library locks short.
pub trait BatchImportHost: Send + Sync + 'static {
    fn preflight(&self, need_dup_index: bool) -> Result<LibraryImportPreflight, String>;
    fn mark_self_write(&self);
    fn commit_chunk(&self, records: Vec<ItemRecord>, meta_changed: bool) -> u64;
    fn emit_event(&self, finished: bool, lib_rev: u64, snapshot: &ImportJobSnapshot);

    /// ManagedV1 hook: create folder hierarchy paths in `catalog.sqlite` without an individual undo entry.
    fn ensure_managed_folders(
        &self,
        _parent_id: Option<&str>,
        _rel_paths: &[Vec<String>],
    ) -> Result<(HashMap<Vec<String>, String>, Vec<FolderRow>, Vec<Value>), String> {
        Err("managed folder import unsupported by host".into())
    }

    /// ManagedV1 hook: persist a chunk of assets into `catalog.sqlite` and incrementally sync memory.
    fn commit_managed_chunk(
        &self,
        _upserts: &[AssetUpsert],
        _records: Vec<ItemRecord>,
        _meta_changed: bool,
    ) -> Result<(Vec<UndoOp>, Vec<UndoOp>, Vec<String>, u64), String> {
        Err("managed chunk commit unsupported by host".into())
    }

    /// ManagedV1 hook: record one unified Undo/Redo entry covering all created folders and imported assets.
    fn finalize_managed_undo(
        &self,
        _op: &str,
        _label: &str,
        _undo_ops: &[UndoOp],
        _redo_ops: &[UndoOp],
        _touched_assets: Vec<String>,
        _touched_folders: Vec<String>,
    ) -> Result<u64, String> {
        Err("managed undo finalize unsupported by host".into())
    }

    /// In-Place hook: incrementally reconcile newly copied physical files/subdirs into SQLite + memory.
    fn reconcile_inplace_paths(&self, _paths: &[PathBuf]) -> Result<u64, String> {
        Ok(0)
    }

    /// Schema v3 hook: atomically persist content-sniffed v3 probe enrichments (`domain`/`subtype`/
    /// `card_grammar`/`traits`/`asset_domain_meta`/`asset_text_content`) and pre-planned compound
    /// bundles (P2/P5/P6) into `catalog.sqlite` and sync in-memory records.
    fn commit_v3_enrichments(
        &self,
        _root_id: &str,
        _enrichments: &[V3ProbeEnrichment],
        _bundles: &[PlannedBundle],
    ) -> Result<u64, String> {
        Ok(0)
    }
}

/// Convert a `MediaMetaProbeV3` into a transactional `V3ProbeEnrichment` bound to `asset_id`.
pub fn build_v3_enrichment(asset_id: &str, v3: &MediaMetaProbeV3) -> V3ProbeEnrichment {
    let domain_meta = v3.domain_meta.clone().map(|mut dm| {
        dm.asset_id = asset_id.to_string();
        dm
    });
    let duration_sec = v3
        .duration_sec
        .or_else(|| v3.base.audio.as_ref().and_then(|a| a.duration_sec));
    let audio_waveform = v3.base.audio.as_ref().and_then(|au| {
        if au.waveform_peaks.is_empty() {
            None
        } else {
            Some(AudioWaveformPayload {
                peaks: au.waveform_peaks.clone(),
                sample_rate: au.sample_rate.map(|v| v as i64),
                bitrate_kbps: au.bitrate_kbps.map(|v| v as i64),
                bpm: au.bpm,
            })
        }
    });
    let text_source_kind = v3.text_source_kind.clone().or_else(|| {
        if v3.extracted_text.is_some() {
            Some(
                if v3.domain == AssetDomain::TextCode {
                    "code"
                } else {
                    "body"
                }
                .to_string(),
            )
        } else {
            None
        }
    });
    V3ProbeEnrichment {
        asset_id: asset_id.to_string(),
        domain: v3.domain as u8,
        subtype: v3.subtype as u8,
        card_grammar: v3.card_grammar as u8,
        traits: v3.traits,
        frame_count: v3.base.frame_count.max(1),
        width: v3.width.map(|w| w as f64),
        height: v3.height.map(|h| h as f64),
        duration_sec,
        raw_preview_offset: v3.base.raw_preview_offset.map(|v| v as i64),
        raw_preview_len: v3.base.raw_preview_len.map(|v| v as i64),
        color_profile: v3.base.color_profile.clone(),
        domain_meta,
        audio_waveform,
        extracted_text: v3.extracted_text.clone(),
        text_source_kind,
        text_segments: v3.text_segments.clone(),
    }
}

/// Apply `MediaMetaProbeV3` taxonomy/traits/domain_meta onto an in-memory `ItemRecord`.
pub fn apply_v3_to_item_record(rec: &mut ItemRecord, v3: &MediaMetaProbeV3) {
    if v3.domain != AssetDomain::Unknown {
        rec.domain_repr = pack_domain_repr(v3.domain, AssetRepresentation::Atomic);
        rec.grammar_compound = pack_grammar_compound(v3.card_grammar, CompoundKind::None);
        rec.subtype = v3.subtype as u8;
    }
    rec.media_flags = (v3.traits & 0xFFFF_FFFF) as u32;
    rec.traits_hi = (v3.traits >> 32) as u32;
    rec.frame_count = v3.base.frame_count.clamp(1, u16::MAX as u32) as u16;
    if let Some(ref dm) = v3.domain_meta {
        rec.domain_meta = DomainMetaSummary::from_store_row(dm);
    }
    if rec.duration.is_none() {
        rec.duration = v3
            .duration_sec
            .or_else(|| v3.base.audio.as_ref().and_then(|a| a.duration_sec))
            .map(|d| d as f32);
    }
    if rec.width.is_none() || rec.height.is_none() {
        if let (Some(w), Some(h)) = (v3.width, v3.height) {
            if w > 0 && h > 0 {
                rec.width = Some(w as f64);
                rec.height = Some(h as f64);
                rec.px = (w as f64) * (h as f64);
            }
        }
    }
}

/// Source-side metadata snapshot for Managed `.trovelib` batch compound bundling.
#[derive(Debug, Clone)]
pub struct ManagedBundleCandidate {
    pub asset_id: String,
    pub src_path: PathBuf,
    pub ext_lower: String,
    pub size_bytes: i64,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub duration_sec: Option<f64>,
    pub mtime_ms: Option<i64>,
    pub hint: CompoundHint,
}

/// Plan deterministic P1–P7 compound bundles for Managed `.trovelib` imports by grouping
/// newly imported items by their **original source directory** and original filename stem
/// (since Managed media files are sharded into separate `media/<shard2>/` directories).
pub fn plan_managed_import_bundles(
    items: &[ManagedBundleCandidate],
    root_id: &str,
) -> Vec<PlannedBundle> {
    if items.len() < 2 {
        return Vec::new();
    }
    let mut by_src_dir: std::collections::BTreeMap<String, Vec<CandidateAsset>> =
        std::collections::BTreeMap::new();
    for it in items {
        let dir_key = it
            .src_path
            .parent()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        let dir_leaf = it
            .src_path
            .parent()
            .and_then(|p| p.file_name())
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string();
        let fname = it
            .src_path
            .file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| it.asset_id.clone());
        let stem = it
            .src_path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or(&fname)
            .to_string();
        by_src_dir.entry(dir_key).or_default().push(CandidateAsset {
            id: it.asset_id.clone(),
            root_id: root_id.to_string(),
            rel_path: fname,
            dir_rel: dir_leaf,
            file_stem: stem,
            ext_lower: it.ext_lower.clone(),
            size_bytes: it.size_bytes,
            width: it.width,
            height: it.height,
            duration_sec: it.duration_sec,
            mtime_ms: it.mtime_ms,
            bundle_policy: BundlePolicy::Auto,
            hint: it.hint.clone(),
        });
    }
    let empty_sup = HashSet::new();
    let mut out = Vec::new();
    for (_dir, cands) in by_src_dir {
        if cands.len() >= 2 {
            out.extend(detect_bundles_in_dir(&cands, &empty_sup));
        }
    }
    out
}

pub struct BatchImportJob {
    cancel: Arc<AtomicBool>,
    state: Arc<Mutex<ImportJobSnapshot>>,
    worker: Option<JoinHandle<()>>,
}

impl BatchImportJob {
    pub fn start(
        req: BatchImportRequest,
        journal_dir: Option<PathBuf>,
        host: Arc<dyn BatchImportHost>,
    ) -> Self {
        let job_id = format!("imp-{}", ts_name());
        let cancel = Arc::new(AtomicBool::new(false));
        let initial = ImportJobSnapshot {
            job_id: job_id.clone(),
            phase: "scanning".into(),
            done: false,
            cancelled: false,
            total_discovered: 0,
            processed: 0,
            imported: 0,
            folders_created: 0,
            skipped_duplicates: 0,
            skipped_unsupported: 0,
            failed: 0,
            current_file: String::new(),
            ids: Vec::new(),
            imported_sources: Vec::new(),
            created_folders: Vec::new(),
            skipped: Vec::new(),
            notes: Vec::new(),
            journal: None,
            error: None,
            lib_rev: 0,
        };
        let state = Arc::new(Mutex::new(initial));
        let cancel_c = cancel.clone();
        let state_c = state.clone();

        let worker = thread::Builder::new()
            .name(format!("trove-import-{}", &job_id))
            .spawn(move || {
                let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    run_pipeline(req, journal_dir, host.clone(), cancel_c, state_c.clone());
                }));
                if res.is_err() {
                    let snap = {
                        let mut g = state_c.lock().unwrap_or_else(|e| e.into_inner());
                        if !g.done {
                            g.phase = "failed".into();
                            g.done = true;
                            g.error = Some("导入任务内部异常终止".into());
                        }
                        g.clone()
                    };
                    host.emit_event(true, snap.lib_rev, &snap);
                }
            })
            .ok();

        Self {
            cancel,
            state,
            worker,
        }
    }

    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::Release);
    }

    pub fn status_snapshot(&self) -> ImportJobSnapshot {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn wait_and_close(&mut self) {
        if let Some(h) = self.worker.take() {
            let _ = h.join();
        }
    }
}

impl Drop for BatchImportJob {
    fn drop(&mut self) {
        self.cancel();
        self.wait_and_close();
    }
}

#[derive(Debug, Clone)]
struct DiscoveredEntry {
    src_path: PathBuf,
    raw_src: String,
    rel_folder: Option<Vec<String>>,
    is_package_dir: bool,
    size_bytes: u64,
}

fn append_unfinished(
    entries: &[DiscoveredEntry],
    sources: &[String],
    skipped: &mut Vec<Value>,
    error: Option<&str>,
) {
    let done: HashSet<_> = sources
        .iter()
        .map(String::as_str)
        .chain(
            skipped
                .iter()
                .filter(|v| v["kind"] == "failed")
                .filter_map(|v| v["path"].as_str()),
        )
        .collect();
    let mut remaining = Vec::new();
    for entry in entries {
        let path = entry.src_path.to_string_lossy();
        if !done.contains(path.as_ref()) && !done.contains(entry.raw_src.as_str()) {
            remaining.push(json!({
                "path": entry.raw_src,
                "reason": error.unwrap_or_default(),
                "kind": if error.is_some() { "failed" } else { "cancelled" }
            }));
        }
    }
    skipped.extend(remaining);
}

fn is_known_package_ext(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .is_some_and(|e| KNOWN_PACKAGE_EXTS.contains(&e.as_str()))
}

fn is_library_bundle_dir(path: &Path) -> bool {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    if ext == "trovelib" {
        return true;
    }
    ext == "library" && path.join("metadata.json").is_file() && path.join("images").is_dir()
}

fn dir_size_bytes(root: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![root.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(rd) = fs::read_dir(&d) else {
            continue;
        };
        for e in rd.flatten() {
            let nm = e.file_name().to_string_lossy().into_owned();
            if is_junk_name(&nm) {
                continue;
            }
            let Ok(ft) = e.file_type() else { continue };
            if ft.is_dir() {
                stack.push(e.path());
            } else if ft.is_file() || (ft.is_symlink() && e.path().is_file()) {
                if let Ok(md) = fs::metadata(e.path()) {
                    total = total.saturating_add(md.len());
                }
            }
        }
    }
    total
}

/// Deterministic content SHA-1 over a macOS directory package bundle (sorted relative subdir
/// structure + sorted relative file paths, byte lengths, and streamed file bytes).
fn dir_bundle_sha1(root: &Path) -> Result<String, String> {
    use sha1::{Digest, Sha1};
    use std::io::Read;

    let mut rel_dirs: Vec<String> = Vec::new();
    let mut rel_files: Vec<(String, PathBuf)> = Vec::new();
    let mut stack: Vec<(PathBuf, String)> = vec![(root.to_path_buf(), String::new())];
    while let Some((dir, prefix)) = stack.pop() {
        let rd = fs::read_dir(&dir).map_err(|e| format!("read_dir failed: {e}"))?;
        for entry in rd.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if is_junk_name(&name) {
                continue;
            }
            let rel = if prefix.is_empty() {
                name
            } else {
                format!("{prefix}/{name}")
            };
            let p = entry.path();
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if ft.is_dir() {
                rel_dirs.push(rel.clone());
                stack.push((p, rel));
            } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                rel_files.push((rel, p));
            }
        }
    }
    rel_dirs.sort();
    rel_files.sort_by(|a, b| a.0.cmp(&b.0));

    let mut hasher = Sha1::new();
    hasher.update(b"TROVE-DIR-BUNDLE-V1\0");
    for d in &rel_dirs {
        hasher.update(b"D:");
        hasher.update(d.as_bytes());
        hasher.update(b"\0");
    }
    let mut buf = [0u8; 64 * 1024];
    for (rel, abs) in &rel_files {
        if trove_core::platform::is_file_dataless(abs) {
            return Err("cloud-evicted dataless file in package bundle".into());
        }
        let mut f = fs::File::open(abs).map_err(|e| format!("open failed: {e}"))?;
        let len = f.metadata().map(|m| m.len()).unwrap_or(0);
        hasher.update(b"F:");
        hasher.update(rel.as_bytes());
        hasher.update(b"\0");
        hasher.update(len.to_le_bytes());
        loop {
            let n = f.read(&mut buf).map_err(|e| format!("read failed: {e}"))?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        hasher.update(b"\0");
    }
    Ok(format!("{:x}", hasher.finalize()))
}

struct DupChecker {
    lib_size_paths: HashMap<u64, Vec<PathBuf>>,
    /// Indexed SQLite `(size_bytes -> Set<content_prefix_sha1 hex>)` (zero disk `stat`!).
    store_prefix_hashes: HashMap<u64, HashSet<String>>,
    /// Existing payload paths for prefix-only rows with `size_bytes > PREFIX_HASH_BYTES`.
    store_prefix_paths: HashMap<(u64, String), Vec<PathBuf>>,
    /// Lazy full-SHA1 cache for prefix-hit existing files in `store_prefix_paths`.
    store_prefix_full_cache: HashMap<PathBuf, Option<String>>,
    /// Indexed SQLite `content_sha256` hex set.
    store_sha256s: HashSet<String>,
    /// Byte sizes present among SQLite rows with `content_sha256`.
    store_sha256_sizes: HashSet<u64>,
    /// Cached `(size -> Vec<(prefix_sha1, Option<full_sha1>, PathBuf)>)` for regular files.
    lib_hash_cache: HashMap<u64, Vec<(String, Option<String>, PathBuf)>>,
    /// Cached `(size -> Set<bundle_sha1>)` for macOS directory package bundles.
    lib_dir_hash_cache: HashMap<u64, HashSet<String>>,
    batch_full_hashes: HashSet<(u64, String)>,
    batch_dir_hashes: HashSet<(u64, String)>,
    skipped_cloud_evicted: usize,
}

impl DupChecker {
    fn new(
        lib_size_paths: HashMap<u64, Vec<PathBuf>>,
        store_prefix_hashes: HashMap<u64, HashSet<String>>,
        store_prefix_paths: HashMap<(u64, String), Vec<PathBuf>>,
        store_sha256s: HashSet<String>,
        store_sha256_sizes: HashSet<u64>,
    ) -> Self {
        Self {
            lib_size_paths,
            store_prefix_hashes,
            store_prefix_paths,
            store_prefix_full_cache: HashMap::new(),
            store_sha256s,
            store_sha256_sizes,
            lib_hash_cache: HashMap::new(),
            lib_dir_hash_cache: HashMap::new(),
            batch_full_hashes: HashSet::new(),
            batch_dir_hashes: HashSet::new(),
            skipped_cloud_evicted: 0,
        }
    }

    /// Returns `true` if `path` (regular file or macOS directory package bundle) duplicates an
    /// existing library item or an earlier item in this same batch; otherwise records it.
    /// Never opens cloud-evicted (`SF_DATALESS` or `.icloud`) files.
    fn check_and_record(&mut self, path: &Path, size: u64, is_pkg: bool) -> bool {
        if trove_core::platform::is_cloud_evicted_path(path) {
            self.skipped_cloud_evicted += 1;
            return false;
        }
        if is_pkg || path.is_dir() {
            return self.check_and_record_dir_bundle(path, size);
        }
        if size == 0 {
            return false;
        }
        let Ok(cand_prefix) = sha1_prefix(path, PREFIX_HASH_BYTES) else {
            return false;
        };
        let mut cand_full: Option<String> = if size <= PREFIX_HASH_BYTES as u64 {
            Some(cand_prefix.clone())
        } else {
            None
        };

        // 0a) O(1) indexed SQLite prefix-hash check for files <= 8 KiB (where prefix IS the full file).
        let store_prefix_hit = self
            .store_prefix_hashes
            .get(&size)
            .is_some_and(|pref_set| pref_set.contains(&cand_prefix));
        if store_prefix_hit && size <= PREFIX_HASH_BYTES as u64 {
            return true;
        }

        // 0b) O(1) indexed SQLite full `content_sha256` check (gated by matching byte size).
        if !self.store_sha256s.is_empty()
            && (self.store_sha256_sizes.is_empty() || self.store_sha256_sizes.contains(&size))
        {
            if let Some(h) = sha256_file_hex(path) {
                if self.store_sha256s.contains(&h) {
                    return true;
                }
            }
        }

        // 0c) Large file (`size > 8 KiB`) hit a SQLite `content_prefix_sha1`: MUST verify full
        // file hash/content before declaring duplicate (prevents 8 KiB prefix-collision false positives!).
        if store_prefix_hit && size > PREFIX_HASH_BYTES as u64 {
            if let Some(ex_paths) = self.store_prefix_paths.get(&(size, cand_prefix.clone())) {
                for ex_path in ex_paths {
                    if trove_core::platform::is_cloud_evicted_path(ex_path) {
                        self.skipped_cloud_evicted += 1;
                        continue;
                    }
                    if cand_full.is_none() {
                        cand_full = sha1_file(path).ok();
                    }
                    let ex_full = self
                        .store_prefix_full_cache
                        .entry(ex_path.clone())
                        .or_insert_with(|| sha1_file(ex_path).ok());
                    if let (Some(ref cf), Some(ef)) = (&cand_full, ex_full.as_deref()) {
                        if cf == ef {
                            return true;
                        }
                    }
                }
            }
        }

        // 1) Check against existing library regular files of identical size (skip cloud-evicted items!)
        if let Some(existing_paths) = self.lib_size_paths.get(&size) {
            let mut evicted_here = 0usize;
            let cache_entry = self.lib_hash_cache.entry(size).or_insert_with(|| {
                existing_paths
                    .iter()
                    .filter(|p| {
                        if trove_core::platform::is_cloud_evicted_path(p) {
                            evicted_here += 1;
                            return false;
                        }
                        p.is_file()
                    })
                    .filter_map(|p| {
                        let pref = sha1_prefix(p, PREFIX_HASH_BYTES).ok()?;
                        let full = if size <= PREFIX_HASH_BYTES as u64 {
                            Some(pref.clone())
                        } else {
                            None
                        };
                        Some((pref, full, p.clone()))
                    })
                    .collect()
            });
            self.skipped_cloud_evicted += evicted_here;
            for (ex_pref, ex_full_opt, ex_path) in cache_entry.iter_mut() {
                if *ex_pref != cand_prefix {
                    continue;
                }
                if cand_full.is_none() {
                    cand_full = sha1_file(path).ok();
                }
                if ex_full_opt.is_none() {
                    if trove_core::platform::is_file_dataless(ex_path) {
                        self.skipped_cloud_evicted += 1;
                        continue;
                    }
                    *ex_full_opt = sha1_file(ex_path).ok();
                }
                if let (Some(ref cf), Some(ef)) = (&cand_full, ex_full_opt.as_deref()) {
                    if cf == ef {
                        return true;
                    }
                }
            }
        }

        // 2) Check against earlier items in the same import batch
        if cand_full.is_none() {
            cand_full = sha1_file(path).ok();
        }
        if let Some(cf) = cand_full {
            if !self.batch_full_hashes.insert((size, cf)) {
                return true;
            }
        }
        false
    }

    fn check_and_record_dir_bundle(&mut self, path: &Path, size: u64) -> bool {
        let Ok(cand_hash) = dir_bundle_sha1(path) else {
            return false;
        };

        // 1) Check against existing library directory package bundles of identical byte size
        if let Some(existing_paths) = self.lib_size_paths.get(&size) {
            let dir_hashes = self.lib_dir_hash_cache.entry(size).or_insert_with(|| {
                existing_paths
                    .iter()
                    .filter(|p| p.is_dir())
                    .filter_map(|p| dir_bundle_sha1(p).ok())
                    .collect()
            });
            if dir_hashes.contains(&cand_hash) {
                return true;
            }
        }

        // 2) Check against earlier directory packages in the same import batch
        if !self.batch_dir_hashes.insert((size, cand_hash)) {
            return true;
        }
        false
    }
}

struct PreparedChunkItem {
    iid: String,
    src_path: PathBuf,
    item_dir: PathBuf,
    dst_entry: PathBuf,
    record: ItemRecord,
    moved_external: bool,
}

struct ImportProgressTracker {
    state: Arc<Mutex<ImportJobSnapshot>>,
    host: Arc<dyn BatchImportHost>,
    cancel: Arc<AtomicBool>,
    last_emit: Instant,
}

impl ImportProgressTracker {
    fn new(
        state: Arc<Mutex<ImportJobSnapshot>>,
        host: Arc<dyn BatchImportHost>,
        cancel: Arc<AtomicBool>,
    ) -> Self {
        Self {
            state,
            host,
            cancel,
            last_emit: Instant::now() - PROGRESS_THROTTLE,
        }
    }

    fn is_cancelled(&self) -> bool {
        self.cancel.load(Ordering::Acquire)
    }

    fn current_rev(&self) -> u64 {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).lib_rev
    }

    fn set_lib_rev(&self, rev: u64) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).lib_rev = rev;
    }

    fn set_phase(&self, phase: &str) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).phase = phase.into();
    }

    fn maybe_emit(&mut self, force: bool) {
        if force || self.last_emit.elapsed() >= PROGRESS_THROTTLE {
            let snap = self.state.lock().unwrap_or_else(|e| e.into_inner()).clone();
            self.host.emit_event(false, snap.lib_rev, &snap);
            self.last_emit = Instant::now();
        }
    }

    fn begin_importing(&mut self, folders_created: usize, created_folders: &[Value]) {
        {
            let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
            g.phase = "importing".into();
            g.folders_created = folders_created;
            g.created_folders = created_folders.to_vec();
        }
        self.maybe_emit(true);
    }

    #[allow(clippy::too_many_arguments)]
    fn update_chunk_progress(
        &mut self,
        processed: usize,
        imported: usize,
        failed: usize,
        current_file: String,
        skipped: &[Value],
        new_rev: u64,
        was_cancelled: bool,
    ) -> bool {
        let cancelled = was_cancelled || self.is_cancelled();
        {
            let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
            g.processed = processed;
            g.imported = imported;
            g.failed = failed;
            g.current_file = current_file;
            g.skipped = skipped.to_vec();
            g.lib_rev = new_rev;
            g.cancelled = cancelled;
        }
        self.maybe_emit(false);
        cancelled
    }

    fn finish_error(&self, msg: String) {
        let snap = {
            let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
            g.phase = "failed".into();
            g.done = true;
            g.error = Some(msg);
            g.clone()
        };
        self.host.emit_event(true, snap.lib_rev, &snap);
    }

    #[allow(clippy::too_many_arguments)]
    fn finalize(
        &self,
        processed: usize,
        imported_ids: Vec<String>,
        imported_sources: Vec<String>,
        folders_created: usize,
        skipped_dup: usize,
        skipped_unsup: usize,
        failed: usize,
        created_folders: Vec<Value>,
        skipped: Vec<Value>,
        notes: Vec<String>,
        journal: Option<String>,
        final_err: Option<String>,
        was_cancelled: bool,
    ) {
        let snap = {
            let mut g = self.state.lock().unwrap_or_else(|e| e.into_inner());
            g.processed = processed;
            g.imported = imported_ids.len();
            g.folders_created = folders_created;
            g.skipped_duplicates = skipped_dup;
            g.skipped_unsupported = skipped_unsup;
            g.failed = failed;
            g.ids = imported_ids;
            g.imported_sources = imported_sources;
            g.created_folders = created_folders;
            g.skipped = skipped;
            g.notes = notes;
            g.journal = journal;
            g.error = final_err.clone();
            g.cancelled = was_cancelled;
            g.done = true;
            g.phase = if final_err.is_some() {
                "failed".into()
            } else if was_cancelled {
                "cancelled".into()
            } else {
                "completed".into()
            };
            g.clone()
        };
        self.host.emit_event(true, snap.lib_rev, &snap);
    }
}

fn build_import_thread_pool() -> Result<rayon::ThreadPool, String> {
    let workers = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .clamp(1, 6);
    rayon::ThreadPoolBuilder::new()
        .num_threads(workers)
        .build()
        .map_err(|e| format!("创建导入线程池失败：{e}"))
}

fn remove_moved_sources(pending_move_removals: Vec<PathBuf>, notes: &mut Vec<String>) {
    for src in pending_move_removals {
        let rm_res = if src.is_dir() {
            fs::remove_dir_all(&src)
        } else {
            fs::remove_file(&src)
        };
        if let Err(e) = rm_res {
            notes.push(format!(
                "移除源文件失败（已保留副本）：{} ({e})",
                src.display()
            ));
        }
    }
}

fn plan_chunk_ids<'a>(
    chunk: &'a [DiscoveredEntry],
    used_ids: &mut HashSet<String>,
    rel_to_fid: &HashMap<Vec<String>, String>,
    root_folder_id: Option<&str>,
) -> Vec<(String, &'a DiscoveredEntry, Vec<String>)> {
    let mut planned = Vec::with_capacity(chunk.len());
    for entry in chunk {
        let iid = new_id(used_ids);
        used_ids.insert(iid.clone());
        let fvec: Vec<String> = if let Some(ref rel) = entry.rel_folder {
            rel_to_fid.get(rel).cloned().into_iter().collect()
        } else {
            root_folder_id
                .map(|s| vec![s.to_string()])
                .unwrap_or_default()
        };
        planned.push((iid, entry, fvec));
    }
    planned
}

/// Shared V3 probe + NFO attach + V2 media_ext merge + `ItemRecord` construction used by
/// both ManagedV1 (`.trovelib`) and In-Place import pipelines (zero double disk I/O).
#[allow(clippy::too_many_arguments)]
fn build_imported_record_from_v3(
    iid: &str,
    src_path: &Path,
    dst: &Path,
    lib_root: &Path,
    media_root: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size: u64,
    is_package_dir: bool,
    tags: &[String],
    folders: &[String],
    now: i64,
    ov: Option<&serde_json::Map<String, Value>>,
    root_id_override: Option<&str>,
) -> (AssetUpsert, ItemRecord, Option<V3ProbeEnrichment>, CompoundHint) {
    let orig_fname = src_path.file_name().and_then(|s| s.to_str());
    let v3_opt = if is_package_dir {
        None
    } else {
        let mut v3 = probe_file_v3_with_name(dst, orig_fname);
        trove_core::meta_probe::attach_nfo_from_source_path(src_path, &mut v3);
        Some(v3)
    };
    let (mut upsert, v2_ext) = build_managed_asset_upsert_from_v3(
        iid,
        dst,
        rel_path,
        name,
        ext,
        size,
        is_package_dir,
        tags,
        folders,
        now,
        ov,
        v3_opt.as_ref(),
    );
    if let Some(rid) = root_id_override {
        upsert.asset.root_id = rid.to_string();
    }
    let (v3_enrichment, compound_hint) = if let Some(ref v3) = v3_opt {
        let mut enr = build_v3_enrichment(iid, v3);
        if let Some(ref v2) = v2_ext {
            enr.traits |= v2.media_flags as u64;
            enr.frame_count = enr.frame_count.max(v2.frame_count);
            if enr.raw_preview_offset.is_none() {
                enr.raw_preview_offset = v2.raw_preview_offset;
                enr.raw_preview_len = v2.raw_preview_len;
            }
            if enr.color_profile.is_none() {
                enr.color_profile = v2.color_profile.clone();
            }
        }
        let mut hint = v3.compound_hint.clone().unwrap_or_default();
        if hint.duration_sec.is_none() {
            hint.duration_sec = upsert.asset.duration_sec;
        }
        (Some(enr), hint)
    } else {
        (None, CompoundHint::default())
    };
    let mut rec = ItemRecord::from_store_row(
        0,
        lib_root,
        media_root,
        &upsert.asset,
        upsert.folder_ids.clone(),
        upsert.tags.clone(),
        Vec::new(),
    );
    if let Some(ref v3) = v3_opt {
        apply_v3_to_item_record(&mut rec, v3);
    }
    if let Some(ref v2) = v2_ext {
        rec.media_flags |= v2.media_flags;
        rec.frame_count = rec
            .frame_count
            .max(v2.frame_count.clamp(1, u16::MAX as u32) as u16);
    }
    (upsert, rec, v3_enrichment, compound_hint)
}

fn run_pipeline(
    req: BatchImportRequest,
    journal_dir: Option<PathBuf>,
    host: Arc<dyn BatchImportHost>,
    cancel: Arc<AtomicBool>,
    state: Arc<Mutex<ImportJobSnapshot>>,
) {
    let mut tracker = ImportProgressTracker::new(state, host, cancel);

    // --- Preflight ---
    let preflight = match tracker.host.preflight(req.skip_duplicates) {
        Ok(p) => p,
        Err(e) => {
            tracker.finish_error(e);
            return;
        }
    };
    let lib_path = fs::canonicalize(&preflight.lib_path)
        .unwrap_or_else(|_| preflight.lib_path.clone());
    if preflight.mode == LibraryMode::InPlace {
        if !preflight.is_writable {
            tracker.finish_error("原位库当前处于离线只读或云同步冲突保护态，拒绝写入".into());
            return;
        }
        if !lib_path.is_dir() {
            tracker.finish_error(format!("原位库根目录不存在或已离线：{}", lib_path.display()));
            return;
        }
    } else if let Err(e) = ensure_writable(&lib_path, false) {
        tracker.finish_error(e.to_string());
        return;
    }
    let root_folder_id = req
        .folder_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(fid) = root_folder_id {
        if !preflight.valid_folder_ids.contains(fid) {
            tracker.finish_error(format!("文件夹不存在：{fid}"));
            return;
        }
    }

    let clean_tags: Vec<String> = req
        .tags
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();

    let pkg_norm_set: HashSet<String> = req
        .package_paths
        .iter()
        .map(|p| norm_path_str(Path::new(p)))
        .collect();

    // --- Stage 1: Off-lock discovery & dedup ---
    let mut entries: Vec<DiscoveredEntry> = Vec::new();
    let mut folder_paths: Vec<Vec<String>> = Vec::new();
    let mut seen_src_norm: HashSet<String> = HashSet::new();
    let mut dup_checker = if req.skip_duplicates {
        Some(DupChecker::new(
            preflight.size_to_orig_paths,
            preflight.store_prefix_hashes,
            preflight.store_prefix_paths,
            preflight.store_sha256s,
            preflight.store_sha256_sizes,
        ))
    } else {
        None
    };
    let mut skipped_list: Vec<Value> = Vec::new();
    let mut skipped_dup = 0usize;
    let mut skipped_unsup = 0usize;
    let mut failed_cnt = 0usize;

    let mut enqueue_single = |src: PathBuf,
                              raw_src: String,
                              rel_folder: Option<Vec<String>>,
                              is_pkg: bool,
                              entries: &mut Vec<DiscoveredEntry>,
                              skipped_list: &mut Vec<Value>,
                              skipped_dup: &mut usize| {
        let norm = norm_path_str(&src);
        if !seen_src_norm.insert(norm) {
            *skipped_dup += 1;
            skipped_list.push(json!({"path": raw_src, "reason": "重复路径，已跳过", "kind": "duplicate"}));
            return;
        }
        let sz = if is_pkg {
            dir_size_bytes(&src)
        } else {
            fs::metadata(&src).map(|m| m.len()).unwrap_or(0)
        };
        if let Some(ref mut dc) = dup_checker {
            if dc.check_and_record(&src, sz, is_pkg) {
                *skipped_dup += 1;
                skipped_list.push(json!({"path": raw_src, "reason": "内容重复，已跳过", "kind": "duplicate"}));
                return;
            }
        }
        entries.push(DiscoveredEntry {
            src_path: src,
            raw_src,
            rel_folder,
            is_package_dir: is_pkg,
            size_bytes: sz,
        });
    };

    for raw in &req.paths {
        if tracker.is_cancelled() {
            break;
        }
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let p = PathBuf::from(trimmed);
        if path_is_inside(&p, &lib_path) || path_is_inside(&lib_path, &p) {
            failed_cnt += 1;
            skipped_list.push(json!({
                "path": trimmed,
                "reason": "路径在当前资源库内或为资源库祖先目录，已拦截",
                "kind": "inside_library"
            }));
            continue;
        }
        if !p.exists() {
            failed_cnt += 1;
            skipped_list.push(json!({"path": trimmed, "reason": "路径不存在", "kind": "failed"}));
            continue;
        }
        if p.is_dir() {
            if is_library_bundle_dir(&p) {
                skipped_unsup += 1;
                skipped_list.push(json!({
                    "path": trimmed,
                    "reason": "检测到外部资源库包体，已跳过",
                    "kind": "unsupported"
                }));
                continue;
            }
            let norm = norm_path_str(&p);
            if pkg_norm_set.contains(&norm) || is_known_package_ext(&p) {
                enqueue_single(
                    p,
                    trimmed.to_string(),
                    None,
                    true,
                    &mut entries,
                    &mut skipped_list,
                    &mut skipped_dup,
                );
                continue;
            }
            // Regular directory: walk recursively
            let root_name = p
                .file_name()
                .and_then(|s| s.to_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("import")
                .to_string();
            let mut stack: Vec<(PathBuf, Vec<String>)> = vec![(p.clone(), vec![root_name])];
            while let Some((cur_dir, rel_chain)) = stack.pop() {
                if tracker.is_cancelled() {
                    break;
                }
                if req.preserve_hierarchy {
                    folder_paths.push(rel_chain.clone());
                }
                let Ok(rd) = fs::read_dir(&cur_dir) else {
                    continue;
                };
                let mut child_dirs: Vec<(String, PathBuf)> = Vec::new();
                let mut child_files: Vec<(String, PathBuf, bool)> = Vec::new();
                for e in rd.flatten() {
                    let nm = e.file_name().to_string_lossy().into_owned();
                    if nm.starts_with('.') || is_junk_name(&nm) {
                        continue;
                    }
                    let cp = e.path();
                    if path_is_inside(&cp, &lib_path) || path_is_inside(&lib_path, &cp) {
                        failed_cnt += 1;
                        skipped_list.push(json!({
                            "path": cp.to_string_lossy(),
                            "reason": "路径在当前资源库内，已跳过",
                            "kind": "inside_library"
                        }));
                        continue;
                    }
                    let Ok(ft) = e.file_type() else { continue };
                    if ft.is_dir() {
                        if is_library_bundle_dir(&cp) {
                            skipped_unsup += 1;
                            skipped_list.push(json!({
                                "path": cp.to_string_lossy(),
                                "reason": "跳过子目录中的资源库包体",
                                "kind": "unsupported"
                            }));
                            continue;
                        }
                        let cnorm = norm_path_str(&cp);
                        if pkg_norm_set.contains(&cnorm) || is_known_package_ext(&cp) {
                            child_files.push((nm, cp, true));
                        } else {
                            child_dirs.push((nm, cp));
                        }
                    } else if ft.is_file() || (ft.is_symlink() && cp.is_file()) {
                        child_files.push((nm, cp, false));
                    }
                }
                child_files.sort_by(|a, b| a.0.cmp(&b.0));
                child_dirs.sort_by(|a, b| b.0.cmp(&a.0)); // reverse for LIFO stack -> sorted order
                let target_rel = if req.preserve_hierarchy {
                    Some(rel_chain.clone())
                } else {
                    None
                };
                for (_, fp, is_pkg) in child_files {
                    let raw_s = fp.to_string_lossy().into_owned();
                    enqueue_single(
                        fp,
                        raw_s,
                        target_rel.clone(),
                        is_pkg,
                        &mut entries,
                        &mut skipped_list,
                        &mut skipped_dup,
                    );
                }
                for (dnm, dp) in child_dirs {
                    let mut next_rel = rel_chain.clone();
                    next_rel.push(dnm);
                    stack.push((dp, next_rel));
                }
            }
        } else if p.is_file() {
            enqueue_single(
                p,
                trimmed.to_string(),
                None,
                false,
                &mut entries,
                &mut skipped_list,
                &mut skipped_dup,
            );
        } else {
            skipped_unsup += 1;
            skipped_list.push(json!({"path": trimmed, "reason": "不支持的条目类型", "kind": "unsupported"}));
        }
    }

    let total_discovered = entries.len();
    {
        let mut g = tracker.state.lock().unwrap_or_else(|e| e.into_inner());
        g.total_discovered = total_discovered;
        g.skipped_duplicates = skipped_dup;
        g.skipped_unsupported = skipped_unsup;
        g.failed = failed_cnt;
        g.skipped = skipped_list.clone();
        g.lib_rev = preflight.rev;
    }

    if tracker.is_cancelled() {
        append_unfinished(&entries, &[], &mut skipped_list, None);
        tracker.finalize(
            0, Vec::new(), Vec::new(), 0, skipped_dup, skipped_unsup, failed_cnt, Vec::new(), skipped_list,
            Vec::new(), None, None, true,
        );
        return;
    }

    if entries.is_empty() && folder_paths.is_empty() {
        tracker.finalize(
            0, Vec::new(), Vec::new(), 0, skipped_dup, skipped_unsup, failed_cnt, Vec::new(), skipped_list,
            Vec::new(), None, None, false,
        );
        return;
    }

    // Acquire inter-process write lock for the duration of the import transaction.
    let _write_lock = match acquire_write_lock(&lib_path) {
        Ok(g) => g,
        Err(e) => {
            tracker.finish_error(e.to_string());
            return;
        }
    };

    if preflight.mode == LibraryMode::ManagedV1 {
        run_managed_v1_import(
            &lib_path,
            root_folder_id,
            &clean_tags,
            &req,
            &entries,
            &folder_paths,
            preflight.existing_ids,
            skipped_list,
            skipped_dup,
            skipped_unsup,
            failed_cnt,
            &mut tracker,
        );
        return;
    }

    // P0 SAFETY BRANCH: In-Place mode NEVER writes `images/*.info`, `metadata.json`, or `mtime.json`
    // inside the user's mounted directory!
    if preflight.mode == LibraryMode::InPlace {
        run_inplace_import(
            &lib_path,
            root_folder_id,
            &preflight.primary_root_id,
            &preflight.fs_folder_rel_dirs,
            &clean_tags,
            &req,
            &entries,
            preflight.existing_ids,
            skipped_list,
            skipped_dup,
            skipped_unsup,
            failed_cnt,
            &mut tracker,
        );
        return;
    }

    let jdir = journal_dir.unwrap_or_else(|| lib_path.parent().unwrap_or(&lib_path).join("m2-journal"));
    if let Err(e) = fs::create_dir_all(&jdir) {
        tracker.finish_error(format!("mkdir journal: {e}"));
        return;
    }

    let t = now_ms();
    let op_name = if folder_paths.is_empty() {
        "import"
    } else {
        "import-tree"
    };
    let mut journal = Journal::new(jdir.join(format!("{}-{op_name}.json", ts_name())));
    if let Err(e) = journal.backup(&mtime_path(&lib_path), &lib_path) {
        tracker.finish_error(e.to_string());
        return;
    }

    let meta_path = lib_path.join("metadata.json");
    let mut rel_to_fid: HashMap<Vec<String>, String> = HashMap::new();
    let mut created_folders: Vec<Value> = Vec::new();
    let mut any_folder_created = false;
    let mut new_folders_count = 0usize;

    if !folder_paths.is_empty() && req.preserve_hierarchy {
        let mut meta = match jload(&meta_path) {
            Ok(v) => v,
            Err(e) => {
                tracker.finish_error(e.to_string());
                return;
            }
        };
        match ensure_folder_paths_in_meta(&mut meta, root_folder_id, &folder_paths, t) {
            Ok((made, summary, created_any)) => {
                rel_to_fid = made;
                new_folders_count = summary
                    .iter()
                    .filter(|v| v.get("reused").and_then(|b| b.as_bool()) == Some(false))
                    .count();
                created_folders = summary;
                any_folder_created = created_any;
                if any_folder_created {
                    if let Err(e) = journal.backup(&meta_path, &lib_path) {
                        tracker.finish_error(e.to_string());
                        return;
                    }
                    tracker.host.mark_self_write();
                    if let Err(e) = atomic_write_json(&meta, &meta_path) {
                        tracker.finish_error(e.to_string());
                        return;
                    }
                    tracker.host.mark_self_write();
                }
            }
            Err(e) => {
                tracker.finish_error(e.to_string());
                return;
            }
        }
    } else if req.emulate_backup && meta_path.is_file() {
        let _ = journal.backup_with_restorable(&meta_path, &lib_path, false);
    }

    tracker.begin_importing(new_folders_count, &created_folders);

    let pool = match build_import_thread_pool() {
        Ok(p) => p,
        Err(e) => {
            tracker.finish_error(e);
            return;
        }
    };

    let mut used_ids = preflight.existing_ids;
    let mut mtime = load_mtime_map(&lib_path);
    let mut imported_ids: Vec<String> = Vec::new();
    let mut imported_sources = Vec::new();
    let mut pending_move_removals: Vec<PathBuf> = Vec::new();
    let mut notes: Vec<String> = Vec::new();
    let mut meta_pending_sync = any_folder_created;
    let mut processed = 0usize;
    let mut was_cancelled = false;

    // --- Stage 2 + Stage 3: Chunk=64 parallel prepare -> short-lock commit ---
    for chunk in entries.chunks(CHUNK_SIZE) {
        if tracker.is_cancelled() {
            was_cancelled = true;
            break;
        }

        let planned_chunk = plan_chunk_ids(chunk, &mut used_ids, &rel_to_fid, root_folder_id);

        tracker.host.mark_self_write();
        let lib_ref = &lib_path;
        let tags_ref = &clean_tags;
        let overrides_ref = &req.overrides;
        let move_src = req.move_src;
        let cancel_ref = &tracker.cancel;

        let chunk_outcomes: Vec<Result<Option<PreparedChunkItem>, (String, String)>> =
            pool.install(|| {
                planned_chunk
                    .into_par_iter()
                    .map(|(iid, entry, folders_vec)| {
                        if cancel_ref.load(Ordering::Acquire) {
                            return Ok(None);
                        }
                        let dir = lib_ref.join("images").join(format!("{iid}.info"));
                        if dir.exists() {
                            return Err((entry.raw_src.clone(), "目标目录已存在".into()));
                        }
                        let ext = entry
                            .src_path
                            .extension()
                            .and_then(|s| s.to_str())
                            .map(str::to_lowercase)
                            .unwrap_or_default();
                        let raw_fname = entry
                            .src_path
                            .file_name()
                            .map(|s| s.to_string_lossy().into_owned())
                            .unwrap_or_else(|| iid.clone());
                        let (name, stored_fname) =
                            if raw_fname.eq_ignore_ascii_case("metadata.json") {
                                ("metadata_import".to_string(), "metadata_import.json".to_string())
                            } else {
                                let n = entry
                                    .src_path
                                    .file_stem()
                                    .and_then(|s| s.to_str())
                                    .unwrap_or(&iid)
                                    .to_string();
                                (n, raw_fname)
                            };

                        let work_res: WResult<PreparedChunkItem> = (|| {
                            fs::create_dir_all(&dir)
                                .map_err(|e| WriteError::Io(format!("mkdir item: {e}")))?;
                            let dst = dir.join(&stored_fname);
                            copy_entry_fast(&entry.src_path, &dst)?;
                            let size = if entry.is_package_dir {
                                entry.size_bytes
                            } else {
                                fs::metadata(&dst).map(|m| m.len()).unwrap_or(entry.size_bytes)
                            };
                            let (dims, palettes, video) = if entry.is_package_dir {
                                ((0, 0), Vec::new(), None)
                            } else {
                                probe_asset_for_import(&dst, &ext)
                            };
                            let mut obj = new_item_meta(
                                &iid,
                                &name,
                                &ext,
                                size,
                                dims,
                                palettes,
                                tags_ref,
                                &folders_vec,
                                t,
                                video.as_ref(),
                            );
                            if let Some(ov) = overrides_ref
                                .get(&entry.raw_src)
                                .and_then(|v| v.as_object())
                            {
                                if let Some(dst_obj) = obj.as_object_mut() {
                                    for (k, v) in ov {
                                        dst_obj.insert(k.clone(), v.clone());
                                    }
                                }
                            }
                            atomic_write_json(&obj, &dir.join("metadata.json"))?;
                            let rec = load_item_record(&dir, &iid, None)
                                .map_err(WriteError::Io)?;
                            let moved_ext = move_src && !path_is_inside(&entry.src_path, lib_ref);
                            Ok(PreparedChunkItem {
                                iid: iid.clone(),
                                src_path: entry.src_path.clone(),
                                item_dir: dir.clone(),
                                dst_entry: dst,
                                record: rec,
                                moved_external: moved_ext,
                            })
                        })();

                        match work_res {
                            Ok(item) => Ok(Some(item)),
                            Err(e) => {
                                let _ = fs::remove_dir_all(&dir);
                                Err((entry.raw_src.clone(), e.to_string()))
                            }
                        }
                    })
                    .collect()
            });

        let mut chunk_records = Vec::new();
        let mut last_file_name = String::new();

        for oc in chunk_outcomes {
            match oc {
                Ok(Some(item)) => {
                    processed += 1;
                    last_file_name = item
                        .src_path
                        .file_name()
                        .map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    let _ = journal.mkdir(&item.item_dir, &lib_path);
                    let _ = journal.backup(&item.item_dir.join("metadata.json"), &lib_path);
                    if item.moved_external {
                        let _ = journal.adopt(&item.dst_entry, &item.src_path, &lib_path);
                        pending_move_removals.push(item.src_path.clone());
                        notes.push(format!("{last_file_name} 已移入（原文件从原位置移走）"));
                    }
                    mtime.insert(item.iid.clone(), json!(t));
                    imported_sources.push(item.src_path.to_string_lossy().into_owned());
                    imported_ids.push(item.iid);
                    chunk_records.push(item.record);
                }
                Ok(None) => {
                    was_cancelled = true;
                }
                Err((raw_src, reason)) => {
                    processed += 1;
                    failed_cnt += 1;
                    skipped_list.push(json!({"path": raw_src, "reason": reason, "kind": "failed"}));
                }
            }
        }

        // Short-lock batch commit to in-memory Library!
        let new_rev = if !chunk_records.is_empty() || meta_pending_sync {
            tracker.host.mark_self_write();
            let rev = tracker.host.commit_chunk(chunk_records, meta_pending_sync);
            meta_pending_sync = false;
            rev
        } else {
            tracker.current_rev()
        };

        if tracker.update_chunk_progress(
            processed,
            imported_ids.len(),
            failed_cnt,
            last_file_name,
            &skipped_list,
            new_rev,
            was_cancelled,
        ) {
            was_cancelled = true;
            break;
        }
    }

    // If only folders were created (empty directory tree) and not yet committed to memory:
    if meta_pending_sync {
        tracker.host.mark_self_write();
        let rev = tracker.host.commit_chunk(Vec::new(), true);
        tracker.set_lib_rev(rev);
    }

    // --- Finalize single Journal + mtime.json ---
    tracker.set_phase("finalizing");

    let mut touched: Vec<String> = imported_ids
        .iter()
        .map(|i| format!("images/{i}.info"))
        .collect();
    if any_folder_created {
        touched.push("metadata.json".into());
    }

    let mut journal_path_str: Option<String> = None;
    let mut final_err: Option<String> = None;
    if !imported_ids.is_empty() || any_folder_created {
        tracker.host.mark_self_write();
        if let Err(e) = journal.save_with_state(&lib_path, op_name, &touched, "pending") {
            final_err = Some(e.to_string());
        } else {
            remove_moved_sources(pending_move_removals, &mut notes);
            if !imported_ids.is_empty() {
                mtime.insert("all".into(), json!(t));
                if let Err(e) = atomic_write_json(&Value::Object(mtime), &mtime_path(&lib_path)) {
                    final_err = Some(e.to_string());
                }
            }
            if final_err.is_none() {
                match journal.save(&lib_path, op_name, &touched) {
                    Ok(jp) => journal_path_str = Some(jp.to_string_lossy().into_owned()),
                    Err(e) => final_err = Some(e.to_string()),
                }
            }
            tracker.host.mark_self_write();
        }
    }

    if was_cancelled || final_err.is_some() {
        let before = skipped_list.len();
        append_unfinished(&entries, &imported_sources, &mut skipped_list, final_err.as_deref());
        if final_err.is_some() {
            failed_cnt += skipped_list.len() - before;
        }
    }
    tracker.finalize(
        processed,
        imported_ids,
        imported_sources,
        new_folders_count,
        skipped_dup,
        skipped_unsup,
        failed_cnt,
        created_folders,
        skipped_list,
        notes,
        journal_path_str,
        final_err,
        was_cancelled,
    );
}

struct PreparedManagedChunkItem {
    iid: String,
    src_path: PathBuf,
    ext_lower: String,
    src_mtime_ms: Option<i64>,
    upsert: AssetUpsert,
    record: ItemRecord,
    moved_external: bool,
    v3_enrichment: Option<V3ProbeEnrichment>,
    compound_hint: CompoundHint,
}

#[allow(clippy::too_many_arguments)]
fn run_managed_v1_import(
    lib_path: &Path,
    root_folder_id: Option<&str>,
    clean_tags: &[String],
    req: &BatchImportRequest,
    entries: &[DiscoveredEntry],
    folder_paths: &[Vec<String>],
    mut used_ids: HashSet<String>,
    mut skipped_list: Vec<Value>,
    skipped_dup: usize,
    skipped_unsup: usize,
    mut failed_cnt: usize,
    tracker: &mut ImportProgressTracker,
) {
    let t = now_ms();
    let op_name = if folder_paths.is_empty() {
        "import"
    } else {
        "import-tree"
    };

    let mut rel_to_fid: HashMap<Vec<String>, String> = HashMap::new();
    let mut created_folder_rows: Vec<FolderRow> = Vec::new();
    let mut created_folders: Vec<Value> = Vec::new();
    let mut any_folder_created = false;
    let mut new_folders_count = 0usize;

    if !folder_paths.is_empty() && req.preserve_hierarchy {
        tracker.host.mark_self_write();
        match tracker
            .host
            .ensure_managed_folders(root_folder_id, folder_paths)
        {
            Ok((made, rows, summary)) => {
                rel_to_fid = made;
                new_folders_count = rows.len();
                any_folder_created = !rows.is_empty();
                created_folder_rows = rows;
                created_folders = summary;
            }
            Err(e) => {
                tracker.finish_error(e);
                return;
            }
        }
    }

    tracker.begin_importing(new_folders_count, &created_folders);

    let pool = match build_import_thread_pool() {
        Ok(p) => p,
        Err(e) => {
            tracker.finish_error(e);
            return;
        }
    };

    let media_root = lib_path.join("media");
    let mut imported_ids: Vec<String> = Vec::new();
    let mut imported_sources = Vec::new();
    let mut accum_asset_undo: Vec<UndoOp> = Vec::new();
    let mut accum_asset_redo: Vec<UndoOp> = Vec::new();
    let mut pending_move_removals: Vec<PathBuf> = Vec::new();
    let mut all_v3_enrichments: Vec<V3ProbeEnrichment> = Vec::new();
    let mut managed_bundle_cands: Vec<ManagedBundleCandidate> = Vec::new();
    let mut notes: Vec<String> = Vec::new();
    let mut meta_pending_sync = any_folder_created;
    let mut processed = 0usize;
    let mut was_cancelled = false;
    let mut final_err: Option<String> = None;

    for chunk in entries.chunks(CHUNK_SIZE) {
        if tracker.is_cancelled() {
            was_cancelled = true;
            break;
        }

        let planned_chunk = plan_chunk_ids(chunk, &mut used_ids, &rel_to_fid, root_folder_id);

        tracker.host.mark_self_write();
        let lib_ref = lib_path;
        let media_ref = &media_root;
        let tags_ref = clean_tags;
        let overrides_ref = &req.overrides;
        let move_src = req.move_src;
        let cancel_ref = &tracker.cancel;

        let chunk_outcomes: Vec<Result<Option<PreparedManagedChunkItem>, (String, String)>> =
            pool.install(|| {
                planned_chunk
                    .into_par_iter()
                    .map(|(iid, entry, folders_vec)| {
                        if cancel_ref.load(Ordering::Acquire) {
                            return Ok(None);
                        }
                        let ext = entry
                            .src_path
                            .extension()
                            .and_then(|s| s.to_str())
                            .map(str::to_lowercase)
                            .unwrap_or_default();
                        let raw_fname = entry
                            .src_path
                            .file_name()
                            .map(|s| s.to_string_lossy().into_owned())
                            .unwrap_or_else(|| iid.clone());
                        let name = if raw_fname.eq_ignore_ascii_case("metadata.json") {
                            "metadata_import".to_string()
                        } else {
                            entry
                                .src_path
                                .file_stem()
                                .and_then(|s| s.to_str())
                                .unwrap_or(&iid)
                                .to_string()
                        };
                        let rel_path = managed_media_rel_path(&iid, &name, &ext);
                        let dst = media_ref.join(&rel_path);

                        let work_res: WResult<PreparedManagedChunkItem> = (|| {
                            if let Some(parent) = dst.parent() {
                                fs::create_dir_all(parent)
                                    .map_err(|e| WriteError::Io(format!("mkdir shard: {e}")))?;
                            }
                            copy_entry_fast(&entry.src_path, &dst)?;
                            let size = if entry.is_package_dir {
                                entry.size_bytes
                            } else {
                                fs::metadata(&dst)
                                    .map(|m| m.len())
                                    .unwrap_or(entry.size_bytes)
                            };
                            let ov = overrides_ref
                                .get(&entry.raw_src)
                                .and_then(|v| v.as_object());
                            let src_mtime_ms = fs::metadata(&entry.src_path)
                                .ok()
                                .and_then(|m| m.modified().ok())
                                .and_then(|st| st.duration_since(std::time::UNIX_EPOCH).ok())
                                .map(|d| d.as_millis() as i64);
                            let (upsert, rec, v3_enrichment, compound_hint) =
                                build_imported_record_from_v3(
                                    &iid,
                                    &entry.src_path,
                                    &dst,
                                    lib_ref,
                                    media_ref,
                                    &rel_path,
                                    &name,
                                    &ext,
                                    size,
                                    entry.is_package_dir,
                                    tags_ref,
                                    &folders_vec,
                                    t,
                                    ov,
                                    None,
                                );
                            let moved_ext = move_src && !path_is_inside(&entry.src_path, lib_ref);
                            Ok(PreparedManagedChunkItem {
                                iid: iid.clone(),
                                src_path: entry.src_path.clone(),
                                ext_lower: trove_types::norm_ext(&ext),
                                src_mtime_ms,
                                upsert,
                                record: rec,
                                moved_external: moved_ext,
                                v3_enrichment,
                                compound_hint,
                            })
                        })();

                        match work_res {
                            Ok(item) => Ok(Some(item)),
                            Err(e) => {
                                if dst.is_dir() {
                                    let _ = fs::remove_dir_all(&dst);
                                } else {
                                    let _ = fs::remove_file(&dst);
                                }
                                Err((entry.raw_src.clone(), e.to_string()))
                            }
                        }
                    })
                    .collect()
            });

        let mut chunk_upserts = Vec::new();
        let mut chunk_records = Vec::new();
        let mut last_file_name = String::new();

        for oc in chunk_outcomes {
            match oc {
                Ok(Some(item)) => {
                    processed += 1;
                    last_file_name = item
                        .src_path
                        .file_name()
                        .map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    if item.moved_external {
                        pending_move_removals.push(item.src_path.clone());
                        notes.push(format!("{last_file_name} 已移入（原文件从原位置移走）"));
                    }
                    if let Some(enr) = item.v3_enrichment {
                        all_v3_enrichments.push(enr);
                    }
                    managed_bundle_cands.push(ManagedBundleCandidate {
                        asset_id: item.iid.clone(),
                        src_path: item.src_path.clone(),
                        ext_lower: item.ext_lower,
                        size_bytes: item.upsert.asset.size_bytes,
                        width: item.upsert.asset.width,
                        height: item.upsert.asset.height,
                        duration_sec: item.upsert.asset.duration_sec,
                        mtime_ms: item.src_mtime_ms,
                        hint: item.compound_hint,
                    });
                    imported_sources.push(item.src_path.to_string_lossy().into_owned());
                    imported_ids.push(item.iid);
                    chunk_upserts.push(item.upsert);
                    chunk_records.push(item.record);
                }
                Ok(None) => {
                    was_cancelled = true;
                }
                Err((raw_src, reason)) => {
                    processed += 1;
                    failed_cnt += 1;
                    skipped_list
                        .push(json!({"path": raw_src, "reason": reason, "kind": "failed"}));
                }
            }
        }

        let new_rev = if !chunk_upserts.is_empty() || meta_pending_sync {
            tracker.host.mark_self_write();
            match tracker
                .host
                .commit_managed_chunk(&chunk_upserts, chunk_records, meta_pending_sync)
            {
                Ok((u_ops, r_ops, _touched, rev)) => {
                    accum_asset_undo.extend(u_ops);
                    accum_asset_redo.extend(r_ops);
                    meta_pending_sync = false;
                    rev
                }
                Err(e) => {
                    // The staged ids have not been committed. Only prior chunks succeeded.
                    let committed = imported_ids.len().saturating_sub(chunk_upserts.len());
                    imported_ids.truncate(committed);
                    imported_sources.truncate(committed);
                    final_err = Some(e);
                    break;
                }
            }
        } else {
            tracker.current_rev()
        };

        if tracker.update_chunk_progress(
            processed,
            imported_ids.len(),
            failed_cnt,
            last_file_name,
            &skipped_list,
            new_rev,
            was_cancelled,
        ) {
            was_cancelled = true;
            break;
        }
    }

    if final_err.is_none() && meta_pending_sync {
        tracker.host.mark_self_write();
        match tracker.host.commit_managed_chunk(&[], Vec::new(), true) {
            Ok((_u, _r, _t, rev)) => tracker.set_lib_rev(rev),
            Err(e) => final_err = Some(e),
        }
    }

    tracker.set_phase("finalizing");

    if final_err.is_none() && (!all_v3_enrichments.is_empty() || managed_bundle_cands.len() >= 2) {
        let planned_bundles = plan_managed_import_bundles(&managed_bundle_cands, "managed");
        tracker.host.mark_self_write();
        match tracker
            .host
            .commit_v3_enrichments("managed", &all_v3_enrichments, &planned_bundles)
        {
            Ok(rev) if rev > 0 => tracker.set_lib_rev(rev),
            Ok(_) => {}
            Err(e) => {
                notes.push(format!("Schema v3 元数据/复合包落盘跳过：{e}"));
            }
        }
    }

    if final_err.is_none() && (!imported_ids.is_empty() || any_folder_created) {
        let mut undo_ops = accum_asset_undo;
        for f in created_folder_rows.iter().rev() {
            undo_ops.push(UndoOp::DeleteFolder {
                folder_id: f.id.clone(),
            });
        }
        let mut redo_ops: Vec<UndoOp> = created_folder_rows
            .iter()
            .cloned()
            .map(|f| UndoOp::UpsertFolder { folder: f })
            .collect();
        redo_ops.extend(accum_asset_redo);

        let touched_folders: Vec<String> = created_folder_rows.iter().map(|f| f.id.clone()).collect();
        let label = if any_folder_created {
            format!(
                "导入目录树（{} 文件夹 / {} 素材）",
                new_folders_count,
                imported_ids.len()
            )
        } else {
            format!("导入 {} 个素材", imported_ids.len())
        };
        tracker.host.mark_self_write();
        match tracker.host.finalize_managed_undo(
            op_name,
            &label,
            &undo_ops,
            &redo_ops,
            imported_ids.clone(),
            touched_folders,
        ) {
            Ok(rev) => {
                tracker.set_lib_rev(rev);
                remove_moved_sources(pending_move_removals, &mut notes);
            }
            Err(e) => {
                final_err = Some(e);
            }
        }
    }

    if was_cancelled || final_err.is_some() {
        let before = skipped_list.len();
        append_unfinished(&entries, &imported_sources, &mut skipped_list, final_err.as_deref());
        if final_err.is_some() {
            failed_cnt += skipped_list.len() - before;
        }
    }
    tracker.finalize(
        processed,
        imported_ids,
        imported_sources,
        new_folders_count,
        skipped_dup,
        skipped_unsup,
        failed_cnt,
        created_folders,
        skipped_list,
        notes,
        None,
        final_err,
        was_cancelled,
    );
}

/// Safe In-Place streaming importer:
/// - Copies external files cleanly into the user's mounted directory (or target physical `source="fs"`
///   subdirectory / preserved relative subdirs) with collision-safe unique filenames.
/// - ZERO Trove private files (`images/*.info`, `metadata.json`, `mtime.json`, `m2-journal`) are
///   EVER written inside the In-Place directory!
/// - Never attaches virtual folder mappings to `source="fs"` physical folders.
#[allow(clippy::too_many_arguments)]
fn run_inplace_import(
    lib_path: &Path,
    root_folder_id: Option<&str>,
    primary_root_id: &str,
    fs_folder_rel_dirs: &HashMap<String, String>,
    clean_tags: &[String],
    req: &BatchImportRequest,
    entries: &[DiscoveredEntry],
    mut used_ids: HashSet<String>,
    mut skipped_list: Vec<Value>,
    skipped_dup: usize,
    skipped_unsup: usize,
    mut failed_cnt: usize,
    tracker: &mut ImportProgressTracker,
) {
    // Determine physical destination directory + optional virtual folder tag (NEVER map source="fs" as virtual!).
    let (base_phys_dir, virtual_folder_vec): (PathBuf, Vec<String>) = match root_folder_id {
        Some(fid) if fs_folder_rel_dirs.contains_key(fid) => {
            let rel = fs_folder_rel_dirs
                .get(fid)
                .map(String::as_str)
                .unwrap_or("")
                .trim_start_matches('/');
            let dir = if rel.is_empty() {
                lib_path.to_path_buf()
            } else {
                lib_path.join(rel)
            };
            (dir, Vec::new())
        }
        Some(fid) => (lib_path.to_path_buf(), vec![fid.to_string()]),
        None => (lib_path.to_path_buf(), Vec::new()),
    };

    if !path_is_inside(&base_phys_dir, lib_path) {
        tracker.finish_error("目标原位目录越出挂载根目录".into());
        return;
    }

    tracker.begin_importing(0, &[]);

    let t = now_ms();
    let mut imported_ids: Vec<String> = Vec::new();
    let mut imported_sources = Vec::new();
    let mut copied_paths: Vec<PathBuf> = Vec::new();
    let mut accum_asset_undo: Vec<UndoOp> = Vec::new();
    let mut accum_asset_redo: Vec<UndoOp> = Vec::new();
    let mut pending_move_removals: Vec<PathBuf> = Vec::new();
    let mut all_v3_enrichments: Vec<V3ProbeEnrichment> = Vec::new();
    let mut notes: Vec<String> = Vec::new();
    let mut processed = 0usize;
    let mut was_cancelled = false;
    let mut final_err: Option<String> = None;
    let mut any_subdir_created = false;

    for chunk in entries.chunks(CHUNK_SIZE) {
        if tracker.is_cancelled() {
            was_cancelled = true;
            break;
        }

        let mut chunk_upserts = Vec::with_capacity(chunk.len());
        let mut chunk_records = Vec::with_capacity(chunk.len());
        let mut last_file_name = String::new();

        tracker.host.mark_self_write();
        for entry in chunk {
            if tracker.is_cancelled() {
                was_cancelled = true;
                break;
            }
            processed += 1;
            let iid = new_id(&used_ids);
            used_ids.insert(iid.clone());

            let ext = entry
                .src_path
                .extension()
                .and_then(|s| s.to_str())
                .map(str::to_lowercase)
                .unwrap_or_default();
            let raw_stem = entry
                .src_path
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&iid);
            let safe_stem = clean_name(raw_stem).unwrap_or_else(|_| iid.clone());
            let disk_ext = entry
                .src_path
                .extension()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(ext.as_str());

            let mut target_dir = base_phys_dir.clone();
            if req.preserve_hierarchy {
                if let Some(ref rel_parts) = entry.rel_folder {
                    for seg in rel_parts {
                        if let Ok(clean_seg) = clean_name(seg) {
                            target_dir.push(clean_seg);
                        }
                    }
                }
            }
            if !path_is_inside(&target_dir, lib_path) {
                failed_cnt += 1;
                skipped_list.push(json!({
                    "path": entry.raw_src,
                    "reason": "目标路径越出原位库根目录",
                    "kind": "failed"
                }));
                continue;
            }
            if !target_dir.exists() {
                if let Err(e) = fs::create_dir_all(&target_dir) {
                    failed_cnt += 1;
                    skipped_list.push(json!({
                        "path": entry.raw_src,
                        "reason": format!("创建原位子目录失败：{e}"),
                        "kind": "failed"
                    }));
                    continue;
                }
                any_subdir_created = true;
            }

            let mut cand_name = if disk_ext.is_empty() {
                safe_stem.clone()
            } else {
                format!("{safe_stem}.{disk_ext}")
            };
            let mut idx_n = 0usize;
            let dst_opt = loop {
                let p = target_dir.join(&cand_name);
                if !path_is_inside(&p, lib_path) {
                    break None;
                }
                if !p.exists() {
                    break Some(p);
                }
                idx_n += 1;
                if idx_n > 500 {
                    break None;
                }
                cand_name = if disk_ext.is_empty() {
                    format!("{safe_stem}-{idx_n}")
                } else {
                    format!("{safe_stem}-{idx_n}.{disk_ext}")
                };
            };
            let Some(dst) = dst_opt else {
                failed_cnt += 1;
                skipped_list.push(json!({
                    "path": entry.raw_src,
                    "reason": "无法生成不冲突的原位目标文件名",
                    "kind": "failed"
                }));
                continue;
            };

            if let Err(e) = copy_entry_fast(&entry.src_path, &dst) {
                failed_cnt += 1;
                skipped_list.push(json!({
                    "path": entry.raw_src,
                    "reason": e.to_string(),
                    "kind": "failed"
                }));
                continue;
            }

            let rel_path = match rel_in_root(&dst, lib_path) {
                Ok(rp) => rp,
                Err(e) => {
                    let _ = if dst.is_dir() {
                        fs::remove_dir_all(&dst)
                    } else {
                        fs::remove_file(&dst)
                    };
                    failed_cnt += 1;
                    skipped_list.push(json!({
                        "path": entry.raw_src,
                        "reason": e.to_string(),
                        "kind": "failed"
                    }));
                    continue;
                }
            };

            let size = if entry.is_package_dir {
                entry.size_bytes
            } else {
                fs::metadata(&dst)
                    .map(|m| m.len())
                    .unwrap_or(entry.size_bytes)
            };
            let ov = req.overrides.get(&entry.raw_src).and_then(|v| v.as_object());
            let (upsert, rec, v3_enrichment, _) = build_imported_record_from_v3(
                &iid,
                &entry.src_path,
                &dst,
                lib_path,
                lib_path,
                &rel_path,
                &safe_stem,
                &ext,
                size,
                entry.is_package_dir,
                clean_tags,
                &virtual_folder_vec,
                t,
                ov,
                Some(primary_root_id),
            );
            if let Some(enr) = v3_enrichment {
                all_v3_enrichments.push(enr);
            }
            last_file_name = entry
                .src_path
                .file_name()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_default();
            if req.move_src && !path_is_inside(&entry.src_path, lib_path) {
                pending_move_removals.push(entry.src_path.clone());
                notes.push(format!("{last_file_name} 已移入原位目录（原文件从原位置移走）"));
            }
            copied_paths.push(dst);
            imported_sources.push(entry.src_path.to_string_lossy().into_owned());
            imported_ids.push(iid);
            chunk_upserts.push(upsert);
            chunk_records.push(rec);
        }

        let new_rev = if !chunk_upserts.is_empty() {
            tracker.host.mark_self_write();
            match tracker
                .host
                .commit_managed_chunk(&chunk_upserts, chunk_records, false)
            {
                Ok((u_ops, r_ops, _touched, rev)) => {
                    accum_asset_undo.extend(u_ops);
                    accum_asset_redo.extend(r_ops);
                    rev
                }
                Err(e) => {
                    // The staged ids have not been committed. Only prior chunks succeeded.
                    let committed = imported_ids.len().saturating_sub(chunk_upserts.len());
                    imported_ids.truncate(committed);
                    imported_sources.truncate(committed);
                    final_err = Some(e);
                    break;
                }
            }
        } else {
            tracker.current_rev()
        };

        if tracker.update_chunk_progress(
            processed,
            imported_ids.len(),
            failed_cnt,
            last_file_name,
            &skipped_list,
            new_rev,
            was_cancelled,
        ) {
            was_cancelled = true;
            break;
        }
    }

    tracker.set_phase("finalizing");

    if final_err.is_none() && !imported_ids.is_empty() {
        let label = format!("导入 {} 个素材到原位目录", imported_ids.len());
        tracker.host.mark_self_write();
        match tracker.host.finalize_managed_undo(
            "import",
            &label,
            &accum_asset_undo,
            &accum_asset_redo,
            imported_ids.clone(),
            Vec::new(),
        ) {
            Ok(mut rev) => {
                if !all_v3_enrichments.is_empty() {
                    if let Ok(r1) =
                        tracker
                            .host
                            .commit_v3_enrichments(primary_root_id, &all_v3_enrichments, &[])
                    {
                        if r1 > rev {
                            rev = r1;
                        }
                    }
                }
                if any_subdir_created || !copied_paths.is_empty() {
                    if let Ok(r2) = tracker.host.reconcile_inplace_paths(&copied_paths) {
                        if r2 > rev {
                            rev = r2;
                        }
                    }
                }
                tracker.set_lib_rev(rev);
                remove_moved_sources(pending_move_removals, &mut notes);
            }
            Err(e) => final_err = Some(e),
        }
    }

    if was_cancelled || final_err.is_some() {
        let before = skipped_list.len();
        append_unfinished(&entries, &imported_sources, &mut skipped_list, final_err.as_deref());
        if final_err.is_some() {
            failed_cnt += skipped_list.len() - before;
        }
    }
    tracker.finalize(
        processed,
        imported_ids,
        imported_sources,
        0,
        skipped_dup,
        skipped_unsup,
        failed_cnt,
        Vec::new(),
        skipped_list,
        notes,
        None,
        final_err,
        was_cancelled,
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::RwLock;
    use trove_write::journal::undo;

    struct TestHost {
        lib: Arc<RwLock<Library>>,
        events: Arc<Mutex<Vec<(bool, u64)>>>,
    }

    impl BatchImportHost for TestHost {
        fn preflight(&self, need_dup: bool) -> Result<LibraryImportPreflight, String> {
            let l = self.lib.read().unwrap();
            Ok(LibraryImportPreflight::from_library(&l, need_dup))
        }
        fn mark_self_write(&self) {}
        fn commit_chunk(&self, records: Vec<ItemRecord>, meta_changed: bool) -> u64 {
            let mut l = self.lib.write().unwrap();
            l.apply_records_batch(records, meta_changed);
            l.rev
        }
        fn emit_event(&self, finished: bool, lib_rev: u64, _snap: &ImportJobSnapshot) {
            self.events.lock().unwrap().push((finished, lib_rev));
        }
        fn ensure_managed_folders(
            &self,
            parent_id: Option<&str>,
            rel_paths: &[Vec<String>],
        ) -> Result<(HashMap<Vec<String>, String>, Vec<FolderRow>, Vec<Value>), String> {
            let l = self.lib.read().unwrap();
            let mtx = l.store.as_ref().ok_or("no managed store")?;
            let mut s = mtx.lock().unwrap();
            s.ensure_folder_paths(parent_id, rel_paths, false, "导入目录树")
                .map_err(|e| e.to_string())
        }
        fn commit_managed_chunk(
            &self,
            upserts: &[AssetUpsert],
            records: Vec<ItemRecord>,
            meta_changed: bool,
        ) -> Result<(Vec<UndoOp>, Vec<UndoOp>, Vec<String>, u64), String> {
            let mut l = self.lib.write().unwrap();
            let (u_ops, r_ops, touched) = if !upserts.is_empty() {
                let mtx = l.store.as_ref().ok_or("no managed store")?;
                let mut s = mtx.lock().unwrap();
                s.upsert_assets_batch_without_undo(upserts)
                    .map_err(|e| e.to_string())?
            } else {
                (Vec::new(), Vec::new(), Vec::new())
            };
            l.apply_delta_batch(trove_core::LibraryDeltaBatch {
                upserted: records,
                deleted_ids: Vec::new(),
                meta_changed,
                history: None,
            });
            Ok((u_ops, r_ops, touched, l.rev))
        }
        fn finalize_managed_undo(
            &self,
            op: &str,
            label: &str,
            undo_ops: &[UndoOp],
            redo_ops: &[UndoOp],
            touched_assets: Vec<String>,
            touched_folders: Vec<String>,
        ) -> Result<u64, String> {
            let mut l = self.lib.write().unwrap();
            let rep = {
                let mtx = l.store.as_ref().ok_or("no managed store")?;
                let mut s = mtx.lock().unwrap();
                s.commit_custom_undo_entry(
                    op,
                    label,
                    undo_ops,
                    redo_ops,
                    touched_assets,
                    touched_folders,
                )
                .map_err(|e| e.to_string())?
            };
            l.history_state = rep.history;
            l.rev += 1;
            Ok(l.rev)
        }
        fn commit_v3_enrichments(
            &self,
            root_id: &str,
            enrichments: &[V3ProbeEnrichment],
            bundles: &[PlannedBundle],
        ) -> Result<u64, String> {
            let mut l = self.lib.write().unwrap();
            let mtx = l.store.as_ref().ok_or("no managed store")?;
            let mut s = mtx.lock().unwrap();
            s.apply_v3_import_enrichments(root_id, enrichments, bundles)
                .map_err(|e| e.to_string())?;
            drop(s);
            l.rev += 1;
            Ok(l.rev)
        }
    }

    #[test]
    fn unfinished_excludes_successes_and_previous_errors() {
        let entries: Vec<_> = ["a.png", "b.png", "c.png"]
            .into_iter()
            .map(|name| DiscoveredEntry {
                raw_src: name.to_owned(),
                src_path: PathBuf::from(name),
                rel_folder: None,
                is_package_dir: false,
                size_bytes: 123,
            })
            .collect();
        let mut skipped = vec![json!({"path":"b.png", "kind":"failed"})];
        append_unfinished(&entries, &["a.png".to_owned()], &mut skipped, None);
        assert_eq!(skipped.len(), 2);
        assert_eq!(skipped[1]["path"], "c.png");
        assert_eq!(skipped[1]["kind"], "cancelled");
        skipped.truncate(1);
        append_unfinished(&entries, &["a.png".to_owned()], &mut skipped, Some("commit failed"));
        assert_eq!(skipped[1]["kind"], "failed");
        assert_eq!(skipped[1]["reason"], "commit failed");
    }

    #[test]
    fn streaming_mixed_tree_import_dedup_package_and_single_undo() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!("trove_batch_imp_{}_{nanos}", std::process::id()));
        let lib_dir = base.join("Demo.library");
        let jdir = base.join("journal");
        let src_dir = base.join("DragTree");
        fs::create_dir_all(lib_dir.join("images")).unwrap();
        fs::write(lib_dir.join("metadata.json"), r#"{"folders":[],"smartFolders":[]}"#).unwrap();
        fs::write(lib_dir.join("mtime.json"), r#"{"all":1000}"#).unwrap();

        fs::create_dir_all(src_dir.join("Sub/Bundle.sketch/pages")).unwrap();
        fs::write(src_dir.join("Sub/Bundle.sketch/pages/p1.json"), b"{}").unwrap();
        fs::write(src_dir.join("a.svg"), r##"<svg viewBox="0 0 10 10"></svg>"##).unwrap();
        fs::write(src_dir.join("a_dup.svg"), r##"<svg viewBox="0 0 10 10"></svg>"##).unwrap();
        fs::write(src_dir.join("Sub/b.svg"), r##"<svg viewBox="0 0 20 20"></svg>"##).unwrap();

        let lib = Arc::new(RwLock::new(Library::open(&lib_dir, None).unwrap()));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        let req = BatchImportRequest {
            paths: vec![
                src_dir.to_string_lossy().into_owned(),
                lib_dir.to_string_lossy().into_owned(), // must be rejected!
            ],
            folder_id: None,
            tags: vec!["batch".into()],
            preserve_hierarchy: true,
            move_src: false,
            skip_duplicates: true,
            emulate_backup: false,
            package_paths: vec![],
            overrides: HashMap::new(),
        };

        let mut job = BatchImportJob::start(req, Some(jdir.clone()), host);
        job.wait_and_close();
        let snap = job.status_snapshot();
        assert_eq!(snap.phase, "completed", "{snap:?}");
        assert!(snap.done);
        // a.svg + Sub/b.svg + Sub/Bundle.sketch = 3 imported; a_dup.svg = 1 dup skipped; lib_dir = 1 failed
        assert_eq!(snap.imported, 3, "{snap:?}");
        assert_eq!(snap.imported_sources.len(), snap.ids.len());
        assert!(snap.imported_sources.iter().all(|source| !source.is_empty()));
        assert_eq!(snap.skipped_duplicates, 1, "{snap:?}");
        assert_eq!(snap.failed, 1, "{snap:?}");
        // Folders created: DragTree + Sub (Bundle.sketch NOT expanded as folder!)
        assert_eq!(snap.folders_created, 2, "{snap:?}");
        assert!(snap.journal.is_some());
        assert!(events.lock().unwrap().iter().any(|&(fin, _)| fin));

        {
            let l = lib.read().unwrap();
            assert_eq!(l.records.len(), 3);
            assert_eq!(l.flat_folders.len(), 2);
        }

        // Single undo reverts BOTH folders and all 3 items!
        undo(&lib_dir, None, Some(&jdir), true).unwrap();
        let reverted = Library::open(&lib_dir, None).unwrap();
        assert_eq!(reverted.records.len(), 0);
        assert_eq!(reverted.flat_folders.len(), 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn reimport_mixed_tree_deduplicates_directory_packages_and_accepts_modified_package() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_batch_pkg_dedup_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("Demo.library");
        let jdir = base.join("journal");
        let src_dir = base.join("DesignTree");
        fs::create_dir_all(lib_dir.join("images")).unwrap();
        fs::write(lib_dir.join("metadata.json"), r#"{"folders":[],"smartFolders":[]}"#).unwrap();
        fs::write(lib_dir.join("mtime.json"), r#"{"all":1000}"#).unwrap();

        fs::create_dir_all(src_dir.join("MockDesign.sketch/pages")).unwrap();
        fs::write(
            src_dir.join("MockDesign.sketch/pages/page1.json"),
            br#"{"id":"p1","layers":[1,2,3]}"#,
        )
        .unwrap();
        fs::write(src_dir.join("one.svg"), r##"<svg viewBox="0 0 10 10"></svg>"##).unwrap();
        fs::write(src_dir.join("two.svg"), r##"<svg viewBox="0 0 20 20"></svg>"##).unwrap();

        let lib = Arc::new(RwLock::new(Library::open(&lib_dir, None).unwrap()));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        let req = BatchImportRequest {
            paths: vec![src_dir.to_string_lossy().into_owned()],
            folder_id: None,
            tags: vec![],
            preserve_hierarchy: true,
            move_src: false,
            skip_duplicates: true,
            emulate_backup: false,
            package_paths: vec![src_dir.join("MockDesign.sketch").to_string_lossy().into_owned()],
            overrides: HashMap::new(),
        };

        // 1) Initial import: 2 SVGs + 1 .sketch directory bundle = 3 imported
        let mut job1 = BatchImportJob::start(req.clone(), Some(jdir.clone()), host.clone());
        job1.wait_and_close();
        let s1 = job1.status_snapshot();
        assert_eq!(s1.imported, 3, "{s1:?}");
        assert_eq!(s1.skipped_duplicates, 0, "{s1:?}");

        // 2) Re-import the exact same tree with skipDuplicates=true: ALL 3 (including .sketch!) skipped
        let mut job2 = BatchImportJob::start(req.clone(), Some(jdir.clone()), host.clone());
        job2.wait_and_close();
        let s2 = job2.status_snapshot();
        assert_eq!(s2.imported, 0, "re-imported package must be deduped: {s2:?}");
        assert_eq!(s2.skipped_duplicates, 3, "{s2:?}");
        assert_eq!(lib.read().unwrap().records.len(), 3);

        // 3) Modify 1 byte inside MockDesign.sketch -> package content hash changes -> imports as new item
        fs::write(
            src_dir.join("MockDesign.sketch/pages/page1.json"),
            br#"{"id":"p1","layers":[1,2,4]}"#,
        )
        .unwrap();
        let mut job3 = BatchImportJob::start(req, Some(jdir.clone()), host);
        job3.wait_and_close();
        let s3 = job3.status_snapshot();
        assert_eq!(s3.imported, 1, "modified package must be imported: {s3:?}");
        assert_eq!(s3.skipped_duplicates, 2, "{s3:?}");
        assert_eq!(lib.read().unwrap().records.len(), 4);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn managed_v1_streaming_mixed_tree_import_dedup_package_undo_redo() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_batch_managed_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("Studio.trovelib");
        let src_dir = base.join("DragTree");
        let _store = trove_store::Store::create_managed(&lib_dir, "Studio").unwrap();

        fs::create_dir_all(src_dir.join("Sub/Bundle.sketch/pages")).unwrap();
        fs::write(src_dir.join("Sub/Bundle.sketch/pages/p1.json"), b"{}").unwrap();
        fs::write(src_dir.join("a.svg"), r##"<svg viewBox="0 0 10 10"></svg>"##).unwrap();
        fs::write(src_dir.join("a_dup.svg"), r##"<svg viewBox="0 0 10 10"></svg>"##).unwrap();
        fs::write(src_dir.join("Sub/b.svg"), r##"<svg viewBox="0 0 20 20"></svg>"##).unwrap();

        let lib = Arc::new(RwLock::new(Library::open(&lib_dir, None).unwrap()));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        let req = BatchImportRequest {
            paths: vec![
                src_dir.to_string_lossy().into_owned(),
                lib_dir.to_string_lossy().into_owned(),
            ],
            folder_id: None,
            tags: vec!["managed-batch".into()],
            preserve_hierarchy: true,
            move_src: false,
            skip_duplicates: true,
            emulate_backup: false,
            package_paths: vec![],
            overrides: HashMap::new(),
        };

        let mut job = BatchImportJob::start(req.clone(), None, host.clone());
        job.wait_and_close();
        let snap = job.status_snapshot();
        assert_eq!(snap.phase, "completed", "{snap:?}");
        assert_eq!(snap.imported, 3, "{snap:?}");
        assert_eq!(snap.imported_sources.len(), snap.ids.len());
        assert!(snap.imported_sources.iter().all(|source| !source.is_empty()));
        assert_eq!(snap.skipped_duplicates, 1, "{snap:?}");
        assert_eq!(snap.failed, 1, "{snap:?}");
        assert_eq!(snap.folders_created, 2, "{snap:?}");
        assert!(events.lock().unwrap().iter().any(|&(fin, _)| fin));

        {
            let l = lib.read().unwrap();
            assert_eq!(l.records.len(), 3);
            assert_eq!(l.flat_folders.len(), 2);
            assert!(l.history_state.can_undo);
            assert!(!l.history_state.can_redo);
            for rec in &l.records {
                assert!(rec.original.as_ref().unwrap().starts_with(l.path.join("media")));
            }
        }

        // Re-import with skip_duplicates=true -> all 4 files (including .sketch!) skipped
        let mut job2 = BatchImportJob::start(req, None, host);
        job2.wait_and_close();
        let s2 = job2.status_snapshot();
        assert_eq!(s2.imported, 0, "{s2:?}");
        assert_eq!(s2.skipped_duplicates, 4, "{s2:?}");

        // Single Undo reverts ALL folders AND ALL 3 items!
        {
            let mut l = lib.write().unwrap();
            let (u_res, _) = trove_write::store_ops::undo_managed(&lib_dir, Some(&l), false).unwrap();
            l.sync_from_store_delta(&u_res.touched_asset_ids, true, Some(u_res.history)).unwrap();
            assert_eq!(l.records.len(), 0);
            assert_eq!(l.flat_folders.len(), 0);
            assert!(l.history_state.can_redo);
        }

        // Single Redo restores ALL folders AND ALL 3 items with folder assignments!
        {
            let mut l = lib.write().unwrap();
            let (r_res, _) = trove_write::store_ops::redo_managed(&lib_dir, Some(&l), false).unwrap();
            l.sync_from_store_delta(&r_res.touched_asset_ids, true, Some(r_res.history)).unwrap();
            assert_eq!(l.records.len(), 3);
            assert_eq!(l.flat_folders.len(), 2);
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v080_inplace_batch_import_zero_pollution() {
        let base = std::env::temp_dir().join(format!("trove_v080_inplace_bi_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let root = base.join("mounted_photos");
        let state = base.join("state");
        let ext_src = base.join("external");
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&state).unwrap();
        fs::create_dir_all(&ext_src).unwrap();

        let png: [u8; 69] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
            0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
        ];
        let src_img = ext_src.join("hero.png");
        fs::write(&src_img, png).unwrap();

        let opts = trove_store::InPlaceOpenOptions {
            initial_scan: Some(true),
            ..Default::default()
        };
        let lib = Arc::new(RwLock::new(
            Library::open_inplace(&root, &state, &opts).unwrap(),
        ));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        let req = BatchImportRequest {
            paths: vec![src_img.to_string_lossy().into_owned()],
            folder_id: None,
            tags: vec!["imported".into()],
            preserve_hierarchy: true,
            move_src: false,
            skip_duplicates: true,
            emulate_backup: false,
            package_paths: Vec::new(),
            overrides: HashMap::new(),
        };
        let mut job = BatchImportJob::start(req, None, host);
        job.wait_and_close();
        let snap = job.status_snapshot();
        assert_eq!(snap.phase, "completed", "{snap:?}");
        assert_eq!(snap.imported, 1, "{snap:?}");
        assert_eq!(snap.imported_sources.len(), snap.ids.len());
        assert!(snap.imported_sources.iter().all(|source| !source.is_empty()));
        assert!(root.join("hero.png").is_file(), "copied file must live cleanly in In-Place root");
        // IRON LAW: ZERO Trove/Eagle private metadata files inside user root!
        assert!(!root.join("images").exists(), "MUST NEVER create images/*.info in In-Place dir");
        assert!(!root.join("metadata.json").exists(), "MUST NEVER create metadata.json in In-Place dir");
        assert!(!root.join("mtime.json").exists(), "MUST NEVER create mtime.json in In-Place dir");
        assert!(!root.join("m2-journal").exists(), "MUST NEVER create m2-journal in In-Place dir");
        assert_eq!(lib.read().unwrap().records.len(), 1);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn phase1_managed_batch_import_v3_probe_and_p2_p6_bundling() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_phase1_managed_bi_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("Studio.trovelib");
        let src_dir = base.join("DropBatch");
        fs::create_dir_all(&src_dir).unwrap();

        let png: [u8; 69] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
            0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
        ];
        // 1. Lottie JSON
        fs::write(
            src_dir.join("spinner.json"),
            br#"{"v":"5.8.0","fr":30,"ip":0,"op":60,"w":256,"h":256,"layers":[{"ty":4}]}"#,
        )
        .unwrap();
        // 2. Design Tokens JSON
        fs::write(
            src_dir.join("tokens.json"),
            br##"{"brand":{"accent":{"$value":"#10b981","$type":"color"}}}"##,
        )
        .unwrap();
        // 3. P6 Sprite Atlas (`hero.json` + `hero.png`)
        fs::write(
            src_dir.join("hero.json"),
            br#"{"frames":{"idle":{"x":0,"y":0}},"meta":{"image":"hero.png","size":{"w":64,"h":64}}}"#,
        )
        .unwrap();
        fs::write(src_dir.join("hero.png"), png).unwrap();
        // 4. P2 RAW + JPG pair
        fs::write(src_dir.join("IMG_8888.RAF"), b"FUJIFILMCCD-RAW synthetic").unwrap();
        fs::write(src_dir.join("IMG_8888.JPG"), b"\xFF\xD8\xFF\xE0syntheticjpg\xFF\xD9").unwrap();

        let _ = trove_store::Store::create_managed(&lib_dir, "Studio").unwrap();
        let lib = Arc::new(RwLock::new(Library::open_managed_v1(&lib_dir).unwrap()));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        let req = BatchImportRequest {
            paths: vec![src_dir.to_string_lossy().into_owned()],
            folder_id: None,
            tags: Vec::new(),
            preserve_hierarchy: false,
            move_src: false,
            skip_duplicates: false,
            emulate_backup: false,
            package_paths: Vec::new(),
            overrides: HashMap::new(),
        };
        let mut job = BatchImportJob::start(req, None, host);
        job.wait_and_close();
        let snap = job.status_snapshot();
        assert_eq!(snap.phase, "completed", "{snap:?}");
        assert_eq!(snap.imported, 6, "{snap:?}");
        assert_eq!(snap.imported_sources.len(), snap.ids.len());
        assert!(snap.imported_sources.iter().all(|source| !source.is_empty()));

        // Verify Schema v3 content-sniffed metadata & P2/P6 bundles persisted in catalog.sqlite!
        let l = lib.read().unwrap();
        let s = l.store.as_ref().unwrap().lock().unwrap();

        let spinner: (i64, i64) = s
            .conn()
            .query_row(
                "SELECT domain, subtype FROM assets WHERE name = 'spinner'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(spinner.0, trove_types::AssetDomain::MotionVideo as i64);
        assert_eq!(spinner.1, trove_types::AssetSubtype::InteractiveMotion as i64);

        let tok: (i64, i64) = s
            .conn()
            .query_row(
                "SELECT domain, card_grammar FROM assets WHERE name = 'tokens'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(tok.0, trove_types::AssetDomain::CreativeAi as i64);
        assert_eq!(tok.1, trove_types::CardGrammar::SwatchAtom as i64);

        // P2 RAW+JPG and P6 SpriteSheet both bundled -> 2 compound rows, 4 asset_members rows
        let compound_rows: i64 = s
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM assets WHERE representation = 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(compound_rows, 2, "P2 RAW+JPG + P6 SpriteSheet must form 2 compound bundles");

        let member_rows: i64 = s
            .conn()
            .query_row("SELECT COUNT(*) FROM asset_members", [], |r| r.get(0))
            .unwrap();
        assert_eq!(member_rows, 4);

        drop(s);
        drop(l);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn phase2_managed_batch_import_audio_waveforms_ucs_and_p3_p7_bundles() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!("trove_p2_batch_{}_{nanos}", std::process::id()));
        let lib_dir = base.join("AudioMotion.trovelib");
        let src_dir = base.join("ImportSrc");
        let seq_dir = src_dir.join("render");
        let stems_dir = src_dir.join("stems");
        fs::create_dir_all(&seq_dir).unwrap();
        fs::create_dir_all(&stems_dir).unwrap();

        // Helper: minimal valid PNG with given dimensions
        let mk_png = |w: u32, h: u32| -> Vec<u8> {
            let mut b = b"\x89PNG\r\n\x1a\n".to_vec();
            b.extend_from_slice(&13u32.to_be_bytes());
            b.extend_from_slice(b"IHDR");
            b.extend_from_slice(&w.to_be_bytes());
            b.extend_from_slice(&h.to_be_bytes());
            b.extend_from_slice(&[8, 2, 0, 0, 0, 0, 0, 0, 0]);
            b.extend_from_slice(&0u32.to_be_bytes());
            b.extend_from_slice(b"IEND\xAE\x42\x60\x82");
            b
        };
        // Helper: valid 16-bit mono 48kHz WAV with exact duration (in 0.1s units) and optional iXML
        let mk_wav = |samples: usize, amp: i16, ixml: Option<&[u8]>| -> Vec<u8> {
            let data_bytes = (samples * 2) as u32;
            let mut wav = b"RIFF\x00\x00\x00\x00WAVE".to_vec();
            wav.extend_from_slice(b"fmt ");
            wav.extend_from_slice(&16u32.to_le_bytes());
            wav.extend_from_slice(&1u16.to_le_bytes());
            wav.extend_from_slice(&1u16.to_le_bytes());
            wav.extend_from_slice(&48_000u32.to_le_bytes());
            wav.extend_from_slice(&96_000u32.to_le_bytes());
            wav.extend_from_slice(&2u16.to_le_bytes());
            wav.extend_from_slice(&16u16.to_le_bytes());
            wav.extend_from_slice(b"data");
            wav.extend_from_slice(&data_bytes.to_le_bytes());
            for i in 0..samples {
                let v = if i % 2 == 0 { amp } else { -amp };
                wav.extend_from_slice(&v.to_le_bytes());
            }
            if let Some(xml) = ixml {
                wav.extend_from_slice(b"iXML");
                wav.extend_from_slice(&(xml.len() as u32).to_le_bytes());
                wav.extend_from_slice(xml);
                if xml.len() % 2 == 1 {
                    wav.push(0);
                }
            }
            let rsz = (wav.len() - 8) as u32;
            wav[4..8].copy_from_slice(&rsz.to_le_bytes());
            wav
        };

        // 1. Filename-only UCS WAV (must survive Managed `<id>__` rename!)
        fs::write(
            src_dir.join("RAINHvy_Studio_Storm.wav"),
            mk_wav(4800, 12_000, None),
        )
        .unwrap();

        // 2. P3 Image Sequence (4 identical 32x32 PNGs in `render/`)
        for idx in 1..=4 {
            fs::write(seq_dir.join(format!("shot_{idx:04}.png")), mk_png(32, 32)).unwrap();
        }

        // 3. P7 Audio Stems: 3 equal-length stems (1.0s) + 1 unequal outlier (2.5s)
        let ixml_full = b"<BWFXML><UCS><CATID>MUSCLoop</CATID></UCS><BPM>126</BPM><KEY>Am</KEY></BWFXML>";
        fs::write(stems_dir.join("track_full.wav"), mk_wav(48_000, 20_000, Some(ixml_full))).unwrap();
        fs::write(stems_dir.join("track_drums.wav"), mk_wav(48_000, 18_000, None)).unwrap();
        fs::write(stems_dir.join("track_bass.wav"), mk_wav(48_000, 15_000, None)).unwrap();
        fs::write(stems_dir.join("track_fx.wav"), mk_wav(120_000, 10_000, None)).unwrap();

        let _ = trove_store::Store::create_managed(&lib_dir, "P2").unwrap();
        let lib = Arc::new(RwLock::new(Library::open_managed_v1(&lib_dir).unwrap()));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        let req = BatchImportRequest {
            paths: vec![src_dir.to_string_lossy().into_owned()],
            folder_id: None,
            tags: Vec::new(),
            preserve_hierarchy: false,
            move_src: false,
            skip_duplicates: false,
            emulate_backup: false,
            package_paths: Vec::new(),
            overrides: HashMap::new(),
        };
        let mut job = BatchImportJob::start(req, None, host);
        job.wait_and_close();
        let snap = job.status_snapshot();
        assert_eq!(snap.phase, "completed", "{snap:?}");
        assert_eq!(snap.imported, 9, "{snap:?}");
        assert_eq!(snap.imported_sources.len(), snap.ids.len());
        assert!(snap.imported_sources.iter().all(|source| !source.is_empty()));

        let l = lib.read().unwrap();
        let s = l.store.as_ref().unwrap().lock().unwrap();

        // Filename UCS preserved despite Managed `<id>__` path!
        let rain_ucs: Option<String> = s
            .conn()
            .query_row(
                "SELECT dm.audio_ucs_cat FROM assets a JOIN asset_domain_meta dm ON dm.asset_id = a.id
                 WHERE a.name = 'RAINHvy_Studio_Storm'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(rain_ucs.as_deref(), Some("RAINHvy"));

        // Track full persisted waveform peaks (144 bytes) + BPM/Camelot Key/UCS
        let wf_len: i64 = s
            .conn()
            .query_row(
                "SELECT LENGTH(w.peaks) FROM assets a JOIN audio_waveforms w ON w.asset_id = a.id
                 WHERE a.name = 'track_full'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(wf_len, 144);
        let (bpm, key, ucs): (Option<f64>, Option<String>, Option<String>) = s
            .conn()
            .query_row(
                "SELECT dm.audio_bpm, dm.audio_key, dm.audio_ucs_cat
                 FROM assets a JOIN asset_domain_meta dm ON dm.asset_id = a.id
                 WHERE a.name = 'track_full'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(bpm, Some(126.0));
        assert_eq!(key.as_deref(), Some("8A"));
        assert_eq!(ucs.as_deref(), Some("MUSCLoop"));

        // P3 ImageSequence bundled with frame_count = 4
        let (seq_cnt, seq_frames): (i64, i64) = s
            .conn()
            .query_row(
                "SELECT compound_count, frame_count FROM assets WHERE compound_kind = ?1 AND representation = 1",
                [CompoundKind::ImageSequence as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(seq_cnt, 4);
        assert_eq!(seq_frames, 4);

        // P7 AudioStem bundled 3 equal tracks with track_full primary; unequal outlier track_fx stayed atomic!
        let (stem_primary_name, stem_cnt): (String, i64) = s
            .conn()
            .query_row(
                "SELECT name, compound_count FROM assets WHERE compound_kind = ?1 AND representation = 1",
                [CompoundKind::AudioStems as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(stem_primary_name, "track_full");
        assert_eq!(stem_cnt, 3);
        let fx_repr: i64 = s
            .conn()
            .query_row("SELECT representation FROM assets WHERE name = 'track_fx'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(fx_repr, AssetRepresentation::Atomic as i64);

        drop(s);
        drop(l);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v095_sqlite_blob_hash_preflight_reads_blobs_and_blocks_8kb_prefix_false_positives() {
        use sha1::{Digest as _, Sha1};
        use sha2::Sha256;

        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_v095_blob_preflight_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("BlobDup.trovelib");
        let src_seed = base.join("seed");
        let src_next = base.join("next");
        fs::create_dir_all(&src_seed).unwrap();
        fs::create_dir_all(&src_next).unwrap();

        // Build deterministic PNG-header-prefixed payloads:
        // 1) Small file (<= 8 KiB) -> prefix-only BLOB is exact full-file match
        let mut small_bytes = b"\x89PNG\r\n\x1a\n".to_vec();
        small_bytes.extend_from_slice(&[0x11u8; 512]);

        // 2) Large file A (> 8 KiB): prefix-only BLOB (content_sha256 = NULL)
        let mut shared_prefix_a = b"\x89PNG\r\n\x1a\n".to_vec();
        shared_prefix_a.resize(PREFIX_HASH_BYTES, 0xAA);
        let mut large_a_orig = shared_prefix_a.clone();
        large_a_orig.extend_from_slice(&[0x01u8; 4096]);
        let mut large_a_collision = shared_prefix_a.clone();
        large_a_collision.extend_from_slice(&[0x02u8; 4096]);
        assert_eq!(large_a_orig.len(), large_a_collision.len());
        assert_eq!(
            &large_a_orig[..PREFIX_HASH_BYTES],
            &large_a_collision[..PREFIX_HASH_BYTES]
        );

        // 3) Large file B (> 8 KiB): both content_prefix_sha1 BLOB and content_sha256 BLOB
        let mut shared_prefix_b = b"\x89PNG\r\n\x1a\n".to_vec();
        shared_prefix_b.resize(PREFIX_HASH_BYTES, 0xBB);
        let mut large_b_orig = shared_prefix_b.clone();
        large_b_orig.extend_from_slice(&[0x10u8; 4096]);
        let mut large_b_collision = shared_prefix_b.clone();
        large_b_collision.extend_from_slice(&[0x20u8; 4096]);
        assert_eq!(large_b_orig.len(), large_b_collision.len());
        assert_eq!(
            &large_b_orig[..PREFIX_HASH_BYTES],
            &large_b_collision[..PREFIX_HASH_BYTES]
        );

        fs::write(src_seed.join("small_orig.png"), &small_bytes).unwrap();
        fs::write(src_seed.join("large_a_orig.png"), &large_a_orig).unwrap();
        fs::write(src_seed.join("large_b_orig.png"), &large_b_orig).unwrap();

        let _ = trove_store::Store::create_managed(&lib_dir, "BlobDup").unwrap();
        let lib = Arc::new(RwLock::new(Library::open_managed_v1(&lib_dir).unwrap()));
        let events = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(TestHost {
            lib: lib.clone(),
            events: events.clone(),
        });

        // Step 1: Seed the 3 original files into the Managed `.trovelib`.
        let seed_req = BatchImportRequest {
            paths: vec![src_seed.to_string_lossy().into_owned()],
            folder_id: None,
            tags: Vec::new(),
            preserve_hierarchy: false,
            move_src: false,
            skip_duplicates: false,
            emulate_backup: false,
            package_paths: Vec::new(),
            overrides: HashMap::new(),
        };
        let mut seed_job = BatchImportJob::start(seed_req, None, host.clone());
        seed_job.wait_and_close();
        assert_eq!(seed_job.status_snapshot().imported, 3);

        // Step 2: Populate raw SQLite BLOB hash columns matching real Store schema:
        //   - small_orig:   20-byte content_prefix_sha1 BLOB only
        //   - large_a_orig: 20-byte content_prefix_sha1 BLOB only (NULL content_sha256)
        //   - large_b_orig: 20-byte content_prefix_sha1 BLOB + 32-byte content_sha256 BLOB
        {
            let l = lib.read().unwrap();
            let s = l.store.as_ref().unwrap().lock().unwrap();
            let small_pref = Sha1::digest(&small_bytes[..small_bytes.len().min(PREFIX_HASH_BYTES)]).to_vec();
            let a_pref = Sha1::digest(&large_a_orig[..PREFIX_HASH_BYTES]).to_vec();
            let b_pref = Sha1::digest(&large_b_orig[..PREFIX_HASH_BYTES]).to_vec();
            let b_sha256 = Sha256::digest(&large_b_orig).to_vec();
            assert_eq!(small_pref.len(), 20);
            assert_eq!(b_sha256.len(), 32);

            s.conn()
                .execute(
                    "UPDATE assets SET content_prefix_sha1 = ?1, content_sha256 = NULL WHERE name = 'small_orig'",
                    [small_pref.as_slice()],
                )
                .unwrap();
            s.conn()
                .execute(
                    "UPDATE assets SET content_prefix_sha1 = ?1, content_sha256 = NULL WHERE name = 'large_a_orig'",
                    [a_pref.as_slice()],
                )
                .unwrap();
            s.conn()
                .execute(
                    "UPDATE assets SET content_prefix_sha1 = ?1, content_sha256 = ?2 WHERE name = 'large_b_orig'",
                    [b_pref.as_slice(), b_sha256.as_slice()],
                )
                .unwrap();
        }

        // Verify `LibraryImportPreflight::from_library` actually reads BLOB columns (no silent InvalidColumnType drop!).
        {
            let l = lib.read().unwrap();
            let pre = LibraryImportPreflight::from_library(&l, true);
            assert_eq!(
                pre.store_prefix_hashes.values().map(HashSet::len).sum::<usize>(),
                3,
                "all 3 BLOB content_prefix_sha1 rows must be decoded"
            );
            assert_eq!(
                pre.store_sha256s.len(),
                1,
                "BLOB content_sha256 row must be decoded"
            );
            assert_eq!(
                pre.store_prefix_paths.len(),
                1,
                "only large_a_orig (size > 8KiB, no sha256) needs lazy path confirmation"
            );
            assert!(
                pre.size_to_orig_paths.is_empty(),
                "all 3 assets covered by SQLite hash preflight without fallback scan"
            );
        }

        // Step 3: Import 5 candidates with `skip_duplicates = true`:
        //   - small_dup.png        (exact dup of small_orig)   -> SKIPPED
        //   - large_a_dup.png      (exact dup of large_a_orig) -> SKIPPED (prefix hit + full hash confirmed)
        //   - large_a_distinct.png (same 8KiB prefix + size as large_a_orig, diff tail) -> IMPORTED!
        //   - large_b_dup.png      (exact dup of large_b_orig) -> SKIPPED (sha256 BLOB confirmed)
        //   - large_b_distinct.png (same 8KiB prefix + size as large_b_orig, diff tail) -> IMPORTED!
        fs::write(src_next.join("small_dup.png"), &small_bytes).unwrap();
        fs::write(src_next.join("large_a_dup.png"), &large_a_orig).unwrap();
        fs::write(src_next.join("large_a_distinct.png"), &large_a_collision).unwrap();
        fs::write(src_next.join("large_b_dup.png"), &large_b_orig).unwrap();
        fs::write(src_next.join("large_b_distinct.png"), &large_b_collision).unwrap();

        let next_req = BatchImportRequest {
            paths: vec![src_next.to_string_lossy().into_owned()],
            folder_id: None,
            tags: Vec::new(),
            preserve_hierarchy: false,
            move_src: false,
            skip_duplicates: true,
            emulate_backup: false,
            package_paths: Vec::new(),
            overrides: HashMap::new(),
        };
        let mut next_job = BatchImportJob::start(next_req, None, host);
        next_job.wait_and_close();
        let snap = next_job.status_snapshot();
        assert_eq!(snap.phase, "completed", "{snap:?}");
        assert_eq!(
            snap.skipped_duplicates, 3,
            "3 true duplicates must be skipped: {snap:?}"
        );
        assert_eq!(
            snap.imported, 2,
            "2 8KiB-prefix-colliding distinct files MUST NOT be falsely skipped: {snap:?}"
        );

        let l = lib.read().unwrap();
        let names: HashSet<&str> = l.records.iter().map(|r| r.name.as_str()).collect();
        assert!(names.contains("large_a_distinct"), "{names:?}");
        assert!(names.contains("large_b_distinct"), "{names:?}");
        assert!(!names.contains("small_dup"), "{names:?}");
        assert!(!names.contains("large_a_dup"), "{names:?}");
        assert!(!names.contains("large_b_dup"), "{names:?}");

        drop(l);
        let _ = fs::remove_dir_all(&base);
    }
}
