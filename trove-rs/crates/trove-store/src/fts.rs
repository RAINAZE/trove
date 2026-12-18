//! On-demand FTS5 trigram full-text search index (`fts_assets`) and atomic XMP sidecar writeback helpers.

use rusqlite::{params, Connection, OptionalExtension};
use std::collections::HashMap;
use std::path::Path;

use crate::{
    schema, xmp, Store, StoreMode, StoreResult, XmpMode, XmpSidecarData, FTS5_CREATE_DDL,
    FTS_AUTO_THRESHOLD,
};

pub(crate) fn fts_eligible(term: &str) -> bool {
    term.chars().count() >= 3
        && term.chars().all(|c| c.is_ascii() || (!c.is_uppercase() && !c.is_lowercase()))
}

pub(crate) fn detect_fts_table(conn: &Connection) -> bool {
    conn.query_row(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'fts_assets'",
        [],
        |_| Ok(true),
    )
    .optional()
    .ok()
    .flatten()
    .unwrap_or(false)
}

impl Store {
    /// Returns `true` when the on-demand `fts_assets` FTS5 trigram index is present.
    pub fn has_fts_index(&self) -> bool {
        self.fts_enabled
    }

    /// Explicitly create and populate the on-demand FTS5 `trigram` index (`fts_assets`).
    /// Returns `Ok(true)` if newly created and populated, `Ok(false)` if already active.
    pub fn ensure_fts_index(&mut self) -> StoreResult<bool> {
        self.ensure_not_conflicted()?;
        if self.fts_enabled && detect_fts_table(&self.conn) {
            return Ok(false);
        }
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute_batch(FTS5_CREATE_DDL)?;
        schema::rebuild_fts_in_tx(&tx)?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('fts_enabled', '1')
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [],
        )?;
        tx.commit()?;
        self.fts_enabled = true;
        Ok(true)
    }

    /// Auto-enable `fts_assets` ONLY when `assets >= FTS_AUTO_THRESHOLD` (50,000) or
    /// `library_meta['fts_enabled'] == '1'`. Small libraries incur 0 DB size & 0 write overhead.
    pub fn maybe_ensure_fts_index(&mut self) -> StoreResult<bool> {
        if self.fts_enabled {
            return Ok(false);
        }
        if !self.is_writable() {
            return Ok(false);
        }
        let explicit: bool = self
            .conn
            .query_row(
                "SELECT value FROM library_meta WHERE key = 'fts_enabled'",
                [],
                |r| r.get::<_, String>(0),
            )
            .optional()?
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        if explicit {
            return self.ensure_fts_index();
        }
        let count: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
        if (count.max(0) as usize) >= FTS_AUTO_THRESHOLD {
            self.ensure_fts_index()
        } else {
            Ok(false)
        }
    }

    /// Query `fts_assets` (`trigram`) to obtain a candidate superset of matching `asset_id`s
    /// ordered by true SQLite FTS5 `bm25()` relevance (most relevant first).
    ///
    /// **HARD RED-TEAM INVARIANT**:
    /// - Any term with `< 3` Unicode chars (e.g. 1–2 char CJK `"设计"`) is NEVER sent to FTS5.
    /// - If `fts_assets` is absent, or NO term qualifies (`>= 3` chars without non-ASCII case folding
    ///   ambiguity), returns `Ok(None)` so the caller runs Rust in-memory substring search.
    /// - Even when returning `Ok(Some(ids))`, callers MUST verify all terms (especially `< 3` char
    ///   terms) in Rust memory so zero hits can ever be lost.
    pub fn fts_search_ids(&self, terms: &[&str]) -> StoreResult<Option<Vec<String>>> {
        Ok(self
            .fts_search_ranked(terms)?
            .map(|ranked| ranked.into_iter().map(|(id, _)| id).collect()))
    }

    /// Query `fts_assets` (`trigram`) returning `(asset_id, relevance_score)` sorted by
    /// descending relevance (`relevance_score = -bm25(...)`), weighting `name` (10.0) and
    /// `tags` (6.0) above `annotation` (4.0), `ai_text` (3.0), `ocr_text`/`domain_text` (2.5),
    /// `url`/`exif_text` (2.0), and `body_text` (1.5).
    pub fn fts_search_ranked(&self, terms: &[&str]) -> StoreResult<Option<Vec<(String, f64)>>> {
        if !self.fts_enabled || terms.is_empty() {
            return Ok(None);
        }
        let eligible: Vec<String> = terms
            .iter()
            .map(|t| t.trim())
            .filter(|t| fts_eligible(t))
            .map(|t| format!("\"{}\"", t.replace('"', "\"\"")))
            .collect();
        if eligible.is_empty() {
            return Ok(None);
        }
        let match_expr = eligible.join(" AND ");
        // In SQLite FTS5, bm25() returns negative scores where smaller (more negative) = better match.
        // Try weighted 10-column v3/v4 FTS5 bm25 first; fall back to unweighted bm25(fts_assets) for
        // any legacy v2 9-column read-only database.
        let weighted_sql =
            "SELECT asset_id, bm25(fts_assets, 0.0, 10.0, 4.0, 2.0, 6.0, 3.0, 2.0, 2.5, 1.5, 2.5) AS rank_score
             FROM fts_assets
             WHERE fts_assets MATCH ?1
             ORDER BY rank_score ASC";
        let fallback_sql =
            "SELECT asset_id, bm25(fts_assets) AS rank_score
             FROM fts_assets
             WHERE fts_assets MATCH ?1
             ORDER BY rank_score ASC";
        let mut stmt = match self.conn.prepare_cached(weighted_sql) {
            Ok(s) => s,
            Err(_) => self.conn.prepare_cached(fallback_sql)?,
        };
        let ranked: Vec<(String, f64)> = stmt
            .query_map(params![match_expr], |r| {
                let id: String = r.get(0)?;
                let raw_bm25: f64 = r.get(1).unwrap_or(0.0);
                Ok((id, -raw_bm25))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Some(ranked))
    }

    /// Indexed FTS5 lookup restricted to `body_text` (`asset_text_content` + `asset_payloads`),
    /// ordered by FTS5 `bm25()` relevance and avoiding O(N_chunks) full-table SQLite scans
    /// for `>= 3`-char terms on 500k libraries.
    /// Returns `Ok(None)` when FTS5 is unavailable or the term is `< 3` chars (caller uses fallback).
    pub fn fts_search_body_text_ids(&self, term: &str) -> StoreResult<Option<Vec<String>>> {
        if !self.fts_enabled {
            return Ok(None);
        }
        let t = term.trim();
        if !fts_eligible(t) {
            return Ok(None);
        }
        let match_expr = format!("body_text : \"{}\"", t.replace('"', "\"\""));
        let mut stmt = self.conn.prepare_cached(
            "SELECT asset_id FROM fts_assets WHERE fts_assets MATCH ?1 ORDER BY bm25(fts_assets) ASC",
        )?;
        let ids: Vec<String> = stmt
            .query_map(params![match_expr], |r| r.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Some(ids))
    }

    /// Incrementally synchronize `fts_assets` rows for modified/inserted/deleted `asset_ids`
    /// inside an open transaction. O(1) immediate no-op when `fts_enabled == false`.
    pub(crate) fn sync_fts_for_asset_ids_in_tx(
        tx: &rusqlite::Transaction<'_>,
        fts_enabled: bool,
        asset_ids: &[String],
    ) -> StoreResult<()> {
        if !fts_enabled || asset_ids.is_empty() {
            return Ok(());
        }
        if asset_ids.len() > 16 {
            for chunk in asset_ids.chunks(500) {
                Self::sync_fts_chunk(tx, chunk)?;
            }
            return Ok(());
        }
        let mut find_rowid = tx.prepare_cached("SELECT rowid FROM assets WHERE id = ?1")?;
        let mut del_by_rowid = tx.prepare_cached("DELETE FROM fts_assets WHERE rowid = ?1")?;
        let mut del_by_id = tx.prepare_cached("DELETE FROM fts_assets WHERE asset_id = ?1")?;
        let ins_sql = format!("{} WHERE a.id = ?1", schema::FTS5_V3_INSERT_SELECT_SQL);
        let mut ins = tx.prepare_cached(&ins_sql)?;
        for aid in asset_ids {
            if let Some(rid) = find_rowid
                .query_row(params![aid], |r| r.get::<_, i64>(0))
                .optional()?
            {
                del_by_rowid.execute(params![rid])?;
                ins.execute(params![aid])?;
            } else {
                del_by_id.execute(params![aid])?;
            }
        }
        Ok(())
    }

    /// Group deletes and insert in rowid order. Alternating deletes and inserts for
    /// individual records forces FTS5 to repeatedly flush its pending trigram index.
    fn sync_fts_chunk(tx: &rusqlite::Transaction<'_>, ids: &[String]) -> StoreResult<()> {
        let bind = |n| std::iter::repeat_n("?", n).collect::<Vec<_>>().join(",");
        let mut missing: std::collections::HashSet<&str> = ids.iter().map(String::as_str).collect();
        let mut rowids = Vec::with_capacity(ids.len());
        {
            let sql = format!("SELECT id, rowid FROM assets WHERE id IN ({})", bind(ids.len()));
            let mut stmt = tx.prepare_cached(&sql)?;
            let mut rows = stmt.query(rusqlite::params_from_iter(ids))?;
            while let Some(row) = rows.next()? {
                missing.remove(row.get::<_, String>(0)?.as_str());
                rowids.push(row.get::<_, i64>(1)?);
            }
        }
        if !missing.is_empty() {
            let sql = format!("DELETE FROM fts_assets WHERE asset_id IN ({})", bind(missing.len()));
            tx.prepare_cached(&sql)?.execute(rusqlite::params_from_iter(missing))?;
        }
        if !rowids.is_empty() {
            let placeholders = bind(rowids.len());
            let delete = format!("DELETE FROM fts_assets WHERE rowid IN ({placeholders})");
            let insert = format!(
                "{} WHERE a.rowid IN ({placeholders}) ORDER BY a.rowid",
                schema::FTS5_V3_INSERT_SELECT_SQL,
            );
            tx.prepare_cached(&delete)?.execute(rusqlite::params_from_iter(&rowids))?;
            tx.prepare_cached(&insert)?.execute(rusqlite::params_from_iter(&rowids))?;
        }
        Ok(())
    }

    fn build_hierarchical_subjects_with_parents(
        tags: &[String],
        parents: &HashMap<String, Vec<String>>,
    ) -> Vec<String> {
        if tags.is_empty() || parents.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for tag in tags {
            let mut cur = tag.clone();
            let mut chain = vec![cur.clone()];
            let mut visited = std::collections::HashSet::new();
            visited.insert(cur.to_lowercase());
            while let Some(ps) = parents.get(&cur.to_lowercase()) {
                let Some(p) = ps.first() else { break };
                if !visited.insert(p.to_lowercase()) {
                    break;
                }
                chain.push(p.clone());
                cur = p.clone();
            }
            if chain.len() >= 2 {
                chain.reverse();
                let joined = chain.join("|");
                if seen.insert(joined.to_lowercase()) {
                    out.push(joined);
                }
            }
        }
        out
    }

    /// Export XMP sidecars for `asset_ids` with a single hoisted ontology load, cached statements,
    /// and a single batched transaction for `xmp_mtime_ns` writeback.
    pub(crate) fn export_xmp_sidecars_inner(
        &self,
        asset_ids: &[String],
        mut errors_out: Option<&mut Vec<String>>,
    ) -> usize {
        if asset_ids.is_empty()
            || self.mode != StoreMode::InPlace
            || self.xmp_mode != XmpMode::ReadWrite
        {
            return 0;
        }
        let (_, parents) = self.load_tag_ontology().unwrap_or_default();
        let mut stmt_asset = match self.conn.prepare_cached(
            "SELECT root_id, rel_path, name, star, triage, annotation, is_deleted, is_missing, extra_json
             FROM assets WHERE id = ?1",
        ) {
            Ok(s) => s,
            Err(_) => return 0,
        };
        let mut stmt_tags = match self.conn.prepare_cached(
            "SELECT t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id
             WHERE at.asset_id = ?1 AND at.is_shadow = 0 ORDER BY t.name_lower ASC",
        ) {
            Ok(s) => s,
            Err(_) => return 0,
        };

        let mut exported = 0usize;
        let mut mtime_updates: Vec<(&str, i64)> = Vec::new();
        for aid in asset_ids {
            let Ok(Some((
                root_id,
                rel_path,
                name,
                star,
                triage,
                annotation,
                is_deleted,
                is_missing,
                extra_json,
            ))) = stmt_asset
                .query_row(params![aid], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, i64>(3)?,
                        r.get::<_, i64>(4)?,
                        r.get::<_, String>(5)?,
                        r.get::<_, i64>(6)? != 0,
                        r.get::<_, i64>(7)? != 0,
                        r.get::<_, Option<String>>(8)?,
                    ))
                })
                .optional()
            else {
                continue;
            };
            if is_deleted || is_missing || rel_path.trim().is_empty() {
                continue;
            }
            let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                continue;
            };
            if !abs_path.exists() {
                continue;
            }
            let tags: Vec<String> = stmt_tags
                .query_map(params![aid], |r| r.get::<_, String>(0))
                .ok()
                .map(|rows| rows.filter_map(Result::ok).collect())
                .unwrap_or_default();
            let hier = Self::build_hierarchical_subjects_with_parents(&tags, &parents);
            let stem_name = Path::new(&rel_path)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("");
            let title = if !name.trim().is_empty() && name != stem_name {
                Some(name)
            } else {
                None
            };
            let label = extra_json
                .as_deref()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
                .and_then(|v| {
                    v.get("xmpLabel")
                        .and_then(|x| x.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                });
            let data = XmpSidecarData {
                rating: Some(star.clamp(0, 5) as u8),
                subjects: tags,
                description: if annotation.is_empty() { None } else { Some(annotation) },
                label,
                triage: if triage > 0 { Some(triage.clamp(0, 2) as u8) } else { None },
                hierarchical_subjects: hier,
                title,
                has_subjects_block: true,
            };
            match xmp::write_sidecar_for_asset(&abs_path, &data) {
                Ok(_) => {
                    exported += 1;
                    let (_, mtime_ns) = xmp::sidecar_mtime_ns_for_asset(&abs_path);
                    if mtime_ns > 0 {
                        mtime_updates.push((aid.as_str(), mtime_ns));
                    }
                }
                Err(e) => {
                    if let Some(ref mut errs) = errors_out {
                        errs.push(format!("{aid}: {e}"));
                    }
                }
            }
        }
        drop(stmt_asset);
        drop(stmt_tags);

        if !mtime_updates.is_empty() && self.conn.execute_batch("BEGIN IMMEDIATE;").is_ok() {
            let ok = (|| -> StoreResult<()> {
                let mut upd = self
                    .conn
                    .prepare_cached("UPDATE assets SET xmp_mtime_ns = ?1 WHERE id = ?2")?;
                for (aid, mtime_ns) in &mtime_updates {
                    let _ = upd.execute(params![mtime_ns, aid]);
                }
                Ok(())
            })();
            if ok.is_ok() {
                let _ = self.conn.execute_batch("COMMIT;");
            } else {
                let _ = self.conn.execute_batch("ROLLBACK;");
            }
        }
        exported
    }

    /// Best-effort atomic XMP sidecar writeback after SQLite commits when `xmp_mode == ReadWrite`.
    /// O(1) immediate no-op when `xmp_mode != ReadWrite`.
    pub(crate) fn sync_xmp_sidecars_for_assets(&self, asset_ids: &[String]) {
        if self.xmp_mode != XmpMode::ReadWrite || asset_ids.is_empty() || !self.is_writable() {
            return;
        }
        let _ = self.export_xmp_sidecars_inner(asset_ids, None);
    }

}
