//! Core in-memory `.library` reader, `.rcache` accelerator, inverted indexes,
//! and O(1) incremental reload — aligned with `src/eagle_library.py`.

mod delta;
mod loaders;
mod open;
pub use open::ReconcileError;
mod reindex;
mod selection;

use serde::Serialize;
use serde_json::{json, Value};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
pub use trove_store::read::{
    AssetAiEnrichmentRow, AssetQualityRow, C2paSummary, RevLinkSummary,
};
use trove_store::read::{FolderPrivacyFlags, WatchStat};
pub use trove_store::{is_cloud_synced_path, scan_sync_conflict_files, XmpMode};
use trove_store::{HistoryState, Store};

use crate::cache::CacheSig;
use crate::query::{query_ex, QueryParams};
pub use crate::record::{
    item_uid_for_id, load_item_raw, load_item_record, resolve_child, valid_id, AiMetaSummary,
    DomainMetaSummary, ExifSummary, InternedStr, ItemRecord, ThinStr, PRIVACY_NO_AI_INDEX,
    PRIVACY_NO_CLOUD_AI, PRIVACY_NO_MCP,
};

/// A write has already committed. Only the read-side projection may be retried.
pub fn committed_refresh_message(err: impl std::fmt::Display) -> String {
    format!("写入已提交，内存刷新失败。请重新加载资源库，勿重复写入。{err}")
}

#[inline]
fn posting_insert(v: &mut Vec<u32>, pos_u32: u32) {
    if v.last().copied().is_none_or(|last| last < pos_u32) {
        v.push(pos_u32);
    } else if let Err(ins) = v.binary_search(&pos_u32) {
        v.insert(ins, pos_u32);
    }
}

#[inline]
fn posting_remove(v: &mut Vec<u32>, pos_u32: u32) {
    if let Ok(i) = v.binary_search(&pos_u32) {
        v.remove(i);
    }
}

const REV_DELTA_LOG_CAP: usize = 64;


/// Compact `u32`-indexed sparse side table (4-byte integer key, 0 duplicate `String` allocations).
/// Eliminates ~180–250 MiB of repeated asset-ID `String` heap keys across dense 500k libraries.
#[derive(Debug, Clone)]
pub struct IdxSideTable<T>(HashMap<u32, T>);

impl<T> Default for IdxSideTable<T> {
    #[inline]
    fn default() -> Self {
        Self(HashMap::new())
    }
}

impl<T> IdxSideTable<T> {
    #[inline]
    pub fn new() -> Self {
        Self(HashMap::new())
    }

    #[inline]
    pub fn with_capacity(cap: usize) -> Self {
        Self(HashMap::with_capacity(cap))
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.0.len()
    }

    #[inline]
    pub fn clear(&mut self) {
        self.0.clear();
    }

    #[inline]
    pub fn get_idx(&self, idx: usize) -> Option<&T> {
        let k = u32::try_from(idx).ok()?;
        self.0.get(&k)
    }

    #[inline]
    pub fn contains_idx(&self, idx: usize) -> bool {
        u32::try_from(idx).is_ok_and(|k| self.0.contains_key(&k))
    }

    #[inline]
    pub fn insert_idx(&mut self, idx: usize, val: T) -> Option<T> {
        let k = u32::try_from(idx).ok()?;
        self.0.insert(k, val)
    }

    #[inline]
    pub fn remove_idx(&mut self, idx: usize) -> Option<T> {
        let k = u32::try_from(idx).ok()?;
        self.0.remove(&k)
    }

    #[inline]
    pub fn entry_idx(&mut self, idx: usize) -> std::collections::hash_map::Entry<'_, u32, T> {
        self.0.entry(idx as u32)
    }

    #[inline]
    pub fn iter(&self) -> std::collections::hash_map::Iter<'_, u32, T> {
        self.0.iter()
    }

    /// Maintain exact `u32` index correspondence when `Library::records.swap_remove(removed)`
    /// moves `last` into slot `removed`.
    #[inline]
    pub(crate) fn swap_remove_idx(&mut self, removed: usize, last: usize) {
        if self.0.is_empty() {
            return;
        }
        if let Ok(r) = u32::try_from(removed) {
            self.0.remove(&r);
            if removed != last {
                if let Ok(l) = u32::try_from(last) {
                    if let Some(moved) = self.0.remove(&l) {
                        self.0.insert(r, moved);
                    }
                }
            }
        }
    }

    /// Remap indices after bulk `retain` (`drop_items`), dropping entries whose new index is `None`.
    pub(crate) fn remap_indices(&mut self, old_to_new: &[Option<u32>]) {
        if self.0.is_empty() {
            return;
        }
        let mut next = HashMap::with_capacity(self.0.len());
        for (old_idx, val) in self.0.drain() {
            if let Some(Some(new_idx)) = old_to_new.get(old_idx as usize) {
                next.insert(*new_idx, val);
            }
        }
        self.0 = next;
    }
}

/// Compact `u64`-UID-keyed sparse side table (0 duplicate `String` heap keys; identical slot width
/// to `HashMap<u32, T>` for 8-byte-aligned values) that preserves `.get(&str)` & `.is_empty()`
/// source compatibility for downstream callers (`trove-ffi`).
#[derive(Debug, Clone)]
pub struct CompactUidMap<T>(HashMap<u64, T>);

impl<T> Default for CompactUidMap<T> {
    #[inline]
    fn default() -> Self {
        Self(HashMap::new())
    }
}

impl<T> CompactUidMap<T> {
    #[inline]
    pub fn new() -> Self {
        Self(HashMap::new())
    }

    #[inline]
    pub fn with_capacity(cap: usize) -> Self {
        Self(HashMap::with_capacity(cap))
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.0.len()
    }

    #[inline]
    pub fn clear(&mut self) {
        self.0.clear();
    }

    #[inline]
    pub fn get(&self, id: &str) -> Option<&T> {
        if self.0.is_empty() {
            return None;
        }
        self.0.get(&item_uid_for_id(id))
    }

    #[inline]
    pub fn get_uid(&self, uid: u64) -> Option<&T> {
        if self.0.is_empty() {
            return None;
        }
        self.0.get(&uid)
    }

    #[inline]
    pub fn contains_key(&self, id: &str) -> bool {
        !self.0.is_empty() && self.0.contains_key(&item_uid_for_id(id))
    }

    #[inline]
    pub fn insert_uid(&mut self, uid: u64, val: T) -> Option<T> {
        self.0.insert(uid, val)
    }

    #[inline]
    pub fn insert_id(&mut self, id: &str, val: T) -> Option<T> {
        self.0.insert(item_uid_for_id(id), val)
    }

    #[inline]
    pub fn remove_uid(&mut self, uid: u64) -> Option<T> {
        self.0.remove(&uid)
    }

    #[inline]
    pub fn remove_id(&mut self, id: &str) -> Option<T> {
        if self.0.is_empty() {
            return None;
        }
        self.0.remove(&item_uid_for_id(id))
    }

    #[inline]
    pub fn iter(&self) -> std::collections::hash_map::Iter<'_, u64, T> {
        self.0.iter()
    }
}

#[inline]
fn to_lower_cow(s: &str) -> Cow<'_, str> {
    if s.is_ascii() && s.bytes().all(|b| !b.is_ascii_uppercase()) {
        Cow::Borrowed(s)
    } else {
        Cow::Owned(s.to_lowercase())
    }
}

/// Storage engine backing an opened `Library`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum LibraryMode {
    #[default]
    EagleLegacy,
    ManagedV1,
    InPlace,
}

impl LibraryMode {
    pub fn wire_kind(self) -> &'static str {
        match self {
            Self::EagleLegacy => "eagle_legacy",
            Self::ManagedV1 => "trove_managed",
            Self::InPlace => "in_place",
        }
    }
}

/// Detect whether `path` is a valid `.trovelib` (`ManagedV1`) or Eagle `.library` (`EagleLegacy`).
pub fn detect_library_mode(path: &Path) -> Option<LibraryMode> {
    if !path.is_dir() {
        return None;
    }
    if path.join("manifest.json").is_file() && path.join("catalog.sqlite").is_file() {
        return Some(LibraryMode::ManagedV1);
    }
    if path.join("metadata.json").is_file() && path.join("images").is_dir() {
        return Some(LibraryMode::EagleLegacy);
    }
    None
}

/// Returns `true` if `path` is a recognized `.trovelib` or Eagle `.library` directory.
pub fn is_valid_library_dir(path: &Path) -> bool {
    detect_library_mode(path).is_some()
}

/// Unbounded incremental delta batch applied in O(K) with at most one `rebuild_folder_caches`.
#[derive(Debug, Default)]
pub struct LibraryDeltaBatch {
    pub upserted: Vec<ItemRecord>,
    pub deleted_ids: Vec<String>,
    pub meta_changed: bool,
    pub history: Option<HistoryState>,
}

#[derive(Debug, Clone, Serialize)]
pub struct FlatFolder {
    pub id: String,
    pub name: String,
    pub depth: usize,
    pub count: usize,
    pub own: usize,
    pub source: String,
    #[serde(rename = "fsRelDir", skip_serializing_if = "Option::is_none")]
    pub fs_rel_dir: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SummaryStats {
    pub path: String,
    pub name: String,
    pub items: usize,
    pub deleted: usize,
    #[serde(rename = "noThumbFile")]
    pub no_thumb_file: usize,
    #[serde(rename = "noThumbFlagged")]
    pub no_thumb_flagged: usize,
    #[serde(rename = "noThumbUnmarked")]
    pub no_thumb_unmarked: usize,
    #[serde(rename = "hashkeyLeak")]
    pub hashkey_leak: usize,
    #[serde(rename = "withOriginal")]
    pub with_original: usize,
    #[serde(rename = "distinctTags")]
    pub distinct_tags: usize,
    pub folders: usize,
    pub corrupt: Vec<String>,
}

pub(crate) enum RecordOrder {
    Forward,
    Reverse,
    Mixed,
}

pub(crate) struct DefaultOrder {
    pub indices: Vec<usize>,
    pub record_order: RecordOrder,
}

pub struct Library {
    pub path: PathBuf,
    pub mode: LibraryMode,
    /// Immutable library identifier (`trv_<uuidv7>` for `.trovelib` / In-Place; `None` for Eagle).
    pub library_id: Option<String>,
    /// State directory used to locate out-of-library In-Place catalog & locks (`STATE_DIR`).
    pub state_dir: Option<PathBuf>,
    /// Actual `catalog.sqlite` path for `ManagedV1` / `InPlace` libraries.
    pub catalog_path: Option<PathBuf>,
    /// Mapping `root_id -> abs_path` for `InPlace` libraries.
    pub in_place_roots: HashMap<String, PathBuf>,
    /// `true` when an `InPlace` library's root volume is offline/unmounted (read-only preview).
    pub is_offline_readonly: bool,
    /// `true` when SQLite Sync-Safe Mode (`journal_mode = DELETE`) is active for cloud sync.
    pub sync_safe_mode: bool,
    /// `true` when cloud-sync conflict files (`*sync-conflict*` / `*conflicted copy*` / `*.sqlite-conflict*`)
    /// were detected — forces strict read-only protection (`is_writable_state() == false`).
    pub has_sync_conflict: bool,
    /// Detected cloud-sync conflict filenames (sorted).
    pub conflict_files: Vec<String>,
    /// Heuristic indicator that `path` sits inside a cloud-synced folder (iCloud / Syncthing / Dropbox / OneDrive).
    pub is_cloud_synced_path: bool,
    /// Active XMP sidecar sync mode (`Off` / `Read` / `ReadWrite`).
    pub xmp_mode: XmpMode,
    /// Open SQLite `Store` handle for `ManagedV1` / `InPlace` libraries (`Mutex` keeps `Library: Sync`).
    pub store: Option<Mutex<Store>>,
    pub history_state: HistoryState,
    pub folder_privacy: HashMap<String, FolderPrivacyFlags>,
    pub saved_filters: Vec<Value>,

    pub index_cache_dir: Option<PathBuf>,
    pub cache_hit: bool,
    pub cache_sig: Option<CacheSig>,
    pub cache_corrupt: Vec<String>,
    pub cache_written: bool,
    pub rev: u64,

    pub name: String,
    pub app_version: Option<String>,
    pub modification_time: Option<Value>,
    pub folders: Vec<Value>,
    pub smart_folders: Vec<Value>,
    pub tag_groups: Vec<Value>,
    pub tag_history: Vec<String>,
    pub compat_notes: Vec<String>,
    pub corrupt: Vec<String>,

    pub records: Vec<ItemRecord>,
    /// Retained empty (`0` bytes) for struct compatibility; queries iterate `0..records.len()` directly.
    pub all_indices: Vec<usize>,
    pub id_to_idx: HashMap<String, usize>,

    /// Compact sorted `u32` posting list per folder ID (4 B/item vs ~24 B/item in `HashSet<usize>`).
    pub folder_items: HashMap<String, Vec<u32>>,
    pub tag_counts: HashMap<String, usize>,
    pub tag_names: HashMap<String, String>,
    /// Compact sorted `u32` posting list per lowercase tag name.
    pub tag_items: HashMap<String, Vec<u32>>,
    /// Tag ontology: `alias_lower -> canonical_lower`.
    pub tag_synonyms: HashMap<String, String>,
    /// Tag ontology: `parent_lower -> [child_lower]`.
    pub tag_parents: HashMap<String, Vec<String>>,
    pub exts: HashMap<String, usize>,
    /// Compact sorted `u32` posting list per lowercase extension (4 B/item vs 16 B/item in `HashSet<usize>`).
    pub ext_items: HashMap<String, Vec<u32>>,
    /// Compact sorted `u32` posting list per `AssetDomain` (`0..=8`; +2 MB at 500k items).
    pub domain_items: [Vec<u32>; 9],
    /// Alive item counts per `AssetRepresentation` (`0=Atomic, 1=Compound, 2=Virtual, 3=Reference`).
    pub repr_counts: [usize; 4],
    pub deleted_set_idx: HashSet<usize>,
    pub untagged_set: HashSet<usize>,
    pub unfiled_set: HashSet<usize>,
    pub missing_ids: HashSet<String>,
    pub alive_count: usize,
    pub alive_bytes: u64,
    pub missing_alive_count: usize,
    pub star_counts: [usize; 6],
    pub no_thumb_file: usize,
    pub no_thumb_flagged: usize,
    pub no_thumb_unmarked: usize,
    pub hashkey_leak: usize,
    pub with_original: usize,

    pub folder_nodes: HashMap<String, Value>,
    pub folder_names: HashMap<String, String>,
    pub folder_name_to_id: HashMap<String, String>,
    pub flat_folders: Vec<FlatFolder>,

    // Parallel vectors indexed by item `order_pos`
    pub color_keys: Vec<u32>,
    /// Compact 36-byte continuous photographic Tone & OKLCH Split-Tone side table (`order_pos`).
    /// Zero `ItemRecord` (424 B) bloat; persisted out-of-library under `STATE_DIR/toneindex/`.
    pub tone_sigs: Vec<crate::tone_optics::ToneColorSig>,
    /// Whether the out-of-library `.tidx` pixel-exact cache has been overlaid onto `tone_sigs`.
    pub tone_index_loaded: bool,
    /// Compact `u32`-indexed OCR text side table (`item_idx -> recognized text`); 0 duplicate `String` keys!
    pub ocr_by_idx: IdxSideTable<String>,
    /// `true` only when `set_ocr_map()` injected in-memory OCR not yet guaranteed in SQLite `fts_assets`.
    pub ocr_overlay_dirty: bool,
    /// Compact `u64`-UID-indexed short virtual asset body text (`<= 8 KiB`); 0 duplicate `String` keys!
    pub payload_text_by_id: CompactUidMap<String>,
    /// Compact `u32`-indexed concatenated video shot bookmark labels/notes; 0 duplicate `String` keys!
    pub video_bookmark_text_by_idx: IdxSideTable<String>,
    /// Compact `u64`-UID-indexed per-asset watch footprint (`WatchStat`); 0 duplicate `String` keys!
    pub watch_stats_by_id: CompactUidMap<WatchStat>,
    /// Compact `u32`-indexed Vision quality metrics (`asset_quality`); 0 duplicate `String` keys!
    pub quality_by_idx: IdxSideTable<AssetQualityRow>,
    /// Compact `u32`-indexed VLM enrichment metadata (`asset_ai_enrichment`); 0 duplicate `String` keys!
    pub ai_enrichment_by_idx: IdxSideTable<AssetAiEnrichmentRow>,
    /// Compact `u32`-indexed shadow tags (`asset_tags` with `is_shadow = 1`); 0 duplicate `String` keys!
    pub shadow_tags_by_idx: IdxSideTable<Vec<String>>,
    /// Compact `u32`-indexed revision/link counts & 7-bit link_kind mask; 0 duplicate `String` keys!
    pub rev_links_by_idx: IdxSideTable<RevLinkSummary>,
    /// Compact `u32`-indexed C2PA provenance summary (`meta_json["c2pa"]` / `HAS_C2PA`); 0 duplicate `String` keys!
    pub c2pa_by_idx: IdxSideTable<C2paSummary>,
    /// Private vault root folder IDs persisted in `workflow_kv` (`section = 'vault_folders'`).
    pub vault_folder_ids: HashSet<String>,
    /// Expanded vault folder IDs (roots + all descendants), recomputed in `rebuild_folder_caches`.
    pub effective_vault_folder_ids: HashSet<String>,
    /// Compact `u32`-indexed searchable NFO sidecar text; 0 duplicate `String` keys!
    pub nfo_text_by_idx: IdxSideTable<String>,
    /// `true` only when `asset_text_content` has rows (0.000 ms overhead on pure photo libraries).
    pub has_cold_text_content: bool,

    /// Bounded ring buffer of `(rev, changed_(item_uid, item_idx), full_reset)` for O(Δ) `trove_lib_delta_since_rev`.
    rev_delta_log: VecDeque<(u64, Vec<(u64, u32)>, bool)>,

    default_order_cache: OnceLock<DefaultOrder>,
}

impl Library {
    fn empty_shell(abs: PathBuf, mode: LibraryMode, index_cache_dir: Option<&Path>) -> Self {
        let fallback_name = abs
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("library")
            .to_string();
        Self {
            path: abs,
            mode,
            library_id: None,
            state_dir: None,
            catalog_path: None,
            in_place_roots: HashMap::new(),
            is_offline_readonly: false,
            sync_safe_mode: false,
            has_sync_conflict: false,
            conflict_files: Vec::new(),
            is_cloud_synced_path: false,
            xmp_mode: XmpMode::Off,
            store: None,
            history_state: HistoryState::default(),
            folder_privacy: HashMap::new(),
            saved_filters: Vec::new(),
            index_cache_dir: index_cache_dir.map(Path::to_path_buf),
            cache_hit: false,
            cache_sig: None,
            cache_corrupt: Vec::new(),
            cache_written: false,
            rev: 0,
            name: fallback_name,
            app_version: None,
            modification_time: None,
            folders: Vec::new(),
            smart_folders: Vec::new(),
            tag_groups: Vec::new(),
            tag_history: Vec::new(),
            compat_notes: Vec::new(),
            corrupt: Vec::new(),
            records: Vec::new(),
            all_indices: Vec::new(),
            id_to_idx: HashMap::new(),
            folder_items: HashMap::new(),
            tag_counts: HashMap::new(),
            tag_names: HashMap::new(),
            tag_items: HashMap::new(),
            tag_synonyms: HashMap::new(),
            tag_parents: HashMap::new(),
            exts: HashMap::new(),
            ext_items: HashMap::new(),
            domain_items: Default::default(),
            repr_counts: [0; 4],
            deleted_set_idx: HashSet::new(),
            untagged_set: HashSet::new(),
            unfiled_set: HashSet::new(),
            missing_ids: HashSet::new(),
            alive_count: 0,
            alive_bytes: 0,
            missing_alive_count: 0,
            star_counts: [0; 6],
            no_thumb_file: 0,
            no_thumb_flagged: 0,
            no_thumb_unmarked: 0,
            hashkey_leak: 0,
            with_original: 0,
            folder_nodes: HashMap::new(),
            folder_names: HashMap::new(),
            folder_name_to_id: HashMap::new(),
            flat_folders: Vec::new(),
            color_keys: Vec::new(),
            tone_sigs: Vec::new(),
            tone_index_loaded: false,
            ocr_by_idx: IdxSideTable::new(),
            ocr_overlay_dirty: false,
            payload_text_by_id: CompactUidMap::new(),
            video_bookmark_text_by_idx: IdxSideTable::new(),
            watch_stats_by_id: CompactUidMap::new(),
            quality_by_idx: IdxSideTable::new(),
            ai_enrichment_by_idx: IdxSideTable::new(),
            shadow_tags_by_idx: IdxSideTable::new(),
            rev_links_by_idx: IdxSideTable::new(),
            c2pa_by_idx: IdxSideTable::new(),
            vault_folder_ids: HashSet::new(),
            effective_vault_folder_ids: HashSet::new(),
            nfo_text_by_idx: IdxSideTable::new(),
            has_cold_text_content: false,
            rev_delta_log: VecDeque::with_capacity(REV_DELTA_LOG_CAP),
            default_order_cache: OnceLock::new(),
        }
    }

    // -----------------------------------------------------------------------
    // Photographic Tone & Continuous OKLCH Optics Side-Table (`STATE_DIR/toneindex/`)
    // -----------------------------------------------------------------------

    /// Resolve out-of-library binary cache path (`STATE_DIR/toneindex/<hash>.tidx`).
    pub fn tone_index_path(&self) -> Option<PathBuf> {
        let base_dir = self
            .state_dir
            .clone()
            .or_else(|| self.index_cache_dir.clone())
            .unwrap_or_else(|| crate::platform::state_dir_default(None));
        let key = self
            .library_id
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| self.path.to_string_lossy().into_owned());
        if key.is_empty() {
            return None;
        }
        Some(crate::tone_optics::tone_index_file(&base_dir, &key))
    }

    #[inline]
    pub fn get_tone_sig_by_idx(&self, idx: usize) -> Option<crate::tone_optics::ToneColorSig> {
        self.tone_sigs.get(idx).copied().filter(|s| s.is_valid())
    }

    /// Overlay persisted pixel-exact tone signatures from `STATE_DIR/toneindex/<hash>.tidx`.
    pub fn load_tone_index_overlay(&mut self) {
        if self.tone_index_loaded || self.records.is_empty() {
            return;
        }
        self.tone_index_loaded = true;
        if self.tone_sigs.len() < self.records.len() {
            self.tone_sigs
                .resize(self.records.len(), crate::tone_optics::ToneColorSig::default());
        }
        let Some(path) = self.tone_index_path() else {
            return;
        };
        if !path.is_file() {
            return;
        }
        let persisted = crate::tone_optics::load_tone_index_map(&path);
        if persisted.is_empty() {
            return;
        }
        for (idx, rec) in self.records.iter().enumerate() {
            if let Some(&(saved_mtime, sig)) = persisted.get(&rec.item_uid) {
                if saved_mtime == rec.mtime || saved_mtime == i64::MIN {
                    self.tone_sigs[idx] = sig;
                }
            }
        }
    }

    /// Incrementally compute pixel-exact tone & split-color signatures from thumbnails on disk
    /// for up to `max_items` unindexed visual assets, persisting atomically to `STATE_DIR/toneindex/`.
    /// Returns `(upgraded_this_batch, total_pixel_exact, remaining_candidates)`.
    pub fn backfill_tone_index_batch(&mut self, max_items: usize) -> (usize, usize, usize) {
        self.load_tone_index_overlay();
        let n = self.records.len();
        if self.tone_sigs.len() < n {
            self.tone_sigs
                .resize(n, crate::tone_optics::ToneColorSig::default());
        }
        let budget = max_items.clamp(1, 2048);
        let mut upgraded = 0usize;
        let mut remaining = 0usize;
        let mut pixel_exact_total = 0usize;

        for idx in 0..n {
            let rec = &self.records[idx];
            if rec.is_deleted || rec.is_missing() {
                continue;
            }
            if self.tone_sigs[idx].is_pixel_exact() {
                pixel_exact_total += 1;
                continue;
            }
            let Some(img_path) = rec.thumb.as_ref().or(rec.original.as_ref()) else {
                continue;
            };
            let fk = trove_types::format_key_lower(rec.ext_lower.as_str());
            // Scan images, RAWs, designs, and video thumbnails (if thumb file exists)
            let can_scan = matches!(fk, "image" | "raw" | "design")
                || (rec.thumb.is_some() && matches!(fk, "video" | "3d" | "document"));
            if !can_scan {
                continue;
            }
            if upgraded >= budget {
                remaining += 1;
                continue;
            }
            let ext_for_decode = img_path
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or(rec.ext_lower.as_str());
            if let Some(sig) = crate::tone_optics::extract_image_tone_sig(img_path, ext_for_decode) {
                self.tone_sigs[idx] = sig;
                upgraded += 1;
                pixel_exact_total += 1;
            }
        }

        if upgraded > 0 {
            if let Some(path) = self.tone_index_path() {
                let iter = self
                    .records
                    .iter()
                    .enumerate()
                    .filter_map(|(i, rec)| {
                        let sig = self.tone_sigs.get(i).copied()?;
                        if sig.is_pixel_exact() {
                            Some((rec.item_uid, rec.mtime, sig))
                        } else {
                            None
                        }
                    });
                let _ = crate::tone_optics::save_tone_index_atomic(&path, iter);
            }
        }

        (upgraded, pixel_exact_total, remaining)
    }

    /// Search assets with the most similar tonal curve (1D-EMD on 16-bin perceptual luminance
    /// histograms), optionally coupled with OKLCH hue/chroma/warmth similarity when `lock_color`.
    /// Returns `(item_idx, distance_0_to_1)` sorted ascending by distance.
    pub fn search_similar_tone(
        &self,
        target: &crate::tone_optics::ToneColorSig,
        scope_indices: &[usize],
        exclude_idx: Option<usize>,
        limit: usize,
        lock_color: bool,
        max_distance: f32,
    ) -> Vec<(usize, f32)> {
        if !target.is_valid() {
            return Vec::new();
        }
        let max_d = max_distance.clamp(0.02, 1.0);
        let mut hits: Vec<(usize, f32)> = Vec::with_capacity(limit.min(512));

        for &idx in scope_indices {
            if exclude_idx == Some(idx) {
                continue;
            }
            let Some(sig) = self.tone_sigs.get(idx) else {
                continue;
            };
            if !sig.is_valid() {
                continue;
            }
            let emd = crate::tone_optics::tone_emd_1d(&target.hist16, &sig.hist16);
            let key_d = (target.key_u8 as f32 - sig.key_u8 as f32).abs() / 255.0;
            let con_d = (target.contrast_u8 as f32 - sig.contrast_u8 as f32).abs() / 255.0;
            let tone_d = emd * 0.72 + key_d * 0.16 + con_d * 0.12;

            let dist = if lock_color {
                let c_d = (target.chroma_u8 as f32 - sig.chroma_u8 as f32).abs() / 255.0;
                let w_d = (target.warmth_i8 as f32 - sig.warmth_i8 as f32).abs() / 200.0;
                let h_d = match (target.hue_deg(), sig.hue_deg()) {
                    (Some(ha), Some(hb)) => {
                        let d = (ha - hb).abs() % 360.0;
                        let circ = if d > 180.0 { 360.0 - d } else { d };
                        (circ / 180.0) as f32
                    }
                    (None, None) => 0.0,
                    _ => 0.55,
                };
                let color_d = h_d * 0.50 + c_d * 0.30 + w_d * 0.20;
                tone_d * 0.55 + color_d * 0.45
            } else {
                tone_d
            };

            if dist <= max_d {
                hits.push((idx, dist));
            }
        }

        hits.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        if limit > 0 && hits.len() > limit {
            hits.truncate(limit);
        }
        hits
    }

    // -----------------------------------------------------------------------
    // Compact Side-Table Public Accessors (O(1) by `idx` or `&str` via `id_to_idx`)
    // -----------------------------------------------------------------------

    #[inline]
    pub fn get_ocr_by_idx(&self, idx: usize) -> Option<&str> {
        self.ocr_by_idx.get_idx(idx).map(String::as_str)
    }

    #[inline]
    pub fn get_ocr(&self, id: &str) -> Option<&str> {
        if self.ocr_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.ocr_by_idx.get_idx(idx).map(String::as_str)
    }

    #[inline]
    pub fn has_ocr(&self) -> bool {
        !self.ocr_by_idx.is_empty()
    }

    /// Iterate `(asset_id, ocr_text)` over all in-memory OCR entries without copying keys.
    pub fn iter_ocr(&self) -> impl Iterator<Item = (&str, &str)> {
        self.ocr_by_idx.iter().filter_map(|(&idx, txt)| {
            self.records
                .get(idx as usize)
                .map(|r| (r.id.as_str(), txt.as_str()))
        })
    }

    #[inline]
    pub fn get_payload_text(&self, id: &str) -> Option<&str> {
        self.payload_text_by_id.get(id).map(String::as_str)
    }

    #[inline]
    pub fn get_payload_text_by_idx(&self, idx: usize) -> Option<&str> {
        if self.payload_text_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        self.payload_text_by_id.get_uid(rec.item_uid).map(String::as_str)
    }

    #[inline]
    pub fn get_video_bookmark_text_by_idx(&self, idx: usize) -> Option<&str> {
        self.video_bookmark_text_by_idx.get_idx(idx).map(String::as_str)
    }

    #[inline]
    pub fn get_video_bookmark_text(&self, id: &str) -> Option<&str> {
        if self.video_bookmark_text_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.video_bookmark_text_by_idx.get_idx(idx).map(String::as_str)
    }

    #[inline]
    pub fn get_watch_stat(&self, id: &str) -> Option<&WatchStat> {
        self.watch_stats_by_id.get(id)
    }

    #[inline]
    pub fn get_watch_stat_by_idx(&self, idx: usize) -> Option<&WatchStat> {
        if self.watch_stats_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        self.watch_stats_by_id.get_uid(rec.item_uid)
    }

    #[inline]
    pub fn get_quality(&self, id: &str) -> Option<&AssetQualityRow> {
        if self.quality_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.quality_by_idx.get_idx(idx)
    }

    #[inline]
    pub fn get_ai_enrichment(&self, id: &str) -> Option<&AssetAiEnrichmentRow> {
        if self.ai_enrichment_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.ai_enrichment_by_idx.get_idx(idx)
    }

    #[inline]
    pub fn get_shadow_tags_by_idx(&self, idx: usize) -> Option<&[String]> {
        self.shadow_tags_by_idx.get_idx(idx).map(Vec::as_slice)
    }

    #[inline]
    pub fn get_shadow_tags(&self, id: &str) -> Option<&[String]> {
        if self.shadow_tags_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.shadow_tags_by_idx.get_idx(idx).map(Vec::as_slice)
    }

    #[inline]
    pub fn get_rev_links(&self, id: &str) -> Option<&RevLinkSummary> {
        if self.rev_links_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.rev_links_by_idx.get_idx(idx)
    }

    #[inline]
    pub fn get_c2pa(&self, id: &str) -> Option<&C2paSummary> {
        if self.c2pa_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.c2pa_by_idx.get_idx(idx)
    }

    #[inline]
    pub fn get_nfo_text_by_idx(&self, idx: usize) -> Option<&str> {
        self.nfo_text_by_idx.get_idx(idx).map(String::as_str)
    }

    #[inline]
    pub fn get_nfo_text(&self, id: &str) -> Option<&str> {
        if self.nfo_text_by_idx.is_empty() {
            return None;
        }
        let &idx = self.id_to_idx.get(id)?;
        self.nfo_text_by_idx.get_idx(idx).map(String::as_str)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 7 (`quality`) — zero SQLite query.
    #[inline]
    pub fn quality_meta_for(&self, idx: usize) -> Option<&AssetQualityRow> {
        if self.quality_by_idx.is_empty() {
            return None;
        }
        self.quality_by_idx.get_idx(idx)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 8 (`aiEnrichment`) — zero SQLite query.
    #[inline]
    pub fn ai_enrichment_for(&self, idx: usize) -> Option<&AssetAiEnrichmentRow> {
        if self.ai_enrichment_by_idx.is_empty() {
            return None;
        }
        self.ai_enrichment_by_idx.get_idx(idx)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 9 (`revLinks`) — zero SQLite query.
    /// Returns `Some((rev_count, link_count))` iff at least one count is non-zero.
    #[inline]
    pub fn rev_link_counts_for(&self, idx: usize) -> Option<(u16, u16)> {
        if self.rev_links_by_idx.is_empty() {
            return None;
        }
        let s = self.rev_links_by_idx.get_idx(idx)?;
        if s.rev_count == 0 && s.link_count == 0 {
            None
        } else {
            Some((s.rev_count, s.link_count))
        }
    }

    /// Read-only sparse RAM lookup for revision count, link count, and 7-bit `link_kinds_mask`.
    #[inline]
    pub fn rev_link_summary_for(&self, idx: usize) -> Option<&RevLinkSummary> {
        if self.rev_links_by_idx.is_empty() {
            return None;
        }
        self.rev_links_by_idx.get_idx(idx)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 10 (`c2pa`) — zero SQLite query.
    #[inline]
    pub fn c2pa_summary_for(&self, idx: usize) -> Option<&C2paSummary> {
        if self.c2pa_by_idx.is_empty() {
            return None;
        }
        self.c2pa_by_idx.get_idx(idx)
    }

    pub(crate) fn extract_video_bookmark_summary(val: &Value) -> (u16, String) {
        let Some(arr) = val.as_array() else {
            return (0, String::new());
        };
        let count = arr.len().min(u16::MAX as usize) as u16;
        let mut parts: Vec<&str> = Vec::new();
        for item in arr {
            if let Some(lbl) = item.get("label").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                parts.push(lbl);
            }
            if let Some(note) = item.get("note").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                parts.push(note);
            }
        }
        (count, parts.join(" "))
    }

    /// Synchronize in-memory `video_bookmark_count` and searchable bookmark text after
    /// `video_bookmarks.set` / `video_bookmarks.upsert` without reloading the entire library.
    pub fn sync_video_bookmarks_for_asset(&mut self, asset_id: &str, bookmarks_val: &Value) {
        let (cnt, text) = Self::extract_video_bookmark_summary(bookmarks_val);
        if let Some(&idx) = self.id_to_idx.get(asset_id) {
            if text.is_empty() {
                self.video_bookmark_text_by_idx.remove_idx(idx);
            } else {
                self.video_bookmark_text_by_idx.insert_idx(idx, text);
            }
            if let Some(rec) = self.records.get_mut(idx) {
                if cnt > 0 {
                    let dm = rec
                        .domain_meta
                        .get_or_insert_with(|| Box::new(DomainMetaSummary::default()));
                    dm.video_bookmark_count = cnt;
                } else if let Some(ref mut dm) = rec.domain_meta {
                    dm.video_bookmark_count = 0;
                }
                let uid = rec.item_uid;
                self.rev = self.rev.saturating_add(1);
                self.record_rev_delta(vec![(uid, idx as u32)], false);
            }
        }
    }

    /// The handle survives a full reload. Its cache keys must never repeat,
    /// and all indices from the old snapshot are invalid after the swap.
    pub fn replace_after_reload(&mut self, mut fresh: Self) {
        fresh.rev = self.rev + 1;
        fresh.rev_delta_log.clear();
        fresh.record_rev_delta(Vec::new(), true);
        *self = fresh;
    }

    pub(crate) fn record_rev_delta(&mut self, mut pairs: Vec<(u64, u32)>, full_reset: bool) {
        if !full_reset && pairs.len() > 1 {
            pairs.sort_unstable();
            pairs.dedup();
        }
        if self.rev_delta_log.len() >= REV_DELTA_LOG_CAP {
            self.rev_delta_log.pop_front();
        }
        self.rev_delta_log.push_back((self.rev, pairs, full_reset));
    }

    /// Return `(current_rev, full_reset, changed_item_uids)` since `since_rev`.
    pub fn delta_since_rev(&self, since_rev: u64) -> (u64, bool, Vec<u64>) {
        let (rev, full_reset, uids, _) = self.delta_since_rev_with_indices(since_rev);
        (rev, full_reset, uids)
    }

    /// O(Δ) return of `(current_rev, full_reset, changed_item_uids, changed_indices)` since `since_rev`,
    /// avoiding O(N) scans over 500k records when hint indices match `item_uid`.
    pub fn delta_since_rev_with_indices(&self, since_rev: u64) -> (u64, bool, Vec<u64>, Vec<u32>) {
        if since_rev == self.rev {
            return (self.rev, false, Vec::new(), Vec::new());
        }
        if since_rev > self.rev {
            return (self.rev, true, Vec::new(), Vec::new());
        }
        let Some(&(oldest_rev, _, _)) = self.rev_delta_log.front() else {
            return (self.rev, true, Vec::new(), Vec::new());
        };
        if since_rev < oldest_rev.saturating_sub(1) {
            return (self.rev, true, Vec::new(), Vec::new());
        }
        let mut uids = Vec::new();
        let mut indices = Vec::new();
        let mut unresolved_uids: HashSet<u64> = HashSet::new();
        for (rev, pairs, full_reset) in &self.rev_delta_log {
            if *rev <= since_rev {
                continue;
            }
            if *full_reset {
                return (self.rev, true, Vec::new(), Vec::new());
            }
            for &(uid, hint_idx) in pairs {
                uids.push(uid);
                if hint_idx != u32::MAX
                    && self
                        .records
                        .get(hint_idx as usize)
                        .is_some_and(|r| r.item_uid == uid)
                {
                    indices.push(hint_idx);
                } else if hint_idx != u32::MAX {
                    unresolved_uids.insert(uid);
                }
            }
        }
        if !unresolved_uids.is_empty() {
            for (i, r) in self.records.iter().enumerate() {
                if unresolved_uids.contains(&r.item_uid) {
                    indices.push(i as u32);
                }
            }
        }
        if uids.len() > 1 {
            uids.sort_unstable();
            uids.dedup();
        }
        if indices.len() > 1 {
            indices.sort_unstable();
            indices.dedup();
        }
        (self.rev, false, uids, indices)
    }

    pub fn query<'a>(&'a self, params: &QueryParams<'_>) -> (Vec<&'a ItemRecord>, usize) {
        let (rows, total, _) = query_ex(self, params);
        (rows, total)
    }

    pub fn query_ex<'a>(&'a self, params: &QueryParams<'_>) -> (Vec<&'a ItemRecord>, usize, u64) {
        query_ex(self, params)
    }

    pub fn summary_stats(&self) -> SummaryStats {
        SummaryStats {
            path: self.path.to_string_lossy().into_owned(),
            name: self.name.clone(),
            items: self.records.len(),
            deleted: self.deleted_set_idx.len(),
            no_thumb_file: self.no_thumb_file,
            no_thumb_flagged: self.no_thumb_flagged,
            no_thumb_unmarked: self.no_thumb_unmarked,
            hashkey_leak: self.hashkey_leak,
            with_original: self.with_original,
            distinct_tags: self.tag_counts.len(),
            folders: self.flat_folders.len(),
            corrupt: self.corrupt.iter().take(5).cloned().collect(),
        }
    }

    pub fn tags_summary(&self) -> Vec<Value> {
        let mut counts: HashMap<String, (String, usize)> = HashMap::new();
        for (name, &cnt) in &self.tag_counts {
            let k = name.trim().to_lowercase();
            let e = counts.entry(k).or_insert_with(|| (name.clone(), 0));
            e.1 += cnt;
        }
        for ht in &self.tag_history {
            let k = ht.trim().to_lowercase();
            if !k.is_empty() {
                counts.entry(k).or_insert_with(|| (ht.clone(), 0));
            }
        }
        let mut out: Vec<(String, usize)> = counts.into_values().collect();
        out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        out.into_iter().map(|(n, c)| json!({"name": n, "count": c})).collect()
    }
}

pub fn normalize_tag_groups(raw: Option<&Value>) -> Vec<Value> {
    let Some(arr) = raw.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut rows = Vec::new();
    for g in arr {
        let Some(obj) = g.as_object() else { continue };
        let gid = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
        if gid.is_empty() {
            continue;
        }
        let mut seen = HashSet::new();
        let mut tags = Vec::new();
        match obj.get("tags") {
            Some(Value::String(s)) => {
                let st = s.trim();
                if !st.is_empty() {
                    tags.push(st.to_string());
                }
            }
            Some(Value::Array(ta)) => {
                for t in ta {
                    if let Some(s) = t.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        let k = s.to_lowercase();
                        if seen.insert(k) {
                            tags.push(s.to_string());
                        }
                    }
                }
            }
            _ => {}
        }
        let mut row = serde_json::Map::new();
        row.insert("id".into(), Value::String(gid));
        row.insert("name".into(), Value::String(obj.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string()));
        row.insert("tags".into(), Value::Array(tags.into_iter().map(Value::String).collect()));
        for k in ["color", "description"] {
            if let Some(v) = obj.get(k).filter(|v| !v.is_null() && v.as_str() != Some("")) {
                row.insert(k.into(), v.clone());
            }
        }
        rows.push(Value::Object(row));
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{make_asset_row, make_folder, make_upsert, unique_temp_path};
    use std::fs;
    use trove_store::InPlaceOpenOptions;

    #[test]
    fn apply_records_batch_updates_indexes_folders_and_rev_once() {
        let p = unique_temp_path("trove_core_batch", ".library");
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(p.join("images/IT1.info")).unwrap();
        fs::write(
            p.join("metadata.json"),
            r#"{"folders":[{"id":"F1","name":"Alpha","children":[]}],"smartFolders":[],"modificationTime":1000}"#,
        )
        .unwrap();
        fs::write(
            p.join("images/IT1.info/metadata.json"),
            r#"{"id":"IT1","name":"one","ext":"png","size":100,"btime":1000,"tags":["t1"],"folders":["F1"],"star":2}"#,
        )
        .unwrap();
        fs::write(p.join("images/IT1.info/one.png"), b"PNG").unwrap();

        let mut lib = Library::open(&p, None).unwrap();
        lib.records[0].people = vec!["Alice".into()];
        let _ = lib.default_alive_indices();
        let rev0 = lib.rev;

        // Write updated IT1 + 2 new items IT2, IT3 and new folder F2 on disk
        fs::write(
            p.join("metadata.json"),
            r#"{"folders":[{"id":"F1","name":"Alpha","children":[]},{"id":"F2","name":"Beta","children":[]}],"smartFolders":[],"modificationTime":2000}"#,
        )
        .unwrap();
        fs::write(
            p.join("images/IT1.info/metadata.json"),
            r#"{"id":"IT1","name":"one","ext":"png","size":100,"btime":1000,"tags":["t1","t2"],"folders":["F1"],"star":5}"#,
        )
        .unwrap();
        for (id, name, fld, btime) in [("IT2", "two", "F2", 2000), ("IT3", "three", "F2", 3000)] {
            let d = p.join("images").join(format!("{id}.info"));
            fs::create_dir_all(&d).unwrap();
            fs::write(
                d.join("metadata.json"),
                format!(r#"{{"id":"{id}","name":"{name}","ext":"jpg","size":250,"btime":{btime},"tags":["t2"],"folders":["{fld}"],"star":4}}"#),
            )
            .unwrap();
            fs::write(d.join(format!("{name}.jpg")), b"JPG").unwrap();
        }

        let batch = Library::load_records_from_disk(
            &p,
            &["IT1".into(), "IT2".into(), "IT3".into()],
        );
        assert_eq!(batch.len(), 3);
        let applied = lib.apply_records_batch(batch, true);
        assert_eq!(applied, 3);
        assert_eq!(lib.rev, rev0 + 1);
        assert_eq!(lib.records.len(), 3);
        assert_eq!(lib.alive_count, 3);
        assert_eq!(lib.alive_bytes, 600);
        assert_eq!(lib.records[0].people, vec!["Alice".to_string()]);
        assert_eq!(lib.records[0].star, Some(5));
        assert_eq!(lib.tag_counts.get("t2").copied(), Some(3));
        assert_eq!(lib.flat_folders.len(), 2);
        let f2 = lib.flat_folders.iter().find(|f| f.id == "F2").unwrap();
        assert_eq!(f2.count, 2);
        assert_eq!(lib.default_alive_indices().len(), 3);
        // IT3 has highest btime so it must be first in default_alive_indices
        assert_eq!(lib.records[lib.default_alive_indices()[0]].id, "IT3");

        // An unchanged domain and tag prefix must retain exactly the postings of a full rebuild.
        for (deleted, tags) in [
            (false, vec!["t1", "t2", "T1", "t3", "t4", "t5"]),
            (false, vec!["t1", "t2"]),
            (true, vec!["t1", "t2"]),
            (false, vec!["t1", "t2"]),
            (false, vec![]),
        ] {
            let mut edited = Library::load_records_from_disk(&p, &["IT1".into()]).pop().unwrap();
            edited.tags = tags.into_iter().map(str::to_owned).collect();
            edited.is_deleted = deleted;
            lib.apply_records_batch(vec![edited], false);
            let domains = lib.domain_items.clone();
            let tags = lib.tag_items.clone();
            let counts = lib.tag_counts.clone();
            let untagged = lib.untagged_set.clone();
            lib.reindex();
            assert_eq!(lib.domain_items, domains);
            assert_eq!(lib.tag_items, tags);
            assert_eq!(lib.tag_counts, counts);
            assert_eq!(lib.untagged_set, untagged);
        }

        let _ = fs::remove_dir_all(&p);
    }

    #[test]
    fn library_is_send_and_sync_and_managed_v1_delta_batch_roundtrip() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<Library>();

        let p = unique_temp_path("trove_core_managed_v1", ".trovelib");
        let _ = fs::remove_dir_all(&p);

        let mut store = Store::create_managed(&p, "NativeStudio").unwrap();
        let expected_id = store.library_id().to_string();
        store
            .create_folders_batch(
                &[trove_store::FolderCreate {
                    icon_color: "#ff5500".into(),
                    ..make_folder("F1", "Design")
                }],
                "新建文件夹",
            )
            .unwrap();
        let rel = trove_store::managed_media_rel_path("A1", "hero", "png");
        let up = trove_store::AssetUpsert {
            folder_ids: vec!["F1".into()],
            tags: vec!["ui".into()],
            ..make_upsert(trove_store::AssetRow {
                rel_path: rel.clone(),
                mime: Some("image/png".into()),
                width: Some(800.0),
                height: Some(600.0),
                size_bytes: 2048,
                star: 3,
                dominant_rgb: Some(0x00FF0000),
                palettes_json: Some(r#"[{"color":[255,0,0],"ratio":100}]"#.into()),
                ..make_asset_row("A1", "hero", "png")
            })
        };
        store.upsert_assets_batch(&[up], "导入").unwrap();
        drop(store);

        let mut lib = Library::open(&p, None).unwrap();
        assert_eq!(lib.mode, LibraryMode::ManagedV1);
        assert_eq!(lib.library_id.as_deref(), Some(expected_id.as_str()));
        assert_eq!(lib.records.len(), 1);
        assert_eq!(lib.records[0].original, Some(lib.path.join("media").join(&rel)));
        assert_eq!(lib.flat_folders.len(), 1);
        assert_eq!(lib.flat_folders[0].count, 1);
        assert!(!lib.write_index_cache());

        // Mutate directly via lib.store -> incremental sync_from_store_delta (insert + update + undo)
        let rep = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.update_assets_batch(
                &[trove_store::AssetPatch {
                    asset_id: "A1".into(),
                    star: Some(5),
                    tags: Some(vec!["ui".into(), "featured".into()]),
                    ..Default::default()
                }],
                "五星精选",
            )
            .unwrap()
        };
        let rev0 = lib.rev;
        lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history)).unwrap();
        assert_eq!(lib.rev, rev0 + 1);
        assert_eq!(lib.records[0].star, Some(5));
        assert_eq!(lib.tag_counts.get("featured").copied(), Some(1));
        assert!(lib.history_state.can_undo);
        assert!(!lib.history_state.can_redo);

        // Undo & sync_from_store_delta
        let u = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.undo().unwrap()
        };
        lib.sync_from_store_delta(&u.touched_asset_ids, false, Some(u.history)).unwrap();
        assert_eq!(lib.records[0].star, Some(3));
        assert!(lib.tag_counts.get("featured").is_none());
        assert!(lib.history_state.can_redo);

        // Undo insert (physical delete from assets -> swap_remove_record)
        let u2 = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.undo().unwrap()
        };
        lib.sync_from_store_delta(&u2.touched_asset_ids, false, Some(u2.history)).unwrap();
        assert_eq!(lib.records.len(), 0);
        assert_eq!(lib.alive_count, 0);
        assert_eq!(lib.flat_folders[0].count, 0);

        // Redo insert -> restores A1
        let r2 = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.redo().unwrap()
        };
        lib.sync_from_store_delta(&r2.touched_asset_ids, false, Some(r2.history)).unwrap();
        assert_eq!(lib.records.len(), 1);
        assert_eq!(lib.flat_folders[0].count, 1);

        let _ = fs::remove_dir_all(&p);
    }

    fn test_synthetic_exif_jpeg() -> Vec<u8> {
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II");
        tiff.extend_from_slice(&42u16.to_le_bytes());
        tiff.extend_from_slice(&8u32.to_le_bytes());
        let ifd0_entries = 4u16;
        let exif_ifd_off = 8usize + 2 + (ifd0_entries as usize) * 12 + 4; // 62
        let exif_entries = 5u16;
        let data_start = exif_ifd_off + 2 + (exif_entries as usize) * 12 + 4; // 128

        let mut extra = Vec::new();
        let alloc = |buf: &mut Vec<u8>, bytes: &[u8]| -> u32 {
            let off = (data_start + buf.len()) as u32;
            buf.extend_from_slice(bytes);
            if buf.len() % 2 == 1 {
                buf.push(0);
            }
            off
        };
        let make_b = b"Sony\0";
        let model_b = b"ILCE-7RV\0";
        let lens_b = b"FE 50mm F1.4 GM\0";
        let make_off = alloc(&mut extra, make_b);
        let model_off = alloc(&mut extra, model_b);
        let lens_off = alloc(&mut extra, lens_b);
        let mut exp_b = Vec::new();
        exp_b.extend_from_slice(&1u32.to_le_bytes());
        exp_b.extend_from_slice(&250u32.to_le_bytes()); // 0.004s
        let exp_off = alloc(&mut extra, &exp_b);
        let mut fn_b = Vec::new();
        fn_b.extend_from_slice(&14u32.to_le_bytes());
        fn_b.extend_from_slice(&10u32.to_le_bytes()); // f/1.4
        let fn_off = alloc(&mut extra, &fn_b);
        let mut fl_b = Vec::new();
        fl_b.extend_from_slice(&50u32.to_le_bytes());
        fl_b.extend_from_slice(&1u32.to_le_bytes()); // 50mm
        let fl_off = alloc(&mut extra, &fl_b);

        let push_e = |b: &mut Vec<u8>, tag: u16, typ: u16, cnt: u32, val: u32| {
            b.extend_from_slice(&tag.to_le_bytes());
            b.extend_from_slice(&typ.to_le_bytes());
            b.extend_from_slice(&cnt.to_le_bytes());
            b.extend_from_slice(&val.to_le_bytes());
        };
        tiff.extend_from_slice(&ifd0_entries.to_le_bytes());
        push_e(&mut tiff, 0x010F, 2, make_b.len() as u32, make_off);
        push_e(&mut tiff, 0x0110, 2, model_b.len() as u32, model_off);
        push_e(&mut tiff, 0x8769, 4, 1, exif_ifd_off as u32);
        push_e(&mut tiff, 0x0112, 3, 1, 1);
        tiff.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(tiff.len(), exif_ifd_off);

        tiff.extend_from_slice(&exif_entries.to_le_bytes());
        push_e(&mut tiff, 0x829A, 5, 1, exp_off); // ExposureTime
        push_e(&mut tiff, 0x829D, 5, 1, fn_off);  // FNumber
        push_e(&mut tiff, 0x8827, 3, 1, 800);     // ISO
        push_e(&mut tiff, 0x920A, 5, 1, fl_off);  // FocalLength
        push_e(&mut tiff, 0xA434, 2, lens_b.len() as u32, lens_off);
        tiff.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(tiff.len(), data_start);
        tiff.extend_from_slice(&extra);

        let mut jpg = vec![0xFF, 0xD8];
        let mut app1 = Vec::new();
        app1.extend_from_slice(b"Exif\0\0");
        app1.extend_from_slice(&tiff);
        let seg_len = (app1.len() + 2) as u16;
        jpg.extend_from_slice(&[0xFF, 0xE1]);
        jpg.extend_from_slice(&seg_len.to_be_bytes());
        jpg.extend_from_slice(&app1);
        jpg.extend_from_slice(&[0xFF, 0xD9]);
        jpg
    }

    fn test_synthetic_ai_png(prompt_text: &str) -> Vec<u8> {
        fn chunk(ctype: &[u8; 4], payload: &[u8]) -> Vec<u8> {
            let mut out = Vec::with_capacity(12 + payload.len());
            out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            out.extend_from_slice(ctype);
            out.extend_from_slice(payload);
            out.extend_from_slice(&[0u8; 4]);
            out
        }
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        let mut ihdr = [0u8; 13];
        ihdr[3] = 4;
        ihdr[7] = 4;
        ihdr[8] = 8;
        ihdr[9] = 2;
        png.extend_from_slice(&chunk(b"IHDR", &ihdr));
        let mut text = b"parameters\0".to_vec();
        text.extend_from_slice(prompt_text.as_bytes());
        png.extend_from_slice(&chunk(b"tEXt", &text));
        png.extend_from_slice(&chunk(b"IEND", &[]));
        png
    }

    #[test]
    fn m3_inplace_exif_conditions_and_ai_prompt_model_search() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_core_m3_exif_ai_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("Photos");
        let state = base.join("state");
        fs::create_dir_all(root.join("Camera")).unwrap();
        fs::create_dir_all(root.join("AI")).unwrap();

        fs::write(root.join("Camera/sony_shot.jpg"), test_synthetic_exif_jpeg()).unwrap();
        fs::write(
            root.join("AI/cyber_girl.png"),
            test_synthetic_ai_png(
                "masterpiece, cyberpunk rainy neon alley\nNegative prompt: blurry, watermark\nSteps: 28, Sampler: Euler, CFG scale: 6.5, Seed: 424242, Model: flux1-dev",
            ),
        )
        .unwrap();

        let lib = Library::open_inplace(&root, &state, &InPlaceOpenOptions::default()).unwrap();
        assert_eq!(lib.mode, LibraryMode::InPlace);
        assert!(!lib.is_offline_readonly);
        assert_eq!(lib.records.len(), 2);

        // Zero pollution in user root directory
        let root_entries: Vec<String> = fs::read_dir(&root)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(root_entries.iter().all(|n| !n.contains("trove") && !n.ends_with(".sqlite")));

        // Verify EXIF conditions actually evaluate (no longer dead code!)
        let cond_exif = json!([{
            "match": "AND",
            "rules": [
                {"property": "camera", "method": "contain", "value": "ILCE-7RV"},
                {"property": "iso", "method": "between", "value": [400, 1600]},
                {"property": "aperture", "method": "<=", "value": [2.0]},
                {"property": "focalLength", "method": "=", "value": [50]},
                {"property": "shutter", "method": "<", "value": [0.01]}
            ]
        }]);
        let (rows, total) = lib.query(&QueryParams {
            conditions: Some(&cond_exif),
            ..Default::default()
        });
        assert_eq!(total, 1);
        assert_eq!(rows[0].name, "sony_shot");

        // Negative EXIF test: ISO > 3200 must NOT match
        let cond_miss = json!([{"rules": [{"property": "iso", "method": ">", "value": [3200]}]}]);
        assert_eq!(
            lib.query(&QueryParams {
                conditions: Some(&cond_miss),
                ..Default::default()
            })
            .1,
            0
        );

        // Verify free-text & prefix AI prompt/model search
        let (r1, t1) = lib.query(&QueryParams {
            q: Some("cyberpunk"),
            ..Default::default()
        });
        assert_eq!(t1, 1);
        assert_eq!(r1[0].name, "cyber_girl");

        let (r2, t2) = lib.query(&QueryParams {
            q: Some("prompt:neon model:flux1-dev"),
            ..Default::default()
        });
        assert_eq!(t2, 1);
        assert_eq!(r2[0].name, "cyber_girl");

        let (r3, t3) = lib.query(&QueryParams {
            q: Some("-prompt:cyberpunk"),
            ..Default::default()
        });
        assert_eq!(t3, 1);
        assert_eq!(r3[0].name, "sony_shot");

        let (r4, t4) = lib.query(&QueryParams {
            q: Some("camera:sony"),
            ..Default::default()
        });
        assert_eq!(t4, 1);
        assert_eq!(r4[0].name, "sony_shot");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn m3_folder_privacy_fail_closed_inheritance_mcp_context_and_offline_preview() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_core_m3_priv_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("StudioRoot");
        let state = base.join("state");
        fs::create_dir_all(root.join("Public")).unwrap();
        fs::create_dir_all(root.join("Secret/Deep")).unwrap();
        fs::write(root.join("Public/pub.png"), test_synthetic_ai_png("public scene")).unwrap();
        fs::write(root.join("Secret/Deep/deep.png"), test_synthetic_ai_png("deep secret")).unwrap();

        let mut lib = Library::open_inplace(&root, &state, &InPlaceOpenOptions::default()).unwrap();
        assert_eq!(lib.records.len(), 2);

        let f_pub_id = lib
            .flat_folders
            .iter()
            .find(|f| f.name == "Public")
            .unwrap()
            .id
            .clone();
        let f_secret_id = lib
            .flat_folders
            .iter()
            .find(|f| f.name == "Secret")
            .unwrap()
            .id
            .clone();
        let f_deep_id = lib
            .flat_folders
            .iter()
            .find(|f| f.name == "Deep")
            .unwrap()
            .id
            .clone();
        let pub_id = lib.records.iter().find(|r| r.name == "pub").unwrap().id.clone();
        let deep_id = lib.records.iter().find(|r| r.name == "deep").unwrap().id.clone();

        // Add a third item belonging to BOTH Public and Secret (multi-folder fail-closed test)
        let shared_id = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.set_folder_privacy(
                &f_secret_id,
                trove_store::FolderPrivacyUpdate {
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                },
                "隐私隔离",
            )
            .unwrap();
            let primary_root = st.primary_root_id().unwrap();
            let up = trove_store::AssetUpsert {
                folder_ids: vec![f_pub_id.clone(), f_secret_id.clone()],
                tags: vec!["dual_secret".into()],
                ..make_upsert(trove_store::AssetRow {
                    root_id: primary_root,
                    rel_path: "Public/shared_dual.png".into(),
                    mime: Some("image/png".into()),
                    width: Some(4.0),
                    height: Some(4.0),
                    size_bytes: 64,
                    btime_ms: 5000,
                    mtime_ms: 5000,
                    star: 5,
                    triage: 1,
                    ..make_asset_row("SHARED1", "shared_dual", "png")
                })
            };
            st.upsert_assets_batch(&[up], "add shared").unwrap();
            "SHARED1".to_string()
        };
        lib.sync_from_store_delta(&[shared_id.clone()], true, None).unwrap();

        // Downward inheritance: Deep inherits Secret's privacy flags
        assert!(lib.is_folder_mcp_visible(&f_pub_id));
        assert!(!lib.is_folder_mcp_visible(&f_secret_id));
        assert!(!lib.is_folder_mcp_visible(&f_deep_id));
        assert!(!lib.is_folder_ai_allowed(&f_deep_id));

        // Fail-closed asset privacy flags
        let rec_pub = &lib.records[lib.id_to_idx[&pub_id]];
        let rec_deep = &lib.records[lib.id_to_idx[&deep_id]];
        let rec_shared = &lib.records[lib.id_to_idx[&shared_id]];
        assert!(!rec_pub.no_mcp() && !rec_pub.no_ai_index());
        assert!(rec_deep.no_mcp() && rec_deep.no_ai_index());
        assert!(rec_shared.no_mcp() && rec_shared.no_ai_index());

        // Normal query sees all 3; MCP query sees ONLY pub_id
        assert_eq!(lib.query(&QueryParams::default()).1, 3);
        let (mcp_rows, mcp_total) = lib.query(&QueryParams {
            mcp_context: true,
            ..Default::default()
        });
        assert_eq!(mcp_total, 1);
        assert_eq!(mcp_rows[0].id, pub_id);

        // Querying hidden folder directly under MCP returns 0
        assert_eq!(
            lib.query(&QueryParams {
                folder: Some(&f_deep_id),
                mcp_context: true,
                ..Default::default()
            })
            .1,
            0
        );
        // Querying public folder under MCP excludes SHARED1
        let (pub_mcp, pub_mcp_total) = lib.query(&QueryParams {
            folder: Some(&f_pub_id),
            mcp_context: true,
            ..Default::default()
        });
        assert_eq!(pub_mcp_total, 1);
        assert_eq!(pub_mcp[0].id, pub_id);

        // Offline volume simulation: remove root dir -> reopen preserves catalog in read-only mode
        drop(lib);
        fs::remove_dir_all(&root).unwrap();
        let offline_lib = Library::open_inplace(
            &root,
            &state,
            &InPlaceOpenOptions {
                initial_scan: Some(false),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(offline_lib.is_offline_readonly);
        assert_eq!(offline_lib.records.len(), 3);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn m4_compact_record_sync_safe_conflict_and_xmp_library_apis() {
        // 1. Compact memory invariants (v0.9.0 hard cap <= 440 B; target 424 B)
        assert!(
            std::mem::size_of::<ItemRecord>() <= 440,
            "ItemRecord size regressed: {} bytes (budget <= 440 B)",
            std::mem::size_of::<ItemRecord>()
        );
        assert_eq!(std::mem::size_of::<InternedStr>(), 4);
        assert_eq!(std::mem::size_of::<ThinStr>(), 8);
        let p1 = InternedStr::intern_lower("PNG");
        assert_eq!(p1.as_str(), "png");
        let p_dyn = InternedStr::intern_lower("M4CustomExt");
        assert_eq!(p_dyn.as_str(), "m4customext");
        assert_eq!(InternedStr::intern("m4customext"), p_dyn);
        let t_empty = ThinStr::new("");
        assert!(t_empty.is_empty());
        let t_val = ThinStr::new("https://trove.local");
        assert_eq!(t_val.as_str(), "https://trove.local");

        // 2. Cloud-path heuristic (.stfolder), Sync-Safe Mode, and Sync-Conflict read-only protection
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_core_m4_sync_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(base.join(".stfolder")).unwrap();
        let lib_dir = base.join("Synced.trovelib");
        let store = Store::create_managed(&lib_dir, "Synced").unwrap();
        drop(store);

        let mut lib = Library::open(&lib_dir, None).unwrap();
        assert!(lib.is_cloud_synced_path, "ancestor .stfolder must be detected");
        assert!(
            lib.sync_safe_mode,
            "Syncthing (.stfolder) libraries must auto-enable Sync-Safe (journal_mode=DELETE)"
        );
        assert!(!lib.has_sync_conflict);
        assert!(lib.is_writable_state());
        assert_eq!(lib.xmp_mode, XmpMode::Off);

        lib.set_sync_safe_mode(false).unwrap();
        assert!(!lib.sync_safe_mode);
        lib.set_sync_safe_mode(true).unwrap();
        assert!(lib.sync_safe_mode);
        lib.set_xmp_mode(XmpMode::ReadWrite).unwrap();
        assert_eq!(lib.xmp_mode, XmpMode::ReadWrite);

        // Drop conflict copy -> refresh_sync_state & reopen both enter read-only protection!
        let conflict_file = lib_dir.join("catalog.sqlite.sync-conflict-20261130-120000");
        fs::write(&conflict_file, b"conflict").unwrap();
        lib.refresh_sync_state();
        assert!(lib.has_sync_conflict);
        assert!(!lib.is_writable_state());
        assert!(!lib.conflict_files.is_empty());
        drop(lib);

        let mut ro_lib = Library::open(&lib_dir, None).unwrap();
        assert!(ro_lib.sync_safe_mode);
        assert!(ro_lib.has_sync_conflict);
        assert!(!ro_lib.is_writable_state());
        assert!(ro_lib.set_sync_safe_mode(false).is_err());

        // Removing conflict copy and refreshing restores writable state on reopen
        fs::remove_file(&conflict_file).unwrap();
        ro_lib.refresh_sync_state();
        assert!(!ro_lib.has_sync_conflict);
        assert!(ro_lib.is_writable_state());
        drop(ro_lib);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p0_08_compact_side_tables_survive_swap_remove_and_drop_items() {
        let mut lib = Library::empty_shell(
            PathBuf::from("/tmp/p0_08_mem_test"),
            LibraryMode::ManagedV1,
            None,
        );
        for (i, id) in ["A1", "B2", "C3", "D4"].iter().enumerate() {
            let mut rec = ItemRecord::placeholder();
            rec.order_pos = i;
            rec.id = (*id).to_string();
            rec.item_uid = item_uid_for_id(id);
            rec.set_name_and_lower(format!("Asset {id}"));
            lib.id_to_idx.insert((*id).to_string(), i);
            lib.records.push(rec);
        }
        lib.reindex();

        // Populate all 10 compact side tables for A1 (idx=0), C3 (idx=2), D4 (idx=3)
        for &id in &["A1", "C3", "D4"] {
            let idx = lib.id_to_idx[id];
            let uid = lib.records[idx].item_uid;
            lib.ocr_by_idx.insert_idx(idx, format!("ocr_{id}"));
            lib.payload_text_by_id.insert_uid(uid, format!("payload_{id}"));
            lib.video_bookmark_text_by_idx.insert_idx(idx, format!("bm_{id}"));
            lib.watch_stats_by_id.insert_uid(
                uid,
                WatchStat {
                    pc: (idx as u32) + 10,
                    lv: 1_700_000_000_000 + (idx as i64),
                    ws: 42,
                },
            );
            lib.quality_by_idx.insert_idx(
                idx,
                AssetQualityRow {
                    aesthetic_score: Some(0.8 + (idx as f32) * 0.01),
                    sharp_score: Some(0.9),
                    blur_score: Some(0.05),
                    eyes_closed: false,
                    is_utility: false,
                },
            );
            lib.ai_enrichment_by_idx.insert_idx(
                idx,
                AssetAiEnrichmentRow {
                    caption: format!("cap_{id}"),
                    style: String::new(),
                    lighting: String::new(),
                    mood: String::new(),
                    model_id: None,
                    shadow_tags: Vec::new(),
                },
            );
            lib.shadow_tags_by_idx.insert_idx(idx, vec![format!("stag_{id}")]);
            lib.rev_links_by_idx.insert_idx(
                idx,
                RevLinkSummary {
                    rev_count: (idx as u16) + 1,
                    link_count: 2,
                    link_kinds_mask: 1,
                },
            );
            lib.c2pa_by_idx.insert_idx(
                idx,
                C2paSummary {
                    digital_source_type: "camera".to_string(),
                    issuer: Some(format!("Issuer_{id}")),
                },
            );
            lib.nfo_text_by_idx.insert_idx(idx, format!("nfo_{id}"));
        }

        // Verify string-keyed O(1) getters before mutation
        assert_eq!(lib.get_ocr("A1"), Some("ocr_A1"));
        assert_eq!(lib.get_payload_text("D4"), Some("payload_D4"));
        assert_eq!(lib.get_video_bookmark_text("D4"), Some("bm_D4"));
        assert_eq!(lib.get_watch_stat("D4").map(|w| w.pc), Some(13));
        assert_eq!(lib.get_ai_enrichment("D4").map(|a| a.caption.as_str()), Some("cap_D4"));
        assert_eq!(lib.get_shadow_tags("D4"), Some(&["stag_D4".to_string()][..]));
        assert_eq!(lib.get_rev_links("D4").map(|r| r.rev_count), Some(4));
        assert_eq!(lib.get_c2pa("D4").and_then(|c| c.issuer.as_deref()), Some("Issuer_D4"));
        assert_eq!(lib.get_nfo_text("D4"), Some("nfo_D4"));

        // Swap-remove A1 (idx 0) -> D4 (last=3) moves into idx 0!
        lib.swap_remove_record(0);
        assert_eq!(lib.records[0].id, "D4");
        assert_eq!(lib.id_to_idx.get("D4"), Some(&0));
        assert!(lib.get_ocr("A1").is_none());
        assert!(lib.get_payload_text("A1").is_none());
        assert!(lib.get_watch_stat("A1").is_none());
        assert_eq!(lib.get_ocr("D4"), Some("ocr_D4"));
        assert_eq!(lib.get_ocr_by_idx(0), Some("ocr_D4"));
        assert_eq!(lib.get_video_bookmark_text("D4"), Some("bm_D4"));
        assert_eq!(lib.quality_meta_for(0).and_then(|q| q.sharp_score), Some(0.9));
        assert_eq!(lib.ai_enrichment_for(0).map(|a| a.caption.as_str()), Some("cap_D4"));
        assert_eq!(lib.get_shadow_tags_by_idx(0), Some(&["stag_D4".to_string()][..]));
        assert_eq!(lib.rev_link_counts_for(0), Some((4, 2)));
        assert_eq!(lib.c2pa_summary_for(0).and_then(|c| c.issuer.as_deref()), Some("Issuer_D4"));
        assert_eq!(lib.get_nfo_text_by_idx(0), Some("nfo_D4"));
        assert_eq!(lib.watch_stats_by_id.get("D4").map(|w| w.pc), Some(13));
        assert_eq!(lib.payload_text_by_id.get("D4").map(String::as_str), Some("payload_D4"));

        // Bulk drop_items removing B2 -> shifts C3 from idx 2 to idx 1 cleanly
        assert_eq!(lib.drop_items(&["B2".to_string()]), 1);
        assert_eq!(lib.id_to_idx.get("C3"), Some(&1));
        assert_eq!(lib.get_ocr("C3"), Some("ocr_C3"));
        assert_eq!(lib.get_ocr_by_idx(1), Some("ocr_C3"));
        assert_eq!(lib.get_nfo_text("C3"), Some("nfo_C3"));
        assert_eq!(lib.get_c2pa("C3").and_then(|c| c.issuer.as_deref()), Some("Issuer_C3"));
        assert_eq!(lib.get_rev_links("C3").map(|r| r.rev_count), Some(3));
        assert_eq!(lib.get_ocr("D4"), Some("ocr_D4"));
    }
}
