//! Native `.trovelib` (`LibraryMode::ManagedV1`) & `InPlace` ACID write engine backed by `trove-store`.
//!
//! Domain actions, `item.update`, `taggroup.*`, `savedfilter.*`, `undo`, and true `redo`
//! commit in single SQLite transactions with row-level symmetric `undo_log` entries, zero
//! Eagle-41595/`libproc` probing, and zero per-item JSON file I/O.

use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;
use std::path::Path;
use trove_core::platform::state_dir_default;
use trove_core::{detect_library_mode, Library, LibraryMode};
use trove_store::{probe_library, HistoryState, InPlaceOpenOptions, LibraryKind, Store, StoreError};
use crate::atomic::{WResult, WriteError};
use crate::guard::{acquire_write_lock_for_lib, ensure_writable_for_lib};
use crate::meta_tx::op_result;

mod assets;
mod edits;
mod folders;
mod tags;
mod saved_filters;
mod rename;
mod trash;
mod relink;
mod maintenance;
mod imports;
mod duplicates;
#[cfg(test)]
mod tests;

pub use assets::*;
pub use edits::*;
pub use folders::*;
pub use tags::*;
pub use saved_filters::*;
pub use rename::*;
pub use trash::*;
pub use relink::*;
pub use maintenance::*;
pub use imports::*;
pub use duplicates::*;

/// Returns `true` if `lib` is a native `.trovelib` package or a registered `InPlace` directory.
#[inline]
pub fn is_managed_v1(lib: &Path) -> bool {
    match detect_library_mode(lib) {
        Some(LibraryMode::ManagedV1) | Some(LibraryMode::InPlace) => true,
        Some(LibraryMode::EagleLegacy) => false,
        None => {
            probe_library(lib, Some(&state_dir_default(None))).library_kind == LibraryKind::InPlace
        }
    }
}

/// Returns `true` if the library (either via an open handle or on disk) is backed by `trove-store`
/// (`ManagedV1` or `InPlace`).
#[inline]
pub fn is_store_backed(lib: &Path, loaded_lib: Option<&Library>) -> bool {
    loaded_lib.is_some_and(|l| l.mode != LibraryMode::EagleLegacy) || is_managed_v1(lib)
}

pub(crate) fn map_store_err(e: StoreError) -> WriteError {
    match e {
        StoreError::NotFound(m) => WriteError::BadRequest(m),
        StoreError::InvalidArgument(m) => WriteError::BadRequest(m),
        StoreError::Conflict(m) => WriteError::Refused(m),
        StoreError::UnsupportedSchemaVersion(v) => {
            WriteError::Refused(format!("不支持的 .trovelib schema 版本：{v}"))
        }
        StoreError::Sql(e) => WriteError::Io(format!("sqlite error: {e}")),
        StoreError::Io(e) => WriteError::Io(format!("io error: {e}")),
        StoreError::Json(e) => WriteError::Io(format!("json error: {e}")),
    }
}

pub(crate) fn map_store_err_not_found(e: StoreError) -> WriteError {
    match e {
        StoreError::NotFound(m) => WriteError::NotFound(m),
        other => map_store_err(other),
    }
}

pub(crate) fn ensure_store_v3(
    lib: &Path,
    loaded_lib: Option<&Library>,
    action: &str,
) -> WResult<()> {
    if !is_store_backed(lib, loaded_lib) {
        return Err(WriteError::Refused(format!(
            "{action} 仅支持 .trovelib 或原位（In-Place）目录库，不支持只读旧版 Eagle .library"
        )));
    }
    Ok(())
}

/// Canonicalize `lib`, enforce conflict/write guards, acquire the exclusive per-library `flock`,
/// and run `f(store, &lib_canon)` against the managed/in-place `Store`.
pub(crate) fn with_locked_writable_store<T, F>(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
    f: F,
) -> WResult<T>
where
    F: FnOnce(&mut Store, &Path) -> WResult<T>,
{
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    if let Some(library) = loaded_lib {
        if library.has_sync_conflict {
            return Err(sync_conflict(&library.conflict_files));
        }
    } else {
        let (dirs, _) = maintenance::resolve_conflict_scan_targets(&lib, None);
        let mut conflicts: Vec<_> = dirs
            .iter()
            .flat_map(|dir| trove_store::scan_sync_conflict_files(dir))
            .collect();
        if !conflicts.is_empty() {
            conflicts.sort();
            conflicts.dedup();
            return Err(sync_conflict(&conflicts));
        }
    }
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;
    with_managed_store(&lib, loaded_lib, |store| {
        // Check the state on the same locked handle that executes the write.
        if !store.is_writable() {
            return Err(if store.has_sync_conflict() {
                sync_conflict(store.sync_conflict_files())
            } else {
                WriteError::Refused("拒绝写入：当前库处于只读保护或离线预览态".into())
            });
        }
        f(store, &lib)
    })
}

pub(crate) fn store_op_result(
    updated: usize,
    touched: Vec<String>,
    extra: Value,
    history: HistoryState,
) -> Value {
    let mut out = op_result(updated, None, vec![], vec![], touched, extra);
    if let Some(o) = out.as_object_mut() {
        o.insert("history".into(), json!(history));
    }
    out
}

fn clean_nonempty_unique_ids(ids: &[String]) -> Vec<String> {
    let mut clean = Vec::with_capacity(ids.len());
    let mut seen = HashSet::with_capacity(ids.len());
    for id in ids {
        let s = id.trim();
        if !s.is_empty() && seen.insert(s.to_string()) {
            clean.push(s.to_string());
        }
    }
    clean
}

fn sync_conflict(files: &[String]) -> WriteError {
    WriteError::Refused(format!(
        "拒绝写入：检测到云同步冲突副本（{}），当前库处于只读保护态，请先手工核对并清理冲突副本",
        files.join(", ")
    ))
}

/// Execute `f` against the already-open `Store` inside `loaded_lib` when available,
/// falling back to opening `Store::open_managed(lib)` or `Store::open_inplace_in_state_dir` on demand.
pub fn with_managed_store<T, F>(lib: &Path, loaded_lib: Option<&Library>, f: F) -> WResult<T>
where
    F: FnOnce(&mut Store) -> WResult<T>,
{
    if let Some(l) = loaded_lib {
        if let Some(ref mtx) = l.store {
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            return f(&mut guard);
        }
    }
    if detect_library_mode(lib) == Some(LibraryMode::ManagedV1) {
        let mut store = Store::open_managed(lib).map_err(map_store_err)?;
        return f(&mut store);
    }
    let sdir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    let opts = InPlaceOpenOptions {
        initial_scan: Some(false),
        ..Default::default()
    };
    let mut store = Store::open_inplace_in_state_dir(lib, &sdir, &opts).map_err(map_store_err)?;
    f(&mut store)
}
