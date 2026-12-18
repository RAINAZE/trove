//! Cloud-sync conflict file discovery, 3-way semantic SQLite inspection, and archive/merge conflict resolution.

use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::path::{Path, PathBuf};

use crate::{
    conflict_merge, default_backups_dir, init_or_validate_schema_with_backup,
    is_cloud_evicted_path, now_ms, validate_schema_readonly, Store, StoreError, StoreMode,
    StoreResult, COMMON_SAFE_PRAGMAS,
};

fn is_cloud_suffix_variant(rest: &str, allow_sqlite_sidecar_names: bool) -> bool {
    let r = rest.trim();
    let is_icloud_num =
        rest.starts_with(' ') && !r.is_empty() && r.chars().all(|c| c.is_ascii_digit());
    let is_gdrive_num = r.starts_with('(')
        && r.ends_with(')')
        && r.len() >= 3
        && r[1..r.len() - 1].chars().all(|c| c.is_ascii_digit());
    let is_onedrive_host = rest.starts_with('-')
        && rest.len() >= 2
        && (allow_sqlite_sidecar_names
            || (!rest.starts_with("-shm")
                && !rest.starts_with("-wal")
                && !rest.starts_with("-journal")));
    is_icloud_num || is_gdrive_num || is_onedrive_host
}

#[doc(hidden)]
pub fn is_cloud_conflict_filename(name: &str, depth: usize) -> bool {
    let low = name.to_ascii_lowercase();
    if low.starts_with('.') || low.ends_with(".tmp") || low.contains(".tmp-") {
        return false;
    }
    // 1. Syncthing / Dropbox / Trove explicit conflict patterns anywhere in tree
    if low.contains("sync-conflict")
        || low.contains("conflicted copy")
        || low.contains(".sqlite-conflict")
        || low.contains("conflict copy")
    {
        return true;
    }
    // 2. Top-level catalog/manifest cloud numbered or host-suffixed copies (including -wal/-shm/-journal):
    //    - iCloud Drive: `catalog 2.sqlite`, `catalog 2.sqlite-wal`, `catalog 2.sqlite-shm`, `manifest 2.json`
    //    - Google Drive: `catalog (1).sqlite`, `catalog (1).sqlite-wal`, `manifest (1).json`
    //    - OneDrive:     `catalog-MacBookPro.sqlite`, `catalog-MacBookPro.sqlite-wal`, `manifest-DESKTOP.json`
    if depth == 0 {
        const SQLITE_SUFFIXES: [&str; 4] = [
            ".sqlite-journal",
            ".sqlite-wal",
            ".sqlite-shm",
            ".sqlite",
        ];
        for suf in SQLITE_SUFFIXES {
            if let Some(stem) = low.strip_suffix(suf) {
                if stem != "catalog" {
                    if let Some(rest) = stem.strip_prefix("catalog") {
                        if is_cloud_suffix_variant(rest, false) {
                            return true;
                        }
                    }
                }
                break;
            }
        }
        if low.ends_with(".json") && low != "manifest.json" {
            let stem = &low[..low.len() - ".json".len()];
            if let Some(rest) = stem.strip_prefix("manifest") {
                if is_cloud_suffix_variant(rest, true) {
                    return true;
                }
            }
        }
    }
    false
}

/// Detect numbered cloud conflict copies inside `.trovelib/media/<shard2>/` (e.g. `ID__stem 2.png`
/// or `ID__stem (1).png`) ONLY when the canonical sibling (`ID__stem.png`) also exists in the same
/// shard directory, guaranteeing zero false positives on user-named files like `Photo 2.jpg`.
fn is_numbered_media_conflict_in_dir(cur: &Path, root: &Path, name: &str) -> bool {
    if name.starts_with('.') {
        return false;
    }
    let Ok(rel_dir) = cur.strip_prefix(root) else {
        return false;
    };
    let in_media = rel_dir
        .components()
        .next()
        .and_then(|c| match c {
            std::path::Component::Normal(s) => s.to_str(),
            _ => None,
        })
        .is_some_and(|first| first.eq_ignore_ascii_case("media"));
    if !in_media {
        return false;
    }
    let (stem, ext) = match name.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && !e.is_empty() => (s, Some(e)),
        _ => (name, None),
    };
    if !stem.contains("__") {
        return false;
    }
    let base_stem = if let Some((prefix, tail)) = stem.rsplit_once(' ') {
        let is_num = !tail.is_empty() && tail.chars().all(|c| c.is_ascii_digit());
        let is_paren_num = tail.starts_with('(')
            && tail.ends_with(')')
            && tail.len() >= 3
            && tail[1..tail.len() - 1].chars().all(|c| c.is_ascii_digit());
        if (is_num || is_paren_num) && prefix.contains("__") {
            Some(prefix)
        } else {
            None
        }
    } else {
        None
    };
    let Some(base) = base_stem else {
        return false;
    };
    let sibling_name = match ext {
        Some(e) => format!("{base}.{e}"),
        None => base.to_string(),
    };
    let sibling_path = cur.join(&sibling_name);
    sibling_path.exists() || is_cloud_evicted_path(&sibling_path)
}

fn scan_sync_conflict_files_recursive(
    root: &Path,
    cur: &Path,
    depth: usize,
    max_depth: usize,
    out: &mut Vec<String>,
) {
    let Ok(rd) = fs::read_dir(cur) else {
        return;
    };
    for entry in rd.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_dir() {
            if depth < max_depth {
                let low = name.to_ascii_lowercase();
                if !matches!(
                    low.as_str(),
                    ".git" | ".trashes" | ".spotlight-v100" | "node_modules" | "backups"
                ) && !low.starts_with('.')
                {
                    scan_sync_conflict_files_recursive(root, &entry.path(), depth + 1, max_depth, out);
                }
            }
            continue;
        }
        if is_cloud_conflict_filename(&name, depth)
            || (depth >= 1 && is_numbered_media_conflict_in_dir(cur, root, &name))
        {
            if depth == 0 {
                out.push(name);
            } else if let Ok(rel) = entry.path().strip_prefix(root) {
                out.push(rel.to_string_lossy().replace('\\', "/"));
            } else {
                out.push(name);
            }
        }
    }
}

/// Detect cloud-sync conflict copy filenames recursively (up to depth 4) covering Syncthing,
/// Dropbox, Trove explicit `.sqlite-conflict*`, iCloud numbered (`catalog 2.sqlite`),
/// Google Drive (`catalog (1).sqlite`), and OneDrive host-suffixed (`catalog-HOST.sqlite`).
pub fn scan_sync_conflict_files(dir: &Path) -> Vec<String> {
    let mut out = Vec::new();
    scan_sync_conflict_files_recursive(dir, dir, 0, 4, &mut out);
    out.sort();
    out.dedup();
    out
}

pub(crate) fn scan_sync_conflicts_in_dirs(dirs: &[&Path]) -> Vec<String> {
    let mut out = Vec::new();
    for d in dirs {
        out.extend(scan_sync_conflict_files(d));
    }
    out.sort();
    out.dedup();
    out
}

impl Store {
    /// Inspect cloud-sync conflict copies inside a `.trovelib` directory (or In-Place catalog dir),
    /// returning a 3-way semantic SQLite comparison between primary `catalog.sqlite` and each conflicting SQLite copy.
    pub fn inspect_sync_conflicts(lib_dir: &Path) -> StoreResult<ConflictInspectReport> {
        Self::inspect_sync_conflicts_ex(&[lib_dir], &lib_dir.join("catalog.sqlite"), &[])
    }

    /// Extended conflict inspection across one or more `scan_dirs` (strictly excluding user
    /// In-Place mount roots — for In-Place libraries ONLY the out-of-library `primary_db.parent()`
    /// catalog directory is ever scanned) plus optional external conflict DB paths staged from
    /// macOS `NSFileVersion` (`extra_conflict_paths`).
    pub fn inspect_sync_conflicts_ex(
        scan_dirs: &[&Path],
        primary_db: &Path,
        extra_conflict_paths: &[PathBuf],
    ) -> StoreResult<ConflictInspectReport> {
        let effective_scan_dirs = filter_conflict_scan_dirs(scan_dirs, primary_db);
        let mut fs_entries: Vec<(String, PathBuf)> = Vec::new();
        let mut seen_canon: std::collections::HashSet<PathBuf> = std::collections::HashSet::new();
        for dir in &effective_scan_dirs {
            for rel in scan_sync_conflict_files(dir) {
                let abs = dir.join(&rel);
                let canon = fs::canonicalize(&abs).unwrap_or_else(|_| abs.clone());
                if seen_canon.insert(canon) {
                    fs_entries.push((rel, abs));
                }
            }
        }
        let mut extra_entries: Vec<(String, PathBuf)> = Vec::new();
        for ep in extra_conflict_paths {
            if !ep.is_file() {
                continue;
            }
            let canon = fs::canonicalize(ep).unwrap_or_else(|_| ep.clone());
            if seen_canon.insert(canon) {
                extra_entries.push((ep.to_string_lossy().into_owned(), ep.clone()));
            }
        }

        let mut conflict_files: Vec<String> = fs_entries
            .iter()
            .map(|(r, _)| r.clone())
            .chain(extra_entries.iter().map(|(r, _)| r.clone()))
            .collect();
        conflict_files.sort();
        conflict_files.dedup();

        let mut sqlite_diffs = Vec::new();
        if primary_db.is_file() && !is_cloud_evicted_path(primary_db) {
            let pconn = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let primary_map = load_conflict_asset_summary_map(&pconn)?;
            let primary_deletions = conflict_merge::harvest_tombstones(&pconn);

            let candidates = fs_entries
                .iter()
                .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                .chain(extra_entries.iter());

            for (label, cp) in candidates {
                if !cp.is_file() || is_cloud_evicted_path(cp) {
                    continue;
                }
                let Ok(cconn) = Connection::open_with_flags(cp, OpenFlags::SQLITE_OPEN_READ_ONLY) else {
                    continue;
                };
                let Ok(conflict_map) = load_conflict_asset_summary_map(&cconn) else {
                    continue;
                };
                let mut only_in_primary = 0usize;
                let mut only_in_conflict = 0usize;
                let mut newer_in_conflict = 0usize;
                let mut newer_in_primary = 0usize;
                let mut diverged_same_ts = 0usize;
                let mut sample_ids = Vec::new();
                let mut other_ids = Vec::new();
                let mut added_ids = Vec::new();
                let mut removed_ids = Vec::new();
                for (id, p) in &primary_map {
                    match conflict_map.get(id) {
                        None => {
                            only_in_primary += 1;
                            if removed_ids.len() < 30 { removed_ids.push(id); }
                        }
                        Some(c) => {
                            if p != c {
                                if c.mtime_ms > p.mtime_ms {
                                    newer_in_conflict += 1;
                                } else if p.mtime_ms > c.mtime_ms {
                                    newer_in_primary += 1;
                                } else {
                                    diverged_same_ts += 1;
                                }
                                // Surface equal-time disagreements before one-sided changes.
                                let target = if c.mtime_ms == p.mtime_ms {
                                    &mut sample_ids
                                } else {
                                    &mut other_ids
                                };
                                if target.len() < 30 { target.push(id); }
                            }
                        }
                    }
                }
                for id in conflict_map.keys() {
                    if !primary_map.contains_key(id) {
                        only_in_conflict += 1;
                        if added_ids.len() < 30 { added_ids.push(id); }
                    }
                }
                let conflict_deletions = conflict_merge::harvest_tombstones(&cconn);
                let samples = sample_ids.into_iter()
                    .chain(other_ids).chain(added_ids).chain(removed_ids).take(30)
                    .map(|id| ConflictDiffSample::from_rows(
                        id, primary_map.get(id), conflict_map.get(id), &primary_deletions, &conflict_deletions,
                    ))
                    .collect();
                sqlite_diffs.push(ConflictSqliteDiff {
                    conflict_file: label.clone(),
                    primary_assets: primary_map.len(),
                    conflict_assets: conflict_map.len(),
                    only_in_primary,
                    only_in_conflict,
                    newer_in_conflict,
                    newer_in_primary,
                    diverged_same_ts,
                    samples,
                });
            }
        }

        Ok(ConflictInspectReport {
            has_conflict: !conflict_files.is_empty(),
            conflict_files,
            sqlite_diffs,
        })
    }

    /// Resolve cloud-sync conflicts safely (`strategy`: `"keep_primary"` | `"keep_conflict"` | `"merge_latest"` | `"keep_both"`).
    /// ALWAYS archives displaced/conflicting files into out-of-library `archive_dir` (never deletes data blindly!).
    pub fn resolve_sync_conflicts(
        lib_dir: &Path,
        strategy: &str,
        preferred_conflict_file: Option<&str>,
        archive_dir: Option<&Path>,
    ) -> StoreResult<ConflictResolveReport> {
        Self::resolve_sync_conflicts_ex(
            &[lib_dir],
            &lib_dir.join("catalog.sqlite"),
            strategy,
            preferred_conflict_file,
            &[],
            archive_dir,
        )
    }

    /// Extended conflict resolver supporting multi-directory scan (`scan_dirs`), external macOS
    /// `NSFileVersion` conflict DB copies (`extra_conflict_paths`), all 4 strategies
    /// (`keep_primary`, `keep_conflict`, `merge_latest`, `keep_both`), full Schema v1+v2 merge
    /// with FTS5 rebuild, `-wal`/`-shm` cleanup on replacement, and mandatory `PRAGMA integrity_check`.
    pub fn resolve_sync_conflicts_ex(
        scan_dirs: &[&Path],
        primary_db: &Path,
        strategy: &str,
        preferred_conflict_file: Option<&str>,
        extra_conflict_paths: &[PathBuf],
        archive_dir: Option<&Path>,
    ) -> StoreResult<ConflictResolveReport> {
        let strat = strategy.trim().to_ascii_lowercase();
        if !matches!(
            strat.as_str(),
            "keep_primary" | "keep_conflict" | "merge_latest" | "keep_both"
        ) {
            return Err(StoreError::InvalidArgument(format!(
                "invalid conflict resolve strategy: {strategy} (expected keep_primary|keep_conflict|merge_latest|keep_both)"
            )));
        }

        let effective_scan_dirs = filter_conflict_scan_dirs(scan_dirs, primary_db);
        let mut fs_entries: Vec<(String, PathBuf)> = Vec::new();
        let mut seen_canon: std::collections::HashSet<PathBuf> = std::collections::HashSet::new();
        for dir in &effective_scan_dirs {
            for rel in scan_sync_conflict_files(dir) {
                let abs = dir.join(&rel);
                let canon = fs::canonicalize(&abs).unwrap_or_else(|_| abs.clone());
                if seen_canon.insert(canon) {
                    fs_entries.push((rel, abs));
                }
            }
        }
        let mut extra_entries: Vec<(String, PathBuf)> = Vec::new();
        for ep in extra_conflict_paths {
            if !ep.is_file() {
                continue;
            }
            let canon = fs::canonicalize(ep).unwrap_or_else(|_| ep.clone());
            if seen_canon.insert(canon) {
                extra_entries.push((ep.to_string_lossy().into_owned(), ep.clone()));
            }
        }

        if fs_entries.is_empty() && extra_entries.is_empty() {
            return Ok(ConflictResolveReport {
                strategy: strat,
                archived_files: Vec::new(),
                archive_dir: String::new(),
                merged_inserted: 0,
                merged_updated: 0,
                remaining_conflicts: Vec::new(),
            });
        }

        let ts = now_ms();
        let arch_base = archive_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| default_backups_dir().join("conflict-archive"));
        let arch_dir = arch_base.join(format!("resolve_{ts}_{}", std::process::id()));
        fs::create_dir_all(&arch_dir)?;

        if primary_db.is_file() {
            let backup_dst = arch_dir.join("catalog.primary.backup.sqlite");
            let backup_dst_s = backup_dst.to_string_lossy().into_owned();
            // Hot-backup via `VACUUM INTO` so uncheckpointed `-wal` frames are captured atomically.
            let vacuum_ok = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_WRITE)
                .or_else(|_| Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY))
                .and_then(|bconn| {
                    let _ = bconn.execute_batch("PRAGMA busy_timeout = 5000;");
                    bconn.execute("VACUUM INTO ?1", params![backup_dst_s])?;
                    Ok(())
                })
                .is_ok()
                && backup_dst.is_file()
                && fs::metadata(&backup_dst).map(|m| m.len() > 0).unwrap_or(false);
            if !vacuum_ok {
                let _ = fs::remove_file(&backup_dst);
                let _ = fs::copy(primary_db, &backup_dst);
            }
        }

        let mut merged_inserted = 0usize;
        let mut merged_updated = 0usize;

        if strat == "keep_conflict" {
            let chosen_path = if let Some(pref) = preferred_conflict_file
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let pref_canon = fs::canonicalize(pref).ok();
                fs_entries
                    .iter()
                    .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                    .find(|(rel, abs)| {
                        rel == pref
                            || abs.to_string_lossy() == pref
                            || abs.file_name().and_then(|s| s.to_str()) == Some(pref)
                            || pref_canon.as_ref().is_some_and(|pc| {
                                fs::canonicalize(abs).ok().as_ref() == Some(pc)
                            })
                    })
                    .map(|(_, p)| p.clone())
                    .or_else(|| {
                        extra_entries
                            .iter()
                            .find(|(lbl, abs)| {
                                lbl == pref
                                    || abs.to_string_lossy() == pref
                                    || abs.file_name().and_then(|s| s.to_str()) == Some(pref)
                                    || pref_canon.as_ref().is_some_and(|pc| {
                                        fs::canonicalize(abs).ok().as_ref() == Some(pc)
                                    })
                            })
                            .map(|(_, p)| p.clone())
                    })
            } else {
                fs_entries
                    .iter()
                    .find(|(rel, _)| is_sqlite_conflict_db_path(rel))
                    .map(|(_, p)| p.clone())
                    .or_else(|| extra_entries.first().map(|(_, p)| p.clone()))
            }
            .ok_or_else(|| {
                StoreError::NotFound(
                    "no matching discovered sqlite conflict candidate to promote".into(),
                )
            })?;

            if !chosen_path.is_file() {
                return Err(StoreError::NotFound(format!(
                    "conflict sqlite not found: {}",
                    chosen_path.display()
                )));
            }
            // Validate conflict DB opens cleanly and passes integrity check before promoting
            {
                let check =
                    Connection::open_with_flags(&chosen_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
                validate_schema_readonly(&check)?;
                let ic: String = check
                    .query_row("PRAGMA integrity_check", [], |r| r.get(0))
                    .unwrap_or_else(|_| "error".into());
                if !ic.eq_ignore_ascii_case("ok") {
                    return Err(StoreError::Conflict(format!(
                        "conflict sqlite failed integrity_check: {ic}"
                    )));
                }
            }
            let db_parent = primary_db
                .parent()
                .ok_or_else(|| StoreError::InvalidArgument("invalid primary_db parent".into()))?;
            // Stage and fsync `tmp_dst` BEFORE deleting `-wal`/`-shm`/`-journal` so a failed
            // copy never discards live primary WAL frames!
            let tmp_dst = db_parent.join(format!(".catalog.promote.tmp-{}", std::process::id()));
            let stage_res = (|| -> std::io::Result<()> {
                let mut src_f = fs::File::open(&chosen_path)?;
                let mut dst_f = OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .open(&tmp_dst)?;
                std::io::copy(&mut src_f, &mut dst_f)?;
                dst_f.sync_all()?;
                Ok(())
            })();
            if let Err(e) = stage_res {
                let _ = fs::remove_file(&tmp_dst);
                return Err(StoreError::Io(e));
            }
            for suffix in ["-wal", "-shm", "-journal"] {
                let mut os = primary_db.as_os_str().to_os_string();
                os.push(suffix);
                let sidecar = PathBuf::from(os);
                if sidecar.exists() {
                    let _ = fs::remove_file(&sidecar);
                }
            }
            if let Err(e) = fs::rename(&tmp_dst, primary_db) {
                let _ = fs::remove_file(&tmp_dst);
                return Err(StoreError::Io(e));
            }
        } else if strat == "merge_latest" && primary_db.is_file() {
            let mut pconn =
                Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            pconn.execute_batch(COMMON_SAFE_PRAGMAS)?;
            init_or_validate_schema_with_backup(&pconn, Some(primary_db), None)?;

            let sqlite_paths: Vec<PathBuf> = fs_entries
                .iter()
                .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                .map(|(_, p)| p.clone())
                .chain(extra_entries.iter().map(|(_, p)| p.clone()))
                .collect();

            for cp in sqlite_paths {
                if !cp.is_file() {
                    continue;
                }
                let Ok(cconn) = Connection::open_with_flags(&cp, OpenFlags::SQLITE_OPEN_READ_ONLY)
                else {
                    continue;
                };
                if !conflict_merge::sqlite_has_table(&cconn, "assets") {
                    continue;
                }
                let (ins, upd) = conflict_merge::merge_conflict_db_into_primary(&mut pconn, &cconn, ts)?;
                merged_inserted += ins;
                merged_updated += upd;
            }
        } else if strat == "keep_both" {
            // Preserve every conflicting SQLite DB as an explicit standalone snapshot copy in arch_dir
            // while keeping primary_db untouched and clearing conflicts from the library directory.
            for (idx, (_, cp)) in fs_entries
                .iter()
                .filter(|(rel, _)| is_sqlite_conflict_db_path(rel))
                .chain(extra_entries.iter())
                .enumerate()
            {
                if cp.is_file() {
                    let fname = cp
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("conflict.sqlite");
                    let _ = fs::copy(cp, arch_dir.join(format!("kept_conflict_{idx}_{fname}")));
                }
            }
        }

        // Archive all filesystem conflict files out of scan_dirs and copy extra NSFileVersion paths into arch_dir
        let mut archived_files = Vec::new();
        for (idx, (rel, src)) in fs_entries.iter().enumerate() {
            if !src.exists() {
                continue;
            }
            let flat = rel.replace('/', "__");
            let mut dst = arch_dir.join(&flat);
            if dst.exists() {
                dst = arch_dir.join(format!("{idx}__{flat}"));
            }
            if fs::rename(src, &dst).is_err() {
                fs::copy(src, &dst)?;
                fs::remove_file(src)?;
            }
            archived_files.push(rel.clone());
        }
        for (idx, (lbl, src)) in extra_entries.iter().enumerate() {
            if !src.exists() {
                continue;
            }
            let base_name = src
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("version.sqlite");
            let dst = arch_dir.join(format!("version_{idx}__{base_name}"));
            let _ = fs::copy(src, &dst);
            archived_files.push(lbl.clone());
        }

        // Mandatory post-resolution PRAGMA integrity_check on primary_db
        if primary_db.is_file() {
            let check = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            let ic: String = check
                .query_row("PRAGMA integrity_check", [], |r| r.get(0))
                .unwrap_or_else(|_| "error".into());
            if !ic.eq_ignore_ascii_case("ok") {
                return Err(StoreError::Conflict(format!(
                    "post-resolution integrity_check failed: {ic}"
                )));
            }
        }

        let remaining_conflicts = scan_sync_conflicts_in_dirs(&effective_scan_dirs);
        Ok(ConflictResolveReport {
            strategy: strat,
            archived_files,
            archive_dir: arch_dir.to_string_lossy().into_owned(),
            merged_inserted,
            merged_updated,
            remaining_conflicts,
        })
    }
}

fn is_inplace_catalog_db(primary_db: &Path) -> bool {
    if !primary_db.is_file() || is_cloud_evicted_path(primary_db) {
        return false;
    }
    let Ok(conn) = Connection::open_with_flags(primary_db, OpenFlags::SQLITE_OPEN_READ_ONLY) else {
        return false;
    };
    let mode: Option<String> = conn
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'mode'",
            [],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten();
    mode.as_deref().is_some_and(|m| {
        m.eq_ignore_ascii_case(StoreMode::InPlace.as_str())
            || m.eq_ignore_ascii_case("in_place")
            || m.eq_ignore_ascii_case("in-place")
    })
}

/// Defense-in-depth boundary guard: for In-Place catalogs (`library_meta.mode = 'in_place'`),
/// restrict conflict scanning & archival strictly to the out-of-library `primary_db.parent()`
/// directory (`STATE_DIR/inplace/<id>/`), ensuring `inspect_sync_conflicts_ex` and
/// `resolve_sync_conflicts_ex` NEVER scan, rename, or remove files inside the user's mounted folder.
fn filter_conflict_scan_dirs<'a>(scan_dirs: &[&'a Path], primary_db: &'a Path) -> Vec<&'a Path> {
    if is_inplace_catalog_db(primary_db) {
        return primary_db.parent().into_iter().collect();
    }
    scan_dirs.to_vec()
}

fn is_sqlite_conflict_db_path(rel_or_name: &str) -> bool {
    let low = rel_or_name.to_ascii_lowercase();
    if low.ends_with("-wal") || low.ends_with("-shm") || low.ends_with("-journal") {
        return false;
    }
    low.ends_with(".sqlite") || low.contains(".sqlite-") || low.contains(".sqlite.")
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ConflictAssetSummary {
    name: String,
    star: i64,
    triage: i64,
    annotation: String,
    is_deleted: bool,
    mtime_ms: i64,
    deleted_at_ms: Option<i64>,
    btime_ms: i64,
    tags: Vec<String>,
}

fn load_conflict_asset_summary_map(conn: &Connection) -> StoreResult<HashMap<String, ConflictAssetSummary>> {
    let mut map = HashMap::new();
    let mut stmt = conn.prepare(
        "SELECT id, name, star, triage, annotation, is_deleted, mtime_ms, deleted_at_ms, btime_ms FROM assets",
    )?;
    let mut rows = stmt.query([])?;
    while let Some(r) = rows.next()? {
        map.insert(
            r.get::<_, String>(0)?,
            ConflictAssetSummary {
                name: r.get(1)?,
                star: r.get(2)?,
                triage: r.get(3)?,
                annotation: r.get(4)?,
                is_deleted: r.get::<_, i64>(5)? != 0,
                mtime_ms: r.get(6)?,
                deleted_at_ms: r.get(7)?,
                btime_ms: r.get(8)?,
                tags: Vec::new(),
            },
        );
    }
    if conflict_merge::sqlite_has_table(conn, "asset_tags") && conflict_merge::sqlite_has_table(conn, "tags") {
        let mut stmt = conn.prepare(
            "SELECT at.asset_id, t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id
             WHERE at.is_shadow = 0 ORDER BY at.asset_id, t.name_lower",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            if let Some(asset) = map.get_mut(&r.get::<_, String>(0)?) {
                asset.tags.push(r.get(1)?);
            }
        }
    }
    Ok(map)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictDiffSample {
    pub asset_id: String,
    pub name: String,
    pub primary_mtime_ms: i64,
    pub conflict_mtime_ms: i64,
    pub primary_star: i64,
    pub conflict_star: i64,
    pub primary_triage: i64,
    pub conflict_triage: i64,
    pub primary_name: Option<String>,
    pub conflict_name: Option<String>,
    pub primary_deleted: bool,
    pub conflict_deleted: bool,
    pub primary_annotation: String,
    pub conflict_annotation: String,
    pub primary_tags: Vec<String>,
    pub conflict_tags: Vec<String>,
    pub merged_tags: Vec<String>,
    pub prefer_conflict: bool,
}

impl ConflictDiffSample {
    fn from_rows(
        id: &str,
        primary: Option<&ConflictAssetSummary>,
        conflict: Option<&ConflictAssetSummary>,
        primary_deletions: &conflict_merge::HarvestedTombstones,
        conflict_deletions: &conflict_merge::HarvestedTombstones,
    ) -> Self {
        let prefer_conflict = conflict.is_some_and(|c| {
            let timestamp = c.mtime_ms.max(c.deleted_at_ms.unwrap_or(0)).max(c.btime_ms);
            !primary_deletions.asset_removed(id, timestamp) && !conflict_deletions.asset_removed(id, timestamp)
                && primary.is_none_or(|p| conflict_merge::prefer_conflict_row(
                    p.mtime_ms, p.is_deleted, p.deleted_at_ms, c.mtime_ms, c.is_deleted, c.deleted_at_ms,
                ))
        });
        let primary_tags = primary.map(|p| p.tags.clone()).unwrap_or_default();
        let conflict_tags = conflict.map(|c| c.tags.clone()).unwrap_or_default();
        let mut tags = std::collections::BTreeMap::new();
        for name in &primary_tags {
            let key = name.to_lowercase();
            if !conflict_deletions.tag_removed(id, &key) {
                tags.insert(key, name.clone());
            }
        }
        for name in &conflict_tags {
            let key = name.to_lowercase();
            if !primary_deletions.tag_removed(id, &key) && !conflict_deletions.tag_removed(id, &key) {
                tags.entry(key).or_insert_with(|| name.clone());
            }
        }
        Self {
            asset_id: id.into(),
            name: conflict.or(primary).map(|s| s.name.clone()).unwrap_or_default(),
            primary_mtime_ms: primary.map_or(0, |p| p.mtime_ms),
            conflict_mtime_ms: conflict.map_or(0, |c| c.mtime_ms),
            primary_star: primary.map_or(0, |p| p.star),
            conflict_star: conflict.map_or(0, |c| c.star),
            primary_triage: primary.map_or(0, |p| p.triage),
            conflict_triage: conflict.map_or(0, |c| c.triage),
            primary_name: primary.map(|p| p.name.clone()),
            conflict_name: conflict.map(|c| c.name.clone()),
            primary_deleted: primary.is_some_and(|p| p.is_deleted),
            conflict_deleted: conflict.is_some_and(|c| c.is_deleted),
            primary_annotation: primary.map(|p| p.annotation.clone()).unwrap_or_default(),
            conflict_annotation: conflict.map(|c| c.annotation.clone()).unwrap_or_default(),
            primary_tags,
            conflict_tags,
            merged_tags: tags.into_values().collect(),
            prefer_conflict,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictSqliteDiff {
    pub conflict_file: String,
    pub primary_assets: usize,
    pub conflict_assets: usize,
    pub only_in_primary: usize,
    pub only_in_conflict: usize,
    pub newer_in_conflict: usize,
    pub newer_in_primary: usize,
    pub diverged_same_ts: usize,
    pub samples: Vec<ConflictDiffSample>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictInspectReport {
    pub has_conflict: bool,
    pub conflict_files: Vec<String>,
    pub sqlite_diffs: Vec<ConflictSqliteDiff>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictResolveReport {
    pub strategy: String,
    pub archived_files: Vec<String>,
    pub archive_dir: String,
    pub merged_inserted: usize,
    pub merged_updated: usize,
    pub remaining_conflicts: Vec<String>,
}
