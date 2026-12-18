//! Library creation, probing, history/redo, WAL checkpoint, Eagle migration, and In-Place open/reconcile C-ABI exports.

use serde_json::{json, Value};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use trove_core::platform::state_dir_default;
use trove_core::{Library, LibraryMode};
use trove_migrate::{MigrationHandle, MigrationOptions};
use trove_store::{probe_library, HistoryState, InPlaceOpenOptions, Store};
use trove_write::journal::latest_journal;
use trove_write::store_ops::redo_managed;

use crate::{
    clear_last_error, cstr_opt, ffi_guard, ffi_guard_else, into_c_string,
    invalidate_writable_cache, json_err_str, json_ok_str, reconcile_inplace_two_phase,
    resolve_ffi_state_dir, set_last_error, wrap_opened_lib, TroveLib,
};

pub struct TroveMigrateJob {
    handle: MigrationHandle,
}

/// Compute authoritative Undo/Redo history state for either `.trovelib` (`ManagedV1`/`InPlace`)
/// or legacy Eagle `.library` (probing `m2-journal`).
pub(crate) fn history_state_for_lib(handle: &TroveLib, l: &trove_core::Library) -> HistoryState {
    if l.mode != LibraryMode::EagleLegacy {
        if let Some(ref mtx) = l.store {
            if let Ok(guard) = mtx.lock() {
                if let Ok(h) = guard.history_state() {
                    return h;
                }
            }
        }
        return l.history_state.clone();
    }
    let jdir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref()).join("m2-journal");
    let can_undo = latest_journal(&jdir, Some(&l.path)).is_some();
    HistoryState {
        cursor: 0,
        can_undo,
        can_redo: false,
        undo_label: if can_undo {
            Some("上一步操作".to_string())
        } else {
            None
        },
        redo_label: None,
    }
}

/// Create a brand-new empty native `.trovelib` package (`manifest.json` + `catalog.sqlite` + `media/` + `attachments/`).
/// `name_utf8` accepts either a plain display name OR a JSON options object `{"name": "...", "syncSafeMode": true|false}`.
#[no_mangle]
pub extern "C" fn trove_lib_create_managed_json(
    path_utf8: *const c_char,
    name_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_create_managed_json"),
        || {
            let Some(raw_path) = cstr_opt(path_utf8) else {
                return json_err_str("missing path");
            };
            let target = PathBuf::from(raw_path);
            let default_name = target
                .file_stem()
                .and_then(|s| s.to_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Trove");
            let raw_name = cstr_opt(name_utf8).map(str::trim).unwrap_or("");
            let (name, sync_safe_opt) = if raw_name.starts_with('{') {
                if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw_name) {
                    let parsed_name = obj
                        .get("name")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(default_name)
                        .to_string();
                    let parsed_ss = obj
                        .get("syncSafeMode")
                        .or_else(|| obj.get("sync_safe_mode"))
                        .and_then(|v| v.as_bool());
                    (parsed_name, parsed_ss)
                } else {
                    (raw_name.to_string(), None)
                }
            } else if !raw_name.is_empty() {
                (raw_name.to_string(), None)
            } else {
                (default_name.to_string(), None)
            };

            match Store::create_managed_with_options(&target, &name, sync_safe_opt) {
                Ok(store) => {
                    let lib_id = store.library_id().to_string();
                    let sync_safe_mode = store.is_sync_safe_mode();
                    let canon = std::fs::canonicalize(&target).unwrap_or(target);
                    let cloud_provider = trove_store::cloud_provider_for_path(&canon);
                    let payload = json!({
                        "status": "success",
                        "data": {
                            "path": canon.to_string_lossy(),
                            "libraryId": lib_id,
                            "library_key": lib_id,
                            "name": name,
                            "libraryKind": "trove_managed",
                            "formatVersion": trove_store::SCHEMA_VERSION,
                            "syncSafeMode": sync_safe_mode,
                            "isCloudSyncedPath": cloud_provider.is_some(),
                            "cloudProvider": cloud_provider,
                        }
                    });
                    into_c_string(payload.to_string())
                }
                Err(e) => json_err_str(&e.to_string()),
            }
        },
    )
}

/// Probe any path and classify it as `trove_managed`, `eagle_legacy`, `in_place`, or `plain_dir`,
/// including sync conflict detection and item/folder/tag counts.
#[no_mangle]
pub extern "C" fn trove_lib_probe_json(
    path_utf8: *const c_char,
    state_dir_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_probe_json"),
        || {
            let Some(raw_path) = cstr_opt(path_utf8) else {
                return json_err_str("missing path");
            };
            let sdir_opt = cstr_opt(state_dir_utf8).map(PathBuf::from);
            let probe = probe_library(Path::new(raw_path), sdir_opt.as_deref());
            match serde_json::to_string(&probe) {
                Ok(s) => into_c_string(s),
                Err(e) => json_err_str(&e.to_string()),
            }
        },
    )
}

/// Execute true transactional Redo (`⇧⌘Z`) on `.trovelib` libraries with incremental in-memory sync.
#[no_mangle]
pub extern "C" fn trove_redo_json(lib: *mut TroveLib) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_redo_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let handle = unsafe { &*lib };
            let _wguard = handle.lock_write();
            let (lib_path, mode) = {
                let r = handle.read_lib();
                (r.path.clone(), r.mode)
            };
            if mode == LibraryMode::EagleLegacy {
                return json_err_str(
                    "当前 Eagle 兼容库不支持重做（Redo），升级为 .trovelib 后即可体验无限级撤销与重做",
                );
            }
            handle.mark_self_write();
            let redo_res = {
                let rlib = handle.read_lib();
                redo_managed(&lib_path, Some(&*rlib), false)
            };
            match redo_res {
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
            }
        },
    )
}

/// Return current Undo/Redo stack state (`cursor`, `canUndo`, `canRedo`, `undoLabel`, `redoLabel`).
#[no_mangle]
pub extern "C" fn trove_lib_history_state_json(lib: *const TroveLib) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let h = history_state_for_lib(handle, &l);
        let payload = json!({
            "cursor": h.cursor,
            "canUndo": h.can_undo,
            "canRedo": h.can_redo,
            "undoLabel": h.undo_label.unwrap_or_default(),
            "redoLabel": h.redo_label.unwrap_or_default(),
        });
        into_c_string(payload.to_string())
    })
}

/// Flush SQLite WAL back into `catalog.sqlite` (`PRAGMA wal_checkpoint(TRUNCATE|PASSIVE)`).
/// Safe no-op returning `true` for legacy Eagle `.library` bundles.
#[no_mangle]
pub extern "C" fn trove_lib_checkpoint(lib: *mut TroveLib, truncate: bool) -> bool {
    ffi_guard(false, || {
        if lib.is_null() {
            return false;
        }
        let handle = unsafe { &*lib };
        let _wguard = handle.lock_write();
        let l = handle.read_lib();
        let Some(ref mtx) = l.store else {
            return true;
        };
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store.checkpoint(truncate).is_ok()
    })
}

/// Spawn an asynchronous Eagle `.library` -> `.trovelib` migration job on a background thread.
/// Returns `NULL` on immediate path/option validation failure.
#[no_mangle]
pub extern "C" fn trove_migrate_eagle_start(
    src_utf8: *const c_char,
    dst_utf8: *const c_char,
    state_dir_utf8: *const c_char,
    opts_json_utf8: *const c_char,
) -> *mut TroveMigrateJob {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(src) = cstr_opt(src_utf8) else {
            return std::ptr::null_mut();
        };
        let Some(dst) = cstr_opt(dst_utf8) else {
            return std::ptr::null_mut();
        };
        let state_dir_opt = cstr_opt(state_dir_utf8).map(PathBuf::from);
        let opts: MigrationOptions = match cstr_opt(opts_json_utf8) {
            Some(s) => match serde_json::from_str::<MigrationOptions>(s) {
                Ok(o) => o,
                Err(_) => {
                    // Tolerate empty `{}` or partial option dicts gracefully
                    serde_json::from_str::<Value>(s)
                        .ok()
                        .and_then(|v| serde_json::from_value::<MigrationOptions>(v).ok())
                        .unwrap_or_default()
                }
            },
            None => MigrationOptions::default(),
        };
        match MigrationHandle::start(Path::new(src), Path::new(dst), state_dir_opt.as_deref(), opts)
        {
            Ok(handle) => Box::into_raw(Box::new(TroveMigrateJob { handle })),
            Err(e) => {
                set_last_error("migrate_start_failed", &e.to_string(), Some(src));
                std::ptr::null_mut()
            }
        }
    })
}

/// Poll live migration progress as JSON matching Swift `MigrationPollSnapshot`.
#[no_mangle]
pub extern "C" fn trove_migrate_poll_json(job: *const TroveMigrateJob) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if job.is_null() {
            return std::ptr::null_mut();
        }
        let j = unsafe { &*job };
        into_c_string(j.handle.poll_json())
    })
}

/// Request cooperative cancellation of a running Eagle migration job.
#[no_mangle]
pub extern "C" fn trove_migrate_cancel(job: *mut TroveMigrateJob) {
    ffi_guard((), || {
        if job.is_null() {
            return;
        }
        let j = unsafe { &*job };
        j.handle.cancel();
    });
}

/// Cancel (if still running), join background worker thread, and free the migration job handle.
#[no_mangle]
pub extern "C" fn trove_migrate_free(job: *mut TroveMigrateJob) {
    ffi_guard((), || {
        if !job.is_null() {
            unsafe {
                drop(Box::from_raw(job));
            }
        }
    });
}

// ============================================================================
// M3 C-ABI Exports (+4 -> 67 total): In-Place & SQLite v7 Workflow
// ============================================================================

/// Open (or initialize) an In-Place library stored strictly outside the mounted directory under
/// `<state_dir>/inplace/<library_id>/catalog.sqlite`.
/// Offline / unmounted registered volumes open in read-only preview mode (`writable = false`).
#[no_mangle]
pub extern "C" fn trove_lib_open_inplace(
    root_dir_utf8: *const c_char,
    state_dir_utf8: *const c_char,
    options_json_utf8: *const c_char,
) -> *mut TroveLib {
    ffi_guard(std::ptr::null_mut(), || {
        clear_last_error();
        let Some(root_raw) = cstr_opt(root_dir_utf8) else {
            set_last_error("invalid_arg", "trove_lib_open_inplace: missing root_dir", None);
            return std::ptr::null_mut();
        };
        let state_dir = cstr_opt(state_dir_utf8)
            .map(PathBuf::from)
            .unwrap_or_else(|| state_dir_default(None));
        let opts: InPlaceOpenOptions = match cstr_opt(options_json_utf8) {
            Some(s) => serde_json::from_str::<InPlaceOpenOptions>(s).unwrap_or_default(),
            None => InPlaceOpenOptions::default(),
        };
        let lib = match Library::open_inplace(Path::new(root_raw), &state_dir, &opts) {
            Ok(l) => l,
            Err(e) => {
                set_last_error("inplace_open_failed", &e, Some(root_raw));
                return std::ptr::null_mut();
            }
        };
        wrap_opened_lib(lib, Some(state_dir.join("libindex")))
    })
}

/// Run deterministic incremental or full reconciliation on an open `InPlace` library in TWO PHASES:
/// Phase 1 runs lock-free disk walk + EXIF/AI/XMP probing outside all `Library` locks so UI frames
/// never stall; Phase 2 commits the prepared plan under a short write lock.
#[no_mangle]
pub extern "C" fn trove_lib_reconcile_paths_json(
    lib: *mut TroveLib,
    changed_paths_json_utf8: *const c_char,
    full_scan: bool,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_reconcile_paths_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let changed_paths: Vec<String> = match cstr_opt(changed_paths_json_utf8) {
                Some(raw) => match serde_json::from_str::<Vec<String>>(raw) {
                    Ok(v) => v,
                    Err(e) => {
                        return json_err_str(&format!("invalid changed_paths_json array: {e}"));
                    }
                },
                None => Vec::new(),
            };

            let handle = unsafe { &*lib };
            match reconcile_inplace_two_phase(&handle.inner, &changed_paths, full_scan, false, true)
            {
                Ok(Some((rep, lib_rev))) => json_ok_str(json!({
                    "scanned": rep.scanned,
                    "added": rep.added,
                    "updated": rep.updated,
                    "moved": rep.moved,
                    "relinked": rep.relinked,
                    "restored": rep.restored,
                    "missing": rep.missing,
                    "removed": rep.missing,
                    "unchanged": rep.unchanged,
                    "skippedIgnored": rep.skipped_ignored,
                    "skippedCloudEvicted": rep.skipped_cloud_evicted,
                    "foldersAdded": rep.folders_added,
                    "foldersRemoved": rep.folders_removed,
                    "offline": rep.offline,
                    "offlineReadOnly": rep.offline,
                    "fullScan": rep.full_scan,
                    "elapsedMs": rep.elapsed_ms,
                    "touchedIds": rep.touched_ids,
                    "touchedFolderIds": rep.touched_folder_ids,
                    "foldersChanged": rep.folders_changed,
                    "libRev": lib_rev,
                })),
                Ok(None) => json_err_str("not an In-Place library"),
                Err(trove_core::library::ReconcileError::Refresh(e)) => crate::ffi_util::json_refresh_err(e),
                Err(trove_core::library::ReconcileError::BeforeCommit(msg)) => json_err_str(&msg),
            }
        },
    )
}
