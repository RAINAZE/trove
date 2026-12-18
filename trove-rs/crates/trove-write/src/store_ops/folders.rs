use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use trove_conditions::validate_conditions;
use trove_core::Library;
use trove_store::{FolderCreate, FolderPatch, FolderPrivacyUpdate, SmartFolderRow, Store, WorkflowMutation};
use crate::atomic::{new_id, now_ms, WResult, WriteError};
use crate::folder::FOLDER_ORDER_BY;
use super::{map_store_err, with_locked_writable_store, store_op_result};

fn ensure_virtual_folder(store: &Store, fid: &str, op_name: &str, recursive: bool) -> WResult<()> {
    if let Some((id, name)) = store.physical_folder_in_scope(fid, recursive).map_err(map_store_err)? {
        if id != fid {
            return Err(WriteError::Refused(format!(
                "原位模式下禁止递归删除包含物理磁盘目录的子树（{name} / {id}）"
            )));
        }
        return Err(WriteError::Refused(format!(
            "原位模式下禁止对物理磁盘目录执行 {op_name}（{fid}）：请直接在 Finder 中修改磁盘目录，Trove 将自动对账同步"
        )));
    }
    Ok(())
}

// ============================================================================
// Folder Operations
// ============================================================================

pub fn folder_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    parent_id: Option<&str>,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim().to_string();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("文件夹名不能为空".into()));
    }
    let pid = parent_id.map(str::trim).filter(|s| !s.is_empty());

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        if let Some(p) = pid {
            if !meta.folders.iter().any(|f| f.id == p) {
                return Err(WriteError::BadRequest(format!("父文件夹不存在：{p}")));
            }
        }
        let used: HashSet<String> = meta.folders.iter().map(|f| f.id.clone()).collect();
        let next_ord = meta
            .folders
            .iter()
            .filter(|f| f.parent_id.as_deref() == pid)
            .map(|f| f.sort_order)
            .max()
            .map(|m| m + 1)
            .unwrap_or(0);
        let nid = new_id(&used);
        let fc = FolderCreate {
            id: nid.clone(),
            parent_id: pid.map(str::to_string),
            name: nm.clone(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "virtual".to_string(),
            fs_rel_dir: None,
            sort_order: next_ord,
            order_by: "GLOBAL".to_string(),
            sort_increase: true,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        };
        let rep = store
            .create_folders_batch(&[fc], &format!("新建文件夹《{nm}》"))
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": nid, "name": nm, "parent": pid}),
            rep.history,
        ))
    })
}

pub fn folder_rename_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    name: &str,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim().to_string();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("文件夹名不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        ensure_virtual_folder(store, fid, "folder.rename", false)?;
        let (prev, rep) = store
            .update_folder(
                fid,
                &FolderPatch {
                    name: Some(nm.clone()),
                    ..Default::default()
                },
                &format!("重命名文件夹《{nm}》"),
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": fid, "old": prev.name, "name": nm}),
            rep.history,
        ))
    })
}

pub fn folder_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    recursive: bool,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        ensure_virtual_folder(store, fid, "folder.delete", recursive)?;
        let (name, stripped, rep) = store
            .delete_folder_tree(fid, recursive, "删除文件夹")
            .map_err(map_store_err)?;
        let tombs: Vec<(&str, &str)> = rep
            .touched_folder_ids
            .iter()
            .map(|id| ("folder", id.as_str()))
            .collect();
        let _ = store.record_sync_tombstones(&tombs, now_ms());
        Ok(store_op_result(
            rep.touched_asset_ids.len(),
            rep.touched_asset_ids,
            json!({"id": fid, "name": name, "items_unfiled": stripped}),
            rep.history,
        ))
    })
}

pub fn folder_move_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    parent_id: Option<&str>,
    index: Option<i64>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        ensure_virtual_folder(store, fid, "folder.move", false)?;
        let (pos, rep) = store
            .move_folder(fid, parent_id, index, "移动文件夹")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": fid, "parent": parent_id, "index": pos}),
            rep.history,
        ))
    })
}

pub fn folder_sort_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    parent_id: Option<&str>,
    order: &[String],
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let (before, after, rep) = store
            .sort_folders(parent_id, order, "排序文件夹")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"before": before, "after": after}),
            rep.history,
        ))
    })
}

pub fn folder_set_order_by_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    order_by: &str,
    sort_increase: bool,
    force: bool,
) -> WResult<Value> {
    if !FOLDER_ORDER_BY.contains(&order_by) {
        return Err(WriteError::BadRequest(format!(
            "orderBy 只能是 {:?}",
            FOLDER_ORDER_BY
        )));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let (_, rep) = store
            .update_folder(
                fid,
                &FolderPatch {
                    order_by: Some(order_by.to_string()),
                    sort_increase: Some(sort_increase),
                    ..Default::default()
                },
                "设置文件夹排序",
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": fid, "orderBy": order_by, "sortIncrease": sort_increase}),
            rep.history,
        ))
    })
}

pub fn folder_set_privacy_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    ai_indexing_allowed: Option<bool>,
    mcp_visible: Option<bool>,
    cloud_ai_allowed: Option<bool>,
    force: bool,
) -> WResult<Value> {
    if fid.trim().is_empty() {
        return Err(WriteError::BadRequest("文件夹 id 不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(existing) = meta.folders.into_iter().find(|f| f.id == fid) else {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        };
        let next = FolderPrivacyUpdate {
            ai_indexing_allowed: ai_indexing_allowed.unwrap_or(existing.ai_indexing_allowed),
            mcp_visible: mcp_visible.unwrap_or(existing.mcp_visible),
            cloud_ai_allowed: cloud_ai_allowed.unwrap_or(existing.cloud_ai_allowed),
        };
        let rep = store
            .set_folder_privacy(fid, next, &format!("更新隐私边界《{}》", existing.name))
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({
                "id": fid,
                "name": existing.name,
                "aiIndexingAllowed": next.ai_indexing_allowed,
                "mcpVisible": next.mcp_visible,
                "cloudAiAllowed": next.cloud_ai_allowed,
            }),
            rep.history,
        ))
    })
}

// ============================================================================
// Smart Folder Operations
// ============================================================================

pub fn smartfolder_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    conditions: &Value,
    icon: &str,
    icon_color: &str,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("智能文件夹名不能为空".into()));
    }
    if nm.chars().count() > 60 {
        return Err(WriteError::BadRequest("智能文件夹名不能超过 60 字".into()));
    }
    let empty_arr = conditions.as_array().is_some_and(|a| a.is_empty()) || conditions.is_null();
    if empty_arr {
        return Err(WriteError::BadRequest("至少要有一个条件".into()));
    }
    validate_conditions(conditions)
        .map_err(|e| WriteError::BadRequest(format!("智能文件夹条件非法：{e}")))?;
    let cond_arr = if conditions.is_object() {
        json!([conditions])
    } else {
        conditions.clone()
    };
    let count = cond_arr.as_array().map(|a| a.len()).unwrap_or(0);

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let used: HashSet<String> = meta.smart_folders.iter().map(|s| s.id.clone()).collect();
        let sid = new_id(&used);
        let row = SmartFolderRow {
            id: sid.clone(),
            parent_id: None,
            name: nm.to_string(),
            icon: icon.to_string(),
            icon_color: icon_color.to_string(),
            description: String::new(),
            conditions_json: serde_json::to_string(&cond_arr)
                .map_err(|e| WriteError::Io(e.to_string()))?,
            sort_order: meta.smart_folders.len() as i64,
            updated_at_ms: now_ms(),
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::UpsertSmartFolder(row),
                &format!("新建智能文件夹《{nm}》"),
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": sid, "name": nm, "count": count}),
            rep.history,
        ))
    })
}

pub fn smartfolder_update_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    sfid: &str,
    patch: &Value,
    force: bool,
) -> WResult<Value> {
    let pobj = patch.as_object().cloned().unwrap_or_default();
    if let Some(nv) = pobj.get("name").and_then(|v| v.as_str()) {
        let t = nv.trim();
        if t.is_empty() || t.chars().count() > 60 {
            return Err(WriteError::BadRequest("智能文件夹名非法".into()));
        }
    }
    if let Some(cv) = pobj.get("conditions").filter(|v| !v.is_null()) {
        validate_conditions(cv)
            .map_err(|e| WriteError::BadRequest(format!("智能文件夹条件非法：{e}")))?;
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(mut row) = meta.smart_folders.into_iter().find(|s| s.id == sfid) else {
            return Err(WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")));
        };
        if let Some(v) = pobj.get("name").and_then(|x| x.as_str()) {
            row.name = v.trim().to_string();
        }
        if let Some(v) = pobj.get("icon").and_then(|x| x.as_str()) {
            row.icon = v.to_string();
        }
        if let Some(v) = pobj
            .get("iconColor")
            .or_else(|| pobj.get("icon_color"))
            .and_then(|x| x.as_str())
        {
            row.icon_color = v.to_string();
        }
        if let Some(v) = pobj.get("description").and_then(|x| x.as_str()) {
            row.description = v.to_string();
        }
        if let Some(v) = pobj.get("conditions").filter(|x| !x.is_null()) {
            let arr = if v.is_object() { json!([v]) } else { v.clone() };
            row.conditions_json =
                serde_json::to_string(&arr).map_err(|e| WriteError::Io(e.to_string()))?;
        }
        row.updated_at_ms = now_ms();
        let name = row.name.clone();
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertSmartFolder(row), "更新智能文件夹")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": sfid, "name": name}),
            rep.history,
        ))
    })
}

pub fn smartfolder_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    sfid: &str,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(found) = meta.smart_folders.into_iter().find(|s| s.id == sfid) else {
            return Err(WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")));
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::DeleteSmartFolder {
                    id: sfid.to_string(),
                },
                "删除智能文件夹",
            )
            .map_err(map_store_err)?;
        let _ = store.record_sync_tombstones(&[("smart_folder", sfid)], now_ms());
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": sfid, "name": found.name}),
            rep.history,
        ))
    })
}
