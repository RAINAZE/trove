use super::*;

impl Store {
    /// Atomically mutate v7 workflow or 1:1 extended metadata tables with full Undo + Redo capture.
    pub fn mutate_workflow(
        &mut self,
        mutation: &WorkflowMutation,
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
        let mut touched_assets: Vec<String> = Vec::new();
        let mut touched_folders: Vec<String> = Vec::new();

        match mutation {
            WorkflowMutation::UpsertStack(stack) => {
                // Snapshot existing stack with same ID and any other stack whose members will be stolen
                let mut affected_stack_ids: HashSet<String> = HashSet::new();
                affected_stack_ids.insert(stack.id.clone());
                for mid in &stack.member_ids {
                    if let Some(existing_sid) = tx
                        .query_row(
                            "SELECT stack_id FROM stack_members WHERE asset_id = ?1",
                            params![mid],
                            |r| r.get::<_, String>(0),
                        )
                        .optional()?
                    {
                        affected_stack_ids.insert(existing_sid);
                    }
                }
                let prev_self_members: Vec<String> = load_stack_row(&tx, &stack.id)?
                    .map(|s| s.member_ids)
                    .unwrap_or_default();
                let existed_self = !prev_self_members.is_empty() || load_stack_row(&tx, &stack.id)?.is_some();
                if !existed_self {
                    undo_ops.push(UndoOp::DeleteStack {
                        stack_id: stack.id.clone(),
                    });
                }
                for sid in affected_stack_ids {
                    if let Some(prev_s) = load_stack_row(&tx, &sid)? {
                        undo_ops.push(UndoOp::UpsertStack { stack: prev_s });
                    }
                }
                let next_set: HashSet<&str> = stack.member_ids.iter().map(String::as_str).collect();
                for old_mid in &prev_self_members {
                    if !next_set.contains(old_mid.as_str()) {
                        sync::record_tombstone_in_tx(&tx, "edge:stack_member", &stack.id, old_mid, now)?;
                    }
                }
                for new_mid in &stack.member_ids {
                    sync::clear_tombstone_in_tx(&tx, "edge:stack_member", &stack.id, new_mid)?;
                }
                write_stack_row(&tx, stack)?;
                redo_ops.push(UndoOp::UpsertStack {
                    stack: stack.clone(),
                });
                touched_assets.extend(stack.member_ids.iter().cloned());
            }
            WorkflowMutation::DissolveStack { stack_id } => {
                let Some(prev) = load_stack_row(&tx, stack_id)? else {
                    return Err(StoreError::NotFound(format!("stack not found: {stack_id}")));
                };
                touched_assets.extend(prev.member_ids.iter().cloned());
                for mid in &prev.member_ids {
                    sync::record_tombstone_in_tx(&tx, "edge:stack_member", stack_id, mid, now)?;
                }
                sync::record_tombstone_in_tx(&tx, "stack", stack_id, "", now)?;
                tx.execute("DELETE FROM stacks WHERE id = ?1", params![stack_id])?;
                undo_ops.push(UndoOp::UpsertStack { stack: prev });
                redo_ops.push(UndoOp::DeleteStack {
                    stack_id: stack_id.clone(),
                });
            }
            WorkflowMutation::SetTagSynonym { alias, canonical } => {
                let low = alias.trim().to_lowercase();
                let canon = canonical.trim().to_string();
                if low.is_empty() || canon.is_empty() {
                    return Err(StoreError::InvalidArgument(
                        "synonym alias and canonical must be non-empty".into(),
                    ));
                }
                let prev: Option<String> = tx
                    .query_row(
                        "SELECT canonical FROM tag_synonyms WHERE alias_lower = ?1",
                        params![low],
                        |r| r.get(0),
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO tag_synonyms (alias_lower, canonical) VALUES (?1, ?2)
                     ON CONFLICT(alias_lower) DO UPDATE SET canonical = excluded.canonical",
                    params![low, canon],
                )?;
                undo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low.clone(),
                    canonical: prev,
                });
                redo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low,
                    canonical: Some(canon),
                });
            }
            WorkflowMutation::RemoveTagSynonym { alias } => {
                let low = alias.trim().to_lowercase();
                let prev: Option<String> = tx
                    .query_row(
                        "SELECT canonical FROM tag_synonyms WHERE alias_lower = ?1",
                        params![low],
                        |r| r.get(0),
                    )
                    .optional()?;
                tx.execute("DELETE FROM tag_synonyms WHERE alias_lower = ?1", params![low])?;
                undo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low.clone(),
                    canonical: prev,
                });
                redo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low,
                    canonical: None,
                });
            }
            WorkflowMutation::SetTagParents { child, parents } => {
                let low = child.trim().to_lowercase();
                if low.is_empty() {
                    return Err(StoreError::InvalidArgument("child tag cannot be empty".into()));
                }
                let prev_parents: Vec<String> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT parent_canonical FROM tag_parents WHERE child_lower = ?1 ORDER BY parent_canonical",
                    )?;
                    let rows = stmt.query_map(params![low], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                tx.execute("DELETE FROM tag_parents WHERE child_lower = ?1", params![low])?;
                let mut clean_parents = Vec::new();
                for p in parents {
                    let pt = p.trim();
                    if !pt.is_empty() {
                        tx.execute(
                            "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
                            params![low, pt],
                        )?;
                        clean_parents.push(pt.to_string());
                    }
                }
                undo_ops.push(UndoOp::SetTagParents {
                    child_lower: low.clone(),
                    parents: prev_parents,
                });
                redo_ops.push(UndoOp::SetTagParents {
                    child_lower: low,
                    parents: clean_parents,
                });
            }
            WorkflowMutation::UpsertExclusiveFolderGroup(group) => {
                let prev: Option<ExclusiveFolderGroupRow> = tx
                    .query_row(
                        "SELECT id, name, folder_ids_json FROM exclusive_folder_groups WHERE id = ?1",
                        params![group.id],
                        |r| {
                            Ok(ExclusiveFolderGroupRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                folder_ids_json: r.get(2)?,
                            })
                        },
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO exclusive_folder_groups (id, name, folder_ids_json)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT(id) DO UPDATE SET name = excluded.name, folder_ids_json = excluded.folder_ids_json",
                    params![group.id, group.name, group.folder_ids_json],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertExclusiveFolderGroup { group: p });
                } else {
                    undo_ops.push(UndoOp::DeleteExclusiveFolderGroup {
                        group_id: group.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertExclusiveFolderGroup {
                    group: group.clone(),
                });
            }
            WorkflowMutation::DeleteExclusiveFolderGroup { group_id } => {
                let prev: Option<ExclusiveFolderGroupRow> = tx
                    .query_row(
                        "SELECT id, name, folder_ids_json FROM exclusive_folder_groups WHERE id = ?1",
                        params![group_id],
                        |r| {
                            Ok(ExclusiveFolderGroupRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                folder_ids_json: r.get(2)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!(
                        "exclusive folder group not found: {group_id}"
                    )));
                };
                tx.execute(
                    "DELETE FROM exclusive_folder_groups WHERE id = ?1",
                    params![group_id],
                )?;
                undo_ops.push(UndoOp::UpsertExclusiveFolderGroup { group: p });
                redo_ops.push(UndoOp::DeleteExclusiveFolderGroup {
                    group_id: group_id.clone(),
                });
            }
            WorkflowMutation::UpsertAutoTriageRule(rule) => {
                let prev: Option<AutoTriageRuleRow> = tx
                    .query_row(
                        "SELECT id, name, enabled, rule_json, sort_order FROM auto_triage_rules WHERE id = ?1",
                        params![rule.id],
                        |r| {
                            Ok(AutoTriageRuleRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                enabled: r.get::<_, i64>(2)? != 0,
                                rule_json: r.get(3)?,
                                sort_order: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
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
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAutoTriageRule { rule: p });
                } else {
                    undo_ops.push(UndoOp::DeleteAutoTriageRule {
                        rule_id: rule.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAutoTriageRule { rule: rule.clone() });
            }
            WorkflowMutation::DeleteAutoTriageRule { rule_id } => {
                let prev: Option<AutoTriageRuleRow> = tx
                    .query_row(
                        "SELECT id, name, enabled, rule_json, sort_order FROM auto_triage_rules WHERE id = ?1",
                        params![rule_id],
                        |r| {
                            Ok(AutoTriageRuleRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                enabled: r.get::<_, i64>(2)? != 0,
                                rule_json: r.get(3)?,
                                sort_order: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!(
                        "auto triage rule not found: {rule_id}"
                    )));
                };
                tx.execute(
                    "DELETE FROM auto_triage_rules WHERE id = ?1",
                    params![rule_id],
                )?;
                undo_ops.push(UndoOp::UpsertAutoTriageRule { rule: p });
                redo_ops.push(UndoOp::DeleteAutoTriageRule {
                    rule_id: rule_id.clone(),
                });
            }
            WorkflowMutation::UpsertMoodboard(board) => {
                let prev = load_moodboard_row(&tx, &board.id)?;
                if let Some(ref p) = prev {
                    let next_nids: HashSet<&str> = board.nodes.iter().map(|n| n.id.as_str()).collect();
                    for old_n in &p.nodes {
                        if !next_nids.contains(old_n.id.as_str()) {
                            sync::record_tombstone_in_tx(
                                &tx,
                                "edge:moodboard_node",
                                &board.id,
                                &old_n.id,
                                now,
                            )?;
                        }
                    }
                }
                for n in &board.nodes {
                    sync::clear_tombstone_in_tx(&tx, "edge:moodboard_node", &board.id, &n.id)?;
                }
                write_moodboard_row(&tx, board)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertMoodboard { board: p });
                } else {
                    undo_ops.push(UndoOp::DeleteMoodboard {
                        board_id: board.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertMoodboard {
                    board: board.clone(),
                });
            }
            WorkflowMutation::DeleteMoodboard { board_id } => {
                let Some(prev) = load_moodboard_row(&tx, board_id)? else {
                    return Err(StoreError::NotFound(format!(
                        "moodboard not found: {board_id}"
                    )));
                };
                graph::cleanup_moodboard_edges_before_board_delete_in_tx(
                    &tx,
                    board_id,
                    now,
                    &mut touched_assets,
                )?;
                for n in &prev.nodes {
                    sync::record_tombstone_in_tx(&tx, "edge:moodboard_node", board_id, &n.id, now)?;
                }
                sync::record_tombstone_in_tx(&tx, "moodboard", board_id, "", now)?;
                tx.execute("DELETE FROM moodboards WHERE id = ?1", params![board_id])?;
                undo_ops.push(UndoOp::UpsertMoodboard { board: prev });
                redo_ops.push(UndoOp::DeleteMoodboard {
                    board_id: board_id.clone(),
                });
            }
            WorkflowMutation::SetFolderBlueprint {
                folder_id,
                blueprint_json,
            } => {
                let Some(prev) = load_folder_row(&tx, folder_id)? else {
                    return Err(StoreError::NotFound(format!(
                        "folder not found: {folder_id}"
                    )));
                };
                tx.execute(
                    "UPDATE folders SET blueprint_json = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    params![blueprint_json, now, folder_id],
                )?;
                undo_ops.push(UndoOp::SetFolderBlueprint {
                    folder_id: folder_id.clone(),
                    blueprint_json: prev.blueprint_json,
                });
                redo_ops.push(UndoOp::SetFolderBlueprint {
                    folder_id: folder_id.clone(),
                    blueprint_json: blueprint_json.clone(),
                });
                touched_folders.push(folder_id.clone());
            }
            WorkflowMutation::UpsertSmartFolder(sf) => {
                let prev: Option<SmartFolderRow> = tx
                    .query_row(
                        "SELECT id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms
                         FROM smart_folders WHERE id = ?1",
                        params![sf.id],
                        |r| {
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
                        },
                    )
                    .optional()?;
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
                        sf.id,
                        sf.parent_id,
                        sf.name,
                        sf.icon,
                        sf.icon_color,
                        sf.description,
                        sf.conditions_json,
                        sf.sort_order,
                        sf.updated_at_ms,
                    ],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertSmartFolder {
                        smart_folder: Box::new(p),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteSmartFolder { id: sf.id.clone() });
                }
                redo_ops.push(UndoOp::UpsertSmartFolder {
                    smart_folder: Box::new(sf.clone()),
                });
            }
            WorkflowMutation::DeleteSmartFolder { id } => {
                let prev: Option<SmartFolderRow> = tx
                    .query_row(
                        "SELECT id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms
                         FROM smart_folders WHERE id = ?1",
                        params![id],
                        |r| {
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
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!("smart folder not found: {id}")));
                };
                tx.execute("DELETE FROM smart_folders WHERE id = ?1", params![id])?;
                undo_ops.push(UndoOp::UpsertSmartFolder {
                    smart_folder: Box::new(p),
                });
                redo_ops.push(UndoOp::DeleteSmartFolder { id: id.clone() });
            }
            WorkflowMutation::UpsertSavedFilter(flt) => {
                let prev: Option<SavedFilterRow> = tx
                    .query_row(
                        "SELECT id, name, rule_json, sort_order, updated_at_ms FROM saved_filters WHERE id = ?1",
                        params![flt.id],
                        |r| {
                            Ok(SavedFilterRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                rule_json: r.get(2)?,
                                sort_order: r.get(3)?,
                                updated_at_ms: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO saved_filters (id, name, rule_json, sort_order, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        rule_json = excluded.rule_json,
                        sort_order = excluded.sort_order,
                        updated_at_ms = excluded.updated_at_ms",
                    params![flt.id, flt.name, flt.rule_json, flt.sort_order, flt.updated_at_ms],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertSavedFilter { filter: p });
                } else {
                    undo_ops.push(UndoOp::DeleteSavedFilter { id: flt.id.clone() });
                }
                redo_ops.push(UndoOp::UpsertSavedFilter {
                    filter: flt.clone(),
                });
            }
            WorkflowMutation::DeleteSavedFilter { id } => {
                let prev: Option<SavedFilterRow> = tx
                    .query_row(
                        "SELECT id, name, rule_json, sort_order, updated_at_ms FROM saved_filters WHERE id = ?1",
                        params![id],
                        |r| {
                            Ok(SavedFilterRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                rule_json: r.get(2)?,
                                sort_order: r.get(3)?,
                                updated_at_ms: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!("saved filter not found: {id}")));
                };
                tx.execute("DELETE FROM saved_filters WHERE id = ?1", params![id])?;
                undo_ops.push(UndoOp::UpsertSavedFilter { filter: p });
                redo_ops.push(UndoOp::DeleteSavedFilter { id: id.clone() });
            }
            WorkflowMutation::UpsertTagGroup(group) => {
                let prev_base: Option<(String, String, Option<String>, Option<String>, i64)> = tx
                    .query_row(
                        "SELECT id, name, color, description, sort_order FROM tag_groups WHERE id = ?1",
                        params![group.id],
                        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                    )
                    .optional()?;
                let prev = if let Some((id, name, color, description, sort_order)) = prev_base {
                    let mut stmt = tx.prepare_cached(
                        "SELECT tag_name_lower FROM tag_group_members WHERE group_id = ?1 ORDER BY sort_order ASC",
                    )?;
                    let members_lower = stmt
                        .query_map(params![id], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    Some(TagGroupRow {
                        id,
                        name,
                        color,
                        description,
                        sort_order,
                        members_lower,
                    })
                } else {
                    None
                };
                write_tag_group_row(&tx, group)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertTagGroup { group: p });
                } else {
                    undo_ops.push(UndoOp::DeleteTagGroup {
                        id: group.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertTagGroup {
                    group: group.clone(),
                });
            }
            WorkflowMutation::DeleteTagGroup { id } => {
                let prev_base: Option<(String, String, Option<String>, Option<String>, i64)> = tx
                    .query_row(
                        "SELECT id, name, color, description, sort_order FROM tag_groups WHERE id = ?1",
                        params![id],
                        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                    )
                    .optional()?;
                let Some((gid, name, color, description, sort_order)) = prev_base else {
                    return Err(StoreError::NotFound(format!("tag group not found: {id}")));
                };
                let mut stmt = tx.prepare_cached(
                    "SELECT tag_name_lower FROM tag_group_members WHERE group_id = ?1 ORDER BY sort_order ASC",
                )?;
                let members_lower = stmt
                    .query_map(params![gid], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                tx.execute("DELETE FROM tag_groups WHERE id = ?1", params![gid])?;
                undo_ops.push(UndoOp::UpsertTagGroup {
                    group: TagGroupRow {
                        id: gid.clone(),
                        name,
                        color,
                        description,
                        sort_order,
                        members_lower,
                    },
                });
                redo_ops.push(UndoOp::DeleteTagGroup { id: gid });
            }
            WorkflowMutation::UpsertAssetExif(exif) => {
                let prev = tx
                    .query_row(
                        "SELECT asset_id, camera, lens, iso, aperture, focal_length, shutter_sec,
                                taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
                         FROM asset_exif WHERE asset_id = ?1",
                        params![exif.asset_id],
                        |r| {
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
                                raw_exif_json: r.get(12)?,
                            })
                        },
                    )
                    .optional()?;
                write_asset_exif(&tx, exif)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAssetExif { exif: Box::new(p) });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetExif {
                        asset_id: exif.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetExif {
                    exif: Box::new(exif.clone()),
                });
                touched_assets.push(exif.asset_id.clone());
            }
            WorkflowMutation::UpsertAssetAiMeta(ai) => {
                let prev = tx
                    .query_row(
                        "SELECT asset_id, generator, prompt, negative_prompt, model_name, model_hash,
                                sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
                         FROM asset_ai_meta WHERE asset_id = ?1",
                        params![ai.asset_id],
                        |r| {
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
                        },
                    )
                    .optional()?;
                write_asset_ai_meta(&tx, ai)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAssetAiMeta { ai: Box::new(p) });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetAiMeta {
                        asset_id: ai.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetAiMeta {
                    ai: Box::new(ai.clone()),
                });
                touched_assets.push(ai.asset_id.clone());
            }
            WorkflowMutation::UpsertAssetOcr(ocr) => {
                let prev = tx
                    .query_row(
                        "SELECT asset_id, text, empty_stamp, lang, updated_at_ms FROM asset_ocr WHERE asset_id = ?1",
                        params![ocr.asset_id],
                        |r| {
                            Ok(AssetOcrRow {
                                asset_id: r.get(0)?,
                                text: r.get(1)?,
                                empty_stamp: r.get(2)?,
                                lang: r.get(3)?,
                                updated_at_ms: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                write_asset_ocr(&tx, ocr)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAssetOcr { ocr: p });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetOcr {
                        asset_id: ocr.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetOcr { ocr: ocr.clone() });
                touched_assets.push(ocr.asset_id.clone());
            }
        }

        Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched_assets)?;
        let op = "workflow.mutate";
        let (seq, history) = commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)?;
        commit_store_tx!(self, tx, now);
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
