//! ACID v7 workflow mutation & cloud sync lifecycle (`trove_lib_workflow_mutate_json`).

use serde_json::{json, Value};
use std::collections::HashMap;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use trove_core::platform::same_path;
use trove_core::LibraryMode;
use trove_migrate::{
    export_library_to_bagit, import_eaglepack_to_trovelib, is_eaglepack_file, is_trovepack_file,
    unpack_trovepack_to_trovelib, BagItExportOptions, FileCopyMode, MigrationOptions,
    TroveUnpackOptions,
};
use trove_store::ResumeOutcome;
use trove_write::guard::ensure_writable_for_lib;

use crate::{
    cstr_opt, ffi_guard_else, into_c_string, invalidate_writable_cache, json_err_str, json_ok_str,
    reload_under_write_lock, resolve_ffi_state_dir, TroveLib,
};

fn resume_outcome_json(
    handle: &TroveLib,
    outcome: Option<ResumeOutcome>,
    reloaded: bool,
) -> *mut c_char {
    let item_count = handle.read_lib().records.len();
    let data = match outcome {
        Some(o) => json!({
            "ok": true,
            "resumed": o.resumed,
            "reloaded": reloaded,
            "inodeChanged": o.inode_changed,
            "dataVersionChanged": o.data_version_changed,
            "hasSyncConflict": o.has_sync_conflict,
            "conflictFiles": o.conflict_files,
            "itemCount": item_count,
            "dataVersion": o.data_version,
        }),
        None => json!({
            "ok": true,
            "resumed": false,
            "reloaded": false,
            "inodeChanged": false,
            "dataVersionChanged": false,
            "hasSyncConflict": false,
            "conflictFiles": Vec::<String>::new(),
            "itemCount": item_count,
            "dataVersion": 0,
        }),
    };
    json_ok_str(data)
}

/// Execute an ACID v7 workflow mutation against SQLite with undo_log support and O(K) in-memory sync.
/// Read-only-exempt cloud lifecycle ops (`sync.suspend_store`, `sync.resume_store`,
/// `sync.reopen_if_replaced`, `sync.set_device_info`) are handled BEFORE the write guard.
#[no_mangle]
pub extern "C" fn trove_lib_workflow_mutate_json(
    lib: *mut TroveLib,
    op_utf8: *const c_char,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_workflow_mutate_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let Some(op) = cstr_opt(op_utf8) else {
                return json_err_str("missing op");
            };
            let payload_json = cstr_opt(payload_json_utf8).unwrap_or("{}");
            let op_low = op.trim().to_ascii_lowercase();
            let handle = unsafe { &*lib };
            let _wguard = handle.lock_write();

            // Resume data belongs exclusively to the local workspace, outside the asset catalog.
            if op_low == "workspace.records" {
                let root = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                let key = trove_mcp::sandbox::resolve_sandbox_library_id(&handle.read_lib(), &root);
                return match trove_store::work_records::records(&root, &key, payload_json, true) {
                    Ok(value) => json_ok_str(value),
                    Err(e) => json_err_str(&e),
                };
            }

            // Read-only-exempt cloud sync lifecycle operations (still under ffi_guard + write_mutex!)
            match op_low.as_str() {
                "sync.suspend_store" => {
                    let suspend_res = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            Some(store.suspend())
                        } else {
                            None
                        }
                    };
                    invalidate_writable_cache(handle);
                    return match suspend_res {
                        Some(Ok(snap)) => into_c_string(
                            json!({
                                "status": "success",
                                "data": {
                                    "ok": true,
                                    "suspended": true,
                                    "dataVersion": snap.data_version,
                                    "ino": snap.ino,
                                }
                            })
                            .to_string(),
                        ),
                        Some(Err(e)) => json_err_str(&e.to_string()),
                        None => into_c_string(
                            json!({
                                "status": "success",
                                "data": {
                                    "ok": true,
                                    "suspended": false,
                                    "dataVersion": 0,
                                    "ino": Value::Null,
                                }
                            })
                            .to_string(),
                        ),
                    };
                }
                "sync.resume_store" => {
                    let resume_res = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            Some(store.resume())
                        } else {
                            None
                        }
                    };
                    return match resume_res {
                        Some(Ok(outcome)) => {
                            let reloaded = if outcome.inode_changed || outcome.data_version_changed {
                                reload_under_write_lock(handle)
                            } else {
                                handle.write_lib().refresh_sync_state();
                                invalidate_writable_cache(handle);
                                false
                            };
                            resume_outcome_json(handle, Some(outcome), reloaded)
                        }
                        Some(Err(e)) => {
                            invalidate_writable_cache(handle);
                            json_err_str(&e.to_string())
                        }
                        None => resume_outcome_json(handle, None, false),
                    };
                }
                "sync.reopen_if_replaced" => {
                    let check_and_resume = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            match store.check_external_change() {
                                Ok(st) => {
                                    if st.changed || st.suspended {
                                        // Call `resume()` directly without `suspend()` so `last_seen_*`
                                        // is preserved (never clobbered by re-statting the new file)
                                        // and no checkpoint runs against an unlinked fd.
                                        Some(store.resume().map(|mut o| {
                                            o.inode_changed |= st.inode_changed;
                                            o.data_version_changed |= st.data_version_changed;
                                            (true, o)
                                        }))
                                    } else {
                                        let has_conflict = store.has_sync_conflict();
                                        let conflict_files = store.sync_conflict_files().to_vec();
                                        Some(Ok((
                                            false,
                                            ResumeOutcome {
                                                resumed: false,
                                                inode_changed: false,
                                                data_version_changed: false,
                                                has_sync_conflict: has_conflict,
                                                conflict_files,
                                                data_version: st.data_version,
                                            },
                                        )))
                                    }
                                }
                                Err(e) => Some(Err(e)),
                            }
                        } else {
                            None
                        }
                    };
                    return match check_and_resume {
                        Some(Ok((did_reopen, outcome))) => {
                            let reloaded = if did_reopen {
                                reload_under_write_lock(handle)
                            } else {
                                false
                            };
                            resume_outcome_json(handle, Some(outcome), reloaded)
                        }
                        Some(Err(e)) => {
                            invalidate_writable_cache(handle);
                            json_err_str(&e.to_string())
                        }
                        None => resume_outcome_json(handle, None, false),
                    };
                }
                "sync.set_device_info" => {
                    let val: Value = serde_json::from_str(payload_json).unwrap_or_else(|_| json!({}));
                    let dev_id = val
                        .get("deviceId")
                        .or_else(|| val.get("device_id"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                    let host_name = val
                        .get("hostName")
                        .or_else(|| val.get("host_name"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                    {
                        let mut di = handle
                            .inner
                            .device_info
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        *di = (dev_id.clone(), host_name.clone());
                    }
                    {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            store.set_device_info(dev_id.clone(), host_name.clone());
                        }
                    }
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "ok": true,
                                "deviceId": dev_id,
                                "hostName": host_name,
                            }
                        })
                        .to_string(),
                    );
                }
                "pack.import" => {
                    let val: Value =
                        serde_json::from_str(payload_json).unwrap_or_else(|_| json!({}));
                    let Some(raw_path) = val
                        .get("path")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        return json_err_str("pack.import: missing path");
                    };
                    let src_path = PathBuf::from(raw_path);
                    if !src_path.is_file() {
                        return json_err_str(&format!(
                            "pack.import: archive not found: {}",
                            src_path.display()
                        ));
                    }
                    let is_trove = is_trovepack_file(&src_path);
                    let is_eagle = !is_trove && is_eaglepack_file(&src_path);
                    if !is_trove && !is_eagle {
                        return json_err_str(
                            "pack.import: unsupported archive format (expected .trovepack or .eaglepack)",
                        );
                    }
                    let merge = val.get("merge").and_then(|v| v.as_bool()).unwrap_or(true);
                    let dry_run = val
                        .get("dryRun")
                        .or_else(|| val.get("dry_run"))
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let opt_dst = val
                        .get("dstPath")
                        .or_else(|| val.get("dst_path"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(PathBuf::from);

                    let cur_path = handle.read_lib().path.clone();
                    let target_is_current =
                        opt_dst.as_ref().is_none_or(|d| same_path(d, &cur_path));
                    let dst_path = if target_is_current {
                        cur_path
                    } else {
                        opt_dst.unwrap()
                    };

                    if target_is_current && !dry_run {
                        if !merge {
                            return json_err_str(
                                "pack.import: cannot overwrite active library with merge=false; pass dstPath for a new .trovelib",
                            );
                        }
                        {
                            let rlib = handle.read_lib();
                            if rlib.mode != LibraryMode::ManagedV1 || rlib.store.is_none() {
                                return json_err_str(
                                    "pack.import: 合并到当前资源库仅支持原生 .trovelib，请指定 dstPath 解包为独立资源库",
                                );
                            }
                            if rlib.is_offline_readonly {
                                invalidate_writable_cache(handle);
                                return json_err_str("拒绝写入：当前资源库处于离线只读预览态");
                            }
                            if let Some(ref mtx) = rlib.store {
                                let s = mtx.lock().unwrap_or_else(|e| e.into_inner());
                                if s.has_sync_conflict() {
                                    invalidate_writable_cache(handle);
                                    return json_err_str(&format!(
                                        "拒绝写入：检测到云同步冲突副本（{}），当前库已进入冲突只读保护态",
                                        s.sync_conflict_files().join(", ")
                                    ));
                                }
                                if !s.is_writable() {
                                    invalidate_writable_cache(handle);
                                    return json_err_str("拒绝写入：当前库处于只读保护态");
                                }
                            }
                            if let Err(e) = ensure_writable_for_lib(&rlib.path, Some(&*rlib), false)
                            {
                                invalidate_writable_cache(handle);
                                return json_err_str(&e.to_string());
                            }
                        }
                        handle.mark_self_write();
                        let suspend_err = {
                            let rlib = handle.read_lib();
                            if let Some(ref mtx) = rlib.store {
                                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                                store.suspend().err()
                            } else {
                                None
                            }
                        };
                        if let Some(e) = suspend_err {
                            invalidate_writable_cache(handle);
                            return json_err_str(&format!(
                                "pack.import: failed to suspend store: {e}"
                            ));
                        }
                    }

                    enum PackImportOut {
                        Trove(trove_migrate::TroveUnpackReport),
                        Eagle(trove_migrate::EaglePackReport),
                    }
                    let import_res = if is_trove {
                        unpack_trovepack_to_trovelib(
                            &src_path,
                            &dst_path,
                            TroveUnpackOptions {
                                merge_into_existing: merge,
                                dry_run,
                            },
                        )
                        .map(PackImportOut::Trove)
                    } else {
                        import_eaglepack_to_trovelib(
                            &src_path,
                            &dst_path,
                            MigrationOptions {
                                dry_run,
                                ..Default::default()
                            },
                        )
                        .map(PackImportOut::Eagle)
                    };

                    if target_is_current && !dry_run {
                        let _ = {
                            let rlib = handle.read_lib();
                            if let Some(ref mtx) = rlib.store {
                                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                                store.resume()
                            } else {
                                Ok(ResumeOutcome {
                                    resumed: false,
                                    inode_changed: false,
                                    data_version_changed: false,
                                    has_sync_conflict: false,
                                    conflict_files: Vec::new(),
                                    data_version: 0,
                                })
                            }
                        };
                    }

                    match import_res {
                        Ok(out) => {
                            let reloaded = if target_is_current && !dry_run {
                                handle.mark_self_write();
                                reload_under_write_lock(handle)
                            } else {
                                false
                            };
                            let lib_rev = handle.read_lib().rev;
                            let data = match out {
                                PackImportOut::Trove(rep) => json!({
                                    "ok": rep.ok,
                                    "kind": "trovepack",
                                    "dryRun": rep.dry_run,
                                    "srcPath": rep.src_path,
                                    "dstPath": rep.dst_path,
                                    "mergedIntoCurrent": target_is_current && !rep.dry_run,
                                    "createdNewLibrary": rep.created_new_library,
                                    "imported": rep.item_count,
                                    "skipped": 0,
                                    "folders": rep.folder_count,
                                    "totalBytes": rep.total_bytes,
                                    "elapsedMs": rep.elapsed_ms,
                                    "reloaded": reloaded,
                                    "libRev": lib_rev,
                                }),
                                PackImportOut::Eagle(rep) => json!({
                                    "ok": rep.ok,
                                    "kind": "eaglepack",
                                    "dryRun": rep.dry_run,
                                    "srcPath": rep.src_path,
                                    "dstPath": rep.dst_path,
                                    "mergedIntoCurrent": target_is_current && !rep.dry_run,
                                    "createdNewLibrary": rep.created_new_library,
                                    "imported": rep.imported_items,
                                    "skipped": rep.skipped_items,
                                    "folders": rep.folders_created,
                                    "totalBytes": rep.total_bytes,
                                    "elapsedMs": rep.elapsed_ms,
                                    "reloaded": reloaded,
                                    "libRev": lib_rev,
                                }),
                            };
                            return json_ok_str(data);
                        }
                        Err(e) => {
                            if target_is_current && !dry_run {
                                invalidate_writable_cache(handle);
                            }
                            return json_err_str(&e.to_string());
                        }
                    }
                }
                "export.bagit" => {
                    let val: Value =
                        serde_json::from_str(payload_json).unwrap_or_else(|_| json!({}));
                    let Some(raw_out) = val
                        .get("outDir")
                        .or_else(|| val.get("out_dir"))
                        .or_else(|| val.get("dstDir"))
                        .or_else(|| val.get("dst_dir"))
                        .or_else(|| val.get("path"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        return json_err_str("export.bagit: missing outDir");
                    };
                    let file_mode = val
                        .get("fileMode")
                        .or_else(|| val.get("file_mode"))
                        .or_else(|| val.get("mode"))
                        .and_then(Value::as_str)
                        .and_then(FileCopyMode::parse)
                        .unwrap_or(FileCopyMode::HardLink);
                    let opts = BagItExportOptions {
                        file_mode,
                        include_vault: val
                            .get("includeVault")
                            .or_else(|| val.get("include_vault"))
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        include_deleted: val
                            .get("includeDeleted")
                            .or_else(|| val.get("include_deleted"))
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        include_revisions: val
                            .get("includeRevisions")
                            .or_else(|| val.get("include_revisions"))
                            .and_then(Value::as_bool)
                            .unwrap_or(true),
                        source_organization: val
                            .get("sourceOrganization")
                            .or_else(|| val.get("source_organization"))
                            .or_else(|| val.get("org"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string),
                        dry_run: val
                            .get("dryRun")
                            .or_else(|| val.get("dry_run"))
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                    };
                    let (lib_path, lib_mode) = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            if let Ok(s) = mtx.lock() {
                                if s.is_writable() {
                                    let _ = s.checkpoint(false);
                                }
                            }
                        }
                        (rlib.path.clone(), rlib.mode)
                    };
                    if lib_mode == LibraryMode::EagleLegacy {
                        return json_err_str("export.bagit 仅支持原生 .trovelib / 原位库");
                    }
                    let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                    return match export_library_to_bagit(
                        &lib_path,
                        Path::new(raw_out),
                        opts,
                        Some(&state_dir),
                    ) {
                        Ok(rep) => match serde_json::to_value(rep) {
                            Ok(data) => json_ok_str(data),
                            Err(e) => json_err_str(&e.to_string()),
                        },
                        Err(e) => json_err_str(&e.to_string()),
                    };
                }
                "agent_proposal.reject" | "agent_proposal.cancel" | "agent_proposal.split" => {
                    let parsed: Value = serde_json::from_str(payload_json).unwrap_or(Value::Null);
                    let pid = parsed
                        .get("proposalId")
                        .or_else(|| parsed.get("proposal_id"))
                        .or_else(|| parsed.get("id"))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let Some(proposal_id) = pid else {
                        return json_err_str("缺少 proposalId");
                    };
                    let feedback = parsed
                        .get("feedback")
                        .or_else(|| parsed.get("reason"))
                        .and_then(Value::as_str);
                    let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                    let lib_id = {
                        let rlib = handle.read_lib();
                        trove_mcp::sandbox::resolve_sandbox_library_id(&rlib, &state_dir)
                    };
                    let sb = match trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id) {
                        Ok(s) => s,
                        Err(e) => return json_err_str(&e),
                    };
                    let res = match op_low.as_str() {
                        "agent_proposal.reject" => sb.reject_proposal(proposal_id, feedback),
                        "agent_proposal.split" => {
                            let Some(op_id) = parsed.get("opId").and_then(Value::as_str) else {
                                return json_err_str("missing opId");
                            };
                            sb.split_proposal(&handle.read_lib(), proposal_id, op_id)
                        }
                        _ => sb.cancel_proposal(proposal_id, feedback),
                    };
                    return match res {
                        Ok(prop) => json_ok_str(json!({
                            "ok": true,
                            "proposalId": prop.id,
                            "status": prop.status,
                            "feedback": prop.feedback,
                            "resolvedAtMs": prop.resolved_at_ms,
                        })),
                        Err(e) => json_err_str(&e),
                    };
                }
                "ocap.set_default_write_mode" => {
                    let parsed: Value = serde_json::from_str(payload_json).unwrap_or(Value::Null);
                    let raw_mode = parsed
                        .get("writeMode")
                        .or_else(|| parsed.get("write_mode"))
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let mode = match trove_mcp::ocap::CapWriteMode::parse(raw_mode) {
                        Ok(m) => m,
                        Err(e) => return json_err_str(&e),
                    };
                    let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                    let mut ks = match trove_mcp::ocap::CapKeyStore::load_or_create(&state_dir) {
                        Ok(k) => k,
                        Err(e) => return json_err_str(&e),
                    };
                    if let Err(e) = ks.set_default_write_mode(mode) {
                        return json_err_str(&e);
                    }
                    return json_ok_str(json!({
                        "ok": true,
                        "writeMode": mode.as_str(),
                    }));
                }
                "ocap.mint" => {
                    let parsed: Value = serde_json::from_str(payload_json).unwrap_or(Value::Null);
                    let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                    let ks = match trove_mcp::ocap::CapKeyStore::load_or_create(&state_dir) {
                        Ok(k) => k,
                        Err(e) => return json_err_str(&e),
                    };
                    let write_mode = match parsed
                        .get("writeMode")
                        .or_else(|| parsed.get("write_mode"))
                        .and_then(Value::as_str)
                    {
                        Some(s) => match trove_mcp::ocap::CapWriteMode::parse(s) {
                            Ok(m) => m,
                            Err(e) => return json_err_str(&e),
                        },
                        None => ks.default_write_mode,
                    };
                    let str_vec = |k1: &str, k2: &str| -> Vec<String> {
                        parsed
                            .get(k1)
                            .or_else(|| parsed.get(k2))
                            .and_then(Value::as_array)
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(|v| v.as_str().map(str::trim))
                                    .filter(|s| !s.is_empty())
                                    .map(str::to_string)
                                    .collect()
                            })
                            .unwrap_or_default()
                    };
                    let now_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis() as i64)
                        .unwrap_or(0);
                    let ttl_secs = parsed
                        .get("ttlSeconds")
                        .or_else(|| parsed.get("ttl_seconds"))
                        .and_then(Value::as_i64)
                        .filter(|&n| n > 0);
                    let mut claims = trove_mcp::ocap::CapabilityClaims::default();
                    if let Some(lbl) = parsed
                        .get("label")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        claims.label = lbl.to_string();
                    }
                    claims.write_mode = write_mode;
                    claims.libs = str_vec("libs", "libraryIds");
                    claims.folders = str_vec("folders", "folderIds");
                    let ops_in = str_vec("ops", "allowedOps");
                    if !ops_in.is_empty() {
                        claims.ops = ops_in;
                    }
                    let deny_in = str_vec("denyOps", "deny_ops");
                    if !deny_in.is_empty() {
                        claims.deny_ops = deny_in;
                    }
                    claims.allowed_roots = str_vec("allowedRoots", "allowed_roots");
                    if let Some(mx) = parsed
                        .get("maxItemsPerTx")
                        .or_else(|| parsed.get("max_items_per_tx"))
                        .and_then(Value::as_u64)
                    {
                        claims.max_items_per_tx = Some((mx as usize).max(1));
                    }
                    claims.exp_ms = ttl_secs.map(|s| now_ms.saturating_add(s.saturating_mul(1000)));
                    return match ks.mint_token(&claims) {
                        Ok(token) => json_ok_str(json!({
                            "ok": true,
                            "token": token,
                            "claims": claims,
                        })),
                        Err(e) => json_err_str(&e),
                    };
                }
                "ocap.revoke" => {
                    let parsed: Value = serde_json::from_str(payload_json).unwrap_or(Value::Null);
                    let Some(jti) = parsed
                        .get("jti")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        return json_err_str("缺少 jti");
                    };
                    let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                    let mut ks = match trove_mcp::ocap::CapKeyStore::load_or_create(&state_dir) {
                        Ok(k) => k,
                        Err(e) => return json_err_str(&e),
                    };
                    return match ks.revoke_jti(jti) {
                        Ok(revoked) => json_ok_str(json!({
                            "ok": true,
                            "jti": jti,
                            "revoked": revoked,
                            "revokedCount": ks.revoked_count(),
                        })),
                        Err(e) => json_err_str(&e),
                    };
                }
                "inplace.scan_network_changes" => {
                    let scan_res = {
                        let rlib = handle.read_lib();
                        if rlib.mode != LibraryMode::InPlace {
                            Ok(trove_store::NetworkDirScanReport::default())
                        } else if let Some(ref mtx) = rlib.store {
                            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            store.scan_network_changes()
                        } else {
                            Ok(trove_store::NetworkDirScanReport::default())
                        }
                    };
                    return match scan_res {
                        Ok(rep) => json_ok_str(json!({
                            "changedPaths": rep.changed_paths,
                            "fullScan": rep.full_scan,
                            "scannedDirs": rep.scanned_dirs,
                            "offline": rep.offline,
                        })),
                        Err(e) => json_err_str(&e.to_string()),
                    };
                }
                _ => {}
            }

            {
                let rlib = handle.read_lib();
                if rlib.mode == LibraryMode::EagleLegacy || rlib.store.is_none() {
                    return json_err_str("workflow_mutate 仅支持原生 .trovelib / 原位库");
                }
                if rlib.is_offline_readonly {
                    invalidate_writable_cache(handle);
                    return json_err_str("拒绝写入：当前原位库处于离线只读预览态");
                }
                if let Some(ref mtx) = rlib.store {
                    let s = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    if s.has_sync_conflict() {
                        invalidate_writable_cache(handle);
                        return json_err_str(&format!(
                            "拒绝写入：检测到云同步冲突副本（{}），当前库已进入冲突只读保护态",
                            s.sync_conflict_files().join(", ")
                        ));
                    }
                    if !s.is_writable() {
                        invalidate_writable_cache(handle);
                        return json_err_str("拒绝写入：当前库处于只读保护态");
                    }
                }
                if let Err(e) = ensure_writable_for_lib(&rlib.path, Some(&*rlib), false) {
                    invalidate_writable_cache(handle);
                    return json_err_str(&e.to_string());
                }
            }

            handle.mark_self_write();
            let op_low = op.trim().to_ascii_lowercase();

            if op_low == "storage.set_net_profile" {
                let parsed: Value = serde_json::from_str(payload_json).unwrap_or(Value::Null);
                let raw_profile = parsed
                    .get("profile")
                    .or_else(|| parsed.get("netProfile"))
                    .or_else(|| parsed.get("net_profile"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let Some(profile) = trove_store::NetProfile::parse(raw_profile) else {
                    return json_err_str("无效的 profile（仅支持 auto | on | off）");
                };
                let res = {
                    let rlib = handle.read_lib();
                    let Some(ref mtx) = rlib.store else {
                        return json_err_str("store unavailable");
                    };
                    let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    store
                        .set_net_profile(profile)
                        .map(|()| store.is_network_mount_readonly())
                };
                invalidate_writable_cache(handle);
                return match res {
                    Ok(network_mount_readonly) => json_ok_str(json!({
                        "ok": true,
                        "netProfile": profile.as_str(),
                        "networkMountReadonly": network_mount_readonly,
                    })),
                    Err(e) => json_err_str(&e.to_string()),
                };
            }

            if op_low == "agent_proposal.approve" {
                let parsed: Value = serde_json::from_str(payload_json).unwrap_or(Value::Null);
                let pid = parsed
                    .get("proposalId")
                    .or_else(|| parsed.get("proposal_id"))
                    .or_else(|| parsed.get("id"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let Some(proposal_id) = pid else {
                    return json_err_str("缺少 proposalId");
                };
                let op_ids = match parsed.get("opIds").or_else(|| parsed.get("op_ids")) {
                    Some(value) => match serde_json::from_value::<Vec<String>>(value.clone()) {
                        Ok(ids) if !ids.is_empty() => Some(ids),
                        _ => return json_err_str("invalid approval scope"),
                    },
                    None => None,
                };
                let feedback = parsed.get("feedback").and_then(Value::as_str);
                let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                let outcome = {
                    let rlib = handle.read_lib();
                    let Some(ref mtx) = rlib.store else {
                        return json_err_str("store unavailable");
                    };
                    let lib_id = trove_mcp::sandbox::resolve_sandbox_library_id(&rlib, &state_dir);
                    let sb = match trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id) {
                        Ok(s) => s,
                        Err(e) => return json_err_str(&e),
                    };
                    let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    trove_mcp::sandbox::approve_proposal_on_store(
                        &sb,
                        &mut store,
                        &rlib,
                        proposal_id,
                        op_ids.as_deref(),
                        feedback,
                    )
                };
                return match outcome {
                    Ok(res) => {
                        handle.mark_self_write();
                        let meta_changed = !res.touched_folder_ids.is_empty();
                        let lib_rev = {
                            let mut w = handle.write_lib();
                            if !res.touched_asset_ids.is_empty() || meta_changed {
                                if let Err(err) = w.sync_from_store_delta(
                                    &res.touched_asset_ids,
                                    meta_changed,
                                    Some(res.history.clone()),
                                ) {
                                    return crate::ffi_util::json_refresh_err(err);
                                }
                                w.rev
                            } else {
                                w.history_state = res.history.clone();
                                w.rev += 1;
                                w.rev
                            }
                        };
                        json_ok_str(json!({
                            "ok": true,
                            "proposalId": res.proposal_id,
                            "status": "approved",
                            "appliedOps": res.applied_ops,
                            "undoSeq": res.undo_seq,
                            "touchedAssetIds": res.touched_asset_ids,
                            "touchedFolderIds": res.touched_folder_ids,
                            "history": res.history,
                            "results": res.results,
                            "libRev": lib_rev,
                        }))
                    }
                    Err(e) => json_err_str(&e),
                };
            }

            enum WorkflowMutateOutcome {
                Revision {
                    data: Value,
                    touched_asset_ids: Vec<String>,
                    history: Option<trove_store::HistoryState>,
                    sync_safe_mode: bool,
                    xmp_mode: String,
                },
                Standard {
                    rep: trove_store::MutationReport,
                    extra_result: Option<Value>,
                    sync_safe_mode: bool,
                    xmp_mode: String,
                    ap_sync_state: Option<Value>,
                },
            }
            let mutate_res = {
                let rlib = handle.read_lib();
                let Some(ref mtx) = rlib.store else {
                    return json_err_str("store unavailable");
                };
                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(rev_res) = store.revisions_workflow_mutate_json(op, payload_json) {
                    rev_res.map(|(data, touched_asset_ids)| WorkflowMutateOutcome::Revision {
                        data,
                        touched_asset_ids,
                        history: store.history_state().ok(),
                        sync_safe_mode: store.is_sync_safe_mode(),
                        xmp_mode: store.xmp_mode().as_str().to_string(),
                    })
                } else {
                    store
                        .workflow_mutate_with_result_json(op, payload_json)
                        .map(|(rep, extra_result)| {
                            let sync_safe_mode = store.is_sync_safe_mode();
                            let xmp_mode = store.xmp_mode().as_str().to_string();
                            let ap_sync_state = if op_low == "apple_photos.reconcile_removals" {
                                store.apple_photos_persisted_sync_state_json()
                            } else {
                                None
                            };
                            WorkflowMutateOutcome::Standard {
                                rep,
                                extra_result,
                                sync_safe_mode,
                                xmp_mode,
                                ap_sync_state,
                            }
                        })
                }
            };

            match mutate_res {
                Ok(WorkflowMutateOutcome::Revision {
                    mut data,
                    touched_asset_ids,
                    history,
                    sync_safe_mode,
                    xmp_mode,
                }) => {
                    handle.mark_self_write();
                    let lib_rev = {
                        let mut w = handle.write_lib();
                        if !touched_asset_ids.is_empty() {
                            if let Err(err) = w.sync_from_store_delta(&touched_asset_ids, false, history.clone()) {
                                return crate::ffi_util::json_refresh_err(err);
                            }
                            w.rev
                        } else {
                            if let Some(h) = history.clone() {
                                w.history_state = h;
                            }
                            w.rev += 1;
                            w.rev
                        }
                    };
                    if let Some(m) = data.as_object_mut() {
                        m.insert("op".to_string(), json!(op_low));
                        m.insert("touchedAssetIds".to_string(), json!(touched_asset_ids));
                        if let Some(h) = history {
                            m.insert("history".to_string(), json!(h));
                        }
                        m.insert("syncSafeMode".to_string(), json!(sync_safe_mode));
                        m.insert("xmpMode".to_string(), json!(xmp_mode));
                        m.insert("libRev".to_string(), json!(lib_rev));
                    }
                    into_c_string(
                        json!({
                            "status": "success",
                            "data": data,
                        })
                        .to_string(),
                    )
                }
                Ok(WorkflowMutateOutcome::Standard {
                    rep,
                    extra_result,
                    sync_safe_mode,
                    xmp_mode,
                    ap_sync_state,
                }) => {
                    handle.mark_self_write();
                    let is_library_config_op = matches!(
                        op_low.as_str(),
                        "library.set_sync_safe_mode"
                            | "set_sync_safe_mode"
                            | "library.set_xmp_mode"
                            | "set_xmp_mode"
                            | "library.ensure_fts_index"
                            | "ensure_fts_index"
                    );
                    if is_library_config_op {
                        invalidate_writable_cache(handle);
                    }
                    let meta_changed = !rep.touched_folder_ids.is_empty()
                        || op_low.starts_with("folder_blueprint")
                        || op_low.starts_with("doc.")
                        || op_low.starts_with("vault_folders.")
                        || op_low == "apple_photos.configure"
                        || op_low == "apple_photos.sync_albums";
                    let lib_rev = {
                        let mut w = handle.write_lib();
                        if is_library_config_op {
                            w.refresh_sync_state();
                        }
                        if op_low == "ocr.clear" && rep.touched_asset_ids.is_empty() {
                            w.set_ocr_map(HashMap::new());
                            w.history_state = rep.history.clone();
                            w.rev
                        } else if !rep.touched_asset_ids.is_empty() || meta_changed {
                            if let Err(err) = w.sync_from_store_delta(
                                &rep.touched_asset_ids,
                                meta_changed,
                                Some(rep.history.clone()),
                            ) {
                                return crate::ffi_util::json_refresh_err(err);
                            }
                            w.rev
                        } else {
                            w.history_state = rep.history.clone();
                            w.rev += 1;
                            w.rev
                        }
                    };
                    // Human-priority lease invalidation: best-effort invalidate any conflicting
                    // active agent leases in `STATE_DIR/agent-sandbox/` without blocking human edits.
                    {
                        let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                        let rlib = handle.read_lib();
                        let lib_id =
                            trove_mcp::sandbox::resolve_sandbox_library_id(&rlib, &state_dir);
                        let sb_path = state_dir
                            .join("agent-sandbox")
                            .join(format!("{lib_id}.sqlite"));
                        if sb_path.is_file() {
                            if let Ok(sb) = trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id)
                            {
                                let mut keys: Vec<String> = Vec::new();
                                for fid in &rep.touched_folder_ids {
                                    keys.push(format!("folder:{fid}"));
                                }
                                for aid in rep.touched_asset_ids.iter().take(64) {
                                    keys.push(format!("asset:{aid}"));
                                }
                                if let Ok(pv) = serde_json::from_str::<Value>(payload_json) {
                                    if let Some(aid) = pv
                                        .get("assetId")
                                        .or_else(|| pv.get("asset_id"))
                                        .and_then(Value::as_str)
                                    {
                                        keys.push(format!("asset:{aid}"));
                                    }
                                    if let Some(fid) = pv
                                        .get("folderId")
                                        .or_else(|| pv.get("folder_id"))
                                        .and_then(Value::as_str)
                                    {
                                        keys.push(format!("folder:{fid}"));
                                    }
                                    if op_low.starts_with("moodboard") {
                                        if let Some(mb_id) = pv
                                            .get("id")
                                            .or_else(|| pv.get("moodboardId"))
                                            .and_then(Value::as_str)
                                        {
                                            keys.push(format!("moodboard:{mb_id}"));
                                        }
                                    }
                                }
                                if !keys.is_empty() {
                                    let _ = sb.invalidate_leases_for_human(&keys);
                                }
                            }
                        }
                    }
                    let mut data = json!({
                        "seq": rep.seq,
                        "op": rep.op,
                        "label": rep.label,
                        "touchedAssetIds": rep.touched_asset_ids,
                        "touchedFolderIds": rep.touched_folder_ids,
                        "history": rep.history,
                        "syncSafeMode": sync_safe_mode,
                        "xmpMode": xmp_mode,
                        "libRev": lib_rev,
                    });
                    if let Some(Value::Object(extra_map)) = extra_result {
                        if let Some(m) = data.as_object_mut() {
                            for (k, v) in extra_map {
                                m.insert(k, v);
                            }
                        }
                    }
                    if op_low == "apple_photos.reconcile_removals" {
                        if let Some(m) = data.as_object_mut() {
                            m.insert("removed".to_string(), json!(rep.touched_asset_ids.len()));
                            if let Some(st) = ap_sync_state {
                                m.insert("syncState".to_string(), st);
                            }
                        }
                    } else if op_low == "apple_photos.set_palettes" {
                        if let Some(m) = data.as_object_mut() {
                            m.insert("updated".to_string(), json!(rep.touched_asset_ids.len()));
                        }
                    }
                    let out = json!({
                        "status": "success",
                        "data": data,
                    });
                    into_c_string(out.to_string())
                }
                Err(e) => {
                    invalidate_writable_cache(handle);
                    json_err_str(&e.to_string())
                }
            }
        },
    )
}
