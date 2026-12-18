//! Structured workflow CRUD, JSON mutation router, and workflow KV persistence.

use super::*;
use super::assets::validate_text_source_kind;

mod transaction;

impl Store {
    /// Execute a structured v7 workflow JSON mutation directly against SQLite.
    ///
    /// Supported `op` values:
    /// - `triage.set` (undoable): `{"assetIds"|"itemIds"|"ids": [...], "triage"|"flag"|"value": 0|1|2}`
    ///   or `{"triageMap": {"A1": 1, "A2": 2}}`
    /// - `stack.upsert` / `stack.create` (undoable): `{"id"?, "name"?, "leadItemId"|"leadAssetId"?, "memberIds": [...]}`
    /// - `stack.dissolve` / `stack.delete` (undoable): `{"stackId"|"id": "..."}`
    /// - `tag_synonym.set` / `tag_synonym.remove` (undoable)
    /// - `tag_parent.set` / `tag_parent.add` / `tag_parent.remove` (undoable)
    /// - `shadow_tags.add` / `shadow_tags.remove` / `shadow_tags.set` (undoable)
    /// - `exclusive_group.upsert` / `exclusive_group.delete` (undoable)
    /// - `folder_blueprint.set` (undoable)
    /// - `auto_triage_rule.upsert` / `auto_triage_rule.delete` (undoable)
    /// - `moodboard.upsert` / `moodboard.delete` (undoable)
    /// - `people.upsert` / `people.delete` / `people.set_assets` / `people.replace_all`
    /// - `ocr.merge` / `ocr.merge_empty` / `ocr.clear`
    /// - `doc.import_v7` (bulk import of a `V7LibraryMetadataDoc` JSON document)
    /// - `library.set_sync_safe_mode` / `library.set_xmp_mode` / `library.ensure_fts_index`
    /// Execute a structured v7/v0.9.5 workflow JSON mutation directly against SQLite,
    /// returning both `MutationReport` and optional op-specific extra result JSON
    /// (e.g. `{"upserted": Int}`, `{"written": Int}`, `{"created": Int, "skipped": Int}`).
    pub fn workflow_mutate_with_result_json(
        &mut self,
        op: &str,
        payload_json: &str,
    ) -> StoreResult<(MutationReport, Option<Value>)> {
        self.ensure_not_conflicted()?;
        let op_norm = op.trim().to_ascii_lowercase();
        let payload: Value = if payload_json.trim().is_empty() {
            json!({})
        } else {
            serde_json::from_str(payload_json)?
        };
        let obj = payload.as_object().ok_or_else(|| {
            StoreError::InvalidArgument("workflow payload must be a JSON object".into())
        })?;
        let custom_label = obj
            .get("label")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut extra_result: Option<Value> = None;
        let res: StoreResult<MutationReport> = match op_norm.as_str() {
            // --- Triage (writes undo_log!) ---
            "triage.set" | "set_triage" => {
                let mut patches: Vec<AssetPatch> = Vec::new();
                if let Some(tmap) = obj
                    .get("triageMap")
                    .or_else(|| obj.get("triageFlags"))
                    .and_then(|v| v.as_object())
                {
                    for (aid, v) in tmap {
                        let tr = v.as_i64().unwrap_or(0).clamp(0, 2);
                        if asset_exists(&self.conn, aid)? {
                            patches.push(AssetPatch {
                                asset_id: aid.clone(),
                                triage: Some(tr),
                                ..Default::default()
                            });
                        }
                    }
                } else {
                    let triage_val = obj
                        .get("triage")
                        .or_else(|| obj.get("flag"))
                        .or_else(|| obj.get("value"))
                        .and_then(|v| {
                            v.as_i64().or_else(|| {
                                v.as_str().map(|s| match s.trim().to_ascii_lowercase().as_str() {
                                    "pick" | "1" => 1,
                                    "reject" | "2" => 2,
                                    _ => 0,
                                })
                            })
                        })
                        .ok_or_else(|| {
                            StoreError::InvalidArgument("triage.set requires integer triage/flag".into())
                        })?
                        .clamp(0, 2);
                    let ids = extract_id_list(obj, &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"]);
                    for aid in ids {
                        let exists: bool = self
                            .conn
                            .query_row(
                                "SELECT 1 FROM assets WHERE id = ?1",
                                params![aid],
                                |_| Ok(true),
                            )
                            .optional()?
                            .unwrap_or(false);
                        if exists {
                            patches.push(AssetPatch {
                                asset_id: aid,
                                triage: Some(triage_val),
                                ..Default::default()
                            });
                        }
                    }
                }
                if patches.is_empty() {
                    return Ok((MutationReport {
                        seq: 0,
                        op: "triage.set".into(),
                        label: custom_label.unwrap_or("设置审片标记").into(),
                        touched_asset_ids: Vec::new(),
                        touched_folder_ids: Vec::new(),
                        history: self.history_state()?,
                    }, None));
                }
                let lbl = custom_label.unwrap_or("设置审片标记");
                let mut rep = self.update_assets_batch(&patches, lbl)?;
                rep.op = "triage.set".into();
                Ok(rep)
            }

            // --- Stacks (writes undo_log, cleans up depleted stacks cleanly!) ---
            "stack.upsert" | "stack.create" | "upsert_stack" => {
                let raw_members = extract_id_list(obj, &["memberIds", "assetIds", "itemIds", "ids"]);
                let mut unique_members: Vec<String> = Vec::with_capacity(raw_members.len());
                let mut seen = HashSet::new();
                for mid in raw_members {
                    if !mid.is_empty() && seen.insert(mid.clone()) {
                        unique_members.push(mid);
                    }
                }
                if unique_members.len() < 2 {
                    return Err(StoreError::InvalidArgument(
                        "stack.upsert requires at least 2 unique memberIds".into(),
                    ));
                }
                let now = now_ms();
                let stack_id = obj
                    .get("id")
                    .or_else(|| obj.get("stackId"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| {
                        use rand::Rng;
                        let n: u32 = rand::thread_rng().gen();
                        format!("stk_{n:08x}")
                    });
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("叠放 ({})", unique_members.len()));
                let lead_req = obj
                    .get("leadItemId")
                    .or_else(|| obj.get("leadAssetId"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let lead_asset_id = lead_req
                    .filter(|l| unique_members.iter().any(|m| m == l))
                    .map(str::to_string)
                    .unwrap_or_else(|| unique_members[0].clone());
                let created_at_ms = obj
                    .get("createdAtMs")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(now);

                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let member_set: HashSet<&str> = unique_members.iter().map(String::as_str).collect();
                let mut affected_sids: HashSet<String> = HashSet::new();
                affected_sids.insert(stack_id.clone());
                for mid in &unique_members {
                    if let Some(sid) = tx
                        .query_row(
                            "SELECT stack_id FROM stack_members WHERE asset_id = ?1",
                            params![mid],
                            |r| r.get::<_, String>(0),
                        )
                        .optional()?
                    {
                        affected_sids.insert(sid);
                    }
                }

                let mut undo_ops: Vec<UndoOp> = Vec::new();
                let mut redo_ops: Vec<UndoOp> = Vec::new();
                let mut touched_assets: HashSet<String> =
                    unique_members.iter().cloned().collect();

                let existed_self = load_stack_row(&tx, &stack_id)?.is_some();
                if !existed_self {
                    undo_ops.push(UndoOp::DeleteStack {
                        stack_id: stack_id.clone(),
                    });
                }

                let mut other_updates: Vec<(String, Option<StackRow>)> = Vec::new();
                for sid in affected_sids {
                    if let Some(prev_s) = load_stack_row(&tx, &sid)? {
                        for m in &prev_s.member_ids {
                            touched_assets.insert(m.clone());
                        }
                        if sid != stack_id {
                            let rem: Vec<String> = prev_s
                                .member_ids
                                .iter()
                                .filter(|m| !member_set.contains(m.as_str()))
                                .cloned()
                                .collect();
                            if rem.len() < 2 {
                                other_updates.push((sid.clone(), None));
                            } else {
                                let mut upd = prev_s.clone();
                                if !rem.contains(&upd.lead_asset_id) {
                                    upd.lead_asset_id = rem[0].clone();
                                }
                                upd.member_ids = rem;
                                other_updates.push((sid.clone(), Some(upd)));
                            }
                        }
                        undo_ops.push(UndoOp::UpsertStack { stack: prev_s });
                    }
                }

                // Apply cleanup to other stacks whose members were stolen
                for (other_sid, next_opt) in other_updates {
                    match next_opt {
                        None => {
                            tx.execute("DELETE FROM stacks WHERE id = ?1", params![other_sid])?;
                            redo_ops.push(UndoOp::DeleteStack {
                                stack_id: other_sid,
                            });
                        }
                        Some(upd_s) => {
                            write_stack_row(&tx, &upd_s)?;
                            redo_ops.push(UndoOp::UpsertStack { stack: upd_s });
                        }
                    }
                }

                let stack_row = StackRow {
                    id: stack_id,
                    name,
                    lead_asset_id,
                    created_at_ms,
                    member_ids: unique_members,
                };
                write_stack_row(&tx, &stack_row)?;
                redo_ops.push(UndoOp::UpsertStack { stack: stack_row });

                let lbl = custom_label.unwrap_or("创建/更新叠放");
                let (seq, history) =
                    commit_undo_log_entry(&tx, "stack.upsert", lbl, &undo_ops, &redo_ops, now)?;
                tx.commit()?;
                let mut tlist: Vec<String> = touched_assets.into_iter().collect();
                tlist.sort();
                Ok(MutationReport {
                    seq,
                    op: "stack.upsert".into(),
                    label: lbl.into(),
                    touched_asset_ids: tlist,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "stack.dissolve" | "stack.delete" | "dissolve_stack" => {
                let sid = require_str(obj, &["stackId", "id"])?;
                let lbl = custom_label.unwrap_or("解散叠放");
                self.mutate_workflow(&WorkflowMutation::DissolveStack { stack_id: sid }, lbl)
            }

            // --- Tag Synonyms ---
            "tag_synonym.set" | "set_tag_synonym" => {
                let alias = require_str(obj, &["alias", "aliasLower"])?;
                let canonical = require_str(obj, &["canonical", "target"])?;
                let lbl = custom_label.unwrap_or("设置标签同义词");
                self.mutate_workflow(
                    &WorkflowMutation::SetTagSynonym { alias, canonical },
                    lbl,
                )
            }
            "tag_synonym.remove" | "tag_synonym.delete" | "remove_tag_synonym" => {
                let alias = require_str(obj, &["alias", "aliasLower"])?;
                let lbl = custom_label.unwrap_or("移除标签同义词");
                self.mutate_workflow(&WorkflowMutation::RemoveTagSynonym { alias }, lbl)
            }

            // --- Tag Parents ---
            "tag_parent.set" | "set_tag_parents" => {
                let child = require_str(obj, &["child", "childLower"])?;
                let parents = extract_id_list(obj, &["parents", "parentCanonicals"]);
                let lbl = custom_label.unwrap_or("设置父标签");
                self.mutate_workflow(&WorkflowMutation::SetTagParents { child, parents }, lbl)
            }
            "tag_parent.add" | "add_tag_parent" => {
                let child = require_str(obj, &["child", "childLower"])?;
                let parent = require_str(obj, &["parent", "parentCanonical"])?;
                let child_low = child.trim().to_lowercase();
                let mut cur: Vec<String> = {
                    let mut stmt = self.conn.prepare_cached(
                        "SELECT parent_canonical FROM tag_parents WHERE child_lower = ?1 ORDER BY parent_canonical",
                    )?;
                    let rows = stmt.query_map(params![child_low], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                if !cur.iter().any(|p| p.eq_ignore_ascii_case(parent.trim())) {
                    cur.push(parent.trim().to_string());
                }
                let lbl = custom_label.unwrap_or("添加父标签");
                self.mutate_workflow(
                    &WorkflowMutation::SetTagParents {
                        child,
                        parents: cur,
                    },
                    lbl,
                )
            }
            "tag_parent.remove" | "remove_tag_parent" => {
                let child = require_str(obj, &["child", "childLower"])?;
                let parent = require_str(obj, &["parent", "parentCanonical"])?;
                let child_low = child.trim().to_lowercase();
                let cur: Vec<String> = {
                    let mut stmt = self.conn.prepare_cached(
                        "SELECT parent_canonical FROM tag_parents WHERE child_lower = ?1 ORDER BY parent_canonical",
                    )?;
                    let rows = stmt.query_map(params![child_low], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                let next: Vec<String> = cur
                    .into_iter()
                    .filter(|p| !p.eq_ignore_ascii_case(parent.trim()))
                    .collect();
                let lbl = custom_label.unwrap_or("移除父标签");
                self.mutate_workflow(
                    &WorkflowMutation::SetTagParents {
                        child,
                        parents: next,
                    },
                    lbl,
                )
            }

            // --- Shadow Tags ---
            "shadow_tags.add" | "add_shadow_tags" => {
                let asset_ids =
                    extract_id_list(obj, &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"]);
                let tags = extract_id_list(obj, &["tags", "tag"]);
                let lbl = custom_label.unwrap_or("添加影子标签");
                self.mutate_tags(
                    &TagMutation::AddToAssets {
                        asset_ids,
                        tags,
                        is_shadow: true,
                    },
                    lbl,
                )
            }
            "shadow_tags.remove" | "remove_shadow_tags" => {
                let asset_ids =
                    extract_id_list(obj, &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"]);
                let tags = extract_id_list(obj, &["tags", "tag"]);
                let lbl = custom_label.unwrap_or("移除影子标签");
                self.mutate_tags(
                    &TagMutation::RemoveFromAssets {
                        asset_ids,
                        tags,
                        is_shadow: true,
                    },
                    lbl,
                )
            }
            "shadow_tags.set" | "set_shadow_tags" => {
                let asset_id = require_str(obj, &["assetId", "itemId", "id"])?;
                let tags = extract_id_list(obj, &["tags"]);
                let lbl = custom_label.unwrap_or("设置影子标签");
                self.update_assets_batch(
                    &[AssetPatch {
                        asset_id,
                        shadow_tags: Some(tags),
                        ..Default::default()
                    }],
                    lbl,
                )
            }

            // --- Exclusive Folder Groups ---
            "exclusive_group.upsert" | "upsert_exclusive_folder_group" => {
                let id = require_str(obj, &["id", "groupId"])?;
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let folder_ids_json = if let Some(s) = obj.get("folderIdsJson").and_then(|v| v.as_str()) {
                    s.to_string()
                } else {
                    let fids = extract_id_list(obj, &["folderIds"]);
                    serde_json::to_string(&fids)?
                };
                let lbl = custom_label.unwrap_or("更新互斥文件夹组");
                self.mutate_workflow(
                    &WorkflowMutation::UpsertExclusiveFolderGroup(ExclusiveFolderGroupRow {
                        id,
                        name,
                        folder_ids_json,
                    }),
                    lbl,
                )
            }
            "exclusive_group.delete" | "delete_exclusive_folder_group" => {
                let group_id = require_str(obj, &["groupId", "id"])?;
                let lbl = custom_label.unwrap_or("删除互斥文件夹组");
                self.mutate_workflow(
                    &WorkflowMutation::DeleteExclusiveFolderGroup { group_id },
                    lbl,
                )
            }

            // --- Folder Blueprints ---
            "folder_blueprint.set" | "set_folder_blueprint" => {
                let folder_id = require_str(obj, &["folderId", "id"])?;
                let blueprint_json = if let Some(v) = obj.get("blueprintJson") {
                    if v.is_null() {
                        None
                    } else {
                        v.as_str()
                            .filter(|s| !s.trim().is_empty())
                            .map(str::to_string)
                    }
                } else if let Some(v) = obj.get("blueprint") {
                    if v.is_null() {
                        None
                    } else {
                        Some(serde_json::to_string(v)?)
                    }
                } else {
                    None
                };
                let lbl = custom_label.unwrap_or("设置文件夹蓝图");
                self.mutate_workflow(
                    &WorkflowMutation::SetFolderBlueprint {
                        folder_id,
                        blueprint_json,
                    },
                    lbl,
                )
            }

            // --- Auto-Triage Rules ---
            "auto_triage_rule.upsert" | "upsert_auto_triage_rule" => {
                let rule_obj = obj.get("rule").and_then(|v| v.as_object()).unwrap_or(obj);
                let id = require_str(rule_obj, &["id", "ruleId"])?;
                let name = rule_obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let enabled = rule_obj
                    .get("enabled")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let sort_order = rule_obj
                    .get("sortOrder")
                    .or_else(|| obj.get("sortOrder"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0);
                let rule_json = if let Some(s) = obj.get("ruleJson").and_then(|v| v.as_str()) {
                    s.to_string()
                } else {
                    serde_json::to_string(rule_obj)?
                };
                let lbl = custom_label.unwrap_or("更新自动审片规则");
                self.mutate_workflow(
                    &WorkflowMutation::UpsertAutoTriageRule(AutoTriageRuleRow {
                        id,
                        name,
                        enabled,
                        rule_json,
                        sort_order,
                    }),
                    lbl,
                )
            }
            "auto_triage_rule.delete" | "delete_auto_triage_rule" => {
                let rule_id = require_str(obj, &["ruleId", "id"])?;
                let lbl = custom_label.unwrap_or("删除自动审片规则");
                self.mutate_workflow(&WorkflowMutation::DeleteAutoTriageRule { rule_id }, lbl)
            }

            // --- Moodboards ---
            "moodboard.upsert" | "upsert_moodboard" => {
                let b_obj = obj.get("board").and_then(|v| v.as_object()).unwrap_or(obj);
                let id = require_str(b_obj, &["id", "boardId"])?;
                let name = b_obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("情绪板")
                    .to_string();
                let canvas_state_json = if let Some(s) = b_obj
                    .get("canvasStateJson")
                    .and_then(|v| v.as_str())
                {
                    Some(s.to_string())
                } else if let Some(v) = b_obj.get("canvasState") {
                    if v.is_null() {
                        None
                    } else {
                        Some(serde_json::to_string(v)?)
                    }
                } else {
                    None
                };
                let updated_at_ms = b_obj
                    .get("updatedAtMs")
                    .and_then(|v| v.as_i64())
                    .or_else(|| {
                        b_obj
                            .get("updatedAt")
                            .and_then(|v| v.as_f64())
                            .map(|sec| (sec * 1000.0).round() as i64)
                    })
                    .unwrap_or_else(now_ms);
                let raw_nodes = b_obj
                    .get("items")
                    .or_else(|| b_obj.get("nodes"))
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let mut nodes = Vec::with_capacity(raw_nodes.len());
                for (idx, nv) in raw_nodes.into_iter().enumerate() {
                    let Some(no) = nv.as_object() else { continue };
                    let nid = no
                        .get("id")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .unwrap_or_else(|| format!("n_{idx}"));
                    let aid = no
                        .get("itemId")
                        .or_else(|| no.get("assetId"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    nodes.push(MoodboardNodeRow {
                        id: nid,
                        board_id: id.clone(),
                        asset_id: aid,
                        x: no.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        y: no.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        w: no.get("w").and_then(|v| v.as_f64()).unwrap_or(200.0),
                        h: no.get("h").and_then(|v| v.as_f64()).unwrap_or(200.0),
                        z_index: no
                            .get("zIndex")
                            .and_then(|v| v.as_i64())
                            .unwrap_or(idx as i64),
                        note: no
                            .get("note")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        rotation: no.get("rotation").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        locked: no.get("locked").and_then(|v| v.as_bool()).unwrap_or(false),
                        kind: no
                            .get("kind")
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .unwrap_or("asset")
                            .to_string(),
                        meta_json: no
                            .get("metaJson")
                            .and_then(|v| v.as_str())
                            .map(str::to_string)
                            .or_else(|| {
                                no.get("meta")
                                    .filter(|v| !v.is_null())
                                    .and_then(|v| serde_json::to_string(v).ok())
                            }),
                    });
                }
                let lbl = custom_label.unwrap_or("更新情绪板");
                self.mutate_workflow(
                    &WorkflowMutation::UpsertMoodboard(MoodboardRow {
                        id,
                        name,
                        canvas_state_json,
                        updated_at_ms,
                        nodes,
                    }),
                    lbl,
                )
            }
            "moodboard.delete" | "delete_moodboard" => {
                let board_id = require_str(obj, &["boardId", "id"])?;
                let lbl = custom_label.unwrap_or("删除情绪板");
                self.mutate_workflow(&WorkflowMutation::DeleteMoodboard { board_id }, lbl)
            }

            // --- People (non-undo background/cluster sync) ---
            "people.upsert" | "person.upsert" => {
                let id = require_str(obj, &["id", "personId"])?;
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let seq_num = obj.get("seq").and_then(|v| v.as_i64()).unwrap_or(0);
                let favorite = obj.get("favorite").and_then(|v| v.as_bool()).unwrap_or(false);
                let hidden = obj.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false);
                self.conn.execute(
                    "INSERT INTO people (id, name, seq, favorite, hidden)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        seq = excluded.seq,
                        favorite = excluded.favorite,
                        hidden = excluded.hidden",
                    params![
                        id,
                        name,
                        seq_num,
                        if favorite { 1i64 } else { 0i64 },
                        if hidden { 1i64 } else { 0i64 },
                    ],
                )?;
                Ok(MutationReport {
                    seq: 0,
                    op: "people.upsert".into(),
                    label: custom_label.unwrap_or("更新人物").into(),
                    touched_asset_ids: Vec::new(),
                    touched_folder_ids: Vec::new(),
                    history: self.history_state()?,
                })
            }
            "people.delete" | "person.delete" => {
                let pid = require_str(obj, &["personId", "id"])?;
                let touched: Vec<String> = {
                    let mut stmt = self
                        .conn
                        .prepare_cached("SELECT asset_id FROM asset_people WHERE person_id = ?1")?;
                    let rows = stmt.query_map(params![pid], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                self.conn
                    .execute("DELETE FROM people WHERE id = ?1", params![pid])?;
                Ok(MutationReport {
                    seq: 0,
                    op: "people.delete".into(),
                    label: custom_label.unwrap_or("删除人物").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history: self.history_state()?,
                })
            }
            "people.set_assets" => {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched: HashSet<String> = HashSet::new();
                if let Some(pid) = obj
                    .get("personId")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    let asset_ids = extract_id_list(obj, &["assetIds", "itemIds"]);
                    let mut prev_aids: HashSet<String> = HashSet::new();
                    {
                        let mut stmt = tx.prepare_cached(
                            "SELECT asset_id FROM asset_people WHERE person_id = ?1",
                        )?;
                        let mut rows = stmt.query(params![pid])?;
                        while let Some(r) = rows.next()? {
                            let a: String = r.get(0)?;
                            prev_aids.insert(a.clone());
                            touched.insert(a);
                        }
                    }
                    let next_aids: HashSet<&str> = asset_ids.iter().map(String::as_str).collect();
                    let now_ts = now_ms();
                    for old_a in &prev_aids {
                        if !next_aids.contains(old_a.as_str()) {
                            sync::record_tombstone_in_tx(&tx, "edge:asset_person", old_a, pid, now_ts)?;
                        }
                    }
                    tx.execute("DELETE FROM asset_people WHERE person_id = ?1", params![pid])?;
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                         SELECT id, ?2 FROM assets WHERE id = ?1",
                    )?;
                    for aid in asset_ids {
                        ins.execute(params![aid, pid])?;
                        sync::clear_tombstone_in_tx(&tx, "edge:asset_person", &aid, pid)?;
                        touched.insert(aid);
                    }
                } else if let Some(aid) = obj
                    .get("assetId")
                    .or_else(|| obj.get("itemId"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    let pids = extract_id_list(obj, &["personIds"]);
                    let mut prev_pids: Vec<String> = Vec::new();
                    {
                        let mut stmt = tx.prepare_cached(
                            "SELECT person_id FROM asset_people WHERE asset_id = ?1",
                        )?;
                        let mut rows = stmt.query(params![aid])?;
                        while let Some(r) = rows.next()? {
                            prev_pids.push(r.get(0)?);
                        }
                    }
                    let next_pids: HashSet<&str> = pids.iter().map(String::as_str).collect();
                    let now_ts = now_ms();
                    for old_p in &prev_pids {
                        if !next_pids.contains(old_p.as_str()) {
                            sync::record_tombstone_in_tx(&tx, "edge:asset_person", aid, old_p, now_ts)?;
                        }
                    }
                    tx.execute("DELETE FROM asset_people WHERE asset_id = ?1", params![aid])?;
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                         SELECT ?1, id FROM people WHERE id = ?2",
                    )?;
                    for pid in pids {
                        ins.execute(params![aid, pid])?;
                        sync::clear_tombstone_in_tx(&tx, "edge:asset_person", aid, &pid)?;
                    }
                    touched.insert(aid.to_string());
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                let mut tlist: Vec<String> = touched.into_iter().collect();
                tlist.sort();
                Ok(MutationReport {
                    seq: 0,
                    op: "people.set_assets".into(),
                    label: custom_label.unwrap_or("更新人物关联").into(),
                    touched_asset_ids: tlist,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "people.replace_all" => {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched: HashSet<String> = HashSet::new();
                {
                    let mut stmt = tx.prepare_cached("SELECT DISTINCT asset_id FROM asset_people")?;
                    let mut rows = stmt.query([])?;
                    while let Some(r) = rows.next()? {
                        touched.insert(r.get::<_, String>(0)?);
                    }
                }
                tx.execute("DELETE FROM asset_people", [])?;
                tx.execute("DELETE FROM people", [])?;
                if let Some(arr) = obj.get("people").and_then(|v| v.as_array()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO people (id, name, seq, favorite, hidden) VALUES (?1, ?2, ?3, ?4, ?5)",
                    )?;
                    for (idx, pv) in arr.iter().enumerate() {
                        let Some(po) = pv.as_object() else { continue };
                        let Some(id) = po.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = po.get("name").and_then(|v| v.as_str()).unwrap_or("");
                        let seq_n = po.get("seq").and_then(|v| v.as_i64()).unwrap_or(idx as i64);
                        let fav = po.get("favorite").and_then(|v| v.as_bool()).unwrap_or(false);
                        let hid = po.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false);
                        ins.execute(params![
                            id,
                            name,
                            seq_n,
                            if fav { 1i64 } else { 0i64 },
                            if hid { 1i64 } else { 0i64 },
                        ])?;
                    }
                }
                if let Some(ap) = obj.get("assetPeople").and_then(|v| v.as_object()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                         SELECT a.id, p.id FROM assets a, people p WHERE a.id = ?1 AND p.id = ?2",
                    )?;
                    for (aid, v) in ap {
                        if let Some(arr) = v.as_array() {
                            for pv in arr {
                                if let Some(pid) = pv.as_str() {
                                    ins.execute(params![aid, pid])?;
                                    touched.insert(aid.clone());
                                }
                            }
                        }
                    }
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                let mut tlist: Vec<String> = touched.into_iter().collect();
                tlist.sort();
                Ok(MutationReport {
                    seq: 0,
                    op: "people.replace_all".into(),
                    label: custom_label.unwrap_or("同步人物聚类").into(),
                    touched_asset_ids: tlist,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }

            // --- OCR (background cache persistence; does not pollute user Undo stack) ---
            "ocr.merge" | "ocr.upsert" => {
                let now = now_ms();
                let lang = obj.get("lang").and_then(|v| v.as_str()).map(str::to_string);
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched = Vec::new();
                if let Some(entries) = obj.get("entries").and_then(|v| v.as_object()) {
                    for (aid, tv) in entries {
                        let txt = tv.as_str().unwrap_or("").trim().to_string();
                        if !asset_exists(&tx, aid)? {
                            continue;
                        }
                        if txt.is_empty() {
                            tx.prepare_cached("DELETE FROM asset_ocr WHERE asset_id = ?1")?
                                .execute(params![aid])?;
                        } else {
                            write_asset_ocr(
                                &tx,
                                &AssetOcrRow {
                                    asset_id: aid.clone(),
                                    text: txt,
                                    empty_stamp: None,
                                    lang: lang.clone(),
                                    updated_at_ms: now,
                                },
                            )?;
                        }
                        touched.push(aid.clone());
                    }
                } else if let Some(aid) = obj
                    .get("assetId")
                    .or_else(|| obj.get("itemId"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    let txt = obj.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    let empty_stamp = obj
                        .get("emptyStamp")
                        .and_then(|v| v.as_str())
                        .map(str::to_string);
                    if asset_exists(&tx, aid)? {
                        write_asset_ocr(
                            &tx,
                            &AssetOcrRow {
                                asset_id: aid.to_string(),
                                text: txt,
                                empty_stamp,
                                lang,
                                updated_at_ms: now,
                            },
                        )?;
                        touched.push(aid.to_string());
                    }
                }
                if self.fts_enabled && !touched.is_empty() {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, true, &touched)?;
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                Ok(MutationReport {
                    seq: 0,
                    op: "ocr.merge".into(),
                    label: custom_label.unwrap_or("保存 OCR 文本").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "ocr.merge_empty" => {
                let now = now_ms();
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched = Vec::new();
                if let Some(entries) = obj.get("entries").and_then(|v| v.as_object()) {
                    for (aid, sv) in entries {
                        let stamp = sv.as_str().unwrap_or("").trim();
                        if stamp.is_empty() || !asset_exists(&tx, aid)? {
                            continue;
                        }
                        // Only record negative cache if no non-empty OCR text already exists
                        let has_text: bool = tx
                            .prepare_cached(
                                "SELECT 1 FROM asset_ocr WHERE asset_id = ?1 AND text != ''",
                            )?
                            .query_row(params![aid], |_| Ok(true))
                            .optional()?
                            .unwrap_or(false);
                        if !has_text {
                            write_asset_ocr(
                                &tx,
                                &AssetOcrRow {
                                    asset_id: aid.clone(),
                                    text: String::new(),
                                    empty_stamp: Some(stamp.to_string()),
                                    lang: None,
                                    updated_at_ms: now,
                                },
                            )?;
                            touched.push(aid.clone());
                        }
                    }
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                Ok(MutationReport {
                    seq: 0,
                    op: "ocr.merge_empty".into(),
                    label: custom_label.unwrap_or("保存 OCR 空扫描缓存").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "ocr.clear" => {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let touched: Vec<String> = {
                    let mut stmt = tx.prepare_cached("SELECT asset_id FROM asset_ocr")?;
                    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                tx.execute("DELETE FROM asset_ocr", [])?;
                if self.fts_enabled && !touched.is_empty() {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, true, &touched)?;
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                Ok(MutationReport {
                    seq: 0,
                    op: "ocr.clear".into(),
                    label: custom_label.unwrap_or("清空 OCR 缓存").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }

            // --- Bulk V7 doc import ---
            "doc.import_v7" => {
                let now = now_ms();
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched_assets: HashSet<String> = HashSet::new();
                let mut touched_folders: HashSet<String> = HashSet::new();
                let mut tag_cache: HashMap<String, i64> = HashMap::new();

                if let Some(tflags) = obj.get("triageFlags").and_then(|v| v.as_object()) {
                    let mut upd = tx.prepare_cached("UPDATE assets SET triage = ?1 WHERE id = ?2")?;
                    for (aid, tv) in tflags {
                        let tr = tv.as_i64().unwrap_or(0).clamp(0, 2);
                        if upd.execute(params![tr, aid])? > 0 {
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if let Some(stacks) = obj.get("stacks").and_then(|v| v.as_array()) {
                    for sv in stacks {
                        let Some(so) = sv.as_object() else { continue };
                        let Some(sid) = so.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let members = extract_id_list(so, &["memberIds"]);
                        let alive_members: Vec<String> = members
                            .into_iter()
                            .filter(|mid| {
                                tx.query_row("SELECT 1 FROM assets WHERE id = ?1", params![mid], |_| Ok(true))
                                    .optional()
                                    .ok()
                                    .flatten()
                                    .unwrap_or(false)
                            })
                            .collect();
                        if alive_members.len() < 2 {
                            continue;
                        }
                        let lead = so
                            .get("leadItemId")
                            .or_else(|| so.get("leadAssetId"))
                            .and_then(|v| v.as_str())
                            .filter(|l| alive_members.iter().any(|m| m == l))
                            .map(str::to_string)
                            .unwrap_or_else(|| alive_members[0].clone());
                        let name = so.get("name").and_then(|v| v.as_str()).unwrap_or("叠放").to_string();
                        for m in &alive_members {
                            touched_assets.insert(m.clone());
                        }
                        write_stack_row(
                            &tx,
                            &StackRow {
                                id: sid.to_string(),
                                name,
                                lead_asset_id: lead,
                                created_at_ms: now,
                                member_ids: alive_members,
                            },
                        )?;
                    }
                }
                if let Some(syns) = obj.get("tagSynonyms").and_then(|v| v.as_object()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO tag_synonyms (alias_lower, canonical) VALUES (?1, ?2)
                         ON CONFLICT(alias_lower) DO UPDATE SET canonical = excluded.canonical",
                    )?;
                    for (a, c) in syns {
                        let al = a.trim().to_lowercase();
                        let cn = c.as_str().unwrap_or("").trim();
                        if !al.is_empty() && !cn.is_empty() {
                            ins.execute(params![al, cn])?;
                        }
                    }
                }
                if let Some(parents) = obj.get("tagParents").and_then(|v| v.as_object()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
                    )?;
                    for (c, pv) in parents {
                        let cl = c.trim().to_lowercase();
                        if cl.is_empty() {
                            continue;
                        }
                        if let Some(arr) = pv.as_array() {
                            for p in arr {
                                if let Some(ps) = p.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                    ins.execute(params![cl, ps])?;
                                }
                            }
                        }
                    }
                }
                if let Some(sh) = obj.get("shadowTags").and_then(|v| v.as_object()) {
                    for (aid, tv) in sh {
                        let exists: bool = tx
                            .query_row("SELECT 1 FROM assets WHERE id = ?1", params![aid], |_| Ok(true))
                            .optional()?
                            .unwrap_or(false);
                        if !exists {
                            continue;
                        }
                        if let Some(arr) = tv.as_array() {
                            let tags: Vec<String> = arr
                                .iter()
                                .filter_map(|x| x.as_str().map(str::to_string))
                                .collect();
                            replace_asset_tags_cached(&tx, aid, &tags, true, now, &mut tag_cache)?;
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if let Some(grps) = obj.get("exclusiveFolderGroups").and_then(|v| v.as_array()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO exclusive_folder_groups (id, name, folder_ids_json)
                         VALUES (?1, ?2, ?3)
                         ON CONFLICT(id) DO UPDATE SET name = excluded.name, folder_ids_json = excluded.folder_ids_json",
                    )?;
                    for gv in grps {
                        let Some(go) = gv.as_object() else { continue };
                        let Some(gid) = go.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = go.get("name").and_then(|v| v.as_str()).unwrap_or("");
                        let fids = extract_id_list(go, &["folderIds"]);
                        ins.execute(params![gid, name, serde_json::to_string(&fids)?])?;
                    }
                }
                if let Some(bps) = obj.get("folderBlueprints").and_then(|v| v.as_object()) {
                    let mut upd = tx.prepare_cached(
                        "UPDATE folders SET blueprint_json = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    )?;
                    for (fid, bpv) in bps {
                        if upd.execute(params![serde_json::to_string(bpv)?, now, fid])? > 0 {
                            touched_folders.insert(fid.clone());
                        }
                    }
                }
                if let Some(rules) = obj.get("autoTriageRules").and_then(|v| v.as_array()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO auto_triage_rules (id, name, enabled, rule_json, sort_order)
                         VALUES (?1, ?2, ?3, ?4, ?5)
                         ON CONFLICT(id) DO UPDATE SET
                            name = excluded.name, enabled = excluded.enabled,
                            rule_json = excluded.rule_json, sort_order = excluded.sort_order",
                    )?;
                    for (idx, rv) in rules.iter().enumerate() {
                        let Some(ro) = rv.as_object() else { continue };
                        let Some(rid) = ro.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = ro.get("name").and_then(|v| v.as_str()).unwrap_or("");
                        let enabled = ro.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
                        let sort_ord = ro.get("sortOrder").and_then(|v| v.as_i64()).unwrap_or(idx as i64);
                        ins.execute(params![
                            rid,
                            name,
                            if enabled { 1i64 } else { 0i64 },
                            serde_json::to_string(rv)?,
                            sort_ord,
                        ])?;
                    }
                }
                if let Some(mbs) = obj.get("moodboards").and_then(|v| v.as_array()) {
                    for mv in mbs {
                        let Some(mo) = mv.as_object() else { continue };
                        let Some(bid) = mo.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = mo.get("name").and_then(|v| v.as_str()).unwrap_or("情绪板").to_string();
                        let updated_ms = mo
                            .get("updatedAtMs")
                            .and_then(|v| v.as_i64())
                            .or_else(|| mo.get("updatedAt").and_then(|v| v.as_f64()).map(|s| (s * 1000.0).round() as i64))
                            .unwrap_or(now);
                        let mut nodes = Vec::new();
                        if let Some(arr) = mo.get("items").or_else(|| mo.get("nodes")).and_then(|v| v.as_array()) {
                            for (idx, nv) in arr.iter().enumerate() {
                                let Some(no) = nv.as_object() else { continue };
                                let nid = no.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(str::to_string).unwrap_or_else(|| format!("n_{idx}"));
                                let aid = no.get("itemId").or_else(|| no.get("assetId")).and_then(|v| v.as_str()).unwrap_or("").to_string();
                                nodes.push(MoodboardNodeRow {
                                    id: nid,
                                    board_id: bid.to_string(),
                                    asset_id: aid,
                                    x: no.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                                    y: no.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                                    w: no.get("w").and_then(|v| v.as_f64()).unwrap_or(200.0),
                                    h: no.get("h").and_then(|v| v.as_f64()).unwrap_or(200.0),
                                    z_index: no.get("zIndex").and_then(|v| v.as_i64()).unwrap_or(idx as i64),
                                    note: no.get("note").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                                    rotation: no.get("rotation").and_then(|v| v.as_f64()).unwrap_or(0.0),
                                    locked: no.get("locked").and_then(|v| v.as_bool()).unwrap_or(false),
                                    kind: no.get("kind").and_then(|v| v.as_str()).unwrap_or("asset").to_string(),
                                    meta_json: no.get("meta").filter(|v| !v.is_null()).and_then(|v| serde_json::to_string(v).ok()),
                                });
                            }
                        }
                        write_moodboard_row(
                            &tx,
                            &MoodboardRow {
                                id: bid.to_string(),
                                name,
                                canvas_state_json: None,
                                updated_at_ms: updated_ms,
                                nodes,
                            },
                        )?;
                    }
                }
                let mut t_assets: Vec<String> = touched_assets.into_iter().collect();
                t_assets.sort();
                if self.fts_enabled && !t_assets.is_empty() {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, true, &t_assets)?;
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                let mut t_folders: Vec<String> = touched_folders.into_iter().collect();
                t_folders.sort();
                Ok(MutationReport {
                    seq: 0,
                    op: "doc.import_v7".into(),
                    label: custom_label.unwrap_or("导入工作流数据").into(),
                    touched_asset_ids: t_assets,
                    touched_folder_ids: t_folders,
                    history,
                })
            }

            // --- M4 Library sync-safe / XMP / FTS5 settings ---
            "library.set_sync_safe_mode" | "set_sync_safe_mode" => {
                let enabled = obj
                    .get("enabled")
                    .or_else(|| obj.get("syncSafeMode"))
                    .or_else(|| obj.get("sync_safe_mode"))
                    .and_then(|v| v.as_bool())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument(
                            "library.set_sync_safe_mode requires boolean `enabled`".into(),
                        )
                    })?;
                self.set_sync_safe_mode(enabled)?;
                self.no_undo_report(
                    "library.set_sync_safe_mode",
                    custom_label.unwrap_or(if enabled { "开启云同步安全模式" } else { "关闭云同步安全模式" }),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "library.set_xmp_mode" | "set_xmp_mode" => {
                let raw = require_str(obj, &["mode", "xmpMode", "xmp_mode"])?;
                let mode = crate::XmpMode::parse(&raw).ok_or_else(|| {
                    StoreError::InvalidArgument(format!("invalid xmp_mode: {raw}"))
                })?;
                self.set_xmp_mode(mode)?;
                self.no_undo_report(
                    "library.set_xmp_mode",
                    custom_label.unwrap_or("切换 XMP Sidecar 模式"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "library.ensure_fts_index" | "ensure_fts_index" => {
                let _ = self.ensure_fts_index()?;
                self.no_undo_report(
                    "library.ensure_fts_index",
                    custom_label.unwrap_or("构建全文检索索引"),
                    Vec::new(),
                    Vec::new(),
                )
            }

            // --- Schema v2 Workflow Extensions (shelf, video bookmarks, dup ignore, rotation, focal, quality, VLM, keyframes, waveforms, KV) ---
            "shelf.set" | "shelf.save" => {
                let key = obj.get("key").and_then(|v| v.as_str()).unwrap_or("default");
                let val = obj
                    .get("items")
                    .or_else(|| obj.get("value"))
                    .cloned()
                    .unwrap_or_else(|| json!([]));
                kv_set_json(&self.conn, "shelf", key, &serde_json::to_string(&val)?, now_ms())?;
                self.no_undo_report("shelf.set", custom_label.unwrap_or("保存暂存架"), Vec::new(), Vec::new())
            }
            "video_bookmarks.set" | "video_bookmarks.upsert" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let bookmarks = obj
                    .get("bookmarks")
                    .or_else(|| obj.get("value"))
                    .cloned()
                    .unwrap_or_else(|| json!([]));
                kv_set_json(
                    &self.conn,
                    "video_bookmarks",
                    &aid,
                    &serde_json::to_string(&bookmarks)?,
                    now_ms(),
                )?;
                self.no_undo_report(
                    "video_bookmarks.set",
                    custom_label.unwrap_or("保存视频书签"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "watch_stats.record" | "watch_stats.update" => {
                let now = now_ms();
                let aid = require_str(obj, &["itemId", "assetId", "id"])?;
                let delta_sec = obj
                    .get("deltaSeconds")
                    .or_else(|| obj.get("delta_seconds"))
                    .and_then(|v| v.as_f64())
                    .unwrap_or(0.0);
                let viewed_at_ms = obj
                    .get("viewedAtMs")
                    .or_else(|| obj.get("viewed_at_ms"))
                    .and_then(|v| v.as_i64())
                    .filter(|&v| v > 0);
                let increment_play = obj
                    .get("incrementPlay")
                    .or_else(|| obj.get("increment_play"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);

                let mut stat = self.load_watch_stat_for_asset(&aid)?.unwrap_or_default();
                if increment_play {
                    stat.pc = stat.pc.saturating_add(1);
                }
                if delta_sec.is_finite() && delta_sec > 0.0 {
                    let add_ws = delta_sec.clamp(0.0, 86_400.0 * 365.0).round() as u32;
                    stat.ws = stat.ws.saturating_add(add_ws);
                }
                if let Some(ts) = viewed_at_ms {
                    stat.lv = stat.lv.max(ts);
                } else if (increment_play || (delta_sec.is_finite() && delta_sec > 0.0)) && stat.lv == 0 {
                    stat.lv = now;
                }

                if stat.pc > 0 || stat.ws > 0 || stat.lv > 0 {
                    kv_set_json(&self.conn, "watch_stats", &aid, &serde_json::to_string(&stat)?, now)?;
                    self.note_local_write_committed(now);
                }
                self.no_undo_report(
                    "watch_stats.record",
                    custom_label.unwrap_or("记录观看足迹"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "watch_stats.reset" | "watch_stats.delete" => {
                let now = now_ms();
                let aid = require_str(obj, &["itemId", "assetId", "id"])?;
                kv_delete_key(&self.conn, "watch_stats", &aid)?;
                self.note_local_write_committed(now);
                self.no_undo_report(
                    "watch_stats.reset",
                    custom_label.unwrap_or("重置观看足迹"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "vault_folders.set" => {
                let now = now_ms();
                let raw_arr = obj
                    .get("folderIds")
                    .or_else(|| obj.get("folder_ids"))
                    .or_else(|| obj.get("ids"))
                    .or_else(|| obj.get("value"))
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument("vault_folders.set requires folderIds array".into())
                    })?;
                let mut fids: Vec<String> = raw_arr
                    .iter()
                    .filter_map(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect();
                fids.sort();
                fids.dedup();
                kv_set_json(&self.conn, "vault_folders", "default", &serde_json::to_string(&fids)?, now)?;
                self.note_local_write_committed(now);
                self.no_undo_report(
                    "vault_folders.set",
                    custom_label.unwrap_or("更新隐私保险箱文件夹"),
                    Vec::new(),
                    fids,
                )
            }
            "dup_ignore.add" | "dup.ignore_pair" => {
                let now = now_ms();
                let a = require_str(obj, &["assetA", "a", "itemA"])?;
                let b = require_str(obj, &["assetB", "b", "itemB"])?;
                let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
                self.conn.prepare_cached(
                    "INSERT OR REPLACE INTO dup_ignore_pairs (asset_a, asset_b, created_at_ms) VALUES (?1, ?2, ?3)",
                )?.execute(params![lo, hi, now])?;
                self.no_undo_report(
                    "dup_ignore.add",
                    custom_label.unwrap_or("标记为非重复"),
                    vec![lo, hi],
                    Vec::new(),
                )
            }
            "dup_ignore.remove" | "dup.unignore_pair" => {
                let a = require_str(obj, &["assetA", "a", "itemA"])?;
                let b = require_str(obj, &["assetB", "b", "itemB"])?;
                let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
                self.conn
                    .prepare_cached("DELETE FROM dup_ignore_pairs WHERE asset_a = ?1 AND asset_b = ?2")?
                    .execute(params![lo, hi])?;
                self.no_undo_report(
                    "dup_ignore.remove",
                    custom_label.unwrap_or("取消非重复标记"),
                    vec![lo, hi],
                    Vec::new(),
                )
            }
            "asset.set_rotation" | "rotation.set" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let raw_deg = obj
                    .get("rotationDeg")
                    .or_else(|| obj.get("rotation"))
                    .or_else(|| obj.get("degrees"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0);
                let norm_deg = ((raw_deg % 360) + 360) % 360;
                let snapped = ((norm_deg + 45) / 90 * 90) % 360;
                self.conn
                    .prepare_cached("UPDATE assets SET rotation_deg = ?1, mtime_ms = ?2 WHERE id = ?3")?
                    .execute(params![snapped, now, aid])?;
                self.no_undo_report(
                    "asset.set_rotation",
                    custom_label.unwrap_or("保存旋转角度"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset.set_focal" | "focal.set" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let fx = obj.get("focalX").or_else(|| obj.get("x")).and_then(|v| v.as_f64()).map(|v| v.clamp(0.0, 1.0));
                let fy = obj.get("focalY").or_else(|| obj.get("y")).and_then(|v| v.as_f64()).map(|v| v.clamp(0.0, 1.0));
                self.conn
                    .prepare_cached("UPDATE assets SET focal_x = ?1, focal_y = ?2 WHERE id = ?3")?
                    .execute(params![fx, fy, aid])?;
                self.no_undo_report(
                    "asset.set_focal",
                    custom_label.unwrap_or("更新视觉焦点"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset_quality.upsert" | "quality.upsert" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "asset_id", "itemId", "id"])?;
                let aesthetic = obj
                    .get("aestheticScore")
                    .or_else(|| obj.get("aesthetic_score"))
                    .and_then(|v| v.as_f64());
                let is_util = obj
                    .get("isUtility")
                    .or_else(|| obj.get("is_utility"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let blur = obj
                    .get("blurScore")
                    .or_else(|| obj.get("blur_score"))
                    .and_then(|v| v.as_f64());
                let eyes_closed = obj
                    .get("eyesClosed")
                    .or_else(|| obj.get("eyes_closed"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let sharp = obj
                    .get("sharpScore")
                    .or_else(|| obj.get("sharp_score"))
                    .and_then(|v| v.as_f64());
                self.conn.prepare_cached(
                    "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                     ON CONFLICT(asset_id) DO UPDATE SET
                        aesthetic_score = excluded.aesthetic_score,
                        is_utility = excluded.is_utility,
                        blur_score = excluded.blur_score,
                        eyes_closed = excluded.eyes_closed,
                        sharp_score = excluded.sharp_score,
                        updated_at_ms = excluded.updated_at_ms",
                )?.execute(params![aid, aesthetic, if is_util { 1i64 } else { 0 }, blur, if eyes_closed { 1i64 } else { 0 }, sharp, now])?;
                self.note_local_write_committed(now);
                self.no_undo_report(
                    "asset_quality.upsert",
                    custom_label.unwrap_or("写入美学质量评分"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset_quality.batch_upsert" | "quality.batch_upsert" => {
                let items = obj
                    .get("items")
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument(
                            "asset_quality.batch_upsert requires `items` array".into(),
                        )
                    })?;
                let (upserted, report) =
                    self.batch_upsert_asset_quality_from_json(items, custom_label)?;
                extra_result = Some(json!({ "upserted": upserted }));
                Ok(report)
            }
            "asset_ai_enrichment.upsert" | "ai_enrichment.upsert" => {
                let single = Value::Object(obj.clone());
                let (_, mut report) =
                    self.batch_upsert_asset_ai_enrichment_from_json(&[single], custom_label)?;
                report.op = "asset_ai_enrichment.upsert".into();
                Ok(report)
            }
            "asset_ai_enrichment.batch_upsert" | "ai_enrichment.batch_upsert" => {
                let items = obj
                    .get("items")
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument(
                            "asset_ai_enrichment.batch_upsert requires `items` array".into(),
                        )
                    })?;
                let (upserted, report) =
                    self.batch_upsert_asset_ai_enrichment_from_json(items, custom_label)?;
                extra_result = Some(json!({ "upserted": upserted }));
                Ok(report)
            }
            "video_keyframes.replace" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let frames = obj
                    .get("keyframes")
                    .or_else(|| obj.get("frames"))
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
                tx.prepare_cached("DELETE FROM video_keyframes WHERE asset_id = ?1")?
                    .execute(params![aid])?;
                if !frames.is_empty() {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
                         VALUES (?1, ?2, ?3, ?4, ?5)",
                    )?;
                    for (i, fv) in frames.iter().enumerate() {
                        let Some(fo) = fv.as_object() else { continue };
                        let fidx = fo.get("frameIdx").and_then(|v| v.as_i64()).unwrap_or(i as i64);
                        let ts = fo.get("tsSec").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let thumb = fo.get("thumbRelPath").and_then(|v| v.as_str());
                        let extra = fo.get("extra").and_then(|v| serde_json::to_string(v).ok());
                        ins.execute(params![aid, fidx, ts, thumb, extra])?;
                    }
                }
                tx.commit()?;
                self.no_undo_report(
                    "video_keyframes.replace",
                    custom_label.unwrap_or("保存视频关键帧"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "audio_waveform.upsert" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let peaks: Vec<u8> = obj
                    .get("peaks")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_u64().map(|n| n.min(255) as u8)).collect())
                    .unwrap_or_default();
                let sr = obj.get("sampleRate").and_then(|v| v.as_i64());
                let br = obj.get("bitrateKbps").and_then(|v| v.as_i64());
                let bpm = obj.get("bpm").and_then(|v| v.as_f64());
                self.conn.prepare_cached(
                    "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(asset_id) DO UPDATE SET
                        peaks = excluded.peaks,
                        sample_rate = excluded.sample_rate,
                        bitrate_kbps = excluded.bitrate_kbps,
                        bpm = excluded.bpm,
                        updated_at_ms = excluded.updated_at_ms",
                )?.execute(params![aid, peaks, sr, br, bpm, now])?;
                self.no_undo_report(
                    "audio_waveform.upsert",
                    custom_label.unwrap_or("保存音频波形"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "workflow_kv.set" | "kv.set" => {
                let section = require_str(obj, &["section"])?;
                let key = require_str(obj, &["key"])?;
                let val_json = serde_json::to_string(obj.get("value").unwrap_or(&Value::Null))?;
                kv_set_json(&self.conn, &section, &key, &val_json, now_ms())?;
                self.no_undo_report(
                    "workflow_kv.set",
                    custom_label.unwrap_or("保存工作流键值"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "workflow_kv.delete" | "kv.delete" => {
                let section = require_str(obj, &["section"])?;
                let key = require_str(obj, &["key"])?;
                kv_delete_key(&self.conn, &section, &key)?;
                self.no_undo_report(
                    "workflow_kv.delete",
                    custom_label.unwrap_or("删除工作流键值"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "in_place_root.add" => {
                let path = require_str(obj, &["path", "rootDir", "absPath"])?;
                let label = obj.get("name").or_else(|| obj.get("label")).and_then(|v| v.as_str());
                let xmp = obj.get("xmpMode").or_else(|| obj.get("xmp_mode")).and_then(|v| v.as_str());
                let globs: Option<Vec<String>> = obj
                    .get("ignoreGlobs")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect());
                let _ = self.add_in_place_root(Path::new(&path), label, globs.as_deref(), xmp)?;
                self.no_undo_report(
                    "in_place_root.add",
                    custom_label.unwrap_or("添加原位根目录"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "in_place_root.remove" => {
                let rid = require_str(obj, &["rootId", "id"])?;
                let _ = self.remove_in_place_root(&rid)?;
                self.no_undo_report(
                    "in_place_root.remove",
                    custom_label.unwrap_or("移除原位根目录"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "domain_meta.upsert" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let now = now_ms();
                let mut row = self.load_asset_domain_meta(&aid)?.unwrap_or_else(|| AssetDomainMetaRow {
                    asset_id: aid.clone(),
                    updated_at_ms: now,
                    ..Default::default()
                });
                if let Some(v) = obj.get("fontFamily").and_then(|v| v.as_str()) { row.font_family = Some(v.to_string()); }
                if let Some(v) = obj.get("fontSubfamily").and_then(|v| v.as_str()) { row.font_subfamily = Some(v.to_string()); }
                if let Some(v) = obj.get("fontStyleCls").and_then(|v| v.as_str()) { row.font_style_cls = Some(v.to_string()); }
                if let Some(v) = obj.get("fontLicense").and_then(|v| v.as_str()) { row.font_license = Some(v.to_string()); }
                if let Some(v) = obj.get("fontCjkMask").and_then(|v| v.as_i64()) { row.font_cjk_mask = v; }
                if let Some(v) = obj.get("fontAxesJson").and_then(|v| v.as_str()) { row.font_axes_json = Some(v.to_string()); }
                if let Some(v) = obj.get("audioBpm").and_then(|v| v.as_f64()) { row.audio_bpm = Some(v); }
                if let Some(v) = obj.get("audioKey").and_then(|v| v.as_str()) { row.audio_key = Some(v.to_string()); }
                if let Some(v) = obj.get("audioLufs").and_then(|v| v.as_f64()) { row.audio_lufs = Some(v); }
                if let Some(v) = obj.get("audioUcsCat").and_then(|v| v.as_str()) { row.audio_ucs_cat = Some(v.to_string()); }
                if let Some(v) = obj.get("meshTriangles").and_then(|v| v.as_i64()) { row.mesh_triangles = Some(v); }
                if let Some(v) = obj.get("meshMaterials").and_then(|v| v.as_i64()) { row.mesh_materials = Some(v); }
                if let Some(v) = obj.get("pbrSlotsMask").and_then(|v| v.as_i64()) { row.pbr_slots_mask = v; }
                if let Some(v) = obj.get("aigcArch").and_then(|v| v.as_str()) { row.aigc_arch = Some(v.to_string()); }
                if let Some(v) = obj.get("pageCount").and_then(|v| v.as_i64()) { row.page_count = Some(v); }
                if let Some(v) = obj.get("codeLang").and_then(|v| v.as_str()) { row.code_lang = Some(v.to_string()); }
                if let Some(v) = obj.get("aggregationKey").and_then(|v| v.as_str()) { row.aggregation_key = Some(v.to_string()); }
                if let Some(v) = obj.get("embeddedPreviewJson").and_then(|v| v.as_str()) { row.embedded_preview_json = Some(v.to_string()); }
                if let Some(v) = obj.get("metaJson").and_then(|v| v.as_str()) { row.meta_json = Some(v.to_string()); }
                if let Some(patch_obj) = obj
                    .get("metaJsonPatch")
                    .or_else(|| obj.get("meta_json_patch"))
                    .and_then(|v| v.as_object())
                {
                    let mut base_map = row
                        .meta_json
                        .as_deref()
                        .and_then(|s| serde_json::from_str::<Value>(s).ok())
                        .and_then(|v| match v {
                            Value::Object(m) => Some(m),
                            _ => None,
                        })
                        .unwrap_or_default();
                    for (pk, pv) in patch_obj {
                        base_map.insert(pk.clone(), pv.clone());
                    }
                    row.meta_json = Some(Value::Object(base_map).to_string());
                }
                row.updated_at_ms = now;
                self.upsert_asset_domain_meta(&row, custom_label.unwrap_or("更新域元数据"))
            }
            "asset_text.replace" | "text_chunks.replace" => {
                let aid = require_str(obj, &["assetId", "asset_id", "itemId", "id"])?;
                let source_kind = require_str(obj, &["sourceKind", "source_kind"])?;
                validate_text_source_kind(&source_kind)?;
                let default_lang = obj
                    .get("lang")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let now = now_ms();
                let mut chunks = Vec::new();
                if let Some(arr) = obj.get("chunks").and_then(|v| v.as_array()) {
                    for (idx, item) in arr.iter().enumerate() {
                        let text = item
                            .get("text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let chunk_lang = item
                            .get("lang")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .or_else(|| default_lang.clone());
                        chunks.push(AssetTextChunkRow {
                            asset_id: aid.clone(),
                            source_kind: source_kind.clone(),
                            chunk_index: item
                                .get("chunkIndex")
                                .or_else(|| item.get("chunk_index"))
                                .and_then(|v| v.as_i64())
                                .unwrap_or(idx as i64),
                            ts_start_sec: item
                                .get("tsStartSec")
                                .or_else(|| item.get("ts_start_sec"))
                                .and_then(|v| v.as_f64()),
                            ts_end_sec: item
                                .get("tsEndSec")
                                .or_else(|| item.get("ts_end_sec"))
                                .and_then(|v| v.as_f64()),
                            lang: chunk_lang,
                            text,
                            updated_at_ms: now,
                        });
                    }
                }
                let written = chunks.len();
                self.replace_asset_text_chunks(&aid, &source_kind, &chunks)?;
                extra_result = Some(json!({ "written": written }));
                Ok(MutationReport {
                    seq: 0,
                    op: if op_norm == "asset_text.replace" {
                        "asset_text.replace".into()
                    } else {
                        "text_chunks.replace".into()
                    },
                    label: custom_label.unwrap_or("保存文本分块").into(),
                    touched_asset_ids: vec![aid],
                    touched_folder_ids: Vec::new(),
                    history: self.history_state()?,
                })
            }
            "aigc_links.reconcile" | "aigc.reconcile_links" => {
                let asset_ids_opt: Option<Vec<String>> = obj
                    .get("assetIds")
                    .or_else(|| obj.get("asset_ids"))
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|x| x.as_str().map(str::trim))
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .collect()
                    });
                let dry_run = obj
                    .get("dryRun")
                    .or_else(|| obj.get("dry_run"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let (rep, report) = self.reconcile_aigc_links(
                    asset_ids_opt.as_deref(),
                    dry_run,
                    custom_label,
                )?;
                extra_result = Some(json!({
                    "created": rep.created,
                    "skipped": rep.skipped,
                }));
                Ok(report)
            }
            "font.set_activated" | "font.activate" | "font.deactivate" => {
                let now = now_ms();
                let clear_all = obj
                    .get("clearAll")
                    .or_else(|| obj.get("clear_all"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let scope = obj
                    .get("scope")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("session")
                    .to_string();

                let mut updates: Vec<(String, bool)> = Vec::new();
                let mut seen: HashSet<String> = HashSet::new();

                if !clear_all {
                    if let Some(amap) = obj
                        .get("activatedMap")
                        .or_else(|| obj.get("map"))
                        .and_then(|v| v.as_object())
                    {
                        for (aid, v) in amap {
                            let clean = aid.trim();
                            if clean.is_empty() {
                                continue;
                            }
                            let act = v.as_bool().unwrap_or_else(|| {
                                v.as_str()
                                    .map(|s| {
                                        matches!(
                                            s.trim().to_ascii_lowercase().as_str(),
                                            "1" | "true" | "activate" | "activated" | "on"
                                        )
                                    })
                                    .unwrap_or(false)
                            });
                            if seen.insert(clean.to_string()) {
                                updates.push((clean.to_string(), act));
                            }
                        }
                    } else {
                        let activated = match op_norm.as_str() {
                            "font.activate" => true,
                            "font.deactivate" => false,
                            _ => obj
                                .get("activated")
                                .or_else(|| obj.get("active"))
                                .or_else(|| obj.get("enabled"))
                                .or_else(|| obj.get("state"))
                                .and_then(|v| {
                                    v.as_bool().or_else(|| {
                                        v.as_str().and_then(|s| {
                                            match s.trim().to_ascii_lowercase().as_str() {
                                                "1" | "true" | "activate" | "activated" | "on" => {
                                                    Some(true)
                                                }
                                                "0" | "false" | "deactivate" | "deactivated"
                                                | "off" => Some(false),
                                                _ => None,
                                            }
                                        })
                                    })
                                })
                                .ok_or_else(|| {
                                    StoreError::InvalidArgument(
                                        "font.set_activated requires boolean activated/active (or clearAll: true)".into(),
                                    )
                                })?,
                        };

                        let mut ids = extract_id_list(
                            obj,
                            &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"],
                        );
                        if ids.is_empty() {
                            if let Some(fam) = obj
                                .get("family")
                                .or_else(|| obj.get("fontFamily"))
                                .and_then(|v| v.as_str())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                            {
                                let mut stmt = self.conn.prepare_cached(
                                    "SELECT dm.asset_id FROM asset_domain_meta dm \
                                     JOIN assets a ON a.id = dm.asset_id \
                                     WHERE a.is_deleted = 0 AND lower(dm.font_family) = lower(?1)",
                                )?;
                                let mut rows = stmt.query(params![fam])?;
                                while let Some(r) = rows.next()? {
                                    let aid: String = r.get(0)?;
                                    if !aid.is_empty() {
                                        ids.push(aid);
                                    }
                                }
                            }
                        }
                        if ids.is_empty() {
                            return Err(StoreError::InvalidArgument(
                                "font.set_activated requires assetId/assetIds or fontFamily".into(),
                            ));
                        }
                        for aid in ids {
                            let clean = aid.trim();
                            if !clean.is_empty() && seen.insert(clean.to_string()) {
                                updates.push((clean.to_string(), activated));
                            }
                        }
                    }
                }

                let mut touched: Vec<String> = Vec::new();
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                if clear_all {
                    {
                        let mut stmt = tx.prepare(
                            "SELECT key FROM workflow_kv WHERE section = 'font_activated'",
                        )?;
                        let mut rows = stmt.query([])?;
                        while let Some(r) = rows.next()? {
                            if let Ok(k) = r.get::<_, String>(0) {
                                if !k.is_empty() {
                                    touched.push(k);
                                }
                            }
                        }
                    }
                    tx.execute(
                        "DELETE FROM workflow_kv WHERE section = 'font_activated'",
                        [],
                    )?;
                } else {
                    for (aid, act) in &updates {
                        if *act {
                            let val_json = json!({
                                "activated": true,
                                "scope": scope,
                                "updatedAtMs": now,
                            })
                            .to_string();
                            kv_set_json(&tx, "font_activated", aid, &val_json, now)?;
                        } else {
                            kv_delete_key(&tx, "font_activated", aid)?;
                        }
                        touched.push(aid.clone());
                    }
                }
                tx.commit()?;
                self.no_undo_report(
                    "font.set_activated",
                    custom_label.unwrap_or(if clear_all {
                        "清空字体激活状态"
                    } else {
                        "更新字体激活状态"
                    }),
                    touched,
                    Vec::new(),
                )
            }

            // --- Apple Photos (PhotoKit) zero-copy virtual source sync ---
            "apple_photos.configure" => self.apple_photos_configure(obj),
            "apple_photos.sync_albums" => self.apple_photos_sync_albums(obj),
            "apple_photos.sync_batch" => self.apple_photos_sync_batch(obj),
            "apple_photos.reconcile_removals" => self.apple_photos_reconcile_removals(obj),
            "apple_photos.set_cloud_status" => self.apple_photos_set_cloud_status(obj),
            "apple_photos.set_palettes" => self.apple_photos_set_palettes(obj),

            // --- Schema v4 graph, archival & revision GC ---
            "revision.gc_orphans" => {
                let removed = self.gc_orphan_revision_files()?;
                extra_result = Some(json!({ "removed": removed }));
                self.no_undo_report(
                    "revision.gc_orphans",
                    custom_label.unwrap_or("清理版本孤儿临时文件"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "moodboard_edge.upsert" => {
                let now = now_ms();
                let edge_id = obj
                    .get("id")
                    .or_else(|| obj.get("edgeId"))
                    .or_else(|| obj.get("edge_id"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| {
                        use rand::Rng;
                        let n: u64 = rand::thread_rng().gen();
                        format!("mbe_{n:016x}")
                    });
                let edge = MoodboardEdgeRow {
                    id: edge_id,
                    board_id: require_str(obj, &["boardId", "board_id"])?,
                    from_node_id: require_str(obj, &["fromNodeId", "from_node_id"])?,
                    to_node_id: require_str(obj, &["toNodeId", "to_node_id"])?,
                    relation_kind: obj
                        .get("relationKind")
                        .or_else(|| obj.get("relation_kind"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("related")
                        .to_string(),
                    label: obj
                        .get("edgeLabel")
                        .or_else(|| obj.get("label"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                    color_hex: obj
                        .get("colorHex")
                        .or_else(|| obj.get("color_hex"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("#38BDF8")
                        .to_string(),
                    sync_asset_link: obj
                        .get("syncAssetLink")
                        .or_else(|| obj.get("sync_asset_link"))
                        .and_then(Value::as_bool)
                        .unwrap_or(true),
                    updated_at_ms: obj
                        .get("updatedAtMs")
                        .or_else(|| obj.get("updated_at_ms"))
                        .and_then(Value::as_i64)
                        .filter(|&v| v > 0)
                        .unwrap_or(now),
                };
                let out = self.upsert_moodboard_edge_ex(&edge)?;
                extra_result = Some(json!({
                    "edge": out.edge,
                    "syncedAssetLink": out.synced_asset_link,
                }));
                self.no_undo_report(
                    "moodboard_edge.upsert",
                    custom_label.unwrap_or("更新情绪板连线"),
                    out.touched_asset_ids,
                    Vec::new(),
                )
            }
            "moodboard_edge.delete" => {
                let eid = require_str(obj, &["id", "edgeId", "edge_id"])?;
                let (deleted, touched) = self.delete_moodboard_edge_ex(&eid)?;
                extra_result = Some(json!({ "deleted": deleted, "id": eid }));
                self.no_undo_report(
                    "moodboard_edge.delete",
                    custom_label.unwrap_or("删除情绪板连线"),
                    touched,
                    Vec::new(),
                )
            }
            "moodboard_edge.migrate_legacy_connectors"
            | "moodboard_edge.import_legacy"
            | "moodboard_edge.batch_import" => {
                let now = now_ms();
                let skip_existing = obj
                    .get("skipExisting")
                    .or_else(|| obj.get("skip_existing"))
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let mark_migrated = obj
                    .get("markMigrated")
                    .or_else(|| obj.get("mark_migrated"))
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let default_sync = obj
                    .get("syncAssetLink")
                    .or_else(|| obj.get("sync_asset_link"))
                    .and_then(Value::as_bool)
                    .unwrap_or(true);

                let mut parsed_edges: Vec<MoodboardEdgeRow> = Vec::new();
                let parse_conn = |co: &serde_json::Map<String, Value>, fallback_board: Option<&str>| -> Option<MoodboardEdgeRow> {
                    let bid = co
                        .get("boardId")
                        .or_else(|| co.get("board_id"))
                        .and_then(Value::as_str)
                        .or(fallback_board)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())?
                        .to_string();
                    let from_id = co
                        .get("fromNodeId")
                        .or_else(|| co.get("from_node_id"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())?
                        .to_string();
                    let to_id = co
                        .get("toNodeId")
                        .or_else(|| co.get("to_node_id"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())?
                        .to_string();
                    let id = co
                        .get("id")
                        .or_else(|| co.get("edgeId"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("")
                        .to_string();
                    let relation_kind = co
                        .get("relationKind")
                        .or_else(|| co.get("relation_kind"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("related")
                        .to_string();
                    let label = co.get("label").and_then(Value::as_str).unwrap_or("").to_string();
                    let color_hex = co
                        .get("colorHex")
                        .or_else(|| co.get("color_hex"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("#38BDF8")
                        .to_string();
                    let sync_asset_link = co
                        .get("syncAssetLink")
                        .or_else(|| co.get("sync_asset_link"))
                        .and_then(Value::as_bool)
                        .unwrap_or(default_sync);
                    Some(MoodboardEdgeRow {
                        id,
                        board_id: bid,
                        from_node_id: from_id,
                        to_node_id: to_id,
                        relation_kind,
                        label,
                        color_hex,
                        sync_asset_link,
                        updated_at_ms: now,
                    })
                };

                // Shape 1: `{"edges": [...]}` or `{"boardId": "...", "connectors": [...]}`
                let fallback_board = obj
                    .get("boardId")
                    .or_else(|| obj.get("board_id"))
                    .and_then(Value::as_str);
                if let Some(arr) = obj
                    .get("edges")
                    .or_else(|| obj.get("connectors"))
                    .and_then(Value::as_array)
                {
                    for item in arr {
                        if let Some(co) = item.as_object() {
                            if let Some(e) = parse_conn(co, fallback_board) {
                                parsed_edges.push(e);
                            }
                        }
                    }
                }
                // Shape 2: `{"byBoard": {"board1": [connector...]}}` (direct MoodboardConnectorStore snapshot)
                if let Some(by_board) = obj
                    .get("byBoard")
                    .or_else(|| obj.get("by_board"))
                    .and_then(Value::as_object)
                {
                    for (bid, list_val) in by_board {
                        if let Some(arr) = list_val.as_array() {
                            for item in arr {
                                if let Some(co) = item.as_object() {
                                    if let Some(e) = parse_conn(co, Some(bid.as_str())) {
                                        parsed_edges.push(e);
                                    }
                                }
                            }
                        }
                    }
                }
                // Shape 3: `{"rawJson": "..."}` (raw `moodboard_connectors.json`: `{libKey: {boardId: [conn...]}}`)
                if let Some(raw_str) = obj
                    .get("rawJson")
                    .or_else(|| obj.get("raw_json"))
                    .and_then(Value::as_str)
                {
                    if let Ok(Value::Object(root_map)) = serde_json::from_str::<Value>(raw_str) {
                        let lib_key_filter = obj
                            .get("libraryKey")
                            .or_else(|| obj.get("library_key"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty());
                        for (lk, boards_val) in &root_map {
                            if let Some(want) = lib_key_filter {
                                if lk != want {
                                    continue;
                                }
                            }
                            if let Some(boards_map) = boards_val.as_object() {
                                for (bid, arr_val) in boards_map {
                                    if let Some(arr) = arr_val.as_array() {
                                        for item in arr {
                                            if let Some(co) = item.as_object() {
                                                if let Some(e) = parse_conn(co, Some(bid.as_str())) {
                                                    parsed_edges.push(e);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                let rep = self.migrate_legacy_moodboard_connectors(
                    &parsed_edges,
                    skip_existing,
                    mark_migrated,
                )?;
                extra_result = Some(json!({
                    "imported": rep.imported,
                    "skipped": rep.skipped,
                    "syncedAssetLinks": rep.synced_asset_links,
                    "alreadyMigrated": rep.already_migrated,
                }));
                self.no_undo_report(
                    "moodboard_edge.migrate_legacy_connectors",
                    custom_label.unwrap_or("迁移旧情绪板连线"),
                    rep.touched_asset_ids,
                    Vec::new(),
                )
            }
            "asset_ref.upsert" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "asset_id", "itemId"])?;
                let ref_id = obj
                    .get("id")
                    .or_else(|| obj.get("refId"))
                    .or_else(|| obj.get("ref_id"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| {
                        use rand::Rng;
                        let n: u64 = rand::thread_rng().gen();
                        format!("ref_{n:016x}")
                    });
                let anchor_json = obj
                    .get("anchorJson")
                    .or_else(|| obj.get("anchor_json"))
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or_else(|| {
                        obj.get("anchor")
                            .filter(|v| !v.is_null())
                            .and_then(|v| serde_json::to_string(v).ok())
                    });
                let row = AssetRefRow {
                    id: ref_id,
                    asset_id: aid.clone(),
                    ref_kind: require_str(obj, &["refKind", "ref_kind"])?,
                    target_uri: require_str(obj, &["targetUri", "target_uri"])?,
                    title: obj.get("title").and_then(Value::as_str).unwrap_or("").to_string(),
                    anchor_json,
                    note: obj.get("note").and_then(Value::as_str).unwrap_or("").to_string(),
                    verified_at_ms: obj
                        .get("verifiedAtMs")
                        .or_else(|| obj.get("verified_at_ms"))
                        .and_then(Value::as_i64)
                        .unwrap_or(0),
                    updated_at_ms: obj
                        .get("updatedAtMs")
                        .or_else(|| obj.get("updated_at_ms"))
                        .and_then(Value::as_i64)
                        .filter(|&v| v > 0)
                        .unwrap_or(now),
                };
                let saved = self.upsert_asset_ref_ex(&row)?;
                extra_result = Some(json!({ "ref": saved }));
                self.no_undo_report(
                    "asset_ref.upsert",
                    custom_label.unwrap_or("保存资产引用"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset_ref.delete" => {
                let rid = require_str(obj, &["id", "refId", "ref_id"])?;
                let (deleted, aid_opt) = self.delete_asset_ref_ex(&rid)?;
                extra_result = Some(json!({ "deleted": deleted, "id": rid }));
                self.no_undo_report(
                    "asset_ref.delete",
                    custom_label.unwrap_or("删除资产引用"),
                    aid_opt.into_iter().collect(),
                    Vec::new(),
                )
            }
            "trail.create" => {
                let id_opt = obj
                    .get("id")
                    .or_else(|| obj.get("trailId"))
                    .or_else(|| obj.get("trail_id"))
                    .and_then(Value::as_str);
                let name = require_str(obj, &["name", "title"])?;
                let desc = obj
                    .get("description")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let trail = self.create_visual_trail(id_opt, &name, desc)?;
                extra_result = Some(json!({ "trail": trail }));
                self.no_undo_report(
                    "trail.create",
                    custom_label.unwrap_or("创建视觉轨迹"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "trail.update" => {
                let tid = require_str(obj, &["id", "trailId", "trail_id"])?;
                let name = obj
                    .get("name")
                    .or_else(|| obj.get("title"))
                    .and_then(Value::as_str);
                let desc = obj.get("description").and_then(Value::as_str);
                let trail = self.update_visual_trail(&tid, name, desc)?;
                extra_result = Some(json!({ "trail": trail }));
                self.no_undo_report(
                    "trail.update",
                    custom_label.unwrap_or("更新视觉轨迹"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "visual_trail.upsert" | "trail.upsert" => {
                let now = now_ms();
                let tid = obj
                    .get("id")
                    .or_else(|| obj.get("trailId"))
                    .or_else(|| obj.get("trail_id"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| {
                        use rand::Rng;
                        let n: u64 = rand::thread_rng().gen();
                        format!("tr_{n:016x}")
                    });
                let trail = VisualTrailRow {
                    id: tid,
                    name: require_str(obj, &["name", "title"])?,
                    description: obj
                        .get("description")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                    created_at_ms: obj
                        .get("createdAtMs")
                        .or_else(|| obj.get("created_at_ms"))
                        .and_then(Value::as_i64)
                        .unwrap_or(now),
                    updated_at_ms: now,
                };
                self.upsert_visual_trail(&trail)?;
                extra_result = Some(json!({ "trail": trail }));
                self.no_undo_report(
                    "visual_trail.upsert",
                    custom_label.unwrap_or("保存视觉轨迹"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "trail.delete" | "visual_trail.delete" => {
                let tid = require_str(obj, &["id", "trailId", "trail_id"])?;
                let (deleted, touched) = self.delete_visual_trail_ex(&tid)?;
                extra_result = Some(json!({ "deleted": deleted, "id": tid }));
                self.no_undo_report(
                    if op_norm == "trail.delete" {
                        "trail.delete"
                    } else {
                        "visual_trail.delete"
                    },
                    custom_label.unwrap_or("删除视觉轨迹"),
                    touched,
                    Vec::new(),
                )
            }
            "trail_step.add" => {
                let id_opt = obj
                    .get("id")
                    .or_else(|| obj.get("stepId"))
                    .or_else(|| obj.get("step_id"))
                    .and_then(Value::as_str);
                let tid = require_str(obj, &["trailId", "trail_id"])?;
                let parent_step_id = obj
                    .get("parentStepId")
                    .or_else(|| obj.get("parent_step_id"))
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let asset_id = obj
                    .get("assetId")
                    .or_else(|| obj.get("asset_id"))
                    .or_else(|| obj.get("itemId"))
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let ref_id = obj
                    .get("refId")
                    .or_else(|| obj.get("ref_id"))
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let anchor_uri = obj
                    .get("anchorUri")
                    .or_else(|| obj.get("anchor_uri"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let note = obj
                    .get("note")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let sort_order = obj
                    .get("sortOrder")
                    .or_else(|| obj.get("sort_order"))
                    .and_then(Value::as_i64);
                let step = self.add_trail_step(
                    id_opt,
                    &tid,
                    parent_step_id,
                    asset_id,
                    ref_id,
                    anchor_uri,
                    note,
                    sort_order,
                )?;
                let touched: Vec<String> = step.asset_id.iter().cloned().collect();
                extra_result = Some(json!({ "step": step }));
                self.no_undo_report(
                    "trail_step.add",
                    custom_label.unwrap_or("添加轨迹节点"),
                    touched,
                    Vec::new(),
                )
            }
            "trail_step.update" => {
                let sid = require_str(obj, &["id", "stepId", "step_id"])?;
                let mut patch = TrailStepPatch::default();
                if let Some(v) = obj.get("parentStepId").or_else(|| obj.get("parent_step_id")) {
                    patch.parent_step_id = Some(v.as_str().map(str::to_string));
                }
                if let Some(v) = obj
                    .get("assetId")
                    .or_else(|| obj.get("asset_id"))
                    .or_else(|| obj.get("itemId"))
                {
                    patch.asset_id = Some(v.as_str().map(str::to_string));
                }
                if let Some(v) = obj.get("refId").or_else(|| obj.get("ref_id")) {
                    patch.ref_id = Some(v.as_str().map(str::to_string));
                }
                if let Some(v) = obj
                    .get("anchorUri")
                    .or_else(|| obj.get("anchor_uri"))
                    .and_then(Value::as_str)
                {
                    patch.anchor_uri = Some(v.to_string());
                }
                if let Some(v) = obj.get("note").and_then(Value::as_str) {
                    patch.note = Some(v.to_string());
                }
                if let Some(v) = obj
                    .get("sortOrder")
                    .or_else(|| obj.get("sort_order"))
                    .and_then(Value::as_i64)
                {
                    patch.sort_order = Some(v);
                }
                let (step, touched) = self.update_trail_step(&sid, patch)?;
                extra_result = Some(json!({ "step": step }));
                self.no_undo_report(
                    "trail_step.update",
                    custom_label.unwrap_or("更新轨迹节点"),
                    touched,
                    Vec::new(),
                )
            }
            "trail_step.upsert" => {
                let now = now_ms();
                let step = TrailStepRow {
                    id: require_str(obj, &["id", "stepId", "step_id"])?,
                    trail_id: require_str(obj, &["trailId", "trail_id"])?,
                    parent_step_id: obj
                        .get("parentStepId")
                        .or_else(|| obj.get("parent_step_id"))
                        .and_then(Value::as_str)
                        .map(str::to_string),
                    asset_id: obj
                        .get("assetId")
                        .or_else(|| obj.get("asset_id"))
                        .and_then(Value::as_str)
                        .map(str::to_string),
                    ref_id: obj
                        .get("refId")
                        .or_else(|| obj.get("ref_id"))
                        .and_then(Value::as_str)
                        .map(str::to_string),
                    anchor_uri: obj
                        .get("anchorUri")
                        .or_else(|| obj.get("anchor_uri"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                    note: obj.get("note").and_then(Value::as_str).unwrap_or("").to_string(),
                    sort_order: obj
                        .get("sortOrder")
                        .or_else(|| obj.get("sort_order"))
                        .and_then(Value::as_i64)
                        .unwrap_or(0),
                    created_at_ms: now,
                };
                self.upsert_trail_step(&step)?;
                let touched: Vec<String> = step.asset_id.iter().cloned().collect();
                extra_result = Some(json!({ "step": step }));
                self.no_undo_report(
                    "trail_step.upsert",
                    custom_label.unwrap_or("保存轨迹节点"),
                    touched,
                    Vec::new(),
                )
            }
            "trail_step.delete" => {
                let sid = require_str(obj, &["id", "stepId", "step_id"])?;
                let (deleted, aid_opt) = self.delete_trail_step_ex(&sid)?;
                extra_result = Some(json!({ "deleted": deleted, "id": sid }));
                self.no_undo_report(
                    "trail_step.delete",
                    custom_label.unwrap_or("删除轨迹节点"),
                    aid_opt.into_iter().collect(),
                    Vec::new(),
                )
            }
            "preservation.record_scrub" | "asset_preservation.record_scrub" => {
                let run_check = obj
                    .get("runBitRotCheck")
                    .or_else(|| obj.get("run_bit_rot_check"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let rep = if run_check {
                    let sample_limit = obj
                        .get("sampleLimit")
                        .or_else(|| obj.get("sample_limit"))
                        .and_then(Value::as_u64)
                        .map(|v| v as usize);
                    let max_bytes = obj
                        .get("maxBytes")
                        .or_else(|| obj.get("max_bytes"))
                        .and_then(Value::as_u64);
                    let after_id = obj
                        .get("afterAssetId")
                        .or_else(|| obj.get("after_asset_id"))
                        .and_then(Value::as_str);
                    self.run_and_record_preservation_scrub(sample_limit, max_bytes, after_id)?
                } else {
                    let parse_entry = |eo: &serde_json::Map<String, Value>| -> StoreResult<PreservationScrubInput> {
                        let aid = require_str(eo, &["assetId", "asset_id", "itemId"])?;
                        let status = require_str(eo, &["status", "lastScrubStatus", "last_scrub_status"])?;
                        let member_id = eo
                            .get("memberId")
                            .or_else(|| eo.get("member_id"))
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string();
                        let scrub_at = eo
                            .get("scrubAtMs")
                            .or_else(|| eo.get("scrub_at_ms"))
                            .or_else(|| eo.get("lastScrubAtMs"))
                            .or_else(|| eo.get("last_scrub_at_ms"))
                            .and_then(Value::as_i64);
                        let tier = eo
                            .get("preservationTier")
                            .or_else(|| eo.get("preservation_tier"))
                            .and_then(Value::as_i64);
                        let parity_rel_path = eo
                            .get("parityRelPath")
                            .or_else(|| eo.get("parity_rel_path"))
                            .map(|v| v.as_str().map(str::to_string));
                        let parity_redundancy = eo
                            .get("parityRedundancy")
                            .or_else(|| eo.get("parity_redundancy"))
                            .and_then(Value::as_i64);
                        let c2pa_trust_status = eo
                            .get("c2paTrustStatus")
                            .or_else(|| eo.get("c2pa_trust_status"))
                            .and_then(Value::as_str)
                            .map(str::to_string);
                        let c2pa_verified_at_ms = eo
                            .get("c2paVerifiedAtMs")
                            .or_else(|| eo.get("c2pa_verified_at_ms"))
                            .and_then(Value::as_i64);
                        Ok(PreservationScrubInput {
                            asset_id: aid,
                            member_id,
                            last_scrub_status: status,
                            last_scrub_at_ms: scrub_at,
                            preservation_tier: tier,
                            parity_rel_path,
                            parity_redundancy,
                            c2pa_trust_status,
                            c2pa_verified_at_ms,
                        })
                    };
                    let mut inputs: Vec<PreservationScrubInput> = Vec::new();
                    if let Some(arr) = obj
                        .get("entries")
                        .or_else(|| obj.get("items"))
                        .and_then(Value::as_array)
                    {
                        for item in arr {
                            let eo = item.as_object().ok_or_else(|| {
                                StoreError::InvalidArgument(
                                    "preservation.record_scrub entries must be JSON objects".into(),
                                )
                            })?;
                            inputs.push(parse_entry(eo)?);
                        }
                    } else {
                        inputs.push(parse_entry(obj)?);
                    }
                    self.record_preservation_scrub(&inputs)?
                };
                extra_result = Some(serde_json::to_value(&rep)?);
                self.no_undo_report(
                    "preservation.record_scrub",
                    custom_label.unwrap_or("记录位腐巡检状态"),
                    rep.touched_asset_ids,
                    Vec::new(),
                )
            }
            "asset_preservation.upsert" | "preservation.upsert" => {
                let aid = require_str(obj, &["assetId", "asset_id"])?;
                let row = AssetPreservationRow {
                    asset_id: aid.clone(),
                    member_id: obj
                        .get("memberId")
                        .or_else(|| obj.get("member_id"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                    preservation_tier: obj
                        .get("preservationTier")
                        .or_else(|| obj.get("preservation_tier"))
                        .and_then(Value::as_i64)
                        .unwrap_or(0),
                    last_scrub_at_ms: obj
                        .get("lastScrubAtMs")
                        .or_else(|| obj.get("last_scrub_at_ms"))
                        .and_then(Value::as_i64)
                        .unwrap_or(0),
                    last_scrub_status: obj
                        .get("lastScrubStatus")
                        .or_else(|| obj.get("last_scrub_status"))
                        .and_then(Value::as_str)
                        .unwrap_or("pending")
                        .to_string(),
                    parity_rel_path: obj
                        .get("parityRelPath")
                        .or_else(|| obj.get("parity_rel_path"))
                        .and_then(Value::as_str)
                        .map(str::to_string),
                    parity_redundancy: obj
                        .get("parityRedundancy")
                        .or_else(|| obj.get("parity_redundancy"))
                        .and_then(Value::as_i64)
                        .unwrap_or(0),
                    c2pa_trust_status: obj
                        .get("c2paTrustStatus")
                        .or_else(|| obj.get("c2pa_trust_status"))
                        .and_then(Value::as_str)
                        .unwrap_or("none")
                        .to_string(),
                    c2pa_verified_at_ms: obj
                        .get("c2paVerifiedAtMs")
                        .or_else(|| obj.get("c2pa_verified_at_ms"))
                        .and_then(Value::as_i64)
                        .unwrap_or(0),
                };
                self.upsert_asset_preservation(&row)?;
                extra_result = Some(json!({ "entry": row }));
                self.no_undo_report(
                    "asset_preservation.upsert",
                    custom_label.unwrap_or("更新档案保存状态"),
                    vec![aid],
                    Vec::new(),
                )
            }

            other => Err(StoreError::InvalidArgument(format!(
                "unsupported workflow mutation op: {other}"
            ))),
        };
        if res.is_ok() {
            self.record_last_writer_best_effort(now_ms());
        }
        res.map(|rep| (rep, extra_result))
    }

    /// Execute a structured v7/v0.9.5 workflow JSON mutation directly against SQLite.
    /// Backward-compatible wrapper over `workflow_mutate_with_result_json`.
    pub fn workflow_mutate_json(
        &mut self,
        op: &str,
        payload_json: &str,
    ) -> StoreResult<MutationReport> {
        self.workflow_mutate_with_result_json(op, payload_json)
            .map(|(rep, _)| rep)
    }


    /// Persist bounded `(source_cdn_url, asset_id)` ledger into `workflow_kv`
    /// (`section = 'collected_source_urls'`, `key = 'default'`) without creating an undo entry.
    pub fn save_collected_source_urls(&mut self, pairs: &[(String, String)]) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val_json = serde_json::to_string(pairs)
            .map_err(|e| StoreError::InvalidArgument(e.to_string()))?;
        let now = now_ms();
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        kv_set_json(&tx, "collected_source_urls", "default", &val_json, now)?;
        commit_store_tx!(self, tx, now);
        Ok(())
    }

}
