//! Online hot SQLite snapshots (`VACUUM INTO`) and atomic snapshot restore with pre-restore backup.

use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::path::{Path, PathBuf};

use crate::{
    default_backups_dir, detect_fts_table, init_or_validate_schema_with_backup, load_meta_map,
    load_store_xmp_mode, now_ms, parse_last_writer_from_meta, Store, StoreError, StoreResult,
    COMMON_SAFE_PRAGMAS, INIT_PRAGMAS_WAL, MIN_SUPPORTED_SCHEMA_VERSION, SCHEMA_VERSION,
    SYNC_SAFE_PRAGMAS,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotRestoreReport {
    pub restored_from: String,
    pub backup_path: String,
    pub asset_count: usize,
    pub library_id: String,
}

impl Store {
    /// Configure `PRAGMA wal_autocheckpoint` (e.g. `0` during bulk migration, `1000` default).
    pub fn set_wal_autocheckpoint(&self, pages: i32) -> StoreResult<()> {
        self.conn
            .execute_batch(&format!("PRAGMA wal_autocheckpoint = {pages};"))?;
        Ok(())
    }

    /// Create a consistent hot online SQLite backup via `VACUUM INTO`.
    pub fn snapshot_to(&self, dst_sqlite: &Path) -> StoreResult<()> {
        if let Some(parent) = dst_sqlite.parent() {
            fs::create_dir_all(parent)?;
        }
        if dst_sqlite.exists() {
            fs::remove_file(dst_sqlite)?;
        }
        let dst_str = dst_sqlite.to_string_lossy().into_owned();
        self.conn.execute("VACUUM INTO ?1", params![dst_str])?;
        Ok(())
    }

    /// Create an atomic single-statement SQLite snapshot via `VACUUM INTO`.
    pub fn create_snapshot_vacuum_into(&self, dst_sqlite_path: &Path) -> StoreResult<()> {
        self.snapshot_to(dst_sqlite_path)
    }

    /// Safely restore this catalog database from an external SQLite snapshot file.
    ///
    /// Steps:
    /// 1. Validate `src_sqlite_path` exists, passes `PRAGMA quick_check`, has `assets`/`folders` tables,
    ///    and has a supported schema version.
    /// 2. Take an automatic pre-restore hot backup (`VACUUM INTO`) into `backup_dir` (default `STATE_DIR/backups/`).
    /// 3. Close the active connection, atomically replace `catalog.sqlite`, clean `-wal`/`-shm`,
    ///    reopen and run any v1→v2 migration & pragma setup.
    pub fn restore_from_snapshot(
        &mut self,
        src_sqlite_path: &Path,
        backup_dir: Option<&Path>,
    ) -> StoreResult<SnapshotRestoreReport> {
        self.ensure_not_conflicted()?;
        if !src_sqlite_path.is_file() {
            return Err(StoreError::NotFound(format!(
                "snapshot file does not exist: {}",
                src_sqlite_path.display()
            )));
        }
        // 1. Validate snapshot integrity and schema.
        {
            let probe_conn =
                Connection::open_with_flags(src_sqlite_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let qc: String = probe_conn
                .query_row("PRAGMA quick_check(1)", [], |r| r.get(0))
                .unwrap_or_else(|_| "error".into());
            if !qc.eq_ignore_ascii_case("ok") {
                return Err(StoreError::InvalidArgument(format!(
                    "snapshot failed SQLite quick_check: {qc}"
                )));
            }
            let has_assets: i64 = probe_conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('assets','folders','library_meta')",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            if has_assets < 3 {
                return Err(StoreError::InvalidArgument(
                    "snapshot is not a valid Trove catalog database (missing core tables)".into(),
                ));
            }
            let ver: i32 = probe_conn
                .query_row("PRAGMA user_version", [], |r| r.get(0))
                .unwrap_or(0);
            if ver < MIN_SUPPORTED_SCHEMA_VERSION || ver > SCHEMA_VERSION {
                return Err(StoreError::UnsupportedSchemaVersion(ver));
            }
            // Verify snapshot identity (`library_id` and `mode`) matches the target library.
            let snap_meta = load_meta_map(&probe_conn)?;
            let snap_lib_id = snap_meta
                .get("library_id")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    StoreError::InvalidArgument(
                        "snapshot missing library_id in library_meta".into(),
                    )
                })?;
            if snap_lib_id != self.library_id {
                return Err(StoreError::InvalidArgument(format!(
                    "snapshot library_id mismatch: snapshot={snap_lib_id}, target={}",
                    self.library_id
                )));
            }
            let snap_mode = snap_meta
                .get("mode")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    StoreError::InvalidArgument("snapshot missing mode in library_meta".into())
                })?;
            if !snap_mode.eq_ignore_ascii_case(self.mode.as_str()) {
                return Err(StoreError::InvalidArgument(format!(
                    "snapshot mode mismatch: snapshot={snap_mode}, target={}",
                    self.mode.as_str()
                )));
            }
        }

        // 2. Pre-restore automatic safety backup.
        let bdir = backup_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(default_backups_dir);
        fs::create_dir_all(&bdir)?;
        let backup_path = bdir.join(format!(
            "pre_restore_{}_{}.sqlite",
            self.library_id,
            now_ms()
        ));
        self.snapshot_to(&backup_path)?;

        // 3. Stage snapshot copy next to db_path (with fsync) before closing current connection.
        let parent = self
            .db_path
            .parent()
            .ok_or_else(|| StoreError::InvalidArgument("invalid db_path".into()))?;
        let tmp_restore = parent.join(format!(".catalog.restore.{}.tmp", std::process::id()));
        let stage_res = (|| -> std::io::Result<()> {
            let mut src_f = fs::File::open(src_sqlite_path)?;
            let mut dst_f = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&tmp_restore)?;
            std::io::copy(&mut src_f, &mut dst_f)?;
            dst_f.sync_all()?;
            Ok(())
        })();
        if let Err(e) = stage_res {
            let _ = fs::remove_file(&tmp_restore);
            return Err(StoreError::Io(e));
        }

        let remove_sidecars = |db_path: &Path| {
            for suffix in ["-wal", "-shm", "-journal"] {
                let mut os = db_path.as_os_str().to_os_string();
                os.push(suffix);
                let p = PathBuf::from(os);
                if p.exists() {
                    let _ = fs::remove_file(&p);
                }
            }
        };
        let reopen_with_pragmas = |db_path: &Path, sync_safe: bool| -> StoreResult<Connection> {
            let c = Connection::open(db_path)?;
            c.execute_batch(COMMON_SAFE_PRAGMAS)?;
            if sync_safe {
                c.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                c.execute_batch(INIT_PRAGMAS_WAL)?;
            }
            Ok(c)
        };

        // Release current SQLite handle before replacing file on disk.
        let _ = self.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        let dummy = Connection::open_in_memory()?;
        let old_conn = std::mem::replace(&mut self.conn, dummy);
        drop(old_conn);

        remove_sidecars(&self.db_path);
        if let Err(e) = fs::rename(&tmp_restore, &self.db_path) {
            let _ = fs::remove_file(&tmp_restore);
            if let Ok(reopen) = reopen_with_pragmas(&self.db_path, self.sync_safe_mode) {
                self.conn = reopen;
            }
            return Err(StoreError::Io(e));
        }

        // 4. Reopen, migrate if needed, and reload cached metadata; on ANY failure, restore
        //    the pre-restore safety backup so `self.conn` NEVER remains on the dummy in-memory DB!
        let reopen_res = (|| -> StoreResult<(Connection, HashMap<String, String>, bool, i64)> {
            let conn = Connection::open(&self.db_path)?;
            conn.execute_batch(COMMON_SAFE_PRAGMAS)?;
            init_or_validate_schema_with_backup(&conn, Some(&self.db_path), Some(&bdir))?;
            let meta = load_meta_map(&conn)?;
            let next_sync_safe = meta
                .get("sync_safe_mode")
                .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
            if next_sync_safe {
                conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                conn.execute_batch(INIT_PRAGMAS_WAL)?;
            }
            let asset_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
                .unwrap_or(0);
            Ok((conn, meta, next_sync_safe, asset_count))
        })();

        let (conn, meta, next_sync_safe, asset_count) = match reopen_res {
            Ok(v) => v,
            Err(e) => {
                // Recover from pre-restore hot backup so live Store handle stays valid!
                remove_sidecars(&self.db_path);
                let _ = fs::copy(&backup_path, &self.db_path);
                if let Ok(recovered) = reopen_with_pragmas(&self.db_path, self.sync_safe_mode) {
                    self.conn = recovered;
                }
                return Err(e);
            }
        };

        if let Some(lid) = meta.get("library_id").filter(|s| !s.trim().is_empty()) {
            self.library_id = lid.clone();
        }
        if let Some(nm) = meta.get("name").filter(|s| !s.trim().is_empty()) {
            self.name = nm.clone();
        }
        self.sync_safe_mode = next_sync_safe;
        self.xmp_mode = load_store_xmp_mode(&conn, self.mode, &meta);
        self.fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        self.last_writer_device = lw_dev;
        self.last_writer_host = lw_host;
        self.last_writer_ts_ms = lw_ts;
        self.conn = conn;
        if self.is_writable() {
            let _ = self.maybe_ensure_fts_index();
        }
        self.refresh_file_fingerprint();
        Ok(SnapshotRestoreReport {
            restored_from: src_sqlite_path.to_string_lossy().into_owned(),
            backup_path: backup_path.to_string_lossy().into_owned(),
            asset_count: asset_count.max(0) as usize,
            library_id: self.library_id.clone(),
        })
    }

}
