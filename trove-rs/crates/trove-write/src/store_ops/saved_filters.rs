use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use trove_core::Library;
use trove_store::{SavedFilterRow, WorkflowMutation};
use crate::atomic::{new_id, now_ms, WResult, WriteError};
use crate::meta_tx::op_result;
use super::{map_store_err, with_locked_writable_store, store_op_result, with_managed_store};

pub fn savedfilter_list_managed(lib: &Path) -> Vec<Value> {
    with_managed_store(lib, None, |store| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        Ok(meta
            .saved_filters
            .into_iter()
            .map(|f| {
                let rule: Value = serde_json::from_str(&f.rule_json).unwrap_or_else(|_| json!({}));
                json!({
                    "id": f.id,
                    "name": f.name,
                    "rule": rule,
                    "legacy": false,
                })
            })
            .collect())
    })
    .unwrap_or_default()
}

pub fn savedfilter_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    norm_rule: &Value,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        if meta.saved_filters.len() >= crate::savedfilter::MAX_FILTERS {
            return Err(WriteError::BadRequest(format!(
                "已存筛选最多 {} 条",
                crate::savedfilter::MAX_FILTERS
            )));
        }
        let used: HashSet<String> = meta.saved_filters.iter().map(|f| f.id.clone()).collect();
        let fid = new_id(&used);
        let row = SavedFilterRow {
            id: fid.clone(),
            name: name.to_string(),
            rule_json: serde_json::to_string(norm_rule)
                .map_err(|e| WriteError::Io(e.to_string()))?,
            sort_order: meta.saved_filters.len() as i64,
            updated_at_ms: now_ms(),
        };
        let next_count = meta.saved_filters.len() + 1;
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertSavedFilter(row), "新建已存筛选")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            1,
            vec![fid.clone()],
            json!({"id": fid, "name": name, "count": next_count}),
            rep.history,
        ))
    })
}

pub fn savedfilter_update_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    new_name: Option<String>,
    new_rule: Option<Value>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(mut row) = meta.saved_filters.into_iter().find(|f| f.id == fid) else {
            return Err(WriteError::BadRequest(format!("已存筛选不存在：{fid}")));
        };
        let mut changed = false;
        if let Some(nn) = new_name {
            if nn != row.name {
                row.name = nn;
                changed = true;
            }
        }
        if let Some(nr) = new_rule {
            let next_json =
                serde_json::to_string(&nr).map_err(|e| WriteError::Io(e.to_string()))?;
            if next_json != row.rule_json {
                row.rule_json = next_json;
                changed = true;
            }
        }
        let nm = row.name.clone();
        if !changed {
            return Ok(op_result(
                0,
                None,
                vec![],
                vec!["没有字段变化，未写盘".into()],
                vec![fid.to_string()],
                json!({"id": fid, "name": nm}),
            ));
        }
        row.updated_at_ms = now_ms();
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertSavedFilter(row), "更新已存筛选")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            1,
            vec![fid.to_string()],
            json!({"id": fid, "name": nm}),
            rep.history,
        ))
    })
}

pub fn savedfilter_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(found) = meta.saved_filters.into_iter().find(|f| f.id == fid) else {
            return Err(WriteError::BadRequest(format!("已存筛选不存在：{fid}")));
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::DeleteSavedFilter {
                    id: fid.to_string(),
                },
                "删除已存筛选",
            )
            .map_err(map_store_err)?;
        let _ = store.record_sync_tombstones(&[("saved_filter", fid)], now_ms());
        Ok(store_op_result(
            1,
            vec![fid.to_string()],
            json!({"id": fid, "name": found.name}),
            rep.history,
        ))
    })
}
