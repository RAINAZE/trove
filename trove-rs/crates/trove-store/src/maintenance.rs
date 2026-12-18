//! Catalog health checks (`quick_check`, `foreign_key_check`, orphan media, incremental SHA-256 bit-rot),
//! VACUUM compaction, and batch bidirectional XMP sidecar synchronization.

use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;

use crate::{
    hex_lower, inplace, is_cloud_evicted_path, now_ms, revisions, sha256_file_streaming, tx, xmp,
    Store, StoreError, StoreMode, StoreResult, XmpMode, XmpSidecarData, DEFAULT_MAX_UNDO_BYTES,
    DEFAULT_MAX_UNDO_STEPS,
};

/// Indexed CAS hashes loaded from `assets.{content_prefix_sha1, content_sha256}`.
#[derive(Debug, Clone, Default)]
pub struct AssetCasHash {
    pub prefix_sha1: Option<Vec<u8>>,
    pub sha256: Option<Vec<u8>>,
}

/// Optional incremental SHA-256 bit-rot verification controls for `Store::health_check_ex`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BitRotCheckOptions {
    #[serde(default, alias = "verify_sha256")]
    pub verify_sha256: bool,
    #[serde(default, alias = "sample_limit")]
    pub sample_limit: Option<usize>,
    #[serde(default, alias = "after_asset_id")]
    pub after_asset_id: Option<String>,
    #[serde(default, alias = "max_bytes")]
    pub max_bytes: Option<u64>,
}

/// One asset, member, or payload whose on-disk/content SHA-256 diverged from the stored `content_sha256`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BitRotCorruptedItem {
    pub asset_id: String,
    pub rel_path: String,
    pub expected_sha256: String,
    pub actual_sha256: String,
    pub expected_size: i64,
    pub actual_size: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub member_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_table: Option<String>,
}

/// Incremental SHA-256 bit-rot verification summary embedded in `HealthCheckReport`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BitRotCheckReport {
    pub enabled: bool,
    pub checked: usize,
    pub passed: usize,
    pub corrupted: Vec<BitRotCorruptedItem>,
    pub missing_on_disk: usize,
    pub skipped_cloud_evicted: usize,
    pub skipped_no_hash: usize,
    pub bytes_verified: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor_asset_id: Option<String>,
    pub completed_full_pass: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HealthCheckReport {
    pub ok: bool,
    pub schema_version: i32,
    pub quick_check_ok: bool,
    pub quick_check_messages: Vec<String>,
    pub foreign_key_violations: usize,
    pub asset_count: usize,
    pub missing_assets: usize,
    pub orphan_media_count: usize,
    pub orphan_media_sample: Vec<String>,
    pub undo_entries: usize,
    pub undo_bytes: u64,
    pub db_size_bytes: u64,
    pub freelist_bytes: u64,
    pub fts_enabled: bool,
    pub sync_safe_mode: bool,
    pub sync_conflict_files: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bit_rot: Option<BitRotCheckReport>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompactReport {
    pub before_bytes: u64,
    pub after_bytes: u64,
    pub freed_bytes: u64,
    pub pruned_undo_entries: usize,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpSyncReport {
    pub direction: String,
    pub scanned: usize,
    pub imported: usize,
    pub exported: usize,
    pub touched_asset_ids: Vec<String>,
    pub errors: Vec<String>,
}

impl Store {
    /// Run full catalog integrity & health check (`PRAGMA quick_check`, `foreign_key_check`,
    /// orphan media scan, undo_log footprint, DB size & freelist stats).
    pub fn health_check(&self) -> StoreResult<HealthCheckReport> {
        self.health_check_ex(None)
    }

    /// Run catalog integrity & health check with optional incremental SHA-256 bit-rot verification.
    pub fn health_check_ex(
        &self,
        bit_rot_opts: Option<&BitRotCheckOptions>,
    ) -> StoreResult<HealthCheckReport> {
        let mut quick_check_messages = Vec::new();
        {
            let mut stmt = self.conn.prepare("PRAGMA quick_check;")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            for item in rows {
                let s = item?;
                if !s.eq_ignore_ascii_case("ok") {
                    quick_check_messages.push(s);
                }
            }
        }
        let mut fk_violations = 0usize;
        {
            let mut stmt = self.conn.prepare("PRAGMA foreign_key_check;")?;
            let mut rows = stmt.query([])?;
            while rows.next()?.is_some() {
                fk_violations += 1;
            }
        }
        let schema_version: i32 = self.conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        let page_count: i64 = self.conn.query_row("PRAGMA page_count", [], |r| r.get(0))?;
        let page_size: i64 = self.conn.query_row("PRAGMA page_size", [], |r| r.get(0))?;
        let freelist_count: i64 = self.conn.query_row("PRAGMA freelist_count", [], |r| r.get(0))?;
        let asset_count: i64 = self.conn.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
        let missing_count: i64 = self.conn.query_row(
            "SELECT COUNT(*) FROM assets WHERE is_missing = 1 AND is_deleted = 0",
            [],
            |r| r.get(0),
        )?;
        let (undo_entries, undo_bytes): (i64, i64) = self.conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(LENGTH(undo_ops_json) + LENGTH(redo_ops_json)), 0) FROM undo_log",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;

        let mut orphan_media_files: Vec<String> = Vec::new();
        if self.mode == StoreMode::Managed {
            let media_dir = self.root_dir.join("media");
            if media_dir.is_dir() {
                let mut known_rels = std::collections::HashSet::new();
                for sql in [
                    "SELECT rel_path FROM assets WHERE root_id = 'managed'",
                    "SELECT rel_path FROM asset_members WHERE root_id = 'managed'",
                ] {
                    if let Ok(mut stmt) = self.conn.prepare(sql) {
                        if let Ok(mut rows) = stmt.query([]) {
                            while let Ok(Some(r)) = rows.next() {
                                if let Ok(rel) = r.get::<_, String>(0) {
                                    known_rels.insert(rel);
                                }
                            }
                        }
                    }
                }
                let active_rev_dotfiles = revisions::collect_undo_referenced_rev_filenames(&self.conn);
                if let Ok(shards) = fs::read_dir(&media_dir) {
                    'outer: for shard_ent in shards.flatten() {
                        if !shard_ent.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                            continue;
                        }
                        let shard_name = shard_ent.file_name().to_string_lossy().into_owned();
                        if let Ok(files) = fs::read_dir(shard_ent.path()) {
                            for f in files.flatten() {
                                if !f.file_type().map(|t| t.is_file()).unwrap_or(false) {
                                    continue;
                                }
                                let fname = f.file_name().to_string_lossy().into_owned();
                                if fname.starts_with('.') {
                                    if revisions::is_revision_scratch_dotfile(&fname)
                                        && !active_rev_dotfiles.contains(&fname)
                                    {
                                        orphan_media_files.push(format!("{shard_name}/{fname}"));
                                        if orphan_media_files.len() >= 500 {
                                            break 'outer;
                                        }
                                    }
                                    continue;
                                }
                                let rel = format!("{shard_name}/{fname}");
                                if !known_rels.contains(&rel) {
                                    orphan_media_files.push(rel);
                                    if orphan_media_files.len() >= 500 {
                                        break 'outer;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let db_size_bytes = fs::metadata(&self.db_path)
            .map(|m| m.len())
            .unwrap_or((page_count.max(0) as u64) * (page_size.max(0) as u64));

        let bit_rot = match bit_rot_opts {
            Some(opts) if opts.verify_sha256 => Some(self.run_bit_rot_check(opts)?),
            _ => None,
        };
        let bit_rot_ok = bit_rot.as_ref().is_none_or(|br| br.corrupted.is_empty());

        Ok(HealthCheckReport {
            ok: quick_check_messages.is_empty()
                && fk_violations == 0
                && self.sync_conflict_files.is_empty()
                && bit_rot_ok,
            schema_version,
            quick_check_ok: quick_check_messages.is_empty(),
            quick_check_messages,
            foreign_key_violations: fk_violations,
            asset_count: asset_count.max(0) as usize,
            missing_assets: missing_count.max(0) as usize,
            orphan_media_count: orphan_media_files.len(),
            orphan_media_sample: orphan_media_files.into_iter().take(50).collect(),
            undo_entries: undo_entries.max(0) as usize,
            undo_bytes: undo_bytes.max(0) as u64,
            db_size_bytes,
            freelist_bytes: (freelist_count.max(0) as u64) * (page_size.max(0) as u64),
            fts_enabled: self.fts_enabled,
            sync_safe_mode: self.sync_safe_mode,
            sync_conflict_files: self.sync_conflict_files.clone(),
            bit_rot,
        })
    }

    /// Incrementally verify stored `content_sha256` against on-disk bytes in 64 KiB streaming chunks
    /// to detect silent bit-rot while never opening cloud-evicted (`SF_DATALESS` / `.icloud`) files.
    fn run_bit_rot_check(&self, opts: &BitRotCheckOptions) -> StoreResult<BitRotCheckReport> {
        let mut rep = BitRotCheckReport {
            enabled: true,
            completed_full_pass: true,
            ..Default::default()
        };
        let limit = opts.sample_limit.filter(|&n| n > 0);
        let max_bytes = opts.max_bytes.filter(|&n| n > 0);
        let cursor = opts
            .after_asset_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut rows_vec: Vec<(String, String, String, i64, Option<Vec<u8>>)> = Vec::new();
        {
            if let Some(after) = cursor {
                let mut stmt = self.conn.prepare(
                    "SELECT id, root_id, rel_path, size_bytes, content_sha256
                     FROM assets
                     WHERE is_deleted = 0 AND is_missing = 0 AND root_id != 'virtual' AND id > ?1
                     ORDER BY id ASC",
                )?;
                let mut rows = stmt.query(params![after])?;
                while let Some(r) = rows.next()? {
                    rows_vec.push((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?));
                }
            } else {
                let mut stmt = self.conn.prepare(
                    "SELECT id, root_id, rel_path, size_bytes, content_sha256
                     FROM assets
                     WHERE is_deleted = 0 AND is_missing = 0 AND root_id != 'virtual'
                     ORDER BY id ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    rows_vec.push((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?));
                }
            }
        }

        let mut last_processed_id: Option<String> = None;
        for (id, root_id, rel_path, expected_size, expected_sha_opt) in rows_vec {
            let Some(expected_sha) = expected_sha_opt.filter(|b| b.len() == 32) else {
                rep.skipped_no_hash += 1;
                continue;
            };
            if let Some(lim) = limit {
                if rep.checked >= lim {
                    rep.completed_full_pass = false;
                    rep.next_cursor_asset_id = last_processed_id;
                    break;
                }
            }
            if let Some(budget) = max_bytes {
                if rep.checked > 0 && rep.bytes_verified >= budget {
                    rep.completed_full_pass = false;
                    rep.next_cursor_asset_id = last_processed_id;
                    break;
                }
            }
            let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                rep.missing_on_disk += 1;
                last_processed_id = Some(id);
                continue;
            };
            if is_cloud_evicted_path(&abs_path) {
                rep.skipped_cloud_evicted += 1;
                last_processed_id = Some(id);
                continue;
            }
            let meta = match fs::metadata(&abs_path) {
                Ok(m) => m,
                Err(_) => {
                    rep.missing_on_disk += 1;
                    last_processed_id = Some(id);
                    continue;
                }
            };
            if !meta.is_file() {
                last_processed_id = Some(id);
                continue;
            }
            let actual_size = meta.len();
            match sha256_file_streaming(&abs_path) {
                Ok(actual_sha) => {
                    rep.checked += 1;
                    rep.bytes_verified = rep.bytes_verified.saturating_add(actual_size);
                    if actual_sha.as_slice() == expected_sha.as_slice() {
                        rep.passed += 1;
                    } else {
                        rep.corrupted.push(BitRotCorruptedItem {
                            asset_id: id.clone(),
                            rel_path,
                            expected_sha256: hex_lower(&expected_sha),
                            actual_sha256: hex_lower(&actual_sha),
                            expected_size,
                            actual_size,
                            member_id: None,
                            source_table: Some("assets".to_string()),
                        });
                    }
                }
                Err(_) => {
                    rep.missing_on_disk += 1;
                }
            }
            last_processed_id = Some(id);
        }

        // Extend bit-rot verification to `asset_members` (compound members & revision chains)
        // and `asset_payloads` (virtual/inline payloads) when the primary assets pass completed
        // within any configured sample/byte budget.
        let mut budget_hit = !rep.completed_full_pass;
        if !budget_hit && cursor.is_none() {
            // 1. Verify `asset_members` on-disk files against `asset_members.content_sha256`
            let mut member_rows: Vec<(String, String, String, String, i64, Option<Vec<u8>>)> =
                Vec::new();
            if let Ok(mut stmt) = self.conn.prepare(
                "SELECT am.id, am.parent_asset_id, am.root_id, am.rel_path, am.size_bytes, am.content_sha256
                 FROM asset_members am
                 JOIN assets a ON a.id = am.parent_asset_id
                 WHERE a.is_deleted = 0 AND am.is_missing = 0 AND am.root_id != 'virtual'
                 ORDER BY am.id ASC",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        if let (Ok(mid), Ok(pid), Ok(rid), Ok(rel), Ok(sz), Ok(sha)) = (
                            r.get::<_, String>(0),
                            r.get::<_, String>(1),
                            r.get::<_, String>(2),
                            r.get::<_, String>(3),
                            r.get::<_, i64>(4),
                            r.get::<_, Option<Vec<u8>>>(5),
                        ) {
                            member_rows.push((mid, pid, rid, rel, sz, sha));
                        }
                    }
                }
            }
            for (member_id, parent_asset_id, root_id, rel_path, expected_size, expected_sha_opt) in
                member_rows
            {
                let Some(expected_sha) = expected_sha_opt.filter(|b| b.len() == 32) else {
                    rep.skipped_no_hash += 1;
                    continue;
                };
                if let Some(lim) = limit {
                    if rep.checked >= lim {
                        budget_hit = true;
                        rep.completed_full_pass = false;
                        break;
                    }
                }
                if let Some(budget) = max_bytes {
                    if rep.checked > 0 && rep.bytes_verified >= budget {
                        budget_hit = true;
                        rep.completed_full_pass = false;
                        break;
                    }
                }
                let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                    rep.missing_on_disk += 1;
                    continue;
                };
                if is_cloud_evicted_path(&abs_path) {
                    rep.skipped_cloud_evicted += 1;
                    continue;
                }
                let meta = match fs::metadata(&abs_path) {
                    Ok(m) => m,
                    Err(_) => {
                        rep.missing_on_disk += 1;
                        continue;
                    }
                };
                if !meta.is_file() {
                    continue;
                }
                let actual_size = meta.len();
                match sha256_file_streaming(&abs_path) {
                    Ok(actual_sha) => {
                        rep.checked += 1;
                        rep.bytes_verified = rep.bytes_verified.saturating_add(actual_size);
                        if actual_sha.as_slice() == expected_sha.as_slice() {
                            rep.passed += 1;
                        } else {
                            rep.corrupted.push(BitRotCorruptedItem {
                                asset_id: parent_asset_id,
                                rel_path,
                                expected_sha256: hex_lower(&expected_sha),
                                actual_sha256: hex_lower(&actual_sha),
                                expected_size,
                                actual_size,
                                member_id: Some(member_id),
                                source_table: Some("asset_members".to_string()),
                            });
                        }
                    }
                    Err(_) => {
                        rep.missing_on_disk += 1;
                    }
                }
            }

            // 2. Verify `asset_payloads` content integrity against `asset_payloads.content_sha256`
            //    (and backing on-disk file when a payload row belongs to a file-backed asset).
            if !budget_hit {
                let mut payload_rows: Vec<(
                    String,
                    String,
                    String,
                    String,
                    String,
                    Option<String>,
                    Option<Vec<u8>>,
                )> = Vec::new();
                if let Ok(mut stmt) = self.conn.prepare(
                    "SELECT ap.asset_id, ap.payload_kind, a.root_id, a.rel_path,
                            ap.body_text, ap.body_json, ap.content_sha256
                     FROM asset_payloads ap
                     JOIN assets a ON a.id = ap.asset_id
                     WHERE a.is_deleted = 0
                     ORDER BY ap.asset_id ASC",
                ) {
                    if let Ok(mut rows) = stmt.query([]) {
                        while let Ok(Some(r)) = rows.next() {
                            if let (
                                Ok(aid),
                                Ok(pkind),
                                Ok(rid),
                                Ok(rel),
                                Ok(btxt),
                                Ok(bjson),
                                Ok(sha),
                            ) = (
                                r.get::<_, String>(0),
                                r.get::<_, String>(1),
                                r.get::<_, String>(2),
                                r.get::<_, String>(3),
                                r.get::<_, String>(4),
                                r.get::<_, Option<String>>(5),
                                r.get::<_, Option<Vec<u8>>>(6),
                            ) {
                                payload_rows.push((aid, pkind, rid, rel, btxt, bjson, sha));
                            }
                        }
                    }
                }
                for (asset_id, payload_kind, root_id, rel_path, body_text, body_json, expected_sha_opt) in
                    payload_rows
                {
                    let Some(expected_sha) = expected_sha_opt.filter(|b| b.len() == 32) else {
                        rep.skipped_no_hash += 1;
                        continue;
                    };
                    if let Some(lim) = limit {
                        if rep.checked >= lim {
                            rep.completed_full_pass = false;
                            break;
                        }
                    }
                    if let Some(budget) = max_bytes {
                        if rep.checked > 0 && rep.bytes_verified >= budget {
                            rep.completed_full_pass = false;
                            break;
                        }
                    }
                    // If the payload is backed by a real disk file (non-virtual root) AND body_text/body_json
                    // are empty, verify the file on disk; otherwise verify canonical inline payload bytes.
                    if root_id != "virtual"
                        && body_text.is_empty()
                        && body_json.as_deref().unwrap_or("").is_empty()
                    {
                        let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                            rep.missing_on_disk += 1;
                            continue;
                        };
                        if is_cloud_evicted_path(&abs_path) {
                            rep.skipped_cloud_evicted += 1;
                            continue;
                        }
                        let meta = match fs::metadata(&abs_path) {
                            Ok(m) if m.is_file() => m,
                            _ => {
                                rep.missing_on_disk += 1;
                                continue;
                            }
                        };
                        let actual_size = meta.len();
                        match sha256_file_streaming(&abs_path) {
                            Ok(actual_sha) => {
                                rep.checked += 1;
                                rep.bytes_verified = rep.bytes_verified.saturating_add(actual_size);
                                if actual_sha.as_slice() == expected_sha.as_slice() {
                                    rep.passed += 1;
                                } else {
                                    rep.corrupted.push(BitRotCorruptedItem {
                                        asset_id,
                                        rel_path,
                                        expected_sha256: hex_lower(&expected_sha),
                                        actual_sha256: hex_lower(&actual_sha),
                                        expected_size: actual_size as i64,
                                        actual_size,
                                        member_id: None,
                                        source_table: Some("asset_payloads".to_string()),
                                    });
                                }
                            }
                            Err(_) => rep.missing_on_disk += 1,
                        }
                    } else {
                        let actual_sha = tx::assets::compute_payload_content_sha256(
                            &body_text,
                            body_json.as_deref(),
                        );
                        let payload_len = (body_text.len()
                            + body_json.as_ref().map_or(0, String::len))
                            as u64;
                        rep.checked += 1;
                        rep.bytes_verified = rep.bytes_verified.saturating_add(payload_len);
                        if actual_sha.as_slice() == expected_sha.as_slice() {
                            rep.passed += 1;
                        } else {
                            rep.corrupted.push(BitRotCorruptedItem {
                                asset_id: asset_id.clone(),
                                rel_path: format!("payload:{payload_kind}:{asset_id}"),
                                expected_sha256: hex_lower(&expected_sha),
                                actual_sha256: hex_lower(&actual_sha),
                                expected_size: payload_len as i64,
                                actual_size: payload_len,
                                member_id: None,
                                source_table: Some("asset_payloads".to_string()),
                            });
                        }
                    }
                }
            }
        }

        if rep.completed_full_pass {
            rep.next_cursor_asset_id = None;
        }
        Ok(rep)
    }

    /// Compact and optimize the catalog database (prune `undo_log`, reclaim orphan `.rev_*`
    /// revision scratch/trash dotfiles, `PRAGMA optimize`, WAL truncate, `VACUUM`).
    pub fn compact(&mut self) -> StoreResult<CompactReport> {
        self.ensure_not_conflicted()?;
        let before_bytes = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(0);
        let pruned_undo = {
            let tx = self
                .conn
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let n = tx::prune_undo_log_in_tx(&tx, DEFAULT_MAX_UNDO_STEPS, DEFAULT_MAX_UNDO_BYTES)?;
            tx.commit()?;
            n
        };
        let _ = self.gc_orphan_revision_files();
        let _ = self.conn.execute_batch("PRAGMA optimize;");
        if !self.sync_safe_mode {
            let _ = self.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        self.conn.execute_batch("VACUUM;")?;
        let after_bytes = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(before_bytes);
        self.refresh_file_fingerprint();
        Ok(CompactReport {
            before_bytes,
            after_bytes,
            freed_bytes: before_bytes.saturating_sub(after_bytes),
            pruned_undo_entries: pruned_undo,
        })
    }

    /// Explicit batch XMP sidecar synchronization (`direction`: `"import"` | `"export"` | `"both"`).
    /// Reports exact counts and per-asset errors instead of silently swallowing write failures.
    pub fn sync_xmp_batch(
        &mut self,
        direction: &str,
        asset_ids: Option<&[String]>,
    ) -> StoreResult<XmpSyncReport> {
        self.ensure_not_conflicted()?;
        let dir_norm = direction.trim().to_ascii_lowercase();
        let do_import = matches!(dir_norm.as_str(), "import" | "read" | "both");
        let do_export = matches!(dir_norm.as_str(), "export" | "write" | "both");
        if !do_import && !do_export {
            return Err(StoreError::InvalidArgument(format!(
                "invalid xmp sync direction: {direction} (expected import|export|both)"
            )));
        }
        if do_export && (self.mode != StoreMode::InPlace || self.xmp_mode != XmpMode::ReadWrite) {
            return Err(StoreError::InvalidArgument(
                "refusing XMP sidecar export: requires In-Place mode with xmp_mode=\"readwrite\""
                    .into(),
            ));
        }

        let target_ids: Vec<String> = if let Some(ids) = asset_ids {
            ids.to_vec()
        } else {
            let mut stmt = self
                .conn
                .prepare("SELECT id FROM assets WHERE is_deleted = 0 AND is_missing = 0")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };

        let mut report = XmpSyncReport {
            direction: dir_norm,
            scanned: target_ids.len(),
            ..Default::default()
        };

        if do_import {
            let now = now_ms();
            let mut pairs: Vec<(String, PathBuf, XmpSidecarData, i64)> = Vec::new();
            for aid in &target_ids {
                let row: Option<(String, String)> = self
                    .conn
                    .query_row(
                        "SELECT root_id, rel_path FROM assets WHERE id = ?1 AND is_deleted = 0 AND is_missing = 0",
                        params![aid],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?;
                let Some((root_id, rel_path)) = row else { continue };
                let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else { continue };
                let (sidecar_opt, mtime_ns) = xmp::sidecar_mtime_ns_for_asset(&abs_path);
                let Some(sp) = sidecar_opt else { continue };
                match xmp::read_xmp_file(&sp) {
                    Ok(Some(data)) => pairs.push((aid.clone(), abs_path, data, mtime_ns)),
                    Ok(None) => {}
                    Err(e) => report.errors.push(format!("{aid}: {e}")),
                }
            }
            if !pairs.is_empty() {
                let tx = self
                    .conn
                    .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
                let mut tag_cache: HashMap<String, i64> = HashMap::new();
                let mut touched = Vec::new();
                for (aid, _, xmp_data, mtime_ns) in &pairs {
                    if inplace::apply_xmp_sidecar_in_tx(&tx, aid, xmp_data, *mtime_ns, now, &mut tag_cache)? {
                        report.imported += 1;
                        touched.push(aid.clone());
                    } else {
                        let _ = tx.execute(
                            "UPDATE assets SET xmp_mtime_ns = ?1 WHERE id = ?2",
                            params![mtime_ns, aid],
                        );
                    }
                }
                Self::sync_fts_for_asset_ids_in_tx(&tx, self.fts_enabled, &touched)?;
                tx.commit()?;
                report.touched_asset_ids.extend(touched);
            }
        }

        if do_export {
            report.exported += self.export_xmp_sidecars_inner(&target_ids, Some(&mut report.errors));
        }

        report.touched_asset_ids.sort();
        report.touched_asset_ids.dedup();
        Ok(report)
    }
}
