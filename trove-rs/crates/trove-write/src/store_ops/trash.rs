use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use trove_core::platform::state_dir_default;
use trove_core::Library;
use trove_store::{AssetPatch, StoreMode};
use crate::atomic::{atomic_write_json, now_ms, ts_name, WResult, WriteError};
use super::{map_store_err, with_locked_writable_store, clean_nonempty_unique_ids, with_managed_store};

pub fn list_trash_managed(lib: &Path, loaded_lib: Option<&Library>) -> Vec<Value> {
    let res = with_managed_store(lib, loaded_lib, |store| {
        let raw_rows = store.trash_entries().map_err(map_store_err)?;
        let fallback_root = if store.mode() == StoreMode::InPlace {
            store.root_dir().to_path_buf()
        } else {
            store.root_dir().join("media")
        };
        let mut out = Vec::with_capacity(raw_rows.len());
        for trove_store::TrashEntry {
            id, name, ext, size_bytes: size, deleted_at_ms: del_ts, root_id, rel_path: rel,
        } in raw_rows {
            let abs = store
                .resolve_asset_abs_path(&root_id, &rel)
                .unwrap_or_else(|_| fallback_root.join(rel.trim_start_matches('/')));
            let dir = abs
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| fallback_root.clone());
            out.push(json!({
                "id": id,
                "name": name,
                "ext": ext,
                "size": size,
                "deletedTime": del_ts.unwrap_or(0),
                "dir": dir.to_string_lossy().into_owned(),
            }));
        }
        Ok(out)
    });
    res.unwrap_or_default()
}

pub fn trash_empty_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: Option<&[String]>,
    force: bool,
) -> WResult<Value> {
    trash_empty_managed_with_jdir(lib, loaded_lib, ids, None, force)
}

pub fn trash_empty_managed_with_jdir(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, lib| {
        if store.mode() == StoreMode::InPlace {
            return Err(WriteError::Refused(
                "原位模式禁止执行 trash.empty：物理文件只能由原生层调系统废纸篓后回调移除索引记录".into(),
            ));
        }
        let selected = ids.map(|ids| ids.iter().collect::<HashSet<_>>());
        let mut target_ids = store.trash_ids().map_err(map_store_err)?;
        if let Some(selected) = selected {
            target_ids.retain(|id| selected.contains(id));
        }
        if target_ids.is_empty() {
            return Ok(json!({
                "removed": 0,
                "ids": [],
                "quarantine": Value::Null,
                "journal": Value::Null,
                "manifest": Value::Null,
                "notes": ["回收站里没有匹配的条目"],
            }));
        }
        let stamp = ts_name();
        let lib_id = store.library_id().to_string();
        let qbase = journal_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| state_dir_default(None).join("m2-journal"));
        let qdir = qbase.join("trash").join(&lib_id).join(&stamp);
        let (removed, rep) = store
            .quarantine_delete_assets(&target_ids, &qdir, &format!("清空回收站 ({})", target_ids.len()))
            .map_err(map_store_err)?;
        let tombs: Vec<(&str, &str)> = removed.iter().map(|id| ("asset", id.as_str())).collect();
        let _ = store.record_sync_tombstones(&tombs, now_ms());

        let manifest_path = qdir.join("manifest.json");
        atomic_write_json(
            &json!({
                "time": stamp,
                "library": lib.to_string_lossy().into_owned(),
                "library_key": lib_id,
                "count": removed.len(),
                "ids": removed,
            }),
            &manifest_path,
        )?;
        Ok(json!({
            "removed": removed.len(),
            "ids": removed,
            "quarantine": qdir.to_string_lossy().into_owned(),
            "journal": Value::Null,
            "manifest": manifest_path.to_string_lossy().into_owned(),
            "notes": [],
            "history": rep.history,
        }))
    })
}

pub fn trash_move_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    let clean = clean_nonempty_unique_ids(ids);
    if clean.is_empty() {
        return Err(WriteError::BadRequest("trash.move：至少需要一个条目 id".into()));
    }
    let now = now_ms();
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rows = store.load_assets_by_ids(&clean).map_err(map_store_err)?;
        let existing: HashSet<String> = rows.into_iter().map(|r| r.id).collect();
        let mut patches = Vec::new();
        let mut notes = Vec::new();
        for id in &clean {
            if !existing.contains(id) {
                notes.push(format!("条目不存在，跳过：{id}"));
                continue;
            }
            patches.push(AssetPatch {
                asset_id: id.clone(),
                is_deleted: Some(true),
                deleted_at_ms: Some(Some(now)),
                ..Default::default()
            });
        }
        if patches.is_empty() {
            return Err(WriteError::BadRequest("未找到可移入回收站的条目".into()));
        }
        let is_inplace = store.mode() == StoreMode::InPlace;
        let label = if is_inplace {
            format!("从 Trove 索引隐藏 ({})", patches.len())
        } else {
            format!("移至回收站 ({})", patches.len())
        };
        let rep = store
            .update_assets_batch(&patches, &label)
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "hiddenOnly": is_inplace,
            "mode": store.mode().as_str(),
            "notes": notes,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

pub fn trash_restore_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    let clean = clean_nonempty_unique_ids(ids);
    if clean.is_empty() {
        return Err(WriteError::BadRequest("trash.restore：至少需要一个条目 id".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rows = store.load_assets_by_ids(&clean).map_err(map_store_err)?;
        let existing: HashSet<String> = rows.into_iter().map(|r| r.id).collect();
        let mut patches = Vec::new();
        let mut notes = Vec::new();
        for id in &clean {
            if !existing.contains(id) {
                notes.push(format!("条目不存在，跳过：{id}"));
                continue;
            }
            patches.push(AssetPatch {
                asset_id: id.clone(),
                is_deleted: Some(false),
                deleted_at_ms: Some(None),
                ..Default::default()
            });
        }
        if patches.is_empty() {
            return Err(WriteError::BadRequest("未找到可恢复的条目".into()));
        }
        let is_inplace = store.mode() == StoreMode::InPlace;
        let label = if is_inplace {
            format!("从隐藏列表恢复 ({})", patches.len())
        } else {
            format!("从回收站恢复 ({})", patches.len())
        };
        let rep = store
            .update_assets_batch(&patches, &label)
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "mode": store.mode().as_str(),
            "notes": notes,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

pub fn trash_remove_catalog_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    let clean = clean_nonempty_unique_ids(ids);
    if clean.is_empty() {
        return Err(WriteError::BadRequest("trash.remove_catalog：至少需要一个条目 id".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .remove_assets_from_catalog(&clean, &format!("移除索引记录 ({})", clean.len()))
            .map_err(map_store_err)?;
        let tombs: Vec<(&str, &str)> = rep
            .touched_asset_ids
            .iter()
            .map(|id| ("asset", id.as_str()))
            .collect();
        let _ = store.record_sync_tombstones(&tombs, now_ms());
        Ok(json!({
            "removed": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}
