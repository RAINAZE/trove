//! Serialized write, undo, and domain-action FFI exports with incremental in-memory sync.

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use trove_core::{load_item_raw, Library, LibraryMode};
use trove_store::HistoryState;
use trove_write::action_accepts_param;
use trove_write::actions::{action_mutates_library, run_action_with_lib};
use trove_write::guard::acquire_write_lock;
use trove_write::journal::{apply as apply_items, build_changes, undo};
use trove_write::store_ops::{undo_managed, update_items_from_spec_managed};

use crate::{
    cstr_opt, ffi_guard_else, into_c_string, invalidate_writable_cache, json_err_str,
    reload_under_write_lock, TroveLib,
};

/// Incrementally load modified/imported records off the library write lock and merge them
/// in O(N) via `Library::apply_records_batch` (eliminating `>32` cold reloads).
/// Falls back to full reload only if a disk record is missing/corrupt.
/// Caller MUST hold `handle.write_mutex`.
pub(crate) fn sync_batch_under_write_lock(
    handle: &TroveLib,
    lib_path: &Path,
    ids: &[String],
    meta_changed: bool,
) {
    if ids.is_empty() && !meta_changed {
        return;
    }
    let recs = if ids.is_empty() {
        Vec::new()
    } else {
        Library::load_records_from_disk(lib_path, ids)
    };
    if recs.len() != ids.len() {
        reload_under_write_lock(handle);
        return;
    }
    let mut w = handle.write_lib();
    w.apply_records_batch(recs, meta_changed);
}

/// Extract `<iid>` from a library-relative path such as `images/<iid>.info/metadata.json`.
pub(crate) fn extract_item_id_from_rel(rel: &str) -> Option<&str> {
    let norm = rel.trim();
    let rest = norm.strip_prefix("images/")?;
    let head = rest.split(['/', '\\', ' ']).next()?;
    let iid = head.strip_suffix(".info")?;
    if iid.is_empty() || iid.contains('/') || iid.contains('\\') {
        None
    } else {
        Some(iid)
    }
}

fn is_meta_rel(rel: &str) -> bool {
    matches!(rel, "metadata.json" | "tags.json" | "saved-filters.json")
}

fn is_benign_removed_rel(rel: &str) -> bool {
    rel.starts_with("backup/") || rel == "mtime.json"
}

fn is_known_undo_rel(rel: &str) -> bool {
    extract_item_id_from_rel(rel).is_some()
        || is_meta_rel(rel)
        || is_benign_removed_rel(rel)
}

/// Extract all affected item IDs from any `trove-write` action result shape:
/// - `ids: [...]` (item updates, tags, folders, imports)
/// - `id: "..."` (`rename.item`)
/// - `items: [{"id": "..."}, ...]` (`rename.batch`)
fn collect_result_item_ids(res: &Value) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let mut push_id = |s: &str| {
        if !s.is_empty() && seen.insert(s.to_string()) {
            out.push(s.to_string());
        }
    };
    if let Some(arr) = res.get("ids").and_then(|v| v.as_array()) {
        for v in arr {
            if let Some(s) = v.as_str() {
                push_id(s);
            }
        }
    }
    if let Some(arr) = res.get("touchedAssetIds").and_then(|v| v.as_array()) {
        for v in arr {
            if let Some(s) = v.as_str() {
                push_id(s);
            }
        }
    }
    if let Some(s) = res.get("id").and_then(|v| v.as_str()) {
        push_id(s);
    }
    if let Some(s) = res.get("primaryId").and_then(|v| v.as_str()) {
        push_id(s);
    }
    if let Some(arr) = res.get("items").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(s) = item.get("id").and_then(|v| v.as_str()) {
                push_id(s);
            }
        }
    }
    out
}

/// Attempt incremental in-memory sync after `undo(...)` instead of a full cold reload.
/// Caller MUST hold `handle.write_mutex`.
fn try_fast_sync_after_undo(handle: &TroveLib, res: &Value) -> bool {
    let arr_empty = |k: &str| {
        res.get(k)
            .and_then(|v| v.as_array())
            .is_none_or(|a| a.is_empty())
    };
    if !arr_empty("moved_back") || !arr_empty("unadopted") {
        return false;
    }
    if let Some(removed) = res.get("removed").and_then(|v| v.as_array()) {
        if !removed
            .iter()
            .all(|v| v.as_str().is_some_and(is_benign_removed_rel))
        {
            return false;
        }
    }
    if let Some(rmdirs) = res.get("rmdirs").and_then(|v| v.as_array()) {
        if !rmdirs.iter().all(|v| v.as_str() == Some("backup")) {
            return false;
        }
    }

    let Some(jp) = res.get("journal").and_then(|v| v.as_str()) else {
        return false;
    };
    let Ok(jraw) = std::fs::read_to_string(jp) else {
        return false;
    };
    let Ok(jv) = serde_json::from_str::<Value>(&jraw) else {
        return false;
    };

    let mut meta_touched = false;
    let mut item_ids: Vec<String> = Vec::new();
    let mut seen_iids: HashSet<String> = HashSet::new();
    let mut unknown_file = false;

    let mut inspect_rel = |rel: &str| {
        if let Some(iid) = extract_item_id_from_rel(rel) {
            if seen_iids.insert(iid.to_string()) {
                item_ids.push(iid.to_string());
            }
        } else if is_meta_rel(rel) {
            meta_touched = true;
        } else if !is_benign_removed_rel(rel) {
            unknown_file = true;
        }
    };

    if let Some(files) = jv.get("files").and_then(|v| v.as_array()) {
        for f in files {
            if f.get("restorable").and_then(|v| v.as_bool()) == Some(false) {
                continue;
            }
            if let Some(rel) = f.get("rel").and_then(|v| v.as_str()) {
                inspect_rel(rel);
            }
        }
    }
    if let Some(renames) = jv.get("renames").and_then(|v| v.as_array()) {
        for rn in renames {
            for k in ["from", "to"] {
                if let Some(rel) = rn.get(k).and_then(|v| v.as_str()) {
                    inspect_rel(rel);
                }
            }
        }
    }
    if let Some(touched) = jv.get("touched").and_then(|v| v.as_array()) {
        for t in touched {
            if let Some(rel) = t.as_str() {
                if is_known_undo_rel(rel) {
                    inspect_rel(rel);
                }
            }
        }
    }

    if unknown_file {
        return false;
    }

    let restored = res.get("restored").and_then(|v| v.as_u64()).unwrap_or(0);
    let has_unrenamed = !arr_empty("unrenamed");
    if item_ids.is_empty() && !meta_touched && (restored > 0 || has_unrenamed) {
        return false;
    }

    let lib_path = handle.read_lib().path.clone();
    let recs = if item_ids.is_empty() {
        Vec::new()
    } else {
        Library::load_records_from_disk(&lib_path, &item_ids)
    };
    if recs.len() != item_ids.len() {
        return false;
    }
    let mut w = handle.write_lib();
    w.apply_records_batch(recs, meta_touched);
    true
}

#[no_mangle]
pub extern "C" fn trove_item_update_json(
    lib: *mut TroveLib,
    ids_json_utf8: *const c_char,
    spec_json_utf8: *const c_char,
    journal_dir_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_item_update_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let handle = unsafe { &*lib };
            let ids_s = cstr_opt(ids_json_utf8).unwrap_or("[]");
            let spec_s = cstr_opt(spec_json_utf8).unwrap_or("{}");
            let ids: Vec<String> = match serde_json::from_str(ids_s) {
                Ok(v) => v,
                Err(e) => return json_err_str(&format!("invalid ids: {e}")),
            };
            let spec: Map<String, Value> = match serde_json::from_str(spec_s) {
                Ok(Value::Object(m)) => m,
                _ => return json_err_str("invalid spec object"),
            };
            let jdir_opt = cstr_opt(journal_dir_utf8).map(PathBuf::from);

            let _wguard = handle.lock_write();
            let (lib_path, mode) = {
                let r = handle.read_lib();
                (r.path.clone(), r.mode)
            };

            if mode != LibraryMode::EagleLegacy {
                handle.mark_self_write();
                let res_managed = {
                    let rlib = handle.read_lib();
                    update_items_from_spec_managed(&lib_path, Some(&*rlib), &ids, &spec, None, false)
                };
                return match res_managed {
                    Ok((rep_opt, res)) => {
                        handle.mark_self_write();
                        if let Some(rep) = rep_opt {
                            let meta_changed = !rep.touched_folder_ids.is_empty();
                            let mut w = handle.write_lib();
                            if let Err(err) = w.sync_from_store_delta(
                                &rep.touched_asset_ids,
                                meta_changed,
                                Some(rep.history),
                            ) {
                                return crate::ffi_util::json_refresh_err(err);
                            }
                        }
                        if res.get("updated").and_then(|v| v.as_u64()) == Some(0) {
                            into_c_string(
                                json!({"status": "success", "updated": 0, "data": res}).to_string(),
                            )
                        } else {
                            into_c_string(json!({"status": "success", "data": res}).to_string())
                        }
                    }
                    Err(e) => {
                        invalidate_writable_cache(handle);
                        json_err_str(&e.to_string())
                    }
                };
            }

            let _flock = match acquire_write_lock(&lib_path) {
                Ok(g) => g,
                Err(e) => {
                    invalidate_writable_cache(handle);
                    return json_err_str(&e.to_string());
                }
            };

            let mut planned = Vec::new();
            for iid in &ids {
                if let Some(raw) = load_item_raw(&lib_path, iid) {
                    match build_changes(&raw, &spec) {
                        Ok((ch, _)) => {
                            if !ch.is_empty() {
                                planned.push((iid.clone(), ch));
                            }
                        }
                        Err(e) => return json_err_str(&e.to_string()),
                    }
                }
            }
            if planned.is_empty() {
                return into_c_string(json!({"status": "success", "updated": 0}).to_string());
            }
            handle.mark_self_write();
            match apply_items(
                &lib_path,
                &planned,
                "native-update",
                jdir_opt.as_deref(),
                false,
                true,
            ) {
                Ok(res) => {
                    handle.mark_self_write();
                    let upd_ids = collect_result_item_ids(&res);
                    sync_batch_under_write_lock(handle, &lib_path, &upd_ids, false);
                    into_c_string(json!({"status": "success", "data": res}).to_string())
                }
                Err(e) => {
                    invalidate_writable_cache(handle);
                    json_err_str(&e.to_string())
                }
            }
        },
    )
}

#[no_mangle]
pub extern "C" fn trove_undo_json(
    lib: *mut TroveLib,
    journal_dir_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(|| json_err_str("internal panic in trove_undo_json"), || {
        if lib.is_null() {
            return json_err_str("null library");
        }
        let handle = unsafe { &*lib };
        let jdir_opt = cstr_opt(journal_dir_utf8).map(PathBuf::from);

        let _wguard = handle.lock_write();
        let (lib_path, mode) = {
            let r = handle.read_lib();
            (r.path.clone(), r.mode)
        };
        handle.mark_self_write();

        if mode != LibraryMode::EagleLegacy {
            let u_res = {
                let rlib = handle.read_lib();
                undo_managed(&lib_path, Some(&*rlib), false)
            };
            return match u_res {
                Ok((res, val)) => {
                    handle.mark_self_write();
                    let meta_changed = !res.touched_folder_ids.is_empty() || res.workflow_changed;
                    {
                        let mut w = handle.write_lib();
                        if let Err(err) = w.sync_from_store_delta(
                            &res.touched_asset_ids,
                            meta_changed,
                            Some(res.history),
                        ) {
                            return crate::ffi_util::json_refresh_err(err);
                        }
                    }
                    into_c_string(json!({"status": "success", "data": val}).to_string())
                }
                Err(e) => {
                    invalidate_writable_cache(handle);
                    json_err_str(&e.to_string())
                }
            };
        }

        match undo(&lib_path, None, jdir_opt.as_deref(), false) {
            Ok(res) => {
                handle.mark_self_write();
                if !try_fast_sync_after_undo(handle, &res) {
                    reload_under_write_lock(handle);
                }
                into_c_string(json!({"status": "success", "data": res}).to_string())
            }
            Err(e) => {
                invalidate_writable_cache(handle);
                json_err_str(&e.to_string())
            }
        }
    })
}

fn parse_extra_conflict_paths(params: &Map<String, Value>) -> Vec<PathBuf> {
    params
        .get("extraConflictPaths")
        .or_else(|| params.get("extra_conflict_paths"))
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()))
                .map(PathBuf::from)
                .collect()
        })
        .unwrap_or_default()
}

#[no_mangle]
pub extern "C" fn trove_action_run_json(
    lib: *mut TroveLib,
    action_utf8: *const c_char,
    params_json_utf8: *const c_char,
    dry_run: bool,
    journal_dir_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_action_run_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let Some(action) = cstr_opt(action_utf8) else {
                return json_err_str("missing action name");
            };
            let handle = unsafe { &*lib };
            let params_s = cstr_opt(params_json_utf8).unwrap_or("{}");
            let mut params: Map<String, Value> = match serde_json::from_str(params_s) {
                Ok(Value::Object(m)) => m,
                _ => return json_err_str("invalid params object"),
            };
            if let Some(jdir) = cstr_opt(journal_dir_utf8) {
                if !params.contains_key("journal_dir")
                    && !params.contains_key("journalDir")
                    && action_accepts_param(action, "journal_dir")
                {
                    params.insert("journal_dir".into(), Value::String(jdir.to_string()));
                }
            }

            // P0 lock decoupling: dry_run previews and read-only / out-of-library actions
            // (dup.find, export.transform, snapshot.create, library.health_check, conflict.inspect, etc.)
            // run concurrently under a shared read lock WITHOUT acquiring `write_mutex`!
            if dry_run || !action_mutates_library(action) {
                let rlib = handle.read_lib();
                let lib_path = rlib.path.clone();
                if action == "conflict.inspect" {
                    if dry_run {
                        return into_c_string(
                            json!({
                                "status": "success",
                                "data": {
                                    "action": "conflict.inspect",
                                    "dry_run": true,
                                    "needs_write": false,
                                    "would_change": ["检测云同步冲突副本并对冲突 SQLite 执行三方语义差异对比（只读）"],
                                }
                            })
                            .to_string(),
                        );
                    }
                    let extra_paths = parse_extra_conflict_paths(&params);
                    return match trove_write::store_ops::conflict_inspect_managed_ex(
                        &lib_path,
                        Some(&*rlib),
                        &extra_paths,
                    ) {
                        Ok(res) => into_c_string(json!({"status": "success", "data": res}).to_string()),
                        Err(e) => json_err_str(&e.to_string()),
                    };
                }
                if dry_run && action == "conflict.resolve" {
                    let strat = params
                        .get("strategy")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_ascii_lowercase();
                    if !matches!(
                        strat.as_str(),
                        "keep_primary" | "keep_conflict" | "merge_latest" | "keep_both"
                    ) {
                        return json_err_str(
                            "conflict.resolve：strategy 必须是 keep_primary / keep_conflict / merge_latest / keep_both",
                        );
                    }
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "action": "conflict.resolve",
                                "dry_run": true,
                                "needs_write": true,
                                "would_change": [format!("按策略 {strat} 化解云同步冲突（被替代文件自动归档至库外备份）")],
                            }
                        })
                        .to_string(),
                    );
                }
                return match run_action_with_lib(action, &lib_path, Some(&*rlib), Some(&params), dry_run) {
                    Ok(mut res) => {
                        if dry_run && action == "export.transform" {
                            let ids: Vec<String> = params
                                .get("ids")
                                .and_then(|v| v.as_array())
                                .map(|a| {
                                    a.iter()
                                        .filter_map(|x| x.as_str().map(str::to_string))
                                        .collect()
                                })
                                .unwrap_or_default();
                            let (dataless_items, dataless_bytes) =
                                trove_write::export::preflight_export_dataless(&*rlib, &ids, false);
                            if let Some(obj) = res.as_object_mut() {
                                obj.insert("datalessItems".into(), Value::Array(dataless_items));
                                obj.insert("datalessBytes".into(), json!(dataless_bytes));
                            }
                        }
                        into_c_string(json!({"status": "success", "data": res}).to_string())
                    }
                    Err(e) => json_err_str(&e.to_string()),
                };
            }

            let _wguard = handle.lock_write();
            let (lib_path, mode) = {
                let r = handle.read_lib();
                (r.path.clone(), r.mode)
            };
            handle.mark_self_write();

            // Reuse the open `Library` under a shared read lock (dropped before write lock below).
            let run_res = {
                let rlib = handle.read_lib();
                if action == "conflict.resolve" {
                    let strat = params
                        .get("strategy")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let conflict_file = params
                        .get("conflict_file")
                        .or_else(|| params.get("conflictFile"))
                        .or_else(|| params.get("conflict_path"))
                        .or_else(|| params.get("conflictPath"))
                        .and_then(|v| v.as_str());
                    let extra_paths = parse_extra_conflict_paths(&params);
                    trove_write::store_ops::conflict_resolve_managed_ex(
                        &lib_path,
                        Some(&*rlib),
                        strat,
                        conflict_file,
                        &extra_paths,
                    )
                } else {
                    run_action_with_lib(action, &lib_path, Some(&*rlib), Some(&params), false)
                }
            };

            match run_res {
                Ok(res) => {
                    handle.mark_self_write();
                    let ids = collect_result_item_ids(&res);
                    if mode != LibraryMode::EagleLegacy {
                        if matches!(action, "snapshot.restore" | "conflict.resolve") {
                            reload_under_write_lock(handle);
                        } else if action != "library.compact" {
                            let history = res
                                .get("history")
                                .and_then(|v| serde_json::from_value::<HistoryState>(v.clone()).ok());
                            let meta_changed = if matches!(action, "undo" | "redo") {
                                res.get("touchedFolderIds")
                                    .and_then(|v| v.as_array())
                                    .is_some_and(|a| !a.is_empty())
                                    || res
                                        .get("workflowChanged")
                                        .and_then(|v| v.as_bool())
                                        .unwrap_or(false)
                            } else {
                                action == "import.tree"
                                    || action == "missing.relink"
                                    || action.starts_with("folder.")
                                    || action.starts_with("smartfolder.")
                                    || action.starts_with("taggroup.")
                                    || action.starts_with("savedfilter.")
                                    || action.starts_with("tag.")
                            };
                            let mut w = handle.write_lib();
                            if let Err(err) = w.sync_from_store_delta(&ids, meta_changed, history) {
                                return crate::ffi_util::json_refresh_err(err);
                            }
                        }
                    } else if action == "undo" {
                        if !try_fast_sync_after_undo(handle, &res) {
                            reload_under_write_lock(handle);
                        }
                    } else if matches!(action, "trash.empty" | "dup.merge") {
                        reload_under_write_lock(handle);
                    } else if action == "import.tree" {
                        sync_batch_under_write_lock(handle, &lib_path, &ids, true);
                    } else if matches!(action, "import.files" | "item.update" | "item.batch_update") {
                        sync_batch_under_write_lock(handle, &lib_path, &ids, false);
                    } else if action.starts_with("folder.")
                        || action.starts_with("smartfolder.")
                        || action.starts_with("taggroup.")
                        || action.starts_with("savedfilter.")
                    {
                        sync_batch_under_write_lock(handle, &lib_path, &ids, true);
                    } else if action.starts_with("tag.") || action.starts_with("rename.") {
                        let meta_changed = action.starts_with("tag.");
                        sync_batch_under_write_lock(handle, &lib_path, &ids, meta_changed);
                    }
                    into_c_string(json!({"status": "success", "data": res}).to_string())
                }
                Err(e) => {
                    invalidate_writable_cache(handle);
                    json_err_str(&e.to_string())
                }
            }
        },
    )
}
