use super::*;

impl Store {
    /// Stream every row in `assets` directly from SQLite's row buffer with zero intermediate
    /// `AssetRow` / `String` heap allocations (M4 low-RSS cold load fast path).
    pub fn stream_assets<F>(&self, mut on_row: F) -> StoreResult<()>
    where
        F: FnMut(AssetRowRef<'_>),
    {
        let sql = format!("SELECT {STREAM_ASSET_COLS} FROM assets");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            on_row(map_asset_row_ref(r));
        }
        Ok(())
    }

    /// Execute a multi-table streaming read inside a single `BEGIN DEFERRED` snapshot with a
    /// bounded 4 MiB SQLite page cache so sequential cold scans never inflate process peak RSS
    /// (reclaiming temporary pages via `PRAGMA shrink_memory` upon completion).
    pub fn with_streaming_read_snapshot<T, F>(&self, f: F) -> StoreResult<T>
    where
        F: FnOnce(&Self) -> StoreResult<T>,
    {
        let _ = self.conn.execute_batch("PRAGMA cache_size = -4000;");
        let res = with_deferred_read_tx(&self.conn, || f(self));
        let _ = self
            .conn
            .execute_batch("PRAGMA shrink_memory; PRAGMA cache_size = -16000;");
        res
    }

    /// Stream `asset_folders` grouped by `asset_id` using the PK `(asset_id, folder_id)`
    /// covering index with zero temp sort, zero intermediate `HashMap`, and zero `String` re-cloning.
    pub fn stream_asset_folders_grouped<F>(&self, on_group: F) -> StoreResult<()>
    where
        F: FnMut(&str, &mut Vec<String>),
    {
        let mut stmt = self
            .conn
            .prepare_cached("SELECT asset_id, folder_id FROM asset_folders ORDER BY asset_id")?;
        let rows = stmt.query([])?;
        stream_grouped_folders_from_rows(rows, on_group)
    }

    /// Stream non-shadow `asset_tags` grouped by `asset_id` using the PK `(asset_id, tag_id, is_shadow)`
    /// covering index with zero temp sort and O(1) dense array lookup for `tag_id`.
    pub fn stream_asset_tags_grouped<F>(&self, tags: &[TagRow], on_group: F) -> StoreResult<()>
    where
        F: FnMut(&str, &[&str]),
    {
        if tags.is_empty() {
            return Ok(());
        }
        let lookup = TagIdLookup::from_tags(tags);
        let mut stmt = self.conn.prepare_cached(
            "SELECT asset_id, tag_id FROM asset_tags WHERE is_shadow = 0 ORDER BY asset_id",
        )?;
        let rows = stmt.query([])?;
        stream_grouped_tags_from_rows(rows, &lookup, on_group)
    }

    /// Stream `asset_people` resolved to display names, grouped by `asset_id`.
    pub fn stream_asset_people_grouped<F>(&self, mut on_group: F) -> StoreResult<()>
    where
        F: FnMut(&str, &[String]),
    {
        let mut pnames: HashMap<String, String> = HashMap::new();
        {
            let mut stmt = self
                .conn
                .prepare_cached("SELECT id, name FROM people WHERE name != ''")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                pnames.insert(r.get(0)?, r.get(1)?);
            }
        }
        if pnames.is_empty() {
            return Ok(());
        }
        let mut stmt = self
            .conn
            .prepare_cached("SELECT asset_id, person_id FROM asset_people ORDER BY asset_id")?;
        let mut rows = stmt.query([])?;
        let mut cur_id = String::new();
        let mut buf: Vec<String> = Vec::with_capacity(4);
        while let Some(r) = rows.next()? {
            let aid = r.get_ref_unwrap(0).as_str().unwrap_or("");
            let pid = r.get_ref_unwrap(1).as_str().unwrap_or("");
            let Some(name) = pnames.get(pid) else {
                continue;
            };
            if aid != cur_id {
                if !cur_id.is_empty() && !buf.is_empty() {
                    on_group(&cur_id, &buf);
                    buf.clear();
                }
                cur_id.clear();
                cur_id.push_str(aid);
            }
            buf.push(name.clone());
        }
        if !cur_id.is_empty() && !buf.is_empty() {
            on_group(&cur_id, &buf);
        }
        Ok(())
    }

    /// Stream hot EXIF summary rows directly without allocating an intermediate `HashMap`.
    pub fn stream_asset_exif<F>(&self, mut on_row: F) -> StoreResult<()>
    where
        F: FnMut(&str, AssetExifRow),
    {
        let sql = format!("SELECT {EXIF_SUMMARY_COLS} FROM asset_exif");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid = r.get_ref_unwrap(0).as_str().unwrap_or("");
            let mut row = map_exif_row(r, false)?;
            row.asset_id.clear();
            on_row(aid, row);
        }
        Ok(())
    }

    /// Stream hot AI generation summary rows directly without allocating an intermediate `HashMap`.
    pub fn stream_asset_ai_meta<F>(&self, mut on_row: F) -> StoreResult<()>
    where
        F: FnMut(&str, AssetAiMetaSummary),
    {
        let sql = format!("SELECT {AI_SUMMARY_COLS} FROM asset_ai_meta");
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid = r.get_ref_unwrap(0).as_str().unwrap_or("");
            let mut row = map_ai_summary_row(r)?;
            row.asset_id.clear();
            on_row(aid, row);
        }
        Ok(())
    }

    /// Stream non-empty `asset_ocr` text rows directly.
    pub fn stream_asset_ocr<F>(&self, mut on_row: F) -> StoreResult<()>
    where
        F: FnMut(&str, &str),
    {
        let mut stmt = self
            .conn
            .prepare_cached("SELECT asset_id, text FROM asset_ocr WHERE text != ''")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid = r.get_ref_unwrap(0).as_str().unwrap_or("");
            let txt = r.get_ref_unwrap(1).as_str().unwrap_or("");
            if !aid.is_empty() && !txt.is_empty() {
                on_row(aid, txt);
            }
        }
        Ok(())
    }

    /// Ask SQLite to release temporary B-tree / page-cache memory after bulk streaming reads.
    pub fn shrink_memory(&self) {
        let _ = self.conn.execute_batch("PRAGMA shrink_memory;");
    }

    /// Check in O(1) which sparse auxiliary tables (`asset_people`, `asset_exif`, `asset_ai_meta`,
    /// `asset_ocr`) actually contain at least one row.
    pub fn has_nonempty_aux_tables(&self) -> StoreResult<(bool, bool, bool, bool)> {
        let has_people = self
            .conn
            .prepare_cached("SELECT 1 FROM asset_people LIMIT 1")?
            .exists([])?;
        let has_exif = self
            .conn
            .prepare_cached("SELECT 1 FROM asset_exif LIMIT 1")?
            .exists([])?;
        let has_ai = self
            .conn
            .prepare_cached("SELECT 1 FROM asset_ai_meta LIMIT 1")?
            .exists([])?;
        let has_ocr = self
            .conn
            .prepare_cached("SELECT 1 FROM asset_ocr WHERE text != '' LIMIT 1")?
            .exists([])?;
        Ok((has_people, has_exif, has_ai, has_ocr))
    }

    /// Partition `assets` into up to `max_chunks` contiguous `rowid` ranges `(lo, hi, exact_count)`
    /// for safe zero-extra-RSS parallel cold-load scanning via `ParallelChunkReader`.
    pub fn asset_rowid_chunks(&self, max_chunks: usize) -> StoreResult<Vec<(i64, i64, usize)>> {
        let (total, min_id, max_id): (i64, Option<i64>, Option<i64>) = self.conn.query_row(
            "SELECT COUNT(*), MIN(rowid), MAX(rowid) FROM assets",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        let (Some(lo_all), Some(hi_all)) = (min_id, max_id) else {
            return Ok(Vec::new());
        };
        if total <= 0 {
            return Ok(Vec::new());
        }
        let k = max_chunks.clamp(1, 8) as i64;
        if k == 1 || lo_all >= hi_all {
            return Ok(vec![(lo_all, hi_all, total as usize)]);
        }
        let span = (hi_all - lo_all).saturating_add(1);
        let step = (span + k - 1) / k;
        let mut stmt = self
            .conn
            .prepare_cached("SELECT COUNT(*) FROM assets WHERE rowid >= ?1 AND rowid <= ?2")?;
        let mut out = Vec::with_capacity(k as usize);
        let mut cur = lo_all;
        for idx in 0..k {
            if cur > hi_all {
                break;
            }
            let end = if idx + 1 == k {
                hi_all
            } else {
                cur.saturating_add(step - 1).min(hi_all)
            };
            let cnt: i64 = stmt.query_row(params![cur, end], |r| r.get(0))?;
            if cnt > 0 {
                out.push((cur, end, cnt as usize));
            }
            cur = end.saturating_add(1);
        }
        Ok(out)
    }
}
