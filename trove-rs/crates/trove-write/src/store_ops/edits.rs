use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use trove_core::asset::clean_name;
use trove_core::Library;
use trove_store::{AssetPatch, MutationReport, Store, StoreMode, UndoRedoResult};
use crate::atomic::{now_ms, WResult, WriteError};
use crate::item_update::{as_str_list, merged_str_list as merged_spec_str_list, want_bool};
use super::{map_store_err, with_locked_writable_store};

fn describe_spec_label(spec: &Map<String, Value>, count: usize) -> String {
    if let Some(dv) = spec
        .get("isDeleted")
        .or_else(|| spec.get("is_deleted"))
        .filter(|v| !v.is_null())
    {
        return if want_bool(dv) {
            format!("移至回收站 ({count})")
        } else {
            format!("从回收站恢复 ({count})")
        };
    }
    if spec.get("name").is_some_and(|v| !v.is_null()) {
        return format!("重命名标题 ({count})");
    }
    if let Some(sv) = spec.get("star").and_then(|v| v.as_i64()) {
        return format!("设为 ★{sv} ({count})");
    }
    if spec.contains_key("addTags")
        || spec.contains_key("removeTags")
        || spec.contains_key("tags_add")
        || spec.contains_key("tags_remove")
        || spec.contains_key("tags")
    {
        return format!("更新标签 ({count})");
    }
    if spec.contains_key("addFolders")
        || spec.contains_key("removeFolders")
        || spec.contains_key("folders_add")
        || spec.contains_key("folders_remove")
        || spec.contains_key("folders")
    {
        return format!("归档到文件夹 ({count})");
    }
    if spec.contains_key("annotation") {
        return format!("更新注释 ({count})");
    }
    if spec.contains_key("url") {
        return format!("更新链接 ({count})");
    }
    format!("更新 {count} 个素材")
}

/// Apply an `item.update` spec map to `ids` on a `ManagedV1` / `InPlace` library in ONE ACID SQLite transaction.
pub fn update_items_from_spec_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    spec: &Map<String, Value>,
    label_override: Option<&str>,
    force: bool,
) -> WResult<(Option<MutationReport>, Value)> {
    if ids.is_empty() {
        return Ok((
            None,
            json!({"updated": 0, "ids": [], "touched": [], "skipped": 0}),
        ));
    }

    // Pre-validate spec values once for the entire batch.
    let want_name: Option<String> = if let Some(nv) = spec.get("name").filter(|v| !v.is_null()) {
        let raw_s = nv
            .as_str()
            .ok_or_else(|| WriteError::BadRequest("name 必须是字符串".into()))?;
        Some(clean_name(raw_s).map_err(WriteError::BadRequest)?)
    } else {
        None
    };

    let want_star: Option<i64> = if let Some(sv) = spec.get("star").filter(|v| !v.is_null()) {
        let v = sv
            .as_i64()
            .or_else(|| sv.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
            .ok_or_else(|| WriteError::BadRequest("star 必须是整数 0..5".into()))?;
        if !(0..=5).contains(&v) {
            return Err(WriteError::BadRequest("star 必须在 0..5".into()));
        }
        Some(v)
    } else {
        None
    };

    let want_triage: Option<i64> = if let Some(tv) = spec.get("triage").filter(|v| !v.is_null()) {
        let v = if let Some(n) = tv.as_i64() {
            if !(0..=2).contains(&n) {
                return Err(WriteError::BadRequest(
                    "triage 必须是 0..2 或 \"none\"/\"pick\"/\"reject\"".into(),
                ));
            }
            n
        } else if let Some(s) = tv.as_str() {
            match s.trim().to_ascii_lowercase().as_str() {
                "none" | "unflagged" | "0" => 0,
                "pick" | "picked" | "1" => 1,
                "reject" | "rejected" | "2" => 2,
                _ => {
                    return Err(WriteError::BadRequest(
                        "triage 必须是 \"none\" / \"pick\" / \"reject\" 或整数 0..2".into(),
                    ))
                }
            }
        } else {
            return Err(WriteError::BadRequest(
                "triage 必须是 \"none\" / \"pick\" / \"reject\" 或整数 0..2".into(),
            ));
        };
        Some(v)
    } else {
        None
    };

    let want_ann: Option<String> = if let Some(av) = spec.get("annotation") {
        if av.is_null() {
            Some(String::new())
        } else {
            Some(
                av.as_str()
                    .ok_or_else(|| WriteError::BadRequest("annotation 只能是字符串或 null".into()))?
                    .to_string(),
            )
        }
    } else {
        None
    };

    let want_url: Option<String> = if let Some(uv) = spec.get("url") {
        if uv.is_null() {
            Some(String::new())
        } else {
            Some(
                uv.as_str()
                    .ok_or_else(|| WriteError::BadRequest("url 只能是字符串或 null".into()))?
                    .to_string(),
            )
        }
    } else {
        None
    };

    let want_deleted: Option<bool> = spec
        .get("isDeleted")
        .or_else(|| spec.get("is_deleted"))
        .filter(|v| !v.is_null())
        .map(want_bool);
    let now = now_ms();

    let replace_tags: Option<Vec<String>> =
        if let Some(tv) = spec.get("tags").filter(|v| !v.is_null()) {
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            for t in as_str_list(Some(tv)) {
                let s = t.trim();
                if !s.is_empty() && seen.insert(s.to_lowercase()) {
                    out.push(s.to_string());
                }
            }
            Some(out)
        } else {
            None
        };
    let add_tags = merged_spec_str_list(spec, "addTags", "tags_add");
    let remove_tags = merged_spec_str_list(spec, "removeTags", "tags_remove");
    let delta_tags = replace_tags.is_none() && (!add_tags.is_empty() || !remove_tags.is_empty());

    let add_folders = merged_spec_str_list(spec, "addFolders", "folders_add");
    let remove_folders = merged_spec_str_list(spec, "removeFolders", "folders_remove");
    let replace_folders: Option<Vec<String>> =
        if let Some(fv) = spec.get("folders").filter(|v| !v.is_null()) {
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            for f in as_str_list(Some(fv)) {
                let s = f.trim();
                if !s.is_empty() && seen.insert(s.to_string()) {
                    out.push(s.to_string());
                }
            }
            Some(out)
        } else {
            None
        };
    let delta_folders =
        replace_folders.is_none() && (!add_folders.is_empty() || !remove_folders.is_empty());

    let mut skipped = 0usize;
    let mut patches: Vec<AssetPatch> = Vec::with_capacity(ids.len());

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        // P0 safety guard: NEVER allow adding virtual folder mappings to In-Place physical `source="fs"` folders.
        let fs_folders_map: HashMap<String, String> =
            if replace_folders.is_some() || !add_folders.is_empty() {
                if let Some(l) = loaded_lib {
                    l.flat_folders
                        .iter()
                        .filter(|f| f.source == "fs")
                        .map(|f| (f.id.clone(), f.name.clone()))
                        .collect()
                } else {
                    store
                        .load_meta_snapshot()
                        .map_err(map_store_err)?
                        .folders
                        .into_iter()
                        .filter(|f| f.source == "fs")
                        .map(|f| (f.id, f.name))
                        .collect()
                }
            } else {
                HashMap::new()
            };
        if !fs_folders_map.is_empty() {
            for fid in &add_folders {
                if let Some(fname) = fs_folders_map.get(fid) {
                    return Err(WriteError::Refused(format!(
                        "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                    )));
                }
            }
        }

        // If loaded_lib is absent and we need current tags/folders/fields, load deltas once.
        let fallback_deltas: HashMap<String, trove_store::AssetDeltaProjection> =
            if loaded_lib.is_none() {
                let (present, _) = store.load_asset_deltas_by_ids(ids).map_err(map_store_err)?;
                present.into_iter().map(|d| (d.asset.id.clone(), d)).collect()
            } else {
                HashMap::new()
            };

        let mut seen = HashSet::with_capacity(ids.len());
        for iid in ids {
            if !seen.insert(iid.as_str()) {
                continue;
            }
            let (cur_name, cur_star, cur_triage, cur_ann, cur_url, cur_del, cur_tags, cur_folders): (
                &str,
                i64,
                i64,
                &str,
                &str,
                bool,
                &[String],
                &[String],
            ) = if let Some(l) = loaded_lib {
                let Some(&idx) = l.id_to_idx.get(iid) else {
                    skipped += 1;
                    continue;
                };
                let rec = &l.records[idx];
                (
                    rec.name.as_str(),
                    rec.star.unwrap_or(0),
                    rec.triage as i64,
                    rec.annotation.as_str(),
                    rec.url.as_str(),
                    rec.is_deleted,
                    &rec.tags,
                    &rec.folders,
                )
            } else if let Some(d) = fallback_deltas.get(iid) {
                (
                    d.asset.name.as_str(),
                    d.asset.star,
                    d.asset.triage,
                    d.asset.annotation.as_str(),
                    d.asset.url.as_str(),
                    d.asset.is_deleted,
                    &d.tags,
                    &d.folder_ids,
                )
            } else {
                skipped += 1;
                continue;
            };

            let mut patch = AssetPatch {
                asset_id: iid.clone(),
                ..Default::default()
            };
            let mut changed = false;

            if let Some(ref nn) = want_name {
                if cur_name != nn.as_str() {
                    patch.name = Some(nn.clone());
                    changed = true;
                }
            }
            if let Some(s) = want_star {
                if cur_star != s {
                    patch.star = Some(s);
                    changed = true;
                }
            }
            if let Some(t) = want_triage {
                if cur_triage != t {
                    patch.triage = Some(t);
                    changed = true;
                }
            }
            if let Some(ref a) = want_ann {
                if cur_ann != a.as_str() {
                    patch.annotation = Some(a.clone());
                    changed = true;
                }
            }
            if let Some(ref u) = want_url {
                if cur_url != u.as_str() {
                    patch.url = Some(u.clone());
                    changed = true;
                }
            }
            if let Some(d) = want_deleted {
                if cur_del != d {
                    patch.is_deleted = Some(d);
                    patch.deleted_at_ms = Some(if d { Some(now) } else { None });
                    changed = true;
                }
            }
            if let Some(ref rt) = replace_tags {
                if cur_tags != rt.as_slice() {
                    patch.tags = Some(rt.clone());
                    changed = true;
                }
            } else if delta_tags {
                let mut next = cur_tags.to_vec();
                for rem in &remove_tags {
                    let rem_low = rem.to_lowercase();
                    next.retain(|x| x.trim().to_lowercase() != rem_low);
                }
                for add in &add_tags {
                    let add_low = add.to_lowercase();
                    if !next.iter().any(|x| x.trim().to_lowercase() == add_low) {
                        next.push(add.clone());
                    }
                }
                if next.as_slice() != cur_tags {
                    patch.tags = Some(next);
                    changed = true;
                }
            }
            if let Some(ref rf) = replace_folders {
                if !fs_folders_map.is_empty() {
                    for fid in rf {
                        if let Some(fname) = fs_folders_map.get(fid) {
                            if !cur_folders.iter().any(|c| c == fid) {
                                return Err(WriteError::Refused(format!(
                                    "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                                )));
                            }
                        }
                    }
                }
                if cur_folders != rf.as_slice() {
                    patch.folder_ids = Some(rf.clone());
                    changed = true;
                }
            } else if delta_folders {
                let mut next = cur_folders.to_vec();
                for rem in &remove_folders {
                    next.retain(|x| x != rem);
                }
                for add in &add_folders {
                    if !next.contains(add) {
                        next.push(add.clone());
                    }
                }
                if next.as_slice() != cur_folders {
                    patch.folder_ids = Some(next);
                    changed = true;
                }
            }

            if changed {
                patches.push(patch);
            }
        }

        if patches.is_empty() {
            return Ok((
                None,
                json!({
                    "updated": 0,
                    "ids": [],
                    "touched": [],
                    "skipped": skipped,
                    "journal": Value::Null,
                }),
            ));
        }

        let label = label_override
            .map(str::to_string)
            .unwrap_or_else(|| describe_spec_label(spec, patches.len()));
        let rep = store
            .update_assets_batch(&patches, &label)
            .map_err(map_store_err)?;
        let out = json!({
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "touched": [],
            "skipped": skipped,
            "journal": Value::Null,
            "seq": rep.seq,
            "history": rep.history,
        });
        Ok((Some(rep), out))
    })
}

/// Apply pre-built `(iid, changes_map)` specifications on a `ManagedV1` library.
pub fn apply_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    items_specs: &[(String, Map<String, Value>)],
    op: &str,
    force: bool,
) -> WResult<Value> {
    if items_specs.is_empty() {
        return Ok(json!({
            "updated": 0,
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": [],
        }));
    }

    let mut patches = Vec::with_capacity(items_specs.len());
    for (iid, ch) in items_specs {
        let mut p = AssetPatch {
            asset_id: iid.clone(),
            ..Default::default()
        };
        if let Some(v) = ch.get("name").and_then(|x| x.as_str()) {
            p.name = Some(v.to_string());
        }
        if let Some(v) = ch.get("star").and_then(|x| x.as_i64()) {
            p.star = Some(v.clamp(0, 5));
        }
        if let Some(v) = ch.get("triage").and_then(|x| x.as_i64()) {
            p.triage = Some(v.clamp(0, 2));
        }
        if let Some(v) = ch.get("isDeleted") {
            let del = want_bool(v);
            p.is_deleted = Some(del);
            let del_ts = ch
                .get("deletedTime")
                .and_then(|x| x.as_i64())
                .or_else(|| if del { Some(now_ms()) } else { None });
            p.deleted_at_ms = Some(if del { del_ts } else { None });
        }
        if let Some(v) = ch.get("annotation") {
            p.annotation = Some(v.as_str().unwrap_or("").to_string());
        }
        if let Some(v) = ch.get("url") {
            p.url = Some(v.as_str().unwrap_or("").to_string());
        }
        if let Some(v) = ch.get("tags") {
            p.tags = Some(as_str_list(Some(v)));
        }
        if let Some(v) = ch.get("folders") {
            p.folder_ids = Some(as_str_list(Some(v)));
        }
        patches.push(p);
    }

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        // P0 safety guard: reject adding virtual mappings to physical `source="fs"` folders via `apply_managed`.
        let touches_folders = patches.iter().any(|p| p.folder_ids.is_some());
        if touches_folders && store.mode() == StoreMode::InPlace {
            let fs_folders_map: HashMap<String, String> = store
                .load_meta_snapshot()
                .map_err(map_store_err)?
                .folders
                .into_iter()
                .filter(|f| f.source == "fs")
                .map(|f| (f.id, f.name))
                .collect();
            if !fs_folders_map.is_empty() {
                let ids_check: Vec<String> = patches
                    .iter()
                    .filter(|p| p.folder_ids.is_some())
                    .map(|p| p.asset_id.clone())
                    .collect();
                let (present, _) = store
                    .load_asset_deltas_by_ids(&ids_check)
                    .map_err(map_store_err)?;
                let cur_map: HashMap<String, Vec<String>> = present
                    .into_iter()
                    .map(|d| (d.asset.id, d.folder_ids))
                    .collect();
                for p in &patches {
                    if let Some(ref new_flds) = p.folder_ids {
                        let cur = cur_map.get(&p.asset_id).map(|v| v.as_slice()).unwrap_or(&[]);
                        for fid in new_flds {
                            if let Some(fname) = fs_folders_map.get(fid) {
                                if !cur.iter().any(|c| c == fid) {
                                    return Err(WriteError::Refused(format!(
                                        "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射"
                                    )));
                                }
                            }
                        }
                    }
                }
            }
        }
        let rep = store
            .update_assets_batch(&patches, op)
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": rep.touched_asset_ids,
            "seq": rep.seq,
            "history": rep.history,
        }))
    })
}

fn run_history_step_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
    empty_err: &str,
    step: impl FnOnce(&mut Store) -> trove_store::StoreResult<UndoRedoResult>,
) -> WResult<(UndoRedoResult, Value)> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let res = step(store).map_err(map_store_err)?;
        if !res.performed {
            return Err(WriteError::NotFound(empty_err.into()));
        }
        let mut val = serde_json::to_value(&res).unwrap_or_else(|_| json!({}));
        if let Some(obj) = val.as_object_mut() {
            obj.insert("restored".into(), json!(res.touched_asset_ids.len()));
            obj.insert("ids".into(), json!(res.touched_asset_ids));
        }
        Ok((res, val))
    })
}

pub fn undo_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<(UndoRedoResult, Value)> {
    run_history_step_managed(lib, loaded_lib, force, "没有可撤销的操作", Store::undo)
}

pub fn redo_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<(UndoRedoResult, Value)> {
    run_history_step_managed(lib, loaded_lib, force, "没有可重做的操作", Store::redo)
}
