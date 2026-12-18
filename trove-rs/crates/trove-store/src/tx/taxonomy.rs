//! Folder hierarchy CRUD, privacy flags, tag mutations & ontology.

use super::*;

impl Store {
    /// Atomically create a batch of folders (supporting nested parent -> child trees in one transaction).
    pub fn create_folders_batch(
        &mut self,
        folders: &[FolderCreate],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops = Vec::with_capacity(folders.len());
            let mut redo_ops = Vec::with_capacity(folders.len());
            let mut touched_folders = Vec::with_capacity(folders.len());

            for f in folders {
                if f.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("folder.id cannot be empty".into()));
                }
                if f.source != "virtual" && f.source != "fs" {
                    return Err(StoreError::InvalidArgument(format!(
                        "invalid folder source: {}",
                        f.source
                    )));
                }
                let row = f.to_row(now);
                if let Some(prev) = load_folder_row(tx, &f.id)? {
                    undo_ops.push(UndoOp::UpsertFolder { folder: prev });
                } else {
                    undo_ops.push(UndoOp::DeleteFolder {
                        folder_id: f.id.clone(),
                    });
                }
                write_folder_row(tx, &row)?;
                redo_ops.push(UndoOp::UpsertFolder { folder: row });
                touched_folders.push(f.id.clone());
            }

            // Reverse delete order on Undo so children are deleted before parents
            undo_ops.reverse();
            Ok(UndoTxOutcome::new(
                (),
                "folder.create_batch",
                undo_ops,
                redo_ops,
                Vec::new(),
                touched_folders,
            ))
        })
    }

    /// Atomically delete one or more folders, snapshotting folder rows, surviving child
    /// parent pointers, and `asset_folders` links so Undo/Redo restores the exact hierarchy.
    pub fn delete_folders(
        &mut self,
        folder_ids: &[String],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let target_set: HashSet<&str> = folder_ids.iter().map(String::as_str).collect();

            // Snapshot existing target folders
            let mut snap_folders: Vec<FolderRow> = Vec::new();
            for fid in folder_ids {
                if let Some(row) = load_folder_row(tx, fid)? {
                    snap_folders.push(row);
                }
            }
            if snap_folders.is_empty() {
                return Err(StoreError::NotFound("no matching folders to delete".into()));
            }

            // Topologically order parents before children so Undo re-inserts parents first!
            let ordered_folders = topo_sort_folders(snap_folders);

            // Snapshot surviving child folders whose parent_id will become NULL
            let mut orphaned_children: Vec<(String, String)> = Vec::new();
            for f in &ordered_folders {
                let mut stmt = tx.prepare_cached("SELECT id FROM folders WHERE parent_id = ?1")?;
                let kids: Vec<String> = stmt
                    .query_map(params![f.id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                for kid in kids {
                    if !target_set.contains(kid.as_str()) {
                        orphaned_children.push((kid, f.id.clone()));
                    }
                }
            }

            // Snapshot all asset_folders links that will cascade-delete
            let mut lost_links: Vec<(String, String, i64)> = Vec::new();
            let mut touched_assets = HashSet::new();
            for f in &ordered_folders {
                let mut stmt = tx.prepare_cached(
                    "SELECT asset_id, folder_id, added_at_ms FROM asset_folders WHERE folder_id = ?1",
                )?;
                let mut rows = stmt.query(params![f.id])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let fid: String = r.get(1)?;
                    let ts: i64 = r.get(2)?;
                    touched_assets.insert(aid.clone());
                    lost_links.push((aid, fid, ts));
                }
            }

            // Perform delete (children first or any order since parent_id is ON DELETE SET NULL)
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut touched_folders: Vec<String> = Vec::new();
            let mut del_stmt = tx.prepare_cached("DELETE FROM folders WHERE id = ?1")?;
            for f in ordered_folders.iter().rev() {
                del_stmt.execute(params![f.id])?;
                sync::record_tombstone_in_tx(&tx, "folder", &f.id, "", now)?;
                redo_ops.push(UndoOp::DeleteFolder {
                    folder_id: f.id.clone(),
                });
                touched_folders.push(f.id.clone());
            }

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            for f in ordered_folders {
                undo_ops.push(UndoOp::UpsertFolder { folder: f });
            }
            for (kid, old_parent) in orphaned_children {
                undo_ops.push(UndoOp::SetFolderParent {
                    folder_id: kid,
                    parent_id: Some(old_parent),
                });
            }
            if !lost_links.is_empty() {
                undo_ops.push(UndoOp::RestoreAssetFolderLinks { links: lost_links });
            }

            let mut asset_list: Vec<String> = touched_assets.into_iter().collect();
            asset_list.sort();
            Ok(UndoTxOutcome::new(
                (),
                "folder.delete",
                undo_ops,
                redo_ops,
                asset_list,
                touched_folders,
            ))
        })
    }

    /// Atomically update a folder's AI/MCP/Cloud privacy flags with Undo + Redo capture.
    pub fn set_folder_privacy(
        &mut self,
        folder_id: &str,
        update: FolderPrivacyUpdate,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let Some(prev) = load_folder_row(tx, folder_id)? else {
                return Err(StoreError::NotFound(format!(
                    "folder not found: {folder_id}"
                )));
            };

            tx.prepare_cached(
                "UPDATE folders
                 SET ai_indexing_allowed = ?1, mcp_visible = ?2, cloud_ai_allowed = ?3, updated_at_ms = ?4
                 WHERE id = ?5",
            )?
            .execute(params![
                if update.ai_indexing_allowed { 1i64 } else { 0i64 },
                if update.mcp_visible { 1i64 } else { 0i64 },
                if update.cloud_ai_allowed { 1i64 } else { 0i64 },
                now,
                folder_id,
            ])?;

            let undo_ops = vec![UndoOp::SetFolderPrivacy {
                folder_id: folder_id.to_string(),
                ai_indexing_allowed: prev.ai_indexing_allowed,
                mcp_visible: prev.mcp_visible,
                cloud_ai_allowed: prev.cloud_ai_allowed,
            }];
            let redo_ops = vec![UndoOp::SetFolderPrivacy {
                folder_id: folder_id.to_string(),
                ai_indexing_allowed: update.ai_indexing_allowed,
                mcp_visible: update.mcp_visible,
                cloud_ai_allowed: update.cloud_ai_allowed,
            }];

            Ok(UndoTxOutcome::new(
                (),
                "folder.set_privacy",
                undo_ops,
                redo_ops,
                Vec::new(),
                vec![folder_id.to_string()],
            ))
        })
    }

    /// Atomically mutate tags or asset-tag assignments with full Undo + Redo capture.
    pub fn mutate_tags(
        &mut self,
        mutation: &TagMutation,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut undo_ops: Vec<UndoOp> = Vec::new();
        let mut redo_ops: Vec<UndoOp> = Vec::new();
        let mut touched_assets: HashSet<String> = HashSet::new();

        match mutation {
            TagMutation::AddToAssets {
                asset_ids,
                tags,
                is_shadow,
            } => {
                let sh = if *is_shadow { 1i64 } else { 0i64 };
                let mut added: Vec<(String, String, bool)> = Vec::new();
                for t in tags {
                    let Some(tid) = ensure_tag_id(&tx, t, now)? else {
                        continue;
                    };
                    for aid in asset_ids {
                        let inserted = tx.execute(
                            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow)
                             VALUES (?1, ?2, ?3)",
                            params![aid, tid, sh],
                        )?;
                        if inserted > 0 {
                            added.push((aid.clone(), t.trim().to_string(), *is_shadow));
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if !added.is_empty() {
                    undo_ops.push(UndoOp::RemoveAssetTagLinks {
                        links: added.clone(),
                    });
                    redo_ops.push(UndoOp::AddAssetTagLinks { links: added });
                }
            }
            TagMutation::RemoveFromAssets {
                asset_ids,
                tags,
                is_shadow,
            } => {
                let sh = if *is_shadow { 1i64 } else { 0i64 };
                let mut removed: Vec<(String, String, bool)> = Vec::new();
                for t in tags {
                    let low = t.trim().to_lowercase();
                    let Some(tag_row) = load_tag_row_by_lower(&tx, &low)? else {
                        continue;
                    };
                    for aid in asset_ids {
                        let del = tx.execute(
                            "DELETE FROM asset_tags WHERE asset_id = ?1 AND tag_id = ?2 AND is_shadow = ?3",
                            params![aid, tag_row.id, sh],
                        )?;
                        if del > 0 {
                            let ekey = format!("{low}:{sh}");
                            sync::record_tombstone_in_tx(&tx, "edge:asset_tag", aid, &ekey, now)?;
                            removed.push((aid.clone(), tag_row.name.clone(), *is_shadow));
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if !removed.is_empty() {
                    undo_ops.push(UndoOp::AddAssetTagLinks {
                        links: removed.clone(),
                    });
                    redo_ops.push(UndoOp::RemoveAssetTagLinks { links: removed });
                }
            }
            TagMutation::RenameTag { from, to } => {
                let from_low = from.trim().to_lowercase();
                let to_clean = to.trim();
                let to_low = to_clean.to_lowercase();
                if from_low.is_empty() || to_clean.is_empty() {
                    return Err(StoreError::InvalidArgument("tag names cannot be empty".into()));
                }
                let Some(src_tag) = load_tag_row_by_lower(&tx, &from_low)? else {
                    return Err(StoreError::NotFound(format!("tag not found: {from}")));
                };
                // Collect all existing links on src_tag
                let links: Vec<(String, bool)> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT asset_id, is_shadow FROM asset_tags WHERE tag_id = ?1",
                    )?;
                    let rows = stmt.query_map(params![src_tag.id], |r| {
                        Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? != 0))
                    })?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                if from_low == to_low {
                    // Case-only rename
                    let mut next_tag = src_tag.clone();
                    next_tag.name = to_clean.to_string();
                    next_tag.updated_at_ms = now;
                    tx.execute(
                        "UPDATE tags SET name = ?1, updated_at_ms = ?2 WHERE id = ?3",
                        params![to_clean, now, src_tag.id],
                    )?;
                    for (aid, _) in &links {
                        touched_assets.insert(aid.clone());
                    }
                    undo_ops.push(UndoOp::UpsertTag { tag: src_tag });
                    redo_ops.push(UndoOp::UpsertTag { tag: next_tag });
                } else {
                    // Merge/rename into target tag
                    let dst_existed = load_tag_row_by_lower(&tx, &to_low)?;
                    let dst_tid = ensure_tag_id(&tx, to_clean, now)?.unwrap();
                    let mut newly_added_dst = Vec::new();
                    let mut removed_src = Vec::new();
                    for (aid, is_sh) in &links {
                        let sh = if *is_sh { 1i64 } else { 0i64 };
                        let ins = tx.execute(
                            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
                            params![aid, dst_tid, sh],
                        )?;
                        if ins > 0 {
                            newly_added_dst.push((aid.clone(), to_clean.to_string(), *is_sh));
                        }
                        removed_src.push((aid.clone(), src_tag.name.clone(), *is_sh));
                        touched_assets.insert(aid.clone());
                    }
                    tx.execute("DELETE FROM tags WHERE id = ?1", params![src_tag.id])?;

                    undo_ops.push(UndoOp::UpsertTag {
                        tag: src_tag.clone(),
                    });
                    if !removed_src.is_empty() {
                        undo_ops.push(UndoOp::AddAssetTagLinks {
                            links: removed_src.clone(),
                        });
                    }
                    if !newly_added_dst.is_empty() {
                        undo_ops.push(UndoOp::RemoveAssetTagLinks {
                            links: newly_added_dst.clone(),
                        });
                    }
                    if dst_existed.is_none() {
                        undo_ops.push(UndoOp::DeleteTag {
                            name_lower: to_low.clone(),
                        });
                    }

                    if let Some(dst_now) = load_tag_row_by_lower(&tx, &to_low)? {
                        redo_ops.push(UndoOp::UpsertTag { tag: dst_now });
                    }
                    if !newly_added_dst.is_empty() {
                        redo_ops.push(UndoOp::AddAssetTagLinks {
                            links: newly_added_dst,
                        });
                    }
                    redo_ops.push(UndoOp::DeleteTag {
                        name_lower: src_tag.name_lower,
                    });
                }
            }
            TagMutation::MergeTags { sources, target } => {
                let target_clean = target.trim();
                let target_low = target_clean.to_lowercase();
                if target_clean.is_empty() {
                    return Err(StoreError::InvalidArgument("target tag cannot be empty".into()));
                }
                let dst_existed = load_tag_row_by_lower(&tx, &target_low)?;
                let dst_tid = ensure_tag_id(&tx, target_clean, now)?.unwrap();
                let mut added_to_dst = Vec::new();

                for s in sources {
                    let s_low = s.trim().to_lowercase();
                    if s_low.is_empty() || s_low == target_low {
                        continue;
                    }
                    let Some(src_tag) = load_tag_row_by_lower(&tx, &s_low)? else {
                        continue;
                    };
                    let links: Vec<(String, bool)> = {
                        let mut stmt = tx.prepare_cached(
                            "SELECT asset_id, is_shadow FROM asset_tags WHERE tag_id = ?1",
                        )?;
                        let rows = stmt.query_map(params![src_tag.id], |r| {
                            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? != 0))
                        })?;
                        rows.collect::<Result<Vec<_>, _>>()?
                    };
                    let mut restored_src = Vec::new();
                    for (aid, is_sh) in links {
                        let sh = if is_sh { 1i64 } else { 0i64 };
                        let ins = tx.execute(
                            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
                            params![aid, dst_tid, sh],
                        )?;
                        if ins > 0 {
                            added_to_dst.push((aid.clone(), target_clean.to_string(), is_sh));
                        }
                        restored_src.push((aid.clone(), src_tag.name.clone(), is_sh));
                        touched_assets.insert(aid);
                    }
                    tx.execute("DELETE FROM tags WHERE id = ?1", params![src_tag.id])?;
                    undo_ops.push(UndoOp::UpsertTag {
                        tag: src_tag.clone(),
                    });
                    if !restored_src.is_empty() {
                        undo_ops.push(UndoOp::AddAssetTagLinks { links: restored_src });
                    }
                    redo_ops.push(UndoOp::DeleteTag {
                        name_lower: src_tag.name_lower,
                    });
                }
                if !added_to_dst.is_empty() {
                    undo_ops.push(UndoOp::RemoveAssetTagLinks {
                        links: added_to_dst.clone(),
                    });
                    redo_ops.insert(
                        0,
                        UndoOp::AddAssetTagLinks {
                            links: added_to_dst,
                        },
                    );
                }
                if dst_existed.is_none() {
                    undo_ops.push(UndoOp::DeleteTag {
                        name_lower: target_low.clone(),
                    });
                    if let Some(dst_now) = load_tag_row_by_lower(&tx, &target_low)? {
                        redo_ops.insert(0, UndoOp::UpsertTag { tag: dst_now });
                    }
                }
            }
            TagMutation::DeleteTag { name } => {
                let low = name.trim().to_lowercase();
                let Some(src_tag) = load_tag_row_by_lower(&tx, &low)? else {
                    return Err(StoreError::NotFound(format!("tag not found: {name}")));
                };
                let links: Vec<(String, String, bool)> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT asset_id, is_shadow FROM asset_tags WHERE tag_id = ?1",
                    )?;
                    let rows = stmt.query_map(params![src_tag.id], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            src_tag.name.clone(),
                            r.get::<_, i64>(1)? != 0,
                        ))
                    })?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                for (aid, _, _) in &links {
                    touched_assets.insert(aid.clone());
                }
                tx.execute("DELETE FROM tags WHERE id = ?1", params![src_tag.id])?;
                sync::record_tombstone_in_tx(&tx, "tag", &src_tag.name_lower, "", now)?;
                undo_ops.push(UndoOp::UpsertTag {
                    tag: src_tag.clone(),
                });
                if !links.is_empty() {
                    undo_ops.push(UndoOp::AddAssetTagLinks { links });
                }
                redo_ops.push(UndoOp::DeleteTag {
                    name_lower: src_tag.name_lower,
                });
            }
            TagMutation::SetStarred { name, starred } => {
                let low = name.trim().to_lowercase();
                let prev = load_tag_row_by_lower(&tx, &low)?;
                let tid = ensure_tag_id(&tx, name, now)?
                    .ok_or_else(|| StoreError::InvalidArgument("tag name cannot be empty".into()))?;
                tx.execute(
                    "UPDATE tags SET is_starred = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    params![if *starred { 1i64 } else { 0i64 }, now, tid],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertTag { tag: p });
                } else {
                    undo_ops.push(UndoOp::DeleteTag {
                        name_lower: low.clone(),
                    });
                }
                if let Some(after) = load_tag_row_by_lower(&tx, &low)? {
                    redo_ops.push(UndoOp::UpsertTag { tag: after });
                }
            }
        }

        let mut asset_list: Vec<String> = touched_assets.into_iter().collect();
        asset_list.sort();
        Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &asset_list)?;

        let op = "tag.mutate";
        let (seq, history) = commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)?;
        commit_store_tx!(self, tx, now);
        self.sync_xmp_sidecars_for_assets(&asset_list);

        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: asset_list,
            touched_folder_ids: Vec::new(),
            history,
        })
    }


    /// Atomically update mutable properties of an existing folder (`name`, `order_by`,
    /// `sort_increase`, `description`, `icon`, `icon_color`, `sort_order`) with Undo + Redo.
    pub fn update_folder(
        &mut self,
        folder_id: &str,
        patch: &FolderPatch,
        label: &str,
    ) -> StoreResult<(FolderRow, MutationReport)> {
        self.run_undo_tx(label, |tx, now| {
            let Some(prev) = load_folder_row(tx, folder_id)? else {
                return Err(StoreError::NotFound(format!("folder not found: {folder_id}")));
            };
            let mut next = prev.clone();
            if let Some(ref v) = patch.name {
                next.name = v.clone();
            }
            if let Some(ref v) = patch.description {
                next.description = v.clone();
            }
            if let Some(ref v) = patch.icon {
                next.icon = v.clone();
            }
            if let Some(ref v) = patch.icon_color {
                next.icon_color = v.clone();
            }
            if let Some(ref v) = patch.order_by {
                next.order_by = v.clone();
            }
            if let Some(v) = patch.sort_increase {
                next.sort_increase = v;
            }
            if let Some(v) = patch.sort_order {
                next.sort_order = v;
            }
            next.updated_at_ms = now;
            write_folder_row(tx, &next)?;
            let undo_ops = vec![UndoOp::UpsertFolder { folder: prev.clone() }];
            let redo_ops = vec![UndoOp::UpsertFolder { folder: next }];
            Ok(UndoTxOutcome::new(
                prev,
                "folder.update",
                undo_ops,
                redo_ops,
                Vec::new(),
                vec![folder_id.to_string()],
            ))
        })
    }

    /// Atomically move a folder under `new_parent_id` (or root if `None`) at optional sibling
    /// `index`, updating sibling `sort_order`s with cycle protection and Undo + Redo.
    pub fn move_folder(
        &mut self,
        folder_id: &str,
        new_parent_id: Option<&str>,
        index: Option<i64>,
        label: &str,
    ) -> StoreResult<(usize, MutationReport)> {
        self.run_undo_tx(label, |tx, now| {
            let Some(target) = load_folder_row(tx, folder_id)? else {
                return Err(StoreError::NotFound(format!("folder not found: {folder_id}")));
            };
            let dst_pid = new_parent_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(pid) = dst_pid {
                if pid == folder_id {
                    return Err(StoreError::InvalidArgument(
                        "不能把文件夹移动到它自己或它的子文件夹里".into(),
                    ));
                }
                if load_folder_row(tx, pid)?.is_none() {
                    return Err(StoreError::NotFound(format!("target folder not found: {pid}")));
                }
                // Cycle check: walk ancestors of `pid`
                let mut cur = Some(pid.to_string());
                let mut seen = HashSet::new();
                while let Some(c) = cur {
                    if !seen.insert(c.clone()) {
                        break;
                    }
                    if c == folder_id {
                        return Err(StoreError::InvalidArgument(
                            "不能把文件夹移动到它自己或它的子文件夹里".into(),
                        ));
                    }
                    cur = load_folder_row(tx, &c)?.and_then(|r| r.parent_id);
                }
            }

            // Load siblings under target parent (excluding folder_id)
            let mut sibs: Vec<FolderRow> = {
                let sql = if dst_pid.is_some() {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id = ?1 AND id != ?2 \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                } else {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id IS NULL AND id != ?1 \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                };
                let mut stmt = tx.prepare_cached(&sql)?;
                if let Some(pid) = dst_pid {
                    stmt.query_map(params![pid, folder_id], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                } else {
                    stmt.query_map(params![folder_id], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                }
            };

            let pos = match index {
                Some(i) if i >= 0 => (i as usize).min(sibs.len()),
                _ => sibs.len(),
            };

            let mut moved = target.clone();
            moved.parent_id = dst_pid.map(str::to_string);
            moved.updated_at_ms = now;
            sibs.insert(pos, moved);

            let mut undo_ops = Vec::new();
            let mut redo_ops = Vec::new();
            let mut touched_folders = Vec::new();

            for (i, row) in sibs.into_iter().enumerate() {
                let new_ord = i as i64;
                let orig = if row.id == folder_id {
                    target.clone()
                } else {
                    row.clone()
                };
                if row.id == folder_id || row.sort_order != new_ord {
                    let mut updated = row;
                    updated.sort_order = new_ord;
                    updated.updated_at_ms = now;
                    write_folder_row(tx, &updated)?;
                    undo_ops.push(UndoOp::UpsertFolder { folder: orig });
                    redo_ops.push(UndoOp::UpsertFolder { folder: updated.clone() });
                    touched_folders.push(updated.id);
                }
            }

            Ok(UndoTxOutcome::new(
                pos,
                "folder.move",
                undo_ops,
                redo_ops,
                Vec::new(),
                touched_folders,
            ))
        })
    }

    /// Atomically reorder sibling folders under `parent_id` (or root if `None`) with Undo + Redo.
    pub fn sort_folders(
        &mut self,
        parent_id: Option<&str>,
        order: &[String],
        label: &str,
    ) -> StoreResult<(Vec<String>, Vec<String>, MutationReport)> {
        let ((before, after), report) = self.run_undo_tx(label, |tx, now| {
            let pid_opt = parent_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(pid) = pid_opt {
                if load_folder_row(tx, pid)?.is_none() {
                    return Err(StoreError::NotFound(format!("parent folder not found: {pid}")));
                }
            }

            let mut sibs: Vec<FolderRow> = {
                let sql = if pid_opt.is_some() {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id = ?1 \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                } else {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id IS NULL \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                };
                let mut stmt = tx.prepare_cached(&sql)?;
                if let Some(pid) = pid_opt {
                    stmt.query_map(params![pid], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                } else {
                    stmt.query_map([], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                }
            };

            let before: Vec<String> = sibs.iter().map(|f| f.id.clone()).collect();
            let rank: HashMap<&str, usize> = order.iter().enumerate().map(|(i, s)| (s.as_str(), i)).collect();
            let fallback = rank.len();
            sibs.sort_by_key(|f| rank.get(f.id.as_str()).copied().unwrap_or(fallback));
            let after: Vec<String> = sibs.iter().map(|f| f.id.clone()).collect();

            let mut undo_ops = Vec::new();
            let mut redo_ops = Vec::new();
            let mut touched_folders = Vec::new();
            for (idx, row) in sibs.into_iter().enumerate() {
                let ord = idx as i64;
                if row.sort_order != ord {
                    let mut next = row.clone();
                    next.sort_order = ord;
                    next.updated_at_ms = now;
                    write_folder_row(tx, &next)?;
                    undo_ops.push(UndoOp::UpsertFolder { folder: row });
                    redo_ops.push(UndoOp::UpsertFolder { folder: next.clone() });
                    touched_folders.push(next.id);
                }
            }

            Ok(UndoTxOutcome::new(
                (before, after),
                "folder.sort",
                undo_ops,
                redo_ops,
                Vec::new(),
                touched_folders,
            ))
        })?;
        Ok((before, after, report))
    }

    /// Delete a folder (either `recursive = true` deleting the whole subtree, or
    /// `recursive = false` promoting direct children to the deleted folder's parent),
    /// with full reversible Undo + Redo restoring hierarchy and `asset_folders` links.
    pub fn delete_folder_tree(
        &mut self,
        fid: &str,
        recursive: bool,
        label: &str,
    ) -> StoreResult<(String, usize, MutationReport)> {
        let ((root_name, unfiled_count), report) = self.run_undo_tx(label, |tx, now| {
            let Some(root_row) = load_folder_row(tx, fid)? else {
                return Err(StoreError::NotFound(format!("folder not found: {fid}")));
            };
            let root_name = root_row.name.clone();
            let root_parent = root_row.parent_id.clone();

            // Collect all folders to delete
            let mut snap_folders: Vec<FolderRow> = vec![root_row];
            if recursive {
                let mut stack = vec![fid.to_string()];
                let mut seen = HashSet::new();
                seen.insert(fid.to_string());
                let sql = format!("SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id = ?1");
                while let Some(cur) = stack.pop() {
                    let kids: Vec<FolderRow> = {
                        let mut stmt = tx.prepare_cached(&sql)?;
                        let rows = stmt.query_map(params![cur], map_folder_row)?;
                        rows.collect::<Result<Vec<_>, _>>()?
                    };
                    for k in kids {
                        if seen.insert(k.id.clone()) {
                            stack.push(k.id.clone());
                            snap_folders.push(k);
                        }
                    }
                }
            }
            let ordered = topo_sort_folders(snap_folders);
            let del_set: HashSet<&str> = ordered.iter().map(|f| f.id.as_str()).collect();

            // Direct children that survive when recursive == false get reparented to `root_parent`
            let mut reparented: Vec<(String, Option<String>)> = Vec::new();
            if !recursive {
                let mut stmt = tx.prepare_cached("SELECT id FROM folders WHERE parent_id = ?1")?;
                let kids: Vec<String> = stmt
                    .query_map(params![fid], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                for kid in kids {
                    if !del_set.contains(kid.as_str()) {
                        reparented.push((kid, Some(fid.to_string())));
                    }
                }
            }

            // Snapshot all asset_folders links that will cascade-delete
            let mut lost_links: Vec<(String, String, i64)> = Vec::new();
            let mut touched_assets = HashSet::new();
            for f in &ordered {
                let mut stmt = tx.prepare_cached(
                    "SELECT asset_id, folder_id, added_at_ms FROM asset_folders WHERE folder_id = ?1",
                )?;
                let mut rows = stmt.query(params![f.id])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let folder_id: String = r.get(1)?;
                    let ts: i64 = r.get(2)?;
                    touched_assets.insert(aid.clone());
                    lost_links.push((aid, folder_id, ts));
                }
            }

            // Execute reparents + deletes
            let mut redo_ops = Vec::new();
            let mut touched_folders = Vec::new();
            {
                let mut upd = tx.prepare_cached(
                    "UPDATE folders SET parent_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
                )?;
                for (kid, _) in &reparented {
                    upd.execute(params![root_parent, now, kid])?;
                    redo_ops.push(UndoOp::SetFolderParent {
                        folder_id: kid.clone(),
                        parent_id: root_parent.clone(),
                    });
                    touched_folders.push(kid.clone());
                }
            }
            {
                let mut del = tx.prepare_cached("DELETE FROM folders WHERE id = ?1")?;
                for f in ordered.iter().rev() {
                    del.execute(params![f.id])?;
                    sync::record_tombstone_in_tx(tx, "folder", &f.id, "", now)?;
                    redo_ops.push(UndoOp::DeleteFolder {
                        folder_id: f.id.clone(),
                    });
                    touched_folders.push(f.id.clone());
                }
            }

            let mut undo_ops = Vec::new();
            for f in ordered {
                undo_ops.push(UndoOp::UpsertFolder { folder: f });
            }
            for (kid, old_parent) in reparented {
                undo_ops.push(UndoOp::SetFolderParent {
                    folder_id: kid,
                    parent_id: old_parent,
                });
            }
            if !lost_links.is_empty() {
                undo_ops.push(UndoOp::RestoreAssetFolderLinks { links: lost_links });
            }

            let mut asset_list: Vec<String> = touched_assets.into_iter().collect();
            asset_list.sort();
            let unfiled_count = asset_list.len();
            Ok(UndoTxOutcome::new(
                (root_name, unfiled_count),
                "folder.delete",
                undo_ops,
                redo_ops,
                asset_list,
                touched_folders,
            ))
        })?;
        Ok((root_name, unfiled_count, report))
    }


    /// Ensure relative folder chains exist under `parent_id` (reusing existing matching trimmed
    /// sibling names). Returns `(rel_path -> folder_id, newly_created_rows, summary_json_vec)`.
    /// When `record_undo == true`, commits a standalone Undo entry immediately; when `false`,
    /// the caller MUST include the returned `newly_created_rows` in a subsequent grouped undo entry.
    pub fn ensure_folder_paths(
        &mut self,
        parent_id: Option<&str>,
        rel_paths: &[Vec<String>],
        record_undo: bool,
        label: &str,
    ) -> StoreResult<(
        HashMap<Vec<String>, String>,
        Vec<FolderRow>,
        Vec<serde_json::Value>,
    )> {
        self.run_tx(|tx, now| {
            let root_pid = parent_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(pid) = root_pid {
                if load_folder_row(tx, pid)?.is_none() {
                    return Err(StoreError::NotFound(format!("parent folder not found: {pid}")));
                }
            }

            // Load existing folders for fast sibling lookup + ID uniqueness
            let existing_folders: Vec<FolderRow> = {
                let sql = format!(
                    "SELECT {FOLDER_SELECT_COLS} FROM folders ORDER BY sort_order ASC, name ASC, id ASC"
                );
                let mut stmt = tx.prepare_cached(&sql)?;
                let rows = stmt.query_map([], map_folder_row)?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            let mut used_ids: HashSet<String> =
                existing_folders.iter().map(|f| f.id.clone()).collect();
            let mut sibling_by_name: HashMap<(Option<String>, String), String> = HashMap::new();
            let mut max_sort_by_parent: HashMap<Option<String>, i64> = HashMap::new();
            for f in &existing_folders {
                sibling_by_name.insert((f.parent_id.clone(), f.name.trim().to_string()), f.id.clone());
                let e = max_sort_by_parent.entry(f.parent_id.clone()).or_insert(-1);
                if f.sort_order > *e {
                    *e = f.sort_order;
                }
            }

            let mut uniq: HashSet<Vec<String>> = HashSet::new();
            for rel in rel_paths {
                for depth in 1..=rel.len() {
                    let pref: Vec<String> = rel[..depth]
                        .iter()
                        .map(|s| s.trim().to_string())
                        .collect();
                    if pref.iter().all(|s| !s.is_empty()) {
                        uniq.insert(pref);
                    }
                }
            }
            let mut sorted: Vec<Vec<String>> = uniq.into_iter().collect();
            sorted.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));

            let mut made: HashMap<Vec<String>, String> = HashMap::new();
            let mut created_rows: Vec<FolderRow> = Vec::new();
            let mut summary_vec: Vec<serde_json::Value> = Vec::new();
            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();

            for rel in sorted {
                let nm = rel.last().unwrap().clone();
                let pid_opt: Option<String> = if rel.len() == 1 {
                    root_pid.map(str::to_string)
                } else {
                    made.get(&rel[..rel.len() - 1]).cloned()
                };
                if let Some(eid) = sibling_by_name.get(&(pid_opt.clone(), nm.clone())).cloned() {
                    made.insert(rel, eid.clone());
                    summary_vec.push(json!({"id": eid, "name": nm, "reused": true}));
                } else {
                    let nid = gen_unique_folder_id(&used_ids);
                    used_ids.insert(nid.clone());
                    let next_ord = {
                        let e = max_sort_by_parent.entry(pid_opt.clone()).or_insert(-1);
                        *e += 1;
                        *e
                    };
                    let row = FolderRow {
                        id: nid.clone(),
                        parent_id: pid_opt.clone(),
                        name: nm.clone(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".to_string(),
                        fs_rel_dir: None,
                        sort_order: next_ord,
                        order_by: "GLOBAL".to_string(),
                        sort_increase: true,
                        password_hash: String::new(),
                        password_tips: String::new(),
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: false,
                        blueprint_json: None,
                        created_at_ms: now,
                        updated_at_ms: now,
                        extra_json: None,
                    };
                    write_folder_row(tx, &row)?;
                    sibling_by_name.insert((pid_opt, nm.clone()), nid.clone());
                    undo_ops.push(UndoOp::DeleteFolder {
                        folder_id: nid.clone(),
                    });
                    redo_ops.push(UndoOp::UpsertFolder {
                        folder: row.clone(),
                    });
                    created_rows.push(row);
                    made.insert(rel, nid.clone());
                    summary_vec.push(json!({"id": nid, "name": nm, "reused": false}));
                }
            }

            if record_undo && !created_rows.is_empty() {
                undo_ops.reverse();
                commit_undo_log_entry(tx, "folder.ensure_paths", label, &undo_ops, &redo_ops, now)?;
            }
            Ok((made, created_rows, summary_vec))
        })
    }



    /// Convenience wrapper over `set_folder_privacy` taking individual privacy booleans.
    pub fn set_folder_privacy_flags(
        &mut self,
        folder_id: &str,
        ai_indexing_allowed: bool,
        mcp_visible: bool,
        cloud_ai_allowed: bool,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.set_folder_privacy(
            folder_id,
            FolderPrivacyUpdate {
                ai_indexing_allowed,
                mcp_visible,
                cloud_ai_allowed,
            },
            label,
        )
    }

}

/// Topologically sort folders so parents always precede their children in the returned Vec.
pub fn topo_sort_folders(folders: Vec<FolderRow>) -> Vec<FolderRow> {
    let mut remaining: HashMap<String, FolderRow> = folders
        .into_iter()
        .map(|f| (f.id.clone(), f))
        .collect();
    let mut out = Vec::with_capacity(remaining.len());
    let mut placed: HashSet<String> = HashSet::new();

    while !remaining.is_empty() {
        let mut ready: Vec<String> = remaining
            .iter()
            .filter(|(_, f)| {
                f.parent_id
                    .as_ref()
                    .is_none_or(|pid| !remaining.contains_key(pid) || placed.contains(pid))
            })
            .map(|(id, _)| id.clone())
            .collect();
        ready.sort();
        if ready.is_empty() {
            // Cycle safety fallback
            let mut rest: Vec<String> = remaining.keys().cloned().collect();
            rest.sort();
            ready = rest;
        }
        for id in ready {
            if let Some(row) = remaining.remove(&id) {
                placed.insert(id);
                out.push(row);
            }
        }
    }
    out
}

