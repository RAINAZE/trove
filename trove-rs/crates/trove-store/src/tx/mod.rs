//! ACID single-transaction batch write APIs with atomic Undo/Redo log capture.
//!
//! Every mutating API runs inside a single `IMMEDIATE` transaction, truncates any stale
//! redo history beyond `library_meta['undo_cursor']`, inserts symmetric `undo_ops_json`
//! and `redo_ops_json` into `undo_log`, and advances `undo_cursor`.

use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Component, Path, PathBuf};

use crate::compound::{split_rel_dir_and_stem, BundlePolicy, CompoundHint};
use crate::compound_reconcile::{
    promote_primary_if_needed_in_tx, reconcile_dirs_in_tx, CompoundReconcileReport,
};
use crate::inplace::{
    is_asset_package_dir, normalize_path_best_effort, prefix_sha1_8kb, sync_single_asset_fs_folder,
};
use crate::read::{
    map_asset_member_row, map_asset_row, map_domain_meta_row, map_folder_row, AssetAiMetaRow,
    AssetDomainMetaRow, AssetExifRow, AssetLinkRow, AssetMemberRow, AssetOcrRow, AssetPayloadRow,
    AssetRow, AssetTextChunkRow, AssetV3ExtRow, AutoTriageRuleRow, BundleSuppressionRow,
    ExclusiveFolderGroupRow, FolderRow, MoodboardNodeRow, MoodboardRow, SavedFilterRow,
    SmartFolderRow, StackRow, TagGroupRow, TagRow, ASSET_SELECT_COLS, DOMAIN_META_COLS,
    FOLDER_SELECT_COLS,
};
use crate::undo::{
    ensure_tag_id, ensure_tag_id_cached, get_undo_cursor, load_asset_aggregate, load_folder_row,
    load_moodboard_row, load_stack_row, query_history_state, replace_asset_folders,
    replace_asset_members, replace_asset_tags_cached, set_undo_cursor, write_asset_aggregate,
    write_asset_ai_meta, write_asset_domain_meta, write_asset_exif, write_asset_ocr,
    write_asset_payload, write_asset_v3_ext, write_folder_row, write_moodboard_row,
    write_stack_row, write_tag_group_row, AssetAggregate, HistoryState, UndoOp,
};
use crate::{
    move_path_no_overwrite_exdev, now_ms, path_is_inside, stat_dev_ino_mtime_ns, Store,
    StoreError, StoreMode, StoreResult,
};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use trove_types::{
    classify_ext_v3, classify_virtual_payload_kind, norm_ext, trait_bits, AssetRepresentation,
    AssetSubtype, CompoundKind,
};

/// Outcome of any ACID batch mutation in `trove-store`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MutationReport {
    pub seq: i64,
    pub op: String,
    pub label: String,
    pub touched_asset_ids: Vec<String>,
    pub touched_folder_ids: Vec<String>,
    pub history: HistoryState,
}

/// Input payload for `upsert_assets_batch`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetUpsert {
    pub asset: AssetRow,
    #[serde(default)]
    pub folder_ids: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub shadow_tags: Vec<String>,
    #[serde(default)]
    pub exif: Option<AssetExifRow>,
    #[serde(default)]
    pub ai_meta: Option<AssetAiMetaRow>,
    #[serde(default)]
    pub ocr: Option<AssetOcrRow>,
    #[serde(default)]
    pub person_ids: Vec<String>,
}

/// Partial update patch for `update_assets_batch`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetPatch {
    pub asset_id: String,
    pub name: Option<String>,
    pub star: Option<i64>,
    pub triage: Option<i64>,
    pub is_deleted: Option<bool>,
    pub deleted_at_ms: Option<Option<i64>>,
    pub is_missing: Option<bool>,
    pub url: Option<String>,
    pub annotation: Option<String>,
    pub ai_privacy: Option<i64>,
    pub folder_ids: Option<Vec<String>>,
    pub tags: Option<Vec<String>>,
    pub shadow_tags: Option<Vec<String>>,
}

/// Folder creation payload for `create_folders_batch`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderCreate {
    pub id: String,
    pub parent_id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub icon: String,
    #[serde(default)]
    pub icon_color: String,
    /// `"virtual"` or `"fs"` (defaults to `"virtual"`).
    #[serde(default = "default_folder_source")]
    pub source: String,
    #[serde(default)]
    pub fs_rel_dir: Option<String>,
    #[serde(default)]
    pub sort_order: i64,
    #[serde(default = "default_order_by")]
    pub order_by: String,
    #[serde(default = "default_true")]
    pub sort_increase: bool,
    #[serde(default = "default_true")]
    pub ai_indexing_allowed: bool,
    #[serde(default = "default_true")]
    pub mcp_visible: bool,
    #[serde(default)]
    pub cloud_ai_allowed: bool,
    #[serde(default)]
    pub blueprint_json: Option<String>,
    #[serde(default)]
    pub extra_json: Option<String>,
}

fn default_folder_source() -> String {
    "virtual".to_string()
}

fn default_order_by() -> String {
    "GLOBAL".to_string()
}

fn default_true() -> bool {
    true
}

/// Partial update patch for `update_folder`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderPatch {
    pub name: Option<String>,
    pub description: Option<String>,
    pub icon: Option<String>,
    pub icon_color: Option<String>,
    pub order_by: Option<String>,
    pub sort_increase: Option<bool>,
    pub sort_order: Option<i64>,
}

/// Privacy update payload for `set_folder_privacy`.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderPrivacyUpdate {
    pub ai_indexing_allowed: bool,
    pub mcp_visible: bool,
    pub cloud_ai_allowed: bool,
}

/// Supported tag mutations for `mutate_tags`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum TagMutation {
    AddToAssets {
        asset_ids: Vec<String>,
        tags: Vec<String>,
        #[serde(default)]
        is_shadow: bool,
    },
    RemoveFromAssets {
        asset_ids: Vec<String>,
        tags: Vec<String>,
        #[serde(default)]
        is_shadow: bool,
    },
    RenameTag {
        from: String,
        to: String,
    },
    MergeTags {
        sources: Vec<String>,
        target: String,
    },
    DeleteTag {
        name: String,
    },
    SetStarred {
        name: String,
        starred: bool,
    },
}

/// Supported v7 workflow & extended metadata mutations for `mutate_workflow`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum WorkflowMutation {
    UpsertStack(StackRow),
    DissolveStack {
        stack_id: String,
    },
    SetTagSynonym {
        alias: String,
        canonical: String,
    },
    RemoveTagSynonym {
        alias: String,
    },
    SetTagParents {
        child: String,
        parents: Vec<String>,
    },
    UpsertExclusiveFolderGroup(ExclusiveFolderGroupRow),
    DeleteExclusiveFolderGroup {
        group_id: String,
    },
    UpsertAutoTriageRule(AutoTriageRuleRow),
    DeleteAutoTriageRule {
        rule_id: String,
    },
    UpsertMoodboard(MoodboardRow),
    DeleteMoodboard {
        board_id: String,
    },
    SetFolderBlueprint {
        folder_id: String,
        blueprint_json: Option<String>,
    },
    UpsertSmartFolder(SmartFolderRow),
    DeleteSmartFolder {
        id: String,
    },
    UpsertSavedFilter(SavedFilterRow),
    DeleteSavedFilter {
        id: String,
    },
    UpsertTagGroup(TagGroupRow),
    DeleteTagGroup {
        id: String,
    },
    UpsertAssetExif(AssetExifRow),
    UpsertAssetAiMeta(AssetAiMetaRow),
    UpsertAssetOcr(AssetOcrRow),
}

/// Default maximum undo steps retained in `undo_log` (prevents unbounded SQLite bloat).
pub const DEFAULT_MAX_UNDO_STEPS: i64 = 200;
/// Default maximum cumulative serialized JSON bytes retained in `undo_log` (64 MiB).
pub const DEFAULT_MAX_UNDO_BYTES: i64 = 64 * 1024 * 1024;

pub(crate) fn prune_undo_log_in_tx(
    tx: &Transaction<'_>,
    max_steps: i64,
    max_bytes: i64,
) -> StoreResult<usize> {
    let cursor = get_undo_cursor(tx)?;
    let max_steps = max_steps.max(1);
    let max_bytes = max_bytes.max(64 * 1024);

    let mut rows_meta: Vec<(i64, i64)> = Vec::new();
    {
        let mut stmt = tx.prepare_cached(
            "SELECT seq, (LENGTH(undo_ops_json) + LENGTH(redo_ops_json)) FROM undo_log WHERE seq <= ?1 ORDER BY seq DESC",
        )?;
        let mut rows = stmt.query(params![cursor])?;
        while let Some(r) = rows.next()? {
            rows_meta.push((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?.max(0)));
        }
    }
    if rows_meta.len() <= 1 {
        return Ok(0);
    }

    let mut keep_count: i64 = 0;
    let mut keep_bytes: i64 = 0;
    let mut cutoff_seq: Option<i64> = None;
    for (idx, &(seq, sz)) in rows_meta.iter().enumerate() {
        // Always retain at least the most recent entry at the active cursor.
        if idx == 0 {
            keep_count = 1;
            keep_bytes = sz;
            continue;
        }
        if keep_count >= max_steps || keep_bytes.saturating_add(sz) > max_bytes {
            cutoff_seq = Some(seq);
            break;
        }
        keep_count += 1;
        keep_bytes = keep_bytes.saturating_add(sz);
    }

    if let Some(max_drop_seq) = cutoff_seq {
        let deleted = tx.execute("DELETE FROM undo_log WHERE seq <= ?1", params![max_drop_seq])?;
        Ok(deleted)
    } else {
        Ok(0)
    }
}

fn commit_undo_log_entry(
    tx: &Transaction<'_>,
    op: &str,
    label: &str,
    undo_ops: &[UndoOp],
    redo_ops: &[UndoOp],
    now: i64,
) -> StoreResult<(i64, HistoryState)> {
    let cursor = get_undo_cursor(tx)?;
    tx.execute("DELETE FROM undo_log WHERE seq > ?1", params![cursor])?;
    let undo_json = serde_json::to_string(undo_ops)?;
    let redo_json = serde_json::to_string(redo_ops)?;
    tx.execute(
        "INSERT INTO undo_log (op, label, created_at_ms, undo_ops_json, redo_ops_json, fs_state)
         VALUES (?1, ?2, ?3, ?4, ?5, 'committed')",
        params![op, label, now, undo_json, redo_json],
    )?;
    let seq = tx.last_insert_rowid();
    set_undo_cursor(tx, seq, now)?;
    let max_steps: i64 = tx
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'undo_max_steps'",
            [],
            |r| r.get::<_, String>(0),
        )
        .optional()?
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(DEFAULT_MAX_UNDO_STEPS);
    let max_bytes: i64 = tx
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'undo_max_bytes'",
            [],
            |r| r.get::<_, String>(0),
        )
        .optional()?
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(DEFAULT_MAX_UNDO_BYTES);
    let _ = prune_undo_log_in_tx(tx, max_steps, max_bytes)?;
    let history = query_history_state(tx)?;
    Ok((seq, history))
}

fn load_tag_row_by_lower(tx: &Transaction<'_>, low: &str) -> StoreResult<Option<TagRow>> {
    Ok(tx
        .query_row(
            "SELECT id, name, name_lower, is_starred, in_history, color, updated_at_ms
             FROM tags WHERE name_lower = ?1",
            params![low],
            |r| {
                Ok(TagRow {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    name_lower: r.get(2)?,
                    is_starred: r.get::<_, i64>(3)? != 0,
                    in_history: r.get::<_, i64>(4)? != 0,
                    color: r.get(5)?,
                    updated_at_ms: r.get(6)?,
                })
            },
        )
        .optional()?)
}

impl AssetUpsert {
    fn to_aggregate(&self) -> AssetAggregate {
        AssetAggregate {
            asset: self.asset.clone(),
            folder_ids: self.folder_ids.clone(),
            tags: self.tags.clone(),
            shadow_tags: self.shadow_tags.clone(),
            exif: self.exif.clone(),
            ai_meta: self.ai_meta.clone(),
            ocr: self.ocr.clone(),
            person_ids: self.person_ids.clone(),
            v2_ext: None,
            v3_ext: None,
            payload: None,
            members: Vec::new(),
            quality: None,
            ai_enrichment: None,
            video_keyframes: Vec::new(),
            audio_waveform: None,
            domain_meta: None,
            text_chunks: Vec::new(),
            links: Vec::new(),
        }
    }
}

impl FolderCreate {
    fn to_row(&self, now: i64) -> FolderRow {
        FolderRow {
            id: self.id.clone(),
            parent_id: self.parent_id.clone(),
            name: self.name.clone(),
            description: self.description.clone(),
            icon: self.icon.clone(),
            icon_color: self.icon_color.clone(),
            source: self.source.clone(),
            fs_rel_dir: self.fs_rel_dir.clone(),
            sort_order: self.sort_order,
            order_by: self.order_by.clone(),
            sort_increase: self.sort_increase,
            password_hash: String::new(),
            password_tips: String::new(),
            ai_indexing_allowed: self.ai_indexing_allowed,
            mcp_visible: self.mcp_visible,
            cloud_ai_allowed: self.cloud_ai_allowed,
            blueprint_json: self.blueprint_json.clone(),
            created_at_ms: now,
            updated_at_ms: now,
            extra_json: self.extra_json.clone(),
        }
    }
}

struct UndoTxOutcome<T = ()> {
    value: T,
    op: &'static str,
    undo_ops: Vec<UndoOp>,
    redo_ops: Vec<UndoOp>,
    touched_assets: Vec<String>,
    touched_folders: Vec<String>,
    sync_fts: bool,
    sync_xmp: bool,
    maybe_ensure_fts: bool,
    record_undo: bool,
}

impl<T> UndoTxOutcome<T> {
    fn new(
        value: T,
        op: &'static str,
        undo_ops: Vec<UndoOp>,
        redo_ops: Vec<UndoOp>,
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> Self {
        Self {
            value,
            op,
            undo_ops,
            redo_ops,
            touched_assets,
            touched_folders,
            sync_fts: false,
            sync_xmp: false,
            maybe_ensure_fts: false,
            record_undo: true,
        }
    }

    fn with_fts(mut self) -> Self {
        self.sync_fts = true;
        self
    }

    fn with_xmp(mut self) -> Self {
        self.sync_xmp = true;
        self
    }

    fn with_maybe_ensure_fts(mut self) -> Self {
        self.maybe_ensure_fts = true;
        self
    }

    fn with_record_undo(mut self, record: bool) -> Self {
        self.record_undo = record;
        self
    }
}

fn asset_exists(conn: &Connection, asset_id: &str) -> StoreResult<bool> {
    Ok(conn
        .prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?
        .query_row(params![asset_id], |_| Ok(true))
        .optional()?
        .unwrap_or(false))
}

fn load_domain_meta_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
) -> StoreResult<Option<AssetDomainMetaRow>> {
    let sql = format!("SELECT {DOMAIN_META_COLS} FROM asset_domain_meta WHERE asset_id = ?1");
    Ok(tx
        .prepare_cached(&sql)?
        .query_row(params![asset_id], map_domain_meta_row)
        .optional()?)
}

fn kv_set_json(
    conn: &Connection,
    section: &str,
    key: &str,
    val_json: &str,
    now: i64,
) -> StoreResult<()> {
    conn.prepare_cached(
        "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(section, key) DO UPDATE SET
            value_json = excluded.value_json,
            updated_at_ms = excluded.updated_at_ms",
    )?
    .execute(params![section, key, val_json, now])?;
    Ok(())
}

fn kv_delete_key(conn: &Connection, section: &str, key: &str) -> StoreResult<()> {
    conn.prepare_cached("DELETE FROM workflow_kv WHERE section = ?1 AND key = ?2")?
        .execute(params![section, key])?;
    Ok(())
}

macro_rules! commit_store_tx {
    ($self:expr, $tx:expr, $now:expr) => {{
        let __ts = $now;
        Store::record_last_writer_in_tx(
            &$tx,
            $self.device_id.as_deref(),
            $self.device_host.as_deref(),
            __ts,
        )?;
        $tx.commit()?;
        $self.note_local_write_committed(__ts);
    }};
}


pub(crate) mod assets;
pub(crate) mod graph;
pub(crate) mod sync;
pub(crate) mod taxonomy;
pub(crate) mod workflow;

pub use graph::{
    AssetAppearances, AssetLinkAppearance, AssetMoodboardAppearance, AssetPreservationRow,
    AssetRefRow, AssetTrailAppearance, MoodboardEdgeMigrateReport, MoodboardEdgeRow,
    MoodboardEdgeUpsertResult, PreservationFormatRiskEntry, PreservationScrubInput,
    PreservationScrubReport, PreservationSummary, PreservationTierStats, TrailStepPatch,
    TrailStepRow, TrailStepTreeNode, VisualTrailDetail, VisualTrailRow, VisualTrailSummary,
};
pub use sync::{
    format_hlc_b32, hlc_b32_to_ts_ms, next_hlc_b32, SyncTombstoneRow,
};
pub use taxonomy::topo_sort_folders;

impl Store {
    fn run_tx<T>(
        &mut self,
        f: impl FnOnce(&Transaction<'_>, i64) -> StoreResult<T>,
    ) -> StoreResult<T> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let val = f(&tx, now)?;
        commit_store_tx!(self, tx, now);
        Ok(val)
    }

    fn run_undo_tx<T>(
        &mut self,
        label: &str,
        f: impl FnOnce(&Transaction<'_>, i64) -> StoreResult<UndoTxOutcome<T>>,
    ) -> StoreResult<(T, MutationReport)> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let out = f(&tx, now)?;
        if out.sync_fts && !out.touched_assets.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &out.touched_assets)?;
        }
        let (seq, history) = if out.record_undo {
            commit_undo_log_entry(&tx, out.op, label, &out.undo_ops, &out.redo_ops, now)?
        } else {
            (0, query_history_state(&tx)?)
        };
        commit_store_tx!(self, tx, now);
        if out.sync_xmp && !out.touched_assets.is_empty() {
            self.sync_xmp_sidecars_for_assets(&out.touched_assets);
        }
        if out.maybe_ensure_fts {
            let _ = self.maybe_ensure_fts_index();
        }
        Ok((
            out.value,
            MutationReport {
                seq,
                op: out.op.to_string(),
                label: label.to_string(),
                touched_asset_ids: out.touched_assets,
                touched_folder_ids: out.touched_folders,
                history,
            },
        ))
    }

    fn run_undo_report(
        &mut self,
        label: &str,
        f: impl FnOnce(&Transaction<'_>, i64) -> StoreResult<UndoTxOutcome<()>>,
    ) -> StoreResult<MutationReport> {
        self.run_undo_tx(label, f).map(|((), r)| r)
    }

    fn no_undo_report(
        &self,
        op: &str,
        label: &str,
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> StoreResult<MutationReport> {
        Ok(MutationReport {
            seq: 0,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history: self.history_state()?,
        })
    }


    /// Commit a pre-assembled Undo/Redo log entry (e.g., unifying folder creation + chunked imports).
    pub fn commit_custom_undo_entry(
        &mut self,
        op: &str,
        label: &str,
        undo_ops: &[UndoOp],
        redo_ops: &[UndoOp],
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> StoreResult<MutationReport> {
        let (seq, history) = self.run_tx(|tx, now| {
            commit_undo_log_entry(tx, op, label, undo_ops, redo_ops, now)
        })?;
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history,
        })
    }
}

/// Hard ceiling (2 MiB) for inline Virtual payloads in `asset_payloads`.
pub const MAX_VIRTUAL_PAYLOAD_BYTES: usize = 2 * 1024 * 1024;

/// Creation input for `Store::create_virtual_asset`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VirtualAssetCreate {
    #[serde(default)]
    pub id: Option<String>,
    pub payload_kind: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub ext: Option<String>,
    #[serde(default)]
    pub mime: Option<String>,
    #[serde(default)]
    pub schema_version: Option<i64>,
    #[serde(default)]
    pub body_text: String,
    #[serde(default)]
    pub body_json: Option<String>,
    #[serde(default)]
    pub preview_text: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub annotation: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub folder_ids: Vec<String>,
    #[serde(default)]
    pub star: Option<i64>,
    #[serde(default)]
    pub dominant_rgb: Option<i64>,
    #[serde(default)]
    pub palettes_json: Option<String>,
    #[serde(default)]
    pub thumb_rel_path: Option<String>,
    #[serde(default)]
    pub width: Option<f64>,
    #[serde(default)]
    pub height: Option<f64>,
    #[serde(default)]
    pub code_lang: Option<String>,
    #[serde(default)]
    pub domain: Option<u8>,
    #[serde(default)]
    pub extra_traits: u64,
    #[serde(default)]
    pub ai_privacy: Option<i64>,
}

/// Patch input for `Store::update_virtual_asset`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VirtualAssetUpdate {
    pub asset_id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub body_text: Option<String>,
    #[serde(default)]
    pub body_json: Option<Option<String>>,
    #[serde(default)]
    pub preview_text: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub annotation: Option<String>,
    #[serde(default)]
    pub dominant_rgb: Option<Option<i64>>,
    #[serde(default)]
    pub palettes_json: Option<Option<String>>,
    #[serde(default)]
    pub thumb_rel_path: Option<Option<String>>,
    #[serde(default)]
    pub code_lang: Option<String>,
}


/// Outcome summary of `Store::reconcile_aigc_links` / `mutate("aigc_links.reconcile")`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AigcLinksReconcileReport {
    pub created: usize,
    pub skipped: usize,
}



fn require_str(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> StoreResult<String> {
    for k in keys {
        if let Some(s) = obj
            .get(*k)
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Ok(s.to_string());
        }
    }
    Err(StoreError::InvalidArgument(format!(
        "missing required string field (one of: {})",
        keys.join(", ")
    )))
}

fn extract_id_list(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Vec<String> {
    for k in keys {
        match obj.get(*k) {
            Some(Value::Array(arr)) => {
                return arr
                    .iter()
                    .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string))
                    .collect();
            }
            Some(Value::String(s)) => {
                let t = s.trim();
                if !t.is_empty() {
                    return vec![t.to_string()];
                }
            }
            _ => {}
        }
    }
    Vec::new()
}

fn sanitize_relative_asset_path(raw: &str) -> StoreResult<String> {
    let clean_slashes = raw.trim().replace('\\', "/");
    let mut parts: Vec<String> = Vec::new();
    for comp in Path::new(&clean_slashes).components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if !s.is_empty() {
                    parts.push(s.into_owned());
                }
            }
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(StoreError::InvalidArgument(format!(
                    "invalid relative asset path: {raw}"
                )));
            }
        }
    }
    if parts.is_empty() {
        return Err(StoreError::InvalidArgument(format!(
            "empty relative asset path: {raw}"
        )));
    }
    Ok(parts.join("/"))
}

fn resolve_asset_base_dir_in_tx(
    tx: &Transaction<'_>,
    mode: StoreMode,
    root_dir: &Path,
    root_id: &str,
) -> StoreResult<PathBuf> {
    if mode == StoreMode::Managed || root_id == "managed" {
        return Ok(root_dir.join("media"));
    }
    let abs: Option<String> = tx
        .query_row(
            "SELECT abs_path FROM in_place_roots WHERE root_id = ?1",
            params![root_id],
            |r| r.get(0),
        )
        .optional()?;
    Ok(abs.map(PathBuf::from).unwrap_or_else(|| root_dir.to_path_buf()))
}

fn gen_unique_folder_id(used: &HashSet<String>) -> String {
    use rand::Rng;
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let mut rng = rand::thread_rng();
    loop {
        let mut s = String::with_capacity(13);
        for _ in 0..13 {
            s.push(ALPHABET[rng.gen_range(0..ALPHABET.len())] as char);
        }
        if !used.contains(&s) {
            return s;
        }
    }
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::read::{MoodboardNodeRow, propagate_folder_privacy};
    use crate::{managed_media_rel_path, probe_library, LibraryKind, StoreMode};
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(tag: &str) -> PathBuf {
        let n = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_store_test_{}_{}_{}",
            tag,
            std::process::id(),
            n
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_asset(id: &str, name: &str, ext: &str, ts: i64) -> AssetRow {
        AssetRow {
            id: id.to_string(),
            root_id: "managed".to_string(),
            rel_path: managed_media_rel_path(id, name, ext),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.to_string(),
            ext: ext.to_string(),
            mime: Some("image/png".to_string()),
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 123_456,
            duration_sec: None,
            btime_ms: ts,
            mtime_ms: ts,
            file_mtime_ns: 0,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: Some(0x00112233),
            palettes_json: Some(r#"[{"color":[17,34,51],"ratio":100}]"#.to_string()),
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        }
    }

    fn make_folder(id: &str, parent_id: Option<&str>, name: &str) -> FolderCreate {
        FolderCreate {
            id: id.to_string(),
            parent_id: parent_id.map(str::to_string),
            name: name.to_string(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "virtual".to_string(),
            fs_rel_dir: None,
            sort_order: 0,
            order_by: "GLOBAL".to_string(),
            sort_increase: true,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        }
    }

    #[test]
    fn create_open_managed_pragmas_no_fts_and_probe() {
        let base = temp_dir("create_managed");
        let lib_path = base.join("Studio.trovelib");

        let store = Store::create_managed(&lib_path, "Studio").unwrap();
        assert_eq!(store.mode(), StoreMode::Managed);
        assert!(store.library_id().starts_with("trv_"));
        assert_eq!(store.library_id().len(), 36);
        assert!(lib_path.join("manifest.json").is_file());
        assert!(lib_path.join("catalog.sqlite").is_file());
        assert!(lib_path.join("media").is_dir());
        assert!(lib_path.join("attachments").is_dir());
        assert!(lib_path.join(".stignore").is_file());

        // Verify mandatory PRAGMAs
        let jm: String = store
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        let sync: i64 = store
            .conn()
            .query_row("PRAGMA synchronous", [], |r| r.get(0))
            .unwrap();
        let fullfsync: i64 = store
            .conn()
            .query_row("PRAGMA fullfsync", [], |r| r.get(0))
            .unwrap();
        let ckpt_fullfsync: i64 = store
            .conn()
            .query_row("PRAGMA checkpoint_fullfsync", [], |r| r.get(0))
            .unwrap();
        let busy: i64 = store
            .conn()
            .query_row("PRAGMA busy_timeout", [], |r| r.get(0))
            .unwrap();
        let fk: i64 = store
            .conn()
            .query_row("PRAGMA foreign_keys", [], |r| r.get(0))
            .unwrap();
        let uv: i32 = store
            .conn()
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();

        assert_eq!(jm.to_ascii_lowercase(), "wal");
        assert_eq!(sync, 1); // NORMAL
        assert_eq!(fullfsync, 0); // OFF
        assert_eq!(ckpt_fullfsync, 0); // OFF
        assert_eq!(busy, 5000);
        assert_eq!(fk, 1);
        assert_eq!(uv, crate::SCHEMA_VERSION);

        // Hard rule: M1-M3 MUST NOT create `fts_assets` virtual table!
        let fts_count: i64 = store
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE name = 'fts_assets'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(fts_count, 0, "fts_assets must not exist in M1-M3");

        let lib_id = store.library_id().to_string();
        drop(store);

        // Reopen and verify library_id + probe_library
        let reopened = Store::open_managed(&lib_path).unwrap();
        assert_eq!(reopened.library_id(), lib_id);
        assert_eq!(reopened.name(), "Studio");

        let probe = probe_library(&lib_path, None);
        assert_eq!(probe.library_kind, LibraryKind::TroveManaged);
        assert_eq!(probe.library_id.as_deref(), Some(lib_id.as_str()));
        assert_eq!(probe.name.as_deref(), Some("Studio"));
        assert!(!probe.has_sync_conflict);

        // Probe Eagle legacy & plain dir
        let eagle_dir = base.join("Old.library");
        fs::create_dir_all(eagle_dir.join("images")).unwrap();
        fs::write(eagle_dir.join("metadata.json"), r#"{"name":"Legacy"}"#).unwrap();
        let eagle_probe = probe_library(&eagle_dir, None);
        assert_eq!(eagle_probe.library_kind, LibraryKind::EagleLegacy);
        assert_eq!(eagle_probe.name.as_deref(), Some("Legacy"));

        let plain = base.join("PlainFolder");
        fs::create_dir_all(&plain).unwrap();
        let plain_probe = probe_library(&plain, None);
        assert_eq!(plain_probe.library_kind, LibraryKind::PlainDir);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn physical_folder_lookup_distinguishes_self_from_recursive_scope() {
        let base = temp_dir("catalog_folders");
        let mut store = Store::create_managed(&base.join("Folders.trovelib"), "Folders").unwrap();
        let mut physical = make_folder("disk", Some("child"), "Photos");
        physical.source = "fs".into();
        physical.fs_rel_dir = Some("Photos".into());
        store.create_folders_batch(&[
            make_folder("root", None, "Root"),
            make_folder("child", Some("root"), "Child"),
            physical,
            make_folder("sibling", Some("root"), "Sibling"),
        ], "folders").unwrap();
        assert!(store.physical_folder_in_scope("root", false).unwrap().is_none());
        assert!(store.physical_folder_in_scope("sibling", true).unwrap().is_none());
        let expected = Some(("disk".to_string(), "Photos".to_string()));
        assert_eq!(store.physical_folder_in_scope("disk", false).unwrap(), expected);
        assert_eq!(store.physical_folder_in_scope("root", true).unwrap(), expected);
        drop(store);
        fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn batch_write_500_assets_and_undo_redo_roundtrip() {
        let base = temp_dir("batch_500");
        let lib_path = base.join("Batch.trovelib");
        let mut store = Store::create_managed(&lib_path, "Batch").unwrap();

        // Create a folder first
        store
            .create_folders_batch(&[make_folder("fld_1", None, "Imports")], "创建文件夹")
            .unwrap();

        // Batch upsert 500 assets in one transaction
        let mut items = Vec::with_capacity(500);
        for i in 0..500 {
            let id = format!("AST_{i:04}");
            let mut a = make_asset(&id, &format!("shot_{i}"), "png", 1_700_000_000_000 + i);
            a.star = (i % 6) as i64;
            items.push(AssetUpsert {
                asset: a,
                folder_ids: vec!["fld_1".to_string()],
                tags: vec!["batch".to_string(), format!("g{}", i % 5)],
                shadow_tags: if i % 10 == 0 {
                    vec!["auto_shadow".to_string()]
                } else {
                    Vec::new()
                },
                exif: Some(AssetExifRow {
                    asset_id: id.clone(),
                    camera: Some("Sony ILCE-7M4".to_string()),
                    lens: Some("FE 35mm F1.4 GM".to_string()),
                    iso: Some(400.0),
                    aperture: Some(1.4),
                    focal_length: Some(35.0),
                    shutter_sec: Some(0.004),
                    taken_at_ms: Some(1_700_000_000_000),
                    orientation: Some(1),
                    color_space: Some("sRGB".to_string()),
                    gps_lat: None,
                    gps_lon: None,
                    raw_exif_json: None,
                }),
                ai_meta: None,
                ocr: None,
                person_ids: Vec::new(),
            });
        }
        let ins_rep = store.upsert_assets_batch(&items, "导入 500 个素材").unwrap();
        assert_eq!(ins_rep.touched_asset_ids.len(), 500);
        assert!(ins_rep.history.can_undo);
        assert!(!ins_rep.history.can_redo);
        assert_eq!(ins_rep.history.undo_label.as_deref(), Some("导入 500 个素材"));

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.assets.len(), 500);
        assert_eq!(proj.asset_exif.len(), 500);
        assert_eq!(proj.asset_shadow_tags.len(), 50);

        store.ensure_fts_index().unwrap();
        let hits = |s: &Store, term: &str| s.fts_search_ids(&[term]).unwrap().unwrap().len();
        assert_eq!(hits(&store, "batch"), 500);
        // Batch update 500 assets (star=5, triage=1)
        let patches: Vec<AssetPatch> = (0..500)
            .map(|i| AssetPatch {
                asset_id: format!("AST_{i:04}"),
                star: Some(5),
                triage: Some(1),
                annotation: Some("selected".to_string()),
                ..Default::default()
            })
            .collect();
        let upd_rep = store.update_assets_batch(&patches, "批量精选 500 条").unwrap();
        assert_eq!(upd_rep.touched_asset_ids.len(), 500);
        assert_eq!(hits(&store, "selected"), 500);

        let proj2 = store.load_projection().unwrap();
        assert!(proj2.assets.iter().all(|a| a.star == 5 && a.triage == 1 && a.annotation == "selected"));

        // Undo batch update -> restores original stars & triage=0
        let u1 = store.undo().unwrap();
        assert!(u1.performed);
        assert_eq!(u1.touched_asset_ids.len(), 500);
        assert!(u1.history.can_undo);
        assert!(u1.history.can_redo);
        assert_eq!(u1.history.redo_label.as_deref(), Some("批量精选 500 条"));

        assert_eq!(hits(&store, "selected"), 0);
        assert_eq!(hits(&store, "batch"), 500);
        let proj_after_u1 = store.load_projection().unwrap();
        assert!(proj_after_u1.assets.iter().all(|a| a.triage == 0 && a.annotation.is_empty()));
        assert!(proj_after_u1.assets.iter().any(|a| a.star == 0));

        // Redo batch update -> restores star=5, triage=1
        let r1 = store.redo().unwrap();
        assert!(r1.performed);
        assert_eq!(r1.touched_asset_ids.len(), 500);
        assert!(!r1.history.can_redo);
        assert_eq!(hits(&store, "selected"), 500);
        let proj_after_r1 = store.load_projection().unwrap();
        assert!(proj_after_r1.assets.iter().all(|a| a.star == 5 && a.triage == 1));

        // Undo twice (back to 0 assets), then redo once (back to 500 assets), then new edit clears redo branch
        store.undo().unwrap(); // undo update
        store.undo().unwrap(); // undo insert 500
        assert_eq!(hits(&store, "batch"), 0);
        assert_eq!(store.load_projection().unwrap().assets.len(), 0);
        store.redo().unwrap(); // redo insert 500
        assert_eq!(hits(&store, "batch"), 500);
        assert_eq!(store.load_projection().unwrap().assets.len(), 500);
        assert!(store.history_state().unwrap().can_redo);

        // New edit truncates redo branch
        let p_one = vec![AssetPatch {
            asset_id: "AST_0000".to_string(),
            star: Some(4),
            shadow_tags: Some(vec!["changedshadow".to_string()]),
            ..Default::default()
        }];
        let branch_rep = store.update_assets_batch(&p_one, "修改单条评分").unwrap();
        assert!(!branch_rep.history.can_redo);
        assert_eq!(branch_rep.history.undo_label.as_deref(), Some("修改单条评分"));
        assert_eq!(hits(&store, "changedshadow"), 1);
        store.undo().unwrap();
        assert_eq!(hits(&store, "changedshadow"), 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn folder_privacy_inheritance_and_folder_delete_undo_redo() {
        let base = temp_dir("privacy_folders");
        let lib_path = base.join("Privacy.trovelib");
        let mut store = Store::create_managed(&lib_path, "Privacy").unwrap();

        store
            .create_folders_batch(
                &[
                    make_folder("f_root", None, "Client NDA"),
                    make_folder("f_child", Some("f_root"), "Concepts"),
                    make_folder("f_grand", Some("f_child"), "Final"),
                ],
                "创建层级目录",
            )
            .unwrap();

        store
            .upsert_assets_batch(
                &[AssetUpsert {
                    asset: make_asset("A1", "secret", "png", 1000),
                    folder_ids: vec!["f_grand".to_string()],
                    tags: vec!["nda".to_string()],
                    shadow_tags: Vec::new(),
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: Vec::new(),
                }],
                "导入",
            )
            .unwrap();

        // Restrict root folder privacy -> must propagate fail-closed to child & grandchild
        store
            .set_folder_privacy(
                "f_root",
                FolderPrivacyUpdate {
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                },
                "设为隐私文件夹",
            )
            .unwrap();

        let eff = store.compute_effective_folder_privacy().unwrap();
        assert!(!eff["f_root"].ai_indexing_allowed);
        assert!(!eff["f_root"].mcp_visible);
        assert!(!eff["f_child"].ai_indexing_allowed);
        assert!(!eff["f_child"].mcp_visible);
        assert!(!eff["f_grand"].ai_indexing_allowed);
        assert!(!eff["f_grand"].mcp_visible);

        // Undo privacy change
        store.undo().unwrap();
        let eff_after_undo = store.compute_effective_folder_privacy().unwrap();
        assert!(eff_after_undo["f_grand"].ai_indexing_allowed);
        assert!(eff_after_undo["f_grand"].mcp_visible);

        // Redo privacy change
        store.redo().unwrap();
        let eff_after_redo = store.compute_effective_folder_privacy().unwrap();
        assert!(!eff_after_redo["f_grand"].mcp_visible);

        // Also check pure helper
        let proj = store.load_projection().unwrap();
        assert_eq!(propagate_folder_privacy(&proj.folders), eff_after_redo);

        // Delete middle + grandchild folders, verify asset_folders & hierarchy restore on Undo!
        store
            .delete_folders(&["f_child".to_string(), "f_grand".to_string()], "删除子目录")
            .unwrap();
        let p_del = store.load_projection().unwrap();
        assert_eq!(p_del.folders.len(), 1);
        assert!(p_del.asset_folders.get("A1").is_none());

        store.undo().unwrap();
        let p_restored = store.load_projection().unwrap();
        assert_eq!(p_restored.folders.len(), 3);
        assert_eq!(
            p_restored.asset_folders.get("A1").unwrap(),
            &vec!["f_grand".to_string()]
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn workflow_crud_tags_fs_move_checkpoint_and_sync_safe() {
        let base = temp_dir("workflow_all");
        let lib_path = base.join("Full.trovelib");
        let mut store = Store::create_managed(&lib_path, "Full").unwrap();

        store
            .create_folders_batch(&[make_folder("F1", None, "Board")], "建夹")
            .unwrap();
        let a1 = make_asset("A1", "hero", "png", 1000);
        let a2 = make_asset("A2", "alt", "png", 1001);
        // Create real backing file for A1 so we can test FsMove Undo/Redo!
        let a1_file = lib_path.join("media").join(&a1.rel_path);
        fs::create_dir_all(a1_file.parent().unwrap()).unwrap();
        fs::write(&a1_file, b"png-bytes").unwrap();

        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: a1.clone(),
                        folder_ids: vec!["F1".to_string()],
                        tags: vec!["UI".to_string()],
                        shadow_tags: Vec::new(),
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: Vec::new(),
                    },
                    AssetUpsert {
                        asset: a2,
                        folder_ids: vec!["F1".to_string()],
                        tags: vec!["UX".to_string()],
                        shadow_tags: Vec::new(),
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: Vec::new(),
                    },
                ],
                "导入两条",
            )
            .unwrap();

        // 1. Tag mutations: rename + star + undo/redo
        store
            .mutate_tags(
                &TagMutation::RenameTag {
                    from: "UI".to_string(),
                    to: "Interface".to_string(),
                },
                "重命名标签",
            )
            .unwrap();
        let p = store.load_projection().unwrap();
        assert_eq!(p.asset_tags["A1"], vec!["Interface".to_string()]);
        store.undo().unwrap();
        assert_eq!(store.load_projection().unwrap().asset_tags["A1"], vec!["UI".to_string()]);
        store.redo().unwrap();
        assert_eq!(
            store.load_projection().unwrap().asset_tags["A1"],
            vec!["Interface".to_string()]
        );

        // 2. Workflow CRUD: Stack, TagSynonym, TagParents, ExclusiveGroup, AutoTriageRule, Moodboard, Blueprint, SmartFolder, SavedFilter, TagGroup, AI Meta, OCR
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertStack(StackRow {
                    id: "stk_1".to_string(),
                    name: "Hero Variants".to_string(),
                    lead_asset_id: "A1".to_string(),
                    created_at_ms: 2000,
                    member_ids: vec!["A1".to_string(), "A2".to_string()],
                }),
                "创建叠放",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::SetTagSynonym {
                    alias: "iface".to_string(),
                    canonical: "Interface".to_string(),
                },
                "设同义词",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::SetTagParents {
                    child: "Interface".to_string(),
                    parents: vec!["Design".to_string()],
                },
                "设父标签",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertExclusiveFolderGroup(ExclusiveFolderGroupRow {
                    id: "ex_1".to_string(),
                    name: "Status".to_string(),
                    folder_ids_json: r#"["F1"]"#.to_string(),
                }),
                "设互斥组",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertAutoTriageRule(AutoTriageRuleRow {
                    id: "rule_1".to_string(),
                    name: "HighRes".to_string(),
                    enabled: true,
                    rule_json: r#"{"minWidth":1920}"#.to_string(),
                    sort_order: 0,
                }),
                "设自动规则",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertMoodboard(MoodboardRow {
                    id: "mb_1".to_string(),
                    name: "Vision Board".to_string(),
                    canvas_state_json: Some(r#"{"zoom":1.0}"#.to_string()),
                    updated_at_ms: 3000,
                    nodes: vec![MoodboardNodeRow {
                        id: "n_1".to_string(),
                        board_id: "mb_1".to_string(),
                        asset_id: "A1".to_string(),
                        x: 10.0,
                        y: 20.0,
                        w: 300.0,
                        h: 200.0,
                        z_index: 1,
                        note: "hero".to_string(),
                        rotation: 0.0,
                        locked: false,
                        kind: "asset".to_string(),
                        meta_json: None,
                    }],
                }),
                "保存情绪板",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::SetFolderBlueprint {
                    folder_id: "F1".to_string(),
                    blueprint_json: Some(r#"{"autoStar":4}"#.to_string()),
                },
                "设文件夹蓝图",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertSmartFolder(SmartFolderRow {
                    id: "sf_1".to_string(),
                    parent_id: None,
                    name: "5 Stars".to_string(),
                    icon: String::new(),
                    icon_color: String::new(),
                    description: String::new(),
                    conditions_json: r#"[{"rules":[{"property":"star","method":"equal","value":5}]}]"#.to_string(),
                    sort_order: 0,
                    updated_at_ms: 3001,
                }),
                "新建智能文件夹",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertSavedFilter(SavedFilterRow {
                    id: "flt_1".to_string(),
                    name: "Recent PNG".to_string(),
                    rule_json: r#"{"ext":"png"}"#.to_string(),
                    sort_order: 0,
                    updated_at_ms: 3002,
                }),
                "保存筛选",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertTagGroup(TagGroupRow {
                    id: "tg_1".to_string(),
                    name: "Design System".to_string(),
                    color: Some("#3366ff".to_string()),
                    description: None,
                    sort_order: 0,
                    members_lower: vec!["interface".to_string(), "ux".to_string()],
                }),
                "建标签组",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertAssetAiMeta(AssetAiMetaRow {
                    asset_id: "A1".to_string(),
                    generator: Some("comfyui".to_string()),
                    prompt: "minimalist industrial design".to_string(),
                    negative_prompt: "blur".to_string(),
                    model_name: Some("flux1-dev".to_string()),
                    model_hash: None,
                    sampler: Some("euler".to_string()),
                    scheduler: Some("simple".to_string()),
                    seed: Some("42".to_string()),
                    steps: Some(24),
                    cfg_scale: Some(3.5),
                    loras_json: Some(r#"["lighting_v1"]"#.to_string()),
                    workflow_json: Some(r#"{"nodes":[]}"#.to_string()),
                    raw_params_text: None,
                }),
                "写入 AI 元数据",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertAssetOcr(AssetOcrRow {
                    asset_id: "A1".to_string(),
                    text: "HELLO TROVE".to_string(),
                    empty_stamp: None,
                    lang: Some("en".to_string()),
                    updated_at_ms: 3005,
                }),
                "写入 OCR",
            )
            .unwrap();

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.stacks.len(), 1);
        assert_eq!(proj.stacks[0].member_ids, vec!["A1", "A2"]);
        assert_eq!(proj.tag_synonyms.get("iface").map(String::as_str), Some("Interface"));
        assert_eq!(proj.tag_parents.get("interface").unwrap(), &vec!["Design".to_string()]);
        assert_eq!(proj.exclusive_folder_groups.len(), 1);
        assert_eq!(proj.auto_triage_rules.len(), 1);
        assert_eq!(proj.moodboards.len(), 1);
        assert_eq!(proj.moodboards[0].nodes.len(), 1);
        assert_eq!(proj.smart_folders.len(), 1);
        assert_eq!(proj.saved_filters.len(), 1);
        assert_eq!(proj.tag_groups.len(), 1);
        assert_eq!(proj.asset_ai_meta["A1"].model_name.as_deref(), Some("flux1-dev"));
        assert_eq!(proj.asset_ocr["A1"].text, "HELLO TROVE");
        assert_eq!(
            store.load_asset_ai_meta_full("A1").unwrap().unwrap().workflow_json.as_deref(),
            Some(r#"{"nodes":[]}"#)
        );

        // 3. FsMove + Undo + Redo restores backing file on disk!
        let moved_rel = "00/A1__hero_renamed.png";
        let moved_abs = lib_path.join("media").join(moved_rel);
        store
            .move_asset_file("A1", moved_rel, Some("hero_renamed"), "重命名文件")
            .unwrap();
        assert!(!a1_file.exists());
        assert!(moved_abs.is_file());

        store.undo().unwrap();
        assert!(a1_file.is_file());
        assert!(!moved_abs.exists());

        store.redo().unwrap();
        assert!(!a1_file.exists());
        assert!(moved_abs.is_file());

        // 4. Checkpoint + Sync-Safe mode toggle + snapshot_to
        let ck = store.checkpoint(true).unwrap();
        assert_eq!(ck.busy, 0);

        store.set_sync_safe_mode(true).unwrap();
        assert!(store.is_sync_safe_mode());
        let jm_del: String = store
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm_del.to_ascii_lowercase(), "delete");

        let snap_path = base.join("backup.sqlite");
        store.snapshot_to(&snap_path).unwrap();
        assert!(snap_path.is_file());

        // Reopen honors persisted sync_safe_mode=1
        drop(store);
        let reopened = Store::open_managed(&lib_path).unwrap();
        assert!(reopened.is_sync_safe_mode());
        let jm_reopen: String = reopened
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm_reopen.to_ascii_lowercase(), "delete");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn open_inplace_writes_zero_files_inside_user_root() {
        let base = temp_dir("inplace_zero_pollution");
        let user_root = base.join("Photos2026");
        fs::create_dir_all(&user_root).unwrap();
        fs::write(user_root.join("IMG_0001.jpg"), b"fake-jpg").unwrap();

        let state_db = base.join("state").join("inplace").join("test_id").join("catalog.sqlite");
        let store = Store::open_inplace(
            &state_db,
            &user_root,
            Some("Photos 2026"),
            Some(&["*.tmp".to_string()]),
            Some("off"),
        )
        .unwrap();

        assert_eq!(store.mode(), StoreMode::InPlace);
        assert!(state_db.is_file());

        // Zero private files written inside user_root!
        let entries: Vec<String> = fs::read_dir(&user_root)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(entries, vec!["IMG_0001.jpg".to_string()]);

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.in_place_roots.len(), 1);
        assert_eq!(proj.in_place_roots[0].xmp_mode, "off");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn phase1_font_families_activation_card_meta_and_reconcile_preview() {
        let base = temp_dir("p1_font_store");
        let lib_path = base.join("Fonts.trovelib");
        let mut store = Store::create_managed(&lib_path, "Fonts").unwrap();

        let mk_font = |id: &str, rel: &str, ext: &str| AssetUpsert {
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
                width: None,
                height: None,
                size_bytes: 1024,
                duration_sec: None,
                btime_ms: 1000,
                mtime_ms: 1000,
                file_mtime_ns: 0,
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
            folder_ids: Vec::new(),
            tags: Vec::new(),
            shadow_tags: Vec::new(),
            person_ids: Vec::new(),
            ocr: None,
            exif: None,
            ai_meta: None,
        };
        store
            .upsert_assets_batch(
                &[
                    mk_font("F1", "fonts/Inter-Regular.otf", "otf"),
                    mk_font("F2", "fonts/Inter-Bold.otf", "otf"),
                    mk_font("F3", "mono/JetBrainsMono.ttf", "ttf"),
                ],
                "seed fonts",
            )
            .unwrap();

        let axes_json = r#"[{"tag":"wght","min":100,"default":400,"max":900}]"#;
        for (id, fam, sub, cls, lic, cjk, axes, meta) in [
            ("F1", "Inter", "Regular", "sans", "SIL OFL-1.1", 1i64, axes_json, Some(r#"{"weightClass":400,"isItalic":false}"#)),
            ("F2", "Inter", "Bold", "sans", "SIL OFL-1.1", 1i64, axes_json, Some(r#"{"weightClass":700,"isItalic":false}"#)),
            ("F3", "JetBrains Mono", "Regular", "mono", "Apache-2.0", 0i64, r#"["wght"]"#, None),
        ] {
            store
                .upsert_asset_domain_meta(
                    &AssetDomainMetaRow {
                        asset_id: id.into(),
                        font_family: Some(fam.into()),
                        font_subfamily: Some(sub.into()),
                        font_style_cls: Some(cls.into()),
                        font_license: Some(lic.into()),
                        font_cjk_mask: cjk,
                        font_axes_json: Some(axes.into()),
                        meta_json: meta.map(str::to_string),
                        updated_at_ms: 1000,
                        ..Default::default()
                    },
                    "seed dm",
                )
                .unwrap();
        }

        // Preview reconcile detects 1 FontFamily bundle in "fonts" without mutating DB
        let targets = store.collect_reconcile_targets(None, None).unwrap();
        assert_eq!(targets.get("managed").unwrap().len(), 1);
        let hints = store.load_compound_exif_hints("managed").unwrap();
        let planned = store
            .preview_compound_reconcile("managed", targets.get("managed").unwrap(), &hints)
            .unwrap();
        assert_eq!(planned.len(), 1);
        assert_eq!(planned[0].compound_kind, CompoundKind::FontFamily);

        // Execute reconcile
        let rec_rep = store
            .reconcile_compound_dirs("managed", targets.get("managed").unwrap(), &hints)
            .unwrap();
        assert_eq!(rec_rep.bundles_formed, 1);
        assert_eq!(rec_rep.members_absorbed, 1);
        let primary_inter = planned[0].primary_asset_id.clone();

        // Batch card meta inputs returns member_count + member_roles + font_axes_json
        let batch = store
            .batch_load_card_meta_inputs(&[primary_inter.as_str(), "F3"], (1 << 0) | (1 << 4))
            .unwrap();
        let b_inter = batch.get(&primary_inter).unwrap();
        assert_eq!(b_inter.member_count, 2);
        assert!(!b_inter.member_roles.is_empty());
        assert_eq!(
            b_inter.domain_meta.as_ref().unwrap().font_family.as_deref(),
            Some("Inter")
        );
        assert!(b_inter.domain_meta.as_ref().unwrap().font_axes_json.is_some());

        // workflow_mutate_json("font.set_activated") + workflow_get_json("font_families")
        let mut_on = store
            .workflow_mutate_json(
                "font.set_activated",
                &json!({"assetId": primary_inter, "activated": true}).to_string(),
            )
            .unwrap();
        assert_eq!(mut_on.touched_asset_ids, vec![primary_inter.clone()]);

        let ff = store.workflow_get_json("font_families").unwrap();
        assert_eq!(ff["totalFamilies"], json!(2));
        assert_eq!(ff["activatedCount"], json!(1));
        let inter_entry = ff["fontFamilies"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["family"] == "Inter")
            .unwrap();
        assert_eq!(inter_entry["memberCount"], json!(2));
        assert_eq!(inter_entry["isActivated"], json!(true));
        assert_eq!(inter_entry["cjkMask"], json!(1));
        assert_eq!(inter_entry["commercialOk"], json!(true));
        assert_eq!(inter_entry["axes"], json!(["wght"]));

        // load_all_asset_domain_meta & load_asset_deltas_by_ids overlay fontActivated, while load_asset_domain_meta stays raw
        let all_dm = store.load_all_asset_domain_meta().unwrap();
        assert!(all_dm[&primary_inter]
            .meta_json
            .as_deref()
            .unwrap()
            .contains("\"fontActivated\":true"));
        let raw_dm = store.load_asset_domain_meta(&primary_inter).unwrap().unwrap();
        assert!(!raw_dm
            .meta_json
            .as_deref()
            .unwrap_or("")
            .contains("fontActivated"));

        let (deltas, _) = store.load_asset_deltas_by_ids(&[primary_inter.clone()]).unwrap();
        assert!(deltas[0]
            .domain_meta
            .as_ref()
            .unwrap()
            .meta_json
            .as_deref()
            .unwrap()
            .contains("\"fontActivated\":true"));

        // Clear activation -> delta clears fontActivated
        let mut_off = store
            .workflow_mutate_json("font.set_activated", r#"{"clearAll":true}"#)
            .unwrap();
        assert_eq!(mut_off.touched_asset_ids, vec![primary_inter.clone()]);
        let (deltas_off, _) = store.load_asset_deltas_by_ids(&[primary_inter.clone()]).unwrap();
        assert!(!deltas_off[0]
            .domain_meta
            .as_ref()
            .unwrap()
            .meta_json
            .as_deref()
            .unwrap_or("")
            .contains("fontActivated"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p0_2_move_refuses_distinct_inode_overwrite_exdev_fallback_and_quarantines_compound_members() {
        let base = temp_dir("p0_2_fs_move_quarantine");
        let lib_dir = base.join("SafeMove.trovelib");
        let mut store = Store::create_managed(&lib_dir, "SafeMove").unwrap();
        let now = now_ms();

        // 1. Seed asset A1 and backing file `01/a.jpg`
        let rel_a = "01/a.jpg";
        let rel_b = "01/b.jpg";
        let abs_a = lib_dir.join("media").join(rel_a);
        let abs_b = lib_dir.join("media").join(rel_b);
        fs::create_dir_all(abs_a.parent().unwrap()).unwrap();
        fs::write(&abs_a, b"ORIGINAL_A").unwrap();
        store
            .upsert_assets_batch(
                &[AssetUpsert {
                    asset: AssetRow {
                        id: "A1".into(),
                        root_id: "managed".into(),
                        rel_path: rel_a.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "a".into(),
                        ext: "jpg".into(),
                        mime: Some("image/jpeg".into()),
                        width: Some(100.0),
                        height: Some(100.0),
                        size_bytes: 10,
                        duration_sec: None,
                        btime_ms: now,
                        mtime_ms: now,
                        file_mtime_ns: 0,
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
                }],
                "seed A1",
            )
            .unwrap();

        // Move A1 from a.jpg -> b.jpg
        store.move_asset_file("A1", rel_b, Some("b"), "rename a->b").unwrap();
        assert!(!abs_a.exists());
        assert_eq!(fs::read(&abs_b).unwrap(), b"ORIGINAL_A");

        // Create a distinct new file at a.jpg -> Undo MUST refuse to overwrite it!
        fs::write(&abs_a, b"BRAND_NEW_A_MUST_SURVIVE").unwrap();
        let undo_err = store.undo().expect_err("undo must refuse overwriting distinct-inode a.jpg");
        assert!(
            undo_err.to_string().contains("refusing to overwrite")
                || undo_err.to_string().contains("AlreadyExists"),
            "unexpected error: {undo_err}"
        );
        assert_eq!(fs::read(&abs_a).unwrap(), b"BRAND_NEW_A_MUST_SURVIVE");
        assert_eq!(fs::read(&abs_b).unwrap(), b"ORIGINAL_A");

        // move_asset_file & move_assets_batch also refuse overwriting distinct-inode targets
        let mv_err = store
            .move_asset_file("A1", rel_a, Some("a"), "overwrite attempt")
            .expect_err("move_asset_file must refuse overwriting existing distinct target");
        assert!(mv_err.to_string().contains("refusing to overwrite"));
        let batch_err = store
            .move_assets_batch(
                &[("A1".to_string(), rel_a.to_string(), "a".to_string())],
                "batch overwrite attempt",
            )
            .expect_err("move_assets_batch must refuse overwriting existing distinct target");
        assert!(batch_err.to_string().contains("refusing to overwrite"));
        assert_eq!(fs::read(&abs_a).unwrap(), b"BRAND_NEW_A_MUST_SURVIVE");

        // Remove the blocker file -> Undo now succeeds cleanly
        fs::remove_file(&abs_a).unwrap();
        store.undo().unwrap();
        assert_eq!(fs::read(&abs_a).unwrap(), b"ORIGINAL_A");
        assert!(!abs_b.exists());

        // 2. Test EXDEV fallback (`copy_fsync_remove_no_overwrite`) directly
        let ex_src = base.join("exdev_src.bin");
        let ex_dst = base.join("exdev_dst.bin");
        fs::write(&ex_src, b"CROSS_DEVICE_PAYLOAD").unwrap();
        crate::copy_fsync_remove_no_overwrite(&ex_src, &ex_dst).unwrap();
        assert!(!ex_src.exists());
        assert_eq!(fs::read(&ex_dst).unwrap(), b"CROSS_DEVICE_PAYLOAD");
        // Refuses overwriting existing distinct destination
        fs::write(&ex_src, b"NEW_SRC").unwrap();
        assert!(crate::copy_fsync_remove_no_overwrite(&ex_src, &ex_dst).is_err());
        assert_eq!(fs::read(&ex_dst).unwrap(), b"CROSS_DEVICE_PAYLOAD");

        // 3. Test tampered undo_log FsMove outside library/quarantine roots is rejected fail-closed
        let outside_src = base.join("outside_secret.txt");
        let outside_dst = base.join("outside_stolen.txt");
        fs::write(&outside_src, b"DO_NOT_MOVE").unwrap();
        let bad_ops = serde_json::to_string(&vec![UndoOp::FsMove {
            from_path: outside_src.to_string_lossy().into_owned(),
            to_path: outside_dst.to_string_lossy().into_owned(),
        }])
        .unwrap();
        let cur_seq: i64 = store
            .conn()
            .query_row("SELECT COALESCE(MAX(seq), 0) FROM undo_log", [], |r| r.get(0))
            .unwrap();
        let next_seq = cur_seq + 10;
        store
            .conn()
            .execute(
                "INSERT INTO undo_log (seq, op, label, created_at_ms, undo_ops_json, redo_ops_json, fs_state)
                 VALUES (?1, 'evil', 'evil', ?2, ?3, '[]', 'committed')",
                params![next_seq, now, bad_ops],
            )
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO library_meta (key, value) VALUES ('undo_cursor', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![next_seq.to_string()],
            )
            .unwrap();
        let esc_err = store
            .undo()
            .expect_err("undo FsMove escaping library/quarantine roots must fail closed");
        assert!(esc_err.to_string().contains("escapes allowed"), "got: {esc_err}");
        assert!(outside_src.exists());
        assert!(!outside_dst.exists());
        // Clean up tampered undo row so subsequent tests stay clean
        store
            .conn()
            .execute("DELETE FROM undo_log WHERE seq = ?1", params![next_seq])
            .unwrap();
        store
            .conn()
            .execute(
                "UPDATE library_meta SET value = ?1 WHERE key = 'undo_cursor'",
                params![cur_seq.to_string()],
            )
            .unwrap();

        // 4. Compound asset quarantine moves BOTH primary and companion files & Undo restores both!
        let cmp_prim_rel = "02/shot.jpg";
        let cmp_raw_rel = "02/shot.cr3";
        let cmp_prim_abs = lib_dir.join("media").join(cmp_prim_rel);
        let cmp_raw_abs = lib_dir.join("media").join(cmp_raw_rel);
        fs::create_dir_all(cmp_prim_abs.parent().unwrap()).unwrap();
        fs::write(&cmp_prim_abs, b"JPG_PRIMARY").unwrap();
        fs::write(&cmp_raw_abs, b"CR3_COMPANION").unwrap();

        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: AssetRow {
                            id: "C1".into(),
                            root_id: "managed".into(),
                            rel_path: cmp_prim_rel.into(),
                            fs_dev: None,
                            fs_ino: None,
                            content_prefix_sha1: None,
                            content_sha256: None,
                            name: "shot".into(),
                            ext: "jpg".into(),
                            mime: Some("image/jpeg".into()),
                            width: Some(800.0),
                            height: Some(600.0),
                            size_bytes: 11,
                            duration_sec: None,
                            btime_ms: now,
                            mtime_ms: now,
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
                    },
                    AssetUpsert {
                        asset: AssetRow {
                            id: "C2".into(),
                            root_id: "managed".into(),
                            rel_path: cmp_raw_rel.into(),
                            fs_dev: None,
                            fs_ino: None,
                            content_prefix_sha1: None,
                            content_sha256: None,
                            name: "shot_raw".into(),
                            ext: "cr3".into(),
                            mime: None,
                            width: Some(800.0),
                            height: Some(600.0),
                            size_bytes: 13,
                            duration_sec: None,
                            btime_ms: now,
                            mtime_ms: now,
                            file_mtime_ns: 0,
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
                    },
                ],
                "seed C1 C2",
            )
            .unwrap();
        store
            .group_compound_assets("C1", &["C2".to_string()], CompoundKind::RawJpgPair, None, "group")
            .unwrap();

        let qdir = base.join("quarantine_batch");
        let (removed, _) = store
            .quarantine_delete_assets(&["C1".to_string()], &qdir, "empty trash")
            .unwrap();
        assert_eq!(removed, vec!["C1"]);
        assert!(!cmp_prim_abs.exists(), "primary media must be quarantined");
        assert!(!cmp_raw_abs.exists(), "companion member media must ALSO be quarantined");

        // Undo restores BOTH files and BOTH asset_members rows!
        store.undo().unwrap();
        assert_eq!(fs::read(&cmp_prim_abs).unwrap(), b"JPG_PRIMARY");
        assert_eq!(fs::read(&cmp_raw_abs).unwrap(), b"CR3_COMPANION");
        let restored_agg = store.load_asset_aggregate_by_id("C1").unwrap().unwrap();
        assert_eq!(restored_agg.members.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p1_3_undo_delete_and_group_compound_preserve_v2_v3_and_flatten_members() {
        let base = temp_dir("p1_3_undo_v2_v3");
        let lib_dir = base.join("UndoV3.trovelib");
        let mut store = Store::create_managed(&lib_dir, "UndoV3").unwrap();
        let now = now_ms();

        // Create target peer asset P_LINK for asset_links FK + rich asset V1 + virtual asset VIRT1
        let make_row = |id: &str, rel: &str, ext: &str| AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: rel.into(),
            fs_dev: Some(11),
            fs_ino: Some(22),
            content_prefix_sha1: Some(vec![1, 2, 3, 4]),
            content_sha256: Some(vec![5, 6, 7, 8]),
            name: id.into(),
            ext: ext.into(),
            mime: None,
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 1234,
            duration_sec: Some(12.5),
            btime_ms: now,
            mtime_ms: now,
            file_mtime_ns: 99,
            star: 4,
            triage: 1,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: "rich".into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        };
        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: make_row("P_LINK", "01/peer.png", "png"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: make_row("RICH1", "01/rich.mp4", "mp4"),
                        folder_ids: vec![],
                        tags: vec!["hero".into()],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                ],
                "seed",
            )
            .unwrap();

        // Populate v2 cols, v3 cols, and ALL 9 cascaded child tables on RICH1
        {
            let c = store.conn();
            c.execute(
                "UPDATE assets SET rotation_deg = 90, focal_x = 0.25, focal_y = 0.75,
                    media_flags = 7, frame_count = 24, raw_preview_offset = 128,
                    raw_preview_len = 4096, color_profile = 'Display P3', xmp_mtime_ns = 777,
                    domain = 3, representation = 2, subtype = 14, card_grammar = 5,
                    traits = 42, compound_kind = 1, compound_count = 2, bundle_policy = 1
                 WHERE id = 'RICH1'",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_payloads (asset_id, payload_kind, schema_version, mime, body_text, body_json, preview_text, content_sha256, updated_at_ms)
                 VALUES ('RICH1', 'markdown_note', 1, 'text/markdown', '# Hello', '{\"k\":1}', 'Hello', X'AABB', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, ext, size_bytes)
                 VALUES ('m1', 'RICH1', 'managed', '01/rich.mp4', 'primary', 1, 0, 'mp4', 1234),
                        ('m2', 'RICH1', 'managed', '01/rich.srt', 'subtitle', 0, 1, 'srt', 321)",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                 VALUES ('RICH1', 0.91, 0, 0.05, 0, 0.88, ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
                 VALUES ('RICH1', 'cinematic shot', 'noir', 'rim', 'tense', '[\"film\"]', 'vlm-1', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
                 VALUES ('RICH1', 0, 1.5, 'attachments/kf0.jpg', '{\"score\":9}')",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
                 VALUES ('RICH1', X'01020304', 48000, 320, 128.0, ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_domain_meta (asset_id, font_family, audio_bpm, code_lang, updated_at_ms)
                 VALUES ('RICH1', 'Inter', 128.0, 'rust', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms)
                 VALUES ('RICH1', 'transcript', 0, 0.0, 2.5, 'en', 'hello world', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                 VALUES ('RICH1', 'P_LINK', 'derived_from', '{\"v\":1}', ?1)",
                params![now],
            )
            .unwrap();
        }

        let before = store.load_asset_aggregate_by_id("RICH1").unwrap().unwrap();
        assert_eq!(before.v2_ext.as_ref().unwrap().rotation_deg, 90);
        assert_eq!(before.v3_ext.as_ref().unwrap().domain, 3);
        assert!(before.payload.is_some());
        assert_eq!(before.members.len(), 2);
        assert!(before.quality.is_some());
        assert!(before.ai_enrichment.is_some());
        assert_eq!(before.video_keyframes.len(), 1);
        assert!(before.audio_waveform.is_some());
        assert!(before.domain_meta.is_some());
        assert_eq!(before.text_chunks.len(), 1);
        assert_eq!(before.links.len(), 1);

        // Delete via remove_assets_from_catalog (triggers ON DELETE CASCADE on all 9 tables)
        store
            .remove_assets_from_catalog(&["RICH1".to_string()], "remove RICH1")
            .unwrap();
        assert!(store.load_asset_aggregate_by_id("RICH1").unwrap().is_none());

        // Undo MUST restore 100% of v2/v3 columns and all 9 child tables!
        store.undo().unwrap();
        let after = store.load_asset_aggregate_by_id("RICH1").unwrap().unwrap();
        assert_eq!(after, before, "Undo of DeleteAsset must restore 100% of v2/v3 columns and child tables");

        // Now test group_compound_assets:
        // 1) Set custom v3_ext on G2 and make G2 already compound (with companion G2_COMP).
        // 2) Group G1 + G2 -> must flatten G2's pre-existing companion member AND Undo must restore G2's v3_ext + members!
        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: make_row("G1", "03/g1.jpg", "jpg"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: make_row("G2", "03/g2.png", "png"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: make_row("G2_SUB", "03/g2_sub.psd", "psd"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                ],
                "seed G1 G2 G2_SUB",
            )
            .unwrap();
        store
            .group_compound_assets("G2", &["G2_SUB".to_string()], CompoundKind::CustomBundle, None, "pre-group G2")
            .unwrap();
        store
            .conn()
            .execute("UPDATE assets SET domain = 7, subtype = 33 WHERE id = 'G2'", [])
            .unwrap();
        let g2_before = store.load_asset_aggregate_by_id("G2").unwrap().unwrap();
        assert_eq!(g2_before.members.len(), 2);

        store
            .group_compound_assets("G1", &["G2".to_string()], CompoundKind::CustomBundle, None, "group G1+G2")
            .unwrap();
        let g1_grouped = store.load_asset_aggregate_by_id("G1").unwrap().unwrap();
        assert_eq!(
            g1_grouped.members.len(),
            3,
            "grouping an already-compound input must flatten its pre-existing companion members"
        );
        assert!(g1_grouped.members.iter().any(|m| m.rel_path == "03/g2_sub.psd"));

        // Undo group_compound_assets -> restores G2 with its EXACT v3_ext (domain=7, subtype=33) and its 2 members!
        store.undo().unwrap();
        let g2_after = store.load_asset_aggregate_by_id("G2").unwrap().unwrap();
        assert_eq!(g2_after.v3_ext.as_ref().unwrap().domain, 7);
        assert_eq!(g2_after.v3_ext.as_ref().unwrap().subtype, 33);
        assert_eq!(g2_after.members.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_batch_quality_ai_enrichment_text_chunks_fts5_and_ondemand_reads() {
        let base = temp_dir("w2_store_batch_fts");
        let lib_dir = base.join("W2.trovelib");
        let mut store = Store::create_managed(&lib_dir, "W2").unwrap();

        let a1 = AssetUpsert {
            asset: make_asset("A1", "shot", "jpg", 1_700_000_000_000),
            folder_ids: vec![],
            tags: vec!["portrait".into()],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        let a2 = AssetUpsert {
            asset: make_asset("A2", "clip", "mp4", 1_700_000_001_000),
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        store.upsert_assets_batch(&[a1, a2], "seed").unwrap();
        assert!(store.ensure_fts_index().unwrap());

        let undo_before = store.history_state().unwrap().cursor;

        // 1. asset_quality.batch_upsert (camelCase + snake_case + partial update + unknown ID skip + no undo_log)
        let (rep_q1, extra_q1) = store
            .workflow_mutate_with_result_json(
                "asset_quality.batch_upsert",
                &json!({
                    "items": [
                        { "assetId": "A1", "aestheticScore": 0.88, "isUtility": false, "blurScore": 0.12, "eyesClosed": true, "sharpScore": 0.91 },
                        { "asset_id": "A2", "aesthetic_score": 0.42, "is_utility": true, "blur_score": 0.78, "eyes_closed": false, "sharp_score": 0.19 },
                        { "assetId": "MISSING_ID", "aestheticScore": 0.99 }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_q1.unwrap()["upserted"], json!(2));
        assert_eq!(rep_q1.touched_asset_ids, vec!["A1", "A2"]);
        assert_eq!(store.history_state().unwrap().cursor, undo_before);

        // Partial update on A1 preserves aestheticScore & eyesClosed while updating blurScore
        let (_, extra_q2) = store
            .workflow_mutate_with_result_json(
                "asset_quality.batch_upsert",
                &json!({
                    "items": [{ "assetId": "A1", "blurScore": 0.08 }]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_q2.unwrap()["upserted"], json!(1));
        let qmap = store.load_all_asset_quality().unwrap();
        let qa1 = qmap.get("A1").unwrap();
        assert!((qa1.aesthetic_score.unwrap() - 0.88).abs() < 1e-4);
        assert!((qa1.blur_score.unwrap() - 0.08).abs() < 1e-4);
        assert!(qa1.eyes_closed);
        assert!(!qa1.is_utility);
        assert!(qmap.get("A2").unwrap().is_utility);

        // 2. asset_ai_enrichment.batch_upsert syncs asset_tags(is_shadow=1) AND FTS5
        let (rep_ai, extra_ai) = store
            .workflow_mutate_with_result_json(
                "asset_ai_enrichment.batch_upsert",
                &json!({
                    "items": [
                        {
                            "assetId": "A1",
                            "caption": "Cyberpunk neon alley rain reflections",
                            "style": "cinematic_noir",
                            "lighting": "volumetric_rim",
                            "mood": "melancholic",
                            "shadowTags": ["霓虹雨夜", "cyberstreet"],
                            "modelId": "qwen2.5-vl-7b"
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_ai.unwrap()["upserted"], json!(1));
        assert_eq!(rep_ai.touched_asset_ids, vec!["A1"]);
        assert_eq!(store.history_state().unwrap().cursor, undo_before);

        let stags = store.load_all_shadow_tags().unwrap();
        assert_eq!(stags.get("A1").unwrap().len(), 2);
        // FTS5 hits VLM caption, style, lighting, mood AND shadow tags!
        assert_eq!(
            store.fts_search_ids(&["volumetric_rim"]).unwrap().unwrap(),
            vec!["A1".to_string()]
        );
        assert_eq!(
            store.fts_search_ids(&["cyberstreet"]).unwrap().unwrap(),
            vec!["A1".to_string()]
        );
        assert_eq!(
            store.fts_search_ids(&["霓虹雨夜"]).unwrap().unwrap(),
            vec!["A1".to_string()]
        );

        // 3. asset_text.replace preserves tsStartSec/tsEndSec + default lang + syncs FTS5
        let (_, extra_txt) = store
            .workflow_mutate_with_result_json(
                "asset_text.replace",
                &json!({
                    "assetId": "A2",
                    "sourceKind": "transcript",
                    "lang": "zh-Hans",
                    "chunks": [
                        { "chunkIndex": 0, "tsStartSec": 1.5, "tsEndSec": 4.25, "text": "大家好欢迎来到调色教程" },
                        { "chunkIndex": 1, "tsStartSec": 5.0, "tsEndSec": 9.5, "text": "cinematic color grading pipeline" }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_txt.unwrap()["written"], json!(2));
        let chunks = store.load_asset_text_chunks("A2", Some("transcript")).unwrap();
        assert_eq!(chunks.len(), 2);
        assert_eq!(chunks[0].ts_start_sec, Some(1.5));
        assert_eq!(chunks[0].ts_end_sec, Some(4.25));
        assert_eq!(chunks[0].lang.as_deref(), Some("zh-Hans"));
        assert_eq!(
            store.fts_search_ids(&["grading"]).unwrap().unwrap(),
            vec!["A2".to_string()]
        );
        assert!(store
            .workflow_mutate_with_result_json(
                "asset_text.replace",
                &json!({"assetId": "A2", "sourceKind": "invalid_kind", "chunks": []}).to_string()
            )
            .is_err());

        // 4. On-demand video_keyframes:<assetId>
        store
            .workflow_mutate_json(
                "video_keyframes.replace",
                &json!({
                    "assetId": "A2",
                    "frames": [
                        { "frameIdx": 0, "tsSec": 0.5, "thumbRelPath": "kf/0.jpg", "extra": {"shot": 1} },
                        { "frameIdx": 1, "tsSec": 3.25, "thumbRelPath": "kf/1.jpg" }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        let kf_res = store.workflow_get_json("video_keyframes:A2").unwrap();
        assert_eq!(kf_res["assetId"], json!("A2"));
        let frames = kf_res["frames"].as_array().unwrap();
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0]["tsSec"], json!(0.5));
        assert_eq!(frames[0]["extra"]["shot"], json!(1));
        assert_eq!(frames[1]["frameIdx"], json!(1));

        // 5. On-demand c2pa:<assetId> (with meta_json["c2pa"] and without)
        let c2pa_none = store.workflow_get_json("c2pa:A1").unwrap();
        assert_eq!(c2pa_none["hasC2pa"], json!(false));
        assert_eq!(c2pa_none["verifiedChain"], json!(false));
        assert_eq!(c2pa_none["actions"], json!([]));

        store
            .workflow_mutate_json(
                "domain_meta.upsert",
                &json!({
                    "assetId": "A1",
                    "metaJsonPatch": {
                        "c2pa": {
                            "hasC2pa": true,
                            "issuer": "Leica Camera AG",
                            "digitalSourceType": "camera",
                            "claimGenerator": "Leica M11-P 2.1",
                            "actions": ["c2pa.created"],
                            "signedAt": "2026-05-01T10:20:30Z",
                            "verifiedChain": true
                        }
                    }
                })
                .to_string(),
            )
            .unwrap();
        let c2pa_hit = store.workflow_get_json("c2pa:A1").unwrap();
        assert_eq!(c2pa_hit["assetId"], json!("A1"));
        assert_eq!(c2pa_hit["hasC2pa"], json!(true));
        assert_eq!(c2pa_hit["issuer"], json!("Leica Camera AG"));
        assert_eq!(c2pa_hit["digitalSourceType"], json!("camera"));
        assert_eq!(c2pa_hit["claimGenerator"], json!("Leica M11-P 2.1"));
        assert_eq!(c2pa_hit["actions"], json!(["c2pa.created"]));
        assert_eq!(c2pa_hit["signedAt"], json!("2026-05-01T10:20:30Z"));
        assert_eq!(c2pa_hit["verifiedChain"], json!(true));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_aigc_links_reconcile_models_workflows_prompts_dry_run_and_rev_link_summaries() {
        let base = temp_dir("w2_aigc_links");
        let lib_dir = base.join("Aigc.trovelib");
        let mut store = Store::create_managed(&lib_dir, "Aigc").unwrap();

        let mut model_row = make_asset("MOD1", "flux1_dev_fp8", "safetensors", 1_700_000_000_000);
        model_row.content_sha256 = Some(vec![0xAB, 0xCD, 0xEF, 0x12, 0x34, 0x56, 0x78, 0x90]);

        let lora_row = make_asset("LORA1", "cinematic_v2", "safetensors", 1_700_000_000_100);
        let prompt_file = make_asset("PRM1", "Hero Prompt", "prompt", 1_700_000_000_200);

        let wf_json = r#"{"1":{"class_type":"CheckpointLoaderSimple"},"2":{"class_type":"KSampler"},"3":{"class_type":"VAEDecode"}}"#;
        let gen1 = AssetUpsert {
            asset: make_asset("GEN1", "out1", "png", 1_700_000_000_300),
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: Some(AssetAiMetaRow {
                asset_id: "GEN1".into(),
                generator: Some("ComfyUI".into()),
                prompt: "a futuristic neon cyberpunk samurai standing in rain, ultra detailed 8k".into(),
                negative_prompt: String::new(),
                model_name: Some("checkpoints/flux1_dev_fp8.safetensors".into()),
                model_hash: Some("abcdef1234".into()),
                sampler: Some("euler".into()),
                scheduler: None,
                seed: Some("42".into()),
                steps: Some(28),
                cfg_scale: Some(7.0),
                loras_json: Some(r#"["cinematic_v2:0.75"]"#.into()),
                workflow_json: Some(wf_json.into()),
                raw_params_text: None,
            }),
            ocr: None,
            person_ids: vec![],
        };

        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: model_row,
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: lora_row,
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: prompt_file,
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    gen1,
                ],
                "seed aigc",
            )
            .unwrap();

        // Populate .prompt file text chunk (template with {{var}})
        store
            .workflow_mutate_json(
                "asset_text.replace",
                &json!({
                    "assetId": "PRM1",
                    "sourceKind": "body",
                    "chunks": [{ "chunkIndex": 0, "text": "a futuristic {{style}} samurai standing in rain, ultra detailed 8k" }]
                })
                .to_string(),
            )
            .unwrap();

        // Create a virtual ComfyUI workflow asset with differently formatted JSON
        let (wf_id, _) = store
            .create_virtual_asset(
                VirtualAssetCreate {
                    id: Some("WF1".into()),
                    name: "Flux Studio Graph".into(),
                    ext: Some("json".into()),
                    payload_kind: "comfy_workflow".into(),
                    mime: Some("application/json".into()),
                    body_text: String::new(),
                    body_json: Some(r#"{ "3": { "class_type": "VAEDecode" }, "1": { "class_type": "CheckpointLoaderSimple" }, "2": { "class_type": "KSampler" } }"#.into()),
                    preview_text: Some("Flux Studio".into()),
                    ..Default::default()
                },
                "create workflow",
            )
            .unwrap();
        assert_eq!(wf_id, "WF1");

        // Dry run predicts 4 links: MOD1->GEN1, LORA1->GEN1, WF1->GEN1, PRM1->GEN1
        let (dry_rep, dry_extra) = store
            .workflow_mutate_with_result_json(
                "aigc_links.reconcile",
                &json!({ "dryRun": true }).to_string(),
            )
            .unwrap();
        assert_eq!(dry_extra.unwrap(), json!({ "created": 4, "skipped": 0 }));
        assert!(dry_rep.touched_asset_ids.is_empty());
        assert!(store.load_asset_links("GEN1").unwrap().is_empty());

        // Real run creates all 4 links
        let (real_rep, real_extra) = store
            .workflow_mutate_with_result_json("aigc_links.reconcile", "{}")
            .unwrap();
        assert_eq!(real_extra.unwrap(), json!({ "created": 4, "skipped": 0 }));
        assert!(real_rep.touched_asset_ids.contains(&"GEN1".to_string()));
        assert!(real_rep.touched_asset_ids.contains(&"MOD1".to_string()));

        // Re-running is idempotent: 0 created, 4 skipped
        let (_, again_extra) = store
            .workflow_mutate_with_result_json("aigc_links.reconcile", "{}")
            .unwrap();
        assert_eq!(again_extra.unwrap(), json!({ "created": 0, "skipped": 4 }));

        // Verify rev_link_summaries (add a revision member on GEN1 as well)
        store
            .conn()
            .execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, sort_order, ext, size_bytes)
                 VALUES ('REV1', 'GEN1', 'managed', '04/GEN1__rev1__out1.png', 'revision', 1, 'png', 123)",
                [],
            )
            .unwrap();
        let all_rl = store.load_all_rev_link_summaries().unwrap();
        let g1_rl = all_rl.get("GEN1").unwrap();
        assert_eq!(g1_rl.rev_count, 1);
        assert_eq!(g1_rl.link_count, 4);
        let expect_mask = crate::read::link_kind_to_bit("model_sample")
            | crate::read::link_kind_to_bit("workflow_output")
            | crate::read::link_kind_to_bit("prompt_output");
        assert_eq!(g1_rl.link_kinds_mask, expect_mask);

        let by_ids = store
            .load_rev_link_summaries_by_ids(&["GEN1".into(), "MOD1".into()])
            .unwrap();
        assert_eq!(by_ids.get("GEN1"), Some(g1_rl));
        assert_eq!(by_ids.get("MOD1").unwrap().link_count, 1);

        let _ = fs::remove_dir_all(&base);
    }
}
