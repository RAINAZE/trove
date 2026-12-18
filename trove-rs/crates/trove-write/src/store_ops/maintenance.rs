use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::platform::{path_is_inside, state_dir_default};
use trove_core::{Library, LibraryMode};
use trove_store::Store;
use crate::atomic::{ts_name, WResult, WriteError};
use crate::guard::acquire_write_lock_for_lib;
use super::{map_store_err, with_locked_writable_store, with_managed_store};

fn snapshots_dir_for_store(store: &Store, loaded_lib: Option<&Library>) -> PathBuf {
    let sdir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    sdir.join("snapshots").join(store.library_id())
}

pub fn snapshot_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    dst_path: &str,
    _force: bool,
) -> WResult<Value> {
    let raw = dst_path.trim();
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    with_managed_store(&lib_canon, loaded_lib, |store| {
        let dst = if raw.is_empty() {
            let sdir = snapshots_dir_for_store(store, loaded_lib);
            fs::create_dir_all(&sdir).map_err(|e| WriteError::Io(e.to_string()))?;
            sdir.join(format!("snapshot-{}.sqlite", ts_name()))
        } else {
            let p = PathBuf::from(raw);
            if !p.is_absolute() {
                return Err(WriteError::BadRequest(format!(
                    "snapshot.create：path 必须是库外绝对路径（收到 {raw:?}）"
                )));
            }
            if path_is_inside(&p, &lib_canon) {
                return Err(WriteError::BadRequest(
                    "snapshot.create：快照文件不能写入库目录内".into(),
                ));
            }
            if p.exists() {
                return Err(WriteError::BadRequest(format!(
                    "snapshot.create：目标快照文件已存在：{}",
                    p.display()
                )));
            }
            if let Some(parent) = p.parent() {
                fs::create_dir_all(parent).map_err(|e| WriteError::Io(e.to_string()))?;
            }
            p
        };
        store
            .create_snapshot_vacuum_into(&dst)
            .map_err(map_store_err)?;
        let bytes = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
        Ok(json!({
            "path": dst.to_string_lossy().into_owned(),
            "name": dst.file_name().and_then(|s| s.to_str()).unwrap_or(""),
            "bytes": bytes,
            "libraryId": store.library_id(),
            "mode": store.mode().as_str(),
        }))
    })
}

pub fn snapshot_list_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    dir_override: Option<&str>,
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    with_managed_store(&lib_canon, loaded_lib, |store| {
        let dir = match dir_override.map(str::trim).filter(|s| !s.is_empty()) {
            Some(d) => PathBuf::from(d),
            None => snapshots_dir_for_store(store, loaded_lib),
        };
        let mut items: Vec<(i64, Value)> = Vec::new();
        if dir.is_dir() {
            if let Ok(rd) = fs::read_dir(&dir) {
                for entry in rd.flatten() {
                    let p = entry.path();
                    if !p.is_file() {
                        continue;
                    }
                    let ext = p
                        .extension()
                        .and_then(|s| s.to_str())
                        .map(|s| s.to_ascii_lowercase())
                        .unwrap_or_default();
                    if ext != "sqlite" && ext != "db" {
                        continue;
                    }
                    let md = fs::metadata(&p).ok();
                    let bytes = md.as_ref().map(|m| m.len()).unwrap_or(0);
                    let mtime_ms = md
                        .as_ref()
                        .and_then(|m| m.modified().ok())
                        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                        .map(|d| d.as_millis() as i64)
                        .unwrap_or(0);
                    items.push((
                        mtime_ms,
                        json!({
                            "name": p.file_name().and_then(|s| s.to_str()).unwrap_or(""),
                            "path": p.to_string_lossy().into_owned(),
                            "bytes": bytes,
                            "mtimeMs": mtime_ms,
                        }),
                    ));
                }
            }
        }
        items.sort_by(|a, b| b.0.cmp(&a.0));
        let snaps: Vec<Value> = items.into_iter().map(|(_, v)| v).collect();
        Ok(json!({
            "dir": dir.to_string_lossy().into_owned(),
            "libraryId": store.library_id(),
            "snapshots": snaps,
            "count": snaps.len(),
        }))
    })
}

pub fn snapshot_restore_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    src_path: &str,
    force: bool,
) -> WResult<Value> {
    let raw = src_path.trim();
    if raw.is_empty() {
        return Err(WriteError::BadRequest("snapshot.restore：path 不能为空".into()));
    }
    let src = PathBuf::from(raw);
    if !src.is_absolute() || !src.is_file() {
        return Err(WriteError::BadRequest(format!(
            "snapshot.restore：快照文件不存在或不是绝对路径：{}",
            src.display()
        )));
    }
    let backup_dir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None))
        .join("backups");
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .restore_from_snapshot(&src, Some(&backup_dir))
            .map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub fn library_health_check_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
) -> WResult<Value> {
    library_health_check_managed_ex(lib, loaded_lib, None)
}

pub fn library_health_check_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    bit_rot: Option<&trove_store::BitRotCheckOptions>,
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    with_managed_store(&lib_canon, loaded_lib, |store| {
        let rep = store.health_check_ex(bit_rot).map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub fn library_compact_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store.compact().map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub fn xmp_sync_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    direction: &str,
    ids: Option<&[String]>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store.sync_xmp_batch(direction, ids).map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub(super) fn resolve_conflict_scan_targets(
    lib_canon: &Path,
    loaded_lib: Option<&Library>,
) -> (Vec<PathBuf>, PathBuf) {
    let mut dirs: Vec<PathBuf> = Vec::with_capacity(2);
    let mut primary_db = lib_canon.join("catalog.sqlite");
    if let Some(l) = loaded_lib {
        if let Some(ref mtx) = l.store {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let root_dir = guard.root_dir().to_path_buf();
            primary_db = guard.db_path().to_path_buf();
            if guard.mode() == trove_store::StoreMode::InPlace {
                // In-Place iron law: ONLY scan/resolve inside `STATE_DIR/inplace/<id>/`,
                // NEVER touch the user's mounted original directory (`root_dir`).
                if let Some(db_parent) = primary_db.parent() {
                    dirs.push(db_parent.to_path_buf());
                }
            } else {
                dirs.push(root_dir.clone());
                if let Some(db_parent) = primary_db.parent() {
                    if db_parent != root_dir.as_path() {
                        dirs.push(db_parent.to_path_buf());
                    }
                }
            }
            return (dirs, primary_db);
        }
        if l.mode == LibraryMode::InPlace {
            if let Some(ref cat) = l.catalog_path {
                primary_db = cat.clone();
                if let Some(cp) = cat.parent() {
                    dirs.push(cp.to_path_buf());
                }
            }
            return (dirs, primary_db);
        }
    }
    if primary_db.is_file() || lib_canon.join("metadata.json").is_file() {
        dirs.push(lib_canon.to_path_buf());
        return (dirs, primary_db);
    }
    let sdir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    let reg = trove_store::load_inplace_registry(&sdir);
    if let Some(entry) = trove_store::find_inplace_registry_entry(&reg, lib_canon) {
        let cat = trove_store::inplace_catalog_path(&sdir, &entry.library_id);
        if let Some(cp) = cat.parent() {
            dirs.push(cp.to_path_buf());
        }
        primary_db = cat;
    }
    (dirs, primary_db)
}

pub fn conflict_inspect_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
) -> WResult<Value> {
    conflict_inspect_managed_ex(lib, loaded_lib, &[])
}

pub fn conflict_inspect_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    extra_conflict_paths: &[PathBuf],
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    let (dirs, primary_db) = resolve_conflict_scan_targets(&lib_canon, loaded_lib);
    let dir_refs: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
    let rep = Store::inspect_sync_conflicts_ex(&dir_refs, &primary_db, extra_conflict_paths)
        .map_err(map_store_err)?;
    serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
}

pub fn conflict_resolve_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    strategy: &str,
    conflict_file: Option<&str>,
) -> WResult<Value> {
    conflict_resolve_managed_ex(lib, loaded_lib, strategy, conflict_file, &[])
}

pub fn conflict_resolve_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    strategy: &str,
    conflict_file: Option<&str>,
    extra_conflict_paths: &[PathBuf],
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    let _write_lock = acquire_write_lock_for_lib(&lib_canon, loaded_lib)?;
    let (dirs, primary_db) = resolve_conflict_scan_targets(&lib_canon, loaded_lib);
    let dir_refs: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
    let archive_dir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None))
        .join("backups")
        .join("conflict-archive");

    // Suspend the live SQLite Store handle BEFORE replacing/merging `catalog.sqlite` on disk!
    let mut suspended_live = false;
    if let Some(l) = loaded_lib {
        if let Some(ref mtx) = l.store {
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if !guard.is_suspended() {
                guard.suspend().map_err(map_store_err)?;
                suspended_live = true;
            }
        }
    }

    let resolve_res = Store::resolve_sync_conflicts_ex(
        &dir_refs,
        &primary_db,
        strategy,
        conflict_file,
        extra_conflict_paths,
        Some(&archive_dir),
    );

    // Always resume the live Store handle (even if resolve failed) so handle is never left stranded.
    if suspended_live {
        if let Some(l) = loaded_lib {
            if let Some(ref mtx) = l.store {
                let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                let _ = guard.resume();
            }
        }
    }

    let rep = resolve_res.map_err(map_store_err)?;
    serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
}
