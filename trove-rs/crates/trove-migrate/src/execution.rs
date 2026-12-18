use super::*;

// ============================================================================
// Core Migration Orchestrator
// ============================================================================

pub(super) fn run_migration(
    src_eagle_lib: &Path,
    dst_trovelib: &Path,
    state_dir: Option<&Path>,
    opts: MigrationOptions,
    progress: Option<&Arc<Mutex<MigrationProgress>>>,
    cancel_flag: Option<&Arc<AtomicBool>>,
    started: Instant,
) -> MigrateResult<MigrationReport> {
    check_cancel(cancel_flag)?;
    let now = now_ms();

    let effective_state_dir = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));

    // Phase 1: Scan Eagle root metadata & item directories
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::Scanning;
        g.message = "Scanning Eagle library metadata...".to_string();
    });

    let root_meta = load_eagle_root_meta(src_eagle_lib, now);
    let valid_folder_ids: HashSet<String> =
        root_meta.folders.iter().map(|f| f.id.clone()).collect();

    let images_dir = src_eagle_lib.join("images");
    let mut info_dirs: Vec<(String, PathBuf)> = if images_dir.is_dir() {
        fs::read_dir(&images_dir)?
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_str()?.to_string();
                if name.ends_with(".info") && e.file_type().is_ok_and(|t| t.is_dir()) {
                    Some((name, e.path()))
                } else {
                    None
                }
            })
            .collect()
    } else {
        Vec::new()
    };
    info_dirs.sort_by(|a, b| a.0.cmp(&b.0));

    let total_info_dirs = info_dirs.len();
    update_progress(progress, started, |g| {
        g.total_items = total_info_dirs;
        g.folder_count = root_meta.folders.len();
        g.smart_folder_count = root_meta.smart_folders.len();
    });
    check_cancel(cancel_flag)?;

    // Phase 2: Create or resume staging `<dst>.migrating/` and configure SQLite bulk PRAGMA
    let staging_dir = staging_path_for(dst_trovelib);
    let mut resumed_ids: HashSet<String> = HashSet::new();
    let mut staging_guard = if opts.dry_run {
        None
    } else {
        if opts.resume && staging_dir.is_dir() {
            if let Some(cp) = load_checkpoint(&staging_dir) {
                if !same_path(Path::new(&cp.src_path), src_eagle_lib) {
                    return Err(MigrationError::InvalidDestination(format!(
                        "existing migration checkpoint belongs to '{}' instead of '{}'",
                        cp.src_path,
                        src_eagle_lib.display()
                    )));
                }
                for cid in cp.completed_ids {
                    resumed_ids.insert(cid);
                }
            }
            // Rebuild fresh catalog.sqlite & manifest.json while keeping placed `media/` & `attachments/`.
            for fname in [
                "catalog.sqlite",
                "catalog.sqlite-wal",
                "catalog.sqlite-shm",
                "manifest.json",
                ".stignore",
            ] {
                let p = staging_dir.join(fname);
                if p.exists() {
                    let _ = fs::remove_file(&p);
                }
            }
        }
        Some(StagingGuard::new(staging_dir.clone()))
    };

    let mut store_opt: Option<Store> = if opts.dry_run {
        None
    } else {
        // Use WAL + wal_autocheckpoint(0) during bulk migration; enable Sync-Safe Mode cleanly at finalization.
        let store =
            Store::create_managed_with_options(&staging_dir, &root_meta.library_name, Some(false))?;
        // Bulk migration PRAGMA: disable per-1000-page WAL auto-checkpoint; checkpoint once at end.
        store.set_wal_autocheckpoint(0)?;
        clone_fs::precreate_media_shards(&staging_dir.join("media"))?;
        Some(store)
    };

    let library_id = store_opt
        .as_ref()
        .map(|s| s.library_id().to_string())
        .unwrap_or_else(|| "dry_run".to_string());

    let mut checkpoint_state = if !opts.dry_run {
        let cp = MigrationCheckpoint {
            version: 1,
            src_path: src_eagle_lib.to_string_lossy().into_owned(),
            dst_path: dst_trovelib.to_string_lossy().into_owned(),
            library_id: library_id.clone(),
            completed_ids: resumed_ids.iter().cloned().collect(),
            updated_at_ms: now_ms(),
        };
        let _ = save_checkpoint_atomic(&staging_dir, &cp);
        Some(cp)
    } else {
        None
    };

    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::CloningMedia;
        g.library_id = Some(library_id.clone());
        g.message = format!(
            "Migrating {total_info_dirs} items ({})...",
            opts.file_mode.as_str()
        );
    });

    // Phase 3: Parallel chunked media placement + single-pass header EXIF/AI probe
    let mut prepared_items: Vec<PreparedItem> = Vec::with_capacity(total_info_dirs);
    let mut seen_item_ids: HashSet<String> = HashSet::with_capacity(total_info_dirs);
    let mut corrupt_items: Vec<String> = Vec::new();
    let mut cloned_files = 0usize;
    let mut hardlinked_files = 0usize;
    let mut copied_files = 0usize;
    let mut resumed_items = 0usize;
    let mut thumb_files_migrated = 0usize;
    let mut missing_files = 0usize;
    let mut deleted_items = 0usize;
    let mut exif_probed = 0usize;
    let mut ai_meta_probed = 0usize;
    let mut sha256_verified = 0usize;
    let mut total_bytes = 0u64;

    let stage_ref = if opts.dry_run {
        None
    } else {
        Some(staging_dir.as_path())
    };

    for chunk in info_dirs.chunks(ITEM_CHUNK_SIZE) {
        if is_cancelled(cancel_flag) {
            if opts.keep_checkpoint_on_cancel {
                if let Some(ref mut g) = staging_guard {
                    g.disarm();
                }
            }
            return Err(MigrationError::Cancelled);
        }
        let chunk_results: Vec<ItemWorkResult> = chunk
            .par_iter()
            .map(|(dname, dpath)| {
                prepare_single_item(
                    dname,
                    dpath,
                    stage_ref,
                    &valid_folder_ids,
                    &resumed_ids,
                    &opts,
                    now,
                    cancel_flag,
                )
            })
            .collect();

        for res in chunk_results {
            match res {
                ItemWorkResult::Cancelled => {
                    if opts.keep_checkpoint_on_cancel {
                        if let Some(ref mut g) = staging_guard {
                            g.disarm();
                        }
                    }
                    return Err(MigrationError::Cancelled);
                }
                ItemWorkResult::Fatal(err) => return Err(err),
                ItemWorkResult::Corrupt(msg) => {
                    corrupt_items.push(msg);
                }
                ItemWorkResult::Ready(item) => {
                    if !seen_item_ids.insert(item.id.clone()) {
                        corrupt_items.push(format!("duplicate item id: {}", item.id));
                        continue;
                    }
                    if item.reused_from_checkpoint {
                        resumed_items += 1;
                    }
                    match item.copy_outcome {
                        Some(CopyOutcome::Cloned) => cloned_files += 1,
                        Some(CopyOutcome::HardLinked) => hardlinked_files += 1,
                        Some(CopyOutcome::Copied) => copied_files += 1,
                        None => {}
                    }
                    if item.thumb_migrated {
                        thumb_files_migrated += 1;
                    }
                    if item.is_missing {
                        missing_files += 1;
                    }
                    if item.is_deleted {
                        deleted_items += 1;
                    }
                    if item.exif.is_some() {
                        exif_probed += 1;
                    }
                    if item.ai_meta.is_some() {
                        ai_meta_probed += 1;
                    }
                    if item.sha256_verified {
                        sha256_verified += 1;
                    }
                    total_bytes = total_bytes.saturating_add(item.disk_bytes);
                    if let Some(ref mut cp) = checkpoint_state {
                        if !resumed_ids.contains(&item.id) {
                            cp.completed_ids.push(item.id.clone());
                        }
                    }
                    prepared_items.push(*item);
                }
            }
        }

        if let Some(ref mut cp) = checkpoint_state {
            cp.updated_at_ms = now_ms();
            let _ = save_checkpoint_atomic(&staging_dir, cp);
        }

        update_progress(progress, started, |g| {
            g.processed_items = prepared_items.len();
            g.cloned_files = cloned_files;
            g.copied_files = copied_files;
            g.hardlinked_files = hardlinked_files;
            g.skipped_files = corrupt_items.len();
            g.missing_files = missing_files;
            g.processed_bytes = total_bytes;
            g.total_bytes = total_bytes;
        });
    }

    check_cancel(cancel_flag)?;

    // Build unified Eagle tag catalog (`historyTags` ∪ `starredTags` ∪ item tags)
    struct TagCatalogEntry {
        name: String,
        is_starred: bool,
        in_history: bool,
    }
    let mut tag_catalog: HashMap<String, TagCatalogEntry> = HashMap::new();
    for ht in &root_meta.history_tags {
        let t = ht.trim();
        let low = t.to_lowercase();
        if low.is_empty() {
            continue;
        }
        let e = tag_catalog.entry(low).or_insert_with(|| TagCatalogEntry {
            name: t.to_string(),
            is_starred: false,
            in_history: true,
        });
        e.in_history = true;
    }
    for st in &root_meta.starred_tags {
        let t = st.trim();
        let low = t.to_lowercase();
        if low.is_empty() {
            continue;
        }
        let e = tag_catalog.entry(low).or_insert_with(|| TagCatalogEntry {
            name: t.to_string(),
            is_starred: true,
            in_history: false,
        });
        e.is_starred = true;
    }
    for item in &prepared_items {
        for raw_t in &item.tags {
            let t = raw_t.trim();
            let low = t.to_lowercase();
            if low.is_empty() {
                continue;
            }
            let e = tag_catalog.entry(low).or_insert_with(|| TagCatalogEntry {
                name: t.to_string(),
                is_starred: false,
                in_history: true,
            });
            e.in_history = true;
        }
    }

    let source_items_count = prepared_items.len();
    let source_folders_count = root_meta.folders.len();
    let source_tags_count = tag_catalog.len();
    let source_smart_folders_count = root_meta.smart_folders.len();
    let source_tag_groups_count = root_meta.tag_groups.len();
    let source_saved_filters_count = root_meta.saved_filters.len();

    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::WritingCatalog;
        g.tag_count = source_tags_count;
        g.message = format!("Writing SQLite catalog ({source_items_count} assets)...");
    });

    // Phase 4: Bulk ACID SQLite write transaction
    if let Some(ref mut store) = store_opt {
        let tx = store
            .conn_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        // Provenance metadata in `library_meta`
        {
            let mut stmt = tx.prepare(
                "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            )?;
            stmt.execute(params!["migrated_from_eagle", "1"])?;
            stmt.execute(params!["migrated_at_ms", now.to_string()])?;
            if let Some(ref ver) = root_meta.app_version {
                stmt.execute(params!["eagle_application_version", ver])?;
            }
            if let Some(mt) = root_meta.modification_time {
                stmt.execute(params!["eagle_modification_time", mt.to_string()])?;
            }
        }

        // Folders (pre-order guarantees parent exists before children)
        {
            let mut stmt = tx.prepare(
                "INSERT INTO folders (
                    id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
                    sort_order, order_by, sort_increase, password_hash, password_tips,
                    ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                    created_at_ms, updated_at_ms, extra_json
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'virtual', NULL, ?7, ?8, ?9, ?10, ?11, 1, 1, 0, NULL, ?12, ?13, ?14)",
            )?;
            for f in &root_meta.folders {
                stmt.execute(params![
                    f.id,
                    f.parent_id,
                    f.name,
                    f.description,
                    f.icon,
                    f.icon_color,
                    f.sort_order,
                    f.order_by,
                    i64::from(f.sort_increase),
                    f.password_hash,
                    f.password_tips,
                    f.created_at_ms,
                    f.updated_at_ms,
                    f.extra_json,
                ])?;
            }
        }

        // Smart folders
        {
            let mut stmt = tx.prepare(
                "INSERT INTO smart_folders (
                    id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )?;
            for sf in &root_meta.smart_folders {
                stmt.execute(params![
                    sf.id,
                    sf.parent_id,
                    sf.name,
                    sf.icon,
                    sf.icon_color,
                    sf.description,
                    sf.conditions_json,
                    sf.sort_order,
                    sf.updated_at_ms,
                ])?;
            }
        }

        // Saved filters
        {
            let mut stmt = tx.prepare(
                "INSERT INTO saved_filters (id, name, rule_json, sort_order, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            for sf in &root_meta.saved_filters {
                stmt.execute(params![
                    sf.id,
                    sf.name,
                    sf.rule_json,
                    sf.sort_order,
                    sf.updated_at_ms,
                ])?;
            }
        }

        // Tag groups + members
        {
            let mut stmt_g = tx.prepare(
                "INSERT INTO tag_groups (id, name, color, description, sort_order)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            let mut stmt_m = tx.prepare(
                "INSERT OR IGNORE INTO tag_group_members (group_id, tag_name_lower, sort_order)
                 VALUES (?1, ?2, ?3)",
            )?;
            for tg in &root_meta.tag_groups {
                stmt_g.execute(params![tg.id, tg.name, tg.color, tg.description, tg.sort_order])?;
                for (midx, low) in tg.members_lower.iter().enumerate() {
                    stmt_m.execute(params![tg.id, low, midx as i64])?;
                }
            }
        }

        // Tags (pre-insert entire catalog and map `name_lower -> tag_id` in RAM)
        let mut tag_id_by_lower: HashMap<String, i64> = HashMap::with_capacity(tag_catalog.len());
        {
            let mut stmt = tx.prepare(
                "INSERT INTO tags (name, name_lower, is_starred, in_history, color, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, NULL, ?5)",
            )?;
            let mut sorted_keys: Vec<&String> = tag_catalog.keys().collect();
            sorted_keys.sort();
            for low in sorted_keys {
                let entry = &tag_catalog[low];
                stmt.execute(params![
                    entry.name,
                    low,
                    i64::from(entry.is_starred),
                    i64::from(entry.in_history),
                    now,
                ])?;
                let tid = tx.last_insert_rowid();
                tag_id_by_lower.insert(low.clone(), tid);
            }
        }

        // Assets + asset_folders + asset_tags + asset_exif + asset_ai_meta
        {
            let mut stmt_asset = tx.prepare(
                "INSERT INTO assets (
                    id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256,
                    name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms,
                    file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url,
                    annotation, dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim,
                    ai_privacy, extra_json
                 ) VALUES (
                    ?1, 'managed', ?2, ?3, ?4, ?5, ?6,
                    ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15,
                    ?16, ?17, 0, ?18, ?19, ?20, ?21,
                    ?22, ?23, ?24, ?25, ?26,
                    0, ?27
                 )",
            )?;
            let mut stmt_af = tx.prepare(
                "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms)
                 VALUES (?1, ?2, ?3)",
            )?;
            let mut stmt_at = tx.prepare(
                "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow)
                 VALUES (?1, ?2, 0)",
            )?;
            let mut stmt_exif = tx.prepare(
                "INSERT INTO asset_exif (
                    asset_id, camera, lens, iso, aperture, focal_length, shutter_sec,
                    taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, NULL)",
            )?;
            let mut stmt_ai = tx.prepare(
                "INSERT INTO asset_ai_meta (
                    asset_id, generator, prompt, negative_prompt, model_name, model_hash,
                    sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
            )?;

            for item in &prepared_items {
                stmt_asset.execute(params![
                    item.id,
                    item.rel_path,
                    item.fs_dev,
                    item.fs_ino,
                    item.content_prefix_sha1,
                    item.content_sha256,
                    item.name,
                    item.ext,
                    item.mime,
                    item.width,
                    item.height,
                    item.size_bytes,
                    item.duration_sec,
                    item.btime_ms,
                    item.mtime_ms,
                    item.file_mtime_ns,
                    item.star,
                    i64::from(item.is_deleted),
                    item.deleted_at_ms,
                    i64::from(item.is_missing),
                    item.url,
                    item.annotation,
                    item.dominant_rgb,
                    item.palettes_json,
                    item.thumb_rel_path,
                    item.thumb_max_dim,
                    item.extra_json,
                ])?;

                for fid in &item.folders {
                    stmt_af.execute(params![item.id, fid, item.btime_ms])?;
                }

                for raw_t in &item.tags {
                    let low = raw_t.trim().to_lowercase();
                    if let Some(&tid) = tag_id_by_lower.get(&low) {
                        stmt_at.execute(params![item.id, tid])?;
                    }
                }

                if let Some(ref ex) = item.exif {
                    stmt_exif.execute(params![
                        item.id,
                        ex.camera,
                        ex.lens,
                        ex.iso,
                        ex.aperture,
                        ex.focal_length,
                        ex.shutter_sec,
                        ex.taken_at_ms,
                        ex.orientation.map(i64::from),
                        ex.color_space,
                        ex.gps_lat,
                        ex.gps_lon,
                    ])?;
                }

                if let Some(ref ai) = item.ai_meta {
                    let loras_json = if ai.loras.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&ai.loras).ok()
                    };
                    stmt_ai.execute(params![
                        item.id,
                        ai.generator,
                        ai.prompt,
                        ai.negative_prompt,
                        ai.model_name,
                        ai.model_hash,
                        ai.sampler,
                        ai.scheduler,
                        ai.seed,
                        ai.steps,
                        ai.cfg_scale,
                        loras_json,
                        ai.workflow_json,
                        ai.raw_params_text,
                    ])?;
                }
                if let Some(ref dm) = item.domain_meta {
                    let _ = trove_store::compound_reconcile::upsert_domain_meta_in_tx(
                        &tx,
                        &item.id,
                        dm,
                        now_ms(),
                    );
                }
            }
        }

        tx.commit()?;
    }

    check_cancel(cancel_flag)?;

    // Capture Eagle-origin tag count in DB before shadow-only tags are added by `state_migrate`.
    let db_eagle_tags_before_state: usize = if let Some(ref store) = store_opt {
        store
            .conn()
            .query_row("SELECT COUNT(*) FROM tags", [], |r| r.get::<_, i64>(0))? as usize
    } else {
        source_tags_count
    };

    // Phase 5: Inherit `STATE_DIR` metadata into SQLite (`v7_meta`, `ocr`, `people`/`asset_people`)
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::MigratingState;
        g.message = "Inheriting v7 workflow metadata, OCR, and AI caches...".to_string();
    });

    let (mut state_report, state_clone_plan) = state_migrate::migrate_state_into_sqlite(
        store_opt.as_mut(),
        src_eagle_lib,
        &effective_state_dir,
        &library_id,
        &seen_item_ids,
        &valid_folder_ids,
        opts.migrate_ai_cache,
    )?;

    check_cancel(cancel_flag)?;

    // Phase 6: Source vs Target parity verification + single `PRAGMA wal_checkpoint(TRUNCATE)`
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::Verifying;
        g.message = "Verifying catalog parity and checkpointing WAL...".to_string();
    });

    let verification = if let Some(ref mut store) = store_opt {
        let conn = store.conn();
        let target_items =
            conn.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get::<_, i64>(0))? as usize;
        let target_folders =
            conn.query_row("SELECT COUNT(*) FROM folders", [], |r| r.get::<_, i64>(0))? as usize;
        let target_tags =
            conn.query_row("SELECT COUNT(*) FROM tags", [], |r| r.get::<_, i64>(0))? as usize;
        let target_smart_folders = conn.query_row(
            "SELECT COUNT(*) FROM smart_folders",
            [],
            |r| r.get::<_, i64>(0),
        )? as usize;
        let target_tag_groups = conn.query_row(
            "SELECT COUNT(*) FROM tag_groups",
            [],
            |r| r.get::<_, i64>(0),
        )? as usize;
        let target_saved_filters = conn.query_row(
            "SELECT COUNT(*) FROM saved_filters",
            [],
            |r| r.get::<_, i64>(0),
        )? as usize;

        let ok = target_items == source_items_count
            && target_folders == source_folders_count
            && db_eagle_tags_before_state == source_tags_count
            && target_tags >= source_tags_count
            && target_smart_folders == source_smart_folders_count
            && target_tag_groups == source_tag_groups_count
            && target_saved_filters == source_saved_filters_count;

        let v = VerificationCounts {
            source_items: source_items_count,
            target_items,
            source_folders: source_folders_count,
            target_folders,
            source_tags: source_tags_count,
            target_tags,
            source_smart_folders: source_smart_folders_count,
            target_smart_folders,
            source_tag_groups: source_tag_groups_count,
            target_tag_groups,
            source_saved_filters: source_saved_filters_count,
            target_saved_filters,
            verified_ok: ok,
        };

        if !ok {
            return Err(MigrationError::VerificationFailed(format!(
                "count mismatch: items {target_items}/{source_items_count}, folders {target_folders}/{source_folders_count}, tags {db_eagle_tags_before_state}/{source_tags_count} (total {target_tags}), smart_folders {target_smart_folders}/{source_smart_folders_count}, tag_groups {target_tag_groups}/{source_tag_groups_count}, saved_filters {target_saved_filters}/{source_saved_filters_count}"
            )));
        }

        // Single final WAL truncate checkpoint before atomic rename.
        store.checkpoint(true)?;
        let effective_sync_safe = opts
            .sync_safe_mode
            .unwrap_or_else(|| trove_store::is_cloud_synced_path(dst_trovelib));
        if effective_sync_safe {
            store.set_sync_safe_mode(true)?;
        } else if opts.sync_safe_mode == Some(false) {
            store.set_sync_safe_mode(false)?;
        }
        v
    } else {
        VerificationCounts {
            source_items: source_items_count,
            target_items: source_items_count,
            source_folders: source_folders_count,
            target_folders: source_folders_count,
            source_tags: source_tags_count,
            target_tags: source_tags_count,
            source_smart_folders: source_smart_folders_count,
            target_smart_folders: source_smart_folders_count,
            source_tag_groups: source_tag_groups_count,
            target_tag_groups: source_tag_groups_count,
            source_saved_filters: source_saved_filters_count,
            target_saved_filters: source_saved_filters_count,
            verified_ok: true,
        }
    };

    // Close SQLite connection cleanly before atomic rename.
    drop(store_opt);
    check_cancel(cancel_flag)?;

    // Phase 7: Clone out-of-library STATE_DIR derived caches + atomic rename to `<dst>.trovelib`
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::Committing;
        g.message = "Committing native .trovelib package...".to_string();
    });

    if !opts.dry_run {
        remove_checkpoint_files(&staging_dir);
        let created_state_paths = state_migrate::execute_state_clone_plan(
            &state_clone_plan,
            &effective_state_dir,
            &library_id,
            opts.file_mode,
            &mut state_report,
        );

        if let Err(e) = fs::rename(&staging_dir, dst_trovelib) {
            state_migrate::rollback_created_state_paths(&created_state_paths);
            return Err(MigrationError::Io(e));
        }

        if let Some(ref mut guard) = staging_guard {
            guard.disarm();
        }
    }

    let mut warnings = root_meta.warnings;
    warnings.extend(state_report.warnings.clone());

    let report = MigrationReport {
        ok: true,
        dry_run: opts.dry_run,
        src_path: src_eagle_lib.to_string_lossy().into_owned(),
        dst_path: dst_trovelib.to_string_lossy().into_owned(),
        library_id,
        library_name: root_meta.library_name,
        file_mode: opts.file_mode,
        total_items: total_info_dirs,
        migrated_items: source_items_count,
        deleted_items,
        skipped_items: corrupt_items.len(),
        corrupt_items,
        cloned_files,
        hardlinked_files,
        copied_files,
        resumed_items,
        thumb_files_migrated,
        missing_files,
        exif_probed,
        ai_meta_probed,
        sha256_verified,
        total_bytes,
        folders_migrated: source_folders_count,
        tags_migrated: verification.target_tags,
        tag_groups_migrated: source_tag_groups_count,
        smart_folders_migrated: source_smart_folders_count,
        saved_filters_migrated: source_saved_filters_count,
        state_migration: state_report,
        verification,
        elapsed_ms: started.elapsed().as_millis() as u64,
        warnings,
    };

    Ok(report)
}
