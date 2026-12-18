//! True Undo + True Redo executor backed by `undo_log` and `library_meta['undo_cursor']`.
//!
//! Every write transaction in `tx.rs` records symmetric row-level `undo_ops_json` and
//! `redo_ops_json` (plus optional `FsMove` ops). `undo()` / `redo()` replay them atomically
//! inside an `IMMEDIATE` SQLite transaction and return the exact touched delta IDs and
//! updated `HistoryState`.

use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::{Path, PathBuf};

use crate::read::{
    map_ai_full_row, map_asset_row, map_exif_row, map_folder_row, AssetAiMetaRow,
    AssetDomainMetaRow, AssetExifRow, AssetLinkRow, AssetMemberRow, AssetOcrRow, AssetPayloadRow,
    AssetRow, AssetTextChunkRow, AssetV2ExtRow, AssetV3ExtRow, AutoTriageRuleRow,
    BundleSuppressionRow, ExclusiveFolderGroupRow, FolderRow, MoodboardNodeRow, MoodboardRow,
    SavedFilterRow, SmartFolderRow, StackRow, TagGroupRow, TagRow, AI_FULL_COLS,
    ASSET_SELECT_COLS, EXIF_FULL_COLS, FOLDER_SELECT_COLS,
};
use crate::{
    move_path_no_overwrite_exdev, now_ms, path_is_inside, Store, StoreError, StoreMode, StoreResult,
};

/// History cursor state exposed to Swift / FFI (`canUndo`, `canRedo`, dynamic menu titles).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryState {
    pub cursor: i64,
    pub can_undo: bool,
    pub can_redo: bool,
    pub undo_label: Option<String>,
    pub redo_label: Option<String>,
}

/// Result of executing one `undo()` or `redo()` step.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UndoRedoResult {
    pub performed: bool,
    pub direction: String,
    pub seq: Option<i64>,
    pub op: Option<String>,
    pub label: Option<String>,
    pub touched_asset_ids: Vec<String>,
    pub touched_folder_ids: Vec<String>,
    pub workflow_changed: bool,
    pub history: HistoryState,
}

/// Snapshot of `asset_quality` row for full-fidelity Undo/Redo.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetQualitySnapshot {
    pub aesthetic_score: Option<f64>,
    pub is_utility: bool,
    pub blur_score: Option<f64>,
    pub eyes_closed: bool,
    pub sharp_score: Option<f64>,
    pub updated_at_ms: i64,
}

/// Snapshot of `asset_ai_enrichment` row for full-fidelity Undo/Redo.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetAiEnrichmentSnapshot {
    pub caption: String,
    pub style: String,
    pub lighting: String,
    pub mood: String,
    pub shadow_tags_json: Option<String>,
    pub model_id: Option<String>,
    pub updated_at_ms: i64,
}

/// Snapshot of one `video_keyframes` row for full-fidelity Undo/Redo.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoKeyframeSnapshot {
    pub frame_idx: i64,
    pub ts_sec: f64,
    pub thumb_rel_path: Option<String>,
    pub extra_json: Option<String>,
}

/// Snapshot of `audio_waveforms` row for full-fidelity Undo/Redo.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioWaveformSnapshot {
    pub peaks: Vec<u8>,
    pub sample_rate: Option<i64>,
    pub bitrate_kbps: Option<i64>,
    pub bpm: Option<f64>,
    pub updated_at_ms: i64,
}

/// Complete before/after snapshot for one asset and all its owned 1:1 / M:N / v2 / v3 rows.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetAggregate {
    pub asset: AssetRow,
    pub folder_ids: Vec<String>,
    pub tags: Vec<String>,
    pub shadow_tags: Vec<String>,
    pub exif: Option<AssetExifRow>,
    pub ai_meta: Option<AssetAiMetaRow>,
    pub ocr: Option<AssetOcrRow>,
    pub person_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub v2_ext: Option<AssetV2ExtRow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub v3_ext: Option<AssetV3ExtRow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub payload: Option<AssetPayloadRow>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub members: Vec<AssetMemberRow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quality: Option<AssetQualitySnapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_enrichment: Option<AssetAiEnrichmentSnapshot>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub video_keyframes: Vec<VideoKeyframeSnapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_waveform: Option<AudioWaveformSnapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub domain_meta: Option<AssetDomainMetaRow>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub text_chunks: Vec<AssetTextChunkRow>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub links: Vec<AssetLinkRow>,
}

/// Atomic reversible row/filesystem operation serialized into `undo_log.{undo,redo}_ops_json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum UndoOp {
    UpsertAsset {
        snapshot: Box<AssetAggregate>,
    },
    DeleteAsset {
        asset_id: String,
    },
    UpdateAssetFields {
        asset_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        rel_path: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        star: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        triage: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        is_deleted: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        deleted_at_ms: Option<Option<i64>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        is_missing: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        url: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        annotation: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ai_privacy: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mtime_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        folder_ids: Option<Vec<String>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tags: Option<Vec<String>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        shadow_tags: Option<Vec<String>>,
    },
    UpsertFolder {
        folder: FolderRow,
    },
    DeleteFolder {
        folder_id: String,
    },
    SetFolderParent {
        folder_id: String,
        parent_id: Option<String>,
    },
    SetFolderPrivacy {
        folder_id: String,
        ai_indexing_allowed: bool,
        mcp_visible: bool,
        cloud_ai_allowed: bool,
    },
    SetFolderBlueprint {
        folder_id: String,
        blueprint_json: Option<String>,
    },
    RestoreAssetFolderLinks {
        links: Vec<(String, String, i64)>,
    },
    UpsertTag {
        tag: TagRow,
    },
    DeleteTag {
        name_lower: String,
    },
    AddAssetTagLinks {
        links: Vec<(String, String, bool)>,
    },
    RemoveAssetTagLinks {
        links: Vec<(String, String, bool)>,
    },
    UpsertStack {
        stack: StackRow,
    },
    DeleteStack {
        stack_id: String,
    },
    SetTagSynonym {
        alias_lower: String,
        canonical: Option<String>,
    },
    SetTagParents {
        child_lower: String,
        parents: Vec<String>,
    },
    UpsertExclusiveFolderGroup {
        group: ExclusiveFolderGroupRow,
    },
    DeleteExclusiveFolderGroup {
        group_id: String,
    },
    UpsertAutoTriageRule {
        rule: AutoTriageRuleRow,
    },
    DeleteAutoTriageRule {
        rule_id: String,
    },
    UpsertMoodboard {
        board: MoodboardRow,
    },
    DeleteMoodboard {
        board_id: String,
    },
    UpsertSmartFolder {
        smart_folder: Box<SmartFolderRow>,
    },
    DeleteSmartFolder {
        id: String,
    },
    UpsertSavedFilter {
        filter: SavedFilterRow,
    },
    DeleteSavedFilter {
        id: String,
    },
    UpsertTagGroup {
        group: TagGroupRow,
    },
    DeleteTagGroup {
        id: String,
    },
    UpsertAssetExif {
        exif: Box<AssetExifRow>,
    },
    DeleteAssetExif {
        asset_id: String,
    },
    UpsertAssetAiMeta {
        ai: Box<AssetAiMetaRow>,
    },
    DeleteAssetAiMeta {
        asset_id: String,
    },
    UpsertAssetOcr {
        ocr: AssetOcrRow,
    },
    DeleteAssetOcr {
        asset_id: String,
    },
    FsMove {
        from_path: String,
        to_path: String,
    },
    // === Schema v3 reversible operations ===
    SetAssetV3Ext {
        asset_id: String,
        ext: AssetV3ExtRow,
    },
    UpsertAssetPayload {
        payload: Box<AssetPayloadRow>,
    },
    DeleteAssetPayload {
        asset_id: String,
    },
    ReplaceAssetMembers {
        parent_asset_id: String,
        members: Vec<AssetMemberRow>,
    },
    UpsertBundleSuppression {
        suppression: BundleSuppressionRow,
    },
    DeleteBundleSuppression {
        root_id: String,
        dir_rel: String,
        group_key: String,
    },
    UpsertAssetDomainMeta {
        meta: Box<AssetDomainMetaRow>,
    },
    DeleteAssetDomainMeta {
        asset_id: String,
    },
    UpsertAssetLink {
        link: AssetLinkRow,
    },
    DeleteAssetLink {
        src_asset_id: String,
        dst_asset_id: String,
        link_kind: String,
    },
}

impl UndoOp {
    /// Exhaustively return every `asset_id` referenced by this operation (used by `trove-mcp`
    /// fail-closed `NO_MCP` privacy pre-check before replaying undo/redo).
    pub fn touched_asset_ids(&self) -> Vec<&str> {
        match self {
            Self::UpsertAsset { snapshot } => vec![snapshot.asset.id.as_str()],
            Self::DeleteAsset { asset_id }
            | Self::UpdateAssetFields { asset_id, .. }
            | Self::DeleteAssetExif { asset_id }
            | Self::DeleteAssetAiMeta { asset_id }
            | Self::DeleteAssetOcr { asset_id }
            | Self::SetAssetV3Ext { asset_id, .. }
            | Self::DeleteAssetPayload { asset_id }
            | Self::DeleteAssetDomainMeta { asset_id } => vec![asset_id.as_str()],
            Self::UpsertAssetExif { exif } => vec![exif.asset_id.as_str()],
            Self::UpsertAssetAiMeta { ai } => vec![ai.asset_id.as_str()],
            Self::UpsertAssetOcr { ocr } => vec![ocr.asset_id.as_str()],
            Self::UpsertAssetPayload { payload } => vec![payload.asset_id.as_str()],
            Self::UpsertAssetDomainMeta { meta } => vec![meta.asset_id.as_str()],
            Self::ReplaceAssetMembers {
                parent_asset_id, ..
            } => vec![parent_asset_id.as_str()],
            Self::UpsertAssetLink { link } => {
                vec![link.src_asset_id.as_str(), link.dst_asset_id.as_str()]
            }
            Self::DeleteAssetLink {
                src_asset_id,
                dst_asset_id,
                ..
            } => vec![src_asset_id.as_str(), dst_asset_id.as_str()],
            Self::RestoreAssetFolderLinks { links } => {
                links.iter().map(|(aid, _, _)| aid.as_str()).collect()
            }
            Self::AddAssetTagLinks { links } | Self::RemoveAssetTagLinks { links } => {
                links.iter().map(|(aid, _, _)| aid.as_str()).collect()
            }
            Self::UpsertStack { stack } => stack.member_ids.iter().map(|s| s.as_str()).collect(),
            Self::UpsertFolder { .. }
            | Self::DeleteFolder { .. }
            | Self::SetFolderParent { .. }
            | Self::SetFolderPrivacy { .. }
            | Self::SetFolderBlueprint { .. }
            | Self::UpsertTag { .. }
            | Self::DeleteTag { .. }
            | Self::DeleteStack { .. }
            | Self::SetTagSynonym { .. }
            | Self::SetTagParents { .. }
            | Self::UpsertExclusiveFolderGroup { .. }
            | Self::DeleteExclusiveFolderGroup { .. }
            | Self::UpsertAutoTriageRule { .. }
            | Self::DeleteAutoTriageRule { .. }
            | Self::UpsertMoodboard { .. }
            | Self::DeleteMoodboard { .. }
            | Self::UpsertSmartFolder { .. }
            | Self::DeleteSmartFolder { .. }
            | Self::UpsertSavedFilter { .. }
            | Self::DeleteSavedFilter { .. }
            | Self::UpsertTagGroup { .. }
            | Self::DeleteTagGroup { .. }
            | Self::FsMove { .. }
            | Self::UpsertBundleSuppression { .. }
            | Self::DeleteBundleSuppression { .. } => Vec::new(),
        }
    }
}

pub(crate) fn get_undo_cursor(conn: &Connection) -> StoreResult<i64> {
    let raw: Option<String> = conn
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'undo_cursor'",
            [],
            |r| r.get(0),
        )
        .optional()?;
    Ok(raw.and_then(|s| s.parse::<i64>().ok()).unwrap_or(0))
}

pub(crate) fn set_undo_cursor(tx: &Transaction<'_>, cursor: i64, now: i64) -> StoreResult<()> {
    tx.execute(
        "INSERT INTO library_meta (key, value) VALUES ('undo_cursor', ?1)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![cursor.to_string()],
    )?;
    tx.execute(
        "INSERT INTO library_meta (key, value) VALUES ('updated_at_ms', ?1)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![now.to_string()],
    )?;
    Ok(())
}

pub(crate) fn query_history_state(conn: &Connection) -> StoreResult<HistoryState> {
    let cursor = get_undo_cursor(conn)?;
    let undo_row: Option<(i64, String)> = conn
        .query_row(
            "SELECT seq, label FROM undo_log WHERE seq <= ?1 ORDER BY seq DESC LIMIT 1",
            params![cursor],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let redo_row: Option<(i64, String)> = conn
        .query_row(
            "SELECT seq, label FROM undo_log WHERE seq > ?1 ORDER BY seq ASC LIMIT 1",
            params![cursor],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    Ok(HistoryState {
        cursor,
        can_undo: undo_row.is_some(),
        can_redo: redo_row.is_some(),
        undo_label: undo_row.map(|(_, l)| l),
        redo_label: redo_row.map(|(_, l)| l),
    })
}

pub(crate) fn ensure_tag_id_cached(
    tx: &Transaction<'_>,
    raw_name: &str,
    now: i64,
    cache: &mut std::collections::HashMap<String, i64>,
) -> StoreResult<Option<i64>> {
    let name = raw_name.trim();
    if name.is_empty() {
        return Ok(None);
    }
    let low = name.to_lowercase();
    if let Some(&id) = cache.get(&low) {
        return Ok(Some(id));
    }
    {
        let mut ins = tx.prepare_cached(
            "INSERT INTO tags (name, name_lower, is_starred, in_history, color, updated_at_ms)
             VALUES (?1, ?2, 0, 1, NULL, ?3)
             ON CONFLICT(name_lower) DO NOTHING",
        )?;
        ins.execute(params![name, low, now])?;
    }
    let mut sel = tx.prepare_cached("SELECT id FROM tags WHERE name_lower = ?1")?;
    let id: i64 = sel.query_row(params![low], |r| r.get(0))?;
    cache.insert(low, id);
    Ok(Some(id))
}

pub(crate) fn ensure_tag_id(tx: &Transaction<'_>, raw_name: &str, now: i64) -> StoreResult<Option<i64>> {
    let mut dummy = std::collections::HashMap::new();
    ensure_tag_id_cached(tx, raw_name, now, &mut dummy)
}

pub(crate) fn load_asset_aggregate(
    tx: &Connection,
    asset_id: &str,
) -> StoreResult<Option<AssetAggregate>> {
    let sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets WHERE id = ?1");
    let Some(asset) = tx
        .prepare_cached(&sql)?
        .query_row(params![asset_id], map_asset_row)
        .optional()?
    else {
        return Ok(None);
    };

    let folder_ids = {
        let mut stmt = tx.prepare_cached(
            "SELECT folder_id FROM asset_folders WHERE asset_id = ?1 ORDER BY added_at_ms, folder_id",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| r.get::<_, String>(0))?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    let mut tags = Vec::new();
    let mut shadow_tags = Vec::new();
    {
        let mut stmt = tx.prepare_cached(
            "SELECT t.name, at.is_shadow
             FROM asset_tags at
             JOIN tags t ON t.id = at.tag_id
             WHERE at.asset_id = ?1
             ORDER BY at.tag_id",
        )?;
        let mut rows = stmt.query(params![asset_id])?;
        while let Some(r) = rows.next()? {
            let name: String = r.get(0)?;
            let is_shadow = r.get::<_, i64>(1)? != 0;
            if is_shadow {
                shadow_tags.push(name);
            } else {
                tags.push(name);
            }
        }
    }

    let exif_sql = format!("SELECT {EXIF_FULL_COLS} FROM asset_exif WHERE asset_id = ?1");
    let exif = tx
        .prepare_cached(&exif_sql)?
        .query_row(params![asset_id], |r| map_exif_row(r, true))
        .optional()?;

    let ai_sql = format!("SELECT {AI_FULL_COLS} FROM asset_ai_meta WHERE asset_id = ?1");
    let ai_meta = tx
        .prepare_cached(&ai_sql)?
        .query_row(params![asset_id], map_ai_full_row)
        .optional()?;

    let ocr = tx
        .prepare_cached(
            "SELECT asset_id, text, empty_stamp, lang, updated_at_ms
             FROM asset_ocr WHERE asset_id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AssetOcrRow {
                asset_id: r.get(0)?,
                text: r.get(1)?,
                empty_stamp: r.get(2)?,
                lang: r.get(3)?,
                updated_at_ms: r.get(4)?,
            })
        })
        .optional()?;

    let person_ids = {
        let mut stmt = tx.prepare_cached(
            "SELECT person_id FROM asset_people WHERE asset_id = ?1 ORDER BY person_id",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| r.get::<_, String>(0))?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    // Schema v2 extended columns on `assets`
    let v2_ext = tx
        .prepare_cached(
            "SELECT rotation_deg, focal_x, focal_y, media_flags, frame_count,
                    raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns
             FROM assets WHERE id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AssetV2ExtRow {
                rotation_deg: r.get(0)?,
                focal_x: r.get(1)?,
                focal_y: r.get(2)?,
                media_flags: r.get::<_, i64>(3)?.max(0) as u32,
                frame_count: r.get::<_, i64>(4)?.max(0) as u32,
                raw_preview_offset: r.get(5)?,
                raw_preview_len: r.get(6)?,
                color_profile: r.get(7)?,
                xmp_mtime_ns: r.get(8)?,
            })
        })
        .optional()?;

    // Schema v3 taxonomy & compound columns on `assets`
    let v3_ext = tx
        .prepare_cached(
            "SELECT domain, representation, subtype, card_grammar, traits,
                    compound_kind, compound_count, bundle_policy
             FROM assets WHERE id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AssetV3ExtRow {
                domain: r.get::<_, i64>(0)?.clamp(0, 255) as u8,
                representation: r.get::<_, i64>(1)?.clamp(0, 255) as u8,
                subtype: r.get::<_, i64>(2)?.clamp(0, 255) as u8,
                card_grammar: r.get::<_, i64>(3)?.clamp(0, 255) as u8,
                traits: r.get::<_, i64>(4)? as u64,
                compound_kind: r.get::<_, i64>(5)?.clamp(0, 255) as u8,
                compound_count: r.get::<_, i64>(6)?.clamp(0, u16::MAX as i64) as u16,
                bundle_policy: r.get::<_, i64>(7)?.clamp(0, 255) as u8,
            })
        })
        .optional()?;

    // Cascaded child table 1: asset_payloads
    let payload = tx
        .prepare_cached(
            "SELECT asset_id, payload_kind, schema_version, mime, body_text, body_json,
                    preview_text, content_sha256, updated_at_ms
             FROM asset_payloads WHERE asset_id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AssetPayloadRow {
                asset_id: r.get(0)?,
                payload_kind: r.get(1)?,
                schema_version: r.get(2)?,
                mime: r.get(3)?,
                body_text: r.get(4)?,
                body_json: r.get(5)?,
                preview_text: r.get(6)?,
                content_sha256: r.get(7)?,
                updated_at_ms: r.get(8)?,
            })
        })
        .optional()?;

    // Cascaded child table 2: asset_members
    let members = {
        let mut stmt = tx.prepare_cached(
            "SELECT id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                    frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                    fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                    is_missing, meta_json
             FROM asset_members WHERE parent_asset_id = ?1
             ORDER BY sort_order ASC, id ASC",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| {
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
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    // Cascaded child table 3: asset_quality
    let quality = tx
        .prepare_cached(
            "SELECT aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms
             FROM asset_quality WHERE asset_id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AssetQualitySnapshot {
                aesthetic_score: r.get(0)?,
                is_utility: r.get::<_, i64>(1)? != 0,
                blur_score: r.get(2)?,
                eyes_closed: r.get::<_, i64>(3)? != 0,
                sharp_score: r.get(4)?,
                updated_at_ms: r.get(5)?,
            })
        })
        .optional()?;

    // Cascaded child table 4: asset_ai_enrichment
    let ai_enrichment = tx
        .prepare_cached(
            "SELECT caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms
             FROM asset_ai_enrichment WHERE asset_id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AssetAiEnrichmentSnapshot {
                caption: r.get(0)?,
                style: r.get(1)?,
                lighting: r.get(2)?,
                mood: r.get(3)?,
                shadow_tags_json: r.get(4)?,
                model_id: r.get(5)?,
                updated_at_ms: r.get(6)?,
            })
        })
        .optional()?;

    // Cascaded child table 5: video_keyframes
    let video_keyframes = {
        let mut stmt = tx.prepare_cached(
            "SELECT frame_idx, ts_sec, thumb_rel_path, extra_json
             FROM video_keyframes WHERE asset_id = ?1
             ORDER BY frame_idx ASC",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| {
            Ok(VideoKeyframeSnapshot {
                frame_idx: r.get(0)?,
                ts_sec: r.get(1)?,
                thumb_rel_path: r.get(2)?,
                extra_json: r.get(3)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    // Cascaded child table 6: audio_waveforms
    let audio_waveform = tx
        .prepare_cached(
            "SELECT peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms
             FROM audio_waveforms WHERE asset_id = ?1",
        )?
        .query_row(params![asset_id], |r| {
            Ok(AudioWaveformSnapshot {
                peaks: r.get(0)?,
                sample_rate: r.get(1)?,
                bitrate_kbps: r.get(2)?,
                bpm: r.get(3)?,
                updated_at_ms: r.get(4)?,
            })
        })
        .optional()?;

    // Cascaded child table 7: asset_domain_meta
    let domain_meta = tx
        .prepare_cached(
            "SELECT asset_id, font_family, font_subfamily, font_style_cls, font_license,
                    font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs,
                    audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask,
                    aigc_arch, page_count, code_lang, aggregation_key,
                    embedded_preview_json, meta_json, updated_at_ms
             FROM asset_domain_meta WHERE asset_id = ?1",
        )?
        .query_row(params![asset_id], |r| {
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
        })
        .optional()?;

    // Cascaded child table 8: asset_text_content
    let text_chunks = {
        let mut stmt = tx.prepare_cached(
            "SELECT asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
             FROM asset_text_content WHERE asset_id = ?1
             ORDER BY source_kind ASC, chunk_index ASC",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| {
            Ok(AssetTextChunkRow {
                asset_id: r.get(0)?,
                source_kind: r.get(1)?,
                chunk_index: r.get(2)?,
                ts_start_sec: r.get(3)?,
                ts_end_sec: r.get(4)?,
                lang: r.get(5)?,
                text: r.get(6)?,
                updated_at_ms: r.get(7)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    // Cascaded child table 9: asset_links (both outgoing and incoming)
    let links = {
        let mut stmt = tx.prepare_cached(
            "SELECT src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms
             FROM asset_links WHERE src_asset_id = ?1 OR dst_asset_id = ?1
             ORDER BY src_asset_id ASC, dst_asset_id ASC, link_kind ASC",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| {
            Ok(AssetLinkRow {
                src_asset_id: r.get(0)?,
                dst_asset_id: r.get(1)?,
                link_kind: r.get(2)?,
                meta_json: r.get(3)?,
                created_at_ms: r.get(4)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    Ok(Some(AssetAggregate {
        asset,
        folder_ids,
        tags,
        shadow_tags,
        exif,
        ai_meta,
        ocr,
        person_ids,
        v2_ext,
        v3_ext,
        payload,
        members,
        quality,
        ai_enrichment,
        video_keyframes,
        audio_waveform,
        domain_meta,
        text_chunks,
        links,
    }))
}

pub(crate) fn write_asset_row(tx: &Transaction<'_>, a: &AssetRow) -> StoreResult<()> {
    let mut stmt = tx.prepare_cached(
        "INSERT INTO assets (
            id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256,
            name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms,
            file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url, annotation,
            dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim, ai_privacy, extra_json
         ) VALUES (
            ?1, ?2, ?3, ?4, ?5, ?6, ?7,
            ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16,
            ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24,
            ?25, ?26, ?27, ?28, ?29, ?30
         )
         ON CONFLICT(id) DO UPDATE SET
            root_id = excluded.root_id,
            rel_path = excluded.rel_path,
            fs_dev = excluded.fs_dev,
            fs_ino = excluded.fs_ino,
            content_prefix_sha1 = excluded.content_prefix_sha1,
            content_sha256 = excluded.content_sha256,
            name = excluded.name,
            ext = excluded.ext,
            mime = excluded.mime,
            width = excluded.width,
            height = excluded.height,
            size_bytes = excluded.size_bytes,
            duration_sec = excluded.duration_sec,
            btime_ms = excluded.btime_ms,
            mtime_ms = excluded.mtime_ms,
            file_mtime_ns = excluded.file_mtime_ns,
            star = excluded.star,
            triage = excluded.triage,
            is_deleted = excluded.is_deleted,
            deleted_at_ms = excluded.deleted_at_ms,
            is_missing = excluded.is_missing,
            url = excluded.url,
            annotation = excluded.annotation,
            dominant_rgb = excluded.dominant_rgb,
            palettes_json = excluded.palettes_json,
            thumb_rel_path = excluded.thumb_rel_path,
            thumb_max_dim = excluded.thumb_max_dim,
            ai_privacy = excluded.ai_privacy,
            extra_json = excluded.extra_json",
    )?;
    stmt.execute(params![
        a.id,
        a.root_id,
        a.rel_path,
        a.fs_dev,
        a.fs_ino,
        a.content_prefix_sha1,
        a.content_sha256,
        a.name,
        a.ext,
        a.mime,
        a.width,
        a.height,
        a.size_bytes,
        a.duration_sec,
        a.btime_ms,
        a.mtime_ms,
        a.file_mtime_ns,
        a.star.clamp(0, 5),
        a.triage.clamp(0, 2),
        if a.is_deleted { 1i64 } else { 0i64 },
        a.deleted_at_ms,
        if a.is_missing { 1i64 } else { 0i64 },
        a.url,
        a.annotation,
        a.dominant_rgb,
        a.palettes_json,
        a.thumb_rel_path,
        a.thumb_max_dim,
        a.ai_privacy,
        a.extra_json,
    ])?;
    Ok(())
}

pub(crate) fn write_asset_exif(tx: &Transaction<'_>, e: &AssetExifRow) -> StoreResult<()> {
    tx.prepare_cached(
        "INSERT INTO asset_exif (
            asset_id, camera, lens, iso, aperture, focal_length, shutter_sec,
            taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
         ON CONFLICT(asset_id) DO UPDATE SET
            camera = excluded.camera,
            lens = excluded.lens,
            iso = excluded.iso,
            aperture = excluded.aperture,
            focal_length = excluded.focal_length,
            shutter_sec = excluded.shutter_sec,
            taken_at_ms = excluded.taken_at_ms,
            orientation = excluded.orientation,
            color_space = excluded.color_space,
            gps_lat = excluded.gps_lat,
            gps_lon = excluded.gps_lon,
            raw_exif_json = excluded.raw_exif_json",
    )?
    .execute(params![
        e.asset_id,
        e.camera,
        e.lens,
        e.iso,
        e.aperture,
        e.focal_length,
        e.shutter_sec,
        e.taken_at_ms,
        e.orientation,
        e.color_space,
        e.gps_lat,
        e.gps_lon,
        e.raw_exif_json,
    ])?;
    Ok(())
}

pub(crate) fn write_asset_ai_meta(tx: &Transaction<'_>, m: &AssetAiMetaRow) -> StoreResult<()> {
    tx.prepare_cached(
        "INSERT INTO asset_ai_meta (
            asset_id, generator, prompt, negative_prompt, model_name, model_hash,
            sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
         ON CONFLICT(asset_id) DO UPDATE SET
            generator = excluded.generator,
            prompt = excluded.prompt,
            negative_prompt = excluded.negative_prompt,
            model_name = excluded.model_name,
            model_hash = excluded.model_hash,
            sampler = excluded.sampler,
            scheduler = excluded.scheduler,
            seed = excluded.seed,
            steps = excluded.steps,
            cfg_scale = excluded.cfg_scale,
            loras_json = excluded.loras_json,
            workflow_json = excluded.workflow_json,
            raw_params_text = excluded.raw_params_text",
    )?
    .execute(params![
        m.asset_id,
        m.generator,
        m.prompt,
        m.negative_prompt,
        m.model_name,
        m.model_hash,
        m.sampler,
        m.scheduler,
        m.seed,
        m.steps,
        m.cfg_scale,
        m.loras_json,
        m.workflow_json,
        m.raw_params_text,
    ])?;
    Ok(())
}

pub(crate) fn write_asset_ocr(tx: &Transaction<'_>, o: &AssetOcrRow) -> StoreResult<()> {
    tx.prepare_cached(
        "INSERT INTO asset_ocr (asset_id, text, empty_stamp, lang, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(asset_id) DO UPDATE SET
            text = excluded.text,
            empty_stamp = excluded.empty_stamp,
            lang = excluded.lang,
            updated_at_ms = excluded.updated_at_ms",
    )?
    .execute(params![o.asset_id, o.text, o.empty_stamp, o.lang, o.updated_at_ms])?;
    Ok(())
}

pub(crate) fn write_folder_row(tx: &Transaction<'_>, f: &FolderRow) -> StoreResult<()> {
    tx.prepare_cached(
        "INSERT INTO folders (
            id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
            sort_order, order_by, sort_increase, password_hash, password_tips,
            ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
            created_at_ms, updated_at_ms, extra_json
         ) VALUES (
            ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8,
            ?9, ?10, ?11, ?12, ?13,
            ?14, ?15, ?16, ?17,
            ?18, ?19, ?20
         )
         ON CONFLICT(id) DO UPDATE SET
            parent_id = excluded.parent_id,
            name = excluded.name,
            description = excluded.description,
            icon = excluded.icon,
            icon_color = excluded.icon_color,
            source = excluded.source,
            fs_rel_dir = excluded.fs_rel_dir,
            sort_order = excluded.sort_order,
            order_by = excluded.order_by,
            sort_increase = excluded.sort_increase,
            password_hash = excluded.password_hash,
            password_tips = excluded.password_tips,
            ai_indexing_allowed = excluded.ai_indexing_allowed,
            mcp_visible = excluded.mcp_visible,
            cloud_ai_allowed = excluded.cloud_ai_allowed,
            blueprint_json = excluded.blueprint_json,
            created_at_ms = excluded.created_at_ms,
            updated_at_ms = excluded.updated_at_ms,
            extra_json = excluded.extra_json",
    )?
    .execute(params![
        f.id,
        f.parent_id,
        f.name,
        f.description,
        f.icon,
        f.icon_color,
        f.source,
        f.fs_rel_dir,
        f.sort_order,
        f.order_by,
        if f.sort_increase { 1i64 } else { 0i64 },
        f.password_hash,
        f.password_tips,
        if f.ai_indexing_allowed { 1i64 } else { 0i64 },
        if f.mcp_visible { 1i64 } else { 0i64 },
        if f.cloud_ai_allowed { 1i64 } else { 0i64 },
        f.blueprint_json,
        f.created_at_ms,
        f.updated_at_ms,
        f.extra_json,
    ])?;
    Ok(())
}

pub(crate) fn replace_asset_folders(
    tx: &Transaction<'_>,
    asset_id: &str,
    folder_ids: &[String],
    now: i64,
) -> StoreResult<()> {
    {
        let mut del = tx.prepare_cached("DELETE FROM asset_folders WHERE asset_id = ?1")?;
        del.execute(params![asset_id])?;
    }
    let mut stmt = tx.prepare_cached(
        "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms) VALUES (?1, ?2, ?3)",
    )?;
    for fid in folder_ids {
        if !fid.is_empty() {
            stmt.execute(params![asset_id, fid, now])?;
        }
    }
    Ok(())
}

pub(crate) fn replace_asset_tags_cached(
    tx: &Transaction<'_>,
    asset_id: &str,
    tags: &[String],
    is_shadow: bool,
    now: i64,
    tag_cache: &mut std::collections::HashMap<String, i64>,
) -> StoreResult<()> {
    let sh = if is_shadow { 1i64 } else { 0i64 };
    {
        let mut del = tx.prepare_cached(
            "DELETE FROM asset_tags WHERE asset_id = ?1 AND is_shadow = ?2",
        )?;
        del.execute(params![asset_id, sh])?;
    }
    if tags.is_empty() {
        return Ok(());
    }
    let mut tids = Vec::with_capacity(tags.len());
    for t in tags {
        if let Some(tid) = ensure_tag_id_cached(tx, t, now, tag_cache)? {
            tids.push(tid);
        }
    }
    if !tids.is_empty() {
        let mut ins = tx.prepare_cached(
            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
        )?;
        for tid in tids {
            ins.execute(params![asset_id, tid, sh])?;
        }
    }
    Ok(())
}

pub(crate) fn replace_asset_tags(
    tx: &Transaction<'_>,
    asset_id: &str,
    tags: &[String],
    is_shadow: bool,
    now: i64,
) -> StoreResult<()> {
    let mut dummy = std::collections::HashMap::new();
    replace_asset_tags_cached(tx, asset_id, tags, is_shadow, now, &mut dummy)
}

pub(crate) fn write_asset_aggregate(
    tx: &Transaction<'_>,
    agg: &AssetAggregate,
    now: i64,
) -> StoreResult<()> {
    write_asset_row(tx, &agg.asset)?;
    replace_asset_folders(tx, &agg.asset.id, &agg.folder_ids, now)?;
    replace_asset_tags(tx, &agg.asset.id, &agg.tags, false, now)?;
    replace_asset_tags(tx, &agg.asset.id, &agg.shadow_tags, true, now)?;

    tx.prepare_cached("DELETE FROM asset_exif WHERE asset_id = ?1")?
        .execute(params![agg.asset.id])?;
    if let Some(ref e) = agg.exif {
        write_asset_exif(tx, e)?;
    }
    tx.prepare_cached("DELETE FROM asset_ai_meta WHERE asset_id = ?1")?
        .execute(params![agg.asset.id])?;
    if let Some(ref m) = agg.ai_meta {
        write_asset_ai_meta(tx, m)?;
    }
    tx.prepare_cached("DELETE FROM asset_ocr WHERE asset_id = ?1")?
        .execute(params![agg.asset.id])?;
    if let Some(ref o) = agg.ocr {
        write_asset_ocr(tx, o)?;
    }
    tx.prepare_cached("DELETE FROM asset_people WHERE asset_id = ?1")?
        .execute(params![agg.asset.id])?;
    if !agg.person_ids.is_empty() {
        let mut ins = tx.prepare_cached(
            "INSERT OR IGNORE INTO asset_people (asset_id, person_id) VALUES (?1, ?2)",
        )?;
        for pid in &agg.person_ids {
            ins.execute(params![agg.asset.id, pid])?;
        }
    }

    // Restore Schema v3 columns BEFORE v2 columns so `write_asset_v3_ext`'s legacy
    // `media_flags = traits` mirror does not clobber an explicit `v2_ext.media_flags`.
    if let Some(ref v3) = agg.v3_ext {
        write_asset_v3_ext(tx, &agg.asset.id, v3)?;
    }

    // Restore Schema v2 columns on `assets` when captured
    if let Some(ref v2) = agg.v2_ext {
        tx.prepare_cached(
            "UPDATE assets SET
                rotation_deg = ?1, focal_x = ?2, focal_y = ?3,
                media_flags = ?4, frame_count = ?5,
                raw_preview_offset = ?6, raw_preview_len = ?7,
                color_profile = ?8, xmp_mtime_ns = ?9
             WHERE id = ?10",
        )?
        .execute(params![
            v2.rotation_deg,
            v2.focal_x,
            v2.focal_y,
            v2.media_flags as i64,
            v2.frame_count as i64,
            v2.raw_preview_offset,
            v2.raw_preview_len,
            v2.color_profile,
            v2.xmp_mtime_ns,
            agg.asset.id,
        ])?;
    }

    // Restore cascaded child tables when present in snapshot
    if let Some(ref p) = agg.payload {
        write_asset_payload(tx, p)?;
    }
    if !agg.members.is_empty() {
        replace_asset_members(tx, &agg.asset.id, &agg.members)?;
    }
    if let Some(ref q) = agg.quality {
        tx.prepare_cached(
            "INSERT INTO asset_quality (
                asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(asset_id) DO UPDATE SET
                aesthetic_score = excluded.aesthetic_score,
                is_utility = excluded.is_utility,
                blur_score = excluded.blur_score,
                eyes_closed = excluded.eyes_closed,
                sharp_score = excluded.sharp_score,
                updated_at_ms = excluded.updated_at_ms",
        )?
        .execute(params![
            agg.asset.id,
            q.aesthetic_score,
            i64::from(q.is_utility),
            q.blur_score,
            i64::from(q.eyes_closed),
            q.sharp_score,
            q.updated_at_ms,
        ])?;
    }
    if let Some(ref ae) = agg.ai_enrichment {
        tx.prepare_cached(
            "INSERT INTO asset_ai_enrichment (
                asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(asset_id) DO UPDATE SET
                caption = excluded.caption,
                style = excluded.style,
                lighting = excluded.lighting,
                mood = excluded.mood,
                shadow_tags_json = excluded.shadow_tags_json,
                model_id = excluded.model_id,
                updated_at_ms = excluded.updated_at_ms",
        )?
        .execute(params![
            agg.asset.id,
            ae.caption,
            ae.style,
            ae.lighting,
            ae.mood,
            ae.shadow_tags_json,
            ae.model_id,
            ae.updated_at_ms,
        ])?;
    }
    if !agg.video_keyframes.is_empty() {
        tx.prepare_cached("DELETE FROM video_keyframes WHERE asset_id = ?1")?
            .execute(params![agg.asset.id])?;
        let mut ins = tx.prepare_cached(
            "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
             VALUES (?1, ?2, ?3, ?4, ?5)",
        )?;
        for kf in &agg.video_keyframes {
            ins.execute(params![
                agg.asset.id,
                kf.frame_idx,
                kf.ts_sec,
                kf.thumb_rel_path,
                kf.extra_json,
            ])?;
        }
    }
    if let Some(ref aw) = agg.audio_waveform {
        tx.prepare_cached(
            "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(asset_id) DO UPDATE SET
                peaks = excluded.peaks,
                sample_rate = excluded.sample_rate,
                bitrate_kbps = excluded.bitrate_kbps,
                bpm = excluded.bpm,
                updated_at_ms = excluded.updated_at_ms",
        )?
        .execute(params![
            agg.asset.id,
            aw.peaks,
            aw.sample_rate,
            aw.bitrate_kbps,
            aw.bpm,
            aw.updated_at_ms,
        ])?;
    }
    if let Some(ref dm) = agg.domain_meta {
        write_asset_domain_meta(tx, dm)?;
    }
    if !agg.text_chunks.is_empty() {
        tx.prepare_cached("DELETE FROM asset_text_content WHERE asset_id = ?1")?
            .execute(params![agg.asset.id])?;
        let mut ins = tx.prepare_cached(
            "INSERT INTO asset_text_content (
                asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        )?;
        for tc in &agg.text_chunks {
            ins.execute(params![
                agg.asset.id,
                tc.source_kind,
                tc.chunk_index,
                tc.ts_start_sec,
                tc.ts_end_sec,
                tc.lang,
                tc.text,
                tc.updated_at_ms,
            ])?;
        }
    }
    if !agg.links.is_empty() {
        let mut exists_stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
        let mut ins = tx.prepare_cached(
            "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(src_asset_id, dst_asset_id, link_kind) DO UPDATE SET
                meta_json = excluded.meta_json,
                created_at_ms = excluded.created_at_ms",
        )?;
        for lnk in &agg.links {
            let src_ok = exists_stmt
                .query_row(params![lnk.src_asset_id], |_| Ok(()))
                .optional()?
                .is_some();
            let dst_ok = exists_stmt
                .query_row(params![lnk.dst_asset_id], |_| Ok(()))
                .optional()?
                .is_some();
            if src_ok && dst_ok {
                ins.execute(params![
                    lnk.src_asset_id,
                    lnk.dst_asset_id,
                    lnk.link_kind,
                    lnk.meta_json,
                    lnk.created_at_ms,
                ])?;
            }
        }
    }
    Ok(())
}

pub(crate) fn write_stack_row(tx: &Transaction<'_>, s: &StackRow) -> StoreResult<()> {
    // Ensure members are detached from any other stack (UNIQUE(asset_id) on stack_members)
    if !s.member_ids.is_empty() {
        let mut del_m = tx.prepare_cached("DELETE FROM stack_members WHERE asset_id = ?1")?;
        for mid in &s.member_ids {
            del_m.execute(params![mid])?;
        }
    }
    tx.prepare_cached("DELETE FROM stack_members WHERE stack_id = ?1")?
        .execute(params![s.id])?;
    tx.prepare_cached(
        "INSERT INTO stacks (id, name, lead_asset_id, created_at_ms)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            lead_asset_id = excluded.lead_asset_id,
            created_at_ms = excluded.created_at_ms",
    )?
    .execute(params![s.id, s.name, s.lead_asset_id, s.created_at_ms])?;
    if !s.member_ids.is_empty() {
        let mut ins = tx.prepare_cached(
            "INSERT INTO stack_members (stack_id, asset_id, position) VALUES (?1, ?2, ?3)",
        )?;
        for (pos, mid) in s.member_ids.iter().enumerate() {
            ins.execute(params![s.id, mid, pos as i64])?;
        }
    }
    Ok(())
}

pub(crate) fn write_moodboard_row(tx: &Transaction<'_>, b: &MoodboardRow) -> StoreResult<()> {
    tx.prepare_cached(
        "INSERT INTO moodboards (id, name, canvas_state_json, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            canvas_state_json = excluded.canvas_state_json,
            updated_at_ms = excluded.updated_at_ms",
    )?
    .execute(params![b.id, b.name, b.canvas_state_json, b.updated_at_ms])?;
    tx.prepare_cached("DELETE FROM moodboard_nodes WHERE board_id = ?1")?
        .execute(params![b.id])?;
    if !b.nodes.is_empty() {
        let mut ins = tx.prepare_cached(
            "INSERT INTO moodboard_nodes (id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind, meta_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
        )?;
        for n in &b.nodes {
            let kind = if n.kind.trim().is_empty() { "asset" } else { n.kind.as_str() };
            ins.execute(params![
                n.id,
                b.id,
                n.asset_id,
                n.x,
                n.y,
                n.w,
                n.h,
                n.z_index,
                n.note,
                n.rotation,
                if n.locked { 1i64 } else { 0i64 },
                kind,
                n.meta_json
            ])?;
        }
    }
    Ok(())
}

pub(crate) fn write_tag_group_row(tx: &Transaction<'_>, g: &TagGroupRow) -> StoreResult<()> {
    tx.prepare_cached(
        "INSERT INTO tag_groups (id, name, color, description, sort_order)
         VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            color = excluded.color,
            description = excluded.description,
            sort_order = excluded.sort_order",
    )?
    .execute(params![g.id, g.name, g.color, g.description, g.sort_order])?;
    tx.prepare_cached("DELETE FROM tag_group_members WHERE group_id = ?1")?
        .execute(params![g.id])?;
    if !g.members_lower.is_empty() {
        let mut ins = tx.prepare_cached(
            "INSERT OR IGNORE INTO tag_group_members (group_id, tag_name_lower, sort_order)
             VALUES (?1, ?2, ?3)",
        )?;
        for (idx, tag_low) in g.members_lower.iter().enumerate() {
            let low = tag_low.trim().to_lowercase();
            if !low.is_empty() {
                ins.execute(params![g.id, low, idx as i64])?;
            }
        }
    }
    Ok(())
}

pub(crate) fn load_folder_row(tx: &Transaction<'_>, id: &str) -> StoreResult<Option<FolderRow>> {
    let sql = format!("SELECT {FOLDER_SELECT_COLS} FROM folders WHERE id = ?1");
    Ok(tx
        .prepare_cached(&sql)?
        .query_row(params![id], map_folder_row)
        .optional()?)
}

pub(crate) fn load_stack_row(tx: &Transaction<'_>, id: &str) -> StoreResult<Option<StackRow>> {
    let base: Option<(String, String, String, i64)> = tx
        .prepare_cached("SELECT id, name, lead_asset_id, created_at_ms FROM stacks WHERE id = ?1")?
        .query_row(params![id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .optional()?;
    let Some((id, name, lead_asset_id, created_at_ms)) = base else {
        return Ok(None);
    };
    let mut stmt = tx.prepare_cached(
        "SELECT asset_id FROM stack_members WHERE stack_id = ?1 ORDER BY position ASC",
    )?;
    let member_ids = stmt
        .query_map(params![id], |r| r.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Some(StackRow {
        id,
        name,
        lead_asset_id,
        created_at_ms,
        member_ids,
    }))
}

pub(crate) fn load_moodboard_row(tx: &Transaction<'_>, id: &str) -> StoreResult<Option<MoodboardRow>> {
    let base: Option<(String, String, Option<String>, i64)> = tx
        .prepare_cached(
            "SELECT id, name, canvas_state_json, updated_at_ms FROM moodboards WHERE id = ?1",
        )?
        .query_row(params![id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .optional()?;
    let Some((id, name, canvas_state_json, updated_at_ms)) = base else {
        return Ok(None);
    };
    let mut stmt = tx.prepare_cached(
        "SELECT id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind, meta_json
         FROM moodboard_nodes WHERE board_id = ?1 ORDER BY z_index ASC, id ASC",
    )?;
    let nodes = stmt
        .query_map(params![id], |r| {
            Ok(MoodboardNodeRow {
                id: r.get(0)?,
                board_id: r.get(1)?,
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
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Some(MoodboardRow {
        id,
        name,
        canvas_state_json,
        updated_at_ms,
        nodes,
    }))
}

fn execute_undo_op(
    tx: &Transaction<'_>,
    op: &UndoOp,
    now: i64,
    touched_assets: &mut HashSet<String>,
    touched_folders: &mut HashSet<String>,
    workflow_changed: &mut bool,
    fs_moves: &mut Vec<(String, String)>,
    tag_cache: &mut std::collections::HashMap<String, i64>,
) -> StoreResult<()> {
    match op {
        UndoOp::UpsertAsset { snapshot } => {
            write_asset_aggregate(tx, snapshot, now)?;
            touched_assets.insert(snapshot.asset.id.clone());
        }
        UndoOp::DeleteAsset { asset_id } => {
            tx.execute("DELETE FROM assets WHERE id = ?1", params![asset_id])?;
            crate::tx::assets::cleanup_workflow_kv_for_deleted_assets_in_tx(
                tx,
                std::slice::from_ref(asset_id),
            )?;
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::UpdateAssetFields {
            asset_id,
            name,
            rel_path,
            star,
            triage,
            is_deleted,
            deleted_at_ms,
            is_missing,
            url,
            annotation,
            ai_privacy,
            mtime_ms,
            folder_ids,
            tags,
            shadow_tags,
        } => {
            if name.is_some()
                || rel_path.is_some()
                || star.is_some()
                || triage.is_some()
                || is_deleted.is_some()
                || deleted_at_ms.is_some()
                || is_missing.is_some()
                || url.is_some()
                || annotation.is_some()
                || ai_privacy.is_some()
                || mtime_ms.is_some()
            {
                let mut stmt = tx.prepare_cached(
                    "UPDATE assets SET
                        name          = CASE WHEN ?1  THEN ?2  ELSE name END,
                        rel_path      = CASE WHEN ?3  THEN ?4  ELSE rel_path END,
                        star          = CASE WHEN ?5  THEN ?6  ELSE star END,
                        triage        = CASE WHEN ?7  THEN ?8  ELSE triage END,
                        is_deleted    = CASE WHEN ?9  THEN ?10 ELSE is_deleted END,
                        deleted_at_ms = CASE WHEN ?11 THEN ?12 ELSE deleted_at_ms END,
                        is_missing    = CASE WHEN ?13 THEN ?14 ELSE is_missing END,
                        url           = CASE WHEN ?15 THEN ?16 ELSE url END,
                        annotation    = CASE WHEN ?17 THEN ?18 ELSE annotation END,
                        ai_privacy    = CASE WHEN ?19 THEN ?20 ELSE ai_privacy END,
                        mtime_ms      = CASE WHEN ?21 THEN ?22 ELSE mtime_ms END
                     WHERE id = ?23",
                )?;
                stmt.execute(params![
                    name.is_some(),
                    name.as_deref().unwrap_or(""),
                    rel_path.is_some(),
                    rel_path.as_deref().unwrap_or(""),
                    star.is_some(),
                    star.map(|v| v.clamp(0, 5)).unwrap_or(0),
                    triage.is_some(),
                    triage.map(|v| v.clamp(0, 2)).unwrap_or(0),
                    is_deleted.is_some(),
                    is_deleted.map(|v| if v { 1i64 } else { 0i64 }).unwrap_or(0),
                    deleted_at_ms.is_some(),
                    deleted_at_ms.flatten(),
                    is_missing.is_some(),
                    is_missing.map(|v| if v { 1i64 } else { 0i64 }).unwrap_or(0),
                    url.is_some(),
                    url.as_deref().unwrap_or(""),
                    annotation.is_some(),
                    annotation.as_deref().unwrap_or(""),
                    ai_privacy.is_some(),
                    ai_privacy.unwrap_or(0),
                    mtime_ms.is_some(),
                    mtime_ms.unwrap_or(0),
                    asset_id,
                ])?;
            }
            if let Some(fids) = folder_ids {
                replace_asset_folders(tx, asset_id, fids, now)?;
            }
            if let Some(tlist) = tags {
                replace_asset_tags_cached(tx, asset_id, tlist, false, now, tag_cache)?;
            }
            if let Some(slist) = shadow_tags {
                replace_asset_tags_cached(tx, asset_id, slist, true, now, tag_cache)?;
                *workflow_changed = true;
            }
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::UpsertFolder { folder } => {
            write_folder_row(tx, folder)?;
            touched_folders.insert(folder.id.clone());
        }
        UndoOp::DeleteFolder { folder_id } => {
            tx.execute("DELETE FROM folders WHERE id = ?1", params![folder_id])?;
            touched_folders.insert(folder_id.clone());
        }
        UndoOp::SetFolderParent { folder_id, parent_id } => {
            tx.execute(
                "UPDATE folders SET parent_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
                params![parent_id, now, folder_id],
            )?;
            touched_folders.insert(folder_id.clone());
        }
        UndoOp::SetFolderPrivacy {
            folder_id,
            ai_indexing_allowed,
            mcp_visible,
            cloud_ai_allowed,
        } => {
            tx.execute(
                "UPDATE folders
                 SET ai_indexing_allowed = ?1, mcp_visible = ?2, cloud_ai_allowed = ?3, updated_at_ms = ?4
                 WHERE id = ?5",
                params![
                    if *ai_indexing_allowed { 1i64 } else { 0i64 },
                    if *mcp_visible { 1i64 } else { 0i64 },
                    if *cloud_ai_allowed { 1i64 } else { 0i64 },
                    now,
                    folder_id,
                ],
            )?;
            touched_folders.insert(folder_id.clone());
        }
        UndoOp::SetFolderBlueprint {
            folder_id,
            blueprint_json,
        } => {
            tx.execute(
                "UPDATE folders SET blueprint_json = ?1, updated_at_ms = ?2 WHERE id = ?3",
                params![blueprint_json, now, folder_id],
            )?;
            touched_folders.insert(folder_id.clone());
            *workflow_changed = true;
        }
        UndoOp::RestoreAssetFolderLinks { links } => {
            let mut stmt = tx.prepare_cached(
                "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms) VALUES (?1, ?2, ?3)",
            )?;
            for (aid, fid, ts) in links {
                stmt.execute(params![aid, fid, ts])?;
                touched_assets.insert(aid.clone());
                touched_folders.insert(fid.clone());
            }
        }
        UndoOp::UpsertTag { tag } => {
            tx.execute(
                "INSERT INTO tags (name, name_lower, is_starred, in_history, color, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                 ON CONFLICT(name_lower) DO UPDATE SET
                    name = excluded.name,
                    is_starred = excluded.is_starred,
                    in_history = excluded.in_history,
                    color = excluded.color,
                    updated_at_ms = excluded.updated_at_ms",
                params![
                    tag.name,
                    tag.name_lower,
                    if tag.is_starred { 1i64 } else { 0i64 },
                    if tag.in_history { 1i64 } else { 0i64 },
                    tag.color,
                    tag.updated_at_ms,
                ],
            )?;
        }
        UndoOp::DeleteTag { name_lower } => {
            tx.execute("DELETE FROM tags WHERE name_lower = ?1", params![name_lower])?;
        }
        UndoOp::AddAssetTagLinks { links } => {
            for (aid, tname, is_shadow) in links {
                if let Some(tid) = ensure_tag_id(tx, tname, now)? {
                    tx.execute(
                        "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
                        params![aid, tid, if *is_shadow { 1i64 } else { 0i64 }],
                    )?;
                    touched_assets.insert(aid.clone());
                    if *is_shadow {
                        *workflow_changed = true;
                    }
                }
            }
        }
        UndoOp::RemoveAssetTagLinks { links } => {
            for (aid, tname, is_shadow) in links {
                let low = tname.trim().to_lowercase();
                tx.execute(
                    "DELETE FROM asset_tags
                     WHERE asset_id = ?1 AND is_shadow = ?2
                       AND tag_id IN (SELECT id FROM tags WHERE name_lower = ?3)",
                    params![aid, if *is_shadow { 1i64 } else { 0i64 }, low],
                )?;
                touched_assets.insert(aid.clone());
                if *is_shadow {
                    *workflow_changed = true;
                }
            }
        }
        UndoOp::UpsertStack { stack } => {
            write_stack_row(tx, stack)?;
            for aid in &stack.member_ids {
                touched_assets.insert(aid.clone());
            }
            *workflow_changed = true;
        }
        UndoOp::DeleteStack { stack_id } => {
            let members: Vec<String> = {
                let mut stmt =
                    tx.prepare_cached("SELECT asset_id FROM stack_members WHERE stack_id = ?1")?;
                let rows = stmt.query_map(params![stack_id], |r| r.get::<_, String>(0))?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            tx.execute("DELETE FROM stacks WHERE id = ?1", params![stack_id])?;
            for aid in members {
                touched_assets.insert(aid);
            }
            *workflow_changed = true;
        }
        UndoOp::SetTagSynonym {
            alias_lower,
            canonical,
        } => {
            match canonical {
                Some(c) if !c.trim().is_empty() => {
                    tx.execute(
                        "INSERT INTO tag_synonyms (alias_lower, canonical) VALUES (?1, ?2)
                         ON CONFLICT(alias_lower) DO UPDATE SET canonical = excluded.canonical",
                        params![alias_lower, c.trim()],
                    )?;
                }
                _ => {
                    tx.execute(
                        "DELETE FROM tag_synonyms WHERE alias_lower = ?1",
                        params![alias_lower],
                    )?;
                }
            }
            *workflow_changed = true;
        }
        UndoOp::SetTagParents {
            child_lower,
            parents,
        } => {
            tx.execute(
                "DELETE FROM tag_parents WHERE child_lower = ?1",
                params![child_lower],
            )?;
            for p in parents {
                let pt = p.trim();
                if !pt.is_empty() {
                    tx.execute(
                        "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
                        params![child_lower, pt],
                    )?;
                }
            }
            *workflow_changed = true;
        }
        UndoOp::UpsertExclusiveFolderGroup { group } => {
            tx.execute(
                "INSERT INTO exclusive_folder_groups (id, name, folder_ids_json)
                 VALUES (?1, ?2, ?3)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    folder_ids_json = excluded.folder_ids_json",
                params![group.id, group.name, group.folder_ids_json],
            )?;
            *workflow_changed = true;
        }
        UndoOp::DeleteExclusiveFolderGroup { group_id } => {
            tx.execute(
                "DELETE FROM exclusive_folder_groups WHERE id = ?1",
                params![group_id],
            )?;
            *workflow_changed = true;
        }
        UndoOp::UpsertAutoTriageRule { rule } => {
            tx.execute(
                "INSERT INTO auto_triage_rules (id, name, enabled, rule_json, sort_order)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    enabled = excluded.enabled,
                    rule_json = excluded.rule_json,
                    sort_order = excluded.sort_order",
                params![
                    rule.id,
                    rule.name,
                    if rule.enabled { 1i64 } else { 0i64 },
                    rule.rule_json,
                    rule.sort_order,
                ],
            )?;
            *workflow_changed = true;
        }
        UndoOp::DeleteAutoTriageRule { rule_id } => {
            tx.execute(
                "DELETE FROM auto_triage_rules WHERE id = ?1",
                params![rule_id],
            )?;
            *workflow_changed = true;
        }
        UndoOp::UpsertMoodboard { board } => {
            write_moodboard_row(tx, board)?;
            *workflow_changed = true;
        }
        UndoOp::DeleteMoodboard { board_id } => {
            tx.execute("DELETE FROM moodboards WHERE id = ?1", params![board_id])?;
            *workflow_changed = true;
        }
        UndoOp::UpsertSmartFolder { smart_folder } => {
            tx.execute(
                "INSERT INTO smart_folders (id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(id) DO UPDATE SET
                    parent_id = excluded.parent_id,
                    name = excluded.name,
                    icon = excluded.icon,
                    icon_color = excluded.icon_color,
                    description = excluded.description,
                    conditions_json = excluded.conditions_json,
                    sort_order = excluded.sort_order,
                    updated_at_ms = excluded.updated_at_ms",
                params![
                    smart_folder.id,
                    smart_folder.parent_id,
                    smart_folder.name,
                    smart_folder.icon,
                    smart_folder.icon_color,
                    smart_folder.description,
                    smart_folder.conditions_json,
                    smart_folder.sort_order,
                    smart_folder.updated_at_ms,
                ],
            )?;
            *workflow_changed = true;
        }
        UndoOp::DeleteSmartFolder { id } => {
            tx.execute("DELETE FROM smart_folders WHERE id = ?1", params![id])?;
            *workflow_changed = true;
        }
        UndoOp::UpsertSavedFilter { filter } => {
            tx.execute(
                "INSERT INTO saved_filters (id, name, rule_json, sort_order, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    rule_json = excluded.rule_json,
                    sort_order = excluded.sort_order,
                    updated_at_ms = excluded.updated_at_ms",
                params![
                    filter.id,
                    filter.name,
                    filter.rule_json,
                    filter.sort_order,
                    filter.updated_at_ms,
                ],
            )?;
            *workflow_changed = true;
        }
        UndoOp::DeleteSavedFilter { id } => {
            tx.execute("DELETE FROM saved_filters WHERE id = ?1", params![id])?;
            *workflow_changed = true;
        }
        UndoOp::UpsertTagGroup { group } => {
            write_tag_group_row(tx, group)?;
            *workflow_changed = true;
        }
        UndoOp::DeleteTagGroup { id } => {
            tx.execute("DELETE FROM tag_groups WHERE id = ?1", params![id])?;
            *workflow_changed = true;
        }
        UndoOp::UpsertAssetExif { exif } => {
            write_asset_exif(tx, exif)?;
            touched_assets.insert(exif.asset_id.clone());
        }
        UndoOp::DeleteAssetExif { asset_id } => {
            tx.execute("DELETE FROM asset_exif WHERE asset_id = ?1", params![asset_id])?;
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::UpsertAssetAiMeta { ai } => {
            write_asset_ai_meta(tx, ai)?;
            touched_assets.insert(ai.asset_id.clone());
        }
        UndoOp::DeleteAssetAiMeta { asset_id } => {
            tx.execute("DELETE FROM asset_ai_meta WHERE asset_id = ?1", params![asset_id])?;
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::UpsertAssetOcr { ocr } => {
            write_asset_ocr(tx, ocr)?;
            touched_assets.insert(ocr.asset_id.clone());
            *workflow_changed = true;
        }
        UndoOp::DeleteAssetOcr { asset_id } => {
            tx.execute("DELETE FROM asset_ocr WHERE asset_id = ?1", params![asset_id])?;
            touched_assets.insert(asset_id.clone());
            *workflow_changed = true;
        }
        UndoOp::FsMove { from_path, to_path } => {
            fs_moves.push((from_path.clone(), to_path.clone()));
        }
        UndoOp::SetAssetV3Ext { asset_id, ext } => {
            write_asset_v3_ext(tx, asset_id, ext)?;
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::UpsertAssetPayload { payload } => {
            write_asset_payload(tx, payload)?;
            touched_assets.insert(payload.asset_id.clone());
        }
        UndoOp::DeleteAssetPayload { asset_id } => {
            tx.execute(
                "DELETE FROM asset_payloads WHERE asset_id = ?1",
                params![asset_id],
            )?;
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::ReplaceAssetMembers {
            parent_asset_id,
            members,
        } => {
            replace_asset_members(tx, parent_asset_id, members)?;
            touched_assets.insert(parent_asset_id.clone());
        }
        UndoOp::UpsertBundleSuppression { suppression } => {
            tx.execute(
                "INSERT INTO bundle_suppressions (root_id, dir_rel, group_key, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(root_id, dir_rel, group_key) DO UPDATE SET created_at_ms = excluded.created_at_ms",
                params![
                    suppression.root_id,
                    suppression.dir_rel,
                    suppression.group_key,
                    suppression.created_at_ms
                ],
            )?;
            *workflow_changed = true;
        }
        UndoOp::DeleteBundleSuppression {
            root_id,
            dir_rel,
            group_key,
        } => {
            tx.execute(
                "DELETE FROM bundle_suppressions WHERE root_id = ?1 AND dir_rel = ?2 AND group_key = ?3",
                params![root_id, dir_rel, group_key],
            )?;
            *workflow_changed = true;
        }
        UndoOp::UpsertAssetDomainMeta { meta } => {
            write_asset_domain_meta(tx, meta)?;
            touched_assets.insert(meta.asset_id.clone());
        }
        UndoOp::DeleteAssetDomainMeta { asset_id } => {
            tx.execute(
                "DELETE FROM asset_domain_meta WHERE asset_id = ?1",
                params![asset_id],
            )?;
            touched_assets.insert(asset_id.clone());
        }
        UndoOp::UpsertAssetLink { link } => {
            tx.execute(
                "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(src_asset_id, dst_asset_id, link_kind) DO UPDATE SET
                    meta_json = excluded.meta_json,
                    created_at_ms = excluded.created_at_ms",
                params![
                    link.src_asset_id,
                    link.dst_asset_id,
                    link.link_kind,
                    link.meta_json,
                    link.created_at_ms
                ],
            )?;
            touched_assets.insert(link.src_asset_id.clone());
            touched_assets.insert(link.dst_asset_id.clone());
        }
        UndoOp::DeleteAssetLink {
            src_asset_id,
            dst_asset_id,
            link_kind,
        } => {
            tx.execute(
                "DELETE FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                params![src_asset_id, dst_asset_id, link_kind],
            )?;
            touched_assets.insert(src_asset_id.clone());
            touched_assets.insert(dst_asset_id.clone());
        }
    }
    Ok(())
}

pub(crate) fn write_asset_v3_ext(
    tx: &Transaction<'_>,
    asset_id: &str,
    ext: &AssetV3ExtRow,
) -> StoreResult<()> {
    tx.execute(
        "UPDATE assets SET
            domain = ?1,
            representation = ?2,
            subtype = ?3,
            card_grammar = ?4,
            traits = ?5,
            media_flags = ?6,
            compound_kind = ?7,
            compound_count = ?8,
            bundle_policy = ?9
         WHERE id = ?10",
        params![
            ext.domain as i64,
            ext.representation as i64,
            ext.subtype as i64,
            ext.card_grammar as i64,
            ext.traits as i64,
            (ext.traits & 0xFFFF_FFFF) as i64,
            ext.compound_kind as i64,
            ext.compound_count as i64,
            ext.bundle_policy as i64,
            asset_id,
        ],
    )?;
    Ok(())
}

pub(crate) fn write_asset_payload(
    tx: &Transaction<'_>,
    p: &AssetPayloadRow,
) -> StoreResult<()> {
    tx.execute(
        "INSERT INTO asset_payloads (
            asset_id, payload_kind, schema_version, mime, body_text, body_json,
            preview_text, content_sha256, updated_at_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
         ON CONFLICT(asset_id) DO UPDATE SET
            payload_kind = excluded.payload_kind,
            schema_version = excluded.schema_version,
            mime = excluded.mime,
            body_text = excluded.body_text,
            body_json = excluded.body_json,
            preview_text = excluded.preview_text,
            content_sha256 = excluded.content_sha256,
            updated_at_ms = excluded.updated_at_ms",
        params![
            p.asset_id,
            p.payload_kind,
            p.schema_version,
            p.mime,
            p.body_text,
            p.body_json,
            p.preview_text,
            p.content_sha256,
            p.updated_at_ms,
        ],
    )?;
    Ok(())
}

pub(crate) fn replace_asset_members(
    tx: &Transaction<'_>,
    parent_asset_id: &str,
    members: &[AssetMemberRow],
) -> StoreResult<()> {
    tx.execute(
        "DELETE FROM asset_members WHERE parent_asset_id = ?1",
        params![parent_asset_id],
    )?;
    for m in members {
        tx.execute(
            "INSERT INTO asset_members (
                id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                is_missing, meta_json
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21)
             ON CONFLICT(root_id, rel_path) DO UPDATE SET
                id = excluded.id,
                parent_asset_id = excluded.parent_asset_id,
                role = excluded.role,
                is_primary = excluded.is_primary,
                sort_order = excluded.sort_order,
                frame_index = excluded.frame_index,
                weight_value = excluded.weight_value,
                sub_label = excluded.sub_label,
                ext = excluded.ext,
                size_bytes = excluded.size_bytes,
                width = excluded.width,
                height = excluded.height,
                is_missing = excluded.is_missing,
                meta_json = excluded.meta_json",
            params![
                m.id,
                parent_asset_id,
                m.root_id,
                m.rel_path,
                m.role,
                i64::from(m.is_primary),
                m.sort_order,
                m.frame_index,
                m.weight_value,
                m.sub_label,
                m.ext,
                m.size_bytes,
                m.width,
                m.height,
                m.fs_dev,
                m.fs_ino,
                m.file_mtime_ns,
                m.content_prefix_sha1,
                m.content_sha256,
                i64::from(m.is_missing),
                m.meta_json,
            ],
        )?;
    }
    Ok(())
}

pub(crate) fn write_asset_domain_meta(
    tx: &Transaction<'_>,
    dm: &AssetDomainMetaRow,
) -> StoreResult<()> {
    tx.execute(
        "INSERT INTO asset_domain_meta (
            asset_id, font_family, font_subfamily, font_style_cls, font_license,
            font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs,
            audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask,
            aigc_arch, page_count, code_lang, aggregation_key,
            embedded_preview_json, meta_json, updated_at_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21)
         ON CONFLICT(asset_id) DO UPDATE SET
            font_family = excluded.font_family,
            font_subfamily = excluded.font_subfamily,
            font_style_cls = excluded.font_style_cls,
            font_license = excluded.font_license,
            font_cjk_mask = excluded.font_cjk_mask,
            font_axes_json = excluded.font_axes_json,
            audio_bpm = excluded.audio_bpm,
            audio_key = excluded.audio_key,
            audio_lufs = excluded.audio_lufs,
            audio_ucs_cat = excluded.audio_ucs_cat,
            mesh_triangles = excluded.mesh_triangles,
            mesh_materials = excluded.mesh_materials,
            pbr_slots_mask = excluded.pbr_slots_mask,
            aigc_arch = excluded.aigc_arch,
            page_count = excluded.page_count,
            code_lang = excluded.code_lang,
            aggregation_key = excluded.aggregation_key,
            embedded_preview_json = excluded.embedded_preview_json,
            meta_json = excluded.meta_json,
            updated_at_ms = excluded.updated_at_ms",
        params![
            dm.asset_id,
            dm.font_family,
            dm.font_subfamily,
            dm.font_style_cls,
            dm.font_license,
            dm.font_cjk_mask,
            dm.font_axes_json,
            dm.audio_bpm,
            dm.audio_key,
            dm.audio_lufs,
            dm.audio_ucs_cat,
            dm.mesh_triangles,
            dm.mesh_materials,
            dm.pbr_slots_mask,
            dm.aigc_arch,
            dm.page_count,
            dm.code_lang,
            dm.aggregation_key,
            dm.embedded_preview_json,
            dm.meta_json,
            dm.updated_at_ms,
        ],
    )?;
    Ok(())
}

fn rollback_fs_moves(moves: &[(String, String)]) {
    for (done_from, done_to) in moves.iter().rev() {
        let _ = move_path_no_overwrite_exdev(Path::new(done_to), Path::new(done_from));
    }
}

fn is_safe_external_restore_path(path: &Path, must_exist_non_symlink: bool) -> bool {
    if !path.is_absolute() {
        return false;
    }
    if path
        .components()
        .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return false;
    }
    if must_exist_non_symlink {
        match std::fs::symlink_metadata(path) {
            Ok(md) => !md.file_type().is_symlink(),
            Err(_) => false,
        }
    } else {
        match std::fs::symlink_metadata(path) {
            Ok(md) => !md.file_type().is_symlink(),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
            Err(_) => false,
        }
    }
}

fn execute_fs_moves_reversible(
    moves: &[(String, String)],
    allowed_roots: &[PathBuf],
    op_name: &str,
    is_undo: bool,
    is_pending: bool,
) -> StoreResult<()> {
    let allow_external_import_side = matches!(op_name, "import.files" | "import.tree");
    // Pass 1: fail-closed path boundary validation on EVERY move before touching disk.
    for (from_s, to_s) in moves {
        if from_s == to_s {
            continue;
        }
        let from = Path::new(from_s);
        let to = Path::new(to_s);
        let from_in_allowed = allowed_roots.iter().any(|r| path_is_inside(from, r));
        let to_in_allowed = allowed_roots.iter().any(|r| path_is_inside(to, r));

        if allow_external_import_side && is_undo {
            // Undo of import(move_src=true): library file -> original external source path.
            if !from_in_allowed {
                return Err(StoreError::InvalidArgument(format!(
                    "undo/redo fs move source escapes allowed library/quarantine roots: {}",
                    from.display()
                )));
            }
            if !to_in_allowed && !is_safe_external_restore_path(to, false) {
                return Err(StoreError::InvalidArgument(format!(
                    "undo/redo fs move destination is unsafe for external restore: {}",
                    to.display()
                )));
            }
        } else if allow_external_import_side && !is_undo {
            // Redo of import(move_src=true): restored external source path -> library file.
            if !to_in_allowed {
                return Err(StoreError::InvalidArgument(format!(
                    "undo/redo fs move destination escapes allowed library/quarantine roots: {}",
                    to.display()
                )));
            }
            if !from_in_allowed && !is_safe_external_restore_path(from, true) {
                return Err(StoreError::InvalidArgument(format!(
                    "undo/redo fs move source is unsafe for external import redo: {}",
                    from.display()
                )));
            }
        } else {
            if !from_in_allowed {
                return Err(StoreError::InvalidArgument(format!(
                    "undo/redo fs move source escapes allowed library/quarantine roots: {}",
                    from.display()
                )));
            }
            if !to_in_allowed {
                return Err(StoreError::InvalidArgument(format!(
                    "undo/redo fs move destination escapes allowed library/quarantine roots: {}",
                    to.display()
                )));
            }
        }
    }

    // Pass 2: execute moves refusing distinct-inode overwrites + EXDEV copy+fsync+remove fallback.
    // For crash-interrupted `fs_state = 'pending'` undo entries, a move whose source never arrived
    // while the original destination is still intact on disk is treated as already rolled back.
    let mut completed: Vec<(String, String)> = Vec::with_capacity(moves.len());
    for (from_s, to_s) in moves {
        if from_s == to_s {
            continue;
        }
        let from = Path::new(from_s);
        let to = Path::new(to_s);
        if is_undo
            && is_pending
            && std::fs::symlink_metadata(from).is_err()
            && std::fs::symlink_metadata(to).is_ok()
        {
            continue;
        }
        if let Err(e) = move_path_no_overwrite_exdev(from, to) {
            rollback_fs_moves(&completed);
            return Err(e);
        }
        completed.push((from_s.clone(), to_s.clone()));
    }
    Ok(())
}

impl Store {
    /// Query current `HistoryState` (`can_undo`, `can_redo`, dynamic menu titles).
    pub fn history_state(&self) -> StoreResult<HistoryState> {
        query_history_state(&self.conn)
    }

    /// Execute one true Undo step (decrementing `library_meta['undo_cursor']`).
    pub fn undo(&mut self) -> StoreResult<UndoRedoResult> {
        self.apply_history_step(true)
    }

    /// Execute one true Redo step (advancing `library_meta['undo_cursor']`).
    pub fn redo(&mut self) -> StoreResult<UndoRedoResult> {
        self.apply_history_step(false)
    }

    fn apply_history_step(&mut self, is_undo: bool) -> StoreResult<UndoRedoResult> {
        self.ensure_not_conflicted()?;
        let direction = if is_undo { "undo" } else { "redo" }.to_string();
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let cursor = get_undo_cursor(&tx)?;
        let entry: Option<(i64, String, String, String, String)> = if is_undo {
            tx.query_row(
                "SELECT seq, op, label, undo_ops_json, fs_state
                 FROM undo_log WHERE seq <= ?1 ORDER BY seq DESC LIMIT 1",
                params![cursor],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()?
        } else {
            tx.query_row(
                "SELECT seq, op, label, redo_ops_json, fs_state
                 FROM undo_log WHERE seq > ?1 ORDER BY seq ASC LIMIT 1",
                params![cursor],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()?
        };

        let Some((seq, op_name, label, ops_json, fs_state)) = entry else {
            let history = query_history_state(&tx)?;
            tx.commit()?;
            return Ok(UndoRedoResult {
                performed: false,
                direction,
                seq: None,
                op: None,
                label: None,
                touched_asset_ids: Vec::new(),
                touched_folder_ids: Vec::new(),
                workflow_changed: false,
                history,
            });
        };
        let is_pending = fs_state == "pending";

        let ops: Vec<UndoOp> = serde_json::from_str(&ops_json)?;
        let mut touched_assets = HashSet::new();
        let mut touched_folders = HashSet::new();
        let mut workflow_changed = false;
        let mut fs_moves = Vec::new();
        let mut tag_cache = std::collections::HashMap::new();

        for uo in &ops {
            if matches!(uo, UndoOp::UpsertTag { .. } | UndoOp::DeleteTag { .. }) {
                tag_cache.clear();
            }
            execute_undo_op(
                &tx,
                uo,
                now,
                &mut touched_assets,
                &mut touched_folders,
                &mut workflow_changed,
                &mut fs_moves,
                &mut tag_cache,
            )?;
        }

        let next_cursor: i64 = if is_undo {
            tx.query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM undo_log WHERE seq < ?1",
                params![seq],
                |r| r.get(0),
            )?
        } else {
            seq
        };
        set_undo_cursor(&tx, next_cursor, now)?;

        let mut allowed_roots: Vec<PathBuf> = Vec::new();
        if !fs_moves.is_empty() {
            allowed_roots.push(self.root_dir.clone());
            if self.mode == StoreMode::InPlace {
                let mut rstmt = tx.prepare_cached("SELECT abs_path FROM in_place_roots")?;
                let rrows = rstmt.query_map([], |r| r.get::<_, String>(0))?;
                for rp in rrows {
                    let s = rp?;
                    if !s.trim().is_empty() {
                        allowed_roots.push(PathBuf::from(s));
                    }
                }
            }
            allowed_roots.push(crate::schema::default_state_dir());
            if let (Some(parent), Some(fname)) = (
                self.root_dir.parent(),
                self.root_dir.file_name().and_then(|s| s.to_str()),
            ) {
                allowed_roots.push(parent.join(format!("{fname}.trash")));
            }
            allowed_roots.extend(self.quarantine_roots.iter().cloned());
            execute_fs_moves_reversible(&fs_moves, &allowed_roots, &op_name, is_undo, is_pending)?;
        }

        let post_fs_res = (|| -> StoreResult<(Vec<String>, HistoryState)> {
            if !fs_moves.is_empty() || is_pending {
                tx.execute(
                    "UPDATE undo_log SET fs_state = 'committed' WHERE seq = ?1",
                    params![seq],
                )?;
            }

            let mut asset_ids: Vec<String> = touched_assets.into_iter().collect();
            asset_ids.sort();
            if fts_enabled && !asset_ids.is_empty() {
                let needs_fts_sync = ops.iter().any(|uo| match uo {
                    UndoOp::UpdateAssetFields {
                        name,
                        url,
                        annotation,
                        tags,
                        shadow_tags,
                        ..
                    } => name.is_some() || url.is_some() || annotation.is_some()
                        || tags.is_some() || shadow_tags.is_some(),
                    _ => true,
                });
                if needs_fts_sync {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &asset_ids)?;
                }
            }

            let history = query_history_state(&tx)?;
            Ok((asset_ids, history))
        })();

        let (asset_ids, history) = match post_fs_res {
            Ok(v) => v,
            Err(e) => {
                if !fs_moves.is_empty() {
                    rollback_fs_moves(&fs_moves);
                }
                return Err(e);
            }
        };

        if let Err(e) = tx.commit() {
            if !fs_moves.is_empty() {
                rollback_fs_moves(&fs_moves);
            }
            return Err(StoreError::Sql(e));
        }

        self.sync_xmp_sidecars_for_assets(&asset_ids);

        let mut folder_ids: Vec<String> = touched_folders.into_iter().collect();
        folder_ids.sort();

        Ok(UndoRedoResult {
            performed: true,
            direction,
            seq: Some(seq),
            op: Some(op_name),
            label: Some(label),
            touched_asset_ids: asset_ids,
            touched_folder_ids: folder_ids,
            workflow_changed,
            history,
        })
    }
}
