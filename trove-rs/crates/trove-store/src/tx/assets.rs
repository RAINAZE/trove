//! Asset CRUD, batch updates, file moves, quarantine/deletes, virtual & compound assets.

use super::*;

/// Compute canonical SHA-256 over a virtual/inline payload's `(body_text, body_json)` fields.
pub fn compute_payload_content_sha256(body_text: &str, body_json: Option<&str>) -> [u8; 32] {
    match body_json.filter(|s| !s.is_empty()) {
        None => crate::sha256_bytes(body_text.as_bytes()),
        Some(bj) if body_text.is_empty() => crate::sha256_bytes(bj.as_bytes()),
        Some(bj) => {
            let mut buf = Vec::with_capacity(body_text.len() + 1 + bj.len());
            buf.extend_from_slice(body_text.as_bytes());
            buf.push(0u8);
            buf.extend_from_slice(bj.as_bytes());
            crate::sha256_bytes(&buf)
        }
    }
}

/// Cascade-clean all `workflow_kv` orphan entries referencing any asset in `asset_ids` inside the
/// caller's open SQLite transaction:
/// 1. Direct per-asset keys in sections `watch_stats`, `video_bookmarks`, `font_activated`.
/// 2. Array / object references in `shelf` and `collected_source_urls`.
pub(crate) fn cleanup_workflow_kv_for_deleted_assets_in_tx(
    tx: &Transaction<'_>,
    asset_ids: &[String],
) -> StoreResult<()> {
    if asset_ids.is_empty() {
        return Ok(());
    }
    let id_set: HashSet<&str> = asset_ids.iter().map(String::as_str).collect();
    {
        let mut del_direct = tx.prepare_cached(
            "DELETE FROM workflow_kv
             WHERE section IN ('watch_stats', 'video_bookmarks', 'font_activated')
               AND key = ?1",
        )?;
        for aid in &id_set {
            del_direct.execute(params![*aid])?;
        }
    }

    // Scrub deleted asset IDs from `shelf` rows (supports JSON string arrays and object arrays).
    let shelf_rows: Vec<(String, String, i64)> = {
        let mut sel = tx.prepare_cached(
            "SELECT key, value_json, updated_at_ms FROM workflow_kv WHERE section = 'shelf'",
        )?;
        let rows = sel.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    for (k, raw_json, upd_ms) in shelf_rows {
        let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(&raw_json) else {
            continue;
        };
        let orig_len = arr.len();
        let filtered: Vec<Value> = arr
            .into_iter()
            .filter(|item| match item {
                Value::String(s) => !id_set.contains(s.as_str()),
                Value::Object(map) => {
                    let item_id = map
                        .get("id")
                        .or_else(|| map.get("assetId"))
                        .or_else(|| map.get("itemId"))
                        .and_then(Value::as_str);
                    item_id.is_none_or(|s| !id_set.contains(s))
                }
                _ => true,
            })
            .collect();
        if filtered.len() != orig_len {
            let next_json = serde_json::to_string(&Value::Array(filtered))?;
            kv_set_json(tx, "shelf", &k, &next_json, upd_ms.max(now_ms()))?;
        }
    }

    // Scrub deleted asset IDs from `collected_source_urls` (`[[url, asset_id], ...]` or `{url: asset_id}`).
    let csu_rows: Vec<(String, String, i64)> = {
        let mut sel = tx.prepare_cached(
            "SELECT key, value_json, updated_at_ms FROM workflow_kv WHERE section = 'collected_source_urls'",
        )?;
        let rows = sel.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    for (k, raw_json, upd_ms) in csu_rows {
        match serde_json::from_str::<Value>(&raw_json) {
            Ok(Value::Array(arr)) => {
                let orig_len = arr.len();
                let filtered: Vec<Value> = arr
                    .into_iter()
                    .filter(|pair| {
                        let aid = pair
                            .as_array()
                            .and_then(|a| a.get(1))
                            .and_then(Value::as_str);
                        aid.is_none_or(|s| !id_set.contains(s))
                    })
                    .collect();
                if filtered.len() != orig_len {
                    let next_json = serde_json::to_string(&Value::Array(filtered))?;
                    kv_set_json(tx, "collected_source_urls", &k, &next_json, upd_ms.max(now_ms()))?;
                }
            }
            Ok(Value::Object(mut map)) => {
                let orig_len = map.len();
                map.retain(|_, v| v.as_str().is_none_or(|s| !id_set.contains(s)));
                if map.len() != orig_len {
                    let next_json = serde_json::to_string(&Value::Object(map))?;
                    kv_set_json(tx, "collected_source_urls", &k, &next_json, upd_ms.max(now_ms()))?;
                }
            }
            _ => {}
        }
    }
    Ok(())
}

impl Store {
    /// Atomically insert or overwrite a batch of assets (with folders/tags/EXIF/AI/OCR/people)
    /// inside one `IMMEDIATE` transaction with full Undo + Redo capture.
    pub fn upsert_assets_batch(
        &mut self,
        items: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut redo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut touched_assets = Vec::with_capacity(items.len());

            for item in items {
                if item.asset.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("asset.id cannot be empty".into()));
                }
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                let next_agg = item.to_aggregate();
                write_asset_aggregate(tx, &next_agg, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                });
                touched_assets.push(item.asset.id.clone());
            }

            // Reverse undo order so cascading dependencies unwind cleanly
            undo_ops.reverse();
            Ok(
                UndoTxOutcome::new((), "asset.upsert_batch", undo_ops, redo_ops, touched_assets, Vec::new())
                    .with_fts()
                    .with_xmp()
                    .with_maybe_ensure_fts(),
            )
        })
    }

    /// Load a complete full-fidelity `AssetAggregate` (v1 + v2 + v3 columns and all owned
    /// child tables) for a single asset.
    pub fn load_asset_aggregate_by_id(&self, asset_id: &str) -> StoreResult<Option<AssetAggregate>> {
        load_asset_aggregate(&self.conn, asset_id)
    }

    /// Atomically insert or overwrite a batch of full-fidelity `AssetAggregate` records
    /// (preserving v2/v3 columns, `asset_payloads`, `asset_members`, `asset_quality`,
    /// `asset_ai_enrichment`, `video_keyframes`, `audio_waveforms`, `asset_domain_meta`,
    /// `asset_text_content`, `asset_links`, `ocr`, `shadow_tags`, `person_ids`).
    pub fn upsert_asset_aggregates_batch(
        &mut self,
        items: &[AssetAggregate],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut redo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut touched_assets = Vec::with_capacity(items.len());

            for item in items {
                if item.asset.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("asset.id cannot be empty".into()));
                }
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                write_asset_aggregate(tx, item, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(item.clone()),
                });
                touched_assets.push(item.asset.id.clone());
            }

            undo_ops.reverse();
            Ok(
                UndoTxOutcome::new(
                    (),
                    "asset.upsert_aggregates_batch",
                    undo_ops,
                    redo_ops,
                    touched_assets,
                    Vec::new(),
                )
                .with_fts()
                .with_xmp()
                .with_maybe_ensure_fts(),
            )
        })
    }

    /// Atomically apply partial updates to any number of assets in a single SQLite transaction.
    /// Hot-path optimized: minimal 10-column SELECT + tag-ID cache + chunked prefetch for batches.
    pub fn update_assets_batch(
        &mut self,
        patches: &[AssetPatch],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let xmp_write = self.xmp_mode == crate::XmpMode::ReadWrite;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut undo_ops = Vec::with_capacity(patches.len());
        let mut redo_ops = Vec::with_capacity(patches.len());
        let mut touched_assets = Vec::with_capacity(patches.len());
        let mut tag_cache: HashMap<String, i64> = HashMap::new();

        // Bulk prefetch existing asset rows, tags, and folders when updating >16 assets.
        let bulk_mode = patches.len() > 16;
        let bulk_tags = bulk_mode && patches.iter().any(|p| p.tags.is_some());
        let bulk_folders = bulk_mode && patches.iter().any(|p| p.folder_ids.is_some());
        let mut prefetched_assets: HashMap<
            String,
            (String, i64, i64, bool, Option<i64>, bool, String, String, i64, i64),
        > = if bulk_mode {
            HashMap::with_capacity(patches.len())
        } else {
            HashMap::new()
        };
        let mut prefetched_tags: HashMap<String, Vec<String>> = HashMap::new();
        let mut prefetched_folders: HashMap<String, Vec<String>> = HashMap::new();

        if bulk_mode {
            let mut tag_id_to_name: HashMap<i64, String> = HashMap::new();
            if bulk_tags {
                let mut stmt = tx.prepare_cached("SELECT id, name, name_lower FROM tags")?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let tid: i64 = r.get(0)?;
                    let nm: String = r.get(1)?;
                    let low: String = r.get(2)?;
                    tag_id_to_name.insert(tid, nm);
                    tag_cache.insert(low, tid);
                }
            }
            let ids_slice: Vec<&str> = patches.iter().map(|p| p.asset_id.as_str()).collect();
            for chunk in ids_slice.chunks(500) {
                let placeholders: String = std::iter::repeat_n("?", chunk.len())
                    .collect::<Vec<_>>()
                    .join(",");
                let params_vec = rusqlite::params_from_iter(chunk.iter().copied());
                {
                    let sql = format!(
                        "SELECT id, name, star, triage, is_deleted, deleted_at_ms, \
                         is_missing, url, annotation, ai_privacy, mtime_ms \
                         FROM assets WHERE id IN ({placeholders})"
                    );
                    let mut stmt = tx.prepare(&sql)?;
                    let mut rows = stmt.query(params_vec.clone())?;
                    while let Some(r) = rows.next()? {
                        let aid: String = r.get(0)?;
                        prefetched_assets.insert(
                            aid,
                            (
                                r.get::<_, String>(1)?,
                                r.get::<_, i64>(2)?,
                                r.get::<_, i64>(3)?,
                                r.get::<_, i64>(4)? != 0,
                                r.get::<_, Option<i64>>(5)?,
                                r.get::<_, i64>(6)? != 0,
                                r.get::<_, String>(7)?,
                                r.get::<_, String>(8)?,
                                r.get::<_, i64>(9)?,
                                r.get::<_, i64>(10)?,
                            ),
                        );
                    }
                }
                if bulk_tags {
                    let sql = format!(
                        "SELECT asset_id, tag_id FROM asset_tags WHERE is_shadow = 0 AND asset_id IN ({placeholders})"
                    );
                    let mut stmt = tx.prepare(&sql)?;
                    let mut rows = stmt.query(params_vec.clone())?;
                    while let Some(r) = rows.next()? {
                        let aid: String = r.get(0)?;
                        let tid: i64 = r.get(1)?;
                        if let Some(nm) = tag_id_to_name.get(&tid) {
                            prefetched_tags.entry(aid).or_default().push(nm.clone());
                        }
                    }
                }
                if bulk_folders {
                    let sql = format!(
                        "SELECT asset_id, folder_id FROM asset_folders WHERE asset_id IN ({placeholders})"
                    );
                    let mut stmt = tx.prepare(&sql)?;
                    let mut rows = stmt.query(params_vec)?;
                    while let Some(r) = rows.next()? {
                        let aid: String = r.get(0)?;
                        let fid: String = r.get(1)?;
                        prefetched_folders.entry(aid).or_default().push(fid);
                    }
                }
            }
        }

        const MUT_SEL_SQL: &str = "SELECT name, star, triage, is_deleted, deleted_at_ms, \
             is_missing, url, annotation, ai_privacy, mtime_ms FROM assets WHERE id = ?1";

        for p in patches {
            let (
                prev_name,
                prev_star,
                prev_triage,
                prev_is_deleted,
                prev_deleted_at_ms,
                prev_is_missing,
                prev_url,
                prev_annotation,
                prev_ai_privacy,
                prev_mtime_ms,
            ): (
                String,
                i64,
                i64,
                bool,
                Option<i64>,
                bool,
                String,
                String,
                i64,
                i64,
            ) = if bulk_mode {
                prefetched_assets.remove(&p.asset_id).ok_or_else(|| {
                    StoreError::NotFound(format!("asset not found: {}", p.asset_id))
                })?
            } else {
                let mut stmt = tx.prepare_cached(MUT_SEL_SQL)?;
                let Some(row) = stmt
                    .query_row(params![p.asset_id], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, i64>(1)?,
                            r.get::<_, i64>(2)?,
                            r.get::<_, i64>(3)? != 0,
                            r.get::<_, Option<i64>>(4)?,
                            r.get::<_, i64>(5)? != 0,
                            r.get::<_, String>(6)?,
                            r.get::<_, String>(7)?,
                            r.get::<_, i64>(8)?,
                            r.get::<_, i64>(9)?,
                        ))
                    })
                    .optional()?
                else {
                    return Err(StoreError::NotFound(format!(
                        "asset not found: {}",
                        p.asset_id
                    )));
                };
                row
            };

            let prev_folders: Option<Vec<String>> = if p.folder_ids.is_some() {
                if bulk_folders {
                    Some(prefetched_folders.remove(&p.asset_id).unwrap_or_default())
                } else {
                    let mut stmt = tx.prepare_cached(
                        "SELECT folder_id FROM asset_folders WHERE asset_id = ?1",
                    )?;
                    let rows = stmt
                        .query_map(params![p.asset_id], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    Some(rows)
                }
            } else {
                None
            };

            let prev_tags: Option<Vec<String>> = if p.tags.is_some() {
                if bulk_tags {
                    Some(prefetched_tags.remove(&p.asset_id).unwrap_or_default())
                } else {
                    let mut stmt = tx.prepare_cached(
                        "SELECT t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                         WHERE at.asset_id = ?1 AND at.is_shadow = 0",
                    )?;
                    let rows = stmt
                        .query_map(params![p.asset_id], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    Some(rows)
                }
            } else {
                None
            };

            let prev_shadow_tags: Option<Vec<String>> = if p.shadow_tags.is_some() {
                let mut stmt = tx.prepare_cached(
                    "SELECT t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                     WHERE at.asset_id = ?1 AND at.is_shadow = 1",
                )?;
                let rows = stmt
                    .query_map(params![p.asset_id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                Some(rows)
            } else {
                None
            };

            let next_name = p.name.as_deref().unwrap_or(&prev_name);
            let next_star = p.star.map(|v| v.clamp(0, 5)).unwrap_or(prev_star);
            let next_triage = p.triage.map(|v| v.clamp(0, 2)).unwrap_or(prev_triage);
            let next_del = p.is_deleted.unwrap_or(prev_is_deleted);
            let next_del_ts = p.deleted_at_ms.unwrap_or(prev_deleted_at_ms);
            let next_miss = p.is_missing.unwrap_or(prev_is_missing);
            let next_url = p.url.as_deref().unwrap_or(&prev_url);
            let next_ann = p.annotation.as_deref().unwrap_or(&prev_annotation);
            let next_priv = p.ai_privacy.unwrap_or(prev_ai_privacy);

            {
                let mut upd = tx.prepare_cached(
                    "UPDATE assets SET
                        name = ?1, star = ?2, triage = ?3, is_deleted = ?4,
                        deleted_at_ms = ?5, is_missing = ?6, url = ?7,
                        annotation = ?8, ai_privacy = ?9, mtime_ms = ?10
                     WHERE id = ?11",
                )?;
                upd.execute(params![
                    next_name,
                    next_star,
                    next_triage,
                    if next_del { 1i64 } else { 0i64 },
                    next_del_ts,
                    if next_miss { 1i64 } else { 0i64 },
                    next_url,
                    next_ann,
                    next_priv,
                    now,
                    p.asset_id,
                ])?;
            }

            if let Some(ref fids) = p.folder_ids {
                if let Some(ref prev_f) = prev_folders {
                    // Zero-HashSet diff-based folder update for common small folder lists.
                    let mut del_f_stmt = None;
                    for old_f in prev_f {
                        if !fids.iter().any(|nf| nf.trim() == old_f.as_str()) {
                            let st = match del_f_stmt {
                                Some(ref mut s) => s,
                                None => del_f_stmt.insert(tx.prepare_cached(
                                    "DELETE FROM asset_folders WHERE asset_id = ?1 AND folder_id = ?2",
                                )?),
                            };
                            st.execute(params![p.asset_id, old_f])?;
                            sync::record_tombstone_in_tx(
                                &tx,
                                "edge:asset_folder",
                                &p.asset_id,
                                old_f,
                                now,
                            )?;
                        }
                    }
                    let mut ins_f_stmt = None;
                    for raw_f in fids {
                        let new_f = raw_f.trim();
                        if !new_f.is_empty() && !prev_f.iter().any(|of| of.as_str() == new_f) {
                            let st = match ins_f_stmt {
                                Some(ref mut s) => s,
                                None => ins_f_stmt.insert(tx.prepare_cached(
                                    "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms) \
                                     VALUES (?1, ?2, ?3)",
                                )?),
                            };
                            st.execute(params![p.asset_id, new_f, now])?;
                            sync::clear_tombstone_in_tx(&tx, "edge:asset_folder", &p.asset_id, new_f)?;
                        }
                    }
                } else {
                    replace_asset_folders(&tx, &p.asset_id, fids, now)?;
                }
            }
            if let Some(ref tlist) = p.tags {
                if let Some(ref prev_t) = prev_tags {
                    // Zero-HashSet fast diff tag update for typical tag counts (<= 16):
                    // avoids per-item HashSet + String::to_lowercase heap allocations on 500-item batches.
                    let eq_ci = |a: &str, b: &str| -> bool {
                        if a.is_ascii() && b.is_ascii() {
                            a.eq_ignore_ascii_case(b)
                        } else {
                            a.to_lowercase() == b.to_lowercase()
                        }
                    };
                    if prev_t.len() <= 16 && tlist.len() <= 16 {
                        let mut del_t_stmt = None;
                        for old_t in prev_t {
                            if !tlist.iter().any(|nt| eq_ci(nt.trim(), old_t)) {
                                let low = old_t.to_lowercase();
                                let tid_opt = if let Some(&tid) = tag_cache.get(&low) {
                                    Some(tid)
                                } else {
                                    let fetched = tx
                                        .prepare_cached("SELECT id FROM tags WHERE name_lower = ?1")?
                                        .query_row(params![&low], |r| r.get::<_, i64>(0))
                                        .optional()?;
                                    if let Some(tid) = fetched {
                                        tag_cache.insert(low.clone(), tid);
                                    }
                                    fetched
                                };
                                if let Some(tid) = tid_opt {
                                    let st = match del_t_stmt {
                                        Some(ref mut s) => s,
                                        None => del_t_stmt.insert(tx.prepare_cached(
                                            "DELETE FROM asset_tags WHERE asset_id = ?1 AND tag_id = ?2 AND is_shadow = 0",
                                        )?),
                                    };
                                    st.execute(params![p.asset_id, tid])?;
                                }
                                let ekey = format!("{low}:0");
                                sync::record_tombstone_in_tx(
                                    &tx,
                                    "edge:asset_tag",
                                    &p.asset_id,
                                    &ekey,
                                    now,
                                )?;
                            }
                        }
                        let mut ins_t_stmt = None;
                        for (idx_t, raw) in tlist.iter().enumerate() {
                            let trimmed = raw.trim();
                            if trimmed.is_empty()
                                || prev_t.iter().any(|ot| eq_ci(ot, trimmed))
                                || tlist[..idx_t].iter().any(|pt| eq_ci(pt.trim(), trimmed))
                            {
                                continue;
                            }
                            let tid = ensure_tag_id_cached(&tx, trimmed, now, &mut tag_cache)?;
                            let st = match ins_t_stmt {
                                Some(ref mut s) => s,
                                None => ins_t_stmt.insert(tx.prepare_cached(
                                    "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) \
                                     VALUES (?1, ?2, 0)",
                                )?),
                            };
                            st.execute(params![p.asset_id, tid])?;
                            let ekey = format!("{}:0", trimmed.to_lowercase());
                            sync::clear_tombstone_in_tx(&tx, "edge:asset_tag", &p.asset_id, &ekey)?;
                        }
                    } else {
                        let next_lows: HashSet<String> = tlist
                            .iter()
                            .map(|s| s.trim().to_lowercase())
                            .filter(|s| !s.is_empty())
                            .collect();
                        for old_t in prev_t {
                            let low = old_t.to_lowercase();
                            if !next_lows.contains(&low) {
                                let ekey = format!("{low}:0");
                                sync::record_tombstone_in_tx(
                                    &tx,
                                    "edge:asset_tag",
                                    &p.asset_id,
                                    &ekey,
                                    now,
                                )?;
                            }
                        }
                        for low in &next_lows {
                            let ekey = format!("{low}:0");
                            sync::clear_tombstone_in_tx(&tx, "edge:asset_tag", &p.asset_id, &ekey)?;
                        }
                        replace_asset_tags_cached(&tx, &p.asset_id, tlist, false, now, &mut tag_cache)?;
                    }
                } else {
                    replace_asset_tags_cached(&tx, &p.asset_id, tlist, false, now, &mut tag_cache)?;
                }
            }
            if let Some(ref slist) = p.shadow_tags {
                if let Some(ref prev_s) = prev_shadow_tags {
                    let next_lows: HashSet<String> = slist
                        .iter()
                        .map(|s| s.trim().to_lowercase())
                        .filter(|s| !s.is_empty())
                        .collect();
                    for old_t in prev_s {
                        let low = old_t.to_lowercase();
                        if !next_lows.contains(&low) {
                            let ekey = format!("{low}:1");
                            sync::record_tombstone_in_tx(
                                &tx,
                                "edge:asset_tag",
                                &p.asset_id,
                                &ekey,
                                now,
                            )?;
                        }
                    }
                    for low in &next_lows {
                        let ekey = format!("{low}:1");
                        sync::clear_tombstone_in_tx(&tx, "edge:asset_tag", &p.asset_id, &ekey)?;
                    }
                }
                replace_asset_tags_cached(&tx, &p.asset_id, slist, true, now, &mut tag_cache)?;
            }

            let undo_fields = UndoOp::UpdateAssetFields {
                asset_id: p.asset_id.clone(),
                name: p.name.as_ref().map(|_| prev_name.clone()),
                rel_path: None,
                star: p.star.map(|_| prev_star),
                triage: p.triage.map(|_| prev_triage),
                is_deleted: p.is_deleted.map(|_| prev_is_deleted),
                deleted_at_ms: p.deleted_at_ms.map(|_| prev_deleted_at_ms),
                is_missing: p.is_missing.map(|_| prev_is_missing),
                url: p.url.as_ref().map(|_| prev_url.clone()),
                annotation: p.annotation.as_ref().map(|_| prev_annotation.clone()),
                ai_privacy: p.ai_privacy.map(|_| prev_ai_privacy),
                mtime_ms: Some(prev_mtime_ms),
                folder_ids: prev_folders,
                tags: prev_tags,
                shadow_tags: prev_shadow_tags,
            };
            let redo_fields = UndoOp::UpdateAssetFields {
                asset_id: p.asset_id.clone(),
                name: p.name.clone(),
                rel_path: None,
                star: p.star.map(|v| v.clamp(0, 5)),
                triage: p.triage.map(|v| v.clamp(0, 2)),
                is_deleted: p.is_deleted,
                deleted_at_ms: p.deleted_at_ms,
                is_missing: p.is_missing,
                url: p.url.clone(),
                annotation: p.annotation.clone(),
                ai_privacy: p.ai_privacy,
                mtime_ms: Some(now),
                folder_ids: p.folder_ids.clone(),
                tags: p.tags.clone(),
                shadow_tags: p.shadow_tags.clone(),
            };

            undo_ops.push(undo_fields);
            redo_ops.push(redo_fields);
            touched_assets.push(p.asset_id.clone());
        }

        let fts_touched: Vec<String> = patches
            .iter()
            .filter(|p| {
                p.name.is_some()
                    || p.annotation.is_some()
                    || p.url.is_some()
                    || p.tags.is_some()
                    || p.shadow_tags.is_some()
            })
            .map(|p| p.asset_id.clone())
            .collect();
        if !fts_touched.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &fts_touched)?;
        }
        let op = "asset.update_batch";
        let (seq, history) = commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)?;
        commit_store_tx!(self, tx, now);
        if xmp_write {
            let xmp_ids: Vec<String> = patches
                .iter()
                .filter(|p| p.star.is_some() || p.tags.is_some() || p.annotation.is_some())
                .map(|p| p.asset_id.clone())
                .collect();
            self.sync_xmp_sidecars_for_assets(&xmp_ids);
        }
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: Vec::new(),
            history,
        })
    }

    /// Atomically move/rename a managed or in-place asset's backing file on disk and update
    /// `rel_path` / `name` with symmetric `FsMove` Undo/Redo operations.
    pub fn move_asset_file(
        &mut self,
        asset_id: &str,
        new_rel_path: &str,
        new_name: Option<&str>,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let store_mode = self.mode;
        let root_dir = self.root_dir.clone();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let Some(prev) = load_asset_aggregate(&tx, asset_id)? else {
            return Err(StoreError::NotFound(format!("asset not found: {asset_id}")));
        };
        let base_dir = resolve_asset_base_dir_in_tx(&tx, store_mode, &root_dir, &prev.asset.root_id)?;
        let clean_new_rel = sanitize_relative_asset_path(new_rel_path)?;
        let old_abs = base_dir.join(prev.asset.rel_path.trim_start_matches('/'));
        let new_abs = base_dir.join(&clean_new_rel);
        if !path_is_inside(&old_abs, &base_dir) || !path_is_inside(&new_abs, &base_dir) {
            return Err(StoreError::InvalidArgument(format!(
                "move path escapes asset root: {} -> {}",
                old_abs.display(),
                new_abs.display()
            )));
        }
        if !old_abs.exists() {
            return Err(StoreError::NotFound(format!(
                "source asset file missing: {}",
                old_abs.display()
            )));
        }

        let moved_fs = if old_abs != new_abs {
            move_path_no_overwrite_exdev(&old_abs, &new_abs)?;
            true
        } else {
            false
        };

        let db_and_log = (|| -> StoreResult<(i64, HistoryState, Vec<String>)> {
            let final_name = new_name.unwrap_or(&prev.asset.name).to_string();
            let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&new_abs);
            if store_mode == StoreMode::InPlace {
                tx.execute(
                    "UPDATE assets SET rel_path = ?1, name = ?2, fs_dev = COALESCE(?3, fs_dev),
                        fs_ino = COALESCE(?4, fs_ino), file_mtime_ns = CASE WHEN ?5 > 0 THEN ?5 ELSE file_mtime_ns END,
                        mtime_ms = ?6 WHERE id = ?7",
                    params![clean_new_rel, final_name, fs_dev, fs_ino, file_mtime_ns, now, asset_id],
                )?;
            } else {
                tx.execute(
                    "UPDATE assets SET rel_path = ?1, name = ?2, mtime_ms = ?3 WHERE id = ?4",
                    params![clean_new_rel, final_name, now, asset_id],
                )?;
            }

            let mut touched_folders = Vec::new();
            if store_mode == StoreMode::InPlace {
                if let Ok(tf) = sync_single_asset_fs_folder(&tx, asset_id, &clean_new_rel, now) {
                    touched_folders = tf;
                }
            }

            let old_abs_str = old_abs.to_string_lossy().into_owned();
            let new_abs_str = new_abs.to_string_lossy().into_owned();
            let mut undo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: Some(prev.asset.name.clone()),
                rel_path: Some(prev.asset.rel_path.clone()),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(prev.asset.mtime_ms),
                folder_ids: if store_mode == StoreMode::InPlace {
                    Some(prev.folder_ids.clone())
                } else {
                    None
                },
                tags: None,
                shadow_tags: None,
            }];
            let next_folders_opt = if store_mode == StoreMode::InPlace {
                let mut stmt = tx.prepare_cached("SELECT folder_id FROM asset_folders WHERE asset_id = ?1")?;
                let fids = stmt
                    .query_map(params![asset_id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                Some(fids)
            } else {
                None
            };
            let mut redo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: Some(final_name),
                rel_path: Some(clean_new_rel),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(now),
                folder_ids: next_folders_opt,
                tags: None,
                shadow_tags: None,
            }];
            if moved_fs {
                undo_ops.push(UndoOp::FsMove {
                    from_path: new_abs_str.clone(),
                    to_path: old_abs_str.clone(),
                });
                redo_ops.push(UndoOp::FsMove {
                    from_path: old_abs_str,
                    to_path: new_abs_str,
                });
            }

            let touched_assets = vec![asset_id.to_string()];
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched_assets)?;
            let (seq, history) =
                commit_undo_log_entry(&tx, "asset.move_file", label, &undo_ops, &redo_ops, now)?;
            let _ = Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            );
            Ok((seq, history, touched_folders))
        })();

        let (seq, history, touched_folders) = match db_and_log {
            Ok(v) => v,
            Err(e) => {
                if moved_fs {
                    let _ = move_path_no_overwrite_exdev(&new_abs, &old_abs);
                }
                return Err(e);
            }
        };

        if let Err(e) = tx.commit() {
            if moved_fs {
                let _ = move_path_no_overwrite_exdev(&new_abs, &old_abs);
            }
            return Err(StoreError::Sql(e));
        }
        self.note_local_write_committed(now);

        Ok(MutationReport {
            seq,
            op: "asset.move_file".to_string(),
            label: label.to_string(),
            touched_asset_ids: vec![asset_id.to_string()],
            touched_folder_ids: touched_folders,
            history,
        })
    }


    /// Atomically rename/move a batch of managed or in-place assets `(asset_id, new_rel_path, new_name)`
    /// in a single transaction + single Undo/Redo entry with rollback on partial FS failure.
    pub fn move_assets_batch(
        &mut self,
        moves: &[(String, String, String)],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let store_mode = self.mode;
        let root_dir = self.root_dir.clone();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let asset_sel_sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets WHERE id = ?1");

        let mut undo_ops = Vec::with_capacity(moves.len() * 2);
        let mut redo_ops = Vec::with_capacity(moves.len() * 2);
        let mut touched_assets = Vec::with_capacity(moves.len());
        let mut touched_folders = Vec::new();
        let mut completed_fs: Vec<(std::path::PathBuf, std::path::PathBuf)> = Vec::new();

        let rollback_completed = |completed: &[(PathBuf, PathBuf)]| {
            for (old_p, new_p) in completed.iter().rev() {
                let _ = move_path_no_overwrite_exdev(new_p, old_p);
            }
        };

        for (aid, new_rel_raw, new_name) in moves {
            let new_rel = match sanitize_relative_asset_path(new_rel_raw) {
                Ok(r) => r,
                Err(e) => {
                    rollback_completed(&completed_fs);
                    return Err(e);
                }
            };
            let prev_asset: AssetRow = {
                let mut stmt = tx.prepare_cached(&asset_sel_sql)?;
                let Some(row) = stmt.query_row(params![aid], map_asset_row).optional()? else {
                    rollback_completed(&completed_fs);
                    return Err(StoreError::NotFound(format!("asset not found: {aid}")));
                };
                row
            };

            let base_dir = match resolve_asset_base_dir_in_tx(&tx, store_mode, &root_dir, &prev_asset.root_id) {
                Ok(b) => b,
                Err(e) => {
                    rollback_completed(&completed_fs);
                    return Err(e);
                }
            };
            let old_abs = base_dir.join(prev_asset.rel_path.trim_start_matches('/'));
            let new_abs = base_dir.join(&new_rel);
            if !path_is_inside(&old_abs, &base_dir) || !path_is_inside(&new_abs, &base_dir) {
                rollback_completed(&completed_fs);
                return Err(StoreError::InvalidArgument(format!(
                    "batch move path escapes asset root: {} -> {}",
                    old_abs.display(),
                    new_abs.display()
                )));
            }
            let mut moved_fs = false;
            if old_abs != new_abs && old_abs.exists() {
                if let Err(e) = move_path_no_overwrite_exdev(&old_abs, &new_abs) {
                    rollback_completed(&completed_fs);
                    return Err(e);
                }
                completed_fs.push((old_abs.clone(), new_abs.clone()));
                moved_fs = true;
            }

            {
                let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&new_abs);
                let upd_res = if store_mode == StoreMode::InPlace {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET rel_path = ?1, name = ?2, fs_dev = COALESCE(?3, fs_dev),
                         fs_ino = COALESCE(?4, fs_ino), file_mtime_ns = CASE WHEN ?5 > 0 THEN ?5 ELSE file_mtime_ns END,
                         mtime_ms = ?6 WHERE id = ?7",
                    )?;
                    upd.execute(params![new_rel, new_name, fs_dev, fs_ino, file_mtime_ns, now, aid])
                } else {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET rel_path = ?1, name = ?2, mtime_ms = ?3 WHERE id = ?4",
                    )?;
                    upd.execute(params![new_rel, new_name, now, aid])
                };
                if let Err(e) = upd_res {
                    rollback_completed(&completed_fs);
                    return Err(StoreError::Sql(e));
                }
            }

            if store_mode == StoreMode::InPlace {
                if let Ok(tf) = sync_single_asset_fs_folder(&tx, aid, &new_rel, now) {
                    touched_folders.extend(tf);
                }
            }

            undo_ops.push(UndoOp::UpdateAssetFields {
                asset_id: aid.clone(),
                name: Some(prev_asset.name.clone()),
                rel_path: Some(prev_asset.rel_path.clone()),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(prev_asset.mtime_ms),
                folder_ids: None,
                tags: None,
                shadow_tags: None,
            });
            redo_ops.push(UndoOp::UpdateAssetFields {
                asset_id: aid.clone(),
                name: Some(new_name.clone()),
                rel_path: Some(new_rel),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(now),
                folder_ids: None,
                tags: None,
                shadow_tags: None,
            });
            if moved_fs {
                let old_s = old_abs.to_string_lossy().into_owned();
                let new_s = new_abs.to_string_lossy().into_owned();
                undo_ops.push(UndoOp::FsMove {
                    from_path: new_s.clone(),
                    to_path: old_s.clone(),
                });
                redo_ops.push(UndoOp::FsMove {
                    from_path: old_s,
                    to_path: new_s,
                });
            }
            touched_assets.push(aid.clone());
        }

        let _ = Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched_assets);
        let op = "asset.move_batch";
        let (seq, history) = match commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)
        {
            Ok(v) => v,
            Err(e) => {
                rollback_completed(&completed_fs);
                return Err(e);
            }
        };
        let _ = Store::record_last_writer_in_tx(
            &tx,
            self.device_id.as_deref(),
            self.device_host.as_deref(),
            now,
        );
        if let Err(e) = tx.commit() {
            rollback_completed(&completed_fs);
            return Err(StoreError::Sql(e));
        }
        self.note_local_write_committed(now);

        touched_folders.sort();
        touched_folders.dedup();
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history,
        })
    }

    /// Permanently remove assets from the catalog while moving their backing media files
    /// (primary + all compound `asset_members` companions) into out-of-library `quarantine_dir`,
    /// recording reversible `UpsertAsset` + `FsMove` Undo/Redo ops.
    /// Filesystem rollback runs outside transaction commit so even a failed `tx.commit()` restores disk state.
    pub fn quarantine_delete_assets(
        &mut self,
        asset_ids: &[String],
        quarantine_dir: &Path,
        label: &str,
    ) -> StoreResult<(Vec<String>, MutationReport)> {
        self.ensure_not_conflicted()?;
        fs::create_dir_all(quarantine_dir)?;
        let qdir_buf = quarantine_dir.to_path_buf();
        if !self.quarantine_roots.iter().any(|r| r == &qdir_buf) {
            self.quarantine_roots.push(qdir_buf);
        }

        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let media_root = self.root_dir.join("media");
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let mut undo_ops = Vec::new();
        let mut redo_ops = Vec::new();
        let mut removed_ids = Vec::new();
        let mut completed_fs: Vec<(PathBuf, PathBuf)> = Vec::new();
        let rollback_completed = |completed: &[(PathBuf, PathBuf)]| {
            for (old_p, new_p) in completed.iter().rev() {
                let _ = move_path_no_overwrite_exdev(new_p, old_p);
            }
        };

        let tx_res = (|| -> StoreResult<(i64, HistoryState)> {
            let mut del_stmt = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;
            for aid in asset_ids {
                let Some(prev) = load_asset_aggregate(&tx, aid)? else {
                    continue;
                };

                // Collect primary file + all compound member companion files (deduplicated).
                let mut rel_targets: Vec<(Option<String>, String)> = Vec::new();
                let mut seen_rels: HashSet<String> = HashSet::new();
                let prim_rel = prev.asset.rel_path.trim_start_matches('/').to_string();
                if !prim_rel.is_empty() && seen_rels.insert(prim_rel.clone()) {
                    rel_targets.push((None, prim_rel));
                }
                for m in &prev.members {
                    let mrel = m.rel_path.trim_start_matches('/').to_string();
                    if !mrel.is_empty() && seen_rels.insert(mrel.clone()) {
                        rel_targets.push((Some(m.id.clone()), mrel));
                    }
                }

                for (member_id_opt, rel) in rel_targets {
                    let orig_abs = media_root.join(&rel);
                    if !path_is_inside(&orig_abs, &media_root) {
                        return Err(StoreError::InvalidArgument(format!(
                            "quarantine asset path escapes media root: {}",
                            orig_abs.display()
                        )));
                    }
                    if !orig_abs.exists() {
                        continue;
                    }
                    let fname = orig_abs
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or(aid.as_str());
                    let dst_name = match member_id_opt {
                        None => format!("{aid}__{fname}"),
                        Some(mid) => {
                            let safe_mid: String = mid
                                .chars()
                                .map(|c| {
                                    if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                                        c
                                    } else {
                                        '_'
                                    }
                                })
                                .take(48)
                                .collect();
                            format!("{aid}__{safe_mid}__{fname}")
                        }
                    };
                    let dst = quarantine_dir.join(dst_name);
                    move_path_no_overwrite_exdev(&orig_abs, &dst)?;
                    completed_fs.push((orig_abs.clone(), dst.clone()));
                    let orig_s = orig_abs.to_string_lossy().into_owned();
                    let dst_s = dst.to_string_lossy().into_owned();
                    undo_ops.push(UndoOp::FsMove {
                        from_path: dst_s.clone(),
                        to_path: orig_s.clone(),
                    });
                    redo_ops.push(UndoOp::FsMove {
                        from_path: orig_s,
                        to_path: dst_s,
                    });
                }

                del_stmt.execute(params![aid])?;
                sync::record_tombstone_in_tx(&tx, "asset", aid, "", now)?;
                undo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(prev),
                });
                redo_ops.push(UndoOp::DeleteAsset {
                    asset_id: aid.clone(),
                });
                removed_ids.push(aid.clone());
            }

            if !removed_ids.is_empty() {
                cleanup_workflow_kv_for_deleted_assets_in_tx(&tx, &removed_ids)?;
                Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &removed_ids)?;
            }
            let (seq, history) =
                commit_undo_log_entry(&tx, "trash.empty", label, &undo_ops, &redo_ops, now)?;
            let _ = Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            );
            Ok((seq, history))
        })();

        let (seq, history) = match tx_res {
            Ok(v) => v,
            Err(e) => {
                rollback_completed(&completed_fs);
                return Err(e);
            }
        };

        if let Err(e) = tx.commit() {
            rollback_completed(&completed_fs);
            return Err(StoreError::Sql(e));
        }
        self.note_local_write_committed(now);

        Ok((
            removed_ids.clone(),
            MutationReport {
                seq,
                op: "trash.empty".to_string(),
                label: label.to_string(),
                touched_asset_ids: removed_ids,
                touched_folder_ids: Vec::new(),
                history,
            },
        ))
    }


    /// Upsert a batch of assets inside one SQLite transaction WITHOUT committing an `undo_log`
    /// entry yet — returns `(undo_ops, redo_ops, touched_ids)` so streaming chunked importers can
    /// persist each chunk immediately and emit a single unified Undo/Redo entry upon completion.
    pub fn upsert_assets_batch_without_undo(
        &mut self,
        items: &[AssetUpsert],
    ) -> StoreResult<(Vec<UndoOp>, Vec<UndoOp>, Vec<String>)> {
        let fts_enabled = self.fts_enabled;
        self.run_tx(|tx, now| {
            let mut undo_ops = Vec::with_capacity(items.len());
            let mut redo_ops = Vec::with_capacity(items.len());
            let mut touched = Vec::with_capacity(items.len());

            for item in items {
                if item.asset.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("asset.id cannot be empty".into()));
                }
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                let next_agg = item.to_aggregate();
                write_asset_aggregate(tx, &next_agg, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                });
                touched.push(item.asset.id.clone());
            }
            Self::sync_fts_for_asset_ids_in_tx(tx, fts_enabled, &touched)?;
            Ok((undo_ops, redo_ops, touched))
        })
    }


    /// Create folders and upsert assets in ONE atomic transaction with ONE Undo/Redo log entry.
    pub fn create_folders_and_upsert_assets(
        &mut self,
        folders: &[FolderCreate],
        items: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut folder_undo = Vec::with_capacity(folders.len());
            let mut redo_ops = Vec::with_capacity(folders.len() + items.len());
            let mut touched_folders = Vec::with_capacity(folders.len());
            let mut touched_assets = Vec::with_capacity(items.len());

            for f in folders {
                let row = f.to_row(now);
                if let Some(prev) = load_folder_row(tx, &f.id)? {
                    folder_undo.push(UndoOp::UpsertFolder { folder: prev });
                } else {
                    folder_undo.push(UndoOp::DeleteFolder {
                        folder_id: f.id.clone(),
                    });
                }
                write_folder_row(tx, &row)?;
                redo_ops.push(UndoOp::UpsertFolder { folder: row });
                touched_folders.push(f.id.clone());
            }

            let mut asset_undo = Vec::with_capacity(items.len());
            for item in items {
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    asset_undo.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    asset_undo.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                let next_agg = item.to_aggregate();
                write_asset_aggregate(tx, &next_agg, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                });
                touched_assets.push(item.asset.id.clone());
            }

            // Undo assets first (so asset_folders clean), then folders in reverse order (children before parents)
            asset_undo.reverse();
            folder_undo.reverse();
            let mut undo_ops = asset_undo;
            undo_ops.extend(folder_undo);

            Ok(
                UndoTxOutcome::new((), "import.tree", undo_ops, redo_ops, touched_assets, touched_folders)
                    .with_fts()
                    .with_xmp()
                    .with_maybe_ensure_fts(),
            )
        })
    }

    /// Relink a missing (or moved) asset to a new relative or absolute path inside the library root.
    /// Validates path boundary, verifies the target exists, refreshes `(fs_dev, fs_ino, size_bytes,
    /// file_mtime_ns, content_prefix_sha1)`, clears `is_missing = 0`, syncs `source = 'fs'` folder
    /// membership in In-Place mode, and records reversible Undo/Redo operations.
    pub fn relink_missing_asset(
        &mut self,
        asset_id: &str,
        new_rel_or_abs_path: &str,
        label: &str,
    ) -> StoreResult<MutationReport> {
        let trimmed = new_rel_or_abs_path.trim();
        if trimmed.is_empty() {
            return Err(StoreError::InvalidArgument(
                "relink target path cannot be empty".into(),
            ));
        }

        let store_mode = self.mode;
        let root_dir = self.root_dir.clone();
        self.run_undo_report(label, |tx, now| {
            let Some(prev) = load_asset_aggregate(tx, asset_id)? else {
                return Err(StoreError::NotFound(format!("asset not found: {asset_id}")));
            };

            let base_dir =
                resolve_asset_base_dir_in_tx(tx, store_mode, &root_dir, &prev.asset.root_id)?;
            let base_canon = normalize_path_best_effort(&base_dir);
            let candidate = Path::new(trimmed);

            let (new_rel, target_abs) = if candidate.is_absolute() {
                let cand_canon = normalize_path_best_effort(candidate);
                let stripped = cand_canon.strip_prefix(&base_canon).map_err(|_| {
                    StoreError::InvalidArgument(format!(
                        "relink target {} is outside library root {}",
                        cand_canon.display(),
                        base_canon.display()
                    ))
                })?;
                let rel = sanitize_relative_asset_path(&stripped.to_string_lossy())?;
                (rel, cand_canon)
            } else {
                let rel = sanitize_relative_asset_path(trimmed)?;
                let abs = normalize_path_best_effort(&base_canon.join(&rel));
                if !abs.starts_with(&base_canon) {
                    return Err(StoreError::InvalidArgument(format!(
                        "relink target escapes library root: {trimmed}"
                    )));
                }
                (rel, abs)
            };

            let is_pkg = target_abs.is_dir() && is_asset_package_dir(&target_abs);
            if !target_abs.is_file() && !is_pkg {
                return Err(StoreError::NotFound(format!(
                    "relink target file does not exist: {}",
                    target_abs.display()
                )));
            }

            let md = fs::metadata(&target_abs)?;
            let size_bytes = md.len().min(i64::MAX as u64) as i64;
            let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&target_abs);
            let prefix_sha1 = if is_pkg {
                None
            } else {
                prefix_sha1_8kb(&target_abs).ok().map(|b| b.to_vec())
            };
            let new_ext = target_abs
                .extension()
                .and_then(|s| s.to_str())
                .map(trove_types::norm_ext)
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| prev.asset.ext.clone());

            tx.prepare_cached(
                "UPDATE assets SET
                    rel_path = ?1, ext = ?2, fs_dev = COALESCE(?3, fs_dev),
                    fs_ino = COALESCE(?4, fs_ino), size_bytes = ?5, file_mtime_ns = ?6,
                    content_prefix_sha1 = COALESCE(?7, content_prefix_sha1),
                    is_missing = 0, mtime_ms = ?8
                 WHERE id = ?9",
            )?
            .execute(params![
                new_rel,
                new_ext,
                fs_dev,
                fs_ino,
                size_bytes,
                file_mtime_ns,
                prefix_sha1,
                now,
                asset_id,
            ])?;

            let mut touched_folders = Vec::new();
            let (undo_folders, redo_folders) = if store_mode == StoreMode::InPlace {
                touched_folders = sync_single_asset_fs_folder(tx, asset_id, &new_rel, now)?;
                let mut stmt =
                    tx.prepare_cached("SELECT folder_id FROM asset_folders WHERE asset_id = ?1")?;
                let next_fids = stmt
                    .query_map(params![asset_id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                (Some(prev.folder_ids.clone()), Some(next_fids))
            } else {
                (None, None)
            };

            let undo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: None,
                rel_path: Some(prev.asset.rel_path.clone()),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: Some(prev.asset.is_missing),
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(prev.asset.mtime_ms),
                folder_ids: undo_folders,
                tags: None,
                shadow_tags: None,
            }];
            let redo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: None,
                rel_path: Some(new_rel),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: Some(false),
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(now),
                folder_ids: redo_folders,
                tags: None,
                shadow_tags: None,
            }];

            Ok(UndoTxOutcome::new(
                (),
                "missing.relink",
                undo_ops,
                redo_ops,
                vec![asset_id.to_string()],
                touched_folders,
            ))
        })
    }

    /// Delete asset rows from the SQLite catalog WITHOUT touching backing files on disk.
    /// Intended for post-system-trash (`FileManager.trashItem`) catalog sync in In-Place mode.
    pub fn remove_assets_from_catalog(
        &mut self,
        asset_ids: &[String],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops = Vec::with_capacity(asset_ids.len());
            let mut redo_ops = Vec::with_capacity(asset_ids.len());
            let mut removed = Vec::with_capacity(asset_ids.len());
            let mut del_stmt = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;

            for aid in asset_ids {
                let Some(prev) = load_asset_aggregate(tx, aid)? else {
                    continue;
                };
                del_stmt.execute(params![aid])?;
                sync::record_tombstone_in_tx(tx, "asset", aid, "", now)?;
                undo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(prev),
                });
                redo_ops.push(UndoOp::DeleteAsset {
                    asset_id: aid.clone(),
                });
                removed.push(aid.clone());
            }

            if !removed.is_empty() {
                cleanup_workflow_kv_for_deleted_assets_in_tx(tx, &removed)?;
            }
            let record_undo = !removed.is_empty();
            Ok(UndoTxOutcome::new(
                (),
                "asset.remove_catalog",
                undo_ops,
                redo_ops,
                removed,
                Vec::new(),
            )
            .with_fts()
            .with_record_undo(record_undo))
        })
    }


    /// Batch upsert Vision quality scores (`asset_quality`) in a single transaction without `undo_log`.
    /// Omitted keys preserve existing DB column values; unknown `assetId`s are skipped cleanly.
    pub fn batch_upsert_asset_quality_from_json(
        &mut self,
        items: &[Value],
        custom_label: Option<&str>,
    ) -> StoreResult<(usize, MutationReport)> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut upserted = 0usize;
        let mut touched: Vec<String> = Vec::new();
        let mut seen_touched: HashSet<String> = HashSet::new();
        {
            let mut exists_stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
            let mut prev_stmt = tx.prepare_cached(
                "SELECT aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score \
                 FROM asset_quality WHERE asset_id = ?1",
            )?;
            let mut upsert_stmt = tx.prepare_cached(
                "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                 ON CONFLICT(asset_id) DO UPDATE SET
                    aesthetic_score = excluded.aesthetic_score,
                    is_utility = excluded.is_utility,
                    blur_score = excluded.blur_score,
                    eyes_closed = excluded.eyes_closed,
                    sharp_score = excluded.sharp_score,
                    updated_at_ms = excluded.updated_at_ms",
            )?;

            for item in items {
                let Some(io) = item.as_object() else {
                    continue;
                };
                let Some(aid) = ["assetId", "asset_id", "itemId", "id"]
                    .iter()
                    .find_map(|k| io.get(*k).and_then(|v| v.as_str()))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let exists: bool = exists_stmt
                    .query_row(params![aid], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false);
                if !exists {
                    continue;
                }
                let (mut aesthetic, mut is_util, mut blur, mut eyes_closed, mut sharp): (
                    Option<f64>,
                    bool,
                    Option<f64>,
                    bool,
                    Option<f64>,
                ) = prev_stmt
                    .query_row(params![aid], |r| {
                        Ok((
                            r.get::<_, Option<f64>>(0)?,
                            r.get::<_, i64>(1)? != 0,
                            r.get::<_, Option<f64>>(2)?,
                            r.get::<_, i64>(3)? != 0,
                            r.get::<_, Option<f64>>(4)?,
                        ))
                    })
                    .optional()?
                    .unwrap_or((None, false, None, false, None));

                if let Some(v) = io.get("aestheticScore").or_else(|| io.get("aesthetic_score")) {
                    aesthetic = v.as_f64().filter(|x| x.is_finite());
                }
                if let Some(v) = io.get("isUtility").or_else(|| io.get("is_utility")) {
                    if let Some(b) = v.as_bool() {
                        is_util = b;
                    }
                }
                if let Some(v) = io.get("blurScore").or_else(|| io.get("blur_score")) {
                    blur = v.as_f64().filter(|x| x.is_finite());
                }
                if let Some(v) = io.get("eyesClosed").or_else(|| io.get("eyes_closed")) {
                    if let Some(b) = v.as_bool() {
                        eyes_closed = b;
                    }
                }
                if let Some(v) = io.get("sharpScore").or_else(|| io.get("sharp_score")) {
                    sharp = v.as_f64().filter(|x| x.is_finite());
                }

                upsert_stmt.execute(params![
                    aid,
                    aesthetic,
                    if is_util { 1i64 } else { 0 },
                    blur,
                    if eyes_closed { 1i64 } else { 0 },
                    sharp,
                    now
                ])?;
                upserted += 1;
                if seen_touched.insert(aid.to_string()) {
                    touched.push(aid.to_string());
                }
            }
        }
        tx.commit()?;
        if upserted > 0 {
            self.note_local_write_committed(now);
        }
        let report = self.no_undo_report(
            "asset_quality.batch_upsert",
            custom_label.unwrap_or("批量写入美学质量评分"),
            touched,
            Vec::new(),
        )?;
        Ok((upserted, report))
    }

    /// Batch upsert VLM enrichment metadata (`asset_ai_enrichment`) in a single transaction
    /// without `undo_log`, synchronizing `shadowTags` into `asset_tags(is_shadow=1)` and
    /// incrementally updating FTS5 (`fts_assets`) when enabled.
    pub fn batch_upsert_asset_ai_enrichment_from_json(
        &mut self,
        items: &[Value],
        custom_label: Option<&str>,
    ) -> StoreResult<(usize, MutationReport)> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut upserted = 0usize;
        let mut touched: Vec<String> = Vec::new();
        let mut seen_touched: HashSet<String> = HashSet::new();
        let mut tag_cache: HashMap<String, i64> = HashMap::new();
        {
            let mut exists_stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
            let mut prev_stmt = tx.prepare_cached(
                "SELECT caption, style, lighting, mood, shadow_tags_json, model_id \
                 FROM asset_ai_enrichment WHERE asset_id = ?1",
            )?;
            let mut upsert_stmt = tx.prepare_cached(
                "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(asset_id) DO UPDATE SET
                    caption = excluded.caption,
                    style = excluded.style,
                    lighting = excluded.lighting,
                    mood = excluded.mood,
                    shadow_tags_json = excluded.shadow_tags_json,
                    model_id = excluded.model_id,
                    updated_at_ms = excluded.updated_at_ms",
            )?;

            for item in items {
                let Some(io) = item.as_object() else {
                    continue;
                };
                let Some(aid) = ["assetId", "asset_id", "itemId", "id"]
                    .iter()
                    .find_map(|k| io.get(*k).and_then(|v| v.as_str()))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let exists: bool = exists_stmt
                    .query_row(params![aid], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false);
                if !exists {
                    continue;
                }
                let (mut caption, mut style, mut lighting, mut mood, mut shadow_tags_json, mut model_id): (
                    String,
                    String,
                    String,
                    String,
                    Option<String>,
                    Option<String>,
                ) = prev_stmt
                    .query_row(params![aid], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, String>(2)?,
                            r.get::<_, String>(3)?,
                            r.get::<_, Option<String>>(4)?,
                            r.get::<_, Option<String>>(5)?,
                        ))
                    })
                    .optional()?
                    .unwrap_or_default();

                if let Some(v) = io.get("caption") {
                    caption = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("style") {
                    style = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("lighting") {
                    lighting = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("mood") {
                    mood = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("modelId").or_else(|| io.get("model_id")) {
                    model_id = v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
                }
                let mut shadow_tags_to_sync: Option<Vec<String>> = None;
                if let Some(v) = io.get("shadowTags").or_else(|| io.get("shadow_tags")) {
                    let parsed_tags: Vec<String> = v
                        .as_array()
                        .map(|arr| {
                            let mut out_t = Vec::new();
                            let mut seen_t = HashSet::new();
                            for tv in arr {
                                if let Some(s) = tv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                    if seen_t.insert(s.to_lowercase()) {
                                        out_t.push(s.to_string());
                                    }
                                }
                            }
                            out_t
                        })
                        .unwrap_or_default();
                    shadow_tags_json = serde_json::to_string(&parsed_tags).ok();
                    shadow_tags_to_sync = Some(parsed_tags);
                }

                upsert_stmt.execute(params![
                    aid,
                    caption,
                    style,
                    lighting,
                    mood,
                    shadow_tags_json,
                    model_id,
                    now
                ])?;
                if let Some(ref stags) = shadow_tags_to_sync {
                    replace_asset_tags_cached(&tx, aid, stags, true, now, &mut tag_cache)?;
                }
                upserted += 1;
                if seen_touched.insert(aid.to_string()) {
                    touched.push(aid.to_string());
                }
            }
        }
        if !touched.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched)?;
        }
        tx.commit()?;
        if upserted > 0 {
            self.note_local_write_committed(now);
        }
        let report = self.no_undo_report(
            "asset_ai_enrichment.batch_upsert",
            custom_label.unwrap_or("批量写入多模态理解元数据"),
            touched,
            Vec::new(),
        )?;
        Ok((upserted, report))
    }


    // =========================================================================
    // Schema v3 ACID CRUD: Virtual Assets, Compound Bundles, Traits, Links, Domain Meta
    // =========================================================================

    /// Create a first-class Virtual / Inline asset stored in `assets` (`root_id='virtual'`)
    /// + `asset_payloads` (<= 2 MiB ceiling), with full ACID Undo + Redo.
    pub fn create_virtual_asset(
        &mut self,
        req: VirtualAssetCreate,
        label: &str,
    ) -> StoreResult<(String, MutationReport)> {
        self.ensure_not_conflicted()?;
        validate_payload_kind(&req.payload_kind)?;
        let total_bytes = req.body_text.len() + req.body_json.as_ref().map_or(0, String::len);
        if total_bytes > MAX_VIRTUAL_PAYLOAD_BYTES {
            return Err(StoreError::InvalidArgument(format!(
                "virtual asset payload exceeds 2 MiB ceiling ({total_bytes} bytes)"
            )));
        }
        let now = now_ms();
        let id = req
            .id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(generate_virtual_asset_id);
        let name = if req.name.trim().is_empty() {
            default_virtual_name(&req.payload_kind).to_string()
        } else {
            req.name.trim().to_string()
        };
        let ext = req
            .ext
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| default_virtual_ext(&req.payload_kind, req.code_lang.as_deref()).to_string());
        let mime = req
            .mime
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| default_virtual_mime(&req.payload_kind).to_string());
        let cls = classify_virtual_payload_kind(&req.payload_kind);
        let traits = cls.default_traits | req.extra_traits;
        let preview_text = req
            .preview_text
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| build_preview_text(&req.body_text, req.body_json.as_deref()));
        let rel_path = format!("virtual/{id}");
        let asset_row = AssetRow {
            id: id.clone(),
            root_id: "virtual".into(),
            rel_path,
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name,
            ext,
            mime: Some(mime.clone()),
            width: req.width,
            height: req.height,
            size_bytes: total_bytes as i64,
            duration_sec: None,
            btime_ms: now,
            mtime_ms: now,
            file_mtime_ns: 0,
            star: req.star.unwrap_or(0).clamp(0, 5),
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: req.url.unwrap_or_default(),
            annotation: req.annotation.unwrap_or_default(),
            dominant_rgb: req.dominant_rgb,
            palettes_json: req.palettes_json,
            thumb_rel_path: req.thumb_rel_path,
            thumb_max_dim: 0,
            ai_privacy: req.ai_privacy.unwrap_or(0),
            extra_json: None,
        };
        let domain = req
            .domain
            .filter(|&d| d != trove_types::AssetDomain::Unknown as u8)
            .unwrap_or(cls.domain as u8);
        let v3_ext = AssetV3ExtRow {
            domain,
            representation: cls.representation as u8,
            subtype: cls.subtype as u8,
            card_grammar: cls.card_grammar as u8,
            traits,
            compound_kind: CompoundKind::None as u8,
            compound_count: 0,
            bundle_policy: BundlePolicy::Auto as u8,
        };
        let payload_sha256 =
            compute_payload_content_sha256(&req.body_text, req.body_json.as_deref()).to_vec();
        let payload_row = AssetPayloadRow {
            asset_id: id.clone(),
            payload_kind: req.payload_kind.clone(),
            schema_version: req.schema_version.unwrap_or(1),
            mime,
            body_text: req.body_text,
            body_json: req.body_json,
            preview_text,
            content_sha256: Some(payload_sha256),
            updated_at_ms: now,
        };
        let domain_meta = req.code_lang.as_ref().map(|lang| AssetDomainMetaRow {
            asset_id: id.clone(),
            code_lang: Some(lang.clone()),
            updated_at_ms: now,
            ..Default::default()
        });
        let agg = AssetAggregate {
            asset: asset_row,
            folder_ids: req.folder_ids,
            tags: req.tags,
            shadow_tags: Vec::new(),
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: Vec::new(),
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
        };

        self.run_undo_tx(label, |tx, now| {
            write_asset_aggregate(tx, &agg, now)?;
            write_asset_v3_ext(tx, &id, &v3_ext)?;
            write_asset_payload(tx, &payload_row)?;
            if let Some(ref dm) = domain_meta {
                write_asset_domain_meta(tx, dm)?;
            }

            let undo_ops = vec![UndoOp::DeleteAsset {
                asset_id: id.clone(),
            }];
            let mut redo_ops = vec![
                UndoOp::UpsertAsset {
                    snapshot: Box::new(agg),
                },
                UndoOp::SetAssetV3Ext {
                    asset_id: id.clone(),
                    ext: v3_ext,
                },
                UndoOp::UpsertAssetPayload {
                    payload: Box::new(payload_row),
                },
            ];
            if let Some(dm) = domain_meta {
                redo_ops.push(UndoOp::UpsertAssetDomainMeta { meta: Box::new(dm) });
            }
            let touched = vec![id.clone()];
            Ok(UndoTxOutcome::new(id, "virtual.create", undo_ops, redo_ops, touched, Vec::new()).with_fts())
        })
    }

    /// Update an existing Virtual asset's metadata and/or `asset_payloads` with full Undo + Redo.
    pub fn update_virtual_asset(
        &mut self,
        req: VirtualAssetUpdate,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let prev_agg = load_asset_aggregate(tx, &req.asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("virtual asset not found: {}", req.asset_id))
            })?;
            let prev_payload = tx
                .prepare_cached(
                    "SELECT asset_id, payload_kind, schema_version, mime, body_text, body_json,
                            preview_text, content_sha256, updated_at_ms
                     FROM asset_payloads WHERE asset_id = ?1",
                )?
                .query_row(params![&req.asset_id], |r| {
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
                .optional()?
                .ok_or_else(|| {
                    StoreError::NotFound(format!("asset_payloads row missing: {}", req.asset_id))
                })?;

            let mut next_payload = prev_payload.clone();
            if let Some(bt) = req.body_text {
                next_payload.body_text = bt;
            }
            if let Some(bj) = req.body_json {
                next_payload.body_json = bj;
            }
            let total_bytes =
                next_payload.body_text.len() + next_payload.body_json.as_ref().map_or(0, String::len);
            if total_bytes > MAX_VIRTUAL_PAYLOAD_BYTES {
                return Err(StoreError::InvalidArgument(format!(
                    "virtual asset payload exceeds 2 MiB ceiling ({total_bytes} bytes)"
                )));
            }
            next_payload.preview_text = req
                .preview_text
                .unwrap_or_else(|| build_preview_text(&next_payload.body_text, next_payload.body_json.as_deref()));
            next_payload.content_sha256 = Some(
                compute_payload_content_sha256(
                    &next_payload.body_text,
                    next_payload.body_json.as_deref(),
                )
                .to_vec(),
            );
            next_payload.updated_at_ms = now;

            let mut next_agg = prev_agg.clone();
            if let Some(nm) = req.name {
                if !nm.trim().is_empty() {
                    next_agg.asset.name = nm.trim().to_string();
                }
            }
            if let Some(u) = req.url {
                next_agg.asset.url = u;
            }
            if let Some(ann) = req.annotation {
                next_agg.asset.annotation = ann;
            }
            if let Some(dom) = req.dominant_rgb {
                next_agg.asset.dominant_rgb = dom;
            }
            if let Some(pal) = req.palettes_json {
                next_agg.asset.palettes_json = pal;
            }
            if let Some(tr) = req.thumb_rel_path {
                next_agg.asset.thumb_rel_path = tr;
            }
            next_agg.asset.size_bytes = total_bytes as i64;
            next_agg.asset.mtime_ms = now;

            write_asset_aggregate(tx, &next_agg, now)?;
            write_asset_payload(tx, &next_payload)?;

            let mut undo_ops = vec![
                UndoOp::UpsertAssetPayload {
                    payload: Box::new(prev_payload),
                },
                UndoOp::UpsertAsset {
                    snapshot: Box::new(prev_agg),
                },
            ];
            let mut redo_ops = vec![
                UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                },
                UndoOp::UpsertAssetPayload {
                    payload: Box::new(next_payload),
                },
            ];

            if let Some(lang) = req.code_lang {
                let prev_dm = load_domain_meta_in_tx(tx, &req.asset_id)?;
                let mut next_dm = prev_dm.clone().unwrap_or_else(|| AssetDomainMetaRow {
                    asset_id: req.asset_id.clone(),
                    updated_at_ms: now,
                    ..Default::default()
                });
                next_dm.code_lang = Some(lang);
                next_dm.updated_at_ms = now;
                write_asset_domain_meta(tx, &next_dm)?;
                if let Some(p) = prev_dm {
                    undo_ops.push(UndoOp::UpsertAssetDomainMeta { meta: Box::new(p) });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetDomainMeta {
                        asset_id: req.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetDomainMeta {
                    meta: Box::new(next_dm),
                });
            }

            Ok(UndoTxOutcome::new(
                (),
                "virtual.update",
                undo_ops,
                redo_ops,
                vec![req.asset_id],
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Manually group >=2 assets into a Compound bundle under `primary_id` (`bundle_policy=1 (Locked)`
    /// + `AssetTraits::COMPOUND_LOCKED (bit 62)`), with complete ACID Undo + Redo.
    pub fn group_compound_assets(
        &mut self,
        primary_id: &str,
        member_ids: &[String],
        compound_kind: CompoundKind,
        roles: Option<&HashMap<String, String>>,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let primary_agg = load_asset_aggregate(tx, primary_id)?
                .ok_or_else(|| StoreError::NotFound(format!("primary asset not found: {primary_id}")))?;
            let prev_primary_v3 = load_v3_ext_in_tx(tx, primary_id)?;
            let prev_primary_members = load_members_in_tx(tx, primary_id)?;

            // Collect unique secondary member IDs excluding primary_id
            let mut ordered_ids: Vec<String> = vec![primary_id.to_string()];
            let mut seen: HashSet<String> = [primary_id.to_string()].into_iter().collect();
            for mid in member_ids {
                if seen.insert(mid.clone()) {
                    ordered_ids.push(mid.clone());
                }
            }
            if ordered_ids.len() < 2 {
                return Err(StoreError::InvalidArgument(
                    "compound.group requires at least 2 distinct asset IDs".into(),
                ));
            }

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut new_members: Vec<AssetMemberRow> = Vec::with_capacity(ordered_ids.len());
            let mut seen_member_paths: HashSet<(String, String)> = HashSet::new();
            let mut merged_tags: HashSet<String> = primary_agg.tags.iter().cloned().collect();
            let mut merged_folders: HashSet<String> = primary_agg.folder_ids.iter().cloned().collect();
            let mut best_star = primary_agg.asset.star;
            let mut del_asset = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;

            for (idx, aid) in ordered_ids.iter().enumerate() {
                let agg = if aid == primary_id {
                    primary_agg.clone()
                } else {
                    load_asset_aggregate(tx, aid)?
                        .ok_or_else(|| StoreError::NotFound(format!("member asset not found: {aid}")))?
                };
                let existing_members = if aid == primary_id {
                    prev_primary_members.clone()
                } else {
                    agg.members.clone()
                };
                let role = roles
                    .and_then(|m| m.get(aid))
                    .cloned()
                    .unwrap_or_else(|| if idx == 0 { "primary".into() } else { "member".into() });
                if seen_member_paths.insert((agg.asset.root_id.clone(), agg.asset.rel_path.clone())) {
                    let sort_ord = new_members.len() as i64;
                    new_members.push(AssetMemberRow {
                        id: format!("mem_{primary_id}_{sort_ord}_{aid}"),
                        parent_asset_id: primary_id.to_string(),
                        root_id: agg.asset.root_id.clone(),
                        rel_path: agg.asset.rel_path.clone(),
                        role,
                        is_primary: idx == 0,
                        sort_order: sort_ord,
                        frame_index: None,
                        weight_value: None,
                        sub_label: agg.asset.ext.to_ascii_uppercase(),
                        ext: agg.asset.ext.clone(),
                        size_bytes: agg.asset.size_bytes,
                        width: agg.asset.width,
                        height: agg.asset.height,
                        fs_dev: agg.asset.fs_dev,
                        fs_ino: agg.asset.fs_ino,
                        file_mtime_ns: agg.asset.file_mtime_ns,
                        content_prefix_sha1: agg.asset.content_prefix_sha1.clone(),
                        content_sha256: agg.asset.content_sha256.clone(),
                        is_missing: agg.asset.is_missing,
                        meta_json: None,
                    });
                }
                // Flatten any pre-existing non-primary `asset_members` when an input is already compound.
                for mut em in existing_members {
                    if seen_member_paths.insert((em.root_id.clone(), em.rel_path.clone())) {
                        let sort_ord = new_members.len() as i64;
                        em.id = format!("mem_{primary_id}_{sort_ord}_{aid}");
                        em.parent_asset_id = primary_id.to_string();
                        em.is_primary = false;
                        em.sort_order = sort_ord;
                        new_members.push(em);
                    }
                }
                if aid != primary_id {
                    let sec_v3 = load_v3_ext_in_tx(tx, aid)?;
                    for t in &agg.tags {
                        merged_tags.insert(t.clone());
                    }
                    for f in &agg.folder_ids {
                        merged_folders.insert(f.clone());
                    }
                    if agg.asset.star > best_star {
                        best_star = agg.asset.star;
                    }
                    // Push SetAssetV3Ext BEFORE UpsertAsset because `undo_ops.reverse()` runs below,
                    // ensuring UpsertAsset inserts the row first and SetAssetV3Ext runs second!
                    undo_ops.push(UndoOp::SetAssetV3Ext {
                        asset_id: aid.clone(),
                        ext: sec_v3,
                    });
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(agg),
                    });
                    del_asset.execute(params![aid])?;
                    cleanup_workflow_kv_for_deleted_assets_in_tx(tx, std::slice::from_ref(aid))?;
                    redo_ops.push(UndoOp::DeleteAsset {
                        asset_id: aid.clone(),
                    });
                }
            }
            drop(del_asset);

            let mut next_primary_agg = primary_agg.clone();
            next_primary_agg.tags = merged_tags.into_iter().collect();
            next_primary_agg.folder_ids = merged_folders.into_iter().collect();
            next_primary_agg.asset.star = best_star;
            next_primary_agg.asset.mtime_ms = now;
            write_asset_aggregate(tx, &next_primary_agg, now)?;

            let cls = classify_ext_v3(&norm_ext(&primary_agg.asset.ext));
            let mut next_v3 = prev_primary_v3.clone();
            if next_v3.domain == 0 {
                next_v3.domain = cls.domain as u8;
                next_v3.subtype = cls.subtype as u8;
                next_v3.card_grammar = cls.card_grammar as u8;
            }
            next_v3.representation = AssetRepresentation::Compound as u8;
            next_v3.compound_kind = if compound_kind == CompoundKind::None {
                CompoundKind::CustomBundle as u8
            } else {
                compound_kind as u8
            };
            next_v3.compound_count = new_members.len().min(u16::MAX as usize) as u16;
            next_v3.bundle_policy = BundlePolicy::Locked as u8;
            next_v3.traits |= trait_bits::IS_COMPOUND | trait_bits::COMPOUND_LOCKED;
            write_asset_v3_ext(tx, primary_id, &next_v3)?;
            replace_asset_members(tx, primary_id, &new_members)?;

            undo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: primary_id.to_string(),
                members: prev_primary_members,
            });
            undo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: primary_id.to_string(),
                ext: prev_primary_v3,
            });
            undo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(primary_agg),
            });
            undo_ops.reverse();

            redo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(next_primary_agg),
            });
            redo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: primary_id.to_string(),
                ext: next_v3,
            });
            redo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: primary_id.to_string(),
                members: new_members,
            });

            Ok(UndoTxOutcome::new((), "compound.group", undo_ops, redo_ops, ordered_ids, Vec::new()).with_fts())
        })
    }

    /// Dissolve a Compound bundle back into independent Atomic assets:
    /// - Clears `IS_COMPOUND` AND `COMPOUND_LOCKED (bit 62)`;
    /// - Sets `bundle_policy = 2 (SplitExempt)` on the primary and all re-materialized children;
    /// - Writes `bundle_suppressions(root_id, dir_rel, group_key)` so Watch / In-Place never re-merges.
    pub fn dissolve_compound_asset(
        &mut self,
        parent_asset_id: &str,
        label: &str,
    ) -> StoreResult<(Vec<String>, MutationReport)> {
        self.run_undo_tx(label, |tx, now| {
            let parent_agg = load_asset_aggregate(tx, parent_asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("compound asset not found: {parent_asset_id}"))
            })?;
            let prev_v3 = load_v3_ext_in_tx(tx, parent_asset_id)?;
            let prev_members = load_members_in_tx(tx, parent_asset_id)?;
            if prev_members.is_empty() && prev_v3.representation != AssetRepresentation::Compound as u8 {
                return Err(StoreError::InvalidArgument(format!(
                    "asset {parent_asset_id} is not a compound bundle"
                )));
            }

            let agg_key: Option<String> = tx
                .prepare_cached("SELECT aggregation_key FROM asset_domain_meta WHERE asset_id = ?1")?
                .query_row(params![parent_asset_id], |r| r.get(0))
                .optional()?
                .flatten();

            let (dir_rel, stem) = split_rel_dir_and_stem(&parent_agg.asset.rel_path);
            let group_key = agg_key.unwrap_or_else(|| {
                format!(
                    "dissolved:{}:{}",
                    CompoundKind::from_u8(prev_v3.compound_kind).key(),
                    stem.to_ascii_lowercase()
                )
            });
            let suppression = BundleSuppressionRow {
                root_id: parent_agg.asset.root_id.clone(),
                dir_rel: dir_rel.clone(),
                group_key: group_key.clone(),
                created_at_ms: now,
            };

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut restored_ids: Vec<String> = vec![parent_asset_id.to_string()];

            // 1. Update primary asset back to Atomic + SplitExempt + clear IS_COMPOUND & COMPOUND_LOCKED
            let mut next_parent_v3 = prev_v3.clone();
            next_parent_v3.representation = AssetRepresentation::Atomic as u8;
            next_parent_v3.compound_kind = CompoundKind::None as u8;
            next_parent_v3.compound_count = 0;
            next_parent_v3.bundle_policy = BundlePolicy::SplitExempt as u8;
            next_parent_v3.traits &= !(trait_bits::IS_COMPOUND | trait_bits::COMPOUND_LOCKED);
            write_asset_v3_ext(tx, parent_asset_id, &next_parent_v3)?;
            tx.prepare_cached("DELETE FROM asset_members WHERE parent_asset_id = ?1")?
                .execute(params![parent_asset_id])?;
            tx.prepare_cached(
                "INSERT INTO bundle_suppressions (root_id, dir_rel, group_key, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(root_id, dir_rel, group_key) DO UPDATE SET created_at_ms = excluded.created_at_ms",
            )?
            .execute(params![
                &suppression.root_id,
                &suppression.dir_rel,
                &suppression.group_key,
                suppression.created_at_ms
            ])?;

            redo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: next_parent_v3,
            });
            redo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: Vec::new(),
            });
            redo_ops.push(UndoOp::UpsertBundleSuppression {
                suppression: suppression.clone(),
            });

            // 2. Re-materialize each non-primary member as an independent Atomic SplitExempt asset
            for (i, m) in prev_members.iter().enumerate() {
                if m.is_primary || m.rel_path == parent_agg.asset.rel_path {
                    continue;
                }
                let new_id = generate_dissolved_asset_id(parent_asset_id, i);
                let (_, m_stem) = split_rel_dir_and_stem(&m.rel_path);
                let ext_l = norm_ext(&m.ext);
                let cls = classify_ext_v3(&ext_l);
                let child_agg = AssetAggregate {
                    asset: AssetRow {
                        id: new_id.clone(),
                        root_id: m.root_id.clone(),
                        rel_path: m.rel_path.clone(),
                        fs_dev: m.fs_dev,
                        fs_ino: m.fs_ino,
                        content_prefix_sha1: m.content_prefix_sha1.clone(),
                        content_sha256: m.content_sha256.clone(),
                        name: if m_stem.is_empty() { m.rel_path.clone() } else { m_stem },
                        ext: m.ext.clone(),
                        mime: None,
                        width: m.width,
                        height: m.height,
                        size_bytes: m.size_bytes,
                        duration_sec: None,
                        btime_ms: parent_agg.asset.btime_ms,
                        mtime_ms: now,
                        file_mtime_ns: m.file_mtime_ns,
                        star: parent_agg.asset.star,
                        triage: parent_agg.asset.triage,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: m.is_missing,
                        url: String::new(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: parent_agg.asset.ai_privacy,
                        extra_json: None,
                    },
                    folder_ids: parent_agg.folder_ids.clone(),
                    tags: parent_agg.tags.clone(),
                    shadow_tags: Vec::new(),
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: Vec::new(),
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
                };
                let child_v3 = AssetV3ExtRow {
                    domain: cls.domain as u8,
                    representation: AssetRepresentation::Atomic as u8,
                    subtype: cls.subtype as u8,
                    card_grammar: cls.card_grammar as u8,
                    traits: cls.default_traits,
                    compound_kind: CompoundKind::None as u8,
                    compound_count: 0,
                    bundle_policy: BundlePolicy::SplitExempt as u8,
                };
                write_asset_aggregate(tx, &child_agg, now)?;
                write_asset_v3_ext(tx, &new_id, &child_v3)?;
                undo_ops.push(UndoOp::DeleteAsset {
                    asset_id: new_id.clone(),
                });
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(child_agg),
                });
                redo_ops.push(UndoOp::SetAssetV3Ext {
                    asset_id: new_id.clone(),
                    ext: child_v3,
                });
                restored_ids.push(new_id);
            }

            undo_ops.push(UndoOp::DeleteBundleSuppression {
                root_id: suppression.root_id,
                dir_rel: suppression.dir_rel,
                group_key: suppression.group_key,
            });
            undo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: prev_v3,
            });
            undo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: prev_members,
            });

            Ok(UndoTxOutcome::new(
                restored_ids.clone(),
                "compound.dissolve",
                undo_ops,
                redo_ops,
                restored_ids,
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Switch which member of a Compound asset is primary (updating `assets.rel_path`/dims/ext
    /// while preserving `parent_asset_id` and all tags/folders/star/annotations) with full Undo + Redo.
    pub fn set_compound_primary(
        &mut self,
        parent_asset_id: &str,
        member_id_or_rel: &str,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let prev_agg = load_asset_aggregate(tx, parent_asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("compound asset not found: {parent_asset_id}"))
            })?;
            let prev_members = load_members_in_tx(tx, parent_asset_id)?;
            let target_idx = prev_members
                .iter()
                .position(|m| m.id == member_id_or_rel || m.rel_path == member_id_or_rel)
                .ok_or_else(|| {
                    StoreError::NotFound(format!(
                        "member '{member_id_or_rel}' not found in compound {parent_asset_id}"
                    ))
                })?;

            let mut next_members = prev_members.clone();
            for (i, m) in next_members.iter_mut().enumerate() {
                m.is_primary = i == target_idx;
            }
            let chosen = &next_members[target_idx];
            let mut next_agg = prev_agg.clone();
            next_agg.asset.rel_path = chosen.rel_path.clone();
            next_agg.asset.ext = chosen.ext.clone();
            next_agg.asset.size_bytes = chosen.size_bytes;
            if chosen.width.is_some() {
                next_agg.asset.width = chosen.width;
            }
            if chosen.height.is_some() {
                next_agg.asset.height = chosen.height;
            }
            next_agg.asset.fs_dev = chosen.fs_dev;
            next_agg.asset.fs_ino = chosen.fs_ino;
            next_agg.asset.content_prefix_sha1 = chosen.content_prefix_sha1.clone();
            next_agg.asset.content_sha256 = chosen.content_sha256.clone();
            next_agg.asset.file_mtime_ns = chosen.file_mtime_ns;
            next_agg.asset.mtime_ms = now;

            write_asset_aggregate(tx, &next_agg, now)?;
            replace_asset_members(tx, parent_asset_id, &next_members)?;

            let undo_ops = vec![
                UndoOp::ReplaceAssetMembers {
                    parent_asset_id: parent_asset_id.to_string(),
                    members: prev_members,
                },
                UndoOp::UpsertAsset {
                    snapshot: Box::new(prev_agg),
                },
            ];
            let redo_ops = vec![
                UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                },
                UndoOp::ReplaceAssetMembers {
                    parent_asset_id: parent_asset_id.to_string(),
                    members: next_members,
                },
            ];
            Ok(UndoTxOutcome::new(
                (),
                "compound.set_primary",
                undo_ops,
                redo_ops,
                vec![parent_asset_id.to_string()],
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Edit members of a Compound bundle (add atomic assets, remove members, update roles),
    /// locking the bundle (`bundle_policy=1`, `COMPOUND_LOCKED (bit 62)`) with full Undo + Redo.
    pub fn edit_compound_members(
        &mut self,
        parent_asset_id: &str,
        add_asset_ids: &[String],
        remove_member_ids: &[String],
        role_updates: &HashMap<String, String>,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, _now| {
            let prev_agg = load_asset_aggregate(tx, parent_asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("compound asset not found: {parent_asset_id}"))
            })?;
            let prev_v3 = load_v3_ext_in_tx(tx, parent_asset_id)?;
            let prev_members = load_members_in_tx(tx, parent_asset_id)?;

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut touched = vec![parent_asset_id.to_string()];

            let remove_set: HashSet<&str> = remove_member_ids.iter().map(String::as_str).collect();
            let mut next_members: Vec<AssetMemberRow> = prev_members
                .iter()
                .filter(|m| !remove_set.contains(m.id.as_str()) && !remove_set.contains(m.rel_path.as_str()))
                .cloned()
                .collect();

            for m in &mut next_members {
                if let Some(new_role) = role_updates.get(&m.id).or_else(|| role_updates.get(&m.rel_path)) {
                    m.role = new_role.clone();
                }
            }

            let mut next_order = next_members.iter().map(|m| m.sort_order).max().unwrap_or(-1) + 1;
            {
                let mut del_asset = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;
                for aid in add_asset_ids {
                    if aid == parent_asset_id {
                        continue;
                    }
                    let agg = load_asset_aggregate(tx, aid)?
                        .ok_or_else(|| StoreError::NotFound(format!("asset to add not found: {aid}")))?;
                    let sec_v3 = load_v3_ext_in_tx(tx, aid)?;
                    let role = role_updates
                        .get(aid)
                        .cloned()
                        .unwrap_or_else(|| "member".into());
                    next_members.push(AssetMemberRow {
                        id: format!("mem_{parent_asset_id}_{next_order}_{aid}"),
                        parent_asset_id: parent_asset_id.to_string(),
                        root_id: agg.asset.root_id.clone(),
                        rel_path: agg.asset.rel_path.clone(),
                        role,
                        is_primary: false,
                        sort_order: next_order,
                        frame_index: None,
                        weight_value: None,
                        sub_label: agg.asset.ext.to_ascii_uppercase(),
                        ext: agg.asset.ext.clone(),
                        size_bytes: agg.asset.size_bytes,
                        width: agg.asset.width,
                        height: agg.asset.height,
                        fs_dev: agg.asset.fs_dev,
                        fs_ino: agg.asset.fs_ino,
                        file_mtime_ns: agg.asset.file_mtime_ns,
                        content_prefix_sha1: agg.asset.content_prefix_sha1.clone(),
                        content_sha256: agg.asset.content_sha256.clone(),
                        is_missing: agg.asset.is_missing,
                        meta_json: None,
                    });
                    next_order += 1;
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(agg),
                    });
                    undo_ops.push(UndoOp::SetAssetV3Ext {
                        asset_id: aid.clone(),
                        ext: sec_v3,
                    });
                    del_asset.execute(params![aid])?;
                    cleanup_workflow_kv_for_deleted_assets_in_tx(tx, std::slice::from_ref(aid))?;
                    redo_ops.push(UndoOp::DeleteAsset {
                        asset_id: aid.clone(),
                    });
                    touched.push(aid.clone());
                }
            }

            if next_members.is_empty() {
                return Err(StoreError::InvalidArgument(
                    "cannot remove all members; use compound.dissolve instead".into(),
                ));
            }

            let mut next_v3 = prev_v3.clone();
            next_v3.representation = AssetRepresentation::Compound as u8;
            next_v3.compound_count = next_members.len().min(u16::MAX as usize) as u16;
            next_v3.bundle_policy = BundlePolicy::Locked as u8;
            next_v3.traits |= trait_bits::IS_COMPOUND | trait_bits::COMPOUND_LOCKED;
            write_asset_v3_ext(tx, parent_asset_id, &next_v3)?;
            replace_asset_members(tx, parent_asset_id, &next_members)?;

            // Promote a new primary automatically if the primary member was removed
            let _ = promote_primary_if_needed_in_tx(tx, parent_asset_id)?;
            let final_agg = load_asset_aggregate(tx, parent_asset_id)?.unwrap_or(prev_agg.clone());
            let final_v3 = load_v3_ext_in_tx(tx, parent_asset_id)?;
            let final_members = load_members_in_tx(tx, parent_asset_id)?;

            undo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: prev_members,
            });
            undo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: prev_v3,
            });
            undo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(prev_agg),
            });
            undo_ops.reverse();

            redo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(final_agg),
            });
            redo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: final_v3,
            });
            redo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: final_members,
            });

            Ok(UndoTxOutcome::new((), "compound.edit_members", undo_ops, redo_ops, touched, Vec::new()).with_fts())
        })
    }

    /// Add/remove capability trait bits (`AssetTraits(u64)`) on a batch of assets with full Undo + Redo.
    pub fn set_asset_traits_batch(
        &mut self,
        asset_ids: &[String],
        add_mask: u64,
        remove_mask: u64,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops = Vec::with_capacity(asset_ids.len());
            let mut redo_ops = Vec::with_capacity(asset_ids.len());
            let mut touched = Vec::with_capacity(asset_ids.len());
            for aid in asset_ids {
                if !asset_exists(tx, aid)? {
                    continue;
                }
                let prev = load_v3_ext_in_tx(tx, aid)?;
                let mut next = prev.clone();
                next.traits = (next.traits | add_mask) & !remove_mask;
                if next == prev {
                    continue;
                }
                write_asset_v3_ext(tx, aid, &next)?;
                tx.prepare_cached("UPDATE assets SET mtime_ms = ?1 WHERE id = ?2")?
                    .execute(params![now, aid])?;
                undo_ops.push(UndoOp::SetAssetV3Ext {
                    asset_id: aid.clone(),
                    ext: prev,
                });
                redo_ops.push(UndoOp::SetAssetV3Ext {
                    asset_id: aid.clone(),
                    ext: next,
                });
                touched.push(aid.clone());
            }
            Ok(UndoTxOutcome::new((), "asset.set_traits", undo_ops, redo_ops, touched, Vec::new()))
        })
    }

    /// Add/remove Schema v4 extended capability trait bits (`assets.traits_ext: u64`) on a batch
    /// of assets inside a single transaction.
    pub fn set_asset_traits_ext_batch(
        &mut self,
        asset_ids: &[String],
        add_mask: u64,
        remove_mask: u64,
    ) -> StoreResult<usize> {
        self.run_tx(|tx, now| {
            let mut updated = 0usize;
            for aid in asset_ids {
                let prev_opt: Option<i64> = tx
                    .prepare_cached("SELECT traits_ext FROM assets WHERE id = ?1")?
                    .query_row(params![aid], |r| r.get(0))
                    .optional()?;
                let Some(prev_i64) = prev_opt else {
                    continue;
                };
                let prev = prev_i64 as u64;
                let next = (prev | add_mask) & !remove_mask;
                if next == prev {
                    continue;
                }
                tx.prepare_cached(
                    "UPDATE assets SET traits_ext = ?1, mtime_ms = ?2 WHERE id = ?3",
                )?
                .execute(params![next as i64, now, aid])?;
                updated += 1;
            }
            Ok(updated)
        })
    }



    /// Upsert sparse `asset_domain_meta` row with Undo + FTS5 sync.
    pub fn upsert_asset_domain_meta(
        &mut self,
        meta: &AssetDomainMetaRow,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, _now| {
            let prev = load_domain_meta_in_tx(tx, &meta.asset_id)?;
            write_asset_domain_meta(tx, meta)?;
            let undo_ops = match prev {
                Some(p) => vec![UndoOp::UpsertAssetDomainMeta { meta: Box::new(p) }],
                None => vec![UndoOp::DeleteAssetDomainMeta {
                    asset_id: meta.asset_id.clone(),
                }],
            };
            let redo_ops = vec![UndoOp::UpsertAssetDomainMeta {
                meta: Box::new(meta.clone()),
            }];
            Ok(UndoTxOutcome::new(
                (),
                "domain_meta.upsert",
                undo_ops,
                redo_ops,
                vec![meta.asset_id.clone()],
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Replace chunked full-text rows for `(asset_id, source_kind)` and sync FTS5 if enabled.
    pub fn replace_asset_text_chunks(
        &mut self,
        asset_id: &str,
        source_kind: &str,
        chunks: &[AssetTextChunkRow],
    ) -> StoreResult<()> {
        let fts_enabled = self.fts_enabled;
        self.run_tx(|tx, now| {
            tx.prepare_cached("DELETE FROM asset_text_content WHERE asset_id = ?1 AND source_kind = ?2")?
                .execute(params![asset_id, source_kind])?;
            if !chunks.is_empty() {
                let mut ins = tx.prepare_cached(
                    "INSERT INTO asset_text_content (
                        asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                )?;
                for c in chunks {
                    ins.execute(params![
                        asset_id,
                        source_kind,
                        c.chunk_index,
                        c.ts_start_sec,
                        c.ts_end_sec,
                        c.lang,
                        c.text,
                        if c.updated_at_ms > 0 { c.updated_at_ms } else { now },
                    ])?;
                }
            }
            if source_kind == "transcript" {
                let bit = trait_bits::HAS_TRANSCRIPT as i64;
                if chunks.is_empty() {
                    tx.prepare_cached(
                        "UPDATE assets SET traits = COALESCE(traits, 0) & ?1 WHERE id = ?2",
                    )?
                    .execute(params![!bit, asset_id])?;
                } else {
                    tx.prepare_cached(
                        "UPDATE assets SET traits = COALESCE(traits, 0) | ?1 WHERE id = ?2",
                    )?
                    .execute(params![bit, asset_id])?;
                }
            }
            Self::sync_fts_for_asset_ids_in_tx(tx, fts_enabled, &[asset_id.to_string()])?;
            Ok(())
        })
    }

    /// Explicitly run P1–P7 compound reconciliation over selected parent directories in one transaction.
    pub fn reconcile_compound_dirs(
        &mut self,
        root_id: &str,
        touched_parent_dirs: &BTreeSet<String>,
        hints_by_asset_id: &HashMap<String, CompoundHint>,
    ) -> StoreResult<CompoundReconcileReport> {
        let fts_enabled = self.fts_enabled;
        self.run_tx(|tx, _now| {
            let report = reconcile_dirs_in_tx(tx, root_id, touched_parent_dirs, hints_by_asset_id)?;
            if !report.touched_asset_ids.is_empty() {
                Self::sync_fts_for_asset_ids_in_tx(tx, fts_enabled, &report.touched_asset_ids)?;
            }
            Ok(report)
        })
    }
}

pub(super) fn validate_payload_kind(kind: &str) -> StoreResult<()> {
    const ALLOWED: &[&str] = &[
        "palette",
        "gradient",
        "easing_curve",
        "design_tokens",
        "prompt_template",
        "markdown_note",
        "code_snippet",
        "web_bookmark",
        "cloud_ref",
        "comfy_workflow",
        "archive_manifest",
    ];
    if ALLOWED.contains(&kind) {
        Ok(())
    } else {
        Err(StoreError::InvalidArgument(format!(
            "unsupported payload_kind: {kind}"
        )))
    }
}


pub(super) fn validate_text_source_kind(kind: &str) -> StoreResult<()> {
    const ALLOWED: &[&str] = &[
        "body",
        "code",
        "doc_page",
        "transcript",
        "web_text",
        "subtitle",
        "archive_names",
    ];
    if ALLOWED.contains(&kind) {
        Ok(())
    } else {
        Err(StoreError::InvalidArgument(format!(
            "unsupported text sourceKind: {kind}"
        )))
    }
}



fn default_virtual_name(kind: &str) -> &'static str {
    match kind {
        "palette" => "Untitled Palette",
        "gradient" => "Untitled Gradient",
        "easing_curve" => "Untitled Easing Curve",
        "design_tokens" => "Design Tokens",
        "prompt_template" => "Untitled Prompt",
        "markdown_note" => "Untitled Note",
        "code_snippet" => "Untitled Snippet",
        "web_bookmark" => "Web Bookmark",
        "cloud_ref" => "External Reference",
        "comfy_workflow" => "ComfyUI Workflow",
        "archive_manifest" => "Archive Manifest",
        _ => "Virtual Asset",
    }
}

fn default_virtual_ext(kind: &str, code_lang: Option<&str>) -> &'static str {
    match kind {
        "palette" | "gradient" => "json",
        "easing_curve" | "design_tokens" | "comfy_workflow" | "archive_manifest" => "json",
        "prompt_template" | "markdown_note" => "md",
        "web_bookmark" | "cloud_ref" => "url",
        "code_snippet" => match code_lang.unwrap_or("").to_ascii_lowercase().as_str() {
            "swift" => "swift",
            "python" | "py" => "py",
            "javascript" | "js" => "js",
            "typescript" | "ts" => "ts",
            "css" => "css",
            "html" => "html",
            "glsl" => "glsl",
            "wgsl" => "wgsl",
            "metal" => "metal",
            "hlsl" => "hlsl",
            "json" => "json",
            "yaml" | "yml" => "yaml",
            "toml" => "toml",
            _ => "txt",
        },
        _ => "txt",
    }
}

fn default_virtual_mime(kind: &str) -> &'static str {
    match kind {
        "prompt_template" | "markdown_note" => "text/markdown",
        "code_snippet" => "text/plain",
        "web_bookmark" | "cloud_ref" => "text/uri-list",
        _ => "application/json",
    }
}

fn build_preview_text(body_text: &str, body_json: Option<&str>) -> String {
    let src = if !body_text.trim().is_empty() {
        body_text
    } else {
        body_json.unwrap_or("")
    };
    let mut out = String::new();
    for ch in src.trim().chars() {
        if out.chars().count() >= 240 {
            break;
        }
        out.push(ch);
    }
    out
}

fn generate_virtual_asset_id() -> String {
    use rand::RngCore;
    let mut rnd = [0u8; 6];
    rand::thread_rng().fill_bytes(&mut rnd);
    let ts = now_ms().max(0) as u64;
    format!(
        "V{:08X}{:02X}{:02X}{:02X}{:02X}",
        (ts & 0xFFFF_FFFF) as u32,
        rnd[0],
        rnd[1],
        rnd[2],
        rnd[3]
    )
}

fn generate_dissolved_asset_id(parent_id: &str, idx: usize) -> String {
    use rand::RngCore;
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let prefix: String = parent_id.chars().take(6).collect();
    format!(
        "D{prefix}{idx:02X}{:02X}{:02X}{:02X}",
        rnd[0], rnd[1], rnd[2]
    )
}

fn load_v3_ext_in_tx(tx: &Transaction<'_>, asset_id: &str) -> StoreResult<AssetV3ExtRow> {
    Ok(tx
        .query_row(
            "SELECT domain, representation, subtype, card_grammar, traits,
                    compound_kind, compound_count, bundle_policy
             FROM assets WHERE id = ?1",
            params![asset_id],
            |r| {
                Ok(AssetV3ExtRow {
                    domain: r.get::<_, i64>(0)?.clamp(0, 255) as u8,
                    representation: r.get::<_, i64>(1)?.clamp(0, 3) as u8,
                    subtype: r.get::<_, i64>(2)?.clamp(0, 255) as u8,
                    card_grammar: r.get::<_, i64>(3)?.clamp(0, 7) as u8,
                    traits: r.get::<_, i64>(4)? as u64,
                    compound_kind: r.get::<_, i64>(5)?.clamp(0, 15) as u8,
                    compound_count: r.get::<_, i64>(6)?.clamp(0, u16::MAX as i64) as u16,
                    bundle_policy: r.get::<_, i64>(7)?.clamp(0, 2) as u8,
                })
            },
        )
        .optional()?
        .unwrap_or_default())
}

fn load_members_in_tx(tx: &Transaction<'_>, parent_asset_id: &str) -> StoreResult<Vec<AssetMemberRow>> {
    let mut stmt = tx.prepare_cached(
        "SELECT id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                is_missing, meta_json
         FROM asset_members WHERE parent_asset_id = ?1 ORDER BY sort_order ASC, id ASC",
    )?;
    let rows = stmt.query_map(params![parent_asset_id], map_asset_member_row)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}
