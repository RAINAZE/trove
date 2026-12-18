use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use trove_core::Library;
use trove_store::{AssetPatch, TagGroupRow, TagMutation, WorkflowMutation};
use crate::atomic::{new_id, now_ms, WResult, WriteError};
use super::{map_store_err, with_locked_writable_store, store_op_result, with_managed_store};

// ============================================================================
// Tag Operations
// ============================================================================

pub fn tag_set_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    tags: &[String],
    force: bool,
) -> WResult<Value> {
    let mut out_tags = Vec::new();
    let mut seen = HashSet::new();
    for t in tags {
        let s = t.trim();
        let k = s.to_lowercase();
        if !s.is_empty() && seen.insert(k) {
            out_tags.push(s.to_string());
        }
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: iid.to_string(),
                    tags: Some(out_tags.clone()),
                    ..Default::default()
                }],
                "设置标签",
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            rep.touched_asset_ids.len(),
            rep.touched_asset_ids,
            json!({"id": iid, "tags": out_tags}),
            rep.history,
        ))
    })
}

pub fn tag_rename_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    old: &str,
    new: &str,
    force: bool,
) -> WResult<Value> {
    let old_s = old.trim();
    let new_s = new.trim();
    if old_s.is_empty() || new_s.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    if old_s == new_s {
        return Err(WriteError::BadRequest("新旧标签名相同".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .mutate_tags(
                &TagMutation::RenameTag {
                    from: old_s.to_string(),
                    to: new_s.to_string(),
                },
                &format!("重命名标签 #{old_s} → #{new_s}"),
            )
            .map_err(map_store_err)?;
        let cnt = rep.touched_asset_ids.len();
        Ok(store_op_result(
            cnt,
            rep.touched_asset_ids,
            json!({"old": old_s, "new": new_s, "items": cnt}),
            rep.history,
        ))
    })
}

pub fn tag_merge_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    src: &str,
    dst: &str,
    force: bool,
) -> WResult<Value> {
    tag_merge_many_managed(lib, loaded_lib, &[src.to_string()], dst, force)
}

pub fn tag_merge_many_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    sources: &[String],
    dst: &str,
    force: bool,
) -> WResult<Value> {
    let dst_s = dst.trim();
    if dst_s.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    let dst_low = dst_s.to_lowercase();
    let mut clean_sources = Vec::new();
    let mut seen = HashSet::new();
    for raw in sources {
        let s = raw.trim();
        if s.is_empty() {
            continue;
        }
        let low = s.to_lowercase();
        if low == dst_low {
            if sources.len() == 1 {
                return Err(WriteError::BadRequest("两个标签相同".into()));
            }
            continue;
        }
        if seen.insert(low) {
            clean_sources.push(s.to_string());
        }
    }
    if clean_sources.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    let first_src = clean_sources[0].clone();
    let label = if clean_sources.len() == 1 {
        format!("合并标签 #{} → #{dst_s}", first_src)
    } else {
        format!("合并 {} 个标签 → #{dst_s}", clean_sources.len())
    };
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .mutate_tags(
                &TagMutation::MergeTags {
                    sources: clean_sources.clone(),
                    target: dst_s.to_string(),
                },
                &label,
            )
            .map_err(map_store_err)?;
        let cnt = rep.touched_asset_ids.len();
        Ok(store_op_result(
            cnt,
            rep.touched_asset_ids,
            json!({
                "src": first_src,
                "sources": clean_sources,
                "dst": dst_s,
                "items": cnt,
            }),
            rep.history,
        ))
    })
}

pub fn tag_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .mutate_tags(
                &TagMutation::DeleteTag {
                    name: nm.to_string(),
                },
                &format!("删除标签 #{nm}"),
            )
            .map_err(map_store_err)?;
        let low = nm.to_lowercase();
        let _ = store.record_sync_tombstones(&[("tag", low.as_str())], now_ms());
        let cnt = rep.touched_asset_ids.len();
        Ok(store_op_result(
            cnt,
            rep.touched_asset_ids,
            json!({"name": nm, "items": cnt}),
            rep.history,
        ))
    })
}

// ============================================================================
// Tag Group & Saved Filter Operations
// ============================================================================

pub fn taggroup_list_managed(lib: &Path) -> Vec<Value> {
    with_managed_store(lib, None, |store| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let lower_to_name: HashMap<&str, &str> = meta
            .tags
            .iter()
            .map(|t| (t.name_lower.as_str(), t.name.as_str()))
            .collect();
        Ok(meta
            .tag_groups
            .into_iter()
            .map(|g| {
                let mut obj = Map::new();
                obj.insert("id".into(), json!(g.id));
                obj.insert("name".into(), json!(g.name));
                let tags: Vec<Value> = g
                    .members_lower
                    .iter()
                    .map(|low| {
                        Value::String(
                            lower_to_name
                                .get(low.as_str())
                                .copied()
                                .unwrap_or(low.as_str())
                                .to_string(),
                        )
                    })
                    .collect();
                obj.insert("tags".into(), Value::Array(tags));
                if let Some(c) = g.color.filter(|s| !s.is_empty()) {
                    obj.insert("color".into(), json!(c));
                }
                if let Some(d) = g.description.filter(|s| !s.is_empty()) {
                    obj.insert("description".into(), json!(d));
                }
                Value::Object(obj)
            })
            .collect())
    })
    .unwrap_or_default()
}

pub fn taggroup_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    tags: &[String],
    color: Option<&str>,
    description: Option<&str>,
    force: bool,
) -> WResult<Value> {
    let nm = crate::taggroup::clean_name(name)?;
    let tags_val = Value::Array(tags.iter().map(|s| Value::String(s.clone())).collect());
    let clean_tags = crate::taggroup::clean_tags(Some(&tags_val))?;
    let col_opt = color
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let desc_opt = description
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let used: HashSet<String> = meta.tag_groups.iter().map(|g| g.id.clone()).collect();
        let gid = new_id(&used);
        let row = TagGroupRow {
            id: gid.clone(),
            name: nm.clone(),
            color: col_opt.clone(),
            description: desc_opt.clone(),
            sort_order: meta.tag_groups.len() as i64,
            members_lower: clean_tags.iter().map(|t| t.trim().to_lowercase()).collect(),
        };
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertTagGroup(row), "新建标签分组")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({
                "id": gid,
                "name": nm,
                "color": col_opt.unwrap_or_default(),
                "description": desc_opt.unwrap_or_default(),
                "tags": clean_tags.len(),
                "tagNames": clean_tags,
            }),
            rep.history,
        ))
    })
}

pub fn taggroup_update_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    gid: &str,
    new_name: Option<String>,
    new_tags: Option<Vec<String>>,
    pobj: &Map<String, Value>,
    force: bool,
) -> WResult<Value> {
    let gid = gid.trim();
    if gid.is_empty() {
        return Err(WriteError::BadRequest("缺少分组 id".into()));
    }
    let clean_new_name = match new_name {
        Some(n) => Some(crate::taggroup::clean_name(&n)?),
        None => None,
    };
    let clean_new_tags = match new_tags {
        Some(ts) => {
            let v = Value::Array(ts.into_iter().map(Value::String).collect());
            Some(crate::taggroup::clean_tags(Some(&v))?)
        }
        None => None,
    };
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let lower_to_name: HashMap<String, String> = meta
            .tags
            .iter()
            .map(|t| (t.name_lower.clone(), t.name.clone()))
            .collect();
        let Some(mut row) = meta.tag_groups.into_iter().find(|g| g.id == gid) else {
            return Err(WriteError::BadRequest(format!("分组不存在：{gid}")));
        };
        if let Some(nn) = clean_new_name {
            row.name = nn;
        }
        if let Some(ref nt) = clean_new_tags {
            row.members_lower = nt.iter().map(|t| t.trim().to_lowercase()).collect();
        }
        if let Some(cv) = pobj.get("color").filter(|v| !v.is_null()) {
            let s = cv.as_str().unwrap_or("").trim();
            row.color = if s.is_empty() { None } else { Some(s.to_string()) };
        }
        if let Some(dv) = pobj.get("description").filter(|v| !v.is_null()) {
            let s = dv.as_str().unwrap_or("").trim();
            row.description = if s.is_empty() { None } else { Some(s.to_string()) };
        }
        let nm = row.name.clone();
        let col = row.color.clone().unwrap_or_default();
        let desc = row.description.clone().unwrap_or_default();
        let tag_names: Vec<String> = match clean_new_tags {
            Some(nt) => nt,
            None => row
                .members_lower
                .iter()
                .map(|low| {
                    lower_to_name
                        .get(low.as_str())
                        .cloned()
                        .unwrap_or_else(|| low.clone())
                })
                .collect(),
        };
        let len = tag_names.len();
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertTagGroup(row), "更新标签分组")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({
                "id": gid,
                "name": nm,
                "color": col,
                "description": desc,
                "tags": len,
                "tagNames": tag_names,
            }),
            rep.history,
        ))
    })
}

pub fn taggroup_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    gid: &str,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(found) = meta.tag_groups.into_iter().find(|g| g.id == gid) else {
            return Err(WriteError::BadRequest(format!("分组不存在：{gid}")));
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::DeleteTagGroup {
                    id: gid.to_string(),
                },
                "删除标签分组",
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": gid, "name": found.name, "tags": found.members_lower}),
            rep.history,
        ))
    })
}
