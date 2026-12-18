use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use trove_core::Library;
use trove_store::{AssetPatch, Store, StoreMode};
use crate::atomic::{now_ms, WResult, WriteError};
use crate::item_update::{as_str_list, want_bool};
use super::{map_store_err, with_locked_writable_store, with_managed_store};

pub fn merge_plan_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
) -> WResult<Value> {
    merge_plan_managed_ex(lib, loaded_lib, keep, ids, true, true)
}

pub fn merge_plan_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
) -> WResult<Value> {
    with_managed_store(lib, loaded_lib, |store| {
        merge_plan_in_store(store, keep, ids, merge_tags, merge_folders)
    })
}

fn merge_plan_in_store(
    store: &mut Store,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
) -> WResult<Value> {
    let mut want: Vec<String> = vec![keep.to_string()];
    for id in ids {
        if id != keep && !want.contains(id) {
            want.push(id.clone());
        }
    }
    let (present, _) = store
        .load_asset_deltas_by_ids(&want)
        .map_err(map_store_err)?;
    let by_id: HashMap<String, trove_store::AssetDeltaProjection> =
        present.into_iter().map(|d| (d.asset.id.clone(), d)).collect();
    let Some(keep_d) = by_id.get(keep) else {
        return Err(WriteError::BadRequest(format!("保留条目不存在：{keep}")));
    };

    let mut extra_ids = Vec::new();
    let mut notes = Vec::new();
    let mut merged_tags = keep_d.tags.clone();
    let mut merged_folders = keep_d.folder_ids.clone();
    let mut best_star = keep_d.asset.star;
    let mut best_ann = keep_d.asset.annotation.clone();
    let mut best_url = keep_d.asset.url.clone();
    let mut extras_summary = Vec::new();
    let mut specs = Vec::new();

    let fs_folder_ids: HashSet<String> = if store.mode() == StoreMode::InPlace {
        store
            .load_meta_snapshot()
            .map_err(map_store_err)?
            .folders
            .into_iter()
            .filter(|f| f.source == "fs")
            .map(|f| f.id)
            .collect()
    } else {
        HashSet::new()
    };

    let mut seen = HashSet::new();
    seen.insert(keep.to_string());
    for eid in ids {
        if !seen.insert(eid.clone()) {
            continue;
        }
        let Some(ed) = by_id.get(eid) else {
            notes.push(format!("条目不存在，跳过：{eid}"));
            continue;
        };
        extra_ids.push(eid.clone());
        let mut add_tags = Vec::new();
        if merge_tags {
            for t in &ed.tags {
                let tl = t.trim().to_lowercase();
                if !tl.is_empty() && !merged_tags.iter().any(|x| x.trim().to_lowercase() == tl) {
                    merged_tags.push(t.clone());
                    add_tags.push(t.clone());
                }
            }
        }
        let mut add_folders = Vec::new();
        if merge_folders {
            for f in &ed.folder_ids {
                if !fs_folder_ids.contains(f) && !merged_folders.contains(f) {
                    merged_folders.push(f.clone());
                    add_folders.push(f.clone());
                }
            }
        }
        if ed.asset.star > best_star {
            best_star = ed.asset.star;
        }
        if best_ann.is_empty() && !ed.asset.annotation.is_empty() {
            best_ann = ed.asset.annotation.clone();
        }
        if best_url.is_empty() && !ed.asset.url.is_empty() {
            best_url = ed.asset.url.clone();
        }
        extras_summary.push(json!({
            "id": eid,
            "name": ed.asset.name,
            "addTags": add_tags,
            "addFolders": add_folders,
            "star": ed.asset.star,
            "alreadyDeleted": ed.asset.is_deleted,
        }));
        if !ed.asset.is_deleted {
            specs.push(json!([eid, {"isDeleted": true}]));
        }
    }
    if extra_ids.is_empty() {
        return Err(WriteError::BadRequest(
            "至少需要一条与保留项不同的有效重复条目".into(),
        ));
    }

    let mut keep_spec = Map::new();
    if merge_tags && merged_tags != keep_d.tags {
        keep_spec.insert("tags".into(), json!(merged_tags));
    }
    if merge_folders {
        let add_f: Vec<String> = merged_folders
            .iter()
            .filter(|f| !keep_d.folder_ids.contains(f))
            .cloned()
            .collect();
        if !add_f.is_empty() {
            keep_spec.insert("addFolders".into(), json!(add_f));
        }
    }
    if best_star > keep_d.asset.star {
        keep_spec.insert("star".into(), json!(best_star));
    }
    if !best_ann.is_empty() && keep_d.asset.annotation.is_empty() {
        keep_spec.insert("annotation".into(), json!(best_ann));
    }
    if !best_url.is_empty() && keep_d.asset.url.is_empty() {
        keep_spec.insert("url".into(), json!(best_url));
    }
    if !keep_spec.is_empty() {
        specs.insert(0, json!([keep, keep_spec]));
    }

    Ok(json!({
        "keep": keep,
        "keepName": keep_d.asset.name,
        "ids": extra_ids,
        "extras": extras_summary,
        "tags": merged_tags,
        "folders": merged_folders,
        "specs": specs,
        "notes": notes,
    }))
}

pub fn merge_duplicates_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    merge_duplicates_managed_ex(lib, loaded_lib, keep, ids, true, true, force)
}

#[allow(clippy::too_many_arguments)]
pub fn merge_duplicates_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let plan = merge_plan_in_store(store, keep, ids, merge_tags, merge_folders)?;
        let extras = plan["extras"].as_array().cloned().unwrap_or_default();
        let result = json!({
            "keep": plan["keep"],
            "keepName": plan["keepName"],
            "merged": extras.iter().filter_map(|r| r.get("id").cloned()).collect::<Vec<_>>(),
            "tags": plan["tags"],
            "folders": plan["folders"],
            "trashed": extras
                .iter()
                .filter(|r| !r["alreadyDeleted"].as_bool().unwrap_or(false))
                .filter_map(|r| r.get("id").cloned())
                .collect::<Vec<_>>(),
        });
        let mut notes: Vec<String> = plan["notes"]
            .as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
            .unwrap_or_default();

        let mut patches: Vec<AssetPatch> = Vec::new();
        let now = now_ms();
        if let Some(specs) = plan.get("specs").and_then(|v| v.as_array()) {
            for pair in specs {
                let Some(arr) = pair.as_array() else { continue };
                let Some(iid) = arr.first().and_then(|v| v.as_str()) else { continue };
                let Some(spec) = arr.get(1).and_then(|v| v.as_object()) else { continue };
                let mut p = AssetPatch {
                    asset_id: iid.to_string(),
                    ..Default::default()
                };
                if let Some(t) = spec.get("tags") {
                    p.tags = Some(as_str_list(Some(t)));
                }
                if let Some(af) = spec.get("addFolders") {
                    let mut f = plan["folders"]
                        .as_array()
                        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect::<Vec<_>>())
                        .unwrap_or_default();
                    for x in as_str_list(Some(af)) {
                        if !f.contains(&x) {
                            f.push(x);
                        }
                    }
                    p.folder_ids = Some(f);
                }
                if let Some(s) = spec.get("star").and_then(|v| v.as_i64()) {
                    p.star = Some(s);
                }
                if let Some(a) = spec.get("annotation").and_then(|v| v.as_str()) {
                    p.annotation = Some(a.to_string());
                }
                if let Some(u) = spec.get("url").and_then(|v| v.as_str()) {
                    p.url = Some(u.to_string());
                }
                if let Some(d) = spec.get("isDeleted") {
                    let del = want_bool(d);
                    p.is_deleted = Some(del);
                    p.deleted_at_ms = Some(if del { Some(now) } else { None });
                }
                patches.push(p);
            }
        }

        if patches.is_empty() {
            notes.push("没有需要写盘的改动".into());
            return Ok(json!({
                "updated": 0,
                "journal": Value::Null,
                "touched": [],
                "skipped": 0,
                "ids": [],
                "notes": notes,
                "result": result,
            }));
        }
        let rep = store
            .update_assets_batch(&patches, "合并重复项")
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": rep.touched_asset_ids,
            "notes": notes,
            "result": result,
            "history": rep.history,
        }))
    })
}
