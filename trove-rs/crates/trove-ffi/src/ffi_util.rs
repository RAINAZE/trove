//! Shared internal C-ABI marshaling, guard, handle-wrapping, slab-packing, and
//! two-phase In-Place reconciliation utilities for `trove-ffi`.

use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Instant;
use trove_core::{Library, LibraryMode};
use trove_store::ReconcileReport;
use trove_write::ensure_writable_for_lib;

use crate::{
    set_last_error, sync_state_for_lib, OwnedIdBlob, TroveIdBlob, TroveLib, TroveLibInner,
    ViewMetaState,
};

/// Catch any Rust panic before it can unwind across an `extern "C"` FFI boundary.
#[inline]
pub(crate) fn ffi_guard<T, F>(fallback: T, f: F) -> T
where
    F: FnOnce() -> T,
{
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(fallback)
}

/// Catch any Rust panic with a lazily-constructed fallback (avoids allocating CStrings on happy paths).
#[inline]
pub(crate) fn ffi_guard_else<T, F, E>(fallback: E, f: F) -> T
where
    F: FnOnce() -> T,
    E: FnOnce() -> T,
{
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| fallback())
}

#[inline]
pub(crate) fn cstr_opt<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p).to_str().ok() }.filter(|s| !s.is_empty())
}

#[inline]
pub(crate) fn into_c_string(s: String) -> *mut c_char {
    CString::new(s).map(|c| c.into_raw()).unwrap_or(std::ptr::null_mut())
}

#[inline]
pub(crate) fn json_ok_str(data: Value) -> *mut c_char {
    into_c_string(json!({"status": "success", "data": data}).to_string())
}

pub(crate) fn json_refresh_err(err: impl std::fmt::Display) -> *mut c_char {
    let message = trove_core::library::committed_refresh_message(err);
    json_committed_err(&message)
}

pub(crate) fn json_committed_err(message: &str) -> *mut c_char {
    let code = trove_write::response::COMMITTED_REFRESH_FAILED;
    set_last_error(code, message, None);
    into_c_string(trove_write::response::error_payload(code, message).to_string())
}

pub(crate) fn json_err_str(msg: &str) -> *mut c_char {
    set_last_error("error", msg, None);
    let body = serde_json::to_string(&json!({"status": "error", "message": msg}))
        .unwrap_or_else(|_| r#"{"status":"error","message":"internal error"}"#.to_string());
    into_c_string(body)
}

#[allow(dead_code)]
pub(crate) fn parse_json_cstr<T: DeserializeOwned>(
    p: *const c_char,
    default_raw: &str,
) -> Result<T, String> {
    let raw = cstr_opt(p).unwrap_or(default_raw);
    serde_json::from_str::<T>(raw).map_err(|e| e.to_string())
}

#[inline]
#[allow(dead_code)]
pub(crate) fn with_lib_read<R>(lib: *const TroveLib, fallback: R, f: impl FnOnce(&Library) -> R) -> R {
    if lib.is_null() {
        return fallback;
    }
    let handle = unsafe { &*lib };
    let guard = handle.read_lib();
    f(&guard)
}

#[inline]
#[allow(dead_code)]
pub(crate) fn with_lib_write<R>(
    lib: *mut TroveLib,
    fallback: R,
    f: impl FnOnce(&mut Library) -> R,
) -> R {
    if lib.is_null() {
        return fallback;
    }
    let handle = unsafe { &*lib };
    let mut guard = handle.write_lib();
    f(&mut guard)
}

/// Wrap an opened [`Library`] into a heap-allocated C-ABI [`TroveLib`] handle with
/// pre-warmed writable state cache.
pub(crate) fn wrap_opened_lib(lib: Library, cache_dir: Option<PathBuf>) -> *mut TroveLib {
    let (_, has_conflict, _, _, _) = sync_state_for_lib(&lib);
    let store_ok = lib
        .store
        .as_ref()
        .is_none_or(|mtx| mtx.lock().unwrap_or_else(|e| e.into_inner()).is_writable());
    let writable = !lib.is_offline_readonly
        && !has_conflict
        && store_ok
        && ensure_writable_for_lib(&lib.path, Some(&lib), false).is_ok();
    Box::into_raw(Box::new(TroveLib {
        inner: Arc::new(TroveLibInner {
            write_mutex: Mutex::new(()),
            lib: RwLock::new(lib),
            cache_dir,
            writable_cache: Mutex::new(Some((Instant::now(), writable))),
            smart_folder_counts_cache: Mutex::new(None),
            view_meta: RwLock::new(ViewMetaState::default()),
            last_self_write_ms: AtomicU64::new(0),
            device_info: Mutex::new((None, None)),
        }),
    }))
}

/// Pack `(offsets, data, count)` into a heap-owned `TroveIdBlob` freed via `trove_id_blob_free`.
pub(crate) fn pack_id_blob(offsets: Vec<u32>, data: Vec<u8>, count: usize) -> *mut TroveIdBlob {
    let offsets_box = offsets.into_boxed_slice();
    let data_box = data.into_boxed_slice();
    let offsets_ptr = offsets_box.as_ptr();
    let data_ptr = if data_box.is_empty() {
        std::ptr::null()
    } else {
        data_box.as_ptr()
    };
    let data_len = data_box.len();
    let owned = Box::new(OwnedIdBlob {
        result: TroveIdBlob {
            offsets: offsets_ptr,
            data: data_ptr,
            count,
            data_len,
        },
        _offsets: offsets_box,
        _data: data_box,
    });
    Box::into_raw(owned) as *mut TroveIdBlob
}

/// Two-phase lock-free In-Place reconciliation:
/// - Phase 1 snapshots prep info under a brief read lock, then walks & probes disk completely lock-free.
/// - Phase 2 commits the prepared plan under a short serialized write lock.
///
/// When `skip_if_not_inplace` is true, returns `Ok(None)` if the library is not in `InPlace` mode.
pub(crate) fn reconcile_inplace_two_phase(
    inner: &TroveLibInner,
    changed_paths: &[String],
    full_scan: bool,
    skip_if_not_inplace: bool,
    invalidate_writable: bool,
) -> Result<Option<(ReconcileReport, u64)>, trove_core::library::ReconcileError> {
    let (db_path, root_dir, lib_name) = {
        let r = inner.read_lib();
        if skip_if_not_inplace && r.mode != LibraryMode::InPlace {
            return Ok(None);
        }
        r.inplace_reconcile_prep_info()?
    };
    let plan = Library::prepare_reconcile_inplace_lockfree(
        &db_path,
        &root_dir,
        &lib_name,
        changed_paths,
        full_scan,
    )?;
    let _wguard = inner.lock_write();
    let (rep, rev) = {
        let mut w = inner.write_lib();
        if skip_if_not_inplace && w.mode != LibraryMode::InPlace {
            return Ok(None);
        }
        inner.mark_self_write();
        let rep = w.commit_reconcile_inplace_plan(plan);
        inner.mark_self_write();
        (rep, w.rev)
    };
    if invalidate_writable {
        inner.invalidate_writable_cache();
    }
    Ok(Some((rep?, rev)))
}

#[cfg(test)]
mod tests;
