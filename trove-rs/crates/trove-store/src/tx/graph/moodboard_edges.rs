//! Keep board connectors and their corresponding asset links in one transaction.

use super::*;

fn map_edge_relation_to_link_kind(relation_kind: &str) -> &'static str {
    match relation_kind.trim().to_ascii_lowercase().as_str() {
        "prompt_output" => "prompt_output",
        "workflow_output" => "workflow_output",
        "model_sample" => "model_sample",
        "book_excerpt" => "book_excerpt",
        "lut_reference" => "lut_reference",
        "derived" | "derived_from" => "derived_from",
        _ => "related",
    }
}

fn edge_owned_by(meta_json: Option<&str>, edge_id: &str) -> bool {
    let Some(raw) = meta_json else { return false };
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(raw) else {
        return false;
    };
    map.get("source").and_then(Value::as_str) == Some("moodboard_edge")
        && map.get("edgeId").and_then(Value::as_str) == Some(edge_id)
}

pub(super) fn edge_id_from_link_meta(meta_json: Option<&str>) -> Option<String> {
    let raw = meta_json?;
    let Value::Object(map) = serde_json::from_str::<Value>(raw).ok()? else {
        return None;
    };
    if map.get("source").and_then(Value::as_str) == Some("moodboard_edge") {
        map.get("edgeId")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    } else {
        None
    }
}

fn resolve_moodboard_edge_asset_pair(
    conn: &Connection,
    from_node_id: &str,
    to_node_id: &str,
) -> StoreResult<Option<(String, String)>> {
    let from_aid: Option<String> = conn
        .prepare_cached("SELECT asset_id FROM moodboard_nodes WHERE id = ?1")?
        .query_row(params![from_node_id], |r| r.get(0))
        .optional()?;
    let to_aid: Option<String> = conn
        .prepare_cached("SELECT asset_id FROM moodboard_nodes WHERE id = ?1")?
        .query_row(params![to_node_id], |r| r.get(0))
        .optional()?;
    let (Some(src), Some(dst)) = (from_aid, to_aid) else {
        return Ok(None);
    };
    let src = src.trim().to_string();
    let dst = dst.trim().to_string();
    if src.is_empty() || dst.is_empty() || src == dst {
        return Ok(None);
    }
    if !asset_exists(conn, &src)? || !asset_exists(conn, &dst)? {
        return Ok(None);
    }
    Ok(Some((src, dst)))
}

fn refresh_moodboard_edge_trait_in_tx(tx: &Transaction<'_>, asset_id: &str) -> StoreResult<()> {
    if asset_id.trim().is_empty() {
        return Ok(());
    }
    let has_any: bool = tx
        .prepare_cached(
            "SELECT 1 FROM moodboard_edges e
             JOIN moodboard_nodes n ON (n.id = e.from_node_id OR n.id = e.to_node_id)
             WHERE n.asset_id = ?1 LIMIT 1",
        )?
        .query_row(params![asset_id], |_| Ok(true))
        .optional()?
        .unwrap_or(false);
    set_asset_trait_ext_bit_in_tx(
        tx,
        asset_id,
        trove_types::trait_ext_bits::HAS_MOODBOARD_EDGES,
        has_any,
    )
}

fn remove_synced_asset_link_for_edge_in_tx(
    tx: &Transaction<'_>,
    edge_id: &str,
    from_node_id: &str,
    to_node_id: &str,
    relation_kind: &str,
    now: i64,
    touched: &mut BTreeSet<String>,
) -> StoreResult<()> {
    let Some((src_aid, dst_aid)) = resolve_moodboard_edge_asset_pair(tx, from_node_id, to_node_id)?
    else {
        return Ok(());
    };
    let link_kind = map_edge_relation_to_link_kind(relation_kind);
    let existing_meta: Option<Option<String>> = tx
        .prepare_cached(
            "SELECT meta_json FROM asset_links
             WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
        )?
        .query_row(params![&src_aid, &dst_aid, link_kind], |r| r.get(0))
        .optional()?;
    let Some(meta_opt) = existing_meta else {
        return Ok(());
    };
    if !edge_owned_by(meta_opt.as_deref(), edge_id) {
        return Ok(());
    }

    // Check if another active `sync_asset_link = 1` moodboard edge still connects the same asset pair & kind.
    let replacement: Option<(String, String, String, String, String)> = {
        let mut stmt = tx.prepare_cached(
            "SELECT e.id, e.board_id, e.relation_kind, e.label, e.color_hex
             FROM moodboard_edges e
             JOIN moodboard_nodes nf ON nf.id = e.from_node_id
             JOIN moodboard_nodes nt ON nt.id = e.to_node_id
             WHERE e.id != ?1 AND e.sync_asset_link = 1
               AND nf.asset_id = ?2 AND nt.asset_id = ?3
             ORDER BY e.updated_at_ms DESC",
        )?;
        let mut rows = stmt.query(params![edge_id, &src_aid, &dst_aid])?;
        let mut found = None;
        while let Some(r) = rows.next()? {
            let rk: String = r.get(2)?;
            if map_edge_relation_to_link_kind(&rk) == link_kind {
                found = Some((r.get(0)?, r.get(1)?, rk, r.get(3)?, r.get(4)?));
                break;
            }
        }
        found
    };

    if let Some((rep_id, rep_board, rep_rk, rep_lbl, rep_color)) = replacement {
        let rep_meta = json!({
            "source": "moodboard_edge",
            "edgeId": rep_id,
            "boardId": rep_board,
            "relationKind": rep_rk,
            "label": rep_lbl,
            "colorHex": rep_color,
        })
        .to_string();
        tx.prepare_cached(
            "UPDATE asset_links SET meta_json = ?1, created_at_ms = ?2
             WHERE src_asset_id = ?3 AND dst_asset_id = ?4 AND link_kind = ?5",
        )?
        .execute(params![rep_meta, now, &src_aid, &dst_aid, link_kind])?;
    } else {
        tx.prepare_cached(
            "DELETE FROM asset_links
             WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
        )?
        .execute(params![&src_aid, &dst_aid, link_kind])?;
        let ekey = format!("{dst_aid}:{link_kind}");
        sync::record_tombstone_in_tx(tx, "edge:asset_link", &src_aid, &ekey, now)?;
        touched.insert(src_aid);
        touched.insert(dst_aid);
    }
    Ok(())
}

pub(crate) fn cleanup_moodboard_edges_before_board_delete_in_tx(
    tx: &Transaction<'_>,
    board_id: &str,
    now: i64,
    touched_assets: &mut Vec<String>,
) -> StoreResult<()> {
    let edges: Vec<(String, String, String, String, bool)> = {
        let mut stmt = tx.prepare_cached(
            "SELECT id, from_node_id, to_node_id, relation_kind, sync_asset_link
             FROM moodboard_edges WHERE board_id = ?1",
        )?;
        let rows = stmt.query_map(params![board_id], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get::<_, i64>(4)? != 0,
            ))
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let mut touched_set: BTreeSet<String> = BTreeSet::new();
    for (eid, from_nid, to_nid, rk, sync_link) in edges {
        sync::record_tombstone_in_tx(tx, "edge:moodboard_edge", board_id, &eid, now)?;
        if sync_link {
            remove_synced_asset_link_for_edge_in_tx(
                tx,
                &eid,
                &from_nid,
                &to_nid,
                &rk,
                now,
                &mut touched_set,
            )?;
        }
    }
    for aid in touched_set {
        touched_assets.push(aid);
    }
    Ok(())
}

fn upsert_moodboard_edge_in_tx(
    tx: &Transaction<'_>,
    edge: &MoodboardEdgeRow,
    now: i64,
) -> StoreResult<MoodboardEdgeUpsertResult> {
    if edge.id.trim().is_empty()
        || edge.board_id.trim().is_empty()
        || edge.from_node_id.trim().is_empty()
        || edge.to_node_id.trim().is_empty()
        || edge.relation_kind.trim().is_empty()
    {
        return Err(StoreError::InvalidArgument(
            "moodboard edge id, board_id, from_node_id, to_node_id, and relation_kind cannot be empty".into(),
        ));
    }
    if edge.from_node_id == edge.to_node_id {
        return Err(StoreError::InvalidArgument(
            "moodboard edge cannot connect a node to itself".into(),
        ));
    }

    let prev: Option<(String, String, String, bool)> = tx
        .prepare_cached(
            "SELECT from_node_id, to_node_id, relation_kind, sync_asset_link
             FROM moodboard_edges WHERE id = ?1",
        )?
        .query_row(params![&edge.id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get::<_, i64>(3)? != 0))
        })
        .optional()?;

    let ts = if edge.updated_at_ms > 0 {
        edge.updated_at_ms
    } else {
        now
    };
    let mut saved = edge.clone();
    saved.updated_at_ms = ts;

    tx.prepare_cached(
        "INSERT INTO moodboard_edges (
            id, board_id, from_node_id, to_node_id, relation_kind,
            label, color_hex, sync_asset_link, updated_at_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
         ON CONFLICT(id) DO UPDATE SET
            board_id = excluded.board_id,
            from_node_id = excluded.from_node_id,
            to_node_id = excluded.to_node_id,
            relation_kind = excluded.relation_kind,
            label = excluded.label,
            color_hex = excluded.color_hex,
            sync_asset_link = excluded.sync_asset_link,
            updated_at_ms = excluded.updated_at_ms",
    )?
    .execute(params![
        &saved.id,
        &saved.board_id,
        &saved.from_node_id,
        &saved.to_node_id,
        &saved.relation_kind,
        &saved.label,
        &saved.color_hex,
        i64::from(saved.sync_asset_link),
        saved.updated_at_ms,
    ])?;
    sync::clear_tombstone_in_tx(tx, "edge:moodboard_edge", &saved.board_id, &saved.id)?;

    let mut touched_set: BTreeSet<String> = BTreeSet::new();

    // If an older synced asset_link belonged to this edge with different endpoints/kind (or sync disabled), clean it up.
    if let Some((old_from, old_to, old_rk, old_sync)) = prev {
        if old_sync {
            let new_kind = map_edge_relation_to_link_kind(&saved.relation_kind);
            let old_kind = map_edge_relation_to_link_kind(&old_rk);
            if !saved.sync_asset_link
                || old_from != saved.from_node_id
                || old_to != saved.to_node_id
                || old_kind != new_kind
            {
                remove_synced_asset_link_for_edge_in_tx(
                    tx,
                    &saved.id,
                    &old_from,
                    &old_to,
                    &old_rk,
                    now,
                    &mut touched_set,
                )?;
            }
        }
        if let Some((oa, ob)) = resolve_moodboard_edge_asset_pair(tx, &old_from, &old_to)? {
            refresh_moodboard_edge_trait_in_tx(tx, &oa)?;
            refresh_moodboard_edge_trait_in_tx(tx, &ob)?;
            touched_set.insert(oa);
            touched_set.insert(ob);
        }
    }

    let mut synced_asset_link = false;
    if let Some((src_aid, dst_aid)) =
        resolve_moodboard_edge_asset_pair(tx, &saved.from_node_id, &saved.to_node_id)?
    {
        if saved.sync_asset_link {
            let link_kind = map_edge_relation_to_link_kind(&saved.relation_kind);
            let meta_json = json!({
                "source": "moodboard_edge",
                "edgeId": saved.id,
                "boardId": saved.board_id,
                "relationKind": saved.relation_kind,
                "label": saved.label,
                "colorHex": saved.color_hex,
            })
            .to_string();
            let existing_meta: Option<Option<String>> = tx
                .prepare_cached(
                    "SELECT meta_json FROM asset_links
                     WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?
                .query_row(params![&src_aid, &dst_aid, link_kind], |r| r.get(0))
                .optional()?;
            match existing_meta {
                None => {
                    tx.prepare_cached(
                        "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                         VALUES (?1, ?2, ?3, ?4, ?5)",
                    )?
                    .execute(params![&src_aid, &dst_aid, link_kind, &meta_json, ts])?;
                }
                Some(prev_meta) => {
                    if prev_meta.as_deref().map(str::trim).unwrap_or("").is_empty()
                        || edge_owned_by(prev_meta.as_deref(), &saved.id)
                        || edge_id_from_link_meta(prev_meta.as_deref()).is_some()
                    {
                        tx.prepare_cached(
                            "UPDATE asset_links SET meta_json = ?1, created_at_ms = ?2
                             WHERE src_asset_id = ?3 AND dst_asset_id = ?4 AND link_kind = ?5",
                        )?
                        .execute(params![&meta_json, ts, &src_aid, &dst_aid, link_kind])?;
                    }
                }
            }
            let ekey = format!("{dst_aid}:{link_kind}");
            sync::clear_tombstone_in_tx(tx, "edge:asset_link", &src_aid, &ekey)?;
            synced_asset_link = true;
        }
        refresh_moodboard_edge_trait_in_tx(tx, &src_aid)?;
        refresh_moodboard_edge_trait_in_tx(tx, &dst_aid)?;
        touched_set.insert(src_aid);
        touched_set.insert(dst_aid);
    }

    Ok(MoodboardEdgeUpsertResult {
        edge: saved,
        synced_asset_link,
        touched_asset_ids: touched_set.into_iter().collect(),
    })
}

impl Store {
    /// Upsert a `moodboard_edges` row; when `sync_asset_link == true`, automatically syncs
    /// to `asset_links` and clears/records `sync_tombstones` inside the same ACID transaction.
    pub fn upsert_moodboard_edge_ex(
        &mut self,
        edge: &MoodboardEdgeRow,
    ) -> StoreResult<MoodboardEdgeUpsertResult> {
        self.run_tx(|tx, now| upsert_moodboard_edge_in_tx(tx, edge, now))
    }

    pub fn upsert_moodboard_edge(&mut self, edge: &MoodboardEdgeRow) -> StoreResult<()> {
        self.upsert_moodboard_edge_ex(edge).map(|_| ())
    }

    /// Delete a `moodboard_edges` row, record `sync_tombstones`, and remove its synced `asset_links`
    /// row (plus `edge:asset_link` tombstone) when owned by this edge. Returns `(deleted, touched_asset_ids)`.
    pub fn delete_moodboard_edge_ex(&mut self, edge_id: &str) -> StoreResult<(bool, Vec<String>)> {
        self.run_tx(|tx, now| {
            let existing: Option<(String, String, String, String, bool)> = tx
                .prepare_cached(
                    "SELECT board_id, from_node_id, to_node_id, relation_kind, sync_asset_link
                     FROM moodboard_edges WHERE id = ?1",
                )?
                .query_row(params![edge_id], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get::<_, i64>(4)? != 0,
                    ))
                })
                .optional()?;
            let n = tx
                .prepare_cached("DELETE FROM moodboard_edges WHERE id = ?1")?
                .execute(params![edge_id])?;
            let mut touched_set: BTreeSet<String> = BTreeSet::new();
            if let Some((bid, from_nid, to_nid, rk, sync_link)) = existing {
                sync::record_tombstone_in_tx(tx, "edge:moodboard_edge", &bid, edge_id, now)?;
                if sync_link {
                    remove_synced_asset_link_for_edge_in_tx(
                        tx,
                        edge_id,
                        &from_nid,
                        &to_nid,
                        &rk,
                        now,
                        &mut touched_set,
                    )?;
                }
                if let Some((a, b)) = resolve_moodboard_edge_asset_pair(tx, &from_nid, &to_nid)? {
                    refresh_moodboard_edge_trait_in_tx(tx, &a)?;
                    refresh_moodboard_edge_trait_in_tx(tx, &b)?;
                    touched_set.insert(a);
                    touched_set.insert(b);
                }
            }
            Ok((n > 0, touched_set.into_iter().collect()))
        })
    }

    pub fn delete_moodboard_edge(&mut self, edge_id: &str) -> StoreResult<bool> {
        self.delete_moodboard_edge_ex(edge_id).map(|(deleted, _)| deleted)
    }

    /// One-time batch migration from legacy `STATE_DIR/moodboard_connectors.json` into SQLite
    /// `moodboard_edges` (skipping orphaned board/node references and optionally deduplicating).
    pub fn migrate_legacy_moodboard_connectors(
        &mut self,
        edges: &[MoodboardEdgeRow],
        skip_existing: bool,
        mark_migrated: bool,
    ) -> StoreResult<MoodboardEdgeMigrateReport> {
        self.run_tx(|tx, now| {
            let already_migrated = tx
                .prepare_cached(
                    "SELECT 1 FROM workflow_kv WHERE section = 'migrations' AND key = 'moodboard_connectors_v4' LIMIT 1",
                )?
                .query_row([], |_| Ok(true))
                .optional()?
                .unwrap_or(false);

            let mut imported = 0usize;
            let mut skipped = 0usize;
            let mut synced_asset_links = 0usize;
            let mut touched_set: BTreeSet<String> = BTreeSet::new();

            for raw in edges {
                if raw.board_id.trim().is_empty()
                    || raw.from_node_id.trim().is_empty()
                    || raw.to_node_id.trim().is_empty()
                    || raw.from_node_id == raw.to_node_id
                {
                    skipped += 1;
                    continue;
                }
                // Verify board & both nodes still exist (legacy JSON often contains pruned nodes).
                let valid_nodes: bool = tx
                    .prepare_cached(
                        "SELECT
                            (SELECT COUNT(*) FROM moodboards WHERE id = ?1)
                            + (SELECT COUNT(*) FROM moodboard_nodes WHERE id = ?2 AND board_id = ?1)
                            + (SELECT COUNT(*) FROM moodboard_nodes WHERE id = ?3 AND board_id = ?1)",
                    )?
                    .query_row(params![&raw.board_id, &raw.from_node_id, &raw.to_node_id], |r| {
                        r.get::<_, i64>(0)
                    })?
                    == 3;
                if !valid_nodes {
                    skipped += 1;
                    continue;
                }

                if skip_existing {
                    let exists: bool = tx
                        .prepare_cached(
                            "SELECT 1 FROM moodboard_edges
                             WHERE id = ?1
                                OR (board_id = ?2 AND (
                                    (from_node_id = ?3 AND to_node_id = ?4)
                                    OR (from_node_id = ?4 AND to_node_id = ?3)
                                ))
                             LIMIT 1",
                        )?
                        .query_row(
                            params![&raw.id, &raw.board_id, &raw.from_node_id, &raw.to_node_id],
                            |_| Ok(true),
                        )
                        .optional()?
                        .unwrap_or(false);
                    if exists {
                        skipped += 1;
                        continue;
                    }
                }

                let mut edge = raw.clone();
                if edge.id.trim().is_empty() {
                    edge.id = gen_prefixed_id("mbe");
                }
                if edge.relation_kind.trim().is_empty() {
                    edge.relation_kind = "related".to_string();
                }
                if edge.color_hex.trim().is_empty() {
                    edge.color_hex = "#38BDF8".to_string();
                }
                let res = upsert_moodboard_edge_in_tx(tx, &edge, now)?;
                imported += 1;
                if res.synced_asset_link {
                    synced_asset_links += 1;
                }
                for aid in res.touched_asset_ids {
                    touched_set.insert(aid);
                }
            }

            if mark_migrated {
                let marker = json!({
                    "migratedAtMs": now,
                    "imported": imported,
                    "skipped": skipped,
                    "syncedAssetLinks": synced_asset_links,
                })
                .to_string();
                kv_set_json(tx, "migrations", "moodboard_connectors_v4", &marker, now)?;
            }

            Ok(MoodboardEdgeMigrateReport {
                imported,
                skipped,
                synced_asset_links,
                already_migrated,
                touched_asset_ids: touched_set.into_iter().collect(),
            })
        })
    }

    pub fn load_moodboard_edges(&self, board_id: &str) -> StoreResult<Vec<MoodboardEdgeRow>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, board_id, from_node_id, to_node_id, relation_kind,
                    label, color_hex, sync_asset_link, updated_at_ms
             FROM moodboard_edges WHERE board_id = ?1 ORDER BY updated_at_ms ASC, id ASC",
        )?;
        let rows = stmt.query_map(params![board_id], |r| {
            Ok(MoodboardEdgeRow {
                id: r.get(0)?,
                board_id: r.get(1)?,
                from_node_id: r.get(2)?,
                to_node_id: r.get(3)?,
                relation_kind: r.get(4)?,
                label: r.get(5)?,
                color_hex: r.get(6)?,
                sync_asset_link: r.get::<_, i64>(7)? != 0,
                updated_at_ms: r.get(8)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}
