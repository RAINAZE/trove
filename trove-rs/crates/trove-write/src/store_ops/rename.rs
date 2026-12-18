use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use trove_core::asset::clean_name;
use trove_core::platform::path_is_inside;
use trove_core::Library;
use trove_store::{managed_media_rel_path, AssetPatch, AssetRow, Store, StoreMode};
use crate::atomic::{WResult, WriteError};
use super::{map_store_err, with_locked_writable_store, with_managed_store};

pub fn rename_item_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    new_name: &str,
    force: bool,
) -> WResult<Value> {
    rename_item_store(lib, loaded_lib, iid, new_name, false, force)
}

fn compute_inplace_sibling_rel(
    store: &Store,
    row: &AssetRow,
    new_stem: &str,
) -> WResult<(String, PathBuf, PathBuf)> {
    let old_abs = store
        .resolve_asset_abs_path(&row.root_id, &row.rel_path)
        .map_err(map_store_err)?;
    let root_abs = store
        .in_place_roots()
        .map_err(map_store_err)?
        .into_iter()
        .find(|r| r.root_id == row.root_id)
        .map(|r| PathBuf::from(r.abs_path))
        .unwrap_or_else(|| store.root_dir().to_path_buf());
    let disk_ext = old_abs
        .extension()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| row.ext.clone());
    let new_fname = if disk_ext.is_empty() {
        new_stem.to_string()
    } else {
        format!("{new_stem}.{disk_ext}")
    };
    let old_rel = row.rel_path.trim_start_matches('/');
    let new_rel = match Path::new(old_rel)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
    {
        Some(parent) => format!(
            "{}/{new_fname}",
            parent.to_string_lossy().replace('\\', "/")
        ),
        None => new_fname,
    };
    let new_abs = store
        .resolve_asset_abs_path(&row.root_id, &new_rel)
        .map_err(map_store_err)?;
    if !path_is_inside(&new_abs, &root_abs) {
        return Err(WriteError::BadRequest(format!(
            "重命名目标越出原位库根目录：{new_rel}"
        )));
    }
    Ok((new_rel, old_abs, new_abs))
}

pub fn rename_item_store(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    new_name: &str,
    rename_disk: bool,
    force: bool,
) -> WResult<Value> {
    let nn = clean_name(new_name).map_err(WriteError::BadRequest)?;
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rows = store
            .load_assets_by_ids(&[iid.to_string()])
            .map_err(map_store_err)?;
        let Some(row) = rows.into_iter().next() else {
            return Err(WriteError::BadRequest(format!("条目不存在：{iid}")));
        };
        let is_inplace = store.mode() == StoreMode::InPlace;
        if row.name == nn && !(is_inplace && rename_disk) {
            return Err(WriteError::BadRequest("新旧名字相同，不需要改名".into()));
        }
        let old = row.name.clone();
        if is_inplace && !rename_disk {
            let rep = store
                .update_assets_batch(
                    &[AssetPatch {
                        asset_id: iid.to_string(),
                        name: Some(nn.clone()),
                        ..Default::default()
                    }],
                    &format!("重命名标题《{nn}》"),
                )
                .map_err(map_store_err)?;
            return Ok(json!({
                "id": iid,
                "old": old,
                "new": nn,
                "renameDisk": false,
                "diskRenamed": false,
                "journal": Value::Null,
                "touched": [],
                "history": rep.history,
            }));
        }
        let new_rel = if is_inplace {
            let (nr, old_abs, new_abs) = compute_inplace_sibling_rel(store, &row, &nn)?;
            let same_ci = old_abs.to_string_lossy().to_lowercase()
                == new_abs.to_string_lossy().to_lowercase();
            if old_abs == new_abs && row.name == nn {
                return Err(WriteError::BadRequest("新旧名字相同，不需要改名".into()));
            }
            if !same_ci && new_abs.exists() {
                return Err(WriteError::BadRequest(format!(
                    "目标磁盘文件已存在，取消重命名：{}",
                    new_abs.display()
                )));
            }
            nr
        } else {
            managed_media_rel_path(iid, &nn, &row.ext)
        };
        let rep = store
            .move_assets_batch(
                &[(iid.to_string(), new_rel.clone(), nn.clone())],
                &format!("重命名《{nn}》"),
            )
            .map_err(map_store_err)?;
        Ok(json!({
            "id": iid,
            "old": old,
            "new": nn,
            "renameDisk": is_inplace && rename_disk,
            "diskRenamed": true,
            "relPath": new_rel,
            "journal": Value::Null,
            "touched": [],
            "history": rep.history,
        }))
    })
}

pub fn rename_batch_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    pairs: &[(String, String)],
    force: bool,
) -> WResult<Value> {
    rename_batch_store(lib, loaded_lib, pairs, false, force)
}

/// Compute per-item `rename.batch` preview (before/after + conflict/validation status) on a
/// `ManagedV1` or `InPlace` library without mutating disk or SQLite.
pub fn preview_rename_batch_store(
    lib: &Path,
    loaded_lib: Option<&Library>,
    pairs: &[(String, String)],
    rename_disk: bool,
) -> WResult<(Vec<String>, Value)> {
    with_managed_store(lib, loaded_lib, |store| {
        let is_inplace = store.mode() == StoreMode::InPlace;
        let eff_rename_disk = is_inplace && rename_disk;
        let ids: Vec<String> = pairs.iter().map(|(id, _)| id.clone()).collect();
        let rows = if ids.is_empty() {
            Vec::new()
        } else {
            store.load_assets_by_ids(&ids).map_err(map_store_err)?
        };
        let by_id: HashMap<String, AssetRow> =
            rows.into_iter().map(|r| (r.id.clone(), r)).collect();

        let mut items_out: Vec<Value> = Vec::with_capacity(pairs.len());
        let mut failed: Vec<Value> = Vec::new();
        let mut lines: Vec<String> = Vec::new();
        let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
        let mut seen_targets: HashSet<String> = HashSet::new();
        let mut valid_cnt = 0usize;

        for (iid, raw_nn) in pairs {
            let old_name = by_id.get(iid).map(|r| r.name.clone()).unwrap_or_default();
            let ext = by_id.get(iid).map(|r| r.ext.clone()).unwrap_or_default();
            if !seen_iids.insert(iid.clone()) {
                let reason = "重复的条目 id".to_string();
                failed.push(json!({"id": iid, "reason": reason}));
                items_out.push(json!({
                    "id": iid,
                    "old": old_name,
                    "new": raw_nn,
                    "ext": ext,
                    "ok": false,
                    "changed": false,
                    "reason": reason,
                }));
                continue;
            }
            let nn = match trove_core::asset::clean_name_with_code(raw_nn) {
                Ok(n) => n,
                Err((code, e)) => {
                    failed.push(json!({"id": iid, "reason": e}));
                    items_out.push(json!({
                        "id": iid,
                        "old": old_name,
                        "new": raw_nn,
                        "ext": ext,
                        "ok": false,
                        "changed": false,
                        "reasonCode": code, "reason": e,
                    }));
                    continue;
                }
            };
            let Some(row) = by_id.get(iid) else {
                let reason = format!("条目不存在：{iid}");
                failed.push(json!({"id": iid, "reason": reason}));
                items_out.push(json!({
                    "id": iid,
                    "old": "",
                    "new": nn,
                    "ext": "",
                    "ok": false,
                    "changed": false,
                    "reason": reason,
                }));
                continue;
            };
            if row.name == nn && !eff_rename_disk {
                let reason = "新旧名字相同，不需要改名".to_string();
                failed.push(json!({"id": iid, "reason": reason}));
                items_out.push(json!({
                    "id": iid,
                    "old": row.name,
                    "new": nn,
                    "ext": row.ext,
                    "ok": false,
                    "changed": false,
                    "unchanged": true,
                    "reason": reason,
                }));
                continue;
            }
            if eff_rename_disk {
                match compute_inplace_sibling_rel(store, row, &nn) {
                    Ok((nr, old_abs, new_abs)) => {
                        let norm_new = new_abs.to_string_lossy().to_lowercase();
                        let same_ci = old_abs.to_string_lossy().to_lowercase() == norm_new;
                        if old_abs == new_abs && row.name == nn {
                            let reason = "新旧名字相同，不需要改名".to_string();
                            failed.push(json!({"id": iid, "reason": reason}));
                            items_out.push(json!({
                                "id": iid,
                                "old": row.name,
                                "new": nn,
                                "ext": row.ext,
                                "ok": false,
                                "changed": false,
                                "unchanged": true,
                                "reason": reason,
                            }));
                            continue;
                        }
                        if (!same_ci && new_abs.exists()) || !seen_targets.insert(norm_new) {
                            let reason = format!("目标磁盘文件已存在或冲突：{nr}");
                            failed.push(json!({"id": iid, "reason": reason}));
                            items_out.push(json!({
                                "id": iid,
                                "old": row.name,
                                "new": nn,
                                "ext": row.ext,
                                "ok": false,
                                "changed": true,
                                "reasonCode": "disk_collision", "reason": reason,
                            }));
                            continue;
                        }
                    }
                    Err(e) => {
                        let reason = e.to_string();
                        failed.push(json!({"id": iid, "reason": reason}));
                        items_out.push(json!({
                            "id": iid,
                            "old": row.name,
                            "new": nn,
                            "ext": row.ext,
                            "ok": false,
                            "changed": row.name != nn,
                            "reason": reason,
                        }));
                        continue;
                    }
                }
            }
            valid_cnt += 1;
            if lines.len() < 20 {
                lines.push(format!("{iid}: 《{}》→《{nn}》", row.name));
            }
            items_out.push(json!({
                "id": iid,
                "old": row.name,
                "new": nn,
                "ext": row.ext,
                "ok": true,
                "changed": true,
                "reason": Value::Null,
            }));
        }

        let mode_note = if is_inplace && !rename_disk {
            "（仅改显示标题，不改磁盘文件名）"
        } else if eff_rename_disk {
            "（同步重命名磁盘文件）"
        } else {
            ""
        };
        lines.insert(
            0,
            format!(
                "批量重命名预览{mode_note}：有效 {valid_cnt} 条，跳过/冲突 {} 条",
                failed.len()
            ),
        );
        let extra = json!({
            "renamed": valid_cnt,
            "valid": valid_cnt,
            "renameDisk": eff_rename_disk,
            "items": items_out,
            "failed": failed,
        });
        Ok((lines, extra))
    })
}

pub fn rename_batch_store(
    lib: &Path,
    loaded_lib: Option<&Library>,
    pairs: &[(String, String)],
    rename_disk: bool,
    force: bool,
) -> WResult<Value> {
    if pairs.is_empty() {
        return Ok(json!({
            "renamed": 0,
            "failed": [],
            "touched": [],
            "items": [],
            "journal": Value::Null,
        }));
    }

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let is_inplace = store.mode() == StoreMode::InPlace;
        let ids: Vec<String> = pairs.iter().map(|(id, _)| id.clone()).collect();
        let rows = store.load_assets_by_ids(&ids).map_err(map_store_err)?;
        let by_id: HashMap<String, AssetRow> =
            rows.into_iter().map(|r| (r.id.clone(), r)).collect();

        if is_inplace && !rename_disk {
            let mut patches: Vec<AssetPatch> = Vec::new();
            let mut items_out: Vec<Value> = Vec::new();
            let mut failed: Vec<Value> = Vec::new();
            let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
            for (iid, raw_nn) in pairs {
                if !seen_iids.insert(iid.clone()) {
                    failed.push(json!({"id": iid, "reason": "重复的条目 id"}));
                    continue;
                }
                let nn = match clean_name(raw_nn) {
                    Ok(n) => n,
                    Err(e) => {
                        failed.push(json!({"id": iid, "reason": e}));
                        continue;
                    }
                };
                let Some(row) = by_id.get(iid) else {
                    failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
                    continue;
                };
                if row.name == nn {
                    failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
                    continue;
                }
                patches.push(AssetPatch {
                    asset_id: iid.clone(),
                    name: Some(nn.clone()),
                    ..Default::default()
                });
                items_out.push(json!({"id": iid, "old": row.name, "new": nn, "ext": row.ext}));
            }
            if patches.is_empty() {
                return Ok(json!({
                    "renamed": 0,
                    "renameDisk": false,
                    "diskRenamed": false,
                    "failed": failed,
                    "touched": [],
                    "items": [],
                    "journal": Value::Null,
                }));
            }
            let rep = store
                .update_assets_batch(&patches, &format!("批量重命名标题 ({})", patches.len()))
                .map_err(map_store_err)?;
            return Ok(json!({
                "renamed": items_out.len(),
                "renameDisk": false,
                "diskRenamed": false,
                "failed": failed,
                "touched": [],
                "items": items_out,
                "journal": Value::Null,
                "history": rep.history,
            }));
        }

        let mut moves: Vec<(String, String, String)> = Vec::new();
        let mut items_out: Vec<Value> = Vec::new();
        let mut failed: Vec<Value> = Vec::new();
        let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
        let mut seen_targets: HashSet<String> = HashSet::new();

        for (iid, raw_nn) in pairs {
            if !seen_iids.insert(iid.clone()) {
                failed.push(json!({"id": iid, "reason": "重复的条目 id"}));
                continue;
            }
            let nn = match clean_name(raw_nn) {
                Ok(n) => n,
                Err(e) => {
                    failed.push(json!({"id": iid, "reason": e}));
                    continue;
                }
            };
            let Some(row) = by_id.get(iid) else {
                failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
                continue;
            };
            if row.name == nn && !(is_inplace && rename_disk) {
                failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
                continue;
            }
            let new_rel = if is_inplace {
                match compute_inplace_sibling_rel(store, row, &nn) {
                    Ok((nr, old_abs, new_abs)) => {
                        let norm_new = new_abs.to_string_lossy().to_lowercase();
                        let same_ci = old_abs.to_string_lossy().to_lowercase() == norm_new;
                        if old_abs == new_abs && row.name == nn {
                            failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
                            continue;
                        }
                        if (!same_ci && new_abs.exists()) || !seen_targets.insert(norm_new) {
                            failed.push(json!({"id": iid, "reason": format!("目标磁盘文件已存在或冲突：{nr}")}));
                            continue;
                        }
                        nr
                    }
                    Err(e) => {
                        failed.push(json!({"id": iid, "reason": e.to_string()}));
                        continue;
                    }
                }
            } else {
                managed_media_rel_path(iid, &nn, &row.ext)
            };
            moves.push((iid.clone(), new_rel, nn.clone()));
            items_out.push(json!({"id": iid, "old": row.name, "new": nn, "ext": row.ext}));
        }

        if moves.is_empty() {
            return Ok(json!({
                "renamed": 0,
                "renameDisk": is_inplace && rename_disk,
                "diskRenamed": false,
                "failed": failed,
                "touched": [],
                "items": [],
                "journal": Value::Null,
            }));
        }

        let rep = store
            .move_assets_batch(&moves, &format!("批量重命名 ({})", moves.len()))
            .map_err(map_store_err)?;
        Ok(json!({
            "renamed": items_out.len(),
            "renameDisk": is_inplace && rename_disk,
            "diskRenamed": true,
            "failed": failed,
            "touched": [],
            "items": items_out,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}
