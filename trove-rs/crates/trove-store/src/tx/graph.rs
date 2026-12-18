//! Cross-asset graph links, AIGC lineage reconciliation, moodboard edges, asset refs, visual trails & preservation.

use super::*;

mod lineage;
mod moodboard_edges;
mod preservation;
mod trails;

pub(crate) use moodboard_edges::cleanup_moodboard_edges_before_board_delete_in_tx;
use moodboard_edges::edge_id_from_link_meta;

/// Schema v4 moodboard edge row (`moodboard_edges`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MoodboardEdgeRow {
    pub id: String,
    pub board_id: String,
    pub from_node_id: String,
    pub to_node_id: String,
    pub relation_kind: String,
    pub label: String,
    pub color_hex: String,
    pub sync_asset_link: bool,
    pub updated_at_ms: i64,
}

/// Schema v4 unified asset reference row (`asset_refs`: excerpts & external backlinks).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetRefRow {
    pub id: String,
    pub asset_id: String,
    pub ref_kind: String,
    pub target_uri: String,
    pub title: String,
    pub anchor_json: Option<String>,
    pub note: String,
    pub verified_at_ms: i64,
    pub updated_at_ms: i64,
}

/// Schema v4 branchable visual trail header (`visual_trails`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VisualTrailRow {
    pub id: String,
    pub name: String,
    pub description: String,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

/// Schema v4 visual trail step (`trail_steps`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailStepRow {
    pub id: String,
    pub trail_id: String,
    pub parent_step_id: Option<String>,
    pub asset_id: Option<String>,
    pub ref_id: Option<String>,
    pub anchor_uri: String,
    pub note: String,
    pub sort_order: i64,
    pub created_at_ms: i64,
}

/// Schema v4 archival fixity & C2PA verification status (`asset_preservation`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetPreservationRow {
    pub asset_id: String,
    pub member_id: String,
    pub preservation_tier: i64,
    pub last_scrub_at_ms: i64,
    pub last_scrub_status: String,
    pub parity_rel_path: Option<String>,
    pub parity_redundancy: i64,
    pub c2pa_trust_status: String,
    pub c2pa_verified_at_ms: i64,
}

/// Result of upserting a `moodboard_edges` row (including optional `asset_links` sync info).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MoodboardEdgeUpsertResult {
    pub edge: MoodboardEdgeRow,
    pub synced_asset_link: bool,
    pub touched_asset_ids: Vec<String>,
}

/// Summary of one-time legacy `moodboard_connectors.json` batch import.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MoodboardEdgeMigrateReport {
    pub imported: usize,
    pub skipped: usize,
    pub synced_asset_links: usize,
    pub already_migrated: bool,
    pub touched_asset_ids: Vec<String>,
}

/// One moodboard appearance of an asset (aggregated by `asset_appearances:<assetId>`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetMoodboardAppearance {
    pub board_id: String,
    pub board_name: String,
    pub node_id: String,
    pub kind: String,
    pub note: String,
    pub edge_count: usize,
    pub updated_at_ms: i64,
}

/// One visual trail appearance of an asset (aggregated by `asset_appearances:<assetId>`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetTrailAppearance {
    pub trail_id: String,
    pub trail_name: String,
    pub step_id: String,
    pub parent_step_id: Option<String>,
    pub anchor_uri: String,
    pub note: String,
    pub sort_order: i64,
    pub created_at_ms: i64,
}

/// One bidirectional `asset_links` appearance for an asset (privacy-filtered).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetLinkAppearance {
    pub src_asset_id: String,
    pub dst_asset_id: String,
    pub peer_asset_id: String,
    pub direction: String,
    pub link_kind: String,
    pub meta_json: Option<String>,
    pub created_at_ms: i64,
}

/// Aggregated cross-graph appearances of a single asset (`moodboards`, `visual_trails`,
/// `asset_refs`, and `asset_links`) with strict Private Vault & `NO_MCP` filtering.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetAppearances {
    pub asset_id: String,
    pub moodboards: Vec<AssetMoodboardAppearance>,
    pub visual_trails: Vec<AssetTrailAppearance>,
    pub asset_refs: Vec<AssetRefRow>,
    pub asset_links: Vec<AssetLinkAppearance>,
    pub filtered: bool,
}

/// Enriched trail list summary returned by `workflow_get("trails")`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VisualTrailSummary {
    pub id: String,
    pub name: String,
    pub description: String,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub step_count: usize,
    pub branch_count: usize,
}

/// Recursive branch tree node for `workflow_get("trail:<id>")`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailStepTreeNode {
    #[serde(flatten)]
    pub step: TrailStepRow,
    pub children: Vec<TrailStepTreeNode>,
}

/// Full visual trail payload returned by `workflow_get("trail:<id>")`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VisualTrailDetail {
    pub trail: VisualTrailRow,
    pub steps: Vec<TrailStepRow>,
    pub tree: Vec<TrailStepTreeNode>,
}

/// Partial update patch for `Store::update_trail_step`.
#[derive(Debug, Clone, Default)]
pub struct TrailStepPatch {
    pub parent_step_id: Option<Option<String>>,
    pub asset_id: Option<Option<String>>,
    pub ref_id: Option<Option<String>>,
    pub anchor_uri: Option<String>,
    pub note: Option<String>,
    pub sort_order: Option<i64>,
}

/// Input entry for `Store::record_preservation_scrub`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreservationScrubInput {
    pub asset_id: String,
    #[serde(default)]
    pub member_id: String,
    pub last_scrub_status: String,
    #[serde(default)]
    pub last_scrub_at_ms: Option<i64>,
    #[serde(default)]
    pub preservation_tier: Option<i64>,
    #[serde(default)]
    pub parity_rel_path: Option<Option<String>>,
    #[serde(default)]
    pub parity_redundancy: Option<i64>,
    #[serde(default)]
    pub c2pa_trust_status: Option<String>,
    #[serde(default)]
    pub c2pa_verified_at_ms: Option<i64>,
}

/// Summary report returned by `Store::record_preservation_scrub`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreservationScrubReport {
    pub recorded: usize,
    pub ok_count: usize,
    pub corrupted_count: usize,
    pub repaired_count: usize,
    pub evicted_count: usize,
    pub entries: Vec<AssetPreservationRow>,
    pub touched_asset_ids: Vec<String>,
}

/// Format tier aggregation inside `PreservationSummary`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreservationTierStats {
    pub asset_count: usize,
    pub total_bytes: u64,
}

/// Per-extension format obsolescence risk item inside `PreservationSummary`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreservationFormatRiskEntry {
    pub ext: String,
    pub risk: String,
    pub risk_label_zh: String,
    pub risk_label_en: String,
    pub asset_count: usize,
    pub total_bytes: u64,
    pub recommended_target: Option<String>,
    pub reason: String,
}

/// Library-wide archival preservation summary (`workflow_get("preservation_summary")`):
/// bit-rot scrub progress, C2PA trust distribution, and format obsolescence risk radar.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreservationSummary {
    pub total_assets: usize,
    pub total_preservation_rows: usize,
    pub hashed_assets: usize,
    pub unhashed_assets: usize,
    pub scrubbed_assets: usize,
    pub ok_count: usize,
    pub corrupted_count: usize,
    pub repaired_count: usize,
    pub evicted_count: usize,
    pub pending_count: usize,
    pub coverage_ratio: f64,
    pub last_scrub_at_ms: i64,
    pub corrupted_asset_ids: Vec<String>,
    pub c2pa_verified: usize,
    pub c2pa_valid_untrusted_root: usize,
    pub c2pa_tampered: usize,
    pub c2pa_unverified: usize,
    pub c2pa_none: usize,
    pub c2pa_total_present: usize,
    pub format_low: PreservationTierStats,
    pub format_moderate: PreservationTierStats,
    pub format_high: PreservationTierStats,
    pub format_legacy: PreservationTierStats,
    pub at_risk_formats: Vec<PreservationFormatRiskEntry>,
    pub archival_health_score: u8,
}

/// `assets.ai_privacy` bit 1 (`PRIVACY_NO_MCP` in `trove-core/src/record.rs`).
const ASSET_PRIVACY_NO_MCP_BIT: i64 = 1 << 1;

fn gen_prefixed_id(prefix: &str) -> String {
    use rand::Rng;
    let a: u32 = rand::thread_rng().gen();
    let b: u32 = rand::thread_rng().gen();
    format!("{prefix}_{a:08x}{b:08x}")
}

fn set_asset_trait_ext_bit_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    bit: u64,
    enabled: bool,
) -> StoreResult<()> {
    if asset_id.trim().is_empty() {
        return Ok(());
    }
    let bit_i64 = bit as i64;
    if enabled {
        tx.prepare_cached("UPDATE assets SET traits_ext = (traits_ext | ?1) WHERE id = ?2")?
            .execute(params![bit_i64, asset_id])?;
    } else {
        tx.prepare_cached("UPDATE assets SET traits_ext = (traits_ext & ~?1) WHERE id = ?2")?
            .execute(params![bit_i64, asset_id])?;
    }
    Ok(())
}

fn refresh_asset_ref_trait_in_tx(tx: &Transaction<'_>, asset_id: &str) -> StoreResult<()> {
    if asset_id.trim().is_empty() {
        return Ok(());
    }
    let has_any: bool = tx
        .prepare_cached("SELECT 1 FROM asset_refs WHERE asset_id = ?1 LIMIT 1")?
        .query_row(params![asset_id], |_| Ok(true))
        .optional()?
        .unwrap_or(false);
    set_asset_trait_ext_bit_in_tx(
        tx,
        asset_id,
        trove_types::trait_ext_bits::HAS_EXTERNAL_REFS,
        has_any,
    )
}

impl Store {
    /// Create or remove a directional cross-asset link (`asset_links`) with full Undo + Redo.
    pub fn link_assets(
        &mut self,
        src_id: &str,
        dst_id: &str,
        link_kind: &str,
        meta_json: Option<String>,
        remove: bool,
        label: &str,
    ) -> StoreResult<MutationReport> {
        validate_link_kind(link_kind)?;
        self.run_undo_report(label, |tx, now| {
            let prev: Option<AssetLinkRow> = tx
                .prepare_cached(
                    "SELECT src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms
                     FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?
                .query_row(params![src_id, dst_id, link_kind], |r| {
                    Ok(AssetLinkRow {
                        src_asset_id: r.get(0)?,
                        dst_asset_id: r.get(1)?,
                        link_kind: r.get(2)?,
                        meta_json: r.get(3)?,
                        created_at_ms: r.get(4)?,
                    })
                })
                .optional()?;

            let (undo_ops, redo_ops) = if remove {
                tx.prepare_cached(
                    "DELETE FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?
                .execute(params![src_id, dst_id, link_kind])?;
                let ekey = format!("{dst_id}:{link_kind}");
                sync::record_tombstone_in_tx(tx, "edge:asset_link", src_id, &ekey, now)?;
                // Bidirectional sync back to `moodboard_edges`: if this link was synced from a
                // moodboard edge, unset `sync_asset_link` on that edge so visual canvas state stays intact.
                if let Some(ref p) = prev {
                    if let Some(eid) = edge_id_from_link_meta(p.meta_json.as_deref()) {
                        let _ = tx
                            .prepare_cached(
                                "UPDATE moodboard_edges SET sync_asset_link = 0, updated_at_ms = ?1 WHERE id = ?2",
                            )?
                            .execute(params![now, eid]);
                    }
                }
                let u = match prev {
                    Some(p) => vec![UndoOp::UpsertAssetLink { link: p }],
                    None => Vec::new(),
                };
                let r = vec![UndoOp::DeleteAssetLink {
                    src_asset_id: src_id.to_string(),
                    dst_asset_id: dst_id.to_string(),
                    link_kind: link_kind.to_string(),
                }];
                (u, r)
            } else {
                let link = AssetLinkRow {
                    src_asset_id: src_id.to_string(),
                    dst_asset_id: dst_id.to_string(),
                    link_kind: link_kind.to_string(),
                    meta_json,
                    created_at_ms: now,
                };
                tx.prepare_cached(
                    "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(src_asset_id, dst_asset_id, link_kind) DO UPDATE SET
                        meta_json = excluded.meta_json,
                        created_at_ms = excluded.created_at_ms",
                )?
                .execute(params![
                    &link.src_asset_id,
                    &link.dst_asset_id,
                    &link.link_kind,
                    &link.meta_json,
                    link.created_at_ms
                ])?;
                let ekey = format!("{dst_id}:{link_kind}");
                sync::clear_tombstone_in_tx(tx, "edge:asset_link", src_id, &ekey)?;
                if let Some(eid) = edge_id_from_link_meta(link.meta_json.as_deref()) {
                    let _ = tx
                        .prepare_cached(
                            "UPDATE moodboard_edges SET sync_asset_link = 1, updated_at_ms = ?1 WHERE id = ?2",
                        )?
                        .execute(params![now, eid]);
                }
                let u = match prev {
                    Some(p) => vec![UndoOp::UpsertAssetLink { link: p }],
                    None => vec![UndoOp::DeleteAssetLink {
                        src_asset_id: src_id.to_string(),
                        dst_asset_id: dst_id.to_string(),
                        link_kind: link_kind.to_string(),
                    }],
                };
                let r = vec![UndoOp::UpsertAssetLink { link }];
                (u, r)
            };

            Ok(UndoTxOutcome::new(
                (),
                "asset.link",
                undo_ops,
                redo_ops,
                vec![src_id.to_string(), dst_id.to_string()],
                Vec::new(),
            ))
        })
    }

    // =========================================================================
    // Privacy / Vault / NO_MCP Helpers for Graph Queries
    // =========================================================================

    /// Expand Private Vault folders (`workflow_kv['vault_folders']` + non-empty `password_hash`)
    /// down through all descendant folders via `folders.parent_id`.
    pub fn load_effective_vault_folder_ids_set(&self) -> StoreResult<HashSet<String>> {
        let mut roots: Vec<String> = self.load_vault_folders().unwrap_or_default();
        if let Ok(Some(raw)) = self
            .conn
            .prepare_cached(
                "SELECT value_json FROM workflow_kv WHERE section = 'vault_folders' AND key = 'list'",
            )?
            .query_row([], |r| r.get::<_, String>(0))
            .optional()
        {
            if let Ok(extra) = serde_json::from_str::<Vec<String>>(&raw) {
                roots.extend(extra);
            }
        }
        {
            let mut stmt = self
                .conn
                .prepare_cached("SELECT id FROM folders WHERE password_hash != ''")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                roots.push(r.get::<_, String>(0)?);
            }
        }
        if roots.is_empty() {
            return Ok(HashSet::new());
        }
        let mut children: HashMap<String, Vec<String>> = HashMap::new();
        {
            let mut stmt = self
                .conn
                .prepare_cached("SELECT id, parent_id FROM folders WHERE parent_id IS NOT NULL")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let pid: String = r.get(1)?;
                children.entry(pid).or_default().push(id);
            }
        }
        let mut out = HashSet::new();
        let mut stack = roots;
        while let Some(cur) = stack.pop() {
            let trimmed = cur.trim();
            if trimmed.is_empty() || !out.insert(trimmed.to_string()) {
                continue;
            }
            if let Some(ch) = children.get(trimmed) {
                for c in ch {
                    stack.push(c.clone());
                }
            }
        }
        Ok(out)
    }

    /// Return all folder IDs hidden under either Private Vault OR `NO_MCP` (`mcp_visible == false`
    /// inherited from ancestors).
    pub fn load_restricted_folder_ids(&self) -> StoreResult<HashSet<String>> {
        let mut restricted = self.load_effective_vault_folder_ids_set()?;
        if let Ok(eff_priv) = self.compute_effective_folder_privacy() {
            for (fid, flags) in eff_priv {
                if !flags.mcp_visible {
                    restricted.insert(fid);
                }
            }
        }
        Ok(restricted)
    }

    /// Return all asset IDs that are restricted under Private Vault or `NO_MCP`
    /// (folder-level Vault / `mcp_visible = 0` OR asset-level `ai_privacy & PRIVACY_NO_MCP != 0`).
    pub fn load_restricted_asset_ids(&self) -> StoreResult<HashSet<String>> {
        let mut out: HashSet<String> = HashSet::new();
        {
            let mut stmt = self.conn.prepare_cached(
                "SELECT id FROM assets WHERE (ai_privacy & ?1) != 0",
            )?;
            let mut rows = stmt.query(params![ASSET_PRIVACY_NO_MCP_BIT])?;
            while let Some(r) = rows.next()? {
                out.insert(r.get::<_, String>(0)?);
            }
        }
        let restricted_folders = self.load_restricted_folder_ids()?;
        if !restricted_folders.is_empty() {
            let mut stmt = self
                .conn
                .prepare_cached("SELECT asset_id, folder_id FROM asset_folders")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let fid: String = r.get(1)?;
                if restricted_folders.contains(&fid) {
                    out.insert(aid);
                }
            }
        }
        Ok(out)
    }

    /// Fast single-asset check for Private Vault or `NO_MCP` restriction (fail-closed).
    pub fn is_asset_restricted(&self, asset_id: &str) -> StoreResult<bool> {
        let ai_priv: Option<i64> = self
            .conn
            .prepare_cached("SELECT ai_privacy FROM assets WHERE id = ?1")?
            .query_row(params![asset_id], |r| r.get(0))
            .optional()?;
        if let Some(p) = ai_priv {
            if (p & ASSET_PRIVACY_NO_MCP_BIT) != 0 {
                return Ok(true);
            }
        }
        let restricted_folders = self.load_restricted_folder_ids()?;
        if restricted_folders.is_empty() {
            return Ok(false);
        }
        let mut stmt = self
            .conn
            .prepare_cached("SELECT folder_id FROM asset_folders WHERE asset_id = ?1")?;
        let mut rows = stmt.query(params![asset_id])?;
        while let Some(r) = rows.next()? {
            let fid: String = r.get(0)?;
            if restricted_folders.contains(&fid) {
                return Ok(true);
            }
        }
        Ok(false)
    }

    pub fn upsert_asset_ref_ex(&mut self, row: &AssetRefRow) -> StoreResult<AssetRefRow> {
        if row.id.trim().is_empty()
            || row.asset_id.trim().is_empty()
            || row.ref_kind.trim().is_empty()
        {
            return Err(StoreError::InvalidArgument(
                "asset_ref id, asset_id, and ref_kind cannot be empty".into(),
            ));
        }
        self.run_tx(|tx, now| {
            let prev_asset_id: Option<String> = tx
                .prepare_cached("SELECT asset_id FROM asset_refs WHERE id = ?1")?
                .query_row(params![&row.id], |r| r.get(0))
                .optional()?;
            let ts = if row.updated_at_ms > 0 {
                row.updated_at_ms
            } else {
                now
            };
            let mut saved = row.clone();
            saved.updated_at_ms = ts;
            tx.prepare_cached(
                "INSERT INTO asset_refs (
                    id, asset_id, ref_kind, target_uri, title,
                    anchor_json, note, verified_at_ms, updated_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(id) DO UPDATE SET
                    asset_id = excluded.asset_id,
                    ref_kind = excluded.ref_kind,
                    target_uri = excluded.target_uri,
                    title = excluded.title,
                    anchor_json = excluded.anchor_json,
                    note = excluded.note,
                    verified_at_ms = excluded.verified_at_ms,
                    updated_at_ms = excluded.updated_at_ms",
            )?
            .execute(params![
                &saved.id,
                &saved.asset_id,
                &saved.ref_kind,
                &saved.target_uri,
                &saved.title,
                &saved.anchor_json,
                &saved.note,
                saved.verified_at_ms,
                saved.updated_at_ms,
            ])?;
            sync::clear_tombstone_in_tx(tx, "asset_ref", &saved.id, "")?;
            refresh_asset_ref_trait_in_tx(tx, &saved.asset_id)?;
            if let Some(old_aid) = prev_asset_id {
                if old_aid != saved.asset_id {
                    refresh_asset_ref_trait_in_tx(tx, &old_aid)?;
                }
            }
            Ok(saved)
        })
    }

    pub fn upsert_asset_ref(&mut self, row: &AssetRefRow) -> StoreResult<()> {
        self.upsert_asset_ref_ex(row).map(|_| ())
    }

    pub fn delete_asset_ref_ex(&mut self, ref_id: &str) -> StoreResult<(bool, Option<String>)> {
        self.run_tx(|tx, now| {
            let aid: Option<String> = tx
                .prepare_cached("SELECT asset_id FROM asset_refs WHERE id = ?1")?
                .query_row(params![ref_id], |r| r.get(0))
                .optional()?;
            let n = tx
                .prepare_cached("DELETE FROM asset_refs WHERE id = ?1")?
                .execute(params![ref_id])?;
            if n > 0 {
                sync::record_tombstone_in_tx(tx, "asset_ref", ref_id, "", now)?;
                if let Some(ref a) = aid {
                    refresh_asset_ref_trait_in_tx(tx, a)?;
                }
            }
            Ok((n > 0, aid))
        })
    }

    pub fn delete_asset_ref(&mut self, ref_id: &str) -> StoreResult<bool> {
        self.delete_asset_ref_ex(ref_id).map(|(deleted, _)| deleted)
    }

    pub fn load_asset_refs(&self, asset_id: &str) -> StoreResult<Vec<AssetRefRow>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, asset_id, ref_kind, target_uri, title,
                    anchor_json, note, verified_at_ms, updated_at_ms
             FROM asset_refs WHERE asset_id = ?1 ORDER BY updated_at_ms DESC, id ASC",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| {
            Ok(AssetRefRow {
                id: r.get(0)?,
                asset_id: r.get(1)?,
                ref_kind: r.get(2)?,
                target_uri: r.get(3)?,
                title: r.get(4)?,
                anchor_json: r.get(5)?,
                note: r.get(6)?,
                verified_at_ms: r.get(7)?,
                updated_at_ms: r.get(8)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// Look up `asset_refs` by `target_uri`, strictly filtering out deleted, Private Vault,
    /// and `NO_MCP` assets (zero existence oracle leakage).
    pub fn load_asset_refs_by_uri(&self, target_uri: &str) -> StoreResult<Vec<AssetRefRow>> {
        let restricted = self.load_restricted_asset_ids()?;
        let mut stmt = self.conn.prepare(
            "SELECT r.id, r.asset_id, r.ref_kind, r.target_uri, r.title,
                    r.anchor_json, r.note, r.verified_at_ms, r.updated_at_ms
             FROM asset_refs r
             JOIN assets a ON a.id = r.asset_id
             WHERE r.target_uri = ?1 AND a.is_deleted = 0
             ORDER BY r.updated_at_ms DESC, r.id ASC",
        )?;
        let mut out = Vec::new();
        let mut rows = stmt.query(params![target_uri])?;
        while let Some(r) = rows.next()? {
            let aid: String = r.get(1)?;
            if restricted.contains(&aid) {
                continue;
            }
            out.push(AssetRefRow {
                id: r.get(0)?,
                asset_id: aid,
                ref_kind: r.get(2)?,
                target_uri: r.get(3)?,
                title: r.get(4)?,
                anchor_json: r.get(5)?,
                note: r.get(6)?,
                verified_at_ms: r.get(7)?,
                updated_at_ms: r.get(8)?,
            });
        }
        Ok(out)
    }

    /// Aggregate all cross-graph appearances of `asset_id` (`moodboards`, `visual_trails`,
    /// `asset_refs`, `asset_links`) in a single call, strictly filtering Private Vault & `NO_MCP`
    /// assets (both the target asset itself and any peer assets in links/edges).
    pub fn load_asset_appearances(&self, asset_id: &str) -> StoreResult<AssetAppearances> {
        let restricted = self.load_restricted_asset_ids()?;
        if restricted.contains(asset_id) {
            return Ok(AssetAppearances {
                asset_id: asset_id.to_string(),
                moodboards: Vec::new(),
                visual_trails: Vec::new(),
                asset_refs: Vec::new(),
                asset_links: Vec::new(),
                filtered: true,
            });
        }

        // 1. Moodboards containing this asset (and count non-restricted connected edges)
        let mut moodboards = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT n.board_id, m.name, n.id, n.kind, n.note, m.updated_at_ms
                 FROM moodboard_nodes n
                 JOIN moodboards m ON m.id = n.board_id
                 WHERE n.asset_id = ?1
                 ORDER BY m.updated_at_ms DESC, m.id ASC, n.id ASC",
            )?;
            let mut edge_stmt = self.conn.prepare(
                "SELECT CASE WHEN e.from_node_id = ?1 THEN nt.asset_id ELSE nf.asset_id END AS peer_aid
                 FROM moodboard_edges e
                 JOIN moodboard_nodes nf ON nf.id = e.from_node_id
                 JOIN moodboard_nodes nt ON nt.id = e.to_node_id
                 WHERE e.from_node_id = ?1 OR e.to_node_id = ?1",
            )?;
            let mut rows = stmt.query(params![asset_id])?;
            while let Some(r) = rows.next()? {
                let node_id: String = r.get(2)?;
                let mut edge_count = 0usize;
                let mut erows = edge_stmt.query(params![&node_id])?;
                while let Some(er) = erows.next()? {
                    let peer_aid: String = er.get(0)?;
                    if peer_aid.is_empty() || !restricted.contains(&peer_aid) {
                        edge_count += 1;
                    }
                }
                moodboards.push(AssetMoodboardAppearance {
                    board_id: r.get(0)?,
                    board_name: r.get(1)?,
                    node_id,
                    kind: r.get(3)?,
                    note: r.get(4)?,
                    edge_count,
                    updated_at_ms: r.get(5)?,
                });
            }
        }

        // 2. Visual trails containing this asset
        let mut visual_trails = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT s.trail_id, t.name, s.id, s.parent_step_id, s.anchor_uri, s.note, s.sort_order, s.created_at_ms
                 FROM trail_steps s
                 JOIN visual_trails t ON t.id = s.trail_id
                 WHERE s.asset_id = ?1
                 ORDER BY t.updated_at_ms DESC, s.sort_order ASC, s.id ASC",
            )?;
            let mut rows = stmt.query(params![asset_id])?;
            while let Some(r) = rows.next()? {
                visual_trails.push(AssetTrailAppearance {
                    trail_id: r.get(0)?,
                    trail_name: r.get(1)?,
                    step_id: r.get(2)?,
                    parent_step_id: r.get(3)?,
                    anchor_uri: r.get(4)?,
                    note: r.get(5)?,
                    sort_order: r.get(6)?,
                    created_at_ms: r.get(7)?,
                });
            }
        }

        // 3. Asset refs (cross-modal excerpts + external project backlinks)
        let asset_refs = self.load_asset_refs(asset_id)?;

        // 4. Bidirectional asset links (strictly filtering restricted & deleted peer assets)
        let mut asset_links = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT l.src_asset_id, l.dst_asset_id, l.link_kind, l.meta_json, l.created_at_ms,
                        sa.is_deleted, da.is_deleted
                 FROM asset_links l
                 JOIN assets sa ON sa.id = l.src_asset_id
                 JOIN assets da ON da.id = l.dst_asset_id
                 WHERE l.src_asset_id = ?1 OR l.dst_asset_id = ?1
                 ORDER BY l.created_at_ms DESC",
            )?;
            let mut rows = stmt.query(params![asset_id])?;
            while let Some(r) = rows.next()? {
                let src: String = r.get(0)?;
                let dst: String = r.get(1)?;
                let src_del: i64 = r.get(5)?;
                let dst_del: i64 = r.get(6)?;
                if src_del != 0 || dst_del != 0 {
                    continue;
                }
                let (peer, dir) = if src == asset_id {
                    (dst.clone(), "outgoing")
                } else {
                    (src.clone(), "incoming")
                };
                if restricted.contains(&peer) {
                    continue;
                }
                asset_links.push(AssetLinkAppearance {
                    src_asset_id: src,
                    dst_asset_id: dst,
                    peer_asset_id: peer,
                    direction: dir.to_string(),
                    link_kind: r.get(2)?,
                    meta_json: r.get(3)?,
                    created_at_ms: r.get(4)?,
                });
            }
        }

        Ok(AssetAppearances {
            asset_id: asset_id.to_string(),
            moodboards,
            visual_trails,
            asset_refs,
            asset_links,
            filtered: false,
        })
    }

    /// Zero-slot workflow_get dispatcher for Schema v4 graph, appearances, trails & preservation
    /// sections (mirrored after `revisions_workflow_get_json` and invoked by `trove-ffi`).
    pub fn graph_workflow_get_json(&self, section: &str) -> Option<StoreResult<Value>> {
        let trimmed = section.trim();
        let low = trimmed.to_ascii_lowercase();

        if let Some(bid) = trimmed
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("moodboard_edges"))
            .map(|(_, v)| v.trim())
        {
            return Some(
                self.load_moodboard_edges(bid)
                    .map(|edges| json!({ "boardId": bid, "edges": edges })),
            );
        }
        if let Some(aid) = trimmed
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("asset_refs"))
            .map(|(_, v)| v.trim())
        {
            return Some(
                self.load_asset_refs(aid)
                    .map(|refs| json!({ "assetId": aid, "refs": refs })),
            );
        }
        if let Some(uri) = trimmed
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("asset_refs_by_uri"))
            .map(|(_, v)| v.trim())
        {
            return Some(
                self.load_asset_refs_by_uri(uri)
                    .map(|refs| json!({ "targetUri": uri, "refs": refs })),
            );
        }
        if let Some(aid) = trimmed
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("asset_appearances"))
            .map(|(_, v)| v.trim())
        {
            return Some(
                self.load_asset_appearances(aid)
                    .and_then(|app| Ok(serde_json::to_value(app)?)),
            );
        }
        if matches!(low.as_str(), "trails" | "visual_trails") {
            return Some(
                self.load_visual_trail_summaries()
                    .map(|trails| json!({ "trails": trails })),
            );
        }
        if let Some(tid) = trimmed
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("trail"))
            .map(|(_, v)| v.trim())
        {
            return Some(
                self.load_visual_trail_detail(tid)
                    .and_then(|detail| Ok(serde_json::to_value(detail)?)),
            );
        }
        if let Some(tid) = trimmed
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("trail_steps"))
            .map(|(_, v)| v.trim())
        {
            return Some(
                self.load_trail_steps(tid)
                    .map(|steps| json!({ "trailId": tid, "steps": steps })),
            );
        }
        if matches!(low.as_str(), "preservation_summary" | "asset_preservation_summary") {
            return Some(
                self.load_preservation_summary()
                    .and_then(|sum| Ok(serde_json::to_value(sum)?)),
            );
        }
        if let Some(aid) = trimmed
            .split_once(':')
            .filter(|(k, _)| {
                k.eq_ignore_ascii_case("preservation")
                    || k.eq_ignore_ascii_case("asset_preservation")
            })
            .map(|(_, v)| v.trim())
        {
            return Some(self.load_asset_preservation_detail(aid));
        }
        None
    }
}

pub(super) fn validate_link_kind(kind: &str) -> StoreResult<()> {
    const ALLOWED: &[&str] = &[
        "prompt_output",
        "workflow_output",
        "model_sample",
        "book_excerpt",
        "lut_reference",
        "derived_from",
        "related",
    ];
    if ALLOWED.contains(&kind) {
        Ok(())
    } else {
        Err(StoreError::InvalidArgument(format!(
            "unsupported link_kind: {kind}"
        )))
    }
}

#[cfg(test)]
mod tests;
