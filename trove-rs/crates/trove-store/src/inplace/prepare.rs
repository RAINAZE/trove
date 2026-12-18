//! Phase one: build a reconciliation plan without taking a catalog write lock.

use super::scan::{
    collect_xmp_sibling_assets, dir_prefix_bounds, insert_disk_entry, is_rel_path_ignored,
    normalize_icloud_placeholder_rel, rel_file_stem_and_ext, rel_parent_dir, stat_disk_entry,
    stat_icloud_placeholder_entry, to_clean_rel_path, walk_inplace_tree,
};
use super::*;

/// Racy-mtime safety window (2 seconds): do not skip reparsing a sidecar on
/// `prev_mtime_ns == mtime_ns` when the file was modified recently enough that a
/// coarse-clock filesystem or same-tick write could leave `mtime_ns` unchanged.
const XMP_MTIME_RACY_WINDOW_NS: u64 = 2_000_000_000;

fn read_sidecar_with_mtime(asset_path: &Path, prev_mtime_ns: Option<i64>) -> Option<(XmpSidecarData, i64)> {
    let (sp_opt, mtime_ns) = sidecar_mtime_ns_for_asset(asset_path);
    let sp = sp_opt?;
    if let Some(prev) = prev_mtime_ns {
        if prev > 0 && prev == mtime_ns {
            let now_ns = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .ok()
                .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
                .unwrap_or(0);
            let within_racy_window = now_ns > 0
                && mtime_ns > 0
                && now_ns.abs_diff(mtime_ns) < XMP_MTIME_RACY_WINDOW_NS;
            if !within_racy_window {
                return None;
            }
        }
    }
    let data = read_xmp_file(&sp).ok().flatten()?;
    Some((data, mtime_ns))
}

fn sidecar_rel_candidates(rel: &str) -> [String; 4] {
    let p = Path::new(rel);
    let stem_xmp = p.with_extension("xmp").to_string_lossy().replace('\\', "/");
    let full_xmp = format!("{rel}.xmp");
    let stem_upper = p.with_extension("XMP").to_string_lossy().replace('\\', "/");
    let full_upper = format!("{rel}.XMP");
    [stem_xmp, full_xmp, stem_upper, full_upper]
}

fn read_sidecar_with_walk_cache(
    root_abs: &Path,
    rel: &str,
    asset_path: &Path,
    prev_mtime_ns: Option<i64>,
    walk_cache: Option<(&HashMap<String, i64>, &HashSet<String>, bool)>,
    xmp_stat_calls: &AtomicUsize,
) -> Option<(XmpSidecarData, i64)> {
    if let Some((xmp_map, walked_dirs, walk_complete)) = walk_cache {
        let parent_rel = rel_parent_dir(rel).unwrap_or("");
        if walk_complete || walked_dirs.contains(parent_rel) {
            let cands = sidecar_rel_candidates(rel);
            let found = cands
                .iter()
                .find_map(|c| xmp_map.get(c).copied().map(|mt| (c, mt)));
            let (cand_rel, mtime_ns) = found?;
            if let Some(prev) = prev_mtime_ns {
                if prev > 0 && prev == mtime_ns {
                    let now_ns = SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .ok()
                        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
                        .unwrap_or(0);
                    let within_racy_window = now_ns > 0
                        && mtime_ns > 0
                        && now_ns.abs_diff(mtime_ns) < XMP_MTIME_RACY_WINDOW_NS;
                    if !within_racy_window {
                        return None;
                    }
                }
            }
            let sp = root_abs.join(cand_rel);
            let data = read_xmp_file(&sp).ok().flatten()?;
            return Some((data, mtime_ns));
        }
    }
    xmp_stat_calls.fetch_add(1, Ordering::Relaxed);
    read_sidecar_with_mtime(asset_path, prev_mtime_ns)
}

pub(super) fn resolve_net_reconcile_concurrency(conn: &Connection) -> usize {
    conn.query_row(
        "SELECT value FROM library_meta WHERE key = ?1",
        params![NET_RECONCILE_CONCURRENCY_META_KEY],
        |r| r.get::<_, String>(0),
    )
    .ok()
    .and_then(|s| s.trim().parse::<usize>().ok())
    .unwrap_or(DEFAULT_NET_RECONCILE_CONCURRENCY)
    .clamp(MIN_NET_RECONCILE_CONCURRENCY, MAX_NET_RECONCILE_CONCURRENCY)
}

fn load_xmp_mtimes_for_ids(conn: &Connection, ids: &[String]) -> HashMap<String, i64> {
    let mut out = HashMap::new();
    for chunk in ids.chunks(250) {
        let placeholders: String = std::iter::repeat_n("?", chunk.len())
            .collect::<Vec<_>>()
            .join(",");
        let sql = format!("SELECT id, xmp_mtime_ns FROM assets WHERE id IN ({placeholders})");
        let Ok(mut stmt) = conn.prepare(&sql) else { continue };
        let dyn_params: Vec<&dyn rusqlite::ToSql> = chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
        if let Ok(mut rows) = stmt.query(rusqlite::params_from_iter(dyn_params)) {
            while let Ok(Some(r)) = rows.next() {
                if let (Ok(id), Ok(mt)) = (r.get::<_, String>(0), r.get::<_, i64>(1)) {
                    out.insert(id, mt);
                }
            }
        };
    }
    out
}

fn prepare_single_root_plan<F>(
    conn: &Connection,
    root: &InPlaceRootRow,
    fallback_root_dir: &Path,
    changed_paths: &[String],
    full_scan: bool,
    probe: &F,
) -> StoreResult<ReconcileRootPlan>
where
    F: Fn(&Path, &str, bool) -> InPlaceFileProbe + Send + Sync,
{
    let root_id = root.root_id.clone();
    let root_abs = fs::canonicalize(&root.abs_path)
        .or_else(|_| fs::canonicalize(fallback_root_dir))
        .unwrap_or_else(|_| PathBuf::from(&root.abs_path));
    let ignore_globs_raw: Vec<String> =
        serde_json::from_str(&root.ignore_globs_json).unwrap_or_default();
    let ignore_globs = CompiledIgnoreGlobs::compile(&ignore_globs_raw);
    let xmp_mode = XmpMode::parse(&root.xmp_mode).unwrap_or(XmpMode::Off);
    let read_xmp = matches!(xmp_mode, XmpMode::Read | XmpMode::ReadWrite);

    let make_offline = || ReconcileRootPlan {
        root_id: root_id.clone(),
        root_abs: root_abs.clone(),
        xmp_mode,
        offline: true,
        empty_noop: false,
        scanned: 0,
        unchanged: 0,
        skipped_ignored: 0,
        skipped_cloud_evicted: 0,
        prefix_hash_reads: 0,
        probed_files: 0,
        xmp_stat_calls: 0,
        fs_dirs: BTreeSet::new(),
        removed_dir_hints: Vec::new(),
        probed_moves: Vec::new(),
        probed_updates: Vec::new(),
        probed_new: Vec::new(),
        unchanged_xmp_hits: Vec::new(),
        missing_candidates: HashMap::new(),
        missing_member_rels: Vec::new(),
    };

    // Offline / unmounted volume check (L3 protection: NEVER clear records!)
    let root_readable = root_abs.is_dir() && fs::read_dir(&root_abs).is_ok();
    if !root_readable {
        return Ok(make_offline());
    }
    if let Some(ref stored_vu) = root.volume_uuid {
        // Network mountpoint shadowing guard: if this root belongs to a network volume (`netvol:*`)
        // but `root_abs` is NOT currently on a network mount (e.g. local non-empty directory
        // shadowing an unmounted `/Volumes/NAS`), treat as offline immediately — NEVER mark missing!
        if stored_vu.starts_with("netvol:") && !crate::is_network_mount(&root_abs) {
            return Ok(make_offline());
        }
        if let Some(cur_vu) = volume_uuid_for_path(&root_abs) {
            if &cur_vu != stored_vu {
                let is_empty_dir = fs::read_dir(&root_abs)
                    .map(|mut rd| rd.next().is_none())
                    .unwrap_or(false);
                let existing_count: i64 = conn
                    .query_row(
                        "SELECT COUNT(*) FROM assets WHERE root_id = ?1 AND is_deleted = 0",
                        params![root_id],
                        |r| r.get(0),
                    )
                    .unwrap_or(0);
                if is_empty_dir && existing_count > 0 {
                    return Ok(make_offline());
                }
            }
        }
    }

    let net_profile = crate::load_net_profile_from_conn(conn);
    let is_net = crate::effective_is_network_mount(&root_abs, net_profile);
    let cache_xmp_walk = is_net && read_xmp;

    let root_norm_str = norm_path_string(&root_abs);
    let mut fs_dirs: BTreeSet<String> = BTreeSet::new();
    let mut disk_entries: HashMap<String, DiskEntry> = HashMap::new();
    let mut walked_xmp_mtimes: HashMap<String, i64> = HashMap::new();
    let mut walked_xmp_dirs: HashSet<String> = HashSet::new();
    let mut skipped_ignored = 0usize;
    let mut skipped_cloud_evicted = 0usize;
    let mut db_by_id: HashMap<String, AssetRow> = HashMap::new();
    let mut db_id_by_rel: HashMap<String, String> = HashMap::new();
    let mut db_member_by_rel: HashMap<String, (String, i64, i64, bool)> = HashMap::new();
    let mut missing_rel_hints: HashSet<String> = HashSet::new();
    let mut explicit_xmp_rels: HashSet<String> = HashSet::new();
    let mut removed_dir_hints: Vec<String> = Vec::new();
    let mut existing_fs_dirs_db: HashSet<String> = HashSet::new();

    {
        let mut stmt = conn
            .prepare_cached("SELECT fs_rel_dir FROM folders WHERE source = 'fs' AND fs_rel_dir IS NOT NULL")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let d: String = r.get(0)?;
            existing_fs_dirs_db.insert(d);
        }
    }

    if full_scan {
        walk_inplace_tree(
            &root_abs,
            "",
            &ignore_globs,
            &mut fs_dirs,
            &mut disk_entries,
            &mut skipped_ignored,
            if cache_xmp_walk {
                Some(&mut walked_xmp_mtimes)
            } else {
                None
            },
            if cache_xmp_walk {
                Some(&mut walked_xmp_dirs)
            } else {
                None
            },
        );
        let sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1");
        let mut stmt = conn.prepare(&sql)?;
        let mut rows = stmt.query(params![root_id])?;
        while let Some(r) = rows.next()? {
            let row = map_asset_row(r)?;
            db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
            db_by_id.insert(row.id.clone(), row);
        }
        if let Ok(mut mstmt) = conn.prepare(
            "SELECT rel_path, parent_asset_id, size_bytes, file_mtime_ns, is_missing
             FROM asset_members WHERE root_id = ?1 AND is_primary = 0",
        ) {
            if let Ok(mut mrows) = mstmt.query(params![root_id]) {
                while let Ok(Some(r)) = mrows.next() {
                    if let (Ok(mrel), Ok(pid), Ok(sz), Ok(mt), Ok(miss)) = (
                        r.get::<_, String>(0),
                        r.get::<_, String>(1),
                        r.get::<_, i64>(2),
                        r.get::<_, i64>(3),
                        r.get::<_, i64>(4),
                    ) {
                        db_member_by_rel.insert(mrel, (pid, sz, mt, miss != 0));
                    }
                }
            }
        }
    } else {
        let mut norm_rels: BTreeSet<String> = BTreeSet::new();
        for raw in changed_paths {
            if let Some(rel) = to_clean_rel_path(raw, &root_abs, &root_norm_str) {
                let logical = normalize_icloud_placeholder_rel(&rel);
                norm_rels.insert(logical);
            }
        }
        if norm_rels.is_empty() {
            return Ok(ReconcileRootPlan {
                root_id,
                root_abs,
                xmp_mode,
                offline: false,
                empty_noop: true,
                scanned: 0,
                unchanged: 0,
                skipped_ignored: 0,
                skipped_cloud_evicted: 0,
                prefix_hash_reads: 0,
                probed_files: 0,
                xmp_stat_calls: 0,
                fs_dirs,
                removed_dir_hints,
                probed_moves: Vec::new(),
                probed_updates: Vec::new(),
                probed_new: Vec::new(),
                unchanged_xmp_hits: Vec::new(),
                missing_candidates: HashMap::new(),
                missing_member_rels: Vec::new(),
            });
        }

        let mut dir_prefixes_to_load: Vec<String> = Vec::new();
        let mut rels_to_load: Vec<String> = Vec::new();
        let mut root_dir_scanned = false;

        for rel in norm_rels {
            if rel.is_empty() {
                if let Ok(rd) = fs::read_dir(&root_abs) {
                    root_dir_scanned = true;
                    if cache_xmp_walk {
                        walked_xmp_dirs.insert(String::new());
                    }
                    for entry in rd.flatten() {
                        let Some(fname) = entry.file_name().to_str().map(str::to_string) else {
                            continue;
                        };
                        if let Some(real_name) = crate::parse_icloud_placeholder_name(&fname) {
                            if !is_default_ignored_name(real_name)
                                && !ignore_globs.matches(real_name, real_name)
                            {
                                let (_, ext) = rel_file_stem_and_ext(real_name);
                                if is_supported_inplace_ext(&ext) {
                                    if let Some(de) = stat_icloud_placeholder_entry(
                                        &entry.path(),
                                        root_abs.join(real_name),
                                        real_name.to_string(),
                                    ) {
                                        rels_to_load.push(real_name.to_string());
                                        insert_disk_entry(&mut disk_entries, de);
                                    }
                                }
                            } else {
                                skipped_ignored += 1;
                            }
                            continue;
                        }
                        if is_default_ignored_name(&fname)
                            || ignore_globs.matches(&fname, &fname)
                        {
                            skipped_ignored += 1;
                            continue;
                        }
                        let Ok(ft) = entry.file_type() else { continue };
                        let p = entry.path();
                        if ft.is_dir() && !ft.is_symlink() {
                            if is_skipped_bundle_dir(&p) {
                                skipped_ignored += 1;
                            } else if is_asset_package_dir(&p) {
                                if let Some(de) = stat_disk_entry(&p, fname.clone(), true) {
                                    rels_to_load.push(fname.clone());
                                    insert_disk_entry(&mut disk_entries, de);
                                }
                            } else {
                                fs_dirs.insert(fname.clone());
                                if !existing_fs_dirs_db.contains(&fname) {
                                    walk_inplace_tree(
                                        &root_abs,
                                        &fname,
                                        &ignore_globs,
                                        &mut fs_dirs,
                                        &mut disk_entries,
                                        &mut skipped_ignored,
                                        if cache_xmp_walk {
                                            Some(&mut walked_xmp_mtimes)
                                        } else {
                                            None
                                        },
                                        if cache_xmp_walk {
                                            Some(&mut walked_xmp_dirs)
                                        } else {
                                            None
                                        },
                                    );
                                }
                            }
                        } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                            let (_, ext) = rel_file_stem_and_ext(&fname);
                            if is_supported_inplace_ext(&ext) {
                                if let Some(de) = stat_disk_entry(&p, fname.clone(), false) {
                                    rels_to_load.push(fname.clone());
                                    insert_disk_entry(&mut disk_entries, de);
                                }
                            } else if cache_xmp_walk && ext == "xmp" {
                                if let Ok(md) = entry.metadata().or_else(|_| fs::metadata(&p)) {
                                    walked_xmp_mtimes.insert(fname, md_timestamps_ms_ns(&md).1);
                                }
                            }
                        }
                    }
                }
                continue;
            }

            if is_rel_path_ignored(&rel, &ignore_globs) {
                skipped_ignored += 1;
                continue;
            }

            let abs = root_abs.join(&rel);
            match fs::symlink_metadata(&abs) {
                Ok(smd) => {
                    let is_dir = smd.file_type().is_dir() && !smd.file_type().is_symlink();
                    let is_file = smd.file_type().is_file()
                        || (smd.file_type().is_symlink() && abs.is_file());
                    if is_dir {
                        if is_skipped_bundle_dir(&abs) {
                            skipped_ignored += 1;
                            continue;
                        }
                        if is_asset_package_dir(&abs) {
                            if let Some(de) = stat_disk_entry(&abs, rel.clone(), true) {
                                rels_to_load.push(rel.clone());
                                insert_disk_entry(&mut disk_entries, de);
                            }
                        } else {
                            fs_dirs.insert(rel.clone());
                            dir_prefixes_to_load.push(rel.clone());
                            if !existing_fs_dirs_db.contains(&rel) {
                                walk_inplace_tree(
                                    &root_abs,
                                    &rel,
                                    &ignore_globs,
                                    &mut fs_dirs,
                                    &mut disk_entries,
                                    &mut skipped_ignored,
                                    if cache_xmp_walk {
                                        Some(&mut walked_xmp_mtimes)
                                    } else {
                                        None
                                    },
                                    if cache_xmp_walk {
                                        Some(&mut walked_xmp_dirs)
                                    } else {
                                        None
                                    },
                                );
                            } else if let Ok(rd) = fs::read_dir(&abs) {
                                if cache_xmp_walk {
                                    walked_xmp_dirs.insert(rel.clone());
                                }
                                for entry in rd.flatten() {
                                    let Some(fname) =
                                        entry.file_name().to_str().map(str::to_string)
                                    else {
                                        continue;
                                    };
                                    if let Some(real_name) =
                                        crate::parse_icloud_placeholder_name(&fname)
                                    {
                                        let child_rel = format!("{rel}/{real_name}");
                                        if !is_default_ignored_name(real_name)
                                            && !ignore_globs.matches(&child_rel, real_name)
                                        {
                                            let (_, ext) = rel_file_stem_and_ext(&child_rel);
                                            if is_supported_inplace_ext(&ext) {
                                                if let Some(de) = stat_icloud_placeholder_entry(
                                                    &entry.path(),
                                                    root_abs.join(&child_rel),
                                                    child_rel.clone(),
                                                ) {
                                                    rels_to_load.push(child_rel);
                                                    insert_disk_entry(&mut disk_entries, de);
                                                }
                                            }
                                        } else {
                                            skipped_ignored += 1;
                                        }
                                        continue;
                                    }
                                    let child_rel = format!("{rel}/{fname}");
                                    if is_default_ignored_name(&fname)
                                        || ignore_globs.matches(&child_rel, &fname)
                                    {
                                        skipped_ignored += 1;
                                        continue;
                                    }
                                    let Ok(ft) = entry.file_type() else { continue };
                                    let cp = entry.path();
                                    if ft.is_dir() && !ft.is_symlink() {
                                        if is_skipped_bundle_dir(&cp) {
                                            skipped_ignored += 1;
                                        } else if is_asset_package_dir(&cp) {
                                            if let Some(de) =
                                                stat_disk_entry(&cp, child_rel.clone(), true)
                                            {
                                                rels_to_load.push(child_rel.clone());
                                                insert_disk_entry(&mut disk_entries, de);
                                            }
                                        } else {
                                            fs_dirs.insert(child_rel.clone());
                                            if !existing_fs_dirs_db.contains(&child_rel) {
                                                walk_inplace_tree(
                                                    &root_abs,
                                                    &child_rel,
                                                    &ignore_globs,
                                                    &mut fs_dirs,
                                                    &mut disk_entries,
                                                    &mut skipped_ignored,
                                                    if cache_xmp_walk {
                                                        Some(&mut walked_xmp_mtimes)
                                                    } else {
                                                        None
                                                    },
                                                    if cache_xmp_walk {
                                                        Some(&mut walked_xmp_dirs)
                                                    } else {
                                                        None
                                                    },
                                                );
                                            }
                                        }
                                    } else if ft.is_file() || (ft.is_symlink() && cp.is_file()) {
                                        let (_, ext) = rel_file_stem_and_ext(&child_rel);
                                        if is_supported_inplace_ext(&ext) {
                                            if let Some(de) =
                                                stat_disk_entry(&cp, child_rel.clone(), false)
                                            {
                                                rels_to_load.push(child_rel.clone());
                                                insert_disk_entry(&mut disk_entries, de);
                                            }
                                        } else if cache_xmp_walk && ext == "xmp" {
                                            if let Ok(md) =
                                                entry.metadata().or_else(|_| fs::metadata(&cp))
                                            {
                                                walked_xmp_mtimes
                                                    .insert(child_rel, md_timestamps_ms_ns(&md).1);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else if is_file {
                        let (_, ext) = rel_file_stem_and_ext(&rel);
                        if is_supported_inplace_ext(&ext) {
                            if let Some(de) = stat_disk_entry(&abs, rel.clone(), false) {
                                rels_to_load.push(rel.clone());
                                insert_disk_entry(&mut disk_entries, de);
                            }
                        } else if read_xmp && ext == "xmp" {
                            collect_xmp_sibling_assets(
                                &root_abs,
                                &rel,
                                &ignore_globs,
                                &mut disk_entries,
                                &mut rels_to_load,
                                &mut explicit_xmp_rels,
                            );
                        }
                    }
                }
                Err(_) => {
                    // Check for legacy iCloud Drive `.<name>.icloud` placeholder before marking missing!
                    let mut handled_evicted = false;
                    if let Some(ph) = crate::icloud_placeholder_path_for(&abs) {
                        if ph.is_file() {
                            let (_, ext) = rel_file_stem_and_ext(&rel);
                            if is_supported_inplace_ext(&ext) {
                                if let Some(de) =
                                    stat_icloud_placeholder_entry(&ph, abs.clone(), rel.clone())
                                {
                                    rels_to_load.push(rel.clone());
                                    insert_disk_entry(&mut disk_entries, de);
                                    handled_evicted = true;
                                }
                            }
                        }
                    }
                    if !handled_evicted {
                        missing_rel_hints.insert(rel.clone());
                        rels_to_load.push(rel.clone());
                        if existing_fs_dirs_db.contains(&rel)
                            || existing_fs_dirs_db
                                .iter()
                                .any(|d| d.starts_with(&format!("{rel}/")))
                        {
                            dir_prefixes_to_load.push(rel.clone());
                            removed_dir_hints.push(rel);
                        }
                    }
                }
            }
        }

        // Network dir-mtime polling: if root dir itself was scanned incrementally, also load
        // existing top-level DB rows so deleted top-level files are caught without a full scan.
        if is_net && root_dir_scanned {
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND instr(rel_path, '/') = 0"
            );
            let mut stmt = conn.prepare(&sql)?;
            let mut rows = stmt.query(params![root_id])?;
            while let Some(r) = rows.next()? {
                let row = map_asset_row(r)?;
                if !disk_entries.contains_key(&row.rel_path) {
                    let check_abs = root_abs.join(&row.rel_path);
                    if !check_abs.exists() && !crate::is_cloud_evicted_path(&check_abs) {
                        missing_rel_hints.insert(row.rel_path.clone());
                    }
                }
                db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                db_by_id.insert(row.id.clone(), row);
            }
        }

        for rel in disk_entries.keys() {
            rels_to_load.push(rel.clone());
        }
        rels_to_load.sort();
        rels_to_load.dedup();

        // Indexed lookup 1: exact `rel_path` matches
        for chunk in rels_to_load.chunks(250) {
            let placeholders: String = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND rel_path IN ({placeholders})"
            );
            let mut stmt = conn.prepare(&sql)?;
            let mut dyn_params: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
            dyn_params.push(&root_id);
            for s in chunk {
                dyn_params.push(s);
            }
            let mut rows = stmt.query(rusqlite::params_from_iter(dyn_params))?;
            while let Some(r) = rows.next()? {
                let row = map_asset_row(r)?;
                db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                db_by_id.insert(row.id.clone(), row);
            }
            let msql = format!(
                "SELECT rel_path, parent_asset_id, size_bytes, file_mtime_ns, is_missing \
                 FROM asset_members WHERE root_id = ?1 AND is_primary = 0 AND rel_path IN ({placeholders})"
            );
            if let Ok(mut mstmt) = conn.prepare(&msql) {
                let mut mdyn: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
                mdyn.push(&root_id);
                for s in chunk {
                    mdyn.push(s);
                }
                if let Ok(mut mrows) = mstmt.query(rusqlite::params_from_iter(mdyn)) {
                    while let Ok(Some(r)) = mrows.next() {
                        if let (Ok(mrel), Ok(pid), Ok(sz), Ok(mt), Ok(miss)) = (
                            r.get::<_, String>(0),
                            r.get::<_, String>(1),
                            r.get::<_, i64>(2),
                            r.get::<_, i64>(3),
                            r.get::<_, i64>(4),
                        ) {
                            db_member_by_rel.insert(mrel, (pid, sz, mt, miss != 0));
                        }
                    }
                }
            }
        }

        // Indexed lookup 2: directory prefix range scan
        if !dir_prefixes_to_load.is_empty() {
            dir_prefixes_to_load.sort();
            dir_prefixes_to_load.dedup();
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND rel_path >= ?2 AND rel_path < ?3"
            );
            let mut stmt = conn.prepare(&sql)?;
            for drel in &dir_prefixes_to_load {
                let (lo, hi) = dir_prefix_bounds(drel);
                let mut rows = stmt.query(params![root_id, lo, hi])?;
                while let Some(r) = rows.next()? {
                    let row = map_asset_row(r)?;
                    if !disk_entries.contains_key(&row.rel_path) {
                        let check_abs = root_abs.join(&row.rel_path);
                        if !check_abs.exists() && !crate::is_cloud_evicted_path(&check_abs) {
                            missing_rel_hints.insert(row.rel_path.clone());
                        }
                    }
                    db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                    db_by_id.insert(row.id.clone(), row);
                }
            }
        }

        // Indexed lookup 3: L1 `(fs_dev, fs_ino)` move/swap detection
        {
            let sql = format!(
                "SELECT {ASSET_SELECT_COLS} FROM assets WHERE root_id = ?1 AND fs_dev = ?2 AND fs_ino = ?3"
            );
            let mut stmt = conn.prepare_cached(&sql)?;
            for (rel, de) in &disk_entries {
                let already_same_ino = db_id_by_rel
                    .get(rel)
                    .and_then(|aid| db_by_id.get(aid))
                    .is_some_and(|r| r.fs_dev == de.fs_dev && r.fs_ino == de.fs_ino);
                if already_same_ino {
                    continue;
                }
                if let (Some(dev), Some(ino)) = (de.fs_dev, de.fs_ino) {
                    let mut rows = stmt.query(params![root_id, dev, ino])?;
                    while let Some(r) = rows.next()? {
                        let row = map_asset_row(r)?;
                        if !db_by_id.contains_key(&row.id) {
                            let old_still_same_ino = fs::metadata(root_abs.join(&row.rel_path))
                                .ok()
                                .map(|md| {
                                    #[cfg(unix)]
                                    {
                                        use std::os::unix::fs::MetadataExt;
                                        Some(md.dev() as i64) == row.fs_dev
                                            && Some(md.ino() as i64) == row.fs_ino
                                    }
                                    #[cfg(not(unix))]
                                    {
                                        let _ = md;
                                        false
                                    }
                                })
                                .unwrap_or(false);
                            if !old_still_same_ino {
                                missing_rel_hints.insert(row.rel_path.clone());
                                db_id_by_rel.insert(row.rel_path.clone(), row.id.clone());
                                db_by_id.insert(row.id.clone(), row);
                            }
                        }
                    }
                }
            }
        }
    }

    let scanned = disk_entries.len();

    // 4A. Exact (rel_path + same fs_dev/fs_ino) matches first
    let mut unchanged = 0usize;
    let mut unchanged_for_xmp: Vec<(AssetRow, PathBuf)> = Vec::new();
    let mut to_update_same_path: Vec<(AssetRow, DiskEntry, bool)> = Vec::new();
    let mut remaining_disk: Vec<DiskEntry> = Vec::new();
    let mut matched_db_ids: HashSet<String> = HashSet::new();
    let mut matched_member_rels: HashSet<String> = HashSet::new();

    for (rel, de) in disk_entries {
        if let Some(aid) = db_id_by_rel.get(&rel) {
            let old = db_by_id.get(aid).unwrap();
            if de.is_cloud_evicted {
                // Present-but-evicted on iCloud Drive: NEVER mark missing and NEVER open for probing!
                matched_db_ids.insert(aid.clone());
                skipped_cloud_evicted += 1;
                if !old.is_missing {
                    unchanged += 1;
                } else {
                    to_update_same_path.push((old.clone(), de, true));
                }
                continue;
            }
            let same_ino = old.fs_dev.is_some()
                && old.fs_ino.is_some()
                && old.fs_dev == de.fs_dev
                && old.fs_ino == de.fs_ino;
            if is_net {
                let same_stat_net = old.size_bytes == de.size_bytes
                    && old.file_mtime_ns.abs_diff(de.file_mtime_ns) <= NET_MTIME_TOLERANCE_NS;
                if same_stat_net {
                    matched_db_ids.insert(aid.clone());
                    if !old.is_missing {
                        unchanged += 1;
                        if read_xmp {
                            unchanged_for_xmp.push((old.clone(), de.abs_path));
                        }
                    } else {
                        to_update_same_path.push((old.clone(), de, true));
                    }
                    continue;
                }
                if same_ino {
                    matched_db_ids.insert(aid.clone());
                    to_update_same_path.push((old.clone(), de, old.is_missing));
                    continue;
                }
            } else if same_ino {
                matched_db_ids.insert(aid.clone());
                let same_stat =
                    old.size_bytes == de.size_bytes && old.file_mtime_ns == de.file_mtime_ns;
                if same_stat && !old.is_missing {
                    unchanged += 1;
                    if read_xmp {
                        unchanged_for_xmp.push((old.clone(), de.abs_path));
                    }
                } else {
                    to_update_same_path.push((old.clone(), de, old.is_missing));
                }
                continue;
            }
        } else if let Some((_, mem_sz, mem_mt, mem_missing)) = db_member_by_rel.get(&rel) {
            matched_member_rels.insert(rel.clone());
            let mem_same_stat = if is_net {
                *mem_sz == de.size_bytes
                    && mem_mt.abs_diff(de.file_mtime_ns) <= NET_MTIME_TOLERANCE_NS
            } else {
                *mem_sz == de.size_bytes && *mem_mt == de.file_mtime_ns
            };
            if de.is_cloud_evicted {
                skipped_cloud_evicted += 1;
                if !*mem_missing {
                    unchanged += 1;
                    continue;
                }
            } else if !*mem_missing && mem_same_stat {
                unchanged += 1;
                continue;
            }
        }
        remaining_disk.push(de);
    }

    let mut missing_member_rels: Vec<String> = Vec::new();
    for (mrel, (_, _, _, was_missing)) in &db_member_by_rel {
        if !matched_member_rels.contains(mrel)
            && !*was_missing
            && (full_scan || missing_rel_hints.contains(mrel))
        {
            missing_member_rels.push(mrel.clone());
        }
    }

    // O(1) HashSet replaces O(M*K) linear scan for path_changed_ino!
    let remaining_disk_rels: HashSet<&str> = remaining_disk
        .iter()
        .map(|de| de.rel_path.as_str())
        .collect();
    let mut candidate_db_rows: HashMap<String, AssetRow> = HashMap::new();
    for (aid, row) in &db_by_id {
        if matched_db_ids.contains(aid) {
            continue;
        }
        let path_changed_ino = remaining_disk_rels.contains(row.rel_path.as_str());
        if full_scan || missing_rel_hints.contains(&row.rel_path) || path_changed_ino {
            candidate_db_rows.insert(aid.clone(), row.clone());
        }
    }

    // 4B. L1 Same-Volume Move / Rename / Chain-Swap matching
    let mut dev_ino_to_db: HashMap<(i64, i64), Vec<String>> = HashMap::new();
    for (aid, row) in &candidate_db_rows {
        if let (Some(d), Some(i)) = (row.fs_dev, row.fs_ino) {
            dev_ino_to_db.entry((d, i)).or_default().push(aid.clone());
        }
    }

    let mut moves: Vec<MoveMatch> = Vec::new();
    let mut after_l1_disk: Vec<DiskEntry> = Vec::new();

    for de in remaining_disk {
        let matched_aid = if let (Some(d), Some(i)) = (de.fs_dev, de.fs_ino) {
            dev_ino_to_db
                .get(&(d, i))
                .and_then(|ids| if ids.len() == 1 { Some(ids[0].clone()) } else { None })
                .filter(|aid| candidate_db_rows.contains_key(aid))
        } else {
            None
        };

        if let Some(aid) = matched_aid {
            let old_row = candidate_db_rows.remove(&aid).unwrap();
            matched_db_ids.insert(aid);
            let needs_reprobe = old_row.size_bytes != de.size_bytes
                || old_row.file_mtime_ns != de.file_mtime_ns;
            let was_missing = old_row.is_missing;
            moves.push(MoveMatch {
                old_row,
                disk: de,
                needs_reprobe,
                was_missing,
                is_l2_relink: false,
                prefix_sha1: None,
            });
        } else {
            after_l1_disk.push(de);
        }
    }

    // 4C. Atomic-save inode swap at same `rel_path`
    let mut after_atomic_disk: Vec<DiskEntry> = Vec::new();
    for de in after_l1_disk {
        if let Some(aid) = db_id_by_rel.get(&de.rel_path) {
            if let Some(old_row) = candidate_db_rows.remove(aid) {
                matched_db_ids.insert(aid.clone());
                let was_missing = old_row.is_missing;
                to_update_same_path.push((old_row, de, was_missing));
                continue;
            }
        }
        after_atomic_disk.push(de);
    }

    let mut missing_candidates = candidate_db_rows;

    // Telemetry counters (production-safe metrics surfaced on `ReconcileReport`).
    let prefix_hash_reads = AtomicUsize::new(0);
    let probed_files = AtomicUsize::new(0);
    let xmp_stat_calls = AtomicUsize::new(0);

    // Bounded local Rayon pool for network volumes (default 6, clamped 4..=8), built lazily only
    // when parallel work actually runs so local volumes and no-op remounts spawn zero threads.
    let net_threads = if is_net {
        resolve_net_reconcile_concurrency(conn)
    } else {
        0
    };
    let net_pool_cell: std::cell::OnceCell<Option<rayon::ThreadPool>> = std::cell::OnceCell::new();
    let ensure_net_pool = || -> Option<&rayon::ThreadPool> {
        if !is_net {
            return None;
        }
        net_pool_cell
            .get_or_init(|| {
                rayon::ThreadPoolBuilder::new()
                    .num_threads(net_threads)
                    .build()
                    .ok()
            })
            .as_ref()
    };

    // Network volumes: collect exact sizes of missing candidates that carry a 20-byte prefix hash
    // so Step 6 avoids blind 8 KiB SMB reads while keeping L2 relink fully functional.
    let missing_sizes: HashSet<i64> = if is_net && !after_atomic_disk.is_empty() {
        let mut sizes: HashSet<i64> = missing_candidates
            .values()
            .filter(|row| {
                row.size_bytes > 0
                    && row
                        .content_prefix_sha1
                        .as_deref()
                        .is_some_and(|p| p.len() == 20)
            })
            .map(|row| row.size_bytes)
            .collect();
        if !full_scan {
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT DISTINCT size_bytes FROM assets \
                 WHERE root_id = ?1 AND is_missing = 1 AND size_bytes > 0 \
                   AND length(content_prefix_sha1) = 20",
            ) {
                if let Ok(mut rows) = stmt.query(params![root_id]) {
                    while let Ok(Some(r)) = rows.next() {
                        if let Ok(sz) = r.get::<_, i64>(0) {
                            sizes.insert(sz);
                        }
                    }
                }
            }
        }
        sizes
    } else {
        HashSet::new()
    };

    // 6. Compute 8 KiB prefix SHA-1 in parallel (skip packages and cloud-evicted items;
    //    on network volumes, hash ONLY files whose size matches a missing L2 candidate).
    let compute_step6_prefix = |de: DiskEntry| -> (DiskEntry, Option<Vec<u8>>) {
        let should_hash = if de.is_package || de.is_cloud_evicted {
            false
        } else if is_net {
            de.size_bytes > 0 && missing_sizes.contains(&de.size_bytes)
        } else {
            true
        };
        let pref = if should_hash {
            prefix_hash_reads.fetch_add(1, Ordering::Relaxed);
            prefix_sha1_8kb(&de.abs_path).ok().map(|b| b.to_vec())
        } else {
            None
        };
        (de, pref)
    };
    let disk_with_prefix: Vec<(DiskEntry, Option<Vec<u8>>)> = if after_atomic_disk.len() >= 4 {
        if let Some(pool) = ensure_net_pool() {
            pool.install(|| after_atomic_disk.into_par_iter().map(&compute_step6_prefix).collect())
        } else {
            after_atomic_disk.into_par_iter().map(&compute_step6_prefix).collect()
        }
    } else {
        after_atomic_disk.into_iter().map(&compute_step6_prefix).collect()
    };

    // 7. L2 Cross-Volume Move matching
    if !full_scan && !disk_with_prefix.is_empty() {
        let sql = format!(
            "SELECT {ASSET_SELECT_COLS} FROM assets \
             WHERE root_id = ?1 AND is_missing = 1 AND size_bytes = ?2 AND content_prefix_sha1 = ?3"
        );
        let mut stmt = conn.prepare_cached(&sql)?;
        for (de, pref_opt) in &disk_with_prefix {
            if de.size_bytes <= 0 {
                continue;
            }
            let Some(ref pref) = pref_opt else { continue };
            let mut rows = stmt.query(params![root_id, de.size_bytes, pref])?;
            while let Some(r) = rows.next()? {
                let row = map_asset_row(r)?;
                let old_abs = root_abs.join(&row.rel_path);
                if !matched_db_ids.contains(&row.id)
                    && !missing_candidates.contains_key(&row.id)
                    && !old_abs.exists()
                    && !crate::is_cloud_evicted_path(&old_abs)
                {
                    missing_candidates.insert(row.id.clone(), row);
                }
            }
        }
    }

    let mut l2_missing_map: HashMap<(i64, Vec<u8>), Vec<String>> = HashMap::new();
    for (aid, row) in &missing_candidates {
        if row.size_bytes > 0 {
            if let Some(ref pref) = row.content_prefix_sha1 {
                if pref.len() == 20 {
                    l2_missing_map
                        .entry((row.size_bytes, pref.clone()))
                        .or_default()
                        .push(aid.clone());
                }
            }
        }
    }

    let mut l2_new_counts: HashMap<(i64, Vec<u8>), usize> = HashMap::new();
    for (de, pref_opt) in &disk_with_prefix {
        if de.size_bytes > 0 {
            if let Some(ref pref) = pref_opt {
                *l2_new_counts.entry((de.size_bytes, pref.clone())).or_insert(0) += 1;
            }
        }
    }

    let mut truly_new: Vec<(DiskEntry, Option<Vec<u8>>)> = Vec::new();
    for (de, pref_opt) in disk_with_prefix {
        let mut l2_matched = None;
        if de.size_bytes > 0 {
            if let Some(ref pref) = pref_opt {
                let key = (de.size_bytes, pref.clone());
                if l2_new_counts.get(&key).copied() == Some(1) {
                    if let Some(aids) = l2_missing_map.get(&key) {
                        if aids.len() == 1 && missing_candidates.contains_key(&aids[0]) {
                            l2_matched = Some(aids[0].clone());
                        }
                    }
                }
            }
        }
        if let Some(aid) = l2_matched {
            let old_row = missing_candidates.remove(&aid).unwrap();
            let was_missing = old_row.is_missing;
            moves.push(MoveMatch {
                old_row,
                disk: de,
                needs_reprobe: false,
                was_missing,
                is_l2_relink: true,
                prefix_sha1: pref_opt,
            });
        } else {
            truly_new.push((de, pref_opt));
        }
    }

    // Load cached `xmp_mtime_ns` ONLY for `unchanged_for_xmp` so unchanged sidecars skip XML parse!
    let xmp_mtimes: HashMap<String, i64> = if read_xmp && !unchanged_for_xmp.is_empty() {
        let ids: Vec<String> = unchanged_for_xmp.iter().map(|(o, _)| o.id.clone()).collect();
        load_xmp_mtimes_for_ids(conn, &ids)
    } else {
        HashMap::new()
    };

    // 8. Off-lock parallel probing (strictly skip byte reads for cloud-evicted files!)
    let evicted_new_count = truly_new.iter().filter(|(de, _)| de.is_cloud_evicted).count();
    skipped_cloud_evicted += evicted_new_count;
    let xmp_walk_cache = if cache_xmp_walk {
        Some((&walked_xmp_mtimes, &walked_xmp_dirs, full_scan))
    } else {
        None
    };

    let map_update = |(old, de, was_missing): (AssetRow, DiskEntry, bool)| {
        let content_changed = if is_net {
            !de.is_cloud_evicted
                && (old.size_bytes != de.size_bytes
                    || old.file_mtime_ns.abs_diff(de.file_mtime_ns) > NET_MTIME_TOLERANCE_NS)
        } else {
            !de.is_cloud_evicted
                && (old.fs_ino != de.fs_ino
                    || old.size_bytes != de.size_bytes
                    || old.file_mtime_ns != de.file_mtime_ns)
        };
        let pref = if content_changed && !de.is_package {
            prefix_hash_reads.fetch_add(1, Ordering::Relaxed);
            prefix_sha1_8kb(&de.abs_path).ok().map(|b| b.to_vec())
        } else {
            old.content_prefix_sha1.clone()
        };
        let pr = if content_changed {
            probed_files.fetch_add(1, Ordering::Relaxed);
            Some(probe(&de.abs_path, &de.ext, de.is_package))
        } else {
            None
        };
        let xmp = if read_xmp {
            read_sidecar_with_walk_cache(
                &root_abs,
                &de.rel_path,
                &de.abs_path,
                None,
                xmp_walk_cache,
                &xmp_stat_calls,
            )
        } else {
            None
        };
        (old, de, was_missing, pref, pr, xmp)
    };
    let probed_updates = if to_update_same_path.len() >= 4 {
        if let Some(pool) = ensure_net_pool() {
            pool.install(|| to_update_same_path.into_par_iter().map(&map_update).collect())
        } else {
            to_update_same_path.into_par_iter().map(&map_update).collect()
        }
    } else {
        to_update_same_path.into_iter().map(&map_update).collect()
    };

    let map_move = |m: MoveMatch| {
        let should_probe = m.needs_reprobe && !m.disk.is_cloud_evicted;
        let pref = if should_probe && !m.disk.is_package {
            prefix_hash_reads.fetch_add(1, Ordering::Relaxed);
            prefix_sha1_8kb(&m.disk.abs_path).ok().map(|b| b.to_vec())
        } else {
            m.prefix_sha1
                .clone()
                .or_else(|| m.old_row.content_prefix_sha1.clone())
        };
        let pr = if should_probe {
            probed_files.fetch_add(1, Ordering::Relaxed);
            Some(probe(&m.disk.abs_path, &m.disk.ext, m.disk.is_package))
        } else {
            None
        };
        let xmp = if read_xmp {
            read_sidecar_with_walk_cache(
                &root_abs,
                &m.disk.rel_path,
                &m.disk.abs_path,
                None,
                xmp_walk_cache,
                &xmp_stat_calls,
            )
        } else {
            None
        };
        (m, pref, pr, xmp)
    };
    let probed_moves = if moves.iter().filter(|m| m.needs_reprobe).count() >= 4 {
        if let Some(pool) = ensure_net_pool() {
            pool.install(|| moves.into_par_iter().map(&map_move).collect())
        } else {
            moves.into_par_iter().map(&map_move).collect()
        }
    } else {
        moves.into_iter().map(&map_move).collect()
    };

    let map_new = |(de, pref): (DiskEntry, Option<Vec<u8>>)| {
        let pr = if de.is_cloud_evicted {
            InPlaceFileProbe {
                mime: guess_mime_from_ext(&de.ext),
                ..Default::default()
            }
        } else {
            probed_files.fetch_add(1, Ordering::Relaxed);
            probe(&de.abs_path, &de.ext, de.is_package)
        };
        let xmp = if read_xmp {
            read_sidecar_with_walk_cache(
                &root_abs,
                &de.rel_path,
                &de.abs_path,
                None,
                xmp_walk_cache,
                &xmp_stat_calls,
            )
        } else {
            None
        };
        (de, pref, pr, xmp)
    };
    let probed_new = if truly_new.len() >= 4 {
        if let Some(pool) = ensure_net_pool() {
            pool.install(|| truly_new.into_par_iter().map(&map_new).collect())
        } else {
            truly_new.into_par_iter().map(&map_new).collect()
        }
    } else {
        truly_new.into_iter().map(&map_new).collect()
    };

    // Incremental `xmp_mtime_ns` skip: only parse sidecar XML when sidecar mtime changed,
    // bypassing the skip for explicitly reported `.xmp` paths and within the racy-mtime window.
    let map_unchanged_xmp = |(old, abs): (AssetRow, PathBuf)| {
        let prev_mt = if explicit_xmp_rels.contains(&old.rel_path) {
            None
        } else {
            xmp_mtimes.get(&old.id).copied()
        };
        read_sidecar_with_walk_cache(
            &root_abs,
            &old.rel_path,
            &abs,
            prev_mt,
            xmp_walk_cache,
            &xmp_stat_calls,
        )
        .map(|(d, mt)| (old, d, mt))
    };
    let unchanged_xmp_hits: Vec<(AssetRow, XmpSidecarData, i64)> =
        if !read_xmp || unchanged_for_xmp.is_empty() {
            Vec::new()
        } else if unchanged_for_xmp.len() >= 16 {
            if let Some(pool) = ensure_net_pool() {
                pool.install(|| {
                    unchanged_for_xmp
                        .into_par_iter()
                        .filter_map(&map_unchanged_xmp)
                        .collect()
                })
            } else {
                unchanged_for_xmp
                    .into_par_iter()
                    .filter_map(&map_unchanged_xmp)
                    .collect()
            }
        } else {
            unchanged_for_xmp
                .into_iter()
                .filter_map(&map_unchanged_xmp)
                .collect()
        };

    Ok(ReconcileRootPlan {
        root_id,
        root_abs,
        xmp_mode,
        offline: false,
        empty_noop: false,
        scanned,
        unchanged,
        skipped_ignored,
        skipped_cloud_evicted,
        prefix_hash_reads: prefix_hash_reads.into_inner(),
        probed_files: probed_files.into_inner(),
        xmp_stat_calls: xmp_stat_calls.into_inner(),
        fs_dirs,
        removed_dir_hints,
        probed_moves,
        probed_updates,
        probed_new,
        unchanged_xmp_hits,
        missing_candidates,
        missing_member_rels,
    })
}

pub(super) fn load_roots_from_conn(
    conn: &Connection,
    fallback_root_dir: &Path,
    fallback_name: &str,
) -> StoreResult<Vec<InPlaceRootRow>> {
    let mut stmt = conn.prepare(
        "SELECT root_id, label, abs_path, volume_uuid, root_dev, root_ino, ignore_globs_json, xmp_mode \
         FROM in_place_roots ORDER BY root_id",
    )?;
    let mut roots: Vec<InPlaceRootRow> = stmt
        .query_map([], |r| {
            Ok(InPlaceRootRow {
                root_id: r.get(0)?,
                label: r.get(1)?,
                abs_path: r.get(2)?,
                volume_uuid: r.get(3)?,
                root_dev: r.get(4)?,
                root_ino: r.get(5)?,
                ignore_globs_json: r.get(6)?,
                xmp_mode: r.get(7)?,
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    if roots.is_empty() {
        roots.push(InPlaceRootRow {
            root_id: "rt_primary".to_string(),
            label: fallback_name.to_string(),
            abs_path: fallback_root_dir.to_string_lossy().into_owned(),
            volume_uuid: None,
            root_dev: None,
            root_ino: None,
            ignore_globs_json: "[]".to_string(),
            xmp_mode: "off".to_string(),
        });
    }
    Ok(roots)
}

/// Phase 1 (100% lock-free wrt `Library` RwLock & `Store` mutex): opens a short-lived read-only
/// SQLite snapshot on `db_path`, walks ALL mounted `in_place_roots`, computes 8KB prefix SHA-1,
/// and runs parallel `probe()` & incremental XMP parsing before returning a `ReconcileBatchPlan`
/// for Phase 2 brief write-lock commit.
pub fn reconcile_prepare_lockfree<F>(
    db_path: &Path,
    fallback_root_dir: &Path,
    fallback_name: &str,
    changed_paths: &[String],
    full_scan: bool,
    probe: F,
) -> StoreResult<ReconcileBatchPlan>
where
    F: Fn(&Path, &str, bool) -> InPlaceFileProbe + Send + Sync,
{
    let started = Instant::now();
    let ro_conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let _ = ro_conn.execute_batch("PRAGMA busy_timeout = 5000; PRAGMA query_only = ON;");
    if crate::apple_photos::is_apple_photos_conn(&ro_conn) {
        return Ok(ReconcileBatchPlan {
            full_scan,
            started,
            roots: Vec::new(),
        });
    }
    let roots = load_roots_from_conn(&ro_conn, fallback_root_dir, fallback_name)?;
    let mut plans = Vec::with_capacity(roots.len());
    for root in &roots {
        plans.push(prepare_single_root_plan(
            &ro_conn,
            root,
            fallback_root_dir,
            changed_paths,
            full_scan,
            &probe,
        )?);
    }
    drop(ro_conn);
    Ok(ReconcileBatchPlan {
        full_scan,
        started,
        roots: plans,
    })
}

impl Store {
    /// Deterministic synchronous reconcile primitive for In-Place libraries with a caller-supplied
    /// parallel metadata probe across ALL mounted `in_place_roots`.
    pub fn reconcile_paths_with_probe<F>(
        &mut self,
        changed_paths: &[String],
        full_scan: bool,
        probe: F,
    ) -> StoreResult<ReconcileReport>
    where
        F: Fn(&Path, &str, bool) -> InPlaceFileProbe + Send + Sync,
    {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "reconcile_paths is only valid for In-Place libraries".into(),
            ));
        }
        if self.offline {
            return Ok(ReconcileReport {
                offline: true,
                full_scan,
                ..Default::default()
            });
        }
        self.ensure_not_conflicted()?;
        let started = Instant::now();
        if crate::apple_photos::is_apple_photos_conn(&self.conn) {
            return Ok(ReconcileReport {
                full_scan,
                elapsed_ms: started.elapsed().as_millis() as u64,
                ..Default::default()
            });
        }
        let roots = load_roots_from_conn(&self.conn, &self.root_dir, &self.name)?;
        let mut plans = Vec::with_capacity(roots.len());
        for root in &roots {
            plans.push(prepare_single_root_plan(
                &self.conn,
                root,
                &self.root_dir,
                changed_paths,
                full_scan,
                &probe,
            )?);
        }
        self.reconcile_commit_plan(ReconcileBatchPlan {
            full_scan,
            started,
            roots: plans,
        })
    }
}
