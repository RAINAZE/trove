//! Phase two: persist a prepared reconciliation plan in one short write transaction.

use super::scan::{rel_file_stem_and_ext, rel_parent_dir};
use super::*;

/// Generate a collision-free 13-char asset ID using O(1) indexed PRIMARY KEY check
/// (eliminates loading all 500k asset IDs into memory on incremental adds!).
fn gen_unique_asset_id_in_tx(
    tx: &Transaction<'_>,
    batch_used: &mut HashSet<String>,
) -> StoreResult<String> {
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let mut rng = rand::thread_rng();
    let mut stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
    loop {
        let mut s = String::with_capacity(13);
        for _ in 0..13 {
            s.push(ALPHABET[rng.gen_range(0..ALPHABET.len())] as char);
        }
        if batch_used.contains(&s) {
            continue;
        }
        let exists: bool = stmt.query_row(params![s], |_| Ok(true)).optional()?.unwrap_or(false);
        if !exists {
            batch_used.insert(s.clone());
            return Ok(s);
        }
    }
}

fn deterministic_fs_folder_id(fs_rel_dir: &str, used: &mut HashSet<String>) -> String {
    let mut salt = 0u32;
    loop {
        let mut h = Sha1::new();
        h.update(b"fs:");
        h.update(fs_rel_dir.as_bytes());
        if salt > 0 {
            h.update(format!("#{salt}").as_bytes());
        }
        let d = h.finalize();
        let mut id = String::with_capacity(19);
        id.push_str("fs_");
        for b in &d[..8] {
            use std::fmt::Write as _;
            let _ = write!(&mut id, "{b:02x}");
        }
        if used.insert(id.clone()) {
            return id;
        }
        salt += 1;
    }
}

/// Ensure a physical directory chain (`"a"`, `"a/b"`, ...) exists in `folders(source='fs')`,
/// returning the leaf folder ID while leaving existing privacy/blueprint/icon attributes intact.
fn ensure_fs_folder_chain(
    tx: &Transaction<'_>,
    fs_rel_dir: &str,
    fs_map: &mut HashMap<String, String>,
    used_ids: &mut HashSet<String>,
    now: i64,
    touched_folder_ids: &mut Vec<String>,
    folders_added: &mut usize,
) -> StoreResult<Option<String>> {
    let clean = fs_rel_dir.trim().trim_matches('/');
    if clean.is_empty() {
        return Ok(None);
    }
    if let Some(existing) = fs_map.get(clean) {
        return Ok(Some(existing.clone()));
    }

    let mut parent_id: Option<String> = None;
    let mut prefix = String::new();
    for seg in clean.split('/') {
        if seg.is_empty() {
            continue;
        }
        if !prefix.is_empty() {
            prefix.push('/');
        }
        prefix.push_str(seg);

        if let Some(eid) = fs_map.get(&prefix) {
            parent_id = Some(eid.clone());
            continue;
        }

        let fid = deterministic_fs_folder_id(&prefix, used_ids);
        let row = FolderRow {
            id: fid.clone(),
            parent_id: parent_id.clone(),
            name: seg.to_string(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "fs".to_string(),
            fs_rel_dir: Some(prefix.clone()),
            sort_order: 0,
            order_by: "GLOBAL".to_string(),
            sort_increase: true,
            password_hash: String::new(),
            password_tips: String::new(),
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            created_at_ms: now,
            updated_at_ms: now,
            extra_json: None,
        };
        write_folder_row(tx, &row)?;
        fs_map.insert(prefix.clone(), fid.clone());
        touched_folder_ids.push(fid.clone());
        *folders_added += 1;
        parent_id = Some(fid);
    }
    Ok(parent_id)
}

/// Synchronize an In-Place asset's physical `source = 'fs'` folder membership from its `rel_path`
/// WITHOUT touching any `source = 'virtual'` folder memberships.
fn sync_asset_fs_folder_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    rel_path: &str,
    fs_map: &mut HashMap<String, String>,
    used_folder_ids: &mut HashSet<String>,
    now: i64,
    touched_folder_ids: &mut Vec<String>,
    folders_added: &mut usize,
) -> StoreResult<()> {
    {
        let mut del = tx.prepare_cached(
            "DELETE FROM asset_folders
             WHERE asset_id = ?1
               AND folder_id IN (SELECT id FROM folders WHERE source = 'fs')",
        )?;
        del.execute(params![asset_id])?;
    }
    if let Some(pdir) = rel_parent_dir(rel_path) {
        if let Some(fid) = ensure_fs_folder_chain(
            tx,
            pdir,
            fs_map,
            used_folder_ids,
            now,
            touched_folder_ids,
            folders_added,
        )? {
            let mut ins = tx.prepare_cached(
                "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms)
                 VALUES (?1, ?2, ?3)",
            )?;
            ins.execute(params![asset_id, fid, now])?;
        }
    }
    Ok(())
}

/// Convenience helper for `tx.rs` operations (`relink_missing_asset`, `move_asset_file`) to update
/// an In-Place asset's `source='fs'` folder link while preserving `source='virtual'` links.
pub(crate) fn sync_single_asset_fs_folder(
    tx: &Transaction<'_>,
    asset_id: &str,
    rel_path: &str,
    now: i64,
) -> StoreResult<Vec<String>> {
    let mut fs_map = HashMap::new();
    let mut used_ids = HashSet::new();
    {
        let mut stmt = tx.prepare_cached("SELECT id, source, fs_rel_dir FROM folders")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let src: String = r.get(1)?;
            let rel: Option<String> = r.get(2)?;
            used_ids.insert(id.clone());
            if src == "fs" {
                if let Some(rd) = rel {
                    fs_map.insert(rd, id);
                }
            }
        }
    }
    let mut touched = Vec::new();
    let mut added = 0usize;
    sync_asset_fs_folder_in_tx(
        tx,
        asset_id,
        rel_path,
        &mut fs_map,
        &mut used_ids,
        now,
        &mut touched,
        &mut added,
    )?;
    Ok(touched)
}

/// Apply parsed XMP 2.0 sidecar metadata (`xmp:Rating`, `xmp:Label`, `xmpDM:good`/`triage`,
/// `dc:title`, `dc:description`, `dc:subject` with exact diff sync, `lr:hierarchicalSubject`
/// mapped to `tag_parents`, plus `xmp_mtime_ns`) into SQLite.
/// Returns `Ok(true)` if any asset field or tag membership actually changed.
pub(crate) fn apply_xmp_sidecar_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    xmp: &XmpSidecarData,
    xmp_mtime_ns: i64,
    now: i64,
    tag_cache: &mut HashMap<String, i64>,
) -> StoreResult<bool> {
    let cur: Option<(String, i64, i64, String, i64)> = tx
        .query_row(
            "SELECT name, star, triage, annotation, xmp_mtime_ns FROM assets WHERE id = ?1",
            params![asset_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()?;
    let Some((old_name, old_star, old_triage, old_annotation, old_xmp_mtime)) = cur else {
        return Ok(false);
    };

    let mut changed = false;
    let final_star = xmp
        .rating
        .map(|r| r.min(5) as i64)
        .unwrap_or(old_star);
    let final_triage = xmp
        .triage
        .map(|t| t.min(2) as i64)
        .unwrap_or(old_triage);
    let final_ann = xmp
        .description
        .as_deref()
        .unwrap_or(&old_annotation);
    let final_name = xmp
        .title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&old_name);

    if final_star != old_star
        || final_triage != old_triage
        || final_ann != old_annotation
        || final_name != old_name
        || (xmp_mtime_ns > 0 && xmp_mtime_ns != old_xmp_mtime)
    {
        let fields_changed = final_star != old_star
            || final_triage != old_triage
            || final_ann != old_annotation
            || final_name != old_name;
        let mut upd = tx.prepare_cached(
            "UPDATE assets SET name = ?1, star = ?2, triage = ?3, annotation = ?4, xmp_mtime_ns = ?5, mtime_ms = CASE WHEN ?6 THEN ?7 ELSE mtime_ms END WHERE id = ?8",
        )?;
        upd.execute(params![
            final_name,
            final_star,
            final_triage,
            final_ann,
            if xmp_mtime_ns > 0 { xmp_mtime_ns } else { old_xmp_mtime },
            fields_changed,
            now,
            asset_id
        ])?;
        if fields_changed {
            changed = true;
        }
    }

    // Collect combined target tags from `dc:subject` and leaf segments of `lr:hierarchicalSubject`
    let mut target_tags: Vec<String> = Vec::new();
    let mut target_lower: HashSet<String> = HashSet::new();
    for raw_tag in &xmp.subjects {
        let trimmed = raw_tag.trim();
        if !trimmed.is_empty() && target_lower.insert(trimmed.to_lowercase()) {
            target_tags.push(trimmed.to_string());
        }
    }
    if let Some(ref lbl) = xmp.label {
        let trimmed = lbl.trim();
        if !trimmed.is_empty() {
            // Preserve xmp:Label in extra_json without overwriting unrelated keys
            let cur_extra: Option<String> = tx
                .query_row(
                    "SELECT extra_json FROM assets WHERE id = ?1",
                    params![asset_id],
                    |r| r.get(0),
                )
                .optional()?
                .flatten();
            let mut obj = cur_extra
                .as_deref()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
                .and_then(|v| v.as_object().cloned())
                .unwrap_or_default();
            if obj.get("xmpLabel").and_then(|v| v.as_str()) != Some(trimmed) {
                obj.insert("xmpLabel".into(), serde_json::Value::String(trimmed.to_string()));
                if let Ok(s) = serde_json::to_string(&serde_json::Value::Object(obj)) {
                    let _ = tx.execute(
                        "UPDATE assets SET extra_json = ?1 WHERE id = ?2",
                        params![s, asset_id],
                    );
                    changed = true;
                }
            }
        }
    }

    // Populate `tag_parents` ontology from `lr:hierarchicalSubject` (`Parent|Child|Leaf`)
    if !xmp.hierarchical_subjects.is_empty() {
        let mut ins_parent = tx.prepare_cached(
            "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
        )?;
        for path_str in &xmp.hierarchical_subjects {
            let segs: Vec<&str> = path_str
                .split('|')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .collect();
            for pair in segs.windows(2) {
                let parent = pair[0];
                let child = pair[1];
                let _ = ins_parent.execute(params![child.to_lowercase(), parent]);
            }
            if let Some(&leaf) = segs.last() {
                if target_lower.insert(leaf.to_lowercase()) {
                    target_tags.push(leaf.to_string());
                }
            }
        }
    }

    if xmp.has_subjects_block || !target_tags.is_empty() {
        let mut existing: HashMap<String, i64> = HashMap::new();
        {
            let mut stmt = tx.prepare_cached(
                "SELECT t.name_lower, t.id FROM asset_tags at JOIN tags t ON t.id = at.tag_id
                 WHERE at.asset_id = ?1 AND at.is_shadow = 0",
            )?;
            let mut rows = stmt.query(params![asset_id])?;
            while let Some(r) = rows.next()? {
                existing.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
            }
        }
        let mut ins_link = tx.prepare_cached(
            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, 0)",
        )?;
        for tag in &target_tags {
            let low = tag.to_lowercase();
            if !existing.contains_key(&low) {
                let tid = ensure_tag_id_cached(tx, tag, now, tag_cache)?;
                if ins_link.execute(params![asset_id, tid])? > 0 {
                    changed = true;
                }
            }
        }
        // Exact tag diff sync when XMP explicitly contains a `dc:subject` block
        if xmp.has_subjects_block {
            let mut del_link = tx.prepare_cached(
                "DELETE FROM asset_tags WHERE asset_id = ?1 AND tag_id = ?2 AND is_shadow = 0",
            )?;
            for (low, tid) in &existing {
                if !target_lower.contains(low) {
                    if del_link.execute(params![asset_id, tid])? > 0 {
                        changed = true;
                    }
                }
            }
        }
    }

    Ok(changed)
}

fn merge_probed_asset_fields(
    old: &AssetRow,
    pr_opt: Option<&InPlaceFileProbe>,
) -> (Option<f64>, Option<f64>, Option<f64>, Option<i64>, Option<String>, Option<String>) {
    if let Some(pr) = pr_opt {
        (
            pr.width.or(old.width),
            pr.height.or(old.height),
            pr.duration_sec.or(old.duration_sec),
            pr.dominant_rgb.or(old.dominant_rgb),
            pr.palettes_json.clone().or_else(|| old.palettes_json.clone()),
            pr.mime.clone().or_else(|| old.mime.clone()),
        )
    } else {
        (
            old.width,
            old.height,
            old.duration_sec,
            old.dominant_rgb,
            old.palettes_json.clone(),
            old.mime.clone(),
        )
    }
}

#[allow(clippy::too_many_arguments)]
fn apply_probed_enrichment_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    de: &DiskEntry,
    pr_opt: Option<InPlaceFileProbe>,
    xmp_opt: Option<&(XmpSidecarData, i64)>,
    now: i64,
    xmp_tag_cache: &mut HashMap<String, i64>,
    new_compound_hints: &mut HashMap<String, CompoundHint>,
    mut touched_parent_dirs: Option<&mut BTreeSet<String>>,
) -> StoreResult<()> {
    if let Some(pr) = pr_opt {
        write_probe_v2_ext_in_tx(tx, asset_id, &de.ext, &pr)?;
        if let Some(hint) = pr.compound_hint {
            if let Some(dirs) = touched_parent_dirs.as_mut() {
                let (dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                dirs.insert(dir_rel);
            }
            new_compound_hints.insert(asset_id.to_string(), hint);
        }
        if let Some(mut exif) = pr.exif {
            exif.asset_id = asset_id.to_string();
            write_asset_exif(tx, &exif)?;
        }
        if let Some(mut ai) = pr.ai_meta {
            ai.asset_id = asset_id.to_string();
            write_asset_ai_meta(tx, &ai)?;
        }
    }
    if let Some((xmp, xmt)) = xmp_opt {
        let _ = apply_xmp_sidecar_in_tx(tx, asset_id, xmp, *xmt, now, xmp_tag_cache)?;
    }
    Ok(())
}

fn write_probe_v2_ext_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    ext: &str,
    pr: &InPlaceFileProbe,
) -> StoreResult<()> {
    let ext_l = trove_types::norm_ext(ext);
    let cls = trove_types::classify_ext_v3(&ext_l);
    let has_v3_override = pr.v3_domain != 0;
    let domain = if has_v3_override {
        pr.v3_domain
    } else {
        cls.domain as u8
    };
    let subtype = if pr.v3_subtype != 0 {
        pr.v3_subtype
    } else {
        cls.subtype as u8
    };
    let card_grammar = if has_v3_override {
        pr.v3_card_grammar
    } else {
        cls.card_grammar as u8
    };
    let traits = if has_v3_override {
        pr.v3_traits | (pr.media_flags as u64)
    } else {
        cls.default_traits | pr.v3_traits | (pr.media_flags as u64)
    };
    let mflags = (traits & 0xFFFF_FFFF) as u32;
    let mut stmt = tx.prepare_cached(
        "UPDATE assets SET
            media_flags = CASE WHEN ?10 != 0 THEN (media_flags & 3221225472) | ?1 ELSE media_flags | ?1 END,
            frame_count = ?2,
            raw_preview_offset = ?3,
            raw_preview_len = ?4,
            color_profile = ?5,
            domain = CASE WHEN ?10 != 0 OR domain = 0 THEN ?6 ELSE domain END,
            subtype = CASE WHEN ?10 != 0 OR subtype = 0 THEN ?7 ELSE subtype END,
            card_grammar = CASE WHEN ?10 != 0 OR card_grammar = 0 THEN ?8 ELSE card_grammar END,
            traits = CASE WHEN ?10 != 0 THEN (traits & 4611686019501129728) | ?9 ELSE traits | ?9 END
         WHERE id = ?11",
    )?;
    stmt.execute(params![
        mflags as i64,
        pr.frame_count.max(1) as i64,
        pr.raw_preview_offset,
        pr.raw_preview_len,
        pr.color_profile,
        domain as i64,
        subtype as i64,
        card_grammar as i64,
        traits as i64,
        i64::from(has_v3_override),
        asset_id,
    ])?;
    let now = now_ms();
    if let Some(ref dm) = pr.domain_meta {
        upsert_domain_meta_in_tx(tx, asset_id, dm, now)?;
    }
    if let Some(ref wf) = pr.audio_waveform {
        upsert_audio_waveform_in_tx(tx, asset_id, wf, now)?;
    }
    if !pr.text_segments.is_empty() {
        crate::compound_reconcile::upsert_text_segments_in_tx(tx, asset_id, &pr.text_segments, now)?;
    } else if let Some(ref txt) = pr.extracted_text {
        let kind = pr.text_source_kind.as_deref().unwrap_or_else(|| {
            if domain == trove_types::AssetDomain::TextCode as u8 {
                "code"
            } else {
                "body"
            }
        });
        upsert_text_content_in_tx(tx, asset_id, kind, txt, now)?;
    }
    Ok(())
}

impl Store {
    /// Phase 2 (brief write lock): atomically commits a pre-probed `ReconcileBatchPlan` across all
    /// `in_place_roots` in a single SQLite `IMMEDIATE` transaction + activates FTS5 if threshold reached.
    pub fn reconcile_commit_plan(&mut self, plan: ReconcileBatchPlan) -> StoreResult<ReconcileReport> {
        if self.mode != StoreMode::InPlace {
            return Err(StoreError::InvalidArgument(
                "reconcile_commit_plan is only valid for In-Place libraries".into(),
            ));
        }
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let full_scan = plan.full_scan;
        let started = plan.started;

        if crate::apple_photos::is_apple_photos_conn(&self.conn) {
            self.offline = false;
            return Ok(ReconcileReport {
                offline: false,
                full_scan,
                elapsed_ms: started.elapsed().as_millis() as u64,
                ..Default::default()
            });
        }

        let any_online = plan.roots.iter().any(|r| !r.offline);
        if !any_online {
            self.offline = true;
            return Ok(ReconcileReport {
                offline: true,
                full_scan,
                elapsed_ms: started.elapsed().as_millis() as u64,
                ..Default::default()
            });
        }
        self.offline = false;
        if let Some(first) = plan.roots.first() {
            self.xmp_mode = first.xmp_mode;
        }

        let mut report = ReconcileReport {
            full_scan,
            offline: false,
            ..Default::default()
        };

        let has_work = plan.roots.iter().any(|r| !r.offline && !r.empty_noop);
        if !has_work {
            report.elapsed_ms = started.elapsed().as_millis() as u64;
            return Ok(report);
        }

        let multi_root = plan.roots.len() > 1;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let mut fs_folder_map: HashMap<String, String> = HashMap::new();
        let mut used_folder_ids: HashSet<String> = HashSet::new();
        {
            let mut stmt = tx.prepare_cached("SELECT id, source, fs_rel_dir FROM folders")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let src: String = r.get(1)?;
                let rel: Option<String> = r.get(2)?;
                used_folder_ids.insert(id.clone());
                if src == "fs" {
                    if let Some(rd) = rel {
                        fs_folder_map.insert(rd, id);
                    }
                }
            }
        }

        // O(1) indexed PK collision check replaces loading ALL 500k IDs!
        let mut batch_used_asset_ids: HashSet<String> = HashSet::new();
        let mut touched_ids_set: HashSet<String> = HashSet::new();
        let mut touched_folder_ids_vec: Vec<String> = Vec::new();
        let mut xmp_tag_cache: HashMap<String, i64> = HashMap::new();
        let mut all_online_fs_dirs: HashSet<String> = HashSet::new();

        for (root_idx, rp) in plan.roots.into_iter().enumerate() {
            if rp.offline || rp.empty_noop {
                continue;
            }
            let folder_prefix = if multi_root && root_idx > 0 {
                format!("{}::", rp.root_id)
            } else {
                String::new()
            };
            let qualify_dir = |d: &str| -> String {
                if folder_prefix.is_empty() {
                    d.to_string()
                } else {
                    format!("{folder_prefix}{d}")
                }
            };

            report.scanned += rp.scanned;
            report.unchanged += rp.unchanged;
            report.skipped_ignored += rp.skipped_ignored;
            report.skipped_cloud_evicted += rp.skipped_cloud_evicted;
            report.prefix_hash_reads += rp.prefix_hash_reads;
            report.probed_files += rp.probed_files;
            report.xmp_stat_calls += rp.xmp_stat_calls;

            // 9a. Ensure physical directories (`source = 'fs'`) exist in `folders`
            for drel in &rp.fs_dirs {
                let qdir = qualify_dir(drel);
                all_online_fs_dirs.insert(qdir.clone());
                let _ = ensure_fs_folder_chain(
                    &tx,
                    &qdir,
                    &mut fs_folder_map,
                    &mut used_folder_ids,
                    now,
                    &mut touched_folder_ids_vec,
                    &mut report.folders_added,
                )?;
            }

            // 9b. Apply L1/L2 moves safely
            let mut touched_parent_dirs: BTreeSet<String> = BTreeSet::new();
            let mut new_compound_hints: HashMap<String, CompoundHint> = HashMap::new();
            {
                let mut occupied_targets: HashSet<&str> = HashSet::new();
                for (m, _, _, _) in &rp.probed_moves {
                    occupied_targets.insert(m.disk.rel_path.as_str());
                }
                for (de, _, _, _) in &rp.probed_new {
                    occupied_targets.insert(de.rel_path.as_str());
                }
                let mut tomb_stmt = tx.prepare_cached(
                    "UPDATE assets SET rel_path = ?1, is_missing = 1, mtime_ms = ?2 WHERE id = ?3",
                )?;
                for (aid, mrow) in &rp.missing_candidates {
                    if occupied_targets.contains(mrow.rel_path.as_str()) {
                        let tomb_rel = format!("{}__missing_{}", mrow.rel_path, aid);
                        tomb_stmt.execute(params![tomb_rel, now, aid])?;
                        touched_ids_set.insert(aid.clone());
                    }
                }
            }
            if rp.probed_moves.len() >= 2 {
                let mut tmp_stmt =
                    tx.prepare_cached("UPDATE assets SET rel_path = ?1 WHERE id = ?2")?;
                for (m, _, _, _) in &rp.probed_moves {
                    let tmp_rel = format!("__trove_reconcile_tmp__/{}", m.old_row.id);
                    tmp_stmt.execute(params![tmp_rel, m.old_row.id])?;
                }
            }
            for (m, pref_opt, pr_opt, xmp_opt) in rp.probed_moves {
                let old = m.old_row;
                let de = m.disk;
                let (old_stem, _) = rel_file_stem_and_ext(&old.rel_path);
                let new_name = if old.name == old_stem {
                    de.stem.clone()
                } else {
                    old.name.clone()
                };
                let (width, height, duration_sec, dominant_rgb, palettes_json, mime) =
                    merge_probed_asset_fields(&old, pr_opt.as_ref());
                {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET
                            rel_path = ?1, fs_dev = ?2, fs_ino = ?3, content_prefix_sha1 = ?4,
                            name = ?5, ext = ?6, mime = ?7, width = ?8, height = ?9,
                            size_bytes = ?10, duration_sec = ?11, mtime_ms = ?12, file_mtime_ns = ?13,
                            is_missing = 0, dominant_rgb = ?14, palettes_json = ?15
                         WHERE id = ?16",
                    )?;
                    upd.execute(params![
                        de.rel_path,
                        de.fs_dev,
                        de.fs_ino,
                        pref_opt,
                        new_name,
                        de.ext,
                        mime,
                        width,
                        height,
                        de.size_bytes,
                        duration_sec,
                        de.mtime_ms,
                        de.file_mtime_ns,
                        dominant_rgb,
                        palettes_json,
                        old.id,
                    ])?;
                }
                // Keep primary member's rel_path synced if this asset is a compound primary
                let _ = tx
                    .prepare_cached(
                        "UPDATE asset_members SET rel_path = ?1, size_bytes = ?2, file_mtime_ns = ?3, fs_dev = ?4, fs_ino = ?5, is_missing = 0
                         WHERE parent_asset_id = ?6 AND is_primary = 1",
                    )?
                    .execute(params![&de.rel_path, de.size_bytes, de.file_mtime_ns, de.fs_dev, de.fs_ino, &old.id]);
                let (moved_dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                touched_parent_dirs.insert(moved_dir_rel);
                apply_probed_enrichment_in_tx(
                    &tx,
                    &old.id,
                    &de,
                    pr_opt,
                    xmp_opt.as_ref(),
                    now,
                    &mut xmp_tag_cache,
                    &mut new_compound_hints,
                    None,
                )?;
                let folder_rel = if folder_prefix.is_empty() {
                    de.rel_path.clone()
                } else {
                    format!("{folder_prefix}{}", de.rel_path)
                };
                sync_asset_fs_folder_in_tx(
                    &tx,
                    &old.id,
                    &folder_rel,
                    &mut fs_folder_map,
                    &mut used_folder_ids,
                    now,
                    &mut touched_folder_ids_vec,
                    &mut report.folders_added,
                )?;
                report.moved += 1;
                if m.is_l2_relink {
                    report.relinked += 1;
                }
                if m.was_missing {
                    report.restored += 1;
                }
                touched_ids_set.insert(old.id);
            }

            // 9c. Apply same-path modifications / atomic-save inode swaps / missing->present restores
            for (old, de, was_missing, pref_opt, pr_opt, xmp_opt) in rp.probed_updates {
                let (width, height, duration_sec, dominant_rgb, palettes_json, mime) =
                    merge_probed_asset_fields(&old, pr_opt.as_ref());
                {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET
                            fs_dev = ?1, fs_ino = ?2, content_prefix_sha1 = ?3,
                            ext = ?4, mime = ?5, width = ?6, height = ?7,
                            size_bytes = ?8, duration_sec = ?9, mtime_ms = ?10, file_mtime_ns = ?11,
                            is_missing = 0, dominant_rgb = ?12, palettes_json = ?13
                         WHERE id = ?14",
                    )?;
                    let (eff_dev, eff_ino, eff_size, eff_mtime_ms, eff_mtime_ns) =
                        if de.is_placeholder && old.size_bytes > 0 {
                            (
                                old.fs_dev,
                                old.fs_ino,
                                old.size_bytes,
                                old.mtime_ms,
                                old.file_mtime_ns,
                            )
                        } else {
                            (
                                de.fs_dev,
                                de.fs_ino,
                                de.size_bytes,
                                de.mtime_ms,
                                de.file_mtime_ns,
                            )
                        };
                    upd.execute(params![
                        eff_dev,
                        eff_ino,
                        pref_opt,
                        de.ext,
                        mime,
                        width,
                        height,
                        eff_size,
                        duration_sec,
                        eff_mtime_ms,
                        eff_mtime_ns,
                        dominant_rgb,
                        palettes_json,
                        old.id,
                    ])?;
                }
                // Keep primary member's stat synced if this asset is a compound primary
                let _ = tx
                    .prepare_cached(
                        "UPDATE asset_members SET size_bytes = ?1, file_mtime_ns = ?2, fs_dev = ?3, fs_ino = ?4, is_missing = 0
                         WHERE parent_asset_id = ?5 AND is_primary = 1",
                    )?
                    .execute(params![de.size_bytes, de.file_mtime_ns, de.fs_dev, de.fs_ino, &old.id]);
                if was_missing {
                    let (upd_dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                    touched_parent_dirs.insert(upd_dir_rel);
                }
                apply_probed_enrichment_in_tx(
                    &tx,
                    &old.id,
                    &de,
                    pr_opt,
                    xmp_opt.as_ref(),
                    now,
                    &mut xmp_tag_cache,
                    &mut new_compound_hints,
                    Some(&mut touched_parent_dirs),
                )?;
                if was_missing {
                    report.restored += 1;
                }
                report.updated += 1;
                touched_ids_set.insert(old.id);
            }

            // 9d. Insert newly discovered assets (O(1) PK check! Skip files already bound as secondary compound members.)
            for (de, pref_opt, pr, xmp_opt) in rp.probed_new {
                let existing_member_parent: Option<String> = tx
                    .prepare_cached(
                        "SELECT parent_asset_id FROM asset_members WHERE root_id = ?1 AND rel_path = ?2",
                    )?
                    .query_row(params![&rp.root_id, &de.rel_path], |r| r.get(0))
                    .optional()?;
                if let Some(parent_id) = existing_member_parent {
                    tx.prepare_cached(
                        "UPDATE asset_members SET size_bytes = ?1, file_mtime_ns = ?2, fs_dev = ?3, fs_ino = ?4, is_missing = 0
                         WHERE root_id = ?5 AND rel_path = ?6",
                    )?
                    .execute(params![de.size_bytes, de.file_mtime_ns, de.fs_dev, de.fs_ino, &rp.root_id, &de.rel_path])?;
                    touched_ids_set.insert(parent_id);
                    report.unchanged += 1;
                    continue;
                }
                let aid = gen_unique_asset_id_in_tx(&tx, &mut batch_used_asset_ids)?;
                let (dir_rel, _) = split_rel_dir_and_stem(&de.rel_path);
                let init_star = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.rating)
                    .map(|r| r.min(5) as i64)
                    .unwrap_or(0);
                let init_triage = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.triage)
                    .map(|t| t.min(2) as i64)
                    .unwrap_or(0);
                let init_annotation = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.description.clone())
                    .unwrap_or_default();
                let init_name = xmp_opt
                    .as_ref()
                    .and_then(|(x, _)| x.title.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or(de.stem);
                let ext_copy = de.ext.clone();
                let row = AssetRow {
                    id: aid.clone(),
                    root_id: rp.root_id.clone(),
                    rel_path: de.rel_path.clone(),
                    fs_dev: de.fs_dev,
                    fs_ino: de.fs_ino,
                    content_prefix_sha1: pref_opt,
                    content_sha256: None,
                    name: init_name,
                    ext: de.ext,
                    mime: pr.mime.clone(),
                    width: pr.width,
                    height: pr.height,
                    size_bytes: de.size_bytes,
                    duration_sec: pr.duration_sec,
                    btime_ms: de.btime_ms,
                    mtime_ms: de.mtime_ms,
                    file_mtime_ns: de.file_mtime_ns,
                    star: init_star,
                    triage: init_triage,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: String::new(),
                    annotation: init_annotation,
                    dominant_rgb: pr.dominant_rgb,
                    palettes_json: pr.palettes_json.clone(),
                    thumb_rel_path: None,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                };
                write_asset_row(&tx, &row)?;
                write_probe_v2_ext_in_tx(&tx, &aid, &ext_copy, &pr)?;
                let mut hint = pr.compound_hint.unwrap_or_default();
                if let Some(ref exif) = pr.exif {
                    if hint.taken_at_ms.is_none() {
                        hint.taken_at_ms = exif.taken_at_ms;
                    }
                    if exif.camera.as_deref().is_some_and(|c| !c.trim().is_empty()) {
                        hint.has_camera_make = true;
                    }
                }
                if hint.duration_sec.is_none() {
                    hint.duration_sec = pr.duration_sec;
                }
                new_compound_hints.insert(aid.clone(), hint);
                touched_parent_dirs.insert(dir_rel);
                if let Some(mut exif) = pr.exif {
                    exif.asset_id = aid.clone();
                    write_asset_exif(&tx, &exif)?;
                }
                if let Some(mut ai) = pr.ai_meta {
                    ai.asset_id = aid.clone();
                    write_asset_ai_meta(&tx, &ai)?;
                }
                if let Some((ref xmp, xmt)) = xmp_opt {
                    let _ = apply_xmp_sidecar_in_tx(&tx, &aid, xmp, xmt, now, &mut xmp_tag_cache)?;
                }
                let folder_rel = if folder_prefix.is_empty() {
                    de.rel_path.clone()
                } else {
                    format!("{folder_prefix}{}", de.rel_path)
                };
                sync_asset_fs_folder_in_tx(
                    &tx,
                    &aid,
                    &folder_rel,
                    &mut fs_folder_map,
                    &mut used_folder_ids,
                    now,
                    &mut touched_folder_ids_vec,
                    &mut report.folders_added,
                )?;
                report.added += 1;
                touched_ids_set.insert(aid);
            }
            if !touched_parent_dirs.is_empty() {
                if let Ok(crep) = reconcile_dirs_in_tx(
                    &tx,
                    &rp.root_id,
                    &touched_parent_dirs,
                    &new_compound_hints,
                ) {
                    for tid in crep.touched_asset_ids {
                        touched_ids_set.insert(tid);
                    }
                }
            }

            // 9d-bis. Merge external `.xmp` sidecar edits on stat-unchanged assets
            for (old, xmp, xmt) in rp.unchanged_xmp_hits {
                if apply_xmp_sidecar_in_tx(&tx, &old.id, &xmp, xmt, now, &mut xmp_tag_cache)? {
                    report.updated += 1;
                    report.unchanged = report.unchanged.saturating_sub(1);
                    touched_ids_set.insert(old.id);
                }
            }

            // 9e-1. Mark disappeared secondary compound members missing BEFORE primary promotion
            // so simultaneously deleted secondaries are never promoted.
            let mut parents_with_lost_secondary: BTreeSet<String> = BTreeSet::new();
            for mrel in rp.missing_member_rels {
                if let Some(parent_id) = mark_member_missing_in_tx(&tx, &rp.root_id, &mrel)? {
                    parents_with_lost_secondary.insert(parent_id);
                }
            }

            // 9e-2. L3 Missing marking + Compound Primary Auto-Promotion
            // (NEVER delete rows; preserve `is_deleted`, ID, tags, folders, stars & annotations!)
            for (aid, row) in rp.missing_candidates {
                let has_members: bool = tx
                    .query_row(
                        "SELECT EXISTS(SELECT 1 FROM asset_members WHERE parent_asset_id = ?1)",
                        params![&aid],
                        |r| r.get::<_, i64>(0),
                    )
                    .unwrap_or(0)
                    != 0;
                if has_members {
                    let _ = tx.execute(
                        "UPDATE asset_members SET is_missing = 1 WHERE parent_asset_id = ?1 AND rel_path = ?2",
                        params![&aid, &row.rel_path],
                    );
                    if promote_primary_if_needed_in_tx(&tx, &aid)? {
                        // A surviving companion was promoted to primary (retaining aid/tags/stars).
                        parents_with_lost_secondary.remove(&aid);
                        report.updated += 1;
                        touched_ids_set.insert(aid);
                        continue;
                    }
                }
                if !row.is_missing {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET is_missing = 1, mtime_ms = ?1 WHERE id = ?2",
                    )?;
                    upd.execute(params![now, aid])?;
                    report.missing += 1;
                    touched_ids_set.insert(aid);
                }
            }

            // 9e-3. Refresh compound_count (or demote to Atomic when <= 1 alive member remains)
            // for surviving bundles that lost a secondary member.
            for parent_id in parents_with_lost_secondary {
                if refresh_bundle_after_member_loss_in_tx(&tx, &parent_id)? {
                    report.updated += 1;
                    touched_ids_set.insert(parent_id);
                }
            }

            // 9f. Prune deleted physical `source = 'fs'` folders for this root
            if !full_scan && !rp.removed_dir_hints.is_empty() {
                let mut stale_fs: Vec<(String, String)> = fs_folder_map
                    .iter()
                    .filter(|(rel_d, _)| {
                        rp.removed_dir_hints.iter().any(|h| {
                            let qh = qualify_dir(h);
                            rel_d.as_str() == qh.as_str()
                                || rel_d.starts_with(&format!("{qh}/"))
                        }) && {
                            let raw_sub = rel_d.strip_prefix(&folder_prefix).unwrap_or(rel_d);
                            !rp.root_abs.join(raw_sub).is_dir()
                        }
                    })
                    .map(|(rel_d, fid)| (rel_d.clone(), fid.clone()))
                    .collect();
                stale_fs.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| a.0.cmp(&b.0)));
                let mut del_stmt =
                    tx.prepare_cached("DELETE FROM folders WHERE id = ?1 AND source = 'fs'")?;
                for (rel_d, fid) in stale_fs {
                    if del_stmt.execute(params![fid])? > 0 {
                        fs_folder_map.remove(&rel_d);
                        report.folders_removed += 1;
                        touched_folder_ids_vec.push(fid);
                    }
                }
            }
        }

        // Full-scan stale fs folder cleanup (only when ALL roots are online so offline roots' folders are preserved!)
        if full_scan {
            let mut stale_fs: Vec<(String, String)> = fs_folder_map
                .iter()
                .filter(|(rel_d, _)| !all_online_fs_dirs.contains(*rel_d))
                .map(|(rel_d, fid)| (rel_d.clone(), fid.clone()))
                .collect();
            if !stale_fs.is_empty() {
                stale_fs.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| a.0.cmp(&b.0)));
                let mut del_stmt =
                    tx.prepare_cached("DELETE FROM folders WHERE id = ?1 AND source = 'fs'")?;
                for (_, fid) in stale_fs {
                    if del_stmt.execute(params![fid])? > 0 {
                        report.folders_removed += 1;
                        touched_folder_ids_vec.push(fid);
                    }
                }
            }
        }

        if !touched_ids_set.is_empty() || !touched_folder_ids_vec.is_empty() {
            tx.execute(
                "INSERT INTO library_meta (key, value) VALUES ('updated_at_ms', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![now.to_string()],
            )?;
            Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            )?;
        }

        if self.fts_enabled && !touched_ids_set.is_empty() {
            let fts_ids: Vec<String> = touched_ids_set.iter().cloned().collect();
            Self::sync_fts_for_asset_ids_in_tx(&tx, true, &fts_ids)?;
        }

        tx.commit()?;
        self.note_local_write_committed(now);

        // Auto-activate FTS5 once asset count crosses FTS_AUTO_THRESHOLD (50,000)
        let _ = self.maybe_ensure_fts_index();

        let mut touched_ids: Vec<String> = touched_ids_set.into_iter().collect();
        touched_ids.sort();
        touched_folder_ids_vec.sort();
        touched_folder_ids_vec.dedup();
        report.folders_changed = report.folders_added > 0 || report.folders_removed > 0;
        report.touched_ids = touched_ids;
        report.touched_folder_ids = touched_folder_ids_vec;
        report.elapsed_ms = started.elapsed().as_millis() as u64;
        Ok(report)
    }
}
