//! Action executor (`run_action`, `run_action_with_lib`, and `run_action_with_lib_ex`).

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::Path;
use trove_conditions::{unsupported_properties, validate_conditions};
use trove_core::dup::{find_duplicates_ex, find_similar_duplicates_ex};
use trove_core::phash::{
    DEFAULT_THRESHOLD as PHASH_DEFAULT_THRESHOLD, MAX_THRESHOLD as PHASH_MAX_THRESHOLD,
};
use trove_core::{Library, QueryParams};

use crate::actions::catalog::{fill_and_check, find_action, jdir_opt, str_list_opt};
use crate::actions::preview::{
    collect_item_update_spec, collect_merge_sources, collect_taggroup_patch, preview_action,
    preview_rename_batch, resolve_rename_batch_pairs,
};
use crate::atomic::{WResult, WriteError};
use crate::files::{
    import_files_with_lib, import_tree_with_lib, list_trash, merge_duplicates_ex, rename_batch,
    rename_item, trash_empty,
};
use crate::folder::{
    folder_create, folder_delete, folder_move, folder_rename, folder_scope_ids,
    folder_set_order_by, folder_sort,
};
use crate::journal::undo;
use crate::smartfolder::{smartfolder_create, smartfolder_delete, smartfolder_update};
use crate::tag::{library_tags, tag_delete, tag_merge_many, tag_rename, tag_set};
use crate::taggroup::{taggroup_create, taggroup_delete, taggroup_update};

pub fn run_action(
    name: &str,
    lib: &Path,
    params: Option<&Map<String, Value>>,
    dry_run: bool,
) -> WResult<Value> {
    run_action_with_lib(name, lib, None, params, dry_run)
}

/// Execute a domain action, reusing an already-open `Library` when provided to avoid
/// redundant full cold disk scans.
pub fn run_action_with_lib(
    name: &str,
    lib: &Path,
    loaded_lib: Option<&Library>,
    params: Option<&Map<String, Value>>,
    dry_run: bool,
) -> WResult<Value> {
    run_action_with_lib_ex(name, lib, loaded_lib, params, dry_run, false)
}

/// Actions strictly blocked in MCP context (admin / privacy boundary / host-filesystem escape).
pub const MCP_BLOCKED_ACTIONS: &[&str] = &[
    "folder.set_privacy",
    "import.files",
    "import.tree",
    "export.transform",
    "snapshot.create",
    "snapshot.list",
    "snapshot.restore",
    "trash.remove_catalog",
    "library.compact",
    "xmp.sync",
    "conflict.inspect",
    "conflict.resolve",
    "virtual.materialize",
    "archive.extract_entry",
    "compound.reconcile",
];

/// Fail-closed MCP guard for domain actions (applies equally to `dry_run=true` and `dry_run=false`).
/// Guarantees zero leakage of hidden folders (`mcp_visible=0`) or `NO_MCP` assets, including
/// zero existence-oracle differences between non-existent and hidden IDs.
fn enforce_mcp_action_guard(
    action_name: &str,
    l: &Library,
    kw: &Map<String, Value>,
) -> WResult<()> {
    if MCP_BLOCKED_ACTIONS.contains(&action_name) {
        return Err(WriteError::Refused(format!(
            "MCP 上下文禁止执行受限管理动作：{action_name}"
        )));
    }

    // 1. Folder ID checks (skip read-only condition.filter where QueryParams.mcp_context returns empty).
    if action_name != "condition.filter" {
        let check_folder_visible = |fid: &str| -> WResult<()> {
            if !l.is_folder_mcp_visible(fid) {
                return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
            }
            Ok(())
        };
        for key in ["fid", "parent_id", "folder_id", "folder"] {
            if let Some(fid) = kw.get(key).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                check_folder_visible(fid)?;
            }
        }
        if action_name == "folder.sort" {
            if let Some(order) = str_list_opt(kw, "order") {
                for fid in &order {
                    check_folder_visible(fid)?;
                }
            }
        }
        if action_name == "virtual.create" {
            if let Some(fids) = str_list_opt(kw, "folders") {
                for fid in &fids {
                    check_folder_visible(fid)?;
                }
            }
        }
        if matches!(action_name, "item.update" | "item.batch_update") {
            let folder_array_keys = [
                "folders",
                "folders_add",
                "folders_remove",
                "addFolders",
                "removeFolders",
            ];
            let check_obj_folders = |obj: &Map<String, Value>| -> WResult<()> {
                for key in folder_array_keys {
                    if let Some(fids) = str_list_opt(obj, key) {
                        for fid in &fids {
                            check_folder_visible(fid)?;
                        }
                    }
                }
                Ok(())
            };
            check_obj_folders(kw)?;
            if let Some(patch) = kw.get("patch").and_then(|v| v.as_object()) {
                check_obj_folders(patch)?;
            }
        }
        if action_name == "folder.delete" && kw.get("recursive").and_then(|v| v.as_bool()).unwrap_or(false) {
            if let Some(fid) = kw.get("fid").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                for desc in l.descendants(fid) {
                    if !l.is_folder_mcp_visible(&desc) {
                        return Err(WriteError::Refused(
                            "无法递归删除包含 MCP 隐藏子目录的文件夹".into(),
                        ));
                    }
                }
            }
        }
    }

    // 2. Item ID checks (zero existence oracle: hidden items fail with the exact same error as missing items).
    let check_item_visible = |iid: &str| -> WResult<()> {
        if let Some(&idx) = l.id_to_idx.get(iid) {
            if l.is_rec_mcp_hidden(&l.records[idx]) {
                return Err(WriteError::BadRequest(format!("条目不存在：{iid}")));
            }
        }
        Ok(())
    };
    for key in ["iid", "keep", "primary_id", "src_id", "dst_id"] {
        if let Some(iid) = kw.get(key).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            check_item_visible(iid)?;
        }
    }
    if matches!(action_name, "archive.list" | "archive.extract_entry") {
        if let Some(iid) = kw.get("id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            check_item_visible(iid)?;
        }
    }
    for list_key in ["ids", "member_ids", "add_ids"] {
        if let Some(ids) = str_list_opt(kw, list_key) {
            for iid in &ids {
                check_item_visible(iid)?;
            }
        }
    }
    if let Some(pairs) = kw.get("pairs").and_then(|v| v.as_array()) {
        for row in pairs {
            if let Some(iid) = row.as_array().and_then(|a| a.first()).and_then(|v| v.as_str()) {
                check_item_visible(iid)?;
            }
        }
    }

    // 3. Global tag mutation checks: refuse touching tags attached to ANY non-purged
    //    NO_MCP / Private Vault asset — including trashed (`is_deleted == true`) records!
    let tag_keys: Vec<String> = match action_name {
        "tag.rename" => kw
            .get("old")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| vec![s.to_string()])
            .unwrap_or_default(),
        "tag.merge" => collect_merge_sources(kw),
        "tag.delete" => kw
            .get("name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| vec![s.to_string()])
            .unwrap_or_default(),
        _ => Vec::new(),
    };
    for tag_raw in tag_keys {
        let low = tag_raw.to_lowercase();
        let mut total_cnt = 0usize;
        let mut hidden_cnt = 0usize;
        for rec in &l.records {
            if rec.tags.iter().any(|t| t.trim().to_lowercase() == low) {
                total_cnt += 1;
                if l.is_rec_mcp_hidden(rec) {
                    hidden_cnt += 1;
                }
            }
        }
        if hidden_cnt > 0 {
            if hidden_cnt == total_cnt {
                return Err(WriteError::BadRequest(format!("标签不存在：{tag_raw}")));
            }
            return Err(WriteError::Refused(
                "MCP 上下文禁止批量修改包含受保护资产的标签".into(),
            ));
        }
    }

    Ok(())
}

/// Execute a domain action with explicit `mcp_context` privacy enforcement.
pub fn run_action_with_lib_ex(
    name: &str,
    lib: &Path,
    loaded_lib: Option<&Library>,
    params: Option<&Map<String, Value>>,
    dry_run: bool,
    mcp_context: bool,
) -> WResult<Value> {
    let Some(def) = find_action(name) else {
        return Err(WriteError::NotFound(format!("未知 action：{name}")));
    };
    let empty = Map::new();
    let kw = fill_and_check(def, params.unwrap_or(&empty))?;

    // If mcp_context is active, ensure we have an open Library and enforce fail-closed guards
    // BEFORE both dry_run preview and execution.
    let owned_mcp_lib;
    let effective_lib: Option<&Library> = if mcp_context {
        let l = match loaded_lib {
            Some(existing) => existing,
            None => {
                owned_mcp_lib = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
                &owned_mcp_lib
            }
        };
        enforce_mcp_action_guard(def.name, l, &kw)?;
        Some(l)
    } else {
        loaded_lib
    };

    if dry_run {
        if def.name == "rename.batch" {
            let (lines, extra) = preview_rename_batch(lib, effective_lib, &kw)?;
            let mut out = json!({
                "action": def.name,
                "dry_run": true,
                "needs_write": def.needs_write(),
                "would_change": lines,
            });
            if let (Some(dst), Some(src)) = (out.as_object_mut(), extra.as_object()) {
                for (k, v) in src {
                    dst.insert(k.clone(), v.clone());
                }
            }
            return Ok(out);
        }
        if def.name == "compound.reconcile" {
            let (lines, extra) = crate::compound_ops::preview_compound_reconcile(lib, effective_lib, &kw)?;
            let mut out = json!({
                "action": def.name,
                "dry_run": true,
                "needs_write": def.needs_write(),
                "would_change": lines,
            });
            if let (Some(dst), Some(src)) = (out.as_object_mut(), extra.as_object()) {
                for (k, v) in src {
                    dst.insert(k.clone(), v.clone());
                }
            }
            return Ok(out);
        }
        let lines = preview_action(def, lib, effective_lib, &kw, mcp_context)?;
        return Ok(json!({
            "action": def.name,
            "dry_run": true,
            "needs_write": def.needs_write(),
            "would_change": lines,
        }));
    }

    let jdir = jdir_opt(&kw);
    let force = kw.get("force").and_then(|v| v.as_bool()).unwrap_or(false);
    let emulate_backup = kw.get("emulate_backup").and_then(|v| v.as_bool()).unwrap_or(true);
    let is_store = crate::store_ops::is_store_backed(lib, effective_lib);

    let require_store = |name: &str| -> WResult<()> {
        if !is_store {
            return Err(WriteError::Refused(format!("{name} 仅支持原生 .trovelib / 原位库")));
        }
        Ok(())
    };

    match def.name {
        "folder.create" => {
            let name = kw["name"].as_str().unwrap_or("");
            let pid = kw["parent_id"].as_str();
            if is_store {
                crate::store_ops::folder_create_managed(lib, effective_lib, name, pid, force)
            } else {
                folder_create(lib, name, pid, jdir.as_deref(), force, emulate_backup)
            }
        }
        "folder.rename" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let name = kw["name"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::folder_rename_managed(lib, effective_lib, fid, name, force)
            } else {
                folder_rename(lib, fid, name, jdir.as_deref(), force, emulate_backup)
            }
        }
        "folder.delete" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let rec = kw["recursive"].as_bool().unwrap_or(false);
            if is_store {
                crate::store_ops::folder_delete_managed(lib, effective_lib, fid, rec, force)
            } else {
                let mut strip_ids = str_list_opt(&kw, "strip_ids");
                if strip_ids.is_none() {
                    if let Some(l) = effective_lib {
                        let scope: HashSet<String> = folder_scope_ids(lib, fid, rec)
                            .unwrap_or_else(|_| vec![fid.to_string()])
                            .into_iter()
                            .collect();
                        let mut idxs: HashSet<usize> = HashSet::new();
                        for sfid in &scope {
                            if let Some(s) = l.folder_items.get(sfid) {
                                idxs.extend(s.iter().map(|&i| i as usize));
                            }
                        }
                        let mut sorted: Vec<usize> = idxs.into_iter().collect();
                        sorted.sort_unstable();
                        strip_ids = Some(sorted.into_iter().map(|i| l.records[i].id.clone()).collect());
                    }
                }
                folder_delete(lib, fid, rec, strip_ids.as_deref(), jdir.as_deref(), force, emulate_backup)
            }
        }
        "folder.move" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let pid = kw["parent_id"].as_str();
            let idx = kw["index"].as_i64();
            if is_store {
                crate::store_ops::folder_move_managed(lib, effective_lib, fid, pid, idx, force)
            } else {
                folder_move(lib, fid, pid, idx, jdir.as_deref(), force, emulate_backup)
            }
        }
        "folder.sort" => {
            let pid = kw["parent_id"].as_str();
            let order = str_list_opt(&kw, "order").unwrap_or_default();
            if is_store {
                crate::store_ops::folder_sort_managed(lib, effective_lib, pid, &order, force)
            } else {
                folder_sort(lib, pid, &order, jdir.as_deref(), force, emulate_backup)
            }
        }
        "folder.set_order_by" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let order_by = kw["order_by"].as_str().unwrap_or("BTIME");
            let inc = kw["sort_increase"].as_bool().unwrap_or(true);
            if is_store {
                crate::store_ops::folder_set_order_by_managed(lib, effective_lib, fid, order_by, inc, force)
            } else {
                folder_set_order_by(lib, fid, order_by, inc, jdir.as_deref(), force, emulate_backup)
            }
        }
        "folder.set_privacy" => {
            require_store(def.name)?;
            crate::store_ops::folder_set_privacy_managed(
                lib,
                effective_lib,
                kw["fid"].as_str().unwrap_or(""),
                kw.get("ai_indexing_allowed").and_then(|v| v.as_bool()),
                kw.get("mcp_visible").and_then(|v| v.as_bool()),
                kw.get("cloud_ai_allowed").and_then(|v| v.as_bool()),
                force,
            )
        }
        "smartfolder.create" => {
            let name = kw["name"].as_str().unwrap_or("");
            let conds = &kw["conditions"];
            let icon = kw["icon"].as_str().unwrap_or("");
            let icon_color = kw["icon_color"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::smartfolder_create_managed(lib, effective_lib, name, conds, icon, icon_color, force)
            } else {
                smartfolder_create(lib, name, conds, icon, icon_color, jdir.as_deref(), force, emulate_backup)
            }
        }
        "smartfolder.update" => {
            let sfid = kw["sfid"].as_str().unwrap_or("");
            let patch = &kw["patch"];
            if is_store {
                crate::store_ops::smartfolder_update_managed(lib, effective_lib, sfid, patch, force)
            } else {
                smartfolder_update(lib, sfid, patch, jdir.as_deref(), force, emulate_backup)
            }
        }
        "smartfolder.delete" => {
            let sfid = kw["sfid"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::smartfolder_delete_managed(lib, effective_lib, sfid, force)
            } else {
                smartfolder_delete(lib, sfid, jdir.as_deref(), force, emulate_backup)
            }
        }
        "tag.set" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            let tags = str_list_opt(&kw, "tags").unwrap_or_default();
            if is_store {
                crate::store_ops::tag_set_managed(lib, effective_lib, iid, &tags, force)
            } else {
                tag_set(lib, iid, &tags, jdir.as_deref(), force, emulate_backup)
            }
        }
        "tag.rename" => {
            let old = kw["old"].as_str().unwrap_or("");
            let new = kw["new"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::tag_rename_managed(lib, effective_lib, old, new, force)
            } else {
                let cands = str_list_opt(&kw, "candidates").or_else(|| {
                    effective_lib.map(|l| {
                        l.tag_items
                            .get(&old.trim().to_lowercase())
                            .map(|s| s.iter().map(|&i| l.records[i as usize].id.clone()).collect())
                            .unwrap_or_default()
                    })
                });
                tag_rename(lib, old, new, cands.as_deref(), jdir.as_deref(), force, emulate_backup)
            }
        }
        "tag.merge" => {
            let sources = collect_merge_sources(&kw);
            let dst = kw["dst"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::tag_merge_many_managed(lib, effective_lib, &sources, dst, force)
            } else {
                let cands = str_list_opt(&kw, "candidates").or_else(|| {
                    effective_lib.map(|l| {
                        let mut idxs: HashSet<usize> = HashSet::new();
                        for s in &sources {
                            if let Some(set) = l.tag_items.get(&s.trim().to_lowercase()) {
                                idxs.extend(set.iter().map(|&i| i as usize));
                            }
                        }
                        let mut sorted: Vec<usize> = idxs.into_iter().collect();
                        sorted.sort_unstable();
                        sorted.into_iter().map(|i| l.records[i].id.clone()).collect()
                    })
                });
                tag_merge_many(lib, &sources, dst, cands.as_deref(), jdir.as_deref(), force, emulate_backup)
            }
        }
        "tag.delete" => {
            let name = kw["name"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::tag_delete_managed(lib, effective_lib, name, force)
            } else {
                let cands = str_list_opt(&kw, "candidates").or_else(|| {
                    effective_lib.map(|l| {
                        l.tag_items
                            .get(&name.trim().to_lowercase())
                            .map(|s| s.iter().map(|&i| l.records[i as usize].id.clone()).collect())
                            .unwrap_or_default()
                    })
                });
                tag_delete(lib, name, cands.as_deref(), jdir.as_deref(), force, emulate_backup)
            }
        }
        "taggroup.create" => {
            let name = kw["name"].as_str().unwrap_or("");
            let color = kw.get("color").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty());
            let desc = kw.get("description").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty());
            if is_store {
                let tags = str_list_opt(&kw, "tags").unwrap_or_default();
                crate::store_ops::taggroup_create_managed(lib, effective_lib, name, &tags, color, desc, force)
            } else {
                taggroup_create(
                    lib,
                    name,
                    kw.get("tags"),
                    kw.get("color").and_then(|v| v.as_str()),
                    kw.get("description").and_then(|v| v.as_str()),
                    jdir.as_deref(),
                    force,
                    emulate_backup,
                )
            }
        }
        "taggroup.update" => {
            let gid = kw["id"].as_str().unwrap_or("");
            let pobj = collect_taggroup_patch(&kw);
            if is_store {
                let new_name = pobj
                    .get("name")
                    .filter(|v| !v.is_null())
                    .map(|v| v.as_str().unwrap_or("").to_string());
                let new_tags = match pobj.get("tags").filter(|v| !v.is_null()) {
                    Some(v) => Some(crate::taggroup::clean_tags(Some(v))?),
                    None => None,
                };
                crate::store_ops::taggroup_update_managed(lib, effective_lib, gid, new_name, new_tags, &pobj, force)
            } else {
                let patch = Value::Object(pobj);
                taggroup_update(lib, gid, &patch, jdir.as_deref(), force, emulate_backup)
            }
        }
        "taggroup.delete" => {
            let gid = kw["id"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::taggroup_delete_managed(lib, effective_lib, gid, force)
            } else {
                taggroup_delete(lib, gid, jdir.as_deref(), force, emulate_backup)
            }
        }
        "import.files" => import_files_with_lib(
            lib,
            effective_lib,
            &str_list_opt(&kw, "paths").unwrap_or_default(),
            kw["folder_id"].as_str(),
            str_list_opt(&kw, "tags").as_deref(),
            jdir.as_deref(),
            force,
            kw["move"].as_bool().unwrap_or(false),
            emulate_backup,
            None,
        ),
        "import.tree" => import_tree_with_lib(
            lib,
            effective_lib,
            Path::new(kw["root"].as_str().unwrap_or("")),
            kw["folder_id"].as_str(),
            str_list_opt(&kw, "tags").as_deref(),
            jdir.as_deref(),
            force,
            kw["move"].as_bool().unwrap_or(false),
            emulate_backup,
        ),
        "rename.item" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            let new_name = kw["new_name"].as_str().unwrap_or("");
            if is_store {
                crate::store_ops::rename_item_store(
                    lib,
                    effective_lib,
                    iid,
                    new_name,
                    kw.get("rename_disk").and_then(|v| v.as_bool()).unwrap_or(false),
                    force,
                )
            } else {
                rename_item(lib, iid, new_name, jdir.as_deref(), force, emulate_backup)
            }
        }
        "rename.batch" => {
            let pairs = resolve_rename_batch_pairs(lib, effective_lib, &kw)?;
            if is_store {
                crate::store_ops::rename_batch_store(
                    lib,
                    effective_lib,
                    &pairs,
                    kw.get("rename_disk").and_then(|v| v.as_bool()).unwrap_or(false),
                    force,
                )
            } else {
                rename_batch(lib, &pairs, jdir.as_deref(), force)
            }
        }
        "item.update" | "item.batch_update" => {
            let ids: Vec<String> = if def.name == "item.update" {
                let iid = kw["iid"].as_str().unwrap_or("").trim().to_string();
                if iid.is_empty() {
                    return Err(WriteError::BadRequest("item.update：iid 不能为空".into()));
                }
                vec![iid]
            } else {
                let v = str_list_opt(&kw, "ids").unwrap_or_default();
                if v.is_empty() {
                    return Err(WriteError::BadRequest("item.batch_update：ids 不能为空".into()));
                }
                v
            };
            let spec = collect_item_update_spec(&kw);
            if is_store {
                crate::store_ops::update_items_from_spec_managed(
                    lib,
                    effective_lib,
                    &ids,
                    &spec,
                    None,
                    force,
                )
                .map(|(_rep, val)| val)
            } else {
                let mut planned = Vec::new();
                for iid in &ids {
                    if let Some(raw) = trove_core::load_item_raw(lib, iid) {
                        let (ch, _) = crate::item_update::build_changes(&raw, &spec)?;
                        if !ch.is_empty() {
                            planned.push((iid.clone(), ch));
                        }
                    }
                }
                if planned.is_empty() {
                    return Ok(json!({"updated": 0, "ids": [], "touched": [], "skipped": 0, "journal": Value::Null}));
                }
                crate::item_update::apply(lib, &planned, def.name, jdir.as_deref(), force, emulate_backup)
            }
        }
        "trash.move" | "trash.restore" => {
            let ids = str_list_opt(&kw, "ids").unwrap_or_default();
            let is_move = def.name == "trash.move";
            if is_store {
                if is_move {
                    crate::store_ops::trash_move_managed(lib, effective_lib, &ids, force)
                } else {
                    crate::store_ops::trash_restore_managed(lib, effective_lib, &ids, force)
                }
            } else {
                if ids.is_empty() {
                    return Err(WriteError::BadRequest(format!("{}：ids 不能为空", def.name)));
                }
                let mut spec = Map::new();
                spec.insert("isDeleted".into(), Value::Bool(is_move));
                let mut planned = Vec::new();
                for iid in &ids {
                    if let Some(raw) = trove_core::load_item_raw(lib, iid) {
                        if let Ok((ch, _)) = crate::item_update::build_changes(&raw, &spec) {
                            if !ch.is_empty() {
                                planned.push((iid.clone(), ch));
                            }
                        }
                    }
                }
                if planned.is_empty() {
                    return Ok(json!({"updated": 0, "ids": [], "journal": Value::Null}));
                }
                crate::item_update::apply(lib, &planned, def.name, jdir.as_deref(), force, emulate_backup)
            }
        }
        "trash.remove_catalog" => {
            require_store(def.name)?;
            crate::store_ops::trash_remove_catalog_managed(
                lib,
                effective_lib,
                &str_list_opt(&kw, "ids").unwrap_or_default(),
                force,
            )
        }
        "trash.empty" => {
            let mut ids = str_list_opt(&kw, "ids");
            // Exclude hidden / Private Vault trashed items in MCP context for BOTH
            // managed `.trovelib` AND legacy `.library` stores.
            if mcp_context && ids.is_none() {
                if let Some(l) = effective_lib {
                    ids = Some(
                        l.deleted_set_idx
                            .iter()
                            .filter(|&&i| !l.is_rec_mcp_hidden(&l.records[i]))
                            .map(|&i| l.records[i].id.clone())
                            .collect(),
                    );
                }
            }
            if is_store {
                crate::store_ops::trash_empty_managed_with_jdir(
                    lib,
                    effective_lib,
                    ids.as_deref(),
                    jdir.as_deref(),
                    force,
                )
            } else {
                trash_empty(lib, ids.as_deref(), jdir.as_deref(), force)
            }
        }
        "trash.list" => {
            let mut rows = if is_store {
                crate::store_ops::list_trash_managed(lib, effective_lib)
            } else {
                list_trash(lib)
            };
            if mcp_context {
                if let Some(l) = effective_lib {
                    rows.retain(|r| {
                        r.get("id").and_then(|v| v.as_str()).is_some_and(|id| {
                            l.id_to_idx
                                .get(id)
                                .is_some_and(|&idx| l.is_item_mcp_visible(idx))
                        })
                    });
                }
            }
            Ok(json!({"items": rows, "count": rows.len()}))
        }
        "missing.relink" => {
            require_store(def.name)?;
            crate::store_ops::missing_relink_managed(
                lib,
                effective_lib,
                kw["iid"].as_str().unwrap_or(""),
                kw["path"].as_str().unwrap_or(""),
                force,
            )
        }
        "snapshot.create" => {
            require_store(def.name)?;
            crate::store_ops::snapshot_create_managed(
                lib,
                effective_lib,
                kw.get("path").and_then(|v| v.as_str()).unwrap_or(""),
                force,
            )
        }
        "snapshot.list" => {
            require_store(def.name)?;
            crate::store_ops::snapshot_list_managed(
                lib,
                effective_lib,
                kw.get("dir").and_then(|v| v.as_str()),
            )
        }
        "snapshot.restore" => {
            require_store(def.name)?;
            crate::store_ops::snapshot_restore_managed(
                lib,
                effective_lib,
                kw["path"].as_str().unwrap_or(""),
                force,
            )
        }
        "undo" => {
            if is_store {
                crate::store_ops::undo_managed(lib, effective_lib, force).map(|(_res, val)| val)
            } else {
                undo(
                    lib,
                    kw["journal_path"].as_str().filter(|s| !s.is_empty()).map(Path::new),
                    jdir.as_deref(),
                    false,
                )
            }
        }
        "redo" => {
            require_store(def.name)?;
            crate::store_ops::redo_managed(lib, effective_lib, force).map(|(_res, val)| val)
        }
        "library.health_check" => {
            require_store(def.name)?;
            let verify_sha256 = kw
                .get("verify_sha256")
                .or_else(|| kw.get("verifySha256"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let sample_limit = kw
                .get("sample_limit")
                .or_else(|| kw.get("sampleLimit"))
                .and_then(|v| v.as_u64())
                .map(|n| n as usize);
            let after_asset_id = kw
                .get("after_asset_id")
                .or_else(|| kw.get("afterAssetId"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let max_bytes = kw
                .get("max_bytes")
                .or_else(|| kw.get("maxBytes"))
                .and_then(|v| v.as_u64());
            let opts = if verify_sha256 {
                Some(trove_store::BitRotCheckOptions {
                    verify_sha256: true,
                    sample_limit,
                    after_asset_id,
                    max_bytes,
                })
            } else {
                None
            };
            crate::store_ops::library_health_check_managed_ex(lib, effective_lib, opts.as_ref())
        }
        "library.compact" => {
            require_store(def.name)?;
            crate::store_ops::library_compact_managed(lib, effective_lib, force)
        }
        "xmp.sync" => {
            require_store(def.name)?;
            let dir = kw.get("direction").and_then(|v| v.as_str()).unwrap_or("both");
            let ids = str_list_opt(&kw, "ids");
            crate::store_ops::xmp_sync_managed(lib, effective_lib, dir, ids.as_deref(), force)
        }
        "conflict.inspect" => {
            require_store(def.name)?;
            crate::store_ops::conflict_inspect_managed(lib, effective_lib)
        }
        "conflict.resolve" => {
            require_store(def.name)?;
            crate::store_ops::conflict_resolve_managed(
                lib,
                effective_lib,
                kw["strategy"].as_str().unwrap_or(""),
                kw.get("conflict_file").and_then(|v| v.as_str()),
            )
        }
        "condition.filter" => {
            let conds = &kw["conditions"];
            validate_conditions(conds).map_err(|e| WriteError::BadRequest(format!("conditions 非法：{e}")))?;
            let owned;
            let l = match effective_lib {
                Some(existing) => existing,
                None => {
                    owned = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
                    &owned
                }
            };
            let lim_raw = kw["limit"].as_i64().unwrap_or(0);
            let lim = if lim_raw <= 0 { l.records.len().max(1) } else { lim_raw as usize };
            let off = kw["offset"].as_i64().unwrap_or(0).max(0) as usize;
            let (rows, total) = l.query(&QueryParams {
                folder: kw["folder"].as_str(),
                tag: kw["tag"].as_str(),
                ext: kw["ext"].as_str(),
                q: kw["q"].as_str(),
                sort: kw["sort"].as_str().unwrap_or("btime_desc"),
                offset: off,
                limit: Some(lim),
                include_deleted: kw["include_deleted"].as_bool().unwrap_or(false),
                conditions: Some(conds),
                mcp_context,
                ..Default::default()
            });
            let ids: Vec<String> = rows.iter().map(|m| m.id.clone()).collect();
            let items: Vec<Value> = rows.iter().map(|m| m.brief_value()).collect();
            let notes: Vec<String> = unsupported_properties(conds)
                .into_iter()
                .map(|p| format!("{p} 在库里没有对应数据，恒不匹配"))
                .collect();
            Ok(json!({"total": total, "count": items.len(), "ids": ids, "items": items, "notes": notes}))
        }
        "folder.list" => {
            let owned;
            let l = match effective_lib {
                Some(existing) => existing,
                None => {
                    owned = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
                    &owned
                }
            };
            if mcp_context {
                let vis = l.mcp_visible_flat_folders();
                return Ok(json!({"folders": vis, "count": vis.len()}));
            }
            Ok(json!({"folders": l.flat_folders, "count": l.flat_folders.len()}))
        }
        "tag.list" => {
            let rows = if let Some(l) = effective_lib {
                if mcp_context {
                    l.mcp_tags_summary().0
                } else {
                    l.tags_summary()
                }
            } else {
                library_tags(lib)?
            };
            Ok(json!({"tags": rows, "count": rows.len()}))
        }
        "dup.find" => {
            let mode = kw["mode"]
                .as_str()
                .unwrap_or("exact")
                .trim()
                .to_ascii_lowercase();
            let owned;
            let l = match effective_lib {
                Some(existing) => existing,
                None => {
                    owned = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
                    &owned
                }
            };
            let min_size = kw["min_size"].as_u64().unwrap_or(1024);
            if mode == "similar" {
                let th_raw = kw["threshold"]
                    .as_i64()
                    .unwrap_or(PHASH_DEFAULT_THRESHOLD as i64);
                if th_raw < 0 || th_raw > PHASH_MAX_THRESHOLD as i64 {
                    return Err(WriteError::BadRequest(format!(
                        "dup.find：threshold 必须是 0..={} 的整数（收到 {th_raw}）",
                        PHASH_MAX_THRESHOLD
                    )));
                }
                let rep = find_similar_duplicates_ex(l, th_raw as u32, min_size, None, mcp_context);
                return Ok(serde_json::to_value(rep).unwrap());
            }
            if mode != "exact" {
                return Err(WriteError::BadRequest(format!(
                    "dup.find：mode 只支持 exact / similar（收到 {mode:?}）"
                )));
            }
            let max_items = kw["max_items"].as_u64().map(|v| v as usize);
            let mut v =
                serde_json::to_value(find_duplicates_ex(l, min_size, max_items, mcp_context))
                    .unwrap();
            if let Some(o) = v.as_object_mut() {
                o.insert("mode".into(), json!("exact"));
            }
            Ok(v)
        }
        "dup.merge" => {
            let keep = kw["keep"].as_str().unwrap_or("");
            let ids = str_list_opt(&kw, "ids").unwrap_or_default();
            let merge_tags = kw.get("merge_tags").and_then(|v| v.as_bool()).unwrap_or(true);
            let merge_folders = kw.get("merge_folders").and_then(|v| v.as_bool()).unwrap_or(true);
            if is_store {
                crate::store_ops::merge_duplicates_managed_ex(
                    lib,
                    effective_lib,
                    keep,
                    &ids,
                    merge_tags,
                    merge_folders,
                    force,
                )
            } else {
                merge_duplicates_ex(
                    lib,
                    keep,
                    &ids,
                    merge_tags,
                    merge_folders,
                    jdir.as_deref(),
                    force,
                    emulate_backup,
                )
            }
        }
        "export.transform" => {
            let opts = crate::export::validate_options_v2(
                lib,
                kw["out_dir"].as_str().unwrap_or(""),
                str_list_opt(&kw, "ids").unwrap_or_default(),
                kw["format"].as_str().unwrap_or("original"),
                kw["max_size"].as_i64(),
                kw["quality"].as_i64(),
                kw["preserve_folders"].as_bool().unwrap_or(false),
                force,
                kw.get("strip_metadata").and_then(|v| v.as_bool()).unwrap_or(false),
                kw.get("color_profile").and_then(|v| v.as_str()),
                kw.get("keep_original_format_on_resize")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true),
                kw.get("filename_template")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
            )?
            .with_sequence(kw.get("sequence"))?;
            crate::export::execute_export_transform(lib, effective_lib, &opts, mcp_context)
        }
        "virtual.create" => crate::virtual_ops::virtual_create(lib, effective_lib, &kw),
        "virtual.update" => crate::virtual_ops::virtual_update(lib, effective_lib, &kw),
        "virtual.materialize" => crate::virtual_ops::virtual_materialize(lib, effective_lib, &kw),
        "compound.group" => crate::compound_ops::compound_group(lib, effective_lib, &kw),
        "compound.dissolve" => crate::compound_ops::compound_dissolve(lib, effective_lib, &kw),
        "compound.set_primary" => crate::compound_ops::compound_set_primary(lib, effective_lib, &kw),
        "compound.edit_members" => crate::compound_ops::compound_edit_members(lib, effective_lib, &kw),
        "compound.reconcile" => crate::compound_ops::compound_reconcile(lib, effective_lib, &kw),
        "asset.set_traits" => crate::compound_ops::asset_set_traits(lib, effective_lib, &kw),
        "asset.link" => crate::compound_ops::asset_link(lib, effective_lib, &kw),
        "archive.list" => crate::archive_ops::archive_list(lib, effective_lib, &kw),
        "archive.extract_entry" => crate::archive_ops::archive_extract_entry(lib, effective_lib, &kw),
        _ => Err(WriteError::NotFound(format!("未实现的 action：{}", def.name))),
    }
}
