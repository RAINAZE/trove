//! Bidirectional library converters & anti-lock-in exporters:
//! - `migrate_inplace_to_trovelib`: One-click archival upgrade from an In-Place folder into a
//!   self-contained `.trovelib` v2 package (zero modification to source folder; full SQLite
//!   metadata + workflow + `STATE_DIR` inheritance).
//! - `export_trovelib_to_directory`: Anti-lock-in export to a clean human-readable folder tree
//!   with optional standard Adobe `.xmp` sidecars.
//! - `export_trovelib_to_eagle`: Anti-lock-in export back to a valid Eagle `.library` directory.

use rusqlite::{params, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;
use trove_core::asset::clean_name;
use trove_core::platform::{path_is_inside, same_path, state_dir_default};
use trove_store::xmp::{write_sidecar_for_asset, XmpSidecarData};
use trove_store::{now_ms, sanitize_filename_segment, InPlaceOpenOptions, Store};

use crate::clone_fs::{
    managed_media_rel_path, place_entry, precreate_media_shards, sha256_file, CopyOutcome,
    FileCopyMode,
};
use crate::state_migrate::{
    build_state_clone_plan_for_key, execute_state_clone_plan, rollback_created_state_paths,
};
use crate::{
    staging_path_for, MigrateResult, MigrationError, MigrationOptions, MigrationReport,
    StagingGuard, VerificationCounts,
};

fn unique_dest_file(dir: &Path, stem: &str, ext: &str) -> PathBuf {
    let safe_stem = sanitize_filename_segment(stem, "asset", 0);
    let clean_ext = ext
        .trim()
        .trim_start_matches('.')
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect::<String>();
    let mk_name = |suffix: usize| -> String {
        let base = if suffix == 0 {
            safe_stem.clone()
        } else {
            format!("{safe_stem}-{suffix}")
        };
        if clean_ext.is_empty() {
            base
        } else {
            format!("{base}.{clean_ext}")
        }
    };
    for i in 0..10_000usize {
        let cand = dir.join(mk_name(i));
        if !cand.exists() {
            return cand;
        }
    }
    dir.join(format!("{safe_stem}_{}", now_ms()))
}

// ============================================================================
// 1. In-Place → `.trovelib` One-Click Archival Upgrade
// ============================================================================

/// Upgrade an In-Place folder library into a standalone managed `.trovelib` package.
///
/// Guarantees:
/// - Source folder is strictly read-only (0 bytes modified or created inside `src_inplace_root`).
/// - Preserves 100% of assets, folders (converting `fs` folders to editable `virtual` folders),
///   tags, tag groups, ontology, smart folders, saved filters, EXIF, AI meta, OCR, stacks,
///   moodboards, people, and Schema v2 tables, plus `STATE_DIR` derived caches.
pub fn migrate_inplace_to_trovelib(
    src_inplace_root: &Path,
    dst_trovelib: &Path,
    state_dir: Option<&Path>,
    opts: MigrationOptions,
) -> MigrateResult<MigrationReport> {
    let started = Instant::now();
    if !src_inplace_root.is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "in-place source directory does not exist: {}",
            src_inplace_root.display()
        )));
    }
    if dst_trovelib.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination .trovelib path cannot be empty".into(),
        ));
    }
    if dst_trovelib.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists: {}",
            dst_trovelib.display()
        )));
    }
    let staging = staging_path_for(dst_trovelib);
    if staging.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "staging directory already exists: {}",
            staging.display()
        )));
    }
    if same_path(src_inplace_root, dst_trovelib)
        || path_is_inside(dst_trovelib, src_inplace_root)
        || path_is_inside(src_inplace_root, dst_trovelib)
    {
        return Err(MigrationError::InvalidDestination(
            "destination .trovelib cannot overlap with source In-Place directory".into(),
        ));
    }

    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));

    // Open existing In-Place catalog (or scan on demand without touching user directory)
    let open_opts = InPlaceOpenOptions::default();
    let src_store = Store::open_inplace_in_state_dir(src_inplace_root, &eff_state, &open_opts)?;
    let old_lib_id = src_store.library_id().to_string();
    let lib_name = dst_trovelib
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| src_store.name())
        .to_string();

    let src_proj = src_store.load_projection()?;
    let src_items = src_proj.assets.len();
    let src_folders = src_proj.folders.len();
    let src_tags = src_proj.tags.len();
    let src_sfs = src_proj.smart_folders.len();
    let src_tgs = src_proj.tag_groups.len();
    let src_svfs = src_proj.saved_filters.len();

    if opts.dry_run {
        let mut total_bytes = 0u64;
        let mut missing_files = 0usize;
        let mut deleted_items = 0usize;
        for a in &src_proj.assets {
            if a.is_deleted {
                deleted_items += 1;
            }
            match src_store.resolve_asset_abs_path(&a.root_id, &a.rel_path) {
                Ok(p) if p.exists() => {
                    total_bytes =
                        total_bytes.saturating_add(fs::metadata(&p).map(|m| m.len()).unwrap_or(0));
                }
                _ => missing_files += 1,
            }
        }
        return Ok(MigrationReport {
            ok: true,
            dry_run: true,
            src_path: src_inplace_root.to_string_lossy().into_owned(),
            dst_path: dst_trovelib.to_string_lossy().into_owned(),
            library_id: "dry_run".into(),
            library_name: lib_name,
            file_mode: opts.file_mode,
            total_items: src_items,
            migrated_items: src_items,
            deleted_items,
            missing_files,
            total_bytes,
            folders_migrated: src_folders,
            tags_migrated: src_tags,
            tag_groups_migrated: src_tgs,
            smart_folders_migrated: src_sfs,
            saved_filters_migrated: src_svfs,
            verification: VerificationCounts {
                source_items: src_items,
                target_items: src_items,
                source_folders: src_folders,
                target_folders: src_folders,
                source_tags: src_tags,
                target_tags: src_tags,
                source_smart_folders: src_sfs,
                target_smart_folders: src_sfs,
                source_tag_groups: src_tgs,
                target_tag_groups: src_tgs,
                source_saved_filters: src_svfs,
                target_saved_filters: src_svfs,
                verified_ok: true,
            },
            elapsed_ms: started.elapsed().as_millis() as u64,
            ..Default::default()
        });
    }

    let mut staging_guard = StagingGuard::new(staging.clone());
    // Use WAL during bulk copy, then switch to Sync-Safe (DELETE) before commit if cloud-synced.
    let mut dst_store = Store::create_managed_with_options(&staging, &lib_name, Some(false))?;
    dst_store.set_wal_autocheckpoint(0)?;
    precreate_media_shards(&staging.join("media"))?;
    let new_lib_id = dst_store.library_id().to_string();

    let mut cloned_files = 0usize;
    let mut hardlinked_files = 0usize;
    let mut copied_files = 0usize;
    let mut missing_files = 0usize;
    let mut deleted_items = 0usize;
    let mut sha256_verified = 0usize;
    let mut total_bytes = 0u64;

    // Place all asset files into 256-bucket `media/<shard2>/` and compute new rel_paths.
    // Virtual assets (`root_id == 'virtual'`) stay virtual with 0 disk copies; `state_attachments/`
    // covers are migrated into `<dst.trovelib>/attachments/`.
    let members_by_parent = src_store.load_all_asset_members_grouped()?;
    let mut new_rel_by_id: HashMap<String, (String, bool, Option<Vec<u8>>, Option<Vec<u8>>, Option<String>)> =
        HashMap::with_capacity(src_items);
    let mut rewritten_thumbs: Vec<(String, String)> = Vec::new();
    let mut member_rel_rewrites: Vec<(String, String, bool)> = Vec::new();
    for asset in &src_proj.assets {
        if asset.is_deleted {
            deleted_items += 1;
        }
        if let Some(ref tr) = asset.thumb_rel_path {
            if let Some(sub) = tr.strip_prefix(trove_store::STATE_ATTACHMENTS_PREFIX) {
                if let Some(src_att) = trove_store::resolve_state_attachment_path(src_store.db_path(), tr) {
                    if src_att.is_file() {
                        let dst_att = staging.join("attachments").join(sub);
                        if let Some(p) = dst_att.parent() {
                            let _ = fs::create_dir_all(p);
                        }
                        if place_entry(&src_att, &dst_att, opts.file_mode).is_ok() {
                            rewritten_thumbs.push((asset.id.clone(), format!("attachments/{sub}")));
                        }
                    }
                }
            }
        }
        if asset.root_id == "virtual" {
            new_rel_by_id.insert(asset.id.clone(), (asset.rel_path.clone(), false, None, None, asset.extra_json.clone()));
            continue;
        }
        let (orig_dir, orig_stem) = trove_store::split_rel_dir_and_stem(&asset.rel_path);
        let orig_ctx = if orig_dir.is_empty() {
            format!("inplace:{}", asset.root_id)
        } else {
            format!("inplace:{}/{orig_dir}", asset.root_id)
        };
        let merged_extra = trove_store::merge_source_context_into_extra_json(
            asset.extra_json.as_deref(),
            Some(&orig_ctx),
            Some(&orig_stem),
        );
        let new_rel = managed_media_rel_path(&asset.id, &asset.name, &asset.ext);
        let src_abs = src_store
            .resolve_asset_abs_path(&asset.root_id, &asset.rel_path)
            .ok();
        let is_missing: bool;
        let mut pref_vec = asset.content_prefix_sha1.clone();
        let mut sha_vec = asset.content_sha256.clone();

        if let Some(ref sp) = src_abs {
            if trove_store::is_cloud_evicted_path(sp) {
                // Cloud-evicted file: do not trigger cloud download during migration.
                is_missing = true;
                missing_files += 1;
            } else if sp.exists() {
                let dst_media = staging.join("media").join(&new_rel);
                let outcome = place_entry(sp, &dst_media, opts.file_mode)?;
                match outcome {
                    CopyOutcome::Cloned => cloned_files += 1,
                    CopyOutcome::HardLinked => hardlinked_files += 1,
                    CopyOutcome::Copied => copied_files += 1,
                }
                let fsz = fs::metadata(&dst_media).map(|m| m.len()).unwrap_or(0);
                total_bytes = total_bytes.saturating_add(fsz);
                is_missing = false;
                if opts.verify_sha256 && sp.is_file() {
                    let h1 = sha256_file(sp)?;
                    let (dst_pref, h2) = match trove_store::compute_cas_hashes_streaming(&dst_media)? {
                        Some((p, s)) if s.len() == 32 => {
                            let mut arr = [0u8; 32];
                            arr.copy_from_slice(&s);
                            (Some(p), arr)
                        }
                        _ => (None, sha256_file(&dst_media)?),
                    };
                    if h1 != h2 {
                        return Err(MigrationError::VerificationFailed(format!(
                            "SHA-256 mismatch upgrading in-place asset {}",
                            asset.id
                        )));
                    }
                    if pref_vec.is_none() {
                        pref_vec = dst_pref;
                    }
                    sha_vec = Some(h1.to_vec());
                    sha256_verified += 1;
                } else if (pref_vec.is_none() || sha_vec.is_none()) && dst_media.is_file() {
                    if let Ok(Some((p, s))) = trove_store::compute_cas_hashes_streaming(&dst_media) {
                        if pref_vec.is_none() {
                            pref_vec = Some(p);
                        }
                        if sha_vec.is_none() {
                            sha_vec = Some(s);
                        }
                    }
                }
            } else {
                is_missing = true;
                missing_files += 1;
            }
        } else {
            is_missing = true;
            missing_files += 1;
        }
        new_rel_by_id.insert(
            asset.id.clone(),
            (new_rel.clone(), is_missing, pref_vec, sha_vec, merged_extra),
        );

        // Copy non-primary companion members of Compound assets into `media/<shard2>/`
        if let Some(members) = members_by_parent.get(&asset.id) {
            for mem in members {
                if mem.is_primary {
                    member_rel_rewrites.push((mem.id.clone(), new_rel.clone(), is_missing));
                    continue;
                }
                let orig_m_stem = {
                    let (_, s) = trove_store::split_rel_dir_and_stem(&mem.rel_path);
                    let trimmed = s.trim();
                    if trimmed.is_empty() {
                        mem.role.clone()
                    } else {
                        trimmed.to_string()
                    }
                };
                let m_new_rel = managed_media_rel_path(&mem.id, &orig_m_stem, &mem.ext);
                let m_src = src_store
                    .resolve_asset_abs_path(&mem.root_id, &mem.rel_path)
                    .ok();
                if let Some(ref msp) = m_src {
                    if msp.exists() {
                        let m_dst = staging.join("media").join(&m_new_rel);
                        let _ = place_entry(msp, &m_dst, opts.file_mode);
                        member_rel_rewrites.push((mem.id.clone(), m_new_rel, false));
                        continue;
                    }
                }
                member_rel_rewrites.push((mem.id.clone(), m_new_rel, true));
            }
        }
    }

    // Copy all SQLite tables cleanly in a single ACID transaction using SQLite ATTACH
    let src_db_str = src_store.db_path().to_string_lossy().into_owned();
    let escaped_src = src_db_str.replace('\'', "''");
    // Ensure source WAL is readable cleanly
    let _ = src_store.checkpoint(false);

    dst_store
        .conn()
        .execute_batch(&format!("ATTACH DATABASE '{escaped_src}' AS src_ip;"))?;

    let copy_res: MigrateResult<()> = (|| {
        let tx = dst_store
            .conn_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch("PRAGMA defer_foreign_keys = ON;")?;

        // Provenance metadata
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('upgraded_from_inplace', '1')
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [],
        )?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('upgraded_at_ms', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![now_ms().to_string()],
        )?;

        // Folders (convert physical `fs` folders -> editable `virtual` folders!)
        tx.execute_batch(
            "INSERT INTO folders (
                id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
                sort_order, order_by, sort_increase, password_hash, password_tips,
                ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                created_at_ms, updated_at_ms, extra_json
             )
             SELECT
                id, parent_id, name, description, icon, icon_color, 'virtual', NULL,
                sort_order, order_by, sort_increase, password_hash, password_tips,
                ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                created_at_ms, updated_at_ms, extra_json
             FROM src_ip.folders;",
        )?;

        // Smart folders, saved filters, tags, tag groups
        tx.execute_batch(
            "INSERT INTO smart_folders SELECT * FROM src_ip.smart_folders;
             INSERT INTO saved_filters SELECT * FROM src_ip.saved_filters;
             INSERT INTO tags (id, name, name_lower, is_starred, in_history, color, updated_at_ms)
             SELECT id, name, name_lower, is_starred, in_history, color, updated_at_ms FROM src_ip.tags;
             INSERT INTO tag_groups SELECT * FROM src_ip.tag_groups;
             INSERT INTO tag_group_members SELECT * FROM src_ip.tag_group_members;
             INSERT INTO tag_synonyms SELECT * FROM src_ip.tag_synonyms;
             INSERT INTO tag_parents SELECT * FROM src_ip.tag_parents;
             INSERT INTO exclusive_folder_groups SELECT * FROM src_ip.exclusive_folder_groups;
             INSERT INTO auto_triage_rules SELECT * FROM src_ip.auto_triage_rules;
             INSERT INTO people SELECT * FROM src_ip.people;
             INSERT INTO moodboards SELECT * FROM src_ip.moodboards;",
        )?;

        // Stage rewritten managed `rel_path`s in TEMP tables BEFORE inserting into `assets` and
        // `asset_members` so multi-root In-Place libraries with colliding relative paths across
        // different roots NEVER trigger `UNIQUE(root_id, rel_path)` violations!
        tx.execute_batch(
            "CREATE TEMP TABLE _mig_asset_map (
                id              TEXT PRIMARY KEY,
                new_rel         TEXT NOT NULL,
                new_missing     INTEGER NOT NULL,
                new_prefix_sha1 BLOB,
                new_sha256      BLOB,
                new_thumb       TEXT,
                new_extra       TEXT
             );
             CREATE TEMP TABLE _mig_member_map (
                id          TEXT PRIMARY KEY,
                new_rel     TEXT NOT NULL,
                new_missing INTEGER NOT NULL
             );",
        )?;
        {
            let thumb_by_id: HashMap<&str, &str> = rewritten_thumbs
                .iter()
                .map(|(aid, t)| (aid.as_str(), t.as_str()))
                .collect();
            let mut ins_amap = tx.prepare_cached(
                "INSERT INTO temp._mig_asset_map (id, new_rel, new_missing, new_prefix_sha1, new_sha256, new_thumb, new_extra)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?;
            for (aid, (new_rel, is_miss, pref_opt, sha_opt, extra_opt)) in &new_rel_by_id {
                let thumb_opt = thumb_by_id.get(aid.as_str()).copied();
                ins_amap.execute(params![aid, new_rel, i64::from(*is_miss), pref_opt, sha_opt, thumb_opt, extra_opt])?;
            }
            let mut ins_mmap = tx.prepare_cached(
                "INSERT INTO temp._mig_member_map (id, new_rel, new_missing)
                 VALUES (?1, ?2, ?3)",
            )?;
            for (mid, new_rel, is_miss) in &member_rel_rewrites {
                ins_mmap.execute(params![mid, new_rel, i64::from(*is_miss)])?;
            }
        }

        // Assets (copy base + v2 + v3 columns, directly applying rewritten managed `rel_path`s)
        tx.execute_batch(
            "INSERT INTO assets (
                id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256,
                name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms,
                file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url,
                annotation, dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim,
                ai_privacy, extra_json,
                rotation_deg, focal_x, focal_y, media_flags, frame_count,
                raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns,
                domain, representation, subtype, card_grammar, traits,
                compound_kind, compound_count, bundle_policy
             )
             SELECT
                a.id, CASE WHEN a.root_id = 'virtual' THEN 'virtual' ELSE 'managed' END,
                COALESCE(m.new_rel, a.rel_path), a.fs_dev, a.fs_ino,
                COALESCE(m.new_prefix_sha1, a.content_prefix_sha1),
                COALESCE(m.new_sha256, a.content_sha256),
                a.name, a.ext, a.mime, a.width, a.height, a.size_bytes, a.duration_sec,
                a.btime_ms, a.mtime_ms, a.file_mtime_ns, a.star, a.triage, a.is_deleted,
                a.deleted_at_ms, COALESCE(m.new_missing, a.is_missing), a.url, a.annotation,
                a.dominant_rgb, a.palettes_json, COALESCE(m.new_thumb, a.thumb_rel_path),
                a.thumb_max_dim, a.ai_privacy, COALESCE(m.new_extra, a.extra_json),
                a.rotation_deg, a.focal_x, a.focal_y, a.media_flags, a.frame_count,
                a.raw_preview_offset, a.raw_preview_len, a.color_profile, a.xmp_mtime_ns,
                a.domain, a.representation, a.subtype, a.card_grammar, a.traits,
                a.compound_kind, a.compound_count, a.bundle_policy
             FROM src_ip.assets a
             LEFT JOIN temp._mig_asset_map m ON m.id = a.id;",
        )?;

        // Asset relations & auxiliary tables (v1 + v2 + v3)
        tx.execute_batch(
            "INSERT INTO asset_folders SELECT * FROM src_ip.asset_folders;
             INSERT INTO asset_tags SELECT * FROM src_ip.asset_tags;
             INSERT INTO asset_exif SELECT * FROM src_ip.asset_exif;
             INSERT INTO asset_ai_meta SELECT * FROM src_ip.asset_ai_meta;
             INSERT INTO asset_ocr SELECT * FROM src_ip.asset_ocr;
             INSERT INTO stacks SELECT * FROM src_ip.stacks;
             INSERT INTO stack_members SELECT * FROM src_ip.stack_members;
             INSERT INTO moodboard_nodes SELECT * FROM src_ip.moodboard_nodes;
             INSERT INTO asset_people SELECT * FROM src_ip.asset_people;
             INSERT INTO asset_quality SELECT * FROM src_ip.asset_quality;
             INSERT INTO asset_ai_enrichment SELECT * FROM src_ip.asset_ai_enrichment;
             INSERT INTO video_keyframes SELECT * FROM src_ip.video_keyframes;
             INSERT INTO dup_ignore_pairs SELECT * FROM src_ip.dup_ignore_pairs;
             INSERT INTO audio_waveforms SELECT * FROM src_ip.audio_waveforms;
             INSERT INTO workflow_kv SELECT * FROM src_ip.workflow_kv;
             INSERT INTO asset_payloads SELECT * FROM src_ip.asset_payloads;
             INSERT INTO asset_domain_meta SELECT * FROM src_ip.asset_domain_meta;
             INSERT INTO asset_text_content SELECT * FROM src_ip.asset_text_content;
             INSERT INTO asset_links SELECT * FROM src_ip.asset_links;
             INSERT INTO bundle_suppressions SELECT * FROM src_ip.bundle_suppressions;
             INSERT INTO asset_members (
                id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                is_missing, meta_json
             )
             SELECT
                am.id, am.parent_asset_id, 'managed', COALESCE(mm.new_rel, am.rel_path),
                am.role, am.is_primary, am.sort_order, am.frame_index, am.weight_value,
                am.sub_label, am.ext, am.size_bytes, am.width, am.height, am.fs_dev, am.fs_ino,
                am.file_mtime_ns, am.content_prefix_sha1, am.content_sha256,
                COALESCE(mm.new_missing, am.is_missing), am.meta_json
             FROM src_ip.asset_members am
             LEFT JOIN temp._mig_member_map mm ON mm.id = am.id;
             DROP TABLE IF EXISTS temp._mig_asset_map;
             DROP TABLE IF EXISTS temp._mig_member_map;",
        )?;

        tx.commit()?;
        Ok(())
    })();

    let _ = dst_store.conn().execute_batch("DETACH DATABASE src_ip;");
    copy_res?;

    // Verify exact parity
    let conn = dst_store.conn();
    let target_items = conn.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get::<_, i64>(0))? as usize;
    let target_folders = conn.query_row("SELECT COUNT(*) FROM folders", [], |r| r.get::<_, i64>(0))? as usize;
    let target_tags = conn.query_row("SELECT COUNT(*) FROM tags", [], |r| r.get::<_, i64>(0))? as usize;
    let target_sfs = conn.query_row("SELECT COUNT(*) FROM smart_folders", [], |r| r.get::<_, i64>(0))? as usize;
    let target_tgs = conn.query_row("SELECT COUNT(*) FROM tag_groups", [], |r| r.get::<_, i64>(0))? as usize;
    let target_svfs = conn.query_row("SELECT COUNT(*) FROM saved_filters", [], |r| r.get::<_, i64>(0))? as usize;
    let exif_probed = conn.query_row("SELECT COUNT(*) FROM asset_exif", [], |r| r.get::<_, i64>(0))? as usize;
    let ai_meta_probed = conn.query_row("SELECT COUNT(*) FROM asset_ai_meta", [], |r| r.get::<_, i64>(0))? as usize;

    let ok = target_items == src_items
        && target_folders == src_folders
        && target_tags == src_tags
        && target_sfs == src_sfs
        && target_tgs == src_tgs
        && target_svfs == src_svfs;
    let verification = VerificationCounts {
        source_items: src_items,
        target_items,
        source_folders: src_folders,
        target_folders,
        source_tags: src_tags,
        target_tags,
        source_smart_folders: src_sfs,
        target_smart_folders: target_sfs,
        source_tag_groups: src_tgs,
        target_tag_groups: target_tgs,
        source_saved_filters: src_svfs,
        target_saved_filters: target_svfs,
        verified_ok: ok,
    };
    if !ok {
        return Err(MigrationError::VerificationFailed(format!(
            "in-place upgrade count mismatch: items {target_items}/{src_items}, folders {target_folders}/{src_folders}, tags {target_tags}/{src_tags}"
        )));
    }
    dst_store.checkpoint(true)?;
    let effective_sync_safe = opts
        .sync_safe_mode
        .unwrap_or_else(|| trove_store::is_cloud_synced_path(dst_trovelib));
    if effective_sync_safe {
        dst_store.set_sync_safe_mode(true)?;
    } else if opts.sync_safe_mode == Some(false) {
        dst_store.set_sync_safe_mode(false)?;
    }
    drop(dst_store);
    drop(src_store);

    // Inherit STATE_DIR derived caches (`semantic`, `facecache`, `vision`, `l0_atlas`, `phash`, `watch-state`)
    let (mut state_report, plan) = build_state_clone_plan_for_key(
        src_inplace_root,
        &old_lib_id,
        &eff_state,
        &new_lib_id,
        opts.migrate_ai_cache,
    );
    let created_state = execute_state_clone_plan(
        &plan,
        &eff_state,
        &new_lib_id,
        opts.file_mode,
        &mut state_report,
    );

    if let Err(e) = fs::rename(&staging, dst_trovelib) {
        rollback_created_state_paths(&created_state);
        return Err(MigrationError::Io(e));
    }
    staging_guard.disarm();

    Ok(MigrationReport {
        ok: true,
        dry_run: false,
        src_path: src_inplace_root.to_string_lossy().into_owned(),
        dst_path: dst_trovelib.to_string_lossy().into_owned(),
        library_id: new_lib_id,
        library_name: lib_name,
        file_mode: opts.file_mode,
        total_items: src_items,
        migrated_items: target_items,
        deleted_items,
        skipped_items: 0,
        corrupt_items: vec![],
        cloned_files,
        hardlinked_files,
        copied_files,
        resumed_items: 0,
        thumb_files_migrated: 0,
        missing_files,
        exif_probed,
        ai_meta_probed,
        sha256_verified,
        total_bytes,
        folders_migrated: target_folders,
        tags_migrated: target_tags,
        tag_groups_migrated: target_tgs,
        smart_folders_migrated: target_sfs,
        saved_filters_migrated: target_svfs,
        state_migration: state_report,
        verification,
        elapsed_ms: started.elapsed().as_millis() as u64,
        warnings: vec![],
    })
}

// ============================================================================
// 2. `.trovelib` → Plain Directory Tree Anti-Lock-In Export (+ Optional `.xmp`)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirExportOptions {
    #[serde(default)]
    pub file_mode: FileCopyMode,
    #[serde(default = "default_true_bool")]
    pub write_xmp_sidecars: bool,
    #[serde(default)]
    pub include_deleted: bool,
    #[serde(default)]
    pub dry_run: bool,
    /// When `true`, omit Private Vault folders and all descendant assets from export.
    #[serde(default)]
    pub exclude_vault: bool,
}

fn default_true_bool() -> bool {
    true
}

impl Default for DirExportOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::CloneFile,
            write_xmp_sidecars: true,
            include_deleted: false,
            dry_run: false,
            exclude_vault: false,
        }
    }
}

/// Expand persisted `vault_folders` (`Store::load_vault_folders`) to include all descendant folders.
fn load_effective_vault_folder_ids(
    store: &Store,
    folders: &[trove_store::read::FolderRow],
) -> HashSet<String> {
    let mut roots: Vec<String> = store.load_vault_folders().unwrap_or_default();
    // Also read legacy `'list'` key if present
    if let Ok(raw) = store.conn().query_row(
        "SELECT value_json FROM workflow_kv WHERE section = 'vault_folders' AND key = 'list'",
        [],
        |r| r.get::<_, String>(0),
    ) {
        if let Ok(extra) = serde_json::from_str::<Vec<String>>(&raw) {
            roots.extend(extra);
        }
    }
    if roots.is_empty() {
        return HashSet::new();
    }
    let mut children: HashMap<&str, Vec<&str>> = HashMap::new();
    for f in folders {
        if let Some(pid) = f.parent_id.as_deref() {
            children.entry(pid).or_default().push(f.id.as_str());
        }
    }
    let mut out = HashSet::new();
    let mut stack = roots;
    while let Some(cur) = stack.pop() {
        if cur.is_empty() || !out.insert(cur.clone()) {
            continue;
        }
        if let Some(ch) = children.get(cur.as_str()) {
            for c in ch {
                stack.push((*c).to_string());
            }
        }
    }
    out
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirExportReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub exported_items: usize,
    pub skipped_deleted: usize,
    pub missing_files: usize,
    pub xmp_written: usize,
    pub total_bytes: u64,
    pub elapsed_ms: u64,
}

/// Extract the unprefixed original filename stem from a managed or In-Place `rel_path`.
fn unprefixed_member_stem(mem: &trove_store::AssetMemberRow) -> Option<String> {
    let (_, raw_stem) = trove_store::split_rel_dir_and_stem(&mem.rel_path);
    let trimmed = raw_stem.trim();
    if trimmed.is_empty() {
        return None;
    }
    let stripped = if mem.root_id == "managed" {
        let by_id = trove_store::strip_managed_id_prefix(trimmed, &mem.id);
        if by_id != trimmed {
            by_id
        } else if let Some((pref, rest)) = trimmed.split_once("__") {
            if !pref.is_empty()
                && !rest.is_empty()
                && pref
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                rest
            } else {
                trimmed
            }
        } else {
            trimmed
        }
    } else {
        trimmed
    };
    let clean = stripped.trim();
    if clean.is_empty() || clean.eq_ignore_ascii_case(&mem.id) {
        None
    } else {
        Some(clean.to_string())
    }
}

/// Choose a lossless export stem for a compound companion member:
/// - Sequence frames preserve original frame number & zero-padding (`shot_0002`, `render.0104`);
/// - Font weights preserve original font filename (`Inter-Bold`, `Inter-SemiBoldItalic`);
/// - RAW/PBR/3D/audio companions preserve original filename stem whenever available.
fn export_member_stem(primary_stem: &str, mem: &trove_store::AssetMemberRow) -> String {
    let raw_orig = unprefixed_member_stem(mem);
    let role_low = mem.role.trim().to_ascii_lowercase();

    // 1. Sequence frames: preserve exact original frame stem or reconstruct padded frame number
    if role_low == "frame" || mem.frame_index.is_some() {
        if let Some(ref orig) = raw_orig {
            if trove_store::parse_sequence_stem(orig).is_some() {
                return orig.clone();
            }
        }
        if let Some(fnum) = mem.frame_index {
            if let Some((prefix, _pf, width)) = trove_store::parse_sequence_stem(primary_stem) {
                let pad = width.max(4);
                return format!("{prefix}{fnum:0pad$}");
            }
            return format!("{primary_stem}_{fnum:04}");
        }
    }

    // 2. Font family weights: preserve original font filename stem, else `<primary>-<sub_label>`
    if role_low == "font_weight" || mem.weight_value.is_some() {
        if let Some(ref orig) = raw_orig {
            if !orig.eq_ignore_ascii_case("font_weight") && !orig.eq_ignore_ascii_case(&mem.role) {
                return orig.clone();
            }
        }
        let sub = mem.sub_label.trim();
        if !sub.is_empty() {
            let safe_sub = sanitize_filename_segment(sub, "Weight", 48);
            return format!("{primary_stem}-{safe_sub}");
        }
        if let Some(w) = mem.weight_value {
            return format!("{primary_stem}-{w}");
        }
    }

    // 3. Generic compound members (RAW+JPG, PBR maps, 3D textures, audio stems, etc.)
    if let Some(ref orig) = raw_orig {
        if !orig.eq_ignore_ascii_case(&mem.role) {
            return orig.clone();
        }
    }
    format!("{primary_stem}_{}", mem.role)
}

/// Build deduplicated Lightroom/Bridge-standard `lr:hierarchicalSubject` paths (`A|B|C`)
/// from folder hierarchy paths AND tag ontology parent chains (`tag_parents` + slash tags).
fn build_hierarchical_subjects(
    folder_paths: &[String],
    tags: &[String],
    tag_parents: &HashMap<String, Vec<String>>,
) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut push_unique = |s: String| {
        let trimmed = s.trim();
        if !trimmed.is_empty() && seen.insert(trimmed.to_string()) {
            out.push(trimmed.to_string());
        }
    };

    // 1. Folder hierarchy paths (`Projects/2026/Hero` -> `Projects|2026|Hero`)
    for fp in folder_paths {
        let segs: Vec<&str> = fp
            .split('/')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect();
        if !segs.is_empty() {
            push_unique(segs.join("|"));
        }
    }

    // 2. Tag ontology parent chains (`tag_parents`) + slash-delimited hierarchical tags
    fn emit_tag_chains(
        leaf: &str,
        tag_parents: &HashMap<String, Vec<String>>,
        visited: &mut HashSet<String>,
        depth: usize,
        out: &mut Vec<String>,
    ) {
        if depth >= 16 {
            out.push(leaf.to_string());
            return;
        }
        let low = leaf.to_lowercase();
        let Some(parents) = tag_parents.get(&low).filter(|p| !p.is_empty()) else {
            out.push(leaf.to_string());
            return;
        };
        let mut expanded = false;
        for parent in parents {
            let p_low = parent.to_lowercase();
            if !visited.insert(p_low.clone()) {
                continue;
            }
            let mut sub = Vec::new();
            emit_tag_chains(parent, tag_parents, visited, depth + 1, &mut sub);
            for chain in sub {
                out.push(format!("{chain}|{leaf}"));
            }
            visited.remove(&p_low);
            expanded = true;
        }
        if !expanded {
            out.push(leaf.to_string());
        }
    }

    for tag in tags {
        let t = tag.trim();
        if t.is_empty() {
            continue;
        }
        if t.contains('/') {
            let segs: Vec<&str> = t
                .split('/')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .collect();
            if segs.len() >= 2 {
                push_unique(segs.join("|"));
            }
        }
        let mut visited = HashSet::new();
        visited.insert(t.to_lowercase());
        let mut chains = Vec::new();
        emit_tag_chains(t, tag_parents, &mut visited, 0, &mut chains);
        for c in chains {
            if c.contains('|') {
                push_unique(c);
            }
        }
    }

    out
}

fn load_tag_parents_map(store: &Store) -> HashMap<String, Vec<String>> {
    let mut map: HashMap<String, Vec<String>> = HashMap::new();
    let Ok(mut stmt) = store
        .conn()
        .prepare("SELECT child_lower, parent_canonical FROM tag_parents ORDER BY child_lower, parent_canonical")
    else {
        return map;
    };
    if let Ok(mut rows) = stmt.query([]) {
        while let Ok(Some(r)) = rows.next() {
            if let (Ok(c), Ok(p)) = (r.get::<_, String>(0), r.get::<_, String>(1)) {
                map.entry(c).or_default().push(p);
            }
        }
    }
    map
}

/// Export a `.trovelib`, In-Place folder library, or Eagle `.library` into a clean human-readable
/// folder hierarchy with optional standard Adobe `.xmp` sidecars (`lr:hierarchicalSubject` + tags
/// + rating + triage) and a `trove-export-manifest.json` index (zero lock-in).
pub fn export_trovelib_to_directory(
    src_lib: &Path,
    dst_dir: &Path,
    opts: DirExportOptions,
) -> MigrateResult<DirExportReport> {
    export_library_to_directory(src_lib, dst_dir, opts, None)
}

/// Export any Trove-supported library (`.trovelib` managed, In-Place, or Eagle `.library`) into a
/// lossless plain directory tree with sequence frame numbers, font weight names, and hierarchical XMP.
pub fn export_library_to_directory(
    src_lib: &Path,
    dst_dir: &Path,
    opts: DirExportOptions,
    state_dir: Option<&Path>,
) -> MigrateResult<DirExportReport> {
    let started = Instant::now();
    if !src_lib.is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "source library directory does not exist: {}",
            src_lib.display()
        )));
    }
    if dst_dir.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination directory cannot be empty".into(),
        ));
    }
    if same_path(src_lib, dst_dir) || path_is_inside(dst_dir, src_lib) {
        return Err(MigrationError::InvalidDestination(
            "destination directory cannot lie inside source library".into(),
        ));
    }
    if !opts.dry_run && dst_dir.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination directory already exists: {}",
            dst_dir.display()
        )));
    }

    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));
    let probed = trove_store::probe_library(src_lib, Some(&eff_state));

    match probed.library_kind {
        trove_store::LibraryKind::EagleLegacy => {
            return export_eagle_legacy_to_directory(src_lib, dst_dir, opts, started);
        }
        trove_store::LibraryKind::PlainDir => {
            return Err(MigrationError::InvalidSource(format!(
                "not a valid .trovelib / In-Place / Eagle .library package: {}",
                src_lib.display()
            )));
        }
        trove_store::LibraryKind::TroveManaged | trove_store::LibraryKind::InPlace => {}
    }

    let store = match probed.library_kind {
        trove_store::LibraryKind::TroveManaged => Store::open_managed(src_lib)?,
        trove_store::LibraryKind::InPlace => Store::open_inplace_in_state_dir(
            src_lib,
            &eff_state,
            &InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id: probed.library_id.clone(),
                ..Default::default()
            },
        )?,
        _ => unreachable!(),
    };
    let proj = store.load_projection()?;
    let tag_parents = load_tag_parents_map(&store);
    let vault_fids: HashSet<String> = if opts.exclude_vault {
        load_effective_vault_folder_ids(&store, &proj.folders)
    } else {
        HashSet::new()
    };

    // Build folder_id -> relative directory path
    let folder_by_id: HashMap<&str, &trove_store::read::FolderRow> =
        proj.folders.iter().map(|f| (f.id.as_str(), f)).collect();
    let mut folder_rel: HashMap<String, PathBuf> = HashMap::new();
    for f in &proj.folders {
        if vault_fids.contains(&f.id) {
            continue;
        }
        let mut chain = Vec::new();
        let mut cur = Some(f.id.as_str());
        let mut seen = HashSet::new();
        while let Some(cid) = cur {
            if !seen.insert(cid) {
                break;
            }
            if let Some(row) = folder_by_id.get(cid) {
                chain.push(sanitize_filename_segment(&row.name, cid, 0));
                cur = row.parent_id.as_deref();
            } else {
                break;
            }
        }
        chain.reverse();
        let mut rel = PathBuf::new();
        for seg in chain {
            rel.push(seg);
        }
        folder_rel.insert(f.id.clone(), rel);
    }

    let folders_by_asset = &proj.asset_folders;
    let tags_by_asset = &proj.asset_tags;
    let members_by_parent = store.load_all_asset_members_grouped()?;

    let staging = staging_path_for(dst_dir);
    let mut guard = if opts.dry_run {
        None
    } else {
        fs::create_dir_all(&staging)?;
        Some(StagingGuard::new(staging.clone()))
    };

    let mut exported_items = 0usize;
    let mut skipped_deleted = 0usize;
    let mut missing_files = 0usize;
    let mut xmp_written = 0usize;
    let mut total_bytes = 0u64;
    let mut manifest_items: Vec<Value> = Vec::new();

    for asset in &proj.assets {
        if asset.is_deleted && !opts.include_deleted {
            skipped_deleted += 1;
            continue;
        }
        let asset_folder_ids: Vec<String> = folders_by_asset
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        if !vault_fids.is_empty() && asset_folder_ids.iter().any(|fid| vault_fids.contains(fid)) {
            continue;
        }
        let asset_folder_paths: Vec<String> = asset_folder_ids
            .iter()
            .filter_map(|fid| folder_rel.get(fid.as_str()))
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .collect();
        let sub_dir_rel = asset_folder_ids
            .first()
            .and_then(|fid| folder_rel.get(fid.as_str()))
            .cloned()
            .unwrap_or_else(|| PathBuf::from("Unfiled"));
        let tags = tags_by_asset
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        let hierarchical_subjects =
            build_hierarchical_subjects(&asset_folder_paths, &tags, &tag_parents);

        // Anti-lock-in: materialize Virtual assets (`root_id == 'virtual'`) as open standard files
        if asset.root_id == "virtual" {
            if let Ok(Some(payload)) = store.load_asset_payload(&asset.id) {
                if opts.dry_run {
                    exported_items += 1;
                    total_bytes = total_bytes.saturating_add(payload.body_text.len() as u64);
                    continue;
                }
                let target_dir = staging.join(&sub_dir_rel);
                let dm = store.load_asset_domain_meta(&asset.id).ok().flatten();
                let paths = trove_write::virtual_ops::materialize_payload_to_dir(
                    &asset.name,
                    &asset.url,
                    &tags,
                    &payload,
                    dm.as_ref().and_then(|m| m.code_lang.as_deref()),
                    &target_dir,
                )
                .map_err(|e| MigrationError::Io(std::io::Error::other(e.to_string())))?;
                for p in &paths {
                    total_bytes = total_bytes
                        .saturating_add(fs::metadata(p).map(|m| m.len()).unwrap_or(0));
                }
                let dst_file = paths
                    .iter()
                    .find(|p| p.extension().and_then(|s| s.to_str()) == Some("webloc"))
                    .or_else(|| paths.first())
                    .cloned()
                    .unwrap_or_else(|| target_dir.join(&asset.id));
                let companion_url_rel = paths
                    .iter()
                    .find(|p| {
                        *p != &dst_file && p.extension().and_then(|s| s.to_str()) == Some("url")
                    })
                    .map(|p| {
                        p.strip_prefix(&staging)
                            .unwrap_or(p)
                            .to_string_lossy()
                            .replace('\\', "/")
                    });
                let ext_out = match payload.payload_kind.as_str() {
                    "prompt_template" => "prompt.md".to_string(),
                    "palette" | "gradient" | "easing_curve" | "design_tokens" => {
                        "tokens.json".to_string()
                    }
                    "comfy_workflow" => "workflow.json".to_string(),
                    _ => dst_file
                        .extension()
                        .and_then(|s| s.to_str())
                        .unwrap_or("")
                        .to_string(),
                };
                exported_items += 1;
                let rel_exported = dst_file
                    .strip_prefix(&staging)
                    .unwrap_or(&dst_file)
                    .to_string_lossy()
                    .replace('\\', "/");
                let mut item_obj = json!({
                    "id": asset.id,
                    "name": asset.name,
                    "ext": ext_out,
                    "virtualKind": payload.payload_kind,
                    "exportedPath": rel_exported,
                    "star": asset.star,
                    "tags": tags,
                    "folders": asset_folder_paths,
                    "folderIds": asset_folder_ids,
                    "url": asset.url,
                    "annotation": asset.annotation,
                });
                if let (Some(comp), Some(map)) = (companion_url_rel, item_obj.as_object_mut()) {
                    map.insert("companionUrlPath".to_string(), json!(comp));
                }
                manifest_items.push(item_obj);
                continue;
            }
        }

        let Ok(src_media) = store.resolve_asset_abs_path(&asset.root_id, &asset.rel_path) else {
            missing_files += 1;
            continue;
        };
        if trove_store::is_cloud_evicted_path(&src_media) || !src_media.exists() {
            missing_files += 1;
            continue;
        }

        if opts.dry_run {
            exported_items += 1;
            total_bytes =
                total_bytes.saturating_add(fs::metadata(&src_media).map(|m| m.len()).unwrap_or(0));
            continue;
        }

        let target_dir = staging.join(&sub_dir_rel);
        fs::create_dir_all(&target_dir)?;
        let stem = clean_name(&asset.name).unwrap_or_else(|_| asset.id.clone());
        let dst_file = unique_dest_file(&target_dir, &stem, &asset.ext);
        place_entry(&src_media, &dst_file, opts.file_mode)?;
        let fsz = fs::metadata(&dst_file).map(|m| m.len()).unwrap_or(0);
        total_bytes = total_bytes.saturating_add(fsz);
        exported_items += 1;

        // Place companion members of Compound assets alongside the primary file, preserving
        // sequence frame numbers and original font weight filenames (skipping internal revisions).
        let mut exported_member_paths: Vec<String> = Vec::new();
        if let Some(members) = members_by_parent.get(&asset.id) {
            for mem in members {
                if mem.is_primary
                    || mem.is_missing
                    || mem.rel_path.trim().is_empty()
                    || mem.role == trove_store::REVISION_MEMBER_ROLE
                {
                    continue;
                }
                let Ok(m_src) = store.resolve_asset_abs_path(&mem.root_id, &mem.rel_path) else {
                    continue;
                };
                if trove_store::is_cloud_evicted_path(&m_src) || !m_src.exists() {
                    continue;
                }
                let m_stem = export_member_stem(&stem, mem);
                let m_dst = unique_dest_file(&target_dir, &m_stem, &mem.ext);
                if place_entry(&m_src, &m_dst, opts.file_mode).is_ok() {
                    total_bytes = total_bytes
                        .saturating_add(fs::metadata(&m_dst).map(|m| m.len()).unwrap_or(0));
                    let m_rel = m_dst
                        .strip_prefix(&staging)
                        .unwrap_or(&m_dst)
                        .to_string_lossy()
                        .replace('\\', "/");
                    exported_member_paths.push(m_rel);
                }
            }
        }

        if opts.write_xmp_sidecars
            && (asset.star > 0
                || asset.triage > 0
                || !tags.is_empty()
                || !hierarchical_subjects.is_empty()
                || !asset.annotation.trim().is_empty())
        {
            let xmp = XmpSidecarData {
                rating: if asset.star > 0 {
                    Some(asset.star.clamp(0, 5) as u8)
                } else {
                    None
                },
                subjects: tags.clone(),
                description: if asset.annotation.trim().is_empty() {
                    None
                } else {
                    Some(asset.annotation.clone())
                },
                title: Some(asset.name.clone()),
                label: None,
                triage: if asset.triage > 0 {
                    Some(asset.triage.clamp(0, 2) as u8)
                } else {
                    None
                },
                hierarchical_subjects,
                has_subjects_block: !tags.is_empty(),
            };
            if write_sidecar_for_asset(&dst_file, &xmp).is_ok() {
                xmp_written += 1;
            }
        }

        let rel_out = dst_file
            .strip_prefix(&staging)
            .unwrap_or(&dst_file)
            .to_string_lossy()
            .replace('\\', "/");
        let mut item_entry = json!({
            "id": asset.id,
            "name": asset.name,
            "ext": asset.ext,
            "path": rel_out,
            "star": asset.star,
            "triage": asset.triage,
            "tags": tags,
            "folders": asset_folder_paths,
            "folderIds": asset_folder_ids,
            "url": asset.url,
            "annotation": asset.annotation,
        });
        if !exported_member_paths.is_empty() {
            if let Some(m) = item_entry.as_object_mut() {
                m.insert("members".to_string(), json!(exported_member_paths));
            }
        }
        manifest_items.push(item_entry);
    }

    if !opts.dry_run {
        let manifest_folders: Vec<Value> = proj
            .folders
            .iter()
            .filter(|f| !vault_fids.contains(&f.id))
            .map(|f| {
                let rel_p = folder_rel
                    .get(f.id.as_str())
                    .map(|p| p.to_string_lossy().replace('\\', "/"))
                    .unwrap_or_else(|| sanitize_filename_segment(&f.name, &f.id, 0));
                json!({
                    "id": f.id,
                    "parentId": f.parent_id,
                    "name": f.name,
                    "path": rel_p,
                })
            })
            .collect();
        let manifest_doc = json!({
            "format": "trove_directory_export",
            "version": 2,
            "sourceKind": probed.library_kind.as_str(),
            "exportedAtMs": now_ms(),
            "libraryId": store.library_id(),
            "libraryName": store.name(),
            "exportedItems": exported_items,
            "folders": manifest_folders,
            "items": manifest_items,
        });
        fs::write(
            staging.join("trove-export-manifest.json"),
            serde_json::to_vec_pretty(&manifest_doc)?,
        )?;
        fs::rename(&staging, dst_dir)?;
        if let Some(ref mut g) = guard {
            g.disarm();
        }
    }

    Ok(DirExportReport {
        ok: true,
        dry_run: opts.dry_run,
        src_path: src_lib.to_string_lossy().into_owned(),
        dst_path: dst_dir.to_string_lossy().into_owned(),
        exported_items,
        skipped_deleted,
        missing_files,
        xmp_written,
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

/// Direct anti-lock-in directory export from a legacy Eagle `.library` (zero migration required).
fn export_eagle_legacy_to_directory(
    src_lib: &Path,
    dst_dir: &Path,
    opts: DirExportOptions,
    started: Instant,
) -> MigrateResult<DirExportReport> {
    let lib = trove_core::Library::open(src_lib, None)
        .map_err(|e| MigrationError::InvalidSource(format!("failed opening Eagle library: {e}")))?;

    fn walk_eagle_folders(
        nodes: &[Value],
        prefix: &[String],
        out: &mut HashMap<String, PathBuf>,
        manifest_folders: &mut Vec<Value>,
        parent_id: Option<&str>,
    ) {
        for n in nodes {
            let Some(id) = n.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
                continue;
            };
            let name = n.get("name").and_then(Value::as_str).unwrap_or(id);
            let seg = sanitize_filename_segment(name, id, 0);
            let mut cur = prefix.to_vec();
            cur.push(seg);
            let mut rel = PathBuf::new();
            for s in &cur {
                rel.push(s);
            }
            let rel_str = rel.to_string_lossy().replace('\\', "/");
            out.insert(id.to_string(), rel);
            manifest_folders.push(json!({
                "id": id,
                "parentId": parent_id,
                "name": name,
                "path": rel_str,
            }));
            if let Some(children) = n.get("children").and_then(Value::as_array) {
                walk_eagle_folders(children, &cur, out, manifest_folders, Some(id));
            }
        }
    }

    let mut folder_rel: HashMap<String, PathBuf> = HashMap::new();
    let mut manifest_folders: Vec<Value> = Vec::new();
    walk_eagle_folders(&lib.folders, &[], &mut folder_rel, &mut manifest_folders, None);
    let empty_parents: HashMap<String, Vec<String>> = HashMap::new();

    let staging = staging_path_for(dst_dir);
    let mut guard = if opts.dry_run {
        None
    } else {
        fs::create_dir_all(&staging)?;
        Some(StagingGuard::new(staging.clone()))
    };

    let mut exported_items = 0usize;
    let mut skipped_deleted = 0usize;
    let mut missing_files = 0usize;
    let mut xmp_written = 0usize;
    let mut total_bytes = 0u64;
    let mut manifest_items: Vec<Value> = Vec::new();

    for rec in &lib.records {
        if rec.is_deleted && !opts.include_deleted {
            skipped_deleted += 1;
            continue;
        }
        if opts.exclude_vault && lib.is_item_in_vault(rec) {
            continue;
        }
        let Some(ref src_media) = rec.original else {
            missing_files += 1;
            continue;
        };
        if trove_store::is_cloud_evicted_path(src_media) || !src_media.exists() {
            missing_files += 1;
            continue;
        }
        if opts.dry_run {
            exported_items += 1;
            total_bytes =
                total_bytes.saturating_add(fs::metadata(src_media).map(|m| m.len()).unwrap_or(0));
            continue;
        }
        let asset_folder_paths: Vec<String> = rec
            .folders
            .iter()
            .filter_map(|fid| folder_rel.get(fid.as_str()))
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .collect();
        let sub_dir_rel = rec
            .folders
            .first()
            .and_then(|fid| folder_rel.get(fid.as_str()))
            .cloned()
            .unwrap_or_else(|| PathBuf::from("Unfiled"));
        let target_dir = staging.join(&sub_dir_rel);
        fs::create_dir_all(&target_dir)?;
        let stem = clean_name(&rec.name).unwrap_or_else(|_| rec.id.clone());
        let dst_file = unique_dest_file(&target_dir, &stem, &rec.ext);
        place_entry(src_media, &dst_file, opts.file_mode)?;
        let fsz = fs::metadata(&dst_file).map(|m| m.len()).unwrap_or(0);
        total_bytes = total_bytes.saturating_add(fsz);
        exported_items += 1;

        let star = rec.star.unwrap_or(0);
        let triage = i64::from(rec.triage);
        let hierarchical_subjects =
            build_hierarchical_subjects(&asset_folder_paths, &rec.tags, &empty_parents);

        if opts.write_xmp_sidecars
            && (star > 0
                || triage > 0
                || !rec.tags.is_empty()
                || !hierarchical_subjects.is_empty()
                || !rec.annotation.trim().is_empty())
        {
            let xmp = XmpSidecarData {
                rating: if star > 0 { Some(star.clamp(0, 5) as u8) } else { None },
                subjects: rec.tags.clone(),
                description: if rec.annotation.trim().is_empty() {
                    None
                } else {
                    Some(rec.annotation.to_string())
                },
                title: Some(rec.name.clone()),
                label: None,
                triage: if triage > 0 { Some(triage.clamp(0, 2) as u8) } else { None },
                hierarchical_subjects,
                has_subjects_block: !rec.tags.is_empty(),
            };
            if write_sidecar_for_asset(&dst_file, &xmp).is_ok() {
                xmp_written += 1;
            }
        }

        let rel_out = dst_file
            .strip_prefix(&staging)
            .unwrap_or(&dst_file)
            .to_string_lossy()
            .replace('\\', "/");
        manifest_items.push(json!({
            "id": rec.id,
            "name": rec.name,
            "ext": rec.ext,
            "path": rel_out,
            "star": star,
            "triage": triage,
            "tags": rec.tags,
            "folders": asset_folder_paths,
            "folderIds": rec.folders,
            "url": rec.url,
            "annotation": rec.annotation,
        }));
    }

    if !opts.dry_run {
        let lib_name = src_lib
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("EagleLibrary");
        let manifest_doc = json!({
            "format": "trove_directory_export",
            "version": 2,
            "sourceKind": "eagle_legacy",
            "exportedAtMs": now_ms(),
            "libraryName": lib_name,
            "exportedItems": exported_items,
            "folders": manifest_folders,
            "items": manifest_items,
        });
        fs::write(
            staging.join("trove-export-manifest.json"),
            serde_json::to_vec_pretty(&manifest_doc)?,
        )?;
        fs::rename(&staging, dst_dir)?;
        if let Some(ref mut g) = guard {
            g.disarm();
        }
    }

    Ok(DirExportReport {
        ok: true,
        dry_run: opts.dry_run,
        src_path: src_lib.to_string_lossy().into_owned(),
        dst_path: dst_dir.to_string_lossy().into_owned(),
        exported_items,
        skipped_deleted,
        missing_files,
        xmp_written,
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

// ============================================================================
// 3. `.trovelib` → Eagle `.library` Anti-Lock-In Export
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EagleExportOptions {
    #[serde(default)]
    pub file_mode: FileCopyMode,
    #[serde(default)]
    pub dry_run: bool,
    /// When `true`, omit Private Vault folders and all descendant assets from export.
    #[serde(default)]
    pub exclude_vault: bool,
}

impl Default for EagleExportOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::CloneFile,
            dry_run: false,
            exclude_vault: false,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EagleExportReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub exported_items: usize,
    pub folders_exported: usize,
    pub tags_exported: usize,
    pub smart_folders_exported: usize,
    pub missing_files: usize,
    pub total_bytes: u64,
    pub elapsed_ms: u64,
}

fn build_eagle_folder_tree(
    rows: &[trove_store::read::FolderRow],
    parent_id: Option<&str>,
    visited: &mut HashSet<String>,
) -> Vec<Value> {
    let mut matching: Vec<&trove_store::read::FolderRow> = rows
        .iter()
        .filter(|r| r.parent_id.as_deref() == parent_id)
        .collect();
    matching.sort_by_key(|r| (r.sort_order, r.id.as_str()));
    let mut out = Vec::with_capacity(matching.len());
    for r in matching {
        if !visited.insert(r.id.clone()) {
            continue;
        }
        let children = build_eagle_folder_tree(rows, Some(&r.id), visited);
        out.push(json!({
            "id": r.id,
            "name": r.name,
            "description": r.description,
            "icon": r.icon,
            "iconColor": r.icon_color,
            "orderBy": r.order_by,
            "sortIncrease": r.sort_increase,
            "password": r.password_hash,
            "passwordTips": r.password_tips,
            "modificationTime": r.updated_at_ms,
            "children": children,
        }));
    }
    out
}

fn write_valid_png_thumbnail(src_thumb: &Path, dst_thumb: &Path, file_mode: FileCopyMode) {
    let mut head = [0u8; 8];
    let is_png = fs::File::open(src_thumb)
        .and_then(|mut f| std::io::Read::read_exact(&mut f, &mut head))
        .is_ok()
        && &head == b"\x89PNG\r\n\x1a\n";
    if is_png {
        let _ = place_entry(src_thumb, dst_thumb, file_mode);
        return;
    }
    if let Ok((png_bytes, _, _)) =
        trove_write::export::transcode_image_file(src_thumb, "png", None, None)
    {
        if png_bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
            let _ = fs::write(dst_thumb, &png_bytes);
        }
    }
}

/// Export a `.trovelib` package back into a valid Eagle `.library` directory (zero lock-in).
pub fn export_trovelib_to_eagle(
    src_trovelib: &Path,
    dst_eagle_lib: &Path,
    opts: EagleExportOptions,
) -> MigrateResult<EagleExportReport> {
    let started = Instant::now();
    if !src_trovelib.is_dir() || !src_trovelib.join("catalog.sqlite").is_file() {
        return Err(MigrationError::InvalidSource(format!(
            "not a valid .trovelib package: {}",
            src_trovelib.display()
        )));
    }
    if dst_eagle_lib.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination .library path cannot be empty".into(),
        ));
    }
    if same_path(src_trovelib, dst_eagle_lib) || path_is_inside(dst_eagle_lib, src_trovelib) {
        return Err(MigrationError::InvalidDestination(
            "destination .library cannot lie inside source .trovelib".into(),
        ));
    }
    if !opts.dry_run && dst_eagle_lib.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists: {}",
            dst_eagle_lib.display()
        )));
    }

    let store = Store::open_managed(src_trovelib)?;
    let proj = store.load_projection()?;
    let vault_fids: HashSet<String> = if opts.exclude_vault {
        load_effective_vault_folder_ids(&store, &proj.folders)
    } else {
        HashSet::new()
    };
    let visible_folders: Vec<trove_store::read::FolderRow> = if vault_fids.is_empty() {
        proj.folders.clone()
    } else {
        proj.folders
            .iter()
            .filter(|f| !vault_fids.contains(&f.id))
            .cloned()
            .collect()
    };
    let is_asset_excluded = |aid: &str| -> bool {
        !vault_fids.is_empty()
            && proj
                .asset_folders
                .get(aid)
                .map(|fids| fids.iter().any(|fid| vault_fids.contains(fid)))
                .unwrap_or(false)
    };

    if opts.dry_run {
        let visible_assets: Vec<&trove_store::AssetRow> = proj
            .assets
            .iter()
            .filter(|a| !is_asset_excluded(&a.id))
            .collect();
        return Ok(EagleExportReport {
            ok: true,
            dry_run: true,
            src_path: src_trovelib.to_string_lossy().into_owned(),
            dst_path: dst_eagle_lib.to_string_lossy().into_owned(),
            exported_items: visible_assets.len(),
            folders_exported: visible_folders.len(),
            tags_exported: proj.tags.len(),
            smart_folders_exported: proj.smart_folders.len(),
            missing_files: visible_assets
                .iter()
                .filter(|a| a.root_id != "virtual" && a.is_missing)
                .count(),
            total_bytes: visible_assets.iter().map(|a| a.size_bytes.max(0) as u64).sum(),
            elapsed_ms: started.elapsed().as_millis() as u64,
        });
    }

    let staging = staging_path_for(dst_eagle_lib);
    if staging.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "staging directory already exists: {}",
            staging.display()
        )));
    }
    let images_dir = staging.join("images");
    fs::create_dir_all(&images_dir)?;
    let mut guard = StagingGuard::new(staging.clone());

    let mut visited_f = HashSet::new();
    let folders_tree = build_eagle_folder_tree(&visible_folders, None, &mut visited_f);
    let smart_folders_json: Vec<Value> = proj
        .smart_folders
        .iter()
        .map(|sf| {
            let conds: Value =
                serde_json::from_str(&sf.conditions_json).unwrap_or_else(|_| json!([]));
            json!({
                "id": sf.id,
                "name": sf.name,
                "icon": sf.icon,
                "iconColor": sf.icon_color,
                "description": sf.description,
                "conditions": conds,
                "modificationTime": sf.updated_at_ms,
                "children": [],
            })
        })
        .collect();
    let tag_groups_json: Vec<Value> = proj
        .tag_groups
        .iter()
        .map(|tg| {
            json!({
                "id": tg.id,
                "name": tg.name,
                "color": tg.color.clone().unwrap_or_default(),
                "description": tg.description.clone().unwrap_or_default(),
                "tags": tg.members_lower,
            })
        })
        .collect();

    let meta_doc = json!({
        "folders": folders_tree,
        "smartFolders": smart_folders_json,
        "quickAccess": [],
        "tagsGroups": tag_groups_json,
        "modificationTime": now_ms(),
        "applicationVersion": "4.0.0",
    });
    fs::write(
        staging.join("metadata.json"),
        serde_json::to_vec_pretty(&meta_doc)?,
    )?;

    let history_tags: Vec<&str> = proj
        .tags
        .iter()
        .filter(|t| t.in_history)
        .map(|t| t.name.as_str())
        .collect();
    let starred_tags: Vec<&str> = proj
        .tags
        .iter()
        .filter(|t| t.is_starred)
        .map(|t| t.name.as_str())
        .collect();
    fs::write(
        staging.join("tags.json"),
        serde_json::to_vec_pretty(&json!({
            "historyTags": history_tags,
            "starredTags": starred_tags,
        }))?,
    )?;

    let saved_filters_json: Vec<Value> = proj
        .saved_filters
        .iter()
        .map(|sf| {
            let rule: Value = serde_json::from_str(&sf.rule_json).unwrap_or_else(|_| json!({}));
            json!({
                "id": sf.id,
                "name": sf.name,
                "rule": rule,
            })
        })
        .collect();
    fs::write(
        staging.join("saved-filters.json"),
        serde_json::to_vec_pretty(&saved_filters_json)?,
    )?;

    let folders_by_asset = &proj.asset_folders;
    let tags_by_asset = &proj.asset_tags;
    let members_by_parent = store.load_all_asset_members_grouped()?;

    let mut exported_items = 0usize;
    let mut missing_files = 0usize;
    let mut total_bytes = 0u64;

    for asset in &proj.assets {
        if is_asset_excluded(&asset.id) {
            continue;
        }
        let info_dir = images_dir.join(format!("{}.info", asset.id));
        fs::create_dir_all(&info_dir)?;
        let safe_name = sanitize_filename_segment(&asset.name, &asset.id, 0);
        let asset_tags = tags_by_asset
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        let mut eff_ext = asset.ext.clone();
        let mut eff_size = asset.size_bytes;

        if asset.root_id == "virtual" {
            if let Ok(Some(payload)) = store.load_asset_payload(&asset.id) {
                let dm = store.load_asset_domain_meta(&asset.id).ok().flatten();
                let paths = trove_write::virtual_ops::materialize_payload_to_dir_with_stem(
                    &asset.name,
                    Some(&safe_name),
                    &asset.url,
                    &asset_tags,
                    &payload,
                    dm.as_ref().and_then(|m| m.code_lang.as_deref()),
                    &info_dir,
                )
                .map_err(|e| MigrationError::Io(std::io::Error::other(e.to_string())))?;
                let mut mat_bytes = 0u64;
                for p in &paths {
                    mat_bytes = mat_bytes
                        .saturating_add(fs::metadata(p).map(|m| m.len()).unwrap_or(0));
                }
                total_bytes = total_bytes.saturating_add(mat_bytes);
                if let Some(primary) = paths
                    .iter()
                    .find(|p| p.extension().and_then(|s| s.to_str()) == Some("webloc"))
                    .or_else(|| paths.first())
                {
                    if let Some(ext_s) = primary.extension().and_then(|s| s.to_str()) {
                        eff_ext = ext_s.to_string();
                    }
                    eff_size = fs::metadata(primary)
                        .map(|m| m.len() as i64)
                        .unwrap_or(mat_bytes as i64);
                }
            } else {
                missing_files += 1;
            }
        } else {
            let src_media = src_trovelib.join("media").join(&asset.rel_path);
            if src_media.exists() && !asset.ext.is_empty() {
                let dst_media = info_dir.join(format!("{safe_name}.{}", asset.ext));
                place_entry(&src_media, &dst_media, opts.file_mode)?;
                total_bytes =
                    total_bytes.saturating_add(fs::metadata(&dst_media).map(|m| m.len()).unwrap_or(0));
            } else if !asset.ext.is_empty() {
                missing_files += 1;
            }

            // Export non-primary companion members of Compound assets alongside the primary file
            if let Some(members) = members_by_parent.get(&asset.id) {
                for mem in members {
                    if mem.is_primary || mem.is_missing || mem.rel_path.trim().is_empty() {
                        continue;
                    }
                    let m_src = src_trovelib.join("media").join(&mem.rel_path);
                    if m_src.exists() {
                        let raw_stem = Path::new(&mem.rel_path)
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .unwrap_or("");
                        let stripped = raw_stem
                            .strip_prefix(&format!("{}__", asset.id))
                            .unwrap_or(raw_stem);
                        let m_stem = if !stripped.trim().is_empty() {
                            sanitize_filename_segment(
                                stripped,
                                &format!("{safe_name}_{}", mem.role),
                                120,
                            )
                        } else {
                            format!("{safe_name}_{}", mem.role)
                        };
                        let m_dst = unique_dest_file(&info_dir, &m_stem, &mem.ext);
                        if place_entry(&m_src, &m_dst, opts.file_mode).is_ok() {
                            total_bytes = total_bytes.saturating_add(
                                fs::metadata(&m_dst).map(|m| m.len()).unwrap_or(0),
                            );
                        }
                    }
                }
            }
        }

        if let Some(ref tr) = asset.thumb_rel_path {
            let src_thumb = src_trovelib.join(tr);
            if src_thumb.is_file() {
                let dst_thumb = info_dir.join(format!("{safe_name}_thumbnail.png"));
                write_valid_png_thumbnail(&src_thumb, &dst_thumb, opts.file_mode);
            }
        }

        let palettes: Value = asset
            .palettes_json
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_else(|| json!([]));
        let mut item_meta = Map::new();
        item_meta.insert("id".into(), json!(asset.id));
        item_meta.insert("name".into(), json!(safe_name));
        item_meta.insert("ext".into(), json!(eff_ext));
        item_meta.insert("size".into(), json!(eff_size));
        item_meta.insert("btime".into(), json!(asset.btime_ms));
        item_meta.insert("mtime".into(), json!(asset.mtime_ms));
        item_meta.insert("url".into(), json!(asset.url));
        item_meta.insert("annotation".into(), json!(asset.annotation));
        item_meta.insert("tags".into(), json!(asset_tags));
        item_meta.insert(
            "folders".into(),
            json!(folders_by_asset.get(asset.id.as_str()).cloned().unwrap_or_default()),
        );
        item_meta.insert("isDeleted".into(), json!(asset.is_deleted));
        if let Some(dt) = asset.deleted_at_ms {
            item_meta.insert("deletedTime".into(), json!(dt));
        }
        if asset.star > 0 {
            item_meta.insert("star".into(), json!(asset.star));
        }
        if let Some(w) = asset.width {
            item_meta.insert("width".into(), json!(w));
        }
        if let Some(h) = asset.height {
            item_meta.insert("height".into(), json!(h));
        }
        if let Some(d) = asset.duration_sec {
            item_meta.insert("duration".into(), json!(d));
        }
        item_meta.insert("palettes".into(), palettes);

        fs::write(
            info_dir.join("metadata.json"),
            serde_json::to_vec_pretty(&Value::Object(item_meta))?,
        )?;
        exported_items += 1;
    }

    fs::rename(&staging, dst_eagle_lib)?;
    guard.disarm();

    Ok(EagleExportReport {
        ok: true,
        dry_run: false,
        src_path: src_trovelib.to_string_lossy().into_owned(),
        dst_path: dst_eagle_lib.to_string_lossy().into_owned(),
        exported_items,
        folders_exported: visible_folders.len(),
        tags_exported: proj.tags.len(),
        smart_folders_exported: proj.smart_folders.len(),
        missing_files,
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn dir_export_writes_macos_webloc_and_preserves_multi_folder_memberships_in_manifest() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_dir_export_webloc_folders_{}_{nanos}",
            std::process::id()
        ));
        let src_lib = base.join("ExportSrc.trovelib");
        let dst_dir = base.join("PlainOut");

        let mut store = Store::create_managed(&src_lib, "ExportSrc").unwrap();
        store
            .create_folders_batch(
                &[
                    trove_store::FolderCreate {
                        id: "F_ROOT".into(),
                        parent_id: None,
                        name: "Travel".into(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: 0,
                        order_by: String::new(),
                        sort_increase: false,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: true,
                        blueprint_json: None,
                        extra_json: None,
                    },
                    trove_store::FolderCreate {
                        id: "F_CHILD".into(),
                        parent_id: Some("F_ROOT".into()),
                        name: "Tokyo".into(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: 1,
                        order_by: String::new(),
                        sort_increase: false,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: true,
                        blueprint_json: None,
                        extra_json: None,
                    },
                    trove_store::FolderCreate {
                        id: "F_BEST".into(),
                        parent_id: None,
                        name: "Portfolio".into(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: 2,
                        order_by: String::new(),
                        sort_increase: false,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: true,
                        blueprint_json: None,
                        extra_json: None,
                    },
                ],
                "setup folders",
            )
            .unwrap();

        // 1. Physical media asset in TWO folders (Travel/Tokyo AND Portfolio)
        let rel_img = "ab/IMG01__neon.png";
        let abs_img = src_lib.join("media").join(rel_img);
        fs::create_dir_all(abs_img.parent().unwrap()).unwrap();
        fs::write(&abs_img, b"\x89PNG\r\n\x1a\nDEMO").unwrap();
        store
            .upsert_assets_batch(
                &[trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: "IMG01".into(),
                        root_id: "managed".into(),
                        rel_path: rel_img.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "neon".into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(100.0),
                        height: Some(100.0),
                        size_bytes: 12,
                        duration_sec: None,
                        btime_ms: 1700000000000,
                        mtime_ms: 1700000000000,
                        file_mtime_ns: 0,
                        star: 5,
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: String::new(),
                        annotation: "shinjuku".into(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec!["F_CHILD".into(), "F_BEST".into()],
                    tags: vec!["night".into()],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "add multi-folder image",
            )
            .unwrap();

        // 2. Virtual web_bookmark asset with query `&` in URL and TWO folders
        let bm_url = "https://example.com/ref?mode=dark&lang=en";
        let (bm_id, _) = store
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    id: Some("BM01".into()),
                    payload_kind: "web_bookmark".into(),
                    name: "Design Ref".into(),
                    url: Some(bm_url.into()),
                    body_text: bm_url.into(),
                    annotation: Some("great layout".into()),
                    tags: vec!["bookmark".into()],
                    folder_ids: vec!["F_CHILD".into(), "F_BEST".into()],
                    star: Some(3),
                    ..Default::default()
                },
                "create bookmark",
            )
            .unwrap();
        assert_eq!(bm_id, "BM01");
        drop(store);

        let rep = export_trovelib_to_directory(&src_lib, &dst_dir, DirExportOptions::default())
            .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.exported_items, 2);

        // Verify trove-export-manifest.json preserves full multi-folder memberships
        let manifest_raw = fs::read_to_string(dst_dir.join("trove-export-manifest.json")).unwrap();
        let manifest: Value = serde_json::from_str(&manifest_raw).unwrap();
        assert_eq!(manifest["folders"].as_array().unwrap().len(), 3);

        let items = manifest["items"].as_array().unwrap();
        let img_item = items.iter().find(|i| i["id"] == "IMG01").unwrap();
        let img_folders: HashSet<&str> = img_item["folders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(img_folders, HashSet::from(["Travel/Tokyo", "Portfolio"]));
        let img_fids: HashSet<&str> = img_item["folderIds"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(img_fids, HashSet::from(["F_CHILD", "F_BEST"]));

        let bm_item = items.iter().find(|i| i["id"] == "BM01").unwrap();
        assert_eq!(bm_item["ext"], "webloc");
        let bm_rel = bm_item["exportedPath"].as_str().unwrap();
        assert!(bm_rel.ends_with("/Design Ref.webloc"), "unexpected path: {bm_rel}");
        let comp_rel = bm_item["companionUrlPath"].as_str().unwrap();
        assert!(comp_rel.ends_with("/Design Ref.url"), "unexpected companion url: {comp_rel}");
        let bm_folders: HashSet<&str> = bm_item["folders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(bm_folders, HashSet::from(["Travel/Tokyo", "Portfolio"]));
        let bm_fids: HashSet<&str> = bm_item["folderIds"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(bm_fids, HashSet::from(["F_CHILD", "F_BEST"]));

        // Verify macOS .webloc written with XML-escaped URL (plus companion .url)
        let webloc_path = dst_dir.join(bm_rel);
        let url_path = dst_dir.join(comp_rel);
        assert!(webloc_path.is_file(), "macOS .webloc must be written at {webloc_path:?}");
        assert!(url_path.is_file(), "companion .url should also be written at {url_path:?}");
        let webloc_xml = fs::read_to_string(&webloc_path).unwrap();
        assert!(webloc_xml.contains("<key>URL</key>"), "{webloc_xml}");
        assert!(
            webloc_xml.contains("<string>https://example.com/ref?mode=dark&amp;lang=en</string>"),
            "URL must be XML-escaped in .webloc: {webloc_xml}"
        );
        let url_txt = fs::read_to_string(&url_path).unwrap();
        assert!(url_txt.contains("URL=https://example.com/ref?mode=dark&lang=en"), "{url_txt}");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1a_export_trovelib_to_eagle_virtual_compound_and_png_thumb() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_eagle_wave1a_{}_{nanos}",
            std::process::id()
        ));
        let src_lib = base.join("Src.trovelib");
        let dst_eagle = base.join("Out.library");
        let mut store = Store::create_managed(&src_lib, "Wave1A").unwrap();

        // 1. Compound asset with a companion file and a non-PNG (BMP) thumbnail
        let rel_main = "ab/CMP01__scene.png";
        let abs_main = src_lib.join("media").join(rel_main);
        fs::create_dir_all(abs_main.parent().unwrap()).unwrap();
        fs::write(
            &abs_main,
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82",
        )
        .unwrap();

        let rel_comp = "ab/CMP01__material.mtl";
        let abs_comp = src_lib.join("media").join(rel_comp);
        fs::write(&abs_comp, b"newmtl steel\nKd 0.5 0.5 0.5\n").unwrap();

        // Valid 2x2 24-bit BMP stored as thumbnail so ImageIO converts it to real PNG
        let mut bmp = Vec::new();
        bmp.extend_from_slice(b"BM");
        let file_size: u32 = 54 + 16;
        bmp.extend_from_slice(&file_size.to_le_bytes());
        bmp.extend_from_slice(&0u32.to_le_bytes());
        bmp.extend_from_slice(&54u32.to_le_bytes());
        bmp.extend_from_slice(&40u32.to_le_bytes());
        bmp.extend_from_slice(&2i32.to_le_bytes());
        bmp.extend_from_slice(&2i32.to_le_bytes());
        bmp.extend_from_slice(&1u16.to_le_bytes());
        bmp.extend_from_slice(&24u16.to_le_bytes());
        bmp.extend_from_slice(&[0u8; 24]);
        // 2 rows of 2 pixels (6 bytes + 2 bytes padding each)
        bmp.extend_from_slice(&[255, 0, 0, 0, 255, 0, 0, 0]);
        bmp.extend_from_slice(&[0, 0, 255, 255, 255, 255, 0, 0]);
        let thumb_rel = "thumbs/cmp01.bmp";
        let thumb_abs = src_lib.join("attachments").join(thumb_rel);
        fs::create_dir_all(thumb_abs.parent().unwrap()).unwrap();
        fs::write(&thumb_abs, &bmp).unwrap();

        store
            .upsert_assets_batch(
                &[trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: "CMP01".into(),
                        root_id: "managed".into(),
                        rel_path: rel_main.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "scene".into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(1.0),
                        height: Some(1.0),
                        size_bytes: 67,
                        duration_sec: None,
                        btime_ms: 1700000000000,
                        mtime_ms: 1700000000000,
                        file_mtime_ns: 0,
                        star: 4,
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: String::new(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: Some(format!("attachments/{thumb_rel}")),
                        thumb_max_dim: 2,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec![],
                    tags: vec!["3d".into()],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "add compound asset",
            )
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, ext, size_bytes) VALUES ('MEM1', 'CMP01', 'managed', ?1, 'companion', 0, 1, 'mtl', 28)",
                [rel_comp],
            )
            .unwrap();

        // 2. Virtual note asset (must materialize into .info/ instead of empty ghost dir)
        store
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    id: Some("VNOTE1".into()),
                    payload_kind: "markdown_note".into(),
                    name: "Design Note".into(),
                    body_text: "# Hello Eagle\nMaterialized body".into(),
                    ..Default::default()
                },
                "create virtual note",
            )
            .unwrap();
        drop(store);

        let rep = export_trovelib_to_eagle(&src_lib, &dst_eagle, EagleExportOptions::default())
            .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.exported_items, 2);

        // Compound main + companion + valid PNG thumbnail
        let cmp_dir = dst_eagle.join("images").join("CMP01.info");
        assert!(cmp_dir.join("scene.png").is_file());
        assert!(
            cmp_dir.join("material.mtl").is_file(),
            "compound companion must be exported into .info/"
        );
        let thumb_out = cmp_dir.join("scene_thumbnail.png");
        assert!(thumb_out.is_file(), "converted PNG thumbnail must exist");
        let thumb_bytes = fs::read(&thumb_out).unwrap();
        assert!(
            thumb_bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
            "thumbnail must have valid PNG magic bytes"
        );

        // Virtual asset materialized (not an empty ghost .info/ directory)
        let v_dir = dst_eagle.join("images").join("VNOTE1.info");
        assert!(v_dir.join("metadata.json").is_file());
        assert!(
            v_dir.join("Design Note.md").is_file(),
            "virtual note must materialize into Design Note.md"
        );
        let v_meta: Value =
            serde_json::from_str(&fs::read_to_string(v_dir.join("metadata.json")).unwrap())
                .unwrap();
        assert_eq!(v_meta["ext"], "md");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p1_6_multi_root_inplace_colliding_rel_paths_convert_cleanly() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_p1_6_multiroot_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&base).unwrap();
        let root_a = base.join("RootA");
        let root_b = base.join("RootB");
        let state = base.join("state");
        fs::create_dir_all(&root_a).unwrap();
        fs::create_dir_all(&root_b).unwrap();

        // Identical relative paths in two distinct roots (both primary & compound companion!)
        fs::write(root_a.join("IMG_0001.jpg"), b"\xFF\xD8\xFF\xD9AAA").unwrap();
        fs::write(root_a.join("IMG_0001.cr3"), b"RAW_A").unwrap();
        fs::write(root_b.join("IMG_0001.jpg"), b"\xFF\xD8\xFF\xD9BBB").unwrap();
        fs::write(root_b.join("IMG_0001.cr3"), b"RAW_B").unwrap();

        let mut ip = Store::open_inplace_in_state_dir(
            &root_a,
            &state,
            &trove_store::InPlaceOpenOptions::default(),
        )
        .unwrap();
        ip.add_in_place_root(&root_b, Some("RootB"), None, None).unwrap();
        ip.reconcile_paths(&[], true).unwrap();
        let proj = ip.load_projection().unwrap();
        assert!(proj.assets.len() >= 2, "both roots must be indexed");
        drop(ip);

        let dst_lib = base.join("MergedMultiRoot.trovelib");
        let rep = migrate_inplace_to_trovelib(
            &root_a,
            &dst_lib,
            Some(&state),
            MigrationOptions::default(),
        )
        .expect("multi-root convert with colliding rel_paths must succeed without UNIQUE failure");
        assert!(rep.ok);
        assert!(rep.verification.verified_ok);

        let opened = Store::open_managed(&dst_lib).unwrap();
        let proj2 = opened.load_projection().unwrap();
        assert_eq!(proj2.assets.len(), proj.assets.len());
        let hc = opened.health_check().unwrap();
        assert_eq!(hc.orphan_media_count, 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_lossless_dir_export_preserves_seq_font_names_hierarchical_xmp_and_inplace_eagle() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_w2_direxp20_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&base).unwrap();

        // --- Part 1: Managed `.trovelib` with sequence, font family, revision member, nested folders, & tag hierarchy ---
        let lib_dir = base.join("Studio.trovelib");
        let mut st = Store::create_managed(&lib_dir, "Studio").unwrap();
        st.conn()
            .execute(
                "INSERT INTO folders (id, name, parent_id, sort_order, created_at_ms, updated_at_ms)
                 VALUES ('F_CLIENT', 'Client', NULL, 0, 1000, 1000),
                        ('F_BRAND', 'Brand', 'F_CLIENT', 0, 1000, 1000)",
                [],
            )
            .unwrap();
        // Hierarchical tags: Design -> UI -> Icons
        st.conn()
            .execute(
                "INSERT INTO tag_parents (child_lower, parent_canonical)
                 VALUES ('ui', 'Design'), ('icons', 'UI')",
                [],
            )
            .unwrap();

        let png_1x1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
        let write_media = |rel: &str, bytes: &[u8]| {
            let p = lib_dir.join("media").join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, bytes).unwrap();
        };
        write_media("s1/SEQ1__shot_0001.png", png_1x1);
        write_media("s2/SEQ2__shot_0002.png", png_1x1);
        write_media("s3/SEQ3__shot_0003.png", png_1x1);
        write_media("s1/SEQ1__rev1__shot_0001.png", b"internal-revision-must-not-leak");
        write_media("f1/FNT1__Inter-Regular.ttf", b"OTTO-regular");
        write_media("f2/FNT2__Inter-Bold.ttf", b"OTTO-bold");

        let mk_row = |id: &str, rel: &str, name: &str, ext: &str, sz: i64| trove_store::AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: rel.into(),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.into(),
            ext: ext.into(),
            mime: None,
            width: Some(1.0),
            height: Some(1.0),
            size_bytes: sz,
            duration_sec: None,
            btime_ms: 1000,
            mtime_ms: 1000,
            file_mtime_ns: 0,
            star: 4,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: "hero asset".into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        };
        st.upsert_assets_batch(
            &[
                trove_store::AssetUpsert {
                    asset: mk_row("SEQ1", "s1/SEQ1__shot_0001.png", "shot_0001", "png", png_1x1.len() as i64),
                    folder_ids: vec!["F_BRAND".into()],
                    tags: vec!["Icons".into()],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                },
                trove_store::AssetUpsert {
                    asset: mk_row("FNT1", "f1/FNT1__Inter-Regular.ttf", "Inter-Regular", "ttf", 12),
                    folder_ids: vec!["F_BRAND".into()],
                    tags: vec![],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                },
            ],
            "seed managed compounds",
        )
        .unwrap();

        // Populate compound members (sequence frames, font weights, and an internal revision member)
        st.conn()
            .execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, frame_index, ext, size_bytes, is_missing)
                 VALUES
                   ('m_s1', 'SEQ1', 'managed', 's1/SEQ1__shot_0001.png', 'frame', 1, 0, 1, 'png', 67, 0),
                   ('m_s2', 'SEQ1', 'managed', 's2/SEQ2__shot_0002.png', 'frame', 0, 1, 2, 'png', 67, 0),
                   ('m_s3', 'SEQ1', 'managed', 's3/SEQ3__shot_0003.png', 'frame', 0, 2, 3, 'png', 67, 0),
                   ('m_rev', 'SEQ1', 'managed', 's1/SEQ1__rev1__shot_0001.png', 'revision', 0, 99, 1, 'png', 31, 0),
                   ('m_f1', 'FNT1', 'managed', 'f1/FNT1__Inter-Regular.ttf', 'font_weight', 1, 0, NULL, 'ttf', 12, 0),
                   ('m_f2', 'FNT1', 'managed', 'f2/FNT2__Inter-Bold.ttf', 'font_weight', 0, 1, NULL, 'ttf', 9, 0)",
                [],
            )
            .unwrap();
        drop(st);

        let managed_out = base.join("ExportManaged");
        let rep_m = export_library_to_directory(&lib_dir, &managed_out, DirExportOptions::default(), None)
            .unwrap();
        assert_eq!(rep_m.exported_items, 2);
        let brand_dir = managed_out.join("Client").join("Brand");
        // Sequence frame numbers preserved!
        assert!(brand_dir.join("shot_0001.png").is_file());
        assert!(brand_dir.join("shot_0002.png").is_file());
        assert!(brand_dir.join("shot_0003.png").is_file());
        // Font weight filenames preserved!
        assert!(brand_dir.join("Inter-Regular.ttf").is_file());
        assert!(brand_dir.join("Inter-Bold.ttf").is_file());
        // Internal `revision` member MUST NOT leak into exported directory!
        let leaked_rev = fs::read_dir(&brand_dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .any(|e| e.file_name().to_string_lossy().contains("rev1"));
        assert!(!leaked_rev, "internal revision snapshot must not leak into directory export");
        // XMP sidecar contains `lr:hierarchicalSubject` with folder path & tag_parents hierarchy!
        let xmp_txt = fs::read_to_string(brand_dir.join("shot_0001.xmp")).unwrap();
        assert!(
            xmp_txt.contains("lr:hierarchicalSubject"),
            "XMP must include lr:hierarchicalSubject: {xmp_txt}"
        );
        assert!(
            xmp_txt.contains("Client|Brand"),
            "XMP hierarchicalSubject must include folder path: {xmp_txt}"
        );
        assert!(
            xmp_txt.contains("Design|UI|Icons"),
            "XMP hierarchicalSubject must include tag_parents chain: {xmp_txt}"
        );

        // --- Part 2: Direct directory export from In-Place library (zero disk pollution!) ---
        let ip_root = base.join("InPlacePhotos");
        let state_dir = base.join("state");
        fs::create_dir_all(ip_root.join("Trips")).unwrap();
        fs::create_dir_all(&state_dir).unwrap();
        fs::write(ip_root.join("Trips").join("kyoto.png"), png_1x1).unwrap();
        let ip = Store::open_inplace_in_state_dir(
            &ip_root,
            &state_dir,
            &trove_store::InPlaceOpenOptions {
                initial_scan: Some(true),
                ..Default::default()
            },
        )
        .unwrap();
        drop(ip);

        let ip_out = base.join("ExportInPlace");
        let rep_ip = export_library_to_directory(
            &ip_root,
            &ip_out,
            DirExportOptions::default(),
            Some(&state_dir),
        )
        .unwrap();
        assert_eq!(rep_ip.exported_items, 1);
        assert!(ip_out.join("trove-export-manifest.json").is_file());
        // Verify ZERO private files created inside In-Place root!
        assert_eq!(fs::read_dir(&ip_root).unwrap().count(), 1);
        assert_eq!(fs::read_dir(ip_root.join("Trips")).unwrap().count(), 1);

        // --- Part 3: Direct directory export from Eagle `.library` ---
        let eagle_lib = base.join("Legacy.library");
        let rep_e = export_trovelib_to_eagle(&lib_dir, &eagle_lib, EagleExportOptions::default()).unwrap();
        assert_eq!(rep_e.exported_items, 2);
        let eagle_dir_out = base.join("ExportFromEagle");
        let rep_ed = export_library_to_directory(
            &eagle_lib,
            &eagle_dir_out,
            DirExportOptions::default(),
            None,
        )
        .unwrap();
        assert_eq!(rep_ed.exported_items, 2);
        assert!(eagle_dir_out.join("Client").join("Brand").join("shot_0001.png").is_file());
        assert!(eagle_dir_out.join("Client").join("Brand").join("shot_0001.xmp").is_file());
        assert!(eagle_dir_out.join("trove-export-manifest.json").is_file());

        let _ = fs::remove_dir_all(&base);
    }
}
