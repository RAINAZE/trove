//! Bulk hot-projection reader for `trove-store`.
//!
//! Reads the entire catalog in a single consistent transaction using sequential table scans
//! (fixed O(1) query count, zero N+1 queries) to populate Rust's in-memory `Library` projection.

use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

mod delta;
mod stream;
mod extensions;
mod workflow;
pub use delta::{AssetSyncRow, LibraryDeltaProjection, LibraryMetaDelta, StoreSyncCursor};

use crate::undo::HistoryState;
use crate::{load_meta_map, Store, StoreError, StoreResult};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InPlaceRootRow {
    pub root_id: String,
    pub label: String,
    pub abs_path: String,
    pub volume_uuid: Option<String>,
    pub root_dev: Option<i64>,
    pub root_ino: Option<i64>,
    pub ignore_globs_json: String,
    pub xmp_mode: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetRow {
    pub id: String,
    pub root_id: String,
    pub rel_path: String,
    pub fs_dev: Option<i64>,
    pub fs_ino: Option<i64>,
    pub content_prefix_sha1: Option<Vec<u8>>,
    pub content_sha256: Option<Vec<u8>>,
    pub name: String,
    pub ext: String,
    pub mime: Option<String>,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub size_bytes: i64,
    pub duration_sec: Option<f64>,
    pub btime_ms: i64,
    pub mtime_ms: i64,
    pub file_mtime_ns: i64,
    pub star: i64,
    pub triage: i64,
    pub is_deleted: bool,
    pub deleted_at_ms: Option<i64>,
    pub is_missing: bool,
    pub url: String,
    pub annotation: String,
    pub dominant_rgb: Option<i64>,
    pub palettes_json: Option<String>,
    pub thumb_rel_path: Option<String>,
    pub thumb_max_dim: i64,
    pub ai_privacy: i64,
    pub extra_json: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetExifRow {
    pub asset_id: String,
    pub camera: Option<String>,
    pub lens: Option<String>,
    pub iso: Option<f64>,
    pub aperture: Option<f64>,
    pub focal_length: Option<f64>,
    pub shutter_sec: Option<f64>,
    pub taken_at_ms: Option<i64>,
    pub orientation: Option<i64>,
    pub color_space: Option<String>,
    pub gps_lat: Option<f64>,
    pub gps_lon: Option<f64>,
    pub raw_exif_json: Option<String>,
}

/// Hot AI summary kept in memory (omits cold multi-KB `workflow_json` / `raw_params_text`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetAiMetaSummary {
    pub asset_id: String,
    pub generator: Option<String>,
    pub prompt: String,
    pub negative_prompt: String,
    pub model_name: Option<String>,
    pub model_hash: Option<String>,
    pub sampler: Option<String>,
    pub scheduler: Option<String>,
    pub seed: Option<String>,
    pub steps: Option<i64>,
    pub cfg_scale: Option<f64>,
    pub loras_json: Option<String>,
}

/// Full AI metadata row including cold `workflow_json` & `raw_params_text`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetAiMetaRow {
    pub asset_id: String,
    pub generator: Option<String>,
    pub prompt: String,
    pub negative_prompt: String,
    pub model_name: Option<String>,
    pub model_hash: Option<String>,
    pub sampler: Option<String>,
    pub scheduler: Option<String>,
    pub seed: Option<String>,
    pub steps: Option<i64>,
    pub cfg_scale: Option<f64>,
    pub loras_json: Option<String>,
    pub workflow_json: Option<String>,
    pub raw_params_text: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetOcrRow {
    pub asset_id: String,
    pub text: String,
    pub empty_stamp: Option<String>,
    pub lang: Option<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderRow {
    pub id: String,
    pub parent_id: Option<String>,
    pub name: String,
    pub description: String,
    pub icon: String,
    pub icon_color: String,
    pub source: String,
    pub fs_rel_dir: Option<String>,
    pub sort_order: i64,
    pub order_by: String,
    pub sort_increase: bool,
    pub password_hash: String,
    pub password_tips: String,
    pub ai_indexing_allowed: bool,
    pub mcp_visible: bool,
    pub cloud_ai_allowed: bool,
    pub blueprint_json: Option<String>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub extra_json: Option<String>,
}

/// Effective privacy flags computed down the folder hierarchy (fail-closed inheritance).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderPrivacyFlags {
    pub ai_indexing_allowed: bool,
    pub mcp_visible: bool,
    pub cloud_ai_allowed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TagRow {
    pub id: i64,
    pub name: String,
    pub name_lower: String,
    pub is_starred: bool,
    pub in_history: bool,
    pub color: Option<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TagGroupRow {
    pub id: String,
    pub name: String,
    pub color: Option<String>,
    pub description: Option<String>,
    pub sort_order: i64,
    pub members_lower: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SmartFolderRow {
    pub id: String,
    pub parent_id: Option<String>,
    pub name: String,
    pub icon: String,
    pub icon_color: String,
    pub description: String,
    pub conditions_json: String,
    pub sort_order: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedFilterRow {
    pub id: String,
    pub name: String,
    pub rule_json: String,
    pub sort_order: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StackRow {
    pub id: String,
    pub name: String,
    pub lead_asset_id: String,
    pub created_at_ms: i64,
    pub member_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExclusiveFolderGroupRow {
    pub id: String,
    pub name: String,
    pub folder_ids_json: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutoTriageRuleRow {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub rule_json: String,
    pub sort_order: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MoodboardNodeRow {
    pub id: String,
    pub board_id: String,
    pub asset_id: String,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
    pub z_index: i64,
    pub note: String,
    #[serde(default)]
    pub rotation: f64,
    #[serde(default)]
    pub locked: bool,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub meta_json: Option<String>,
}

/// Sparse Schema v2 per-asset extended metadata (loaded only for rows with non-default fields).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetV2ExtRow {
    pub rotation_deg: i64,
    pub focal_x: Option<f64>,
    pub focal_y: Option<f64>,
    pub media_flags: u32,
    pub frame_count: u32,
    pub raw_preview_offset: Option<i64>,
    pub raw_preview_len: Option<i64>,
    pub color_profile: Option<String>,
    pub xmp_mtime_ns: i64,
}

/// Sparse Schema v3 orthogonal 3D taxonomy & compound state columns on `assets`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetV3ExtRow {
    pub domain: u8,
    pub representation: u8,
    pub subtype: u8,
    pub card_grammar: u8,
    pub traits: u64,
    pub compound_kind: u8,
    pub compound_count: u16,
    pub bundle_policy: u8,
}

/// Single member row inside a Compound asset (`asset_members`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetMemberRow {
    pub id: String,
    pub parent_asset_id: String,
    pub root_id: String,
    pub rel_path: String,
    pub role: String,
    pub is_primary: bool,
    pub sort_order: i64,
    pub frame_index: Option<i64>,
    pub weight_value: Option<i64>,
    pub sub_label: String,
    pub ext: String,
    pub size_bytes: i64,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub fs_dev: Option<i64>,
    pub fs_ino: Option<i64>,
    pub file_mtime_ns: i64,
    pub content_prefix_sha1: Option<Vec<u8>>,
    pub content_sha256: Option<Vec<u8>>,
    pub is_missing: bool,
    pub meta_json: Option<String>,
}

/// First-class Virtual / Inline payload row (`asset_payloads`, <= 2 MiB hard ceiling).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetPayloadRow {
    pub asset_id: String,
    pub payload_kind: String,
    pub schema_version: i64,
    pub mime: String,
    pub body_text: String,
    pub body_json: Option<String>,
    pub preview_text: String,
    pub content_sha256: Option<Vec<u8>>,
    pub updated_at_ms: i64,
}

/// Sparse domain-specific metadata row (`asset_domain_meta`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetDomainMetaRow {
    pub asset_id: String,
    pub font_family: Option<String>,
    pub font_subfamily: Option<String>,
    pub font_style_cls: Option<String>,
    pub font_license: Option<String>,
    pub font_cjk_mask: i64,
    pub font_axes_json: Option<String>,
    pub audio_bpm: Option<f64>,
    pub audio_key: Option<String>,
    pub audio_lufs: Option<f64>,
    pub audio_ucs_cat: Option<String>,
    pub mesh_triangles: Option<i64>,
    pub mesh_materials: Option<i64>,
    pub pbr_slots_mask: i64,
    pub aigc_arch: Option<String>,
    pub page_count: Option<i64>,
    pub code_lang: Option<String>,
    pub aggregation_key: Option<String>,
    pub embedded_preview_json: Option<String>,
    pub meta_json: Option<String>,
    pub updated_at_ms: i64,
}

/// Chunked full-text row (`asset_text_content`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetTextChunkRow {
    pub asset_id: String,
    pub source_kind: String,
    pub chunk_index: i64,
    pub ts_start_sec: Option<f64>,
    pub ts_end_sec: Option<f64>,
    pub lang: Option<String>,
    pub text: String,
    pub updated_at_ms: i64,
}

/// Directional cross-asset link row (`asset_links`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetLinkRow {
    pub src_asset_id: String,
    pub dst_asset_id: String,
    pub link_kind: String,
    pub meta_json: Option<String>,
    pub created_at_ms: i64,
}

/// Compound dissolve suppression key (`bundle_suppressions`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BundleSuppressionRow {
    pub root_id: String,
    pub dir_rel: String,
    pub group_key: String,
    pub created_at_ms: i64,
}

/// Batched viewport metadata payload gathered for `trove_items_card_meta_slab`.
#[derive(Debug, Clone, Default)]
pub struct CardMetaBatchRow {
    pub member_count: u16,
    pub member_roles: Vec<String>,
    pub payload_kind: Option<String>,
    pub preview_text: Option<String>,
    pub body_json: Option<String>,
    pub domain_meta: Option<AssetDomainMetaRow>,
    pub audio_peaks_64: Option<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MoodboardRow {
    pub id: String,
    pub name: String,
    pub canvas_state_json: Option<String>,
    pub updated_at_ms: i64,
    pub nodes: Vec<MoodboardNodeRow>,
}

/// Compact per-asset watch footprint persisted in `workflow_kv` (`section = 'watch_stats'`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WatchStat {
    #[serde(default)]
    pub pc: u32,
    #[serde(default)]
    pub lv: i64,
    #[serde(default)]
    pub ws: u32,
}

/// Compact per-asset Vision quality metrics (`asset_quality`) kept sparsely in RAM.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetQualityRow {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub aesthetic_score: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sharp_score: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub blur_score: Option<f32>,
    #[serde(default)]
    pub eyes_closed: bool,
    #[serde(default)]
    pub is_utility: bool,
}

/// Sparse per-asset VLM enrichment metadata (`asset_ai_enrichment`) kept in RAM.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetAiEnrichmentRow {
    #[serde(default)]
    pub caption: String,
    #[serde(default)]
    pub style: String,
    #[serde(default)]
    pub lighting: String,
    #[serde(default)]
    pub mood: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shadow_tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
}

/// Compact per-asset revision count, link count, and `asset_links.link_kind` 7-bit mask.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RevLinkSummary {
    pub rev_count: u16,
    pub link_count: u16,
    pub link_kinds_mask: u8,
}

/// Compact per-asset C2PA provenance summary extracted from `asset_domain_meta.meta_json["c2pa"]`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct C2paSummary {
    /// Canonical classification: `"camera" | "ai_generated" | "edited" | "unknown"`.
    pub digital_source_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
}

/// Map canonical `asset_links.link_kind` string into its 7-bit bitmask position (`0..=6`).
#[inline]
pub fn link_kind_to_bit(raw: &str) -> u8 {
    match raw.trim().to_ascii_lowercase().as_str() {
        "prompt_output" => 1 << 0,
        "workflow_output" => 1 << 1,
        "model_sample" => 1 << 2,
        "book_excerpt" => 1 << 3,
        "lut_reference" => 1 << 4,
        "derived_from" => 1 << 5,
        "related" => 1 << 6,
        _ => 0,
    }
}

/// Normalize a C2PA `digitalSourceType` value to the canonical #24 contract enum.
#[inline]
pub fn normalize_c2pa_source_type(raw: Option<&str>) -> &'static str {
    match raw
        .map(str::trim)
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "camera" | "digitalcapture" | "digital_capture" => "camera",
        "ai_generated" | "aigenerated" | "ai" | "trainedalgorithmicmedia" => "ai_generated",
        "edited" | "composite" => "edited",
        _ => "unknown",
    }
}

/// Fast-path extraction of `C2paSummary` from `asset_domain_meta.meta_json["c2pa"]`.
/// Performs a substring pre-check so non-C2PA rows incur zero JSON parsing overhead.
pub fn extract_c2pa_summary_from_meta_json(meta_json: Option<&str>) -> Option<C2paSummary> {
    let raw = meta_json?;
    if !raw.contains("\"c2pa\"") {
        return None;
    }
    let val: Value = serde_json::from_str(raw).ok()?;
    let c2pa = val.get("c2pa")?.as_object()?;
    if c2pa.get("hasC2pa").or_else(|| c2pa.get("has_c2pa")).and_then(Value::as_bool) == Some(false) {
        return None;
    }
    let src = normalize_c2pa_source_type(
        c2pa.get("digitalSourceType")
            .or_else(|| c2pa.get("digital_source_type"))
            .or_else(|| c2pa.get("src"))
            .and_then(Value::as_str),
    );
    let issuer = c2pa
        .get("issuer")
        .or_else(|| c2pa.get("iss"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    Some(C2paSummary {
        digital_source_type: src.to_string(),
        issuer,
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonRow {
    pub id: String,
    pub name: String,
    pub seq: i64,
    pub favorite: bool,
    pub hidden: bool,
}

/// Single-asset incremental delta projection fetched by ID for O(K) in-memory sync.
#[derive(Debug, Clone)]
pub struct AssetDeltaProjection {
    pub asset: AssetRow,
    pub v2_ext: AssetV2ExtRow,
    pub video_bookmarks: Option<Value>,
    pub watch_stat: Option<WatchStat>,
    pub folder_ids: Vec<String>,
    pub tags: Vec<String>,
    pub people: Vec<String>,
    pub ocr_text: Option<String>,
    pub exif: Option<AssetExifRow>,
    pub ai_meta: Option<AssetAiMetaSummary>,
    pub v3_ext: Option<AssetV3ExtRow>,
    pub traits_ext: u64,
    pub domain_meta: Option<AssetDomainMetaRow>,
    pub short_payload_text: Option<String>,
}

/// Lightweight library metadata snapshot for O(1) folder/tag/smartfolder/savedfilter refresh.
#[derive(Debug, Clone, Default)]
pub struct StoreMetaSnapshot {
    pub folders: Vec<FolderRow>,
    pub tags: Vec<TagRow>,
    pub tag_groups: Vec<TagGroupRow>,
    pub smart_folders: Vec<SmartFolderRow>,
    pub saved_filters: Vec<SavedFilterRow>,
    pub history: HistoryState,
}

/// Complete hot in-memory projection loaded in one snapshot from `catalog.sqlite`.
#[derive(Debug, Clone, Default)]
pub struct StoreProjection {
    pub meta: HashMap<String, String>,
    pub in_place_roots: Vec<InPlaceRootRow>,
    pub assets: Vec<AssetRow>,
    pub asset_folders: HashMap<String, Vec<String>>,
    pub asset_tags: HashMap<String, Vec<String>>,
    pub asset_shadow_tags: HashMap<String, Vec<String>>,
    pub asset_exif: HashMap<String, AssetExifRow>,
    pub asset_ai_meta: HashMap<String, AssetAiMetaSummary>,
    pub asset_ocr: HashMap<String, AssetOcrRow>,
    pub folders: Vec<FolderRow>,
    pub tags: Vec<TagRow>,
    pub tag_groups: Vec<TagGroupRow>,
    pub smart_folders: Vec<SmartFolderRow>,
    pub saved_filters: Vec<SavedFilterRow>,
    pub stacks: Vec<StackRow>,
    pub tag_synonyms: HashMap<String, String>,
    pub tag_parents: HashMap<String, Vec<String>>,
    pub exclusive_folder_groups: Vec<ExclusiveFolderGroupRow>,
    pub auto_triage_rules: Vec<AutoTriageRuleRow>,
    pub moodboards: Vec<MoodboardRow>,
    pub people: Vec<PersonRow>,
    pub asset_people: HashMap<String, Vec<String>>,
    pub asset_v2_ext: HashMap<String, AssetV2ExtRow>,
    pub history: HistoryState,
}

pub(crate) fn map_asset_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<AssetRow> {
    Ok(AssetRow {
        id: r.get(0)?,
        root_id: r.get(1)?,
        rel_path: r.get(2)?,
        fs_dev: r.get(3)?,
        fs_ino: r.get(4)?,
        content_prefix_sha1: r.get(5)?,
        content_sha256: r.get(6)?,
        name: r.get(7)?,
        ext: r.get(8)?,
        mime: r.get(9)?,
        width: r.get(10)?,
        height: r.get(11)?,
        size_bytes: r.get(12)?,
        duration_sec: r.get(13)?,
        btime_ms: r.get(14)?,
        mtime_ms: r.get(15)?,
        file_mtime_ns: r.get(16)?,
        star: r.get(17)?,
        triage: r.get(18)?,
        is_deleted: r.get::<_, i64>(19)? != 0,
        deleted_at_ms: r.get(20)?,
        is_missing: r.get::<_, i64>(21)? != 0,
        url: r.get(22)?,
        annotation: r.get(23)?,
        dominant_rgb: r.get(24)?,
        palettes_json: r.get(25)?,
        thumb_rel_path: r.get(26)?,
        thumb_max_dim: r.get(27)?,
        ai_privacy: r.get(28)?,
        extra_json: r.get(29)?,
    })
}

pub(crate) const ASSET_SELECT_COLS: &str = "\
    id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256, \
    name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms, \
    file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url, annotation, \
    dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim, ai_privacy, extra_json";

pub(crate) fn map_folder_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<FolderRow> {
    Ok(FolderRow {
        id: r.get(0)?,
        parent_id: r.get(1)?,
        name: r.get(2)?,
        description: r.get(3)?,
        icon: r.get(4)?,
        icon_color: r.get(5)?,
        source: r.get(6)?,
        fs_rel_dir: r.get(7)?,
        sort_order: r.get(8)?,
        order_by: r.get(9)?,
        sort_increase: r.get::<_, i64>(10)? != 0,
        password_hash: r.get(11)?,
        password_tips: r.get(12)?,
        ai_indexing_allowed: r.get::<_, i64>(13)? != 0,
        mcp_visible: r.get::<_, i64>(14)? != 0,
        cloud_ai_allowed: r.get::<_, i64>(15)? != 0,
        blueprint_json: r.get(16)?,
        created_at_ms: r.get(17)?,
        updated_at_ms: r.get(18)?,
        extra_json: r.get(19)?,
    })
}

pub(crate) const FOLDER_SELECT_COLS: &str = "\
    id, parent_id, name, description, icon, icon_color, source, fs_rel_dir, sort_order, \
    order_by, sort_increase, password_hash, password_tips, ai_indexing_allowed, mcp_visible, \
    cloud_ai_allowed, blueprint_json, created_at_ms, updated_at_ms, extra_json";

pub(crate) const EXIF_SUMMARY_COLS: &str = "\
    asset_id, camera, lens, iso, aperture, focal_length, shutter_sec, \
    taken_at_ms, orientation, color_space, gps_lat, gps_lon";

pub(crate) const EXIF_FULL_COLS: &str = "\
    asset_id, camera, lens, iso, aperture, focal_length, shutter_sec, \
    taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json";

pub(crate) const AI_SUMMARY_COLS: &str = "\
    asset_id, generator, prompt, negative_prompt, model_name, model_hash, \
    sampler, scheduler, seed, steps, cfg_scale, loras_json";

pub(crate) const AI_FULL_COLS: &str = "\
    asset_id, generator, prompt, negative_prompt, model_name, model_hash, \
    sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text";

pub(crate) const ASSET_V3_EXT_COLS: &str = "\
    domain, representation, subtype, card_grammar, traits, \
    compound_kind, compound_count, bundle_policy";

pub(crate) const DOMAIN_META_COLS: &str = "\
    asset_id, font_family, font_subfamily, font_style_cls, font_license, \
    font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs, \
    audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask, \
    aigc_arch, page_count, code_lang, aggregation_key, \
    embedded_preview_json, meta_json, updated_at_ms";

pub(crate) const ASSET_MEMBER_COLS: &str = "\
    id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, \
    frame_index, weight_value, sub_label, ext, size_bytes, width, height, \
    fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256, \
    is_missing, meta_json";

const STREAM_ASSET_COLS: &str = "\
    id, root_id, rel_path, name, ext, width, height, size_bytes, \
    duration_sec, btime_ms, mtime_ms, file_mtime_ns, star, triage, \
    is_deleted, is_missing, url, annotation, dominant_rgb, palettes_json, \
    thumb_rel_path, thumb_max_dim, ai_privacy";

pub(crate) fn map_exif_row(r: &rusqlite::Row<'_>, include_raw: bool) -> rusqlite::Result<AssetExifRow> {
    Ok(AssetExifRow {
        asset_id: r.get(0)?,
        camera: r.get(1)?,
        lens: r.get(2)?,
        iso: r.get(3)?,
        aperture: r.get(4)?,
        focal_length: r.get(5)?,
        shutter_sec: r.get(6)?,
        taken_at_ms: r.get(7)?,
        orientation: r.get(8)?,
        color_space: r.get(9)?,
        gps_lat: r.get(10)?,
        gps_lon: r.get(11)?,
        raw_exif_json: if include_raw { r.get(12)? } else { None },
    })
}

pub(crate) fn map_ai_summary_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<AssetAiMetaSummary> {
    Ok(AssetAiMetaSummary {
        asset_id: r.get(0)?,
        generator: r.get(1)?,
        prompt: r.get(2)?,
        negative_prompt: r.get(3)?,
        model_name: r.get(4)?,
        model_hash: r.get(5)?,
        sampler: r.get(6)?,
        scheduler: r.get(7)?,
        seed: r.get(8)?,
        steps: r.get(9)?,
        cfg_scale: r.get(10)?,
        loras_json: r.get(11)?,
    })
}

pub(crate) fn map_ai_full_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<AssetAiMetaRow> {
    Ok(AssetAiMetaRow {
        asset_id: r.get(0)?,
        generator: r.get(1)?,
        prompt: r.get(2)?,
        negative_prompt: r.get(3)?,
        model_name: r.get(4)?,
        model_hash: r.get(5)?,
        sampler: r.get(6)?,
        scheduler: r.get(7)?,
        seed: r.get(8)?,
        steps: r.get(9)?,
        cfg_scale: r.get(10)?,
        loras_json: r.get(11)?,
        workflow_json: r.get(12)?,
        raw_params_text: r.get(13)?,
    })
}

pub(crate) fn map_v3_ext_at(r: &rusqlite::Row<'_>, off: usize) -> rusqlite::Result<AssetV3ExtRow> {
    Ok(AssetV3ExtRow {
        domain: r.get::<_, i64>(off)?.clamp(0, 255) as u8,
        representation: r.get::<_, i64>(off + 1)?.clamp(0, 3) as u8,
        subtype: r.get::<_, i64>(off + 2)?.clamp(0, 255) as u8,
        card_grammar: r.get::<_, i64>(off + 3)?.clamp(0, 7) as u8,
        traits: r.get::<_, i64>(off + 4)? as u64,
        compound_kind: r.get::<_, i64>(off + 5)?.clamp(0, 15) as u8,
        compound_count: r.get::<_, i64>(off + 6)?.clamp(0, u16::MAX as i64) as u16,
        bundle_policy: r.get::<_, i64>(off + 7)?.clamp(0, 2) as u8,
    })
}

fn map_asset_row_ref<'a>(r: &'a rusqlite::Row<'a>) -> AssetRowRef<'a> {
    AssetRowRef {
        id: r.get_ref_unwrap(0).as_str().unwrap_or(""),
        root_id: r.get_ref_unwrap(1).as_str().unwrap_or("managed"),
        rel_path: r.get_ref_unwrap(2).as_str().unwrap_or(""),
        name: r.get_ref_unwrap(3).as_str().unwrap_or(""),
        ext: r.get_ref_unwrap(4).as_str().unwrap_or(""),
        width: r.get_ref_unwrap(5).as_f64().ok(),
        height: r.get_ref_unwrap(6).as_f64().ok(),
        size_bytes: r.get_ref_unwrap(7).as_i64().unwrap_or(0),
        duration_sec: r.get_ref_unwrap(8).as_f64().ok(),
        btime_ms: r.get_ref_unwrap(9).as_i64().unwrap_or(0),
        mtime_ms: r.get_ref_unwrap(10).as_i64().unwrap_or(0),
        file_mtime_ns: r.get_ref_unwrap(11).as_i64().unwrap_or(0),
        star: r.get_ref_unwrap(12).as_i64().unwrap_or(0),
        triage: r.get_ref_unwrap(13).as_i64().unwrap_or(0),
        is_deleted: r.get_ref_unwrap(14).as_i64().unwrap_or(0) != 0,
        is_missing: r.get_ref_unwrap(15).as_i64().unwrap_or(0) != 0,
        url: r.get_ref_unwrap(16).as_str().unwrap_or(""),
        annotation: r.get_ref_unwrap(17).as_str().unwrap_or(""),
        dominant_rgb: r.get_ref_unwrap(18).as_i64().ok(),
        palettes_json: r.get_ref_unwrap(19).as_str().ok(),
        thumb_rel_path: r.get_ref_unwrap(20).as_str().ok(),
        thumb_max_dim: r.get_ref_unwrap(21).as_i64().unwrap_or(0),
        ai_privacy: r.get_ref_unwrap(22).as_i64().unwrap_or(0),
    }
}

struct TagIdLookup<'a> {
    dense: Vec<Option<&'a str>>,
    overflow: HashMap<i64, &'a str>,
}

impl<'a> TagIdLookup<'a> {
    fn from_tags(tags: &'a [TagRow]) -> Self {
        let max_small_id = tags
            .iter()
            .filter_map(|t| usize::try_from(t.id).ok().filter(|&id| id < 65_536))
            .max()
            .unwrap_or(0);
        let mut dense = vec![None; max_small_id + 1];
        let mut overflow = HashMap::new();
        for t in tags {
            if let Ok(u) = usize::try_from(t.id) {
                if u < dense.len() {
                    dense[u] = Some(t.name.as_str());
                    continue;
                }
            }
            overflow.insert(t.id, t.name.as_str());
        }
        Self { dense, overflow }
    }

    #[inline]
    fn get(&self, tid: i64) -> Option<&'a str> {
        if tid >= 0 && (tid as usize) < self.dense.len() {
            self.dense[tid as usize]
        } else {
            self.overflow.get(&tid).copied()
        }
    }
}

fn stream_grouped_folders_from_rows<F>(
    mut rows: rusqlite::Rows<'_>,
    mut on_group: F,
) -> StoreResult<()>
where
    F: FnMut(&str, &mut Vec<String>),
{
    let mut cur_id = String::new();
    let mut buf: Vec<String> = Vec::with_capacity(4);
    while let Some(r) = rows.next()? {
        let aid = r.get_ref_unwrap(0).as_str().unwrap_or("");
        let fid = r.get_ref_unwrap(1).as_str().unwrap_or("");
        if aid != cur_id {
            if !cur_id.is_empty() && !buf.is_empty() {
                on_group(&cur_id, &mut buf);
                buf.clear();
            }
            cur_id.clear();
            cur_id.push_str(aid);
        }
        buf.push(fid.to_string());
    }
    if !cur_id.is_empty() && !buf.is_empty() {
        on_group(&cur_id, &mut buf);
    }
    Ok(())
}

fn stream_grouped_tags_from_rows<F>(
    mut rows: rusqlite::Rows<'_>,
    lookup: &TagIdLookup<'_>,
    mut on_group: F,
) -> StoreResult<()>
where
    F: FnMut(&str, &[&str]),
{
    let mut cur_id = String::new();
    let mut buf: Vec<&str> = Vec::with_capacity(8);
    while let Some(r) = rows.next()? {
        let aid = r.get_ref_unwrap(0).as_str().unwrap_or("");
        let tid = r.get_ref_unwrap(1).as_i64().unwrap_or(0);
        let Some(tname) = lookup.get(tid) else {
            continue;
        };
        if aid != cur_id {
            if !cur_id.is_empty() && !buf.is_empty() {
                on_group(&cur_id, &buf);
                buf.clear();
            }
            cur_id.clear();
            cur_id.push_str(aid);
        }
        buf.push(tname);
    }
    if !cur_id.is_empty() && !buf.is_empty() {
        on_group(&cur_id, &buf);
    }
    Ok(())
}

fn font_activated(value: &Value) -> bool {
    value.as_bool().or_else(|| {
        value.get("activated").or_else(|| value.get("active")).and_then(Value::as_bool)
    }).unwrap_or(true)
}

fn with_deferred_read_tx<T, F>(conn: &rusqlite::Connection, f: F) -> StoreResult<T>
where
    F: FnOnce() -> StoreResult<T>,
{
    // A failed BEGIN must never roll back the caller's transaction. Once we own
    // this snapshot, the transaction guard rolls it back on any early return.
    let tx = conn.unchecked_transaction()?;
    let value = f()?;
    tx.commit()?;
    Ok(value)
}

fn load_meta_snapshot_in_conn(conn: &rusqlite::Connection) -> StoreResult<StoreMetaSnapshot> {
    let folders = {
        let sql = format!(
            "SELECT {FOLDER_SELECT_COLS} FROM folders ORDER BY sort_order ASC, name ASC, id ASC"
        );
        let mut stmt = conn.prepare_cached(&sql)?;
        let rows = stmt.query_map([], map_folder_row)?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let tags = {
        let mut stmt = conn.prepare_cached(
            "SELECT id, name, name_lower, is_starred, in_history, color, updated_at_ms \
             FROM tags ORDER BY name_lower ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(TagRow {
                id: r.get(0)?,
                name: r.get(1)?,
                name_lower: r.get(2)?,
                is_starred: r.get::<_, i64>(3)? != 0,
                in_history: r.get::<_, i64>(4)? != 0,
                color: r.get(5)?,
                updated_at_ms: r.get(6)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let mut tg_members: HashMap<String, Vec<String>> = HashMap::new();
    {
        let mut stmt = conn.prepare_cached(
            "SELECT group_id, tag_name_lower FROM tag_group_members ORDER BY group_id, sort_order ASC, tag_name_lower ASC",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            tg_members.entry(r.get(0)?).or_default().push(r.get(1)?);
        }
    }
    let tag_groups = {
        let mut stmt = conn.prepare_cached(
            "SELECT id, name, color, description, sort_order FROM tag_groups ORDER BY sort_order ASC, name ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            let id: String = r.get(0)?;
            Ok(TagGroupRow {
                members_lower: tg_members.remove(&id).unwrap_or_default(),
                id,
                name: r.get(1)?,
                color: r.get(2)?,
                description: r.get(3)?,
                sort_order: r.get(4)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let smart_folders = {
        let mut stmt = conn.prepare_cached(
            "SELECT id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms \
             FROM smart_folders ORDER BY sort_order ASC, name ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(SmartFolderRow {
                id: r.get(0)?,
                parent_id: r.get(1)?,
                name: r.get(2)?,
                icon: r.get(3)?,
                icon_color: r.get(4)?,
                description: r.get(5)?,
                conditions_json: r.get(6)?,
                sort_order: r.get(7)?,
                updated_at_ms: r.get(8)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let saved_filters = {
        let mut stmt = conn.prepare_cached(
            "SELECT id, name, rule_json, sort_order, updated_at_ms \
             FROM saved_filters ORDER BY sort_order ASC, name ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(SavedFilterRow {
                id: r.get(0)?,
                name: r.get(1)?,
                rule_json: r.get(2)?,
                sort_order: r.get(3)?,
                updated_at_ms: r.get(4)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let history = crate::undo::query_history_state(conn)?;
    Ok(StoreMetaSnapshot {
        folders,
        tags,
        tag_groups,
        smart_folders,
        saved_filters,
        history,
    })
}

impl Store {
    /// Load the full hot in-memory projection in one consistent read transaction (zero N+1).
    pub fn load_projection(&self) -> StoreResult<StoreProjection> {
        let conn = &self.conn;
        conn.execute_batch("BEGIN DEFERRED;")?;
        let res = (|| -> StoreResult<StoreProjection> {
            let meta = load_meta_map(conn)?;

            // 1. in_place_roots
            let in_place_roots = {
                let mut stmt = conn.prepare(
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
                rows.collect::<Result<Vec<_>, _>>()?
            };

            // 2. assets (natural rowid scan avoids costly temp B-tree sort on 20k+ wide rows)
            let assets = {
                let sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets");
                let mut stmt = conn.prepare(&sql)?;
                let rows = stmt.query_map([], map_asset_row)?;
                rows.collect::<Result<Vec<_>, _>>()?
            };

            // 3. asset_folders (PK is (asset_id, folder_id), index scan with zero temp sort)
            let mut asset_folders: HashMap<String, Vec<String>> =
                HashMap::with_capacity(assets.len());
            {
                let mut stmt = conn.prepare(
                    "SELECT asset_id, folder_id FROM asset_folders",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let fid: String = r.get(1)?;
                    asset_folders.entry(aid).or_default().push(fid);
                }
            }

            // 4. Library-level metadata snapshot (folders, tags, tag_groups, smart_folders, saved_filters, history)
            let meta_snap = load_meta_snapshot_in_conn(conn)?;
            let tag_id_to_name: HashMap<i64, &str> = meta_snap
                .tags
                .iter()
                .map(|t| (t.id, t.name.as_str()))
                .collect();

            // 5. asset_tags (splits regular vs shadow tags, natural PK scan with zero temp sort)
            let mut asset_tags: HashMap<String, Vec<String>> =
                HashMap::with_capacity(assets.len());
            let mut asset_shadow_tags: HashMap<String, Vec<String>> = HashMap::new();
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT asset_id, tag_id, is_shadow FROM asset_tags",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let tid: i64 = r.get(1)?;
                    let is_shadow = r.get::<_, i64>(2)? != 0;
                    if let Some(&tname) = tag_id_to_name.get(&tid) {
                        if is_shadow {
                            asset_shadow_tags.entry(aid).or_default().push(tname.to_string());
                        } else {
                            asset_tags.entry(aid).or_default().push(tname.to_string());
                        }
                    }
                }
            }

            // 6. asset_exif (hot summary: omits raw_exif_json)
            let mut asset_exif: HashMap<String, AssetExifRow> = HashMap::new();
            {
                let sql = format!("SELECT {EXIF_SUMMARY_COLS} FROM asset_exif");
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let row = map_exif_row(r, false)?;
                    asset_exif.insert(row.asset_id.clone(), row);
                }
            }

            // 7. asset_ai_meta (hot summary: omits workflow_json & raw_params_text)
            let mut asset_ai_meta: HashMap<String, AssetAiMetaSummary> = HashMap::new();
            {
                let sql = format!("SELECT {AI_SUMMARY_COLS} FROM asset_ai_meta");
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let row = map_ai_summary_row(r)?;
                    asset_ai_meta.insert(row.asset_id.clone(), row);
                }
            }

            // 8. asset_ocr
            let mut asset_ocr: HashMap<String, AssetOcrRow> = HashMap::new();
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT asset_id, text, empty_stamp, lang, updated_at_ms FROM asset_ocr",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let row = AssetOcrRow {
                        asset_id: r.get(0)?,
                        text: r.get(1)?,
                        empty_stamp: r.get(2)?,
                        lang: r.get(3)?,
                        updated_at_ms: r.get(4)?,
                    };
                    asset_ocr.insert(row.asset_id.clone(), row);
                }
            }

            let StoreMetaSnapshot {
                folders,
                tags,
                tag_groups,
                smart_folders,
                saved_filters,
                history,
            } = meta_snap;

            // 13. stacks + stack_members
            let mut stack_members: HashMap<String, Vec<String>> = HashMap::new();
            {
                let mut stmt = conn.prepare(
                    "SELECT stack_id, asset_id FROM stack_members ORDER BY stack_id, position ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let sid: String = r.get(0)?;
                    let aid: String = r.get(1)?;
                    stack_members.entry(sid).or_default().push(aid);
                }
            }
            let stacks = {
                let mut stmt = conn.prepare(
                    "SELECT id, name, lead_asset_id, created_at_ms FROM stacks ORDER BY created_at_ms DESC, id ASC",
                )?;
                let rows = stmt.query_map([], |r| {
                    let id: String = r.get(0)?;
                    Ok(StackRow {
                        member_ids: stack_members.remove(&id).unwrap_or_default(),
                        id,
                        name: r.get(1)?,
                        lead_asset_id: r.get(2)?,
                        created_at_ms: r.get(3)?,
                    })
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };

            // 14. tag_synonyms & tag_parents
            let mut tag_synonyms: HashMap<String, String> = HashMap::new();
            {
                let mut stmt = conn.prepare("SELECT alias_lower, canonical FROM tag_synonyms")?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    tag_synonyms.insert(r.get(0)?, r.get(1)?);
                }
            }
            let mut tag_parents: HashMap<String, Vec<String>> = HashMap::new();
            {
                let mut stmt = conn.prepare(
                    "SELECT child_lower, parent_canonical FROM tag_parents ORDER BY child_lower, parent_canonical",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let c: String = r.get(0)?;
                    let p: String = r.get(1)?;
                    tag_parents.entry(c).or_default().push(p);
                }
            }

            // 15. exclusive_folder_groups
            let exclusive_folder_groups = {
                let mut stmt = conn.prepare(
                    "SELECT id, name, folder_ids_json FROM exclusive_folder_groups ORDER BY name ASC, id ASC",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok(ExclusiveFolderGroupRow {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        folder_ids_json: r.get(2)?,
                    })
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };

            // 16. auto_triage_rules
            let auto_triage_rules = {
                let mut stmt = conn.prepare(
                    "SELECT id, name, enabled, rule_json, sort_order FROM auto_triage_rules ORDER BY sort_order ASC, id ASC",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok(AutoTriageRuleRow {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        enabled: r.get::<_, i64>(2)? != 0,
                        rule_json: r.get(3)?,
                        sort_order: r.get(4)?,
                    })
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };

            // 17. moodboards + moodboard_nodes
            let mut mb_nodes: HashMap<String, Vec<MoodboardNodeRow>> = HashMap::new();
            {
                let mut stmt = conn.prepare(
                    "SELECT id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind, meta_json \
                     FROM moodboard_nodes ORDER BY board_id, z_index ASC, id ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let bid: String = r.get(1)?;
                    mb_nodes.entry(bid.clone()).or_default().push(MoodboardNodeRow {
                        id: r.get(0)?,
                        board_id: bid,
                        asset_id: r.get(2)?,
                        x: r.get(3)?,
                        y: r.get(4)?,
                        w: r.get(5)?,
                        h: r.get(6)?,
                        z_index: r.get(7)?,
                        note: r.get(8)?,
                        rotation: r.get::<_, f64>(9).unwrap_or(0.0),
                        locked: r.get::<_, i64>(10).unwrap_or(0) != 0,
                        kind: r.get::<_, String>(11).unwrap_or_else(|_| "asset".to_string()),
                        meta_json: r.get(12).ok().flatten(),
                    });
                }
            }
            let moodboards = {
                let mut stmt = conn.prepare(
                    "SELECT id, name, canvas_state_json, updated_at_ms FROM moodboards ORDER BY updated_at_ms DESC, id ASC",
                )?;
                let rows = stmt.query_map([], |r| {
                    let id: String = r.get(0)?;
                    Ok(MoodboardRow {
                        nodes: mb_nodes.remove(&id).unwrap_or_default(),
                        id,
                        name: r.get(1)?,
                        canvas_state_json: r.get(2)?,
                        updated_at_ms: r.get(3)?,
                    })
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };

            // 18. people + asset_people
            let people = {
                let mut stmt = conn.prepare(
                    "SELECT id, name, seq, favorite, hidden FROM people ORDER BY seq ASC, id ASC",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok(PersonRow {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        seq: r.get(2)?,
                        favorite: r.get::<_, i64>(3)? != 0,
                        hidden: r.get::<_, i64>(4)? != 0,
                    })
                })?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            let mut asset_people: HashMap<String, Vec<String>> = HashMap::new();
            {
                let mut stmt = conn.prepare(
                    "SELECT asset_id, person_id FROM asset_people ORDER BY asset_id, person_id",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let pid: String = r.get(1)?;
                    asset_people.entry(aid).or_default().push(pid);
                }
            }

            // 19. sparse Schema v2 extended per-asset columns (only non-default rows loaded -> ~0 RAM when unused)
            let mut asset_v2_ext: HashMap<String, AssetV2ExtRow> = HashMap::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT id, rotation_deg, focal_x, focal_y, media_flags, frame_count, \
                        raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns \
                 FROM assets \
                 WHERE rotation_deg != 0 OR focal_x IS NOT NULL OR focal_y IS NOT NULL \
                    OR media_flags != 0 OR frame_count > 1 OR raw_preview_offset IS NOT NULL \
                    OR color_profile IS NOT NULL OR xmp_mtime_ns != 0",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        if let Ok(aid) = r.get::<_, String>(0) {
                            asset_v2_ext.insert(
                                aid,
                                AssetV2ExtRow {
                                    rotation_deg: r.get::<_, i64>(1).unwrap_or(0),
                                    focal_x: r.get(2).ok().flatten(),
                                    focal_y: r.get(3).ok().flatten(),
                                    media_flags: r.get::<_, i64>(4).unwrap_or(0).max(0) as u32,
                                    frame_count: r.get::<_, i64>(5).unwrap_or(1).max(1) as u32,
                                    raw_preview_offset: r.get(6).ok().flatten(),
                                    raw_preview_len: r.get(7).ok().flatten(),
                                    color_profile: r.get(8).ok().flatten(),
                                    xmp_mtime_ns: r.get::<_, i64>(9).unwrap_or(0),
                                },
                            );
                        }
                    }
                }
            }

            Ok(StoreProjection {
                meta,
                in_place_roots,
                assets,
                asset_folders,
                asset_tags,
                asset_shadow_tags,
                asset_exif,
                asset_ai_meta,
                asset_ocr,
                folders,
                tags,
                tag_groups,
                smart_folders,
                saved_filters,
                stacks,
                tag_synonyms,
                tag_parents,
                exclusive_folder_groups,
                auto_triage_rules,
                moodboards,
                people,
                asset_people,
                asset_v2_ext,
                history,
            })
        })();

        if res.is_ok() {
            let _ = conn.execute_batch("COMMIT;");
        } else {
            let _ = conn.execute_batch("ROLLBACK;");
        }
        res
    }

    /// Cold point-lookup for full ComfyUI `workflow_json` / `raw_params_text` of a single asset.
    pub fn load_asset_ai_meta_full(&self, asset_id: &str) -> StoreResult<Option<AssetAiMetaRow>> {
        let sql = format!("SELECT {AI_FULL_COLS} FROM asset_ai_meta WHERE asset_id = ?1");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        Ok(stmt.query_row(params![asset_id], map_ai_full_row).optional()?)
    }

    /// Cold point-lookup for full `asset_exif` (including `raw_exif_json`).
    pub fn load_asset_exif_full(&self, asset_id: &str) -> StoreResult<Option<AssetExifRow>> {
        let sql = format!("SELECT {EXIF_FULL_COLS} FROM asset_exif WHERE asset_id = ?1");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        Ok(stmt.query_row(params![asset_id], |r| map_exif_row(r, true)).optional()?)
    }

    /// Fetch specific asset rows by ID (for O(K) incremental projection sync after writes/undo/redo).
    pub fn load_assets_by_ids(&self, ids: &[String]) -> StoreResult<Vec<AssetRow>> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut out = Vec::with_capacity(ids.len());
        let sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets WHERE id = ?1");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        for id in ids {
            if let Some(row) = stmt.query_row(params![id], map_asset_row).optional()? {
                out.push(row);
            }
        }
        Ok(out)
    }


    /// Fetch lightweight library-level metadata (folders, tags, tag_groups, smart_folders,
    /// saved_filters, history) without scanning the `assets` table.
    pub fn load_meta_snapshot(&self) -> StoreResult<StoreMetaSnapshot> {
        with_deferred_read_tx(&self.conn, || load_meta_snapshot_in_conn(&self.conn))
    }

    /// Compute effective privacy flags for every folder with fail-closed downward inheritance:
    /// if any ancestor sets `ai_indexing_allowed = false` or `mcp_visible = false` or `cloud_ai_allowed = false`,
    /// descendants inherit the strictest restriction.
    pub fn compute_effective_folder_privacy(&self) -> StoreResult<HashMap<String, FolderPrivacyFlags>> {
        let sql = format!("SELECT {FOLDER_SELECT_COLS} FROM folders");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let folders: Vec<FolderRow> = stmt
            .query_map([], map_folder_row)?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(propagate_folder_privacy(&folders))
    }

    /// Return the total number of asset rows in `assets` (`O(1)` via SQLite count).
    pub fn asset_count(&self) -> StoreResult<usize> {
        let n: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
        Ok(n.max(0) as usize)
    }

    /// Load `library_meta` key-value map.
    pub fn load_library_meta_map(&self) -> StoreResult<HashMap<String, String>> {
        crate::load_meta_map(&self.conn)
    }

    /// Single-query substring fallback over `asset_text_content` (and long `asset_payloads`) for `<3`-char CJK queries.
    pub fn search_text_content_substring(&self, term_lower: &str) -> StoreResult<Vec<String>> {
        let mut out = Vec::new();
        if term_lower.is_empty() {
            return Ok(out);
        }
        let mut seen = HashSet::new();
        if let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT DISTINCT asset_id FROM asset_text_content WHERE instr(lower(text), ?1) > 0",
        ) {
            if let Ok(mut rows) = stmt.query(params![term_lower]) {
                while let Ok(Some(r)) = rows.next() {
                    if let Ok(aid) = r.get::<_, String>(0) {
                        if seen.insert(aid.clone()) {
                            out.push(aid);
                        }
                    }
                }
            }
        }
        if let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT DISTINCT asset_id FROM asset_payloads WHERE instr(lower(body_text), ?1) > 0",
        ) {
            if let Ok(mut rows) = stmt.query(params![term_lower]) {
                while let Ok(Some(r)) = rows.next() {
                    if let Ok(aid) = r.get::<_, String>(0) {
                        if seen.insert(aid.clone()) {
                            out.push(aid);
                        }
                    }
                }
            }
        }
        Ok(out)
    }

    /// Load bidirectional cross-asset links touching `asset_id` (both outgoing and incoming).
    pub fn load_asset_links(&self, asset_id: &str) -> StoreResult<Vec<AssetLinkRow>> {
        let mut out = Vec::new();
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms \
             FROM asset_links WHERE src_asset_id = ?1 OR dst_asset_id = ?1 \
             ORDER BY created_at_ms DESC",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query(params![asset_id])?;
        while let Some(r) = rows.next()? {
            out.push(AssetLinkRow {
                src_asset_id: r.get(0)?,
                dst_asset_id: r.get(1)?,
                link_kind: r.get(2)?,
                meta_json: r.get(3)?,
                created_at_ms: r.get(4)?,
            });
        }
        Ok(out)
    }

    /// On-demand single-asset read of `video_keyframes` (`get("video_keyframes:<assetId>")`).
    pub fn load_video_keyframes_for_asset(&self, asset_id: &str) -> StoreResult<Vec<Value>> {
        let mut out = Vec::new();
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT frame_idx, ts_sec, thumb_rel_path, extra_json \
             FROM video_keyframes WHERE asset_id = ?1 ORDER BY frame_idx ASC",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query(params![asset_id])?;
        while let Some(r) = rows.next()? {
            let mut obj = Map::new();
            obj.insert("frameIdx".into(), json!(r.get::<_, i64>(0)?));
            obj.insert("tsSec".into(), json!(r.get::<_, f64>(1)?));
            if let Some(thumb) = r.get::<_, Option<String>>(2)? {
                if !thumb.is_empty() {
                    obj.insert("thumbRelPath".into(), json!(thumb));
                }
            }
            if let Some(extra_raw) = r.get::<_, Option<String>>(3)? {
                if let Ok(extra_val) = serde_json::from_str::<Value>(&extra_raw) {
                    if !extra_val.is_null() {
                        obj.insert("extra".into(), extra_val);
                    }
                }
            }
            out.push(Value::Object(obj));
        }
        Ok(out)
    }

    /// On-demand single-asset C2PA provenance read (`get("c2pa:<assetId>")`).
    /// Reads `asset_domain_meta.meta_json["c2pa"]` with fallback to `assets.traits & HAS_C2PA`.
    pub fn load_c2pa_for_asset(&self, asset_id: &str) -> StoreResult<Value> {
        let dm = self.load_asset_domain_meta(asset_id)?;
        let c2pa_obj = dm
            .as_ref()
            .and_then(|d| d.meta_json.as_deref())
            .filter(|s| s.contains("\"c2pa\""))
            .and_then(|s| serde_json::from_str::<Value>(s).ok())
            .and_then(|v| v.get("c2pa").and_then(Value::as_object).cloned());

        let mut out = Map::new();
        out.insert("assetId".into(), json!(asset_id));

        if let Some(c) = c2pa_obj {
            let has_c2pa = c
                .get("hasC2pa")
                .or_else(|| c.get("has_c2pa"))
                .and_then(Value::as_bool)
                .unwrap_or(true);
            out.insert("hasC2pa".into(), json!(has_c2pa));
            if let Some(issuer) = c
                .get("issuer")
                .or_else(|| c.get("iss"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                out.insert("issuer".into(), json!(issuer));
            }
            if has_c2pa {
                let dst = normalize_c2pa_source_type(
                    c.get("digitalSourceType")
                        .or_else(|| c.get("digital_source_type"))
                        .or_else(|| c.get("src"))
                        .and_then(Value::as_str),
                );
                out.insert("digitalSourceType".into(), json!(dst));
            } else if let Some(raw_dst) = c
                .get("digitalSourceType")
                .or_else(|| c.get("digital_source_type"))
                .and_then(Value::as_str)
            {
                out.insert(
                    "digitalSourceType".into(),
                    json!(normalize_c2pa_source_type(Some(raw_dst))),
                );
            }
            if let Some(cg) = c
                .get("claimGenerator")
                .or_else(|| c.get("claim_generator"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                out.insert("claimGenerator".into(), json!(cg));
            }
            let actions: Vec<String> = c
                .get("actions")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();
            out.insert("actions".into(), json!(actions));
            if let Some(sa) = c
                .get("signedAt")
                .or_else(|| c.get("signed_at"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                out.insert("signedAt".into(), json!(sa));
            }
            let raw_verified = c
                .get("verifiedChain")
                .or_else(|| c.get("verified_chain"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let raw_trust = c
                .get("trustStatus")
                .or_else(|| c.get("trust_status"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let eff_trust = match raw_trust {
                Some(ts) => ts,
                None if !has_c2pa => "none",
                None if raw_verified => "verified",
                None => "unverified",
            };
            let verified = raw_verified && eff_trust == "verified";
            out.insert("verifiedChain".into(), json!(verified));
            out.insert("trustStatus".into(), json!(eff_trust));
            if let Some(hb) = c
                .get("hardBinding")
                .or_else(|| c.get("hard_binding"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                out.insert("hardBinding".into(), json!(hb));
            }
            if let Some(ing) = c.get("ingredients").filter(|v| v.is_array()) {
                out.insert("ingredients".into(), ing.clone());
            }
            if let Some(cs) = c
                .get("coseSummary")
                .or_else(|| c.get("cose_summary"))
                .filter(|v| !v.is_null())
            {
                out.insert("coseSummary".into(), cs.clone());
            }
            return Ok(Value::Object(out));
        }

        let trait_has_c2pa = self
            .load_asset_v3_ext(asset_id)?
            .is_some_and(|v3| (v3.traits & trove_types::trait_bits::HAS_C2PA) != 0);
        out.insert("hasC2pa".into(), json!(trait_has_c2pa));
        if trait_has_c2pa {
            out.insert("digitalSourceType".into(), json!("unknown"));
        }
        out.insert("actions".into(), json!([]));
        out.insert("verifiedChain".into(), json!(false));
        out.insert(
            "trustStatus".into(),
            json!(if trait_has_c2pa { "unverified" } else { "none" }),
        );
        Ok(Value::Object(out))
    }

    /// Load all sparse `asset_quality` rows for in-memory `Library` projection (0 bytes when empty).
    pub fn load_all_asset_quality(&self) -> StoreResult<HashMap<String, AssetQualityRow>> {
        let mut out = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT asset_id, aesthetic_score, sharp_score, blur_score, eyes_closed, is_utility \
             FROM asset_quality",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            out.insert(
                r.get::<_, String>(0)?,
                AssetQualityRow {
                    aesthetic_score: r.get::<_, Option<f64>>(1)?.map(|v| v as f32),
                    sharp_score: r.get::<_, Option<f64>>(2)?.map(|v| v as f32),
                    blur_score: r.get::<_, Option<f64>>(3)?.map(|v| v as f32),
                    eyes_closed: r.get::<_, i64>(4)? != 0,
                    is_utility: r.get::<_, i64>(5)? != 0,
                },
            );
        }
        Ok(out)
    }

    /// Load sparse `asset_quality` rows for a batch of asset IDs (chunked <= 500 per query).
    pub fn load_asset_quality_by_ids(
        &self,
        ids: &[String],
    ) -> StoreResult<HashMap<String, AssetQualityRow>> {
        let mut out = HashMap::new();
        if ids.is_empty() {
            return Ok(out);
        }
        for chunk in ids.chunks(500) {
            let ph = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let sql = format!(
                "SELECT asset_id, aesthetic_score, sharp_score, blur_score, eyes_closed, is_utility \
                 FROM asset_quality WHERE asset_id IN ({ph})"
            );
            let mut stmt = self.conn.prepare_cached(&sql)?;
            let pvec: Vec<&dyn rusqlite::ToSql> =
                chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
            let mut rows = stmt.query(pvec.as_slice())?;
            while let Some(r) = rows.next()? {
                out.insert(
                    r.get::<_, String>(0)?,
                    AssetQualityRow {
                        aesthetic_score: r.get::<_, Option<f64>>(1)?.map(|v| v as f32),
                        sharp_score: r.get::<_, Option<f64>>(2)?.map(|v| v as f32),
                        blur_score: r.get::<_, Option<f64>>(3)?.map(|v| v as f32),
                        eyes_closed: r.get::<_, i64>(4)? != 0,
                        is_utility: r.get::<_, i64>(5)? != 0,
                    },
                );
            }
        }
        Ok(out)
    }

    /// Load all sparse `asset_ai_enrichment` rows for in-memory `Library` projection.
    pub fn load_all_asset_ai_enrichment(
        &self,
    ) -> StoreResult<HashMap<String, AssetAiEnrichmentRow>> {
        let mut out = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT asset_id, caption, style, lighting, mood, shadow_tags_json, model_id \
             FROM asset_ai_enrichment",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let shadow_tags: Vec<String> = r
                .get::<_, Option<String>>(5)?
                .and_then(|s| serde_json::from_str::<Vec<String>>(&s).ok())
                .unwrap_or_default();
            out.insert(
                r.get::<_, String>(0)?,
                AssetAiEnrichmentRow {
                    caption: r.get::<_, String>(1)?,
                    style: r.get::<_, String>(2)?,
                    lighting: r.get::<_, String>(3)?,
                    mood: r.get::<_, String>(4)?,
                    shadow_tags,
                    model_id: r.get(6)?,
                },
            );
        }
        Ok(out)
    }

    /// Load sparse `asset_ai_enrichment` rows for a batch of asset IDs.
    pub fn load_asset_ai_enrichment_by_ids(
        &self,
        ids: &[String],
    ) -> StoreResult<HashMap<String, AssetAiEnrichmentRow>> {
        let mut out = HashMap::new();
        if ids.is_empty() {
            return Ok(out);
        }
        for chunk in ids.chunks(500) {
            let ph = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let sql = format!(
                "SELECT asset_id, caption, style, lighting, mood, shadow_tags_json, model_id \
                 FROM asset_ai_enrichment WHERE asset_id IN ({ph})"
            );
            let mut stmt = self.conn.prepare_cached(&sql)?;
            let pvec: Vec<&dyn rusqlite::ToSql> =
                chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
            let mut rows = stmt.query(pvec.as_slice())?;
            while let Some(r) = rows.next()? {
                let shadow_tags: Vec<String> = r
                    .get::<_, Option<String>>(5)?
                    .map(|s| serde_json::from_str::<Vec<String>>(&s)).transpose()?
                    .unwrap_or_default();
                out.insert(
                    r.get::<_, String>(0)?,
                    AssetAiEnrichmentRow {
                        caption: r.get::<_, String>(1)?,
                        style: r.get::<_, String>(2)?,
                        lighting: r.get::<_, String>(3)?,
                        mood: r.get::<_, String>(4)?,
                        shadow_tags,
                        model_id: r.get(6)?,
                    },
                );
            }
        }
        Ok(out)
    }

    /// Load all sparse shadow tags (`asset_tags` where `is_shadow = 1`) grouped by `asset_id`.
    pub fn load_all_shadow_tags(&self) -> StoreResult<HashMap<String, Vec<String>>> {
        let mut out: HashMap<String, Vec<String>> = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT at.asset_id, t.name \
             FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
             WHERE at.is_shadow = 1",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            out.entry(r.get::<_, String>(0)?)
                .or_default()
                .push(r.get::<_, String>(1)?);
        }
        Ok(out)
    }

    /// Load sparse shadow tags (`asset_tags` where `is_shadow = 1`) for a batch of asset IDs.
    pub fn load_shadow_tags_by_ids(
        &self,
        ids: &[String],
    ) -> StoreResult<HashMap<String, Vec<String>>> {
        let mut out: HashMap<String, Vec<String>> = HashMap::new();
        if ids.is_empty() {
            return Ok(out);
        }
        for chunk in ids.chunks(500) {
            let ph = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let sql = format!(
                "SELECT at.asset_id, t.name \
                 FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                 WHERE at.is_shadow = 1 AND at.asset_id IN ({ph})"
            );
            let mut stmt = self.conn.prepare_cached(&sql)?;
            let pvec: Vec<&dyn rusqlite::ToSql> =
                chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
            let mut rows = stmt.query(pvec.as_slice())?;
            while let Some(r) = rows.next()? {
                out.entry(r.get::<_, String>(0)?)
                    .or_default()
                    .push(r.get::<_, String>(1)?);
            }
        }
        Ok(out)
    }

    /// Load sparse revision counts (`asset_members.role='revision'`) and link counts/kinds
    /// (`asset_links` bidirectional) across the library (0 heap entries when empty).
    pub fn load_all_rev_link_summaries(&self) -> StoreResult<HashMap<String, RevLinkSummary>> {
        let mut out: HashMap<String, RevLinkSummary> = HashMap::new();
        if let Ok(mut stmt) = self.conn.prepare(
            "SELECT parent_asset_id, COUNT(*) \
             FROM asset_members WHERE role = 'revision' \
             GROUP BY parent_asset_id",
        ) {
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let cnt = r.get::<_, i64>(1)?.clamp(0, u16::MAX as i64) as u16;
                if cnt > 0 {
                    out.entry(aid).or_default().rev_count = cnt;
                }
            }
        }
        if let Ok(mut stmt) = self
            .conn
            .prepare("SELECT src_asset_id, dst_asset_id, link_kind FROM asset_links")
        {
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let src: String = r.get(0)?;
                let dst: String = r.get(1)?;
                let kind: String = r.get(2)?;
                let bit = link_kind_to_bit(&kind);
                {
                    let e = out.entry(src.clone()).or_default();
                    e.link_count = e.link_count.saturating_add(1);
                    e.link_kinds_mask |= bit;
                }
                if dst != src {
                    let e = out.entry(dst).or_default();
                    e.link_count = e.link_count.saturating_add(1);
                    e.link_kinds_mask |= bit;
                }
            }
        }
        Ok(out)
    }

    /// Load sparse revision & link summaries for a batch of asset IDs.
    pub fn load_rev_link_summaries_by_ids(
        &self,
        ids: &[String],
    ) -> StoreResult<HashMap<String, RevLinkSummary>> {
        let mut out: HashMap<String, RevLinkSummary> = HashMap::new();
        if ids.is_empty() {
            return Ok(out);
        }
        let mut uniq: Vec<&str> = Vec::with_capacity(ids.len());
        let mut id_set: HashSet<&str> = HashSet::with_capacity(ids.len());
        for s in ids {
            if !s.is_empty() && id_set.insert(s.as_str()) {
                uniq.push(s.as_str());
            }
        }
        if uniq.is_empty() {
            return Ok(out);
        }
        let mut seen_links: HashSet<(String, String, String)> = HashSet::new();
        for chunk in uniq.chunks(500) {
            let ph = (1..=chunk.len()).map(|n| format!("?{n}"))
                .collect::<Vec<_>>()
                .join(",");
            let pvec: Vec<&dyn rusqlite::ToSql> =
                chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
            let rev_sql = format!(
                "SELECT parent_asset_id, COUNT(*) \
                 FROM asset_members WHERE role = 'revision' AND parent_asset_id IN ({ph}) \
                 GROUP BY parent_asset_id"
            );
            {
                let mut stmt = self.conn.prepare_cached(&rev_sql)?;
                let mut rows = stmt.query(pvec.as_slice())?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let cnt = r.get::<_, i64>(1)?.clamp(0, u16::MAX as i64) as u16;
                    if cnt > 0 {
                        out.entry(aid).or_default().rev_count = cnt;
                    }
                }
            }
            let link_sql = format!(
                "SELECT DISTINCT src_asset_id, dst_asset_id, link_kind \
                 FROM asset_links \
                 WHERE src_asset_id IN ({ph}) OR dst_asset_id IN ({ph})"
            );
            {
                let mut stmt = self.conn.prepare_cached(&link_sql)?;
                let mut rows = stmt.query(pvec.as_slice())?;
                while let Some(r) = rows.next()? {
                    let src: String = r.get(0)?;
                    let dst: String = r.get(1)?;
                    let kind: String = r.get(2)?;
                    if !seen_links.insert((src.clone(), dst.clone(), kind.clone())) {
                        continue;
                    }
                    let bit = link_kind_to_bit(&kind);
                    if id_set.contains(src.as_str()) {
                        let e = out.entry(src.clone()).or_default();
                        e.link_count = e.link_count.saturating_add(1);
                        e.link_kinds_mask |= bit;
                    }
                    if dst != src && id_set.contains(dst.as_str()) {
                        let e = out.entry(dst).or_default();
                        e.link_count = e.link_count.saturating_add(1);
                        e.link_kinds_mask |= bit;
                    }
                }
            }
        }
        Ok(out)
    }

    /// Read persisted audio waveform peaks (existing Schema v2 `audio_waveforms` table, read-only).
    pub fn load_audio_waveform_peaks(&self, asset_id: &str) -> StoreResult<Option<Vec<u8>>> {
        let Ok(mut stmt) = self
            .conn
            .prepare_cached("SELECT peaks FROM audio_waveforms WHERE asset_id = ?1")
        else {
            return Ok(None);
        };
        Ok(stmt
            .query_row(params![asset_id], |r| r.get::<_, Vec<u8>>(0))
            .optional()?)
    }

    /// Batched viewport read for `trove_items_card_meta_slab` (zero N+1 queries, read-only).
    /// `fields_mask`: bit0=members, bit1=text/payload, bit2=swatch/curve, bit3=audio+peaks, bit4=font, bit5=archive/doc.
    pub fn batch_load_card_meta_inputs(
        &self,
        asset_ids: &[&str],
        fields_mask: u32,
    ) -> StoreResult<HashMap<String, CardMetaBatchRow>> {
        let mut out: HashMap<String, CardMetaBatchRow> = HashMap::new();
        if asset_ids.is_empty() || fields_mask == 0 {
            return Ok(out);
        }

        for chunk in asset_ids.chunks(500) {
            let ph: String = (1..=chunk.len())
                .map(|i| format!("?{i}"))
                .collect::<Vec<_>>()
                .join(",");
            let sql_params: Vec<&dyn rusqlite::ToSql> =
                chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();

            // bit 0 (compound mc/ck/roles) or bit 4 (font family fstyles count): asset_members
            if (fields_mask & ((1 << 0) | (1 << 4))) != 0 {
                let want_roles = (fields_mask & (1 << 0)) != 0;
                let sql = format!(
                    "SELECT parent_asset_id, role FROM asset_members WHERE parent_asset_id IN ({ph}) ORDER BY sort_order ASC, id ASC"
                );
                if let Ok(mut stmt) = self.conn.prepare(&sql) {
                    if let Ok(mut rows) = stmt.query(sql_params.as_slice()) {
                        while let Ok(Some(r)) = rows.next() {
                            if let (Ok(pid), Ok(role)) =
                                (r.get::<_, String>(0), r.get::<_, String>(1))
                            {
                                let entry = out.entry(pid).or_default();
                                entry.member_count = entry.member_count.saturating_add(1);
                                if want_roles
                                    && !role.is_empty()
                                    && entry.member_roles.len() < 8
                                    && !entry.member_roles.contains(&role)
                                {
                                    entry.member_roles.push(role);
                                }
                            }
                        }
                    }
                }
            }

            // bit 1 (text/prompt/code) or bit 2 (swatch/curve) or bit 5 (archive_manifest): asset_payloads
            if (fields_mask & ((1 << 1) | (1 << 2) | (1 << 5))) != 0 {
                let sql = format!(
                    "SELECT asset_id, payload_kind, preview_text, body_json FROM asset_payloads WHERE asset_id IN ({ph})"
                );
                if let Ok(mut stmt) = self.conn.prepare(&sql) {
                    if let Ok(mut rows) = stmt.query(sql_params.as_slice()) {
                        while let Ok(Some(r)) = rows.next() {
                            if let Ok(aid) = r.get::<_, String>(0) {
                                let entry = out.entry(aid).or_default();
                                entry.payload_kind = r.get(1).ok();
                                entry.preview_text = r.get(2).ok();
                                entry.body_json = r.get(3).ok().flatten();
                            }
                        }
                    }
                }
            }

            // bit 1/3/4/5: asset_domain_meta (includes font fam/subfamily/style/lic/cjk/axes)
            if (fields_mask & ((1 << 1) | (1 << 3) | (1 << 4) | (1 << 5))) != 0 {
                let sql = format!(
                    "SELECT asset_id, font_family, font_subfamily, font_style_cls, font_license, \
                            font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs, \
                            audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask, \
                            aigc_arch, page_count, code_lang, aggregation_key, \
                            embedded_preview_json, meta_json, updated_at_ms \
                     FROM asset_domain_meta WHERE asset_id IN ({ph})"
                );
                if let Ok(mut stmt) = self.conn.prepare(&sql) {
                    if let Ok(mut rows) = stmt.query(sql_params.as_slice()) {
                        while let Ok(Some(r)) = rows.next() {
                            if let Ok(dm) = map_domain_meta_row(r) {
                                let entry = out.entry(dm.asset_id.clone()).or_default();
                                entry.domain_meta = Some(dm);
                            }
                        }
                    }
                }
            }

            // bit 3: read-only optional 64-bar peaks from existing Schema v2 `audio_waveforms`
            if (fields_mask & (1 << 3)) != 0 {
                let sql = format!(
                    "SELECT asset_id, peaks FROM audio_waveforms WHERE asset_id IN ({ph})"
                );
                if let Ok(mut stmt) = self.conn.prepare(&sql) {
                    if let Ok(mut rows) = stmt.query(sql_params.as_slice()) {
                        while let Ok(Some(r)) = rows.next() {
                            if let (Ok(aid), Ok(peaks)) =
                                (r.get::<_, String>(0), r.get::<_, Vec<u8>>(1))
                            {
                                if !peaks.is_empty() {
                                    let entry = out.entry(aid).or_default();
                                    entry.audio_peaks_64 = Some(downsample_peaks_64(&peaks));
                                }
                            }
                        }
                    }
                }
            }
        }

        Ok(out)
    }

    /// Collect eligible `(root_id -> dirs)` targets for explicit `compound.reconcile`.
    /// Only inspects active non-virtual atomic rows with `bundle_policy = 0` (`Auto`).
    pub fn collect_reconcile_targets(
        &self,
        root_id_filter: Option<&str>,
        dir_filter: Option<&BTreeSet<String>>,
    ) -> StoreResult<BTreeMap<String, BTreeSet<String>>> {
        let mut counts: BTreeMap<(String, String), usize> = BTreeMap::new();
        let sql = if root_id_filter.is_some() {
            "SELECT root_id, rel_path FROM assets \
             WHERE is_deleted = 0 AND is_missing = 0 AND representation = 0 AND bundle_policy = 0 \
               AND root_id = ?1 AND root_id != 'virtual'"
        } else {
            "SELECT root_id, rel_path FROM assets \
             WHERE is_deleted = 0 AND is_missing = 0 AND representation = 0 AND bundle_policy = 0 \
               AND root_id != 'virtual'"
        };
        let mut stmt = self.conn.prepare_cached(sql)?;
        let mut rows = if let Some(rid) = root_id_filter {
            stmt.query(params![rid])?
        } else {
            stmt.query([])?
        };
        while let Some(r) = rows.next()? {
            let rid: String = r.get(0)?;
            let rel_path: String = r.get(1)?;
            let (dir_rel, _) = crate::compound::split_rel_dir_and_stem(&rel_path);
            if let Some(df) = dir_filter {
                if !df.contains(&dir_rel) {
                    continue;
                }
            }
            *counts.entry((rid, dir_rel)).or_insert(0) += 1;
        }
        let mut out: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
        for ((rid, dir_rel), cnt) in counts {
            if cnt >= 2 || dir_filter.is_some() {
                out.entry(rid).or_default().insert(dir_rel);
            }
        }
        Ok(out)
    }

    /// Load lightweight EXIF hints (`taken_at_ms`, `has_camera_make`) for atomic `bundle_policy=0`
    /// assets in `root_id` to feed P2/P3 compound reconciliation rules.
    pub fn load_compound_exif_hints(
        &self,
        root_id: &str,
    ) -> StoreResult<HashMap<String, crate::compound::CompoundHint>> {
        let mut out: HashMap<String, crate::compound::CompoundHint> = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT a.id, e.taken_at_ms, e.camera \
             FROM assets a \
             JOIN asset_exif e ON e.asset_id = a.id \
             WHERE a.root_id = ?1 AND a.is_deleted = 0 AND a.is_missing = 0 \
               AND a.representation = 0 AND a.bundle_policy = 0",
        ) else {
            return Ok(out);
        };
        if let Ok(mut rows) = stmt.query(params![root_id]) {
            while let Ok(Some(r)) = rows.next() {
                if let Ok(aid) = r.get::<_, String>(0) {
                    let taken_at_ms: Option<i64> = r.get(1).ok().flatten();
                    let camera: Option<String> = r.get(2).ok().flatten();
                    let has_camera_make = camera
                        .as_deref()
                        .is_some_and(|s| !s.trim().is_empty());
                    if taken_at_ms.is_some() || has_camera_make {
                        out.insert(
                            aid,
                            crate::compound::CompoundHint {
                                taken_at_ms,
                                has_camera_make,
                                ..Default::default()
                            },
                        );
                    }
                }
            }
        }
        Ok(out)
    }

    /// Pure read-only dry-run preview of P1–P7 compound reconciliation for `(root_id, dirs)`.
    /// Mirrors `reconcile_dirs_in_tx` identically (respecting `bundle_policy` and `bundle_suppressions`)
    /// without writing to SQLite or disk.
    pub fn preview_compound_reconcile(
        &self,
        root_id: &str,
        dirs: &BTreeSet<String>,
        hints_by_asset_id: &HashMap<String, crate::compound::CompoundHint>,
    ) -> StoreResult<Vec<crate::compound::PlannedBundle>> {
        if dirs.is_empty() {
            return Ok(Vec::new());
        }
        let mut stmt_sup = self.conn.prepare_cached(
            "SELECT group_key FROM bundle_suppressions WHERE root_id = ?1 AND dir_rel = ?2",
        )?;
        let mut stmt_cands = self.conn.prepare_cached(
            "SELECT a.id, a.rel_path, a.ext, a.size_bytes, a.width, a.height, a.duration_sec, \
                    a.bundle_policy, dm.font_family, dm.meta_json, a.mtime_ms, a.file_mtime_ns, \
                    ex.camera, ex.taken_at_ms \
             FROM assets a \
             LEFT JOIN asset_domain_meta dm ON dm.asset_id = a.id \
             LEFT JOIN asset_exif ex ON ex.asset_id = a.id \
             WHERE a.root_id = ?1 AND a.is_deleted = 0 AND a.is_missing = 0 \
               AND a.representation = 0 AND a.bundle_policy = 0",
        )?;
        let mut by_dir: HashMap<String, Vec<crate::compound::CandidateAsset>> = HashMap::new();
        {
            let mut rows = stmt_cands.query(params![root_id])?;
            while let Some(r) = rows.next()? {
                let rel_path: String = r.get(1)?;
                let (dir_rel, file_stem) = crate::compound::split_rel_dir_and_stem(&rel_path);
                if !dirs.contains(&dir_rel) {
                    continue;
                }
                let id: String = r.get(0)?;
                let ext: String = r.get(2)?;
                let size_bytes: i64 = r.get(3)?;
                let width: Option<f64> = r.get(4)?;
                let height: Option<f64> = r.get(5)?;
                let duration_sec: Option<f64> = r.get(6)?;
                let policy =
                    crate::compound::BundlePolicy::from_u8(r.get::<_, i64>(7)?.clamp(0, 2) as u8);
                let db_font_family: Option<String> = r.get(8)?;
                let dm_meta: Option<String> = r.get(9)?;
                let mtime_ms_col: i64 = r.get(10)?;
                let file_mtime_ns_col: i64 = r.get(11)?;
                let exif_camera: Option<String> = r.get(12)?;
                let exif_taken_at_ms: Option<i64> = r.get(13)?;
                let mut hint = hints_by_asset_id.get(&id).cloned().unwrap_or_default();
                if hint.font_family.is_none() {
                    hint.font_family = db_font_family;
                }
                if exif_camera.as_deref().is_some_and(|c| !c.trim().is_empty()) {
                    hint.has_camera_make = true;
                }
                if hint.taken_at_ms.is_none() {
                    hint.taken_at_ms = exif_taken_at_ms;
                }
                if let Some(raw) = dm_meta.as_deref() {
                    if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw) {
                        if hint.font_weight.is_none() {
                            if let Some(w) = obj.get("weightClass").and_then(Value::as_u64) {
                                if w > 0 && w <= 1000 {
                                    hint.font_weight = Some(w as u16);
                                }
                            }
                        }
                        if hint.font_italic.is_none() {
                            if let Some(it) = obj.get("isItalic").and_then(Value::as_bool) {
                                hint.font_italic = Some(it);
                            }
                        }
                        if hint.live_photo_content_id.is_none() {
                            if let Some(cid) = obj
                                .get("livePhotoContentId")
                                .or_else(|| obj.get("contentIdentifier"))
                                .and_then(Value::as_str)
                            {
                                let trimmed = cid.trim();
                                if !trimmed.is_empty() {
                                    hint.live_photo_content_id = Some(trimmed.to_string());
                                }
                            }
                        }
                        if hint.referenced_rel_paths.is_empty() {
                            if let Some(arr) = obj.get("referencedRelPaths").and_then(Value::as_array) {
                                for v in arr.iter().take(128) {
                                    if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                        hint.referenced_rel_paths.push(s.to_string());
                                    }
                                }
                            }
                            if hint.referenced_rel_paths.is_empty()
                                && obj.get("format").and_then(Value::as_str) == Some("sprite_atlas")
                            {
                                if let Some(img) = obj.get("image").and_then(Value::as_str) {
                                    if !img.trim().is_empty() {
                                        hint.referenced_rel_paths.push(img.trim().to_string());
                                    }
                                }
                            }
                        }
                    }
                }
                if hint.duration_sec.is_none() {
                    hint.duration_sec = duration_sec;
                }
                let mtime_ms = if file_mtime_ns_col > 0 {
                    Some(file_mtime_ns_col / 1_000_000)
                } else if mtime_ms_col > 0 {
                    Some(mtime_ms_col)
                } else {
                    None
                };
                by_dir
                    .entry(dir_rel.clone())
                    .or_default()
                    .push(crate::compound::CandidateAsset {
                        id,
                        root_id: root_id.to_string(),
                        rel_path,
                        dir_rel,
                        file_stem,
                        ext_lower: trove_types::norm_ext(&ext),
                        size_bytes,
                        width,
                        height,
                        duration_sec,
                        mtime_ms,
                        bundle_policy: policy,
                        hint,
                    });
            }
        }
        let mut all_planned = Vec::new();
        for dir_rel in dirs {
            let Some(cands) = by_dir.get(dir_rel) else {
                continue;
            };
            if cands.len() < 2 {
                continue;
            }
            let mut suppressed: HashSet<String> = HashSet::new();
            {
                let mut srows = stmt_sup.query(params![root_id, dir_rel])?;
                while let Some(sr) = srows.next()? {
                    suppressed.insert(sr.get::<_, String>(0)?);
                }
            }
            all_planned.extend(crate::compound::detect_bundles_in_dir(cands, &suppressed));
        }
        Ok(all_planned)
    }
}

fn merge_font_activated_into_meta_json(meta_json: Option<String>) -> Option<String> {
    let mut obj = meta_json
        .as_deref()
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default();
    obj.insert("fontActivated".into(), Value::Bool(true));
    serde_json::to_string(&Value::Object(obj)).ok()
}

fn parse_font_axis_tags(raw: Option<&str>) -> Vec<String> {
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty() && *s != "[]") else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(s) else {
        return Vec::new();
    };
    let Some(arr) = val.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let tag_opt = item
            .as_str()
            .or_else(|| item.get("tag").and_then(|v| v.as_str()));
        if let Some(t) = tag_opt.map(str::trim).filter(|s| !s.is_empty()) {
            let owned = t.to_string();
            if !out.contains(&owned) {
                out.push(owned);
                if out.len() >= 16 {
                    break;
                }
            }
        }
    }
    out
}

fn infer_font_commercial_ok(license: Option<&str>) -> Option<bool> {
    let lic = license?.trim();
    if lic.is_empty() {
        return None;
    }
    let low = lic.to_ascii_lowercase();
    if low.contains("non-commercial")
        || low.contains("noncommercial")
        || low.contains("personal")
        || low.contains("demo")
        || low.contains("trial")
        || low.contains("evaluation")
        || low.contains("student")
        || lic.contains("非商用")
        || lic.contains("禁止商用")
        || lic.contains("个人")
    {
        return Some(false);
    }
    if low.contains("ofl")
        || low.contains("sil")
        || low.contains("apache")
        || low.contains("mit")
        || low.contains("bsd")
        || low.contains("cc0")
        || low.contains("public domain")
        || low.contains("gpl")
        || low.contains("commercial")
        || low.contains("free")
        || lic.contains("商用")
        || lic.contains("开源")
    {
        return Some(true);
    }
    None
}

fn downsample_peaks_64(peaks: &[u8]) -> Vec<u8> {
    if peaks.len() <= 64 {
        return peaks.to_vec();
    }
    let mut out = Vec::with_capacity(64);
    let n = peaks.len();
    for i in 0..64 {
        let start = (i * n) / 64;
        let end = (((i + 1) * n) / 64).max(start + 1).min(n);
        let max_v = peaks[start..end].iter().copied().max().unwrap_or(0);
        out.push(max_v);
    }
    out
}

pub(crate) fn map_asset_member_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<AssetMemberRow> {
    Ok(AssetMemberRow {
        id: r.get(0)?,
        parent_asset_id: r.get(1)?,
        root_id: r.get(2)?,
        rel_path: r.get(3)?,
        role: r.get(4)?,
        is_primary: r.get::<_, i64>(5)? != 0,
        sort_order: r.get(6)?,
        frame_index: r.get(7)?,
        weight_value: r.get(8)?,
        sub_label: r.get(9)?,
        ext: r.get(10)?,
        size_bytes: r.get(11)?,
        width: r.get(12)?,
        height: r.get(13)?,
        fs_dev: r.get(14)?,
        fs_ino: r.get(15)?,
        file_mtime_ns: r.get(16)?,
        content_prefix_sha1: r.get(17)?,
        content_sha256: r.get(18)?,
        is_missing: r.get::<_, i64>(19)? != 0,
        meta_json: r.get(20)?,
    })
}

pub(crate) fn map_domain_meta_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<AssetDomainMetaRow> {
    Ok(AssetDomainMetaRow {
        asset_id: r.get(0)?,
        font_family: r.get(1)?,
        font_subfamily: r.get(2)?,
        font_style_cls: r.get(3)?,
        font_license: r.get(4)?,
        font_cjk_mask: r.get(5)?,
        font_axes_json: r.get(6)?,
        audio_bpm: r.get(7)?,
        audio_key: r.get(8)?,
        audio_lufs: r.get(9)?,
        audio_ucs_cat: r.get(10)?,
        mesh_triangles: r.get(11)?,
        mesh_materials: r.get(12)?,
        pbr_slots_mask: r.get(13)?,
        aigc_arch: r.get(14)?,
        page_count: r.get(15)?,
        code_lang: r.get(16)?,
        aggregation_key: r.get(17)?,
        embedded_preview_json: r.get(18)?,
        meta_json: r.get(19)?,
        updated_at_ms: r.get(20)?,
    })
}

impl Store {

    /// Load tag ontology (`tag_synonyms`, `tag_parents`) directly from SQLite for query expansion.
    pub fn load_tag_ontology(&self) -> StoreResult<(HashMap<String, String>, HashMap<String, Vec<String>>)> {
        let mut syns = HashMap::new();
        {
            let mut stmt = self.conn.prepare_cached("SELECT alias_lower, canonical FROM tag_synonyms")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                syns.insert(r.get::<_, String>(0)?, r.get::<_, String>(1)?);
            }
        }
        let mut parents: HashMap<String, Vec<String>> = HashMap::new();
        {
            let mut stmt = self.conn.prepare_cached("SELECT child_lower, parent_canonical FROM tag_parents")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                parents
                    .entry(r.get::<_, String>(0)?)
                    .or_default()
                    .push(r.get::<_, String>(1)?);
            }
        }
        Ok((syns, parents))
    }

    /// Load normalized `(min_id, max_id)` ignored duplicate pairs from `dup_ignore_pairs`.
    pub fn load_dup_ignore_pairs(&self) -> StoreResult<HashSet<(String, String)>> {
        let mut out = HashSet::new();
        if let Ok(mut stmt) = self.conn.prepare_cached("SELECT asset_a, asset_b FROM dup_ignore_pairs") {
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let a: String = r.get(0)?;
                let b: String = r.get(1)?;
                if a <= b {
                    out.insert((a, b));
                } else {
                    out.insert((b, a));
                }
            }
        }
        Ok(out)
    }


    /// O(1) indexed SQLite lookup for existing non-deleted asset by `content_sha256` (eliminates 500k `stat(2)`).
    pub fn find_asset_id_by_sha256(&self, sha256: &[u8]) -> StoreResult<Option<(String, String)>> {
        if sha256.is_empty() {
            return Ok(None);
        }
        Ok(self
            .conn
            .query_row(
                "SELECT id, name FROM assets WHERE content_sha256 = ?1 AND is_deleted = 0 LIMIT 1",
                params![sha256],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
            )
            .optional()?)
    }

    /// Indexed SQLite lookup by `(size_bytes, content_prefix_sha1)` for fast duplicate preflight.
    pub fn find_asset_ids_by_size_and_prefix(
        &self,
        size_bytes: i64,
        prefix_sha1: &[u8],
    ) -> StoreResult<Vec<String>> {
        if size_bytes <= 0 || prefix_sha1.is_empty() {
            return Ok(Vec::new());
        }
        let mut stmt = self.conn.prepare_cached(
            "SELECT id FROM assets WHERE size_bytes = ?1 AND content_prefix_sha1 = ?2 AND is_deleted = 0",
        )?;
        let rows = stmt.query_map(params![size_bytes, prefix_sha1], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// Update Schema v2 extended per-asset media fields (media_flags, frame_count, raw preview, color_profile).
    pub fn set_asset_v2_media_ext(
        &self,
        asset_id: &str,
        media_flags: u32,
        frame_count: u32,
        raw_preview_offset: Option<i64>,
        raw_preview_len: Option<i64>,
        color_profile: Option<&str>,
    ) -> StoreResult<()> {
        self.conn.execute(
            "UPDATE assets SET media_flags = ?1, frame_count = ?2, raw_preview_offset = ?3, \
             raw_preview_len = ?4, color_profile = ?5 WHERE id = ?6",
            params![
                media_flags as i64,
                frame_count.max(1) as i64,
                raw_preview_offset,
                raw_preview_len,
                color_profile,
                asset_id
            ],
        )?;
        Ok(())
    }


}

/// Lightweight read-only SQLite connection bound to a single Rayon worker thread for parallel
/// multi-core cold-load range scans (`assets`, `asset_folders`, `asset_tags`).
pub struct ParallelChunkReader {
    conn: rusqlite::Connection,
}

impl ParallelChunkReader {
    pub fn open(db_path: &std::path::Path) -> StoreResult<Self> {
        let conn = rusqlite::Connection::open_with_flags(
            db_path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        conn.execute_batch(
            "PRAGMA busy_timeout = 5000;\
             PRAGMA query_only = ON;\
             PRAGMA cache_size = -1000;\
             BEGIN DEFERRED;",
        )?;
        Ok(Self { conn })
    }

    pub fn stream_assets_rowid_range<F>(&self, lo: i64, hi: i64, mut on_row: F) -> StoreResult<()>
    where
        F: FnMut(AssetRowRef<'_>),
    {
        let sql = format!("SELECT {STREAM_ASSET_COLS} FROM assets WHERE rowid >= ?1 AND rowid <= ?2");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let mut rows = stmt.query(params![lo, hi])?;
        while let Some(r) = rows.next()? {
            on_row(map_asset_row_ref(r));
        }
        Ok(())
    }

    pub fn stream_asset_folders_id_range<F>(
        &self,
        lo_id: &str,
        hi_id: &str,
        on_group: F,
    ) -> StoreResult<()>
    where
        F: FnMut(&str, &mut Vec<String>),
    {
        let mut stmt = self.conn.prepare_cached(
            "SELECT asset_id, folder_id FROM asset_folders \
             WHERE asset_id >= ?1 AND asset_id <= ?2 ORDER BY asset_id",
        )?;
        let rows = stmt.query(params![lo_id, hi_id])?;
        stream_grouped_folders_from_rows(rows, on_group)
    }

    pub fn stream_asset_tags_id_range<F>(
        &self,
        lo_id: &str,
        hi_id: &str,
        tags: &[TagRow],
        on_group: F,
    ) -> StoreResult<()>
    where
        F: FnMut(&str, &[&str]),
    {
        if tags.is_empty() {
            return Ok(());
        }
        let lookup = TagIdLookup::from_tags(tags);
        let mut stmt = self.conn.prepare_cached(
            "SELECT asset_id, tag_id FROM asset_tags \
             WHERE is_shadow = 0 AND asset_id >= ?1 AND asset_id <= ?2 ORDER BY asset_id",
        )?;
        let rows = stmt.query(params![lo_id, hi_id])?;
        stream_grouped_tags_from_rows(rows, &lookup, on_group)
    }
}

impl Drop for ParallelChunkReader {
    fn drop(&mut self) {
        let _ = self.conn.execute_batch("COMMIT; PRAGMA shrink_memory;");
    }
}

/// Borrowed zero-copy view of a single `assets` row emitted by `Store::stream_assets`.
#[derive(Debug, Clone, Copy)]
pub struct AssetRowRef<'a> {
    pub id: &'a str,
    pub root_id: &'a str,
    pub rel_path: &'a str,
    pub name: &'a str,
    pub ext: &'a str,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub size_bytes: i64,
    pub duration_sec: Option<f64>,
    pub btime_ms: i64,
    pub mtime_ms: i64,
    pub file_mtime_ns: i64,
    pub star: i64,
    pub triage: i64,
    pub is_deleted: bool,
    pub is_missing: bool,
    pub url: &'a str,
    pub annotation: &'a str,
    pub dominant_rgb: Option<i64>,
    pub palettes_json: Option<&'a str>,
    pub thumb_rel_path: Option<&'a str>,
    pub thumb_max_dim: i64,
    pub ai_privacy: i64,
}

/// Pure helper computing fail-closed downward folder privacy inheritance (cycle-safe).
pub fn propagate_folder_privacy(folders: &[FolderRow]) -> HashMap<String, FolderPrivacyFlags> {
    let by_id: HashMap<&str, &FolderRow> = folders.iter().map(|f| (f.id.as_str(), f)).collect();
    let mut out = HashMap::with_capacity(folders.len());
    for f in folders {
        let mut ai_ok = f.ai_indexing_allowed;
        let mut mcp_ok = f.mcp_visible;
        let mut cloud_ok = f.cloud_ai_allowed;
        let mut cur_parent = f.parent_id.as_deref();
        let mut seen: HashSet<&str> = HashSet::new();
        seen.insert(f.id.as_str());
        while let Some(pid) = cur_parent {
            if !seen.insert(pid) {
                break;
            }
            if let Some(pf) = by_id.get(pid) {
                ai_ok &= pf.ai_indexing_allowed;
                mcp_ok &= pf.mcp_visible;
                cloud_ok &= pf.cloud_ai_allowed;
                cur_parent = pf.parent_id.as_deref();
            } else {
                break;
            }
        }
        out.insert(
            f.id.clone(),
            FolderPrivacyFlags {
                ai_indexing_allowed: ai_ok,
                mcp_visible: mcp_ok,
                cloud_ai_allowed: cloud_ok,
            },
        );
    }
    out
}
