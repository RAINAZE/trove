//! Narrow catalog projections for command planning. No mutation or policy lives here.
use std::collections::HashSet;

use rusqlite::OptionalExtension;

use crate::{Store, StoreResult};

pub struct TrashEntry {
    pub id: String,
    pub name: String,
    pub ext: String,
    pub size_bytes: i64,
    pub deleted_at_ms: Option<i64>,
    pub root_id: String,
    pub rel_path: String,
}

impl Store {
    /// Include the requested folder itself. UNION visits each ID at most once.
    pub fn physical_folder_in_scope(
        &self,
        id: &str,
        recursive: bool,
    ) -> StoreResult<Option<(String, String)>> {
        let sql = if recursive {
            "WITH RECURSIVE scope(id) AS (
                SELECT ?1 UNION SELECT f.id FROM folders f JOIN scope ON f.parent_id = scope.id
             ) SELECT id, name FROM folders WHERE id IN scope AND source = 'fs' LIMIT 1"
        } else {
            "SELECT id, name FROM folders WHERE id = ?1 AND source = 'fs'"
        };
        Ok(self.conn.query_row(sql, [id], |row| Ok((row.get(0)?, row.get(1)?))).optional()?)
    }

    pub fn catalog_asset_ids(&self) -> StoreResult<HashSet<String>> {
        let mut stmt = self.conn.prepare_cached("SELECT id FROM assets")?;
        let rows = stmt.query_map([], |row| row.get(0))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn trash_ids(&self) -> StoreResult<Vec<String>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT id FROM assets WHERE is_deleted != 0 ORDER BY deleted_at_ms DESC, id ASC",
        )?;
        let rows = stmt.query_map([], |row| row.get(0))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn trash_entries(&self) -> StoreResult<Vec<TrashEntry>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT id, name, ext, size_bytes, deleted_at_ms, root_id, rel_path
             FROM assets WHERE is_deleted != 0 ORDER BY deleted_at_ms DESC, id ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(TrashEntry {
                id: row.get(0)?,
                name: row.get(1)?,
                ext: row.get(2)?,
                size_bytes: row.get(3)?,
                deleted_at_ms: row.get(4)?,
                root_id: row.get(5)?,
                rel_path: row.get(6)?,
            })
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}
