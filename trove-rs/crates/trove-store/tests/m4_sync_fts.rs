//! Integration tests for M4 cloud sync, FTS5 trigram search, schema v2/v3/v4 migrations,
//! compound reconciliation, conflict merge/resolve, XMP sidecar guards, and snapshot restore.

use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use trove_store::*;
use std::time::{SystemTime, UNIX_EPOCH};

fn tmp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let d = std::env::temp_dir().join(format!("trove_m4_store_{tag}_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn cloud_path_heuristics_detect_icloud_syncthing_dropbox_onedrive() {
    let base = tmp_dir("cloud_heur");
    assert!(!is_cloud_synced_path(&base));

    // Ancestor `.stfolder` (Syncthing)
    let st_root = base.join("SyncRoot");
    let nested = st_root.join("Sub/MyLib.trovelib");
    fs::create_dir_all(&nested).unwrap();
    fs::create_dir_all(st_root.join(".stfolder")).unwrap();
    assert!(is_cloud_synced_path(&nested));

    // Virtual paths for iCloud Drive / Dropbox / OneDrive
    assert!(is_cloud_synced_path(Path::new(
        "/Users/alice/Library/Mobile Documents/com~apple~CloudDocs/Assets.trovelib"
    )));
    assert!(is_cloud_synced_path(Path::new(
        "/Users/alice/Library/CloudStorage/Dropbox/Design.trovelib"
    )));
    assert!(is_cloud_synced_path(Path::new(
        "/Users/alice/Dropbox/Studio.trovelib"
    )));
    assert!(is_cloud_synced_path(Path::new(
        "/Users/alice/OneDrive - Acme/Ref.trovelib"
    )));
    assert!(!is_cloud_synced_path(Path::new("/Users/alice/Pictures/Local.trovelib")));

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn sync_safe_mode_and_conflict_readonly_protection() {
    let base = tmp_dir("sync_safe");
    let lib_dir = base.join("Studio.trovelib");
    let mut st = Store::create_managed(&lib_dir, "Studio").unwrap();
    assert!(!st.is_sync_safe_mode());
    assert!(!st.has_sync_conflict());
    assert!(st.is_writable());

    // Switch ON Sync-Safe Mode: DELETE journal, no residual -wal, fullfsync=OFF
    st.set_sync_safe_mode(true).unwrap();
    assert!(st.is_sync_safe_mode());
    let jm: String = st
        .conn()
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .unwrap();
    assert_eq!(jm.to_ascii_lowercase(), "delete");
    let ff: i64 = st
        .conn()
        .query_row("PRAGMA fullfsync", [], |r| r.get(0))
        .unwrap();
    assert_eq!(ff, 0);
    assert!(!lib_dir.join("catalog.sqlite-wal").exists());

    // Toggle OFF back to WAL
    st.set_sync_safe_mode(false).unwrap();
    assert!(!st.is_sync_safe_mode());
    let jm2: String = st
        .conn()
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .unwrap();
    assert_eq!(jm2.to_ascii_lowercase(), "wal");

    // Re-enable Sync-Safe before dropping and simulate Syncthing/Dropbox conflict copy
    st.set_sync_safe_mode(true).unwrap();
    drop(st);

    fs::write(lib_dir.join("catalog.sqlite.sync-conflict-20261130-120000"), b"dup").unwrap();
    fs::write(lib_dir.join("catalog (Alice's conflicted copy).sqlite"), b"dup2").unwrap();
    fs::write(lib_dir.join("data.sqlite-conflict-1"), b"dup3").unwrap();

    let probed = probe_library(&lib_dir, None);
    assert!(probed.has_sync_conflict);
    assert!(!probed.writable);
    assert_eq!(probed.conflict_files.len(), 3);
    assert_eq!(probed.sync_safe_mode, Some(true));

    let mut st2 = Store::open_managed(&lib_dir).unwrap();
    assert!(st2.has_sync_conflict());
    assert!(!st2.is_writable());
    assert_eq!(st2.sync_conflict_files().len(), 3);
    // Every mutating operation MUST be refused with StoreError::Conflict
    assert!(matches!(
        st2.set_sync_safe_mode(false),
        Err(StoreError::Conflict(_))
    ));
    assert!(matches!(
        st2.set_xmp_mode(XmpMode::ReadWrite),
        Err(StoreError::Conflict(_))
    ));
    assert!(matches!(
        st2.ensure_fts_index(),
        Err(StoreError::Conflict(_))
    ));
    // Integrity check passes (0 corruption)
    let integrity: String = st2
        .conn()
        .query_row("PRAGMA integrity_check", [], |r| r.get(0))
        .unwrap();
    assert_eq!(integrity, "ok");

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn fts5_on_demand_and_short_term_fallback_invariant() {
    let base = tmp_dir("fts5");
    let lib_dir = base.join("FtsLib.trovelib");
    let mut st = Store::create_managed(&lib_dir, "FtsLib").unwrap();
    // Small library must NOT auto-create fts_assets
    assert!(!st.has_fts_index());
    assert!(!st.maybe_ensure_fts_index().unwrap());
    assert!(!st.has_fts_index());

    let up = AssetUpsert {
        asset: AssetRow {
            id: "A_CN1".into(),
            root_id: "managed".into(),
            rel_path: "00/A_CN1__design.png".into(),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: "界面设计稿_cyberpunk".into(),
            ext: "png".into(),
            mime: Some("image/png".into()),
            width: Some(800.0),
            height: Some(600.0),
            size_bytes: 1024,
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
            annotation: "赛博朋克霓虹参考".into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: vec![],
        tags: vec!["设计".into(), "poster".into()],
        shadow_tags: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: vec![],
    };
    st.upsert_assets_batch(&[up], "seed").unwrap();

    // Explicit ensure_fts_index builds fts_assets
    assert!(st.ensure_fts_index().unwrap());
    assert!(st.has_fts_index());
    assert!(!st.ensure_fts_index().unwrap());

    // >= 3 char ASCII and CJK terms hit via FTS5
    let hits_en = st.fts_search_ids(&["cyberpunk"]).unwrap().unwrap();
    assert_eq!(hits_en, vec!["A_CN1"]);
    let hits_cn3 = st.fts_search_ids(&["赛博朋"]).unwrap().unwrap();
    assert_eq!(hits_cn3, vec!["A_CN1"]);

    // HARD IRON RULE: < 3 char CJK ("设计") MUST return None so caller falls back to Rust memory!
    assert!(st.fts_search_ids(&["设计"]).unwrap().is_none());
    assert!(st.fts_search_ids(&["ui"]).unwrap().is_none());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v080_schema_v1_to_v2_hot_backup_undo_prune_conflict_merge_and_multiroot() {
    let base = std::env::temp_dir().join(format!(
        "trove_store_v080_{}_{}",
        std::process::id(),
        now_ms()
    ));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();

    // 1. Construct a genuine Schema v1 SQLite database and verify v1 -> v2 upgrade creates VACUUM INTO backup
    let v1_db = base.join("legacy_v1.sqlite");
    let backup_dir = base.join("backups");
    {
        let conn = Connection::open(&v1_db).unwrap();
        apply_connection_pragmas(&conn).unwrap();
        conn.execute_batch(SCHEMA_V1_DDL).unwrap();
        conn.execute_batch("PRAGMA user_version = 1;").unwrap();
        conn.execute(
            "INSERT INTO library_meta (key, value) VALUES ('library_id', 'trv_test_v1')",
            [],
        )
        .unwrap();
        let bkp = init_or_validate_schema_with_backup(&conn, Some(&v1_db), Some(&backup_dir))
            .unwrap()
            .expect("v1->v2 migration MUST create automatic VACUUM INTO backup");
        assert!(bkp.is_file(), "hot backup file must exist");
        let uv: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
        assert_eq!(uv, SCHEMA_VERSION);
        // Backup itself remains intact at v1
        let bconn = Connection::open(&bkp).unwrap();
        let buv: i32 = bconn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
        assert_eq!(buv, 1);
        // Verify v2 tables exist
        for tbl in [
            "asset_quality",
            "asset_ai_enrichment",
            "video_keyframes",
            "dup_ignore_pairs",
            "audio_waveforms",
            "workflow_kv",
        ] {
            let exists: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
                    params![tbl],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(exists, 1, "missing v2 table {tbl}");
        }
        // Reject future schema version cleanly
        conn.execute_batch("PRAGMA user_version = 99;").unwrap();
        assert!(matches!(
            init_or_validate_schema_with_backup(&conn, Some(&v1_db), Some(&backup_dir)),
            Err(StoreError::UnsupportedSchemaVersion(99))
        ));
    }

    // 2. Managed library: undo_log pruning cap, health_check, compact, v2 workflow sections
    let lib_dir = base.join("Demo.trovelib");
    let mut st = Store::create_managed(&lib_dir, "Demo").unwrap();
    // Configure tiny step cap (3) to test pruning deterministically
    st.conn()
        .execute(
            "INSERT OR REPLACE INTO library_meta (key, value) VALUES ('undo_max_steps', '3')",
            [],
        )
        .unwrap();
    for i in 0..6 {
        let aid = format!("A{i}");
        let up = AssetUpsert {
            asset: AssetRow {
                id: aid.clone(),
                root_id: "managed".into(),
                rel_path: format!("00/{aid}__pic.png"),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: Some(vec![i as u8; 32]),
                name: format!("Pic {i}"),
                ext: "png".into(),
                mime: Some("image/png".into()),
                width: Some(100.0),
                height: Some(100.0),
                size_bytes: 512,
                duration_sec: None,
                btime_ms: 1000 + i as i64,
                mtime_ms: 1000 + i as i64,
                file_mtime_ns: 0,
                star: 3,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: String::new(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        st.upsert_assets_batch(&[up], &format!("add {i}")).unwrap();
    }
    let undo_cnt: i64 = st
        .conn()
        .query_row("SELECT COUNT(*) FROM undo_log", [], |r| r.get(0))
        .unwrap();
    assert!(undo_cnt <= 3, "undo_log must be pruned to cap=3, got {undo_cnt}");
    assert!(st.find_asset_id_by_sha256(&[2u8; 32]).unwrap().is_some());

    // v2 workflow mutations & getters
    st.workflow_mutate_json("shelf.set", r#"{"items":["A0","A1"]}"#).unwrap();
    st.workflow_mutate_json(
        "video_bookmarks.set",
        r#"{"assetId":"A0","bookmarks":[{"id":"bm1","ts":1.5,"endTs":4.25,"endTimestampSeconds":4.25,"label":"Intro","note":"opening beat","color":"amber"}]}"#,
    )
    .unwrap();
    st.workflow_mutate_json("dup_ignore.add", r#"{"assetA":"A0","assetB":"A1"}"#).unwrap();
    st.workflow_mutate_json("asset.set_rotation", r#"{"assetId":"A0","rotationDeg":90}"#).unwrap();
    st.workflow_mutate_json("asset.set_focal", r#"{"assetId":"A0","focalX":0.25,"focalY":0.75}"#).unwrap();
    let all_wf = st.workflow_get_json("all").unwrap();
    assert_eq!(all_wf["shelf"]["default"][0], "A0");
    assert_eq!(all_wf["videoBookmarks"]["A0"][0]["label"], "Intro");
    assert_eq!(all_wf["videoBookmarks"]["A0"][0]["endTs"], 4.25);
    assert_eq!(all_wf["videoBookmarks"]["A0"][0]["endTimestampSeconds"], 4.25);
    assert_eq!(all_wf["videoBookmarks"]["A0"][0]["note"], "opening beat");
    assert_eq!(all_wf["videoBookmarks"]["A0"][0]["color"], "amber");
    let loaded_bm = st.load_all_video_bookmarks().unwrap();
    assert_eq!(loaded_bm["A0"][0]["endTs"], 4.25);
    assert_eq!(loaded_bm["A0"][0]["note"], "opening beat");
    assert_eq!(loaded_bm["A0"][0]["color"], "amber");
    assert_eq!(all_wf["dupIgnorePairs"].as_array().unwrap().len(), 1);
    assert_eq!(all_wf["assetRotations"]["A0"], 90);
    assert_eq!(all_wf["assetFocals"]["A0"]["x"], 0.25);

    let hc = st.health_check().unwrap();
    assert!(hc.ok);
    assert_eq!(hc.schema_version, SCHEMA_VERSION);
    let cmp = st.compact().unwrap();
    assert!(cmp.after_bytes > 0);
    drop(st);

    // 3. Recursive cloud conflict scan (iCloud + OneDrive + Google Drive + nested media) + 3-way semantic merge
    let conflict_copy = lib_dir.join("catalog 2.sqlite");
    fs::copy(lib_dir.join("catalog.sqlite"), &conflict_copy).unwrap();
    // Modify conflict DB with newer star on A0 and brand-new asset A_NEW
    {
        let future_ms = now_ms() + 60_000;
        let cconn = Connection::open(&conflict_copy).unwrap();
        cconn
            .execute(
                "UPDATE assets SET star = 5, mtime_ms = ?1 WHERE id = 'A0'",
                params![future_ms],
            )
            .unwrap();
        cconn
            .execute(
                "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star, triage)
                 VALUES ('A_NEW', 'managed', 'ff/A_NEW__extra.png', 'Extra', 'png', 100, 5000, 5000, 4, 1)",
                [],
            )
            .unwrap();
    }
    fs::create_dir_all(lib_dir.join("media/aa")).unwrap();
    fs::write(lib_dir.join("media/aa/pic.sync-conflict-20260101.png"), b"x").unwrap();
    let detected = scan_sync_conflict_files(&lib_dir);
    assert!(detected.iter().any(|f| f == "catalog 2.sqlite"));
    assert!(detected.iter().any(|f| f == "media/aa/pic.sync-conflict-20260101.png"));

    let inspect = Store::inspect_sync_conflicts(&lib_dir).unwrap();
    assert!(inspect.has_conflict);
    assert_eq!(inspect.sqlite_diffs.len(), 1);
    assert_eq!(inspect.sqlite_diffs[0].only_in_conflict, 1);
    assert_eq!(inspect.sqlite_diffs[0].newer_in_conflict, 1);

    let resolved = Store::resolve_sync_conflicts(
        &lib_dir,
        "merge_latest",
        None,
        Some(&base.join("conflict-archive")),
    )
    .unwrap();
    assert!(resolved.remaining_conflicts.is_empty());
    assert_eq!(resolved.merged_inserted, 1);
    assert_eq!(resolved.merged_updated, 1);
    let reopened = Store::open_managed(&lib_dir).unwrap();
    assert!(reopened.is_writable());
    let a0_star: i64 = reopened
        .conn()
        .query_row("SELECT star FROM assets WHERE id = 'A0'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(a0_star, 5);
    assert_eq!(reopened.asset_count().unwrap(), 7);
    drop(reopened);

    // 4. Multi-root In-Place + lock-free two-phase reconcile
    let r1 = base.join("root1");
    let r2 = base.join("root2");
    let state_dir = base.join("state");
    fs::create_dir_all(&r1).unwrap();
    fs::create_dir_all(&r2).unwrap();
    fs::write(r1.join("one.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();
    fs::write(r2.join("two.glb"), b"glTF\x02\x00\x00\x00").unwrap();

    let mut ip = Store::open_inplace_in_state_dir(&r1, &state_dir, &InPlaceOpenOptions::default()).unwrap();
    ip.add_in_place_root(&r2, Some("Root 2"), None, None).unwrap();
    let plan = reconcile_prepare_lockfree(
        ip.db_path(),
        ip.root_dir(),
        ip.name(),
        &[],
        true,
        basic_file_probe,
    )
    .unwrap();
    let rep = ip.reconcile_commit_plan(plan).unwrap();
    assert_eq!(rep.added, 2, "must index assets across BOTH mounted in-place roots");
    assert_eq!(ip.asset_count().unwrap(), 2);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn icloud_suspend_resume_auto_sync_safe_device_writer_and_full_v2_conflict_merge() {
    let base = tmp_dir("icloud_full");

    // 1. Auto Sync-Safe on iCloud Drive path (`Library/Mobile Documents/com~apple~CloudDocs/...`) + explicit opt-out
    let icloud_root = base
        .join("Library")
        .join("Mobile Documents")
        .join("com~apple~CloudDocs")
        .join("Trove");
    fs::create_dir_all(&icloud_root).unwrap();
    assert_eq!(cloud_provider_for_path(&icloud_root), Some("icloud"));
    let auto_lib = icloud_root.join("AutoSync.trovelib");
    let st_auto = Store::create_managed(&auto_lib, "AutoSync").unwrap();
    assert!(st_auto.is_sync_safe_mode());
    let jm: String = st_auto
        .conn()
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .unwrap();
    assert_eq!(jm.to_ascii_lowercase(), "delete");
    assert!(!auto_lib.join("catalog.sqlite-wal").exists());
    drop(st_auto);

    let optout_lib = icloud_root.join("OptOut.trovelib");
    let st_optout = Store::create_managed_with_options(&optout_lib, "OptOut", Some(false)).unwrap();
    assert!(!st_optout.is_sync_safe_mode());
    drop(st_optout);

    // 2. Suspend / Resume, suspended write guard, inode & data_version external change detection, last_writer_*
    let lib_dir = base.join("SyncLife.trovelib");
    let mut st = Store::create_managed(&lib_dir, "SyncLife").unwrap();
    st.set_sync_safe_mode(true).unwrap();

    // Register device info in memory: zero DB write yet!
    st.set_device_info(Some("dev-mac-a".into()), Some("Rain-MacBook".into()));
    assert_eq!(st.last_writer_info(), (None, None, None));

    // Actual write mutation persists last_writer_* in library_meta
    let seed_asset = AssetUpsert {
        asset: AssetRow {
            id: "A1".into(),
            root_id: "managed".into(),
            rel_path: "00/A1__hero.png".into(),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: "Hero".into(),
            ext: "png".into(),
            mime: Some("image/png".into()),
            width: Some(800.0),
            height: Some(600.0),
            size_bytes: 2048,
            duration_sec: None,
            btime_ms: 1000,
            mtime_ms: 1000,
            file_mtime_ns: 0,
            star: 2,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: "https://old.example".into(),
            annotation: "initial".into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: vec![],
        tags: vec!["Alpha".into()],
        shadow_tags: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: vec![],
    };
    st.upsert_assets_batch(&[seed_asset], "seed").unwrap();
    let (lw_dev, lw_host, lw_ts) = st.last_writer_info();
    assert_eq!(lw_dev.as_deref(), Some("dev-mac-a"));
    assert_eq!(lw_host.as_deref(), Some("Rain-MacBook"));
    assert!(lw_ts.is_some());

    // No external change after our own local write
    let chk0 = st.check_external_change().unwrap();
    assert!(!chk0.changed);

    // Suspend -> mutations refused while suspended -> resume with no change -> unchanged!
    let snap = st.suspend().unwrap();
    assert!(st.is_suspended());
    assert!(!st.is_writable());
    assert!(snap.ino.is_some());
    assert!(matches!(
        st.set_sync_safe_mode(false),
        Err(StoreError::Conflict(_))
    ));
    let res_noop = st.resume().unwrap();
    assert!(res_noop.resumed);
    assert!(!res_noop.inode_changed);
    assert!(!res_noop.data_version_changed);
    assert!(st.is_writable());

    // Suspend -> external in-place SQLite UPDATE -> resume detects data_version_changed!
    st.suspend().unwrap();
    {
        let ext_conn = Connection::open(lib_dir.join("catalog.sqlite")).unwrap();
        ext_conn
            .execute("UPDATE assets SET star = 4 WHERE id = 'A1'", [])
            .unwrap();
    }
    let res_upd = st.resume().unwrap();
    assert!(res_upd.resumed);
    assert!(!res_upd.inode_changed);
    assert!(res_upd.data_version_changed);

    // Suspend -> external atomic file replacement (new inode) -> resume detects inode_changed!
    st.suspend().unwrap();
    {
        let replacement = lib_dir.join(".tmp_replace.sqlite");
        fs::copy(lib_dir.join("catalog.sqlite"), &replacement).unwrap();
        fs::rename(&replacement, lib_dir.join("catalog.sqlite")).unwrap();
    }
    let res_ino = st.resume().unwrap();
    assert!(res_ino.resumed);
    assert!(res_ino.inode_changed);

    // Enable FTS5 on primary before conflict merge test
    st.ensure_fts_index().unwrap();
    drop(st);

    // 3. Extended conflict detection: WAL/SHM conflicts + numbered media conflicts (with vs without sibling!)
    assert!(is_cloud_conflict_filename("catalog 2.sqlite-wal", 0));
    assert!(is_cloud_conflict_filename("catalog 2.sqlite-shm", 0));
    assert!(!is_cloud_conflict_filename("catalog.sqlite-wal", 0));
    assert!(!is_cloud_conflict_filename("catalog.sqlite-shm", 0));

    fs::create_dir_all(lib_dir.join("media/00")).unwrap();
    fs::write(lib_dir.join("media/00/A1__hero.png"), b"orig").unwrap();
    fs::write(lib_dir.join("media/00/A1__hero 2.png"), b"dup").unwrap(); // genuine sibling conflict
    fs::write(lib_dir.join("media/00/B9__Design 2.png"), b"user").unwrap(); // NO sibling -> NOT a conflict!
    fs::write(lib_dir.join("catalog 2.sqlite-wal"), b"wal").unwrap();
    let det = scan_sync_conflict_files(&lib_dir);
    assert!(det.iter().any(|f| f == "catalog 2.sqlite-wal"));
    assert!(det.iter().any(|f| f == "media/00/A1__hero 2.png"));
    assert!(!det.iter().any(|f| f.contains("B9__Design 2.png")));

    // 4. External NSFileVersion staged conflict DB + full Schema v2 `merge_latest` + FTS rebuild
    let staged_dir = base.join("staged_versions");
    fs::create_dir_all(&staged_dir).unwrap();
    let staged_conflict_db = staged_dir.join("nsfileversion_v2.sqlite");
    fs::copy(lib_dir.join("catalog.sqlite"), &staged_conflict_db).unwrap();
    {
        let cconn = Connection::open(&staged_conflict_db).unwrap();
        let future = now_ms() + 120_000;
        // Update A1 with v1 + v2 columns
        cconn
            .execute(
                "UPDATE assets SET star = 5, url = 'https://merged.example', ai_privacy = 2, \
                 extra_json = '{\"src\":\"macB\"}', rotation_deg = 90, focal_x = 0.3, focal_y = 0.7, \
                 media_flags = 7, color_profile = 'Display P3', mtime_ms = ?1 WHERE id = 'A1'",
                params![future],
            )
            .unwrap();
        // Insert brand-new asset A2, folder F1, smart_folder SF1, tag_group TG1, saved_filter SVF1,
        // stack ST1, moodboard MB1, person P1, EXIF, AI meta, OCR, workflow_kv, asset_quality, tag 'Beta'
        cconn
            .execute(
                "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star, triage, url, rotation_deg) \
                 VALUES ('A2', 'managed', 'ff/A2__cloud.png', 'CloudArt', 'png', 512, 2000, ?1, 4, 1, 'https://a2.example', 180)",
                params![future],
            )
            .unwrap();
        cconn
            .execute(
                "INSERT INTO folders (id, parent_id, name, created_at_ms, updated_at_ms) VALUES ('F1', NULL, 'CloudFolder', 1000, ?1)",
                params![future],
            )
            .unwrap();
        cconn
            .execute("INSERT INTO asset_folders (asset_id, folder_id, added_at_ms) VALUES ('A2', 'F1', ?1)", params![future])
            .unwrap();
        cconn
            .execute("INSERT INTO tags (name, name_lower, is_starred, in_history, updated_at_ms) VALUES ('Beta', 'beta', 1, 1, ?1)", params![future])
            .unwrap();
        let beta_id: i64 = cconn.query_row("SELECT id FROM tags WHERE name_lower = 'beta'", [], |r| r.get(0)).unwrap();
        cconn.execute("INSERT INTO asset_tags (asset_id, tag_id, is_shadow) VALUES ('A1', ?1, 0)", params![beta_id]).unwrap();
        cconn.execute("INSERT INTO smart_folders (id, name, conditions_json, updated_at_ms) VALUES ('SF1', 'FiveStar', '[]', ?1)", params![future]).unwrap();
        cconn.execute("INSERT INTO saved_filters (id, name, rule_json, updated_at_ms) VALUES ('SVF1', 'Top', '{}', ?1)", params![future]).unwrap();
        cconn.execute("INSERT INTO tag_groups (id, name) VALUES ('TG1', 'Colors')", []).unwrap();
        cconn.execute("INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES ('ST1', 'Burst', 'A1', ?1)", params![future]).unwrap();
        cconn.execute("INSERT INTO stack_members (stack_id, asset_id, position) VALUES ('ST1', 'A1', 0)", []).unwrap();
        cconn.execute("INSERT INTO moodboards (id, name, updated_at_ms) VALUES ('MB1', 'Board', ?1)", params![future]).unwrap();
        cconn.execute("INSERT INTO moodboard_nodes (id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind) VALUES ('N1', 'MB1', 'A1', 10, 20, 100, 100, 1, 'hi', 15.0, 1, 'asset')", []).unwrap();
        cconn.execute("INSERT INTO people (id, name, seq, favorite, hidden) VALUES ('P1', 'Alice', 1, 1, 0)", []).unwrap();
        cconn.execute("INSERT INTO asset_people (asset_id, person_id) VALUES ('A1', 'P1')", []).unwrap();
        cconn.execute("INSERT INTO asset_exif (asset_id, camera, lens) VALUES ('A2', 'Leica Q3', '28mm')", []).unwrap();
        cconn.execute("INSERT INTO asset_ai_meta (asset_id, generator, prompt) VALUES ('A2', 'Flux', 'neon skyline')", []).unwrap();
        cconn.execute("INSERT INTO asset_ocr (asset_id, text, updated_at_ms) VALUES ('A2', 'UniqueCloudOcrToken', ?1)", params![future]).unwrap();
        cconn.execute("INSERT INTO workflow_kv (section, key, value_json, updated_at_ms) VALUES ('shelf', 'default', '[\"A1\",\"A2\"]', ?1)", params![future]).unwrap();
        cconn.execute("INSERT INTO asset_quality (asset_id, aesthetic_score, updated_at_ms) VALUES ('A2', 0.92, ?1)", params![future]).unwrap();
    }

    let inspect_ex = Store::inspect_sync_conflicts_ex(
        &[lib_dir.as_path()],
        &lib_dir.join("catalog.sqlite"),
        std::slice::from_ref(&staged_conflict_db),
    )
    .unwrap();
    assert!(inspect_ex.has_conflict);
    assert_eq!(inspect_ex.sqlite_diffs.len(), 1);
    assert_eq!(inspect_ex.sqlite_diffs[0].only_in_conflict, 1);
    assert_eq!(inspect_ex.sqlite_diffs[0].newer_in_conflict, 1);

    let arch_dir = base.join("arch");
    let resolved = Store::resolve_sync_conflicts_ex(
        &[lib_dir.as_path()],
        &lib_dir.join("catalog.sqlite"),
        "merge_latest",
        None,
        std::slice::from_ref(&staged_conflict_db),
        Some(&arch_dir),
    )
    .unwrap();
    assert!(resolved.remaining_conflicts.is_empty());
    assert_eq!(resolved.merged_inserted, 1);
    assert_eq!(resolved.merged_updated, 1);

    let reopened = Store::open_managed(&lib_dir).unwrap();
    assert!(reopened.is_writable());
    let (url, priv_v, rot, fx, cp): (String, i64, i64, Option<f64>, Option<String>) = reopened
        .conn()
        .query_row(
            "SELECT url, ai_privacy, rotation_deg, focal_x, color_profile FROM assets WHERE id = 'A1'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    assert_eq!(url, "https://merged.example");
    assert_eq!(priv_v, 2);
    assert_eq!(rot, 90);
    assert_eq!(fx, Some(0.3));
    assert_eq!(cp.as_deref(), Some("Display P3"));
    // Verify child tables & FTS rebuild!
    assert_eq!(reopened.asset_count().unwrap(), 2);
    let fts_hits = reopened.fts_search_ids(&["UniqueCloudOcrToken"]).unwrap().unwrap();
    assert_eq!(fts_hits, vec!["A2"]);
    let shelf_kv: String = reopened
        .conn()
        .query_row(
            "SELECT value_json FROM workflow_kv WHERE section='shelf' AND key='default'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert!(shelf_kv.contains("A2"));
    drop(reopened);

    // 5. `keep_both` strategy archives conflict and creates explicit standalone copy without touching primary
    let c_both = lib_dir.join("catalog 3.sqlite");
    fs::copy(lib_dir.join("catalog.sqlite"), &c_both).unwrap();
    let res_both = Store::resolve_sync_conflicts_ex(
        &[lib_dir.as_path()],
        &lib_dir.join("catalog.sqlite"),
        "keep_both",
        None,
        &[],
        Some(&arch_dir),
    )
    .unwrap();
    assert_eq!(res_both.strategy, "keep_both");
    assert!(res_both.remaining_conflicts.is_empty());
    assert!(Path::new(&res_both.archive_dir)
        .join("kept_conflict_0_catalog 3.sqlite")
        .is_file());

    // 6. Probe detects dataless catalog placeholder without opening/blocking
    let evicted_lib = base.join("Evicted.trovelib");
    fs::create_dir_all(&evicted_lib).unwrap();
    fs::write(evicted_lib.join(".manifest.json.icloud"), b"ph").unwrap();
    fs::write(evicted_lib.join(".catalog.sqlite.icloud"), b"ph").unwrap();
    let probed_ev = probe_library(&evicted_lib, None);
    assert_eq!(probed_ev.library_kind, LibraryKind::TroveManaged);
    assert!(probed_ev.is_catalog_dataless);
    assert!(!probed_ev.writable);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn schema_v3_migration_virtual_compound_and_undo_e2e() {
    let base = std::env::temp_dir().join(format!(
        "trove_store_v3_{}_{}",
        std::process::id(),
        now_ms()
    ));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();

    // 1. Genuine Schema v2 -> v3 upgrade creates non-empty VACUUM INTO backup & preserves v2 flags
    let v2_db = base.join("legacy_v2.sqlite");
    let bkp_dir = base.join("backups");
    {
        let conn = Connection::open(&v2_db).unwrap();
        apply_connection_pragmas(&conn).unwrap();
        conn.execute_batch(SCHEMA_V1_DDL).unwrap();
        conn.execute_batch(SCHEMA_V2_TABLES_DDL).unwrap();
        conn.execute_batch("ALTER TABLE assets ADD COLUMN media_flags INTEGER NOT NULL DEFAULT 0;").unwrap();
        conn.execute_batch("PRAGMA user_version = 2;").unwrap();
        conn.execute(
            "INSERT INTO library_meta (key, value) VALUES ('library_id', 'trv_test_v2')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO assets (id, root_id, rel_path, name, ext, btime_ms, mtime_ms, media_flags)
             VALUES ('A_HDR', 'managed', '00/a.exr', 'HDR Shot', 'exr', 1, 1, 6)",
            [],
        )
        .unwrap();
        // Verify conflict readonly allows v2 with ZERO writes
        validate_schema_readonly(&conn).unwrap();
        let bkp = init_or_validate_schema_with_backup(&conn, Some(&v2_db), Some(&bkp_dir))
            .unwrap()
            .expect("v2->v3 must create VACUUM INTO hot backup");
        assert!(bkp.is_file() && fs::metadata(&bkp).unwrap().len() > 0);
        let uv: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
        assert_eq!(uv, SCHEMA_VERSION);
        let traits: i64 = conn
            .query_row("SELECT traits FROM assets WHERE id = 'A_HDR'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(traits, 6, "v2 media_flags must be preserved into v3 traits");
        // Backup stays untouched at v2
        let bconn = Connection::open(&bkp).unwrap();
        let buv: i32 = bconn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
        assert_eq!(buv, 2);
        // Must NOT create fts_assets for small library
        let fts_n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE name='fts_assets'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(fts_n, 0);
    }

    // 2. Virtual asset CRUD + true Undo/Redo + 2 MiB ceiling
    let lib_dir = base.join("V3.trovelib");
    let mut st = Store::create_managed(&lib_dir, "V3").unwrap();
    let (vid, rep) = st
        .create_virtual_asset(
            VirtualAssetCreate {
                payload_kind: "prompt_template".into(),
                name: "Hero Lighting".into(),
                body_text: "Cinematic {{subject}} in {{mood}} light".into(),
                tags: vec!["prompt".into()],
                ..Default::default()
            },
            "新建提示词",
        )
        .unwrap();
    assert_eq!(rep.touched_asset_ids, vec![vid.clone()]);
    let p = st.load_asset_payload(&vid).unwrap().unwrap();
    assert_eq!(p.payload_kind, "prompt_template");
    let v3 = st.load_asset_v3_ext(&vid).unwrap().unwrap();
    assert_eq!(v3.domain, trove_types::AssetDomain::TextCode as u8);
    assert_eq!(v3.representation, trove_types::AssetRepresentation::Virtual as u8);

    // Reject > 2 MiB payload
    assert!(st
        .create_virtual_asset(
            VirtualAssetCreate {
                payload_kind: "markdown_note".into(),
                body_text: "x".repeat(MAX_VIRTUAL_PAYLOAD_BYTES + 1),
                ..Default::default()
            },
            "oversize"
        )
        .is_err());

    // Update + Undo + Redo
    st.update_virtual_asset(
        VirtualAssetUpdate {
            asset_id: vid.clone(),
            body_text: Some("Updated {{subject}}".into()),
            ..Default::default()
        },
        "更新提示词",
    )
    .unwrap();
    assert_eq!(
        st.load_asset_payload(&vid).unwrap().unwrap().body_text,
        "Updated {{subject}}"
    );
    st.undo().unwrap();
    assert_eq!(
        st.load_asset_payload(&vid).unwrap().unwrap().body_text,
        "Cinematic {{subject}} in {{mood}} light"
    );
    st.redo().unwrap();
    assert_eq!(
        st.load_asset_payload(&vid).unwrap().unwrap().body_text,
        "Updated {{subject}}"
    );

    // 3. Compound group -> set_primary -> dissolve (clears COMPOUND_LOCKED, sets split_exempt + suppression) -> Undo
    let up = |id: &str, rel: &str, ext: &str| AssetUpsert {
        asset: AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: rel.into(),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: id.into(),
            ext: ext.into(),
            mime: None,
            width: Some(1000.0),
            height: Some(800.0),
            size_bytes: 2048,
            duration_sec: None,
            btime_ms: 100,
            mtime_ms: 100,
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
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: vec![],
        tags: vec!["shoot".into()],
        shadow_tags: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: vec![],
    };
    st.upsert_assets_batch(
        &[up("R1", "00/shot.raf", "raf"), up("J1", "00/shot.jpg", "jpg")],
        "add pair",
    )
    .unwrap();
    st.group_compound_assets(
        "R1",
        &["J1".into()],
        trove_types::CompoundKind::RawJpgPair,
        None,
        "合并 RAW+JPG",
    )
    .unwrap();
    assert_eq!(st.load_asset_members("R1").unwrap().len(), 2);
    let gv3 = st.load_asset_v3_ext("R1").unwrap().unwrap();
    assert_eq!(gv3.bundle_policy, BundlePolicy::Locked as u8);
    assert_ne!(gv3.traits & trove_types::trait_bits::COMPOUND_LOCKED, 0);

    let (restored, _) = st.dissolve_compound_asset("R1", "拆散复合包").unwrap();
    assert_eq!(restored.len(), 2);
    let dv3 = st.load_asset_v3_ext("R1").unwrap().unwrap();
    assert_eq!(dv3.representation, trove_types::AssetRepresentation::Atomic as u8);
    assert_eq!(dv3.bundle_policy, BundlePolicy::SplitExempt as u8);
    assert_eq!(
        dv3.traits & trove_types::trait_bits::COMPOUND_LOCKED,
        0,
        "compound.dissolve MUST clear COMPOUND_LOCKED"
    );
    let sup_count: i64 = st
        .conn()
        .query_row("SELECT COUNT(*) FROM bundle_suppressions", [], |r| r.get(0))
        .unwrap();
    assert_eq!(sup_count, 1);

    // Undo dissolve restores compound bundle & removes suppression!
    st.undo().unwrap();
    assert_eq!(st.load_asset_members("R1").unwrap().len(), 2);
    let sup_after_undo: i64 = st
        .conn()
        .query_row("SELECT COUNT(*) FROM bundle_suppressions", [], |r| r.get(0))
        .unwrap();
    assert_eq!(sup_after_undo, 0);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn wave1_compound_preservation_demotion_json_patch_subtitles_3d_subdirs_and_archive_entries() {
    use crate::compound_reconcile::TextSegmentPayload;
    use serde_json::json;
    use std::collections::BTreeSet;

    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_store_w1_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("W1Store.trovelib");
    let mut st = Store::create_managed(&lib_dir, "W1Store").unwrap();

    let mk = |id: &str, rel: &str, name: &str, ext: &str, ann: &str, exif: Option<AssetExifRow>, ai: Option<AssetAiMetaRow>, ocr: Option<AssetOcrRow>| AssetUpsert {
        asset: AssetRow {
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
            width: Some(1024.0),
            height: Some(1024.0),
            size_bytes: 1024,
            duration_sec: None,
            btime_ms: 1000,
            mtime_ms: 1000,
            file_mtime_ns: 0,
            star: 3,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: ann.into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: vec![],
        tags: vec![],
        shadow_tags: vec![],
        exif,
        ai_meta: ai,
        ocr,
        person_ids: vec![],
    };

    // 1. Archive entries workflow_get("archive_entries:<id>") + json_patch preserving fontActivated + stale subtitle cleanup
    st.upsert_assets_batch(
        &[
            mk("ARC1", "00/pack.zip", "pack", "zip", "", None, None, None),
            mk("FNT1", "00/Inter.ttf", "Inter", "ttf", "", None, None, None),
            mk("SUB1", "00/demo.srt", "demo", "srt", "", None, None, None),
        ],
        "seed meta",
    )
    .unwrap();
    st.apply_v3_import_enrichments(
        "managed",
        &[
            crate::compound_reconcile::V3ProbeEnrichment {
                asset_id: "ARC1".into(),
                domain: trove_types::AssetDomain::WebArchive as u8,
                subtype: trove_types::AssetSubtype::ArchivePackage as u8,
                card_grammar: trove_types::CardGrammar::ArchiveContainer as u8,
                traits: trove_types::trait_bits::ARCHIVE_INSPECTABLE,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "ARC1".into(),
                    meta_json: Some(
                        json!({
                            "archiveEntries": [
                                {"path": "docs/readme.md", "size": 120, "isDir": false},
                                {"path": "icon.png", "size": 512, "isDir": false}
                            ],
                            "entryCount": 2,
                            "fileCount": 2,
                            "extCounts": {"md": 1, "png": 1}
                        })
                        .to_string(),
                    ),
                    ..Default::default()
                }),
                ..Default::default()
            },
            crate::compound_reconcile::V3ProbeEnrichment {
                asset_id: "FNT1".into(),
                domain: trove_types::AssetDomain::Typography as u8,
                subtype: trove_types::AssetSubtype::FontFile as u8,
                card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "FNT1".into(),
                    font_family: Some("Inter".into()),
                    meta_json: Some(json!({"fontActivated": true, "glyphCount": 800}).to_string()),
                    ..Default::default()
                }),
                ..Default::default()
            },
            crate::compound_reconcile::V3ProbeEnrichment {
                asset_id: "SUB1".into(),
                domain: trove_types::AssetDomain::TextCode as u8,
                subtype: trove_types::AssetSubtype::MarkdownNote as u8,
                card_grammar: trove_types::CardGrammar::TypoText as u8,
                traits: trove_types::trait_bits::TIMED_SUBTITLE,
                frame_count: 1,
                text_segments: vec![
                    TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 0, ts_start_sec: Some(0.0), ts_end_sec: Some(1.0), lang: None, text: "line 0".into() },
                    TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 1, ts_start_sec: Some(1.0), ts_end_sec: Some(2.0), lang: None, text: "line 1".into() },
                    TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 2, ts_start_sec: Some(2.0), ts_end_sec: Some(3.0), lang: None, text: "stale line 2".into() },
                ],
                ..Default::default()
            },
        ],
        &[],
    )
    .unwrap();

    let arc_resp = st.workflow_get_json("archive_entries:ARC1").unwrap();
    assert_eq!(arc_resp["assetId"], json!("ARC1"));
    assert_eq!(arc_resp["entryCount"], json!(2));
    assert_eq!(arc_resp["entries"].as_array().unwrap().len(), 2);

    // Re-probe FNT1 with new key & shorter SUB1 -> fontActivated MUST survive and stale chunk 2 MUST be deleted!
    st.apply_v3_import_enrichments(
        "managed",
        &[
            crate::compound_reconcile::V3ProbeEnrichment {
                asset_id: "FNT1".into(),
                domain: trove_types::AssetDomain::Typography as u8,
                subtype: trove_types::AssetSubtype::FontFile as u8,
                card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "FNT1".into(),
                    font_family: Some("Inter".into()),
                    meta_json: Some(json!({"glyphCount": 900}).to_string()),
                    ..Default::default()
                }),
                ..Default::default()
            },
            crate::compound_reconcile::V3ProbeEnrichment {
                asset_id: "SUB1".into(),
                domain: trove_types::AssetDomain::TextCode as u8,
                subtype: trove_types::AssetSubtype::MarkdownNote as u8,
                card_grammar: trove_types::CardGrammar::TypoText as u8,
                traits: trove_types::trait_bits::TIMED_SUBTITLE,
                frame_count: 1,
                text_segments: vec![
                    TextSegmentPayload { source_kind: "subtitle".into(), chunk_index: 0, ts_start_sec: Some(0.0), ts_end_sec: Some(1.0), lang: None, text: "new line 0".into() },
                ],
                ..Default::default()
            },
        ],
        &[],
    )
    .unwrap();
    let fnt_dm = st.load_asset_domain_meta("FNT1").unwrap().unwrap();
    let fnt_mj: serde_json::Value = serde_json::from_str(fnt_dm.meta_json.as_deref().unwrap()).unwrap();
    assert_eq!(fnt_mj["fontActivated"], json!(true), "json_patch must preserve fontActivated");
    assert_eq!(fnt_mj["glyphCount"], json!(900));
    let sub_cnt: i64 = st
        .conn()
        .query_row("SELECT COUNT(*) FROM asset_text_content WHERE asset_id = 'SUB1'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(sub_cnt, 1, "stale subtitle chunks must be pruned");

    // 2. Compound absorption preserves secondary EXIF/AI/OCR/annotation/people/links/moodboard_nodes,
    //    AND demotion clears compound-derived traits & restores clean subtype!
    st.upsert_assets_batch(
        &[
            mk("RAW1", "shoot/A001.dng", "A001", "dng", "", None, None, None),
            mk(
                "JPG1",
                "shoot/A001.jpg",
                "A001",
                "jpg",
                "secondary note",
                Some(AssetExifRow {
                    asset_id: "JPG1".into(),
                    camera: Some("Leica Q3".into()),
                    lens: Some("28mm".into()),
                    iso: Some(400.0),
                    aperture: Some(2.0),
                    shutter_sec: None,
                    focal_length: Some(28.0),
                    taken_at_ms: None,
                    gps_lat: Some(35.68),
                    gps_lon: Some(139.76),
                    color_space: Some("Display P3".into()),
                    orientation: Some(1),
                    raw_exif_json: None,
                }),
                Some(AssetAiMetaRow {
                    asset_id: "JPG1".into(),
                    generator: Some("Flux".into()),
                    prompt: "preserved secondary prompt".into(),
                    negative_prompt: String::new(),
                    model_name: None,
                    model_hash: None,
                    sampler: None,
                    scheduler: None,
                    steps: None,
                    cfg_scale: None,
                    seed: Some("777".into()),
                    loras_json: None,
                    workflow_json: None,
                    raw_params_text: None,
                }),
                Some(AssetOcrRow {
                    asset_id: "JPG1".into(),
                    text: "preserved ocr text".into(),
                    empty_stamp: None,
                    lang: Some("en".into()),
                    updated_at_ms: 1000,
                }),
            ),
        ],
        "seed raw+jpg",
    )
    .unwrap();
    st.conn()
        .execute(
            "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms) VALUES ('JPG1', 'FNT1', 'related', 1000)",
            [],
        )
        .unwrap();
    let shoot_dirs: BTreeSet<String> = ["shoot".to_string()].into_iter().collect();
    let rec_rep = st
        .reconcile_compound_dirs("managed", &shoot_dirs, &HashMap::new())
        .unwrap();
    assert_eq!(rec_rep.bundles_formed, 1);

    // Verify surviving primary RAW1 inherited JPG1's EXIF, AI, OCR, annotation, and link!
    let (deltas, _) = st.load_asset_deltas_by_ids(&["RAW1".to_string()]).unwrap();
    assert_eq!(deltas.len(), 1);
    assert_eq!(deltas[0].asset.annotation, "secondary note");
    assert_eq!(deltas[0].exif.as_ref().unwrap().camera.as_deref(), Some("Leica Q3"));
    assert_eq!(deltas[0].ai_meta.as_ref().unwrap().prompt, "preserved secondary prompt");
    assert_eq!(deltas[0].ocr_text.as_deref(), Some("preserved ocr text"));
    let links = st.load_asset_links("RAW1").unwrap();
    assert!(links.iter().any(|l| l.dst_asset_id == "FNT1"));

    // 3. P6a 3D model + `textures/` child-subdir texture bundling + clean demotion
    st.upsert_assets_batch(
        &[
            mk("M3D1", "scene/chair.obj", "chair", "obj", "", None, None, None),
            mk("TEX1", "scene/textures/wood_albedo.png", "wood_albedo", "png", "", None, None, None),
        ],
        "seed 3d subdir",
    )
    .unwrap();
    st.apply_v3_import_enrichments(
        "managed",
        &[crate::compound_reconcile::V3ProbeEnrichment {
            asset_id: "M3D1".into(),
            domain: trove_types::AssetDomain::Spatial3d as u8,
            subtype: trove_types::AssetSubtype::MeshModel as u8,
            card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
            traits: trove_types::trait_bits::SCENE_3D,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: "M3D1".into(),
                meta_json: Some(json!({"referencedRelPaths": ["textures/wood_albedo.png"]}).to_string()),
                ..Default::default()
            }),
            ..Default::default()
        }],
        &[],
    )
    .unwrap();
    let scene_dirs: BTreeSet<String> = ["scene".to_string()].into_iter().collect();
    let rec_3d = st
        .reconcile_compound_dirs("managed", &scene_dirs, &HashMap::new())
        .unwrap();
    assert_eq!(rec_3d.bundles_formed, 1, "P6a must bundle textures/ child subdir");
    let members_3d = st.load_asset_members("M3D1").unwrap();
    assert_eq!(members_3d.len(), 2);

    // Remove member TEX1 from bundle -> demotion must strip IS_COMPOUND & restore clean MeshModel
    let tx = st.conn_mut().transaction().unwrap();
    tx.execute("DELETE FROM asset_members WHERE parent_asset_id = 'M3D1' AND rel_path = 'scene/textures/wood_albedo.png'", []).unwrap();
    crate::compound_reconcile::refresh_bundle_after_member_loss_in_tx(&tx, "M3D1").unwrap();
    tx.commit().unwrap();
    let demoted = st.load_asset_v3_ext("M3D1").unwrap().unwrap();
    assert_eq!(demoted.representation, trove_types::AssetRepresentation::Atomic as u8);
    assert_eq!(demoted.compound_kind, trove_types::CompoundKind::None as u8);
    assert_eq!(demoted.traits & trove_types::trait_bits::IS_COMPOUND, 0);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn collector_watch_stats_and_vault_folders_roundtrip_without_undo_churn() {
    use serde_json::json;
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_store_collector_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("Collector.trovelib");
    let mut st = Store::create_managed(&lib_dir, "Collector").unwrap();

    let hist_before = st.history_state().unwrap();
    assert_eq!(hist_before.cursor, 0);

    // 1. watch_stats.record accumulates pc/ws/lv with ZERO undo_log churn!
    let r1 = st
        .workflow_mutate_json(
            "watch_stats.record",
            r#"{"itemId":"VID1","deltaSeconds":12.4,"viewedAtMs":1700000001000,"incrementPlay":true}"#,
        )
        .unwrap();
    assert_eq!(r1.seq, 0);
    assert_eq!(r1.touched_asset_ids, vec!["VID1"]);
    assert_eq!(r1.history.cursor, 0, "watch_stats.record must NOT record an Undo entry");

    let r2 = st
        .workflow_mutate_json(
            "watch_stats.record",
            r#"{"itemId":"VID1","deltaSeconds":8.6,"viewedAtMs":1700000009000,"incrementPlay":false}"#,
        )
        .unwrap();
    assert_eq!(r2.history.cursor, 0);

    let ws_get = st.workflow_get_json("watch_stats").unwrap();
    assert_eq!(ws_get["ok"], json!(true));
    assert_eq!(ws_get["stats"]["VID1"]["pc"], json!(1));
    assert_eq!(ws_get["stats"]["VID1"]["ws"], json!(21));
    assert_eq!(ws_get["stats"]["VID1"]["lv"], json!(1700000009000i64));

    let loaded = st.load_all_watch_stats().unwrap();
    assert_eq!(
        loaded.get("VID1"),
        Some(&WatchStat {
            pc: 1,
            lv: 1700000009000,
            ws: 21,
        })
    );

    // 2. watch_stats.reset removes item cleanly without Undo churn
    let r_rst = st
        .workflow_mutate_json("watch_stats.reset", r#"{"itemId":"VID1"}"#)
        .unwrap();
    assert_eq!(r_rst.history.cursor, 0);
    assert!(st.load_watch_stat_for_asset("VID1").unwrap().is_none());
    let ws_after = st.workflow_get_json("watch_stats").unwrap();
    assert_eq!(ws_after["ok"], json!(true));
    assert!(ws_after["stats"].as_object().unwrap().is_empty());

    // 3. vault_folders.set persists sorted deduplicated array & workflow_get("vault_folders")
    let vf_rep = st
        .workflow_mutate_json(
            "vault_folders.set",
            r#"{"folderIds":["F_B","F_A","F_B","  ","F_C"]}"#,
        )
        .unwrap();
    assert_eq!(vf_rep.history.cursor, 0);
    assert_eq!(vf_rep.touched_folder_ids, vec!["F_A", "F_B", "F_C"]);
    let vf_get = st.workflow_get_json("vault_folders").unwrap();
    assert_eq!(vf_get, json!({"ok": true, "folderIds": ["F_A", "F_B", "F_C"]}));
    assert_eq!(st.load_vault_folders().unwrap(), vec!["F_A", "F_B", "F_C"]);

    // Clearing vault_folders.set works cleanly
    st.workflow_mutate_json("vault_folders.set", r#"{"folderIds":[]}"#)
        .unwrap();
    assert_eq!(
        st.workflow_get_json("vault_folders").unwrap(),
        json!({"ok": true, "folderIds": []})
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn p1_4_xmp_preserves_label_and_enforces_zero_pollution_guard() {
    let base = tmp_dir("p1_4_xmp");

    // 1. merge_or_build_xmp_xml with label: None preserves existing xmp:Label untouched
    let existing_attr = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="2" xmp:Label="Purple"/>
 </rdf:RDF>
</x:xmpmeta>"#;
    let merged = xmp::merge_or_build_xmp_xml(
        Some(existing_attr),
        &xmp::XmpSidecarData {
            rating: Some(5),
            label: None,
            ..Default::default()
        },
    );
    assert!(merged.contains("xmp:Rating=\"5\""));
    assert!(merged.contains("xmp:Label=\"Purple\""), "existing xmp:Label attr must not be wiped: {merged}");

    // 2. Managed .trovelib refuses sync_xmp_batch("export") and ("both") (zero-pollution guard)
    let m_dir = base.join("Managed.trovelib");
    let mut m_store = Store::create_managed(&m_dir, "Managed").unwrap();
    assert!(m_store.sync_xmp_batch("export", None).is_err());
    assert!(m_store.sync_xmp_batch("both", None).is_err());
    drop(m_store);

    // 3. In-Place xmp_mode=Off/Read refuses export; ReadWrite exports AND preserves xmpLabel from extra_json
    let root = base.join("PhotoRoot");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    let img = root.join("IMG_001.jpg");
    fs::write(&img, b"\xFF\xD8\xFF\xD9").unwrap();
    let sidecar = root.join("IMG_001.xmp");
    fs::write(&sidecar, existing_attr).unwrap();

    let mut ip_off = Store::open_inplace_in_state_dir(
        &root,
        &state,
        &InPlaceOpenOptions {
            xmp_mode: Some("off".into()),
            ..Default::default()
        },
    )
    .unwrap();
    ip_off.reconcile_paths(&[], true).unwrap();
    assert!(ip_off.sync_xmp_batch("export", None).is_err(), "xmp_mode=off must refuse export");
    drop(ip_off);

    let mut ip_rw = Store::open_inplace_in_state_dir(
        &root,
        &state,
        &InPlaceOpenOptions {
            xmp_mode: Some("readwrite".into()),
            ..Default::default()
        },
    )
    .unwrap();
    let proj = ip_rw.load_projection().unwrap();
    let aid = proj.assets[0].id.clone();
    ip_rw.sync_xmp_batch("import", Some(&[aid.clone()])).unwrap();
    // Edit star -> triggers export_xmp_sidecars_inner -> MUST preserve xmp:Label="Purple"!
    ip_rw
        .update_assets_batch(
            &[AssetPatch {
                asset_id: aid.clone(),
                star: Some(4),
                ..Default::default()
            }],
            "star 4",
        )
        .unwrap();
    let after_xml = fs::read_to_string(&sidecar).unwrap();
    assert!(after_xml.contains("xmp:Rating=\"4\""));
    assert!(
        after_xml.contains("xmp:Label=\"Purple\""),
        "Lightroom color label must survive Trove star edit: {after_xml}"
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn p1_5_conflict_resolve_hot_backup_restricts_preferred_and_merges_folder_parent_and_vault_password() {
    let base = tmp_dir("p1_5_conflict");
    let lib_dir = base.join("ConflictLib.trovelib");
    let mut store = Store::create_managed(&lib_dir, "ConflictLib").unwrap();
    let now = now_ms();

    // Create parent folder F_P and child folder F_C
    let mk_folder = |id: &str, name: &str| FolderCreate {
        id: id.into(),
        parent_id: None,
        name: name.into(),
        description: String::new(),
        icon: String::new(),
        icon_color: String::new(),
        source: "virtual".into(),
        fs_rel_dir: None,
        sort_order: 0,
        order_by: "GLOBAL".into(),
        sort_increase: true,
        ai_indexing_allowed: true,
        mcp_visible: true,
        cloud_ai_allowed: false,
        blueprint_json: None,
        extra_json: None,
    };
    store
        .create_folders_batch(&[mk_folder("F_P", "Parent"), mk_folder("F_C", "Child")], "create folders")
        .unwrap();
    store.checkpoint(true).unwrap();

    // Snapshot into a cloud conflict copy & modify F_C in the conflict copy:
    // reparent under F_P + set Private Vault password_hash & password_tips with newer updated_at_ms!
    let conflict_db = lib_dir.join("catalog (sync-conflict-2026).sqlite");
    store.snapshot_to(&conflict_db).unwrap();
    {
        let cconn = Connection::open(&conflict_db).unwrap();
        cconn
            .execute(
                "UPDATE folders SET parent_id = 'F_P', password_hash = 'sha256:vault_secret',
                    password_tips = 'my vault hint', updated_at_ms = ?1
                 WHERE id = 'F_C'",
                params![now + 50_000],
            )
            .unwrap();
    }

    // Write a WAL-only row into primary DB (without checkpointing!) to verify VACUUM INTO hot backup
    store
        .conn()
        .execute(
            "INSERT INTO library_meta (key, value) VALUES ('wal_only_marker', 'present_in_wal')",
            [],
        )
        .unwrap();

    // 1. Arbitrary external DB passed as preferred_conflict_file MUST be rejected!
    let evil_db = base.join("arbitrary_outside.sqlite");
    let evil_store = Store::create_managed(&base.join("Evil.trovelib"), "Evil").unwrap();
    evil_store.snapshot_to(&evil_db).unwrap();
    drop(evil_store);

    let arch_dir = base.join("archive");
    let err = Store::resolve_sync_conflicts_ex(
        &[&lib_dir],
        &lib_dir.join("catalog.sqlite"),
        "keep_conflict",
        Some(&evil_db.to_string_lossy()),
        &[],
        Some(&arch_dir),
    )
    .expect_err("arbitrary outside path in preferred_conflict_file MUST be rejected");
    assert!(err.to_string().contains("no matching discovered"));

    // Verify hot backup created via VACUUM INTO captured the WAL-only marker!
    let mut found_wal_marker = false;
    for entry in fs::read_dir(&arch_dir).unwrap().flatten() {
        let bp = entry.path().join("catalog.primary.backup.sqlite");
        if bp.is_file() {
            let bc = Connection::open_with_flags(&bp, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
            let val: Option<String> = bc
                .query_row(
                    "SELECT value FROM library_meta WHERE key = 'wal_only_marker'",
                    [],
                    |r| r.get(0),
                )
                .optional()
                .unwrap();
            if val.as_deref() == Some("present_in_wal") {
                found_wal_marker = true;
            }
        }
    }
    assert!(found_wal_marker, "primary backup must capture uncheckpointed WAL frames via VACUUM INTO");
    drop(store);

    // 2. merge_latest MUST merge folder parent_id, password_hash, and password_tips!
    let rep = Store::resolve_sync_conflicts_ex(
        &[&lib_dir],
        &lib_dir.join("catalog.sqlite"),
        "merge_latest",
        None,
        &[],
        Some(&arch_dir),
    )
    .unwrap();
    assert!(rep.remaining_conflicts.is_empty());

    let reopened = Store::open_managed(&lib_dir).unwrap();
    let (pid, phash, ptips): (Option<String>, Option<String>, Option<String>) = reopened
        .conn()
        .query_row(
            "SELECT parent_id, password_hash, password_tips FROM folders WHERE id = 'F_C'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(pid.as_deref(), Some("F_P"));
    assert_eq!(phash.as_deref(), Some("sha256:vault_secret"));
    assert_eq!(ptips.as_deref(), Some("my vault hint"));

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn p2_4_p2_5_and_14_offline_query_only_snapshot_identity_health_check_and_indexes() {
    let base = tmp_dir("p2_4_5_14");
    let now = now_ms();

    // 1. Offline In-Place store MUST have PRAGMA query_only = ON and refuse mutations
    let ip_root = base.join("OfflineRoot");
    let state = base.join("state");
    fs::create_dir_all(&ip_root).unwrap();
    fs::write(ip_root.join("one.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();
    let mut ip = Store::open_inplace_in_state_dir(&ip_root, &state, &InPlaceOpenOptions::default()).unwrap();
    ip.reconcile_paths(&[], true).unwrap();
    let aid = ip.load_projection().unwrap().assets[0].id.clone();
    drop(ip);
    fs::remove_dir_all(&ip_root).unwrap();

    let mut off = Store::open_inplace_in_state_dir(&ip_root, &state, &InPlaceOpenOptions::default()).unwrap();
    assert!(off.is_offline());
    let qonly: i64 = off.conn().query_row("PRAGMA query_only", [], |r| r.get(0)).unwrap();
    assert_eq!(qonly, 1, "offline store must enforce PRAGMA query_only = ON");
    let mut_err = off
        .update_assets_batch(
            &[AssetPatch {
                asset_id: aid,
                star: Some(5),
                ..Default::default()
            }],
            "offline edit",
        )
        .expect_err("offline store must refuse write mutations");
    assert!(mut_err.to_string().contains("offline"));
    drop(off);

    // 2. restore_from_snapshot validates library_id & mode, and reloads name/sync_safe_mode
    let lib_a = base.join("LibA.trovelib");
    let lib_b = base.join("LibB.trovelib");
    let mut sa = Store::create_managed(&lib_a, "Alpha").unwrap();
    let sb = Store::create_managed(&lib_b, "Beta").unwrap();
    let snap_b = base.join("snap_b.sqlite");
    sb.snapshot_to(&snap_b).unwrap();
    let err = sa
        .restore_from_snapshot(&snap_b, Some(&base.join("bkp")))
        .expect_err("snapshot from different library_id must be rejected");
    assert!(err.to_string().contains("library_id mismatch"));

    // Take valid snapshot of LibA with name "Alpha", then mutate name + sync_safe_mode, then restore
    let snap_a = base.join("snap_a.sqlite");
    sa.snapshot_to(&snap_a).unwrap();
    sa.conn()
        .execute("UPDATE library_meta SET value = 'RenamedAlpha' WHERE key = 'name'", [])
        .unwrap();
    drop(sa);
    let mut sa = Store::open_managed(&lib_a).unwrap();
    assert_eq!(sa.name(), "RenamedAlpha");
    sa.set_sync_safe_mode(true).unwrap();
    assert!(sa.is_sync_safe_mode());
    sa.restore_from_snapshot(&snap_a, Some(&base.join("bkp"))).unwrap();
    assert_eq!(sa.name(), "Alpha", "restore_from_snapshot must reload cached name");
    assert!(!sa.is_sync_safe_mode(), "restore_from_snapshot must reload cached sync_safe_mode");

    // 3. health_check must NOT flag compound asset_members companions as orphans, AND
    //    set_compound_primary + promote_primary_if_needed_in_tx must copy fs_dev/fs_ino/hashes!
    let p1 = lib_a.join("media/0a/p.jpg");
    let p2 = lib_a.join("media/0a/p.cr3");
    fs::create_dir_all(p1.parent().unwrap()).unwrap();
    fs::write(&p1, b"JPG").unwrap();
    fs::write(&p2, b"CR3").unwrap();
    let make_a = |id: &str, rel: &str, ext: &str, ino: i64, sha: u8| AssetUpsert {
        asset: AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: rel.into(),
            fs_dev: Some(77),
            fs_ino: Some(ino),
            content_prefix_sha1: Some(vec![sha; 4]),
            content_sha256: Some(vec![sha; 8]),
            name: id.into(),
            ext: ext.into(),
            mime: None,
            width: Some(100.0),
            height: Some(100.0),
            size_bytes: 3,
            duration_sec: None,
            btime_ms: now,
            mtime_ms: now,
            file_mtime_ns: 55,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: vec![],
        tags: vec![],
        shadow_tags: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: vec![],
    };
    sa.upsert_assets_batch(
        &[
            make_a("CP1", "0a/p.jpg", "jpg", 1001, 0x11),
            make_a("CP2", "0a/p.cr3", "cr3", 2002, 0x22),
        ],
        "seed cp",
    )
    .unwrap();
    sa.group_compound_assets("CP1", &["CP2".into()], trove_types::CompoundKind::RawJpgPair, None, "group")
        .unwrap();

    let hc = sa.health_check().unwrap();
    assert_eq!(hc.orphan_media_count, 0, "compound companion must not be flagged as orphan: {:?}", hc.orphan_media_sample);

    // set_compound_primary copies fs_dev/fs_ino/hashes to assets
    sa.set_compound_primary("CP1", "0a/p.cr3", "promote cr3").unwrap();
    let promoted = sa.load_asset_aggregate_by_id("CP1").unwrap().unwrap();
    assert_eq!(promoted.asset.fs_dev, Some(77));
    assert_eq!(promoted.asset.fs_ino, Some(2002));
    assert_eq!(promoted.asset.content_prefix_sha1, Some(vec![0x22; 4]));
    assert_eq!(promoted.asset.content_sha256, Some(vec![0x22; 8]));

    // promote_primary_if_needed_in_tx also copies fs_dev/fs_ino/hashes when primary goes missing
    {
        let tx = sa.conn_mut().transaction().unwrap();
        tx.execute(
            "UPDATE asset_members SET is_missing = 1 WHERE parent_asset_id = 'CP1' AND rel_path = '0a/p.cr3'",
            [],
        )
        .unwrap();
        let changed = compound_reconcile::promote_primary_if_needed_in_tx(&tx, "CP1").unwrap();
        assert!(changed);
        tx.commit().unwrap();
    }
    let demoted = sa.load_asset_aggregate_by_id("CP1").unwrap().unwrap();
    assert_eq!(demoted.asset.rel_path, "0a/p.jpg");
    assert_eq!(demoted.asset.fs_ino, Some(1001));
    assert_eq!(demoted.asset.content_sha256, Some(vec![0x11; 8]));

    // 4. #14 SQLite indexes: verify new indexes exist, redundant idx_atc_asset is dropped,
    //    and reopening an older v3 DB self-heals indexes idempotently!
    sa.conn()
        .execute_batch(
            "DROP INDEX IF EXISTS idx_assets_root_del;
             DROP INDEX IF EXISTS idx_adm_font_fam_lower;
             CREATE INDEX IF NOT EXISTS idx_atc_asset ON asset_text_content(asset_id);",
        )
        .unwrap();
    drop(sa);
    let sa2 = Store::open_managed(&lib_a).unwrap();
    let idxs: Vec<String> = {
        let mut stmt = sa2
            .conn()
            .prepare("SELECT name FROM sqlite_master WHERE type = 'index'")
            .unwrap();
        stmt.query_map([], |r| r.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap()
    };
    assert!(idxs.iter().any(|n| n == "idx_assets_root_del"));
    assert!(idxs.iter().any(|n| n == "idx_adm_font_fam_lower"));
    assert!(!idxs.iter().any(|n| n == "idx_atc_asset"), "redundant idx_atc_asset must be dropped");

    // 5. Boxed UndoOp variants remain 100% serde backward compatible with unboxed JSON
    let legacy_json = r#"{"kind":"upsert_asset_payload","payload":{"assetId":"V1","payloadKind":"markdown_note","schemaVersion":1,"mime":"text/markdown","bodyText":"hi","bodyJson":null,"previewText":"hi","contentSha256":null,"updatedAtMs":123}}"#;
    let parsed: UndoOp = serde_json::from_str(legacy_json).unwrap();
    let reserialized = serde_json::to_string(&parsed).unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&reserialized).unwrap(),
        serde_json::from_str::<serde_json::Value>(legacy_json).unwrap()
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v095_p0_inplace_conflict_scan_and_resolve_never_touch_user_root() {
    let base = tmp_dir("v095_inplace_conflict_boundary");
    let ip_root = base.join("UserWorkFolder");
    let state = base.join("state");
    fs::create_dir_all(&ip_root).unwrap();
    fs::write(ip_root.join("photo.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();

    let opts = InPlaceOpenOptions::default();
    let mut st = Store::open_inplace_in_state_dir(&ip_root, &state, &opts).unwrap();
    st.reconcile_paths(&[], true).unwrap();
    let db_path = st.db_path().to_path_buf();
    let db_dir = db_path.parent().unwrap().to_path_buf();
    drop(st);

    // Place Dropbox/Syncthing conflict-named user files directly inside `ip_root`
    let user_conflict_a = ip_root.join("draft (Alice's conflicted copy 2026-12-06).psd");
    let user_conflict_b = ip_root.join("notes.sync-conflict-20261206-120000.txt");
    fs::write(&user_conflict_a, b"PSD_USER_CONTENT").unwrap();
    fs::write(&user_conflict_b, b"TXT_USER_CONTENT").unwrap();

    // 1. Opening & probing In-Place MUST remain writable with zero false-positive conflicts
    let probed = probe_library(&ip_root, Some(&state));
    assert_eq!(probed.library_kind, LibraryKind::InPlace);
    assert!(!probed.has_sync_conflict);
    assert!(probed.conflict_files.is_empty());
    assert!(probed.writable);

    let mut reopened = Store::open_inplace_in_state_dir(&ip_root, &state, &opts).unwrap();
    assert!(!reopened.has_sync_conflict());
    assert!(reopened.is_writable());
    assert!(reopened.sync_conflict_files().is_empty());

    // Suspend/resume also stays clean
    reopened.suspend().unwrap();
    let res = reopened.resume().unwrap();
    assert!(!res.has_sync_conflict);
    assert!(reopened.is_writable());
    drop(reopened);

    // 2. Even if `resolve_sync_conflicts_ex` / `inspect_sync_conflicts_ex` is called directly
    //    with `ip_root` passed in `scan_dirs` alongside `db_dir`, it MUST ONLY touch `db_dir`
    //    and NEVER move or delete user files in `ip_root`!
    let cat_conflict = db_dir.join("catalog 2.sqlite");
    fs::copy(&db_path, &cat_conflict).unwrap();

    let insp = Store::inspect_sync_conflicts_ex(
        &[ip_root.as_path(), db_dir.as_path()],
        &db_path,
        &[],
    )
    .unwrap();
    assert!(insp.has_conflict);
    assert_eq!(insp.conflict_files, vec!["catalog 2.sqlite"]);

    let arch = base.join("arch");
    let rep = Store::resolve_sync_conflicts_ex(
        &[ip_root.as_path(), db_dir.as_path()],
        &db_path,
        "keep_primary",
        None,
        &[],
        Some(&arch),
    )
    .unwrap();
    assert!(rep.remaining_conflicts.is_empty());
    assert!(!cat_conflict.exists(), "catalog dir conflict copy must be archived");
    assert_eq!(
        fs::read(&user_conflict_a).unwrap(),
        b"PSD_USER_CONTENT",
        "In-Place user file MUST NOT be moved or deleted"
    );
    assert_eq!(
        fs::read(&user_conflict_b).unwrap(),
        b"TXT_USER_CONTENT",
        "In-Place user file MUST NOT be moved or deleted"
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v095_p0_compound_reconcile_preserves_stack_lead_and_v2_v3_child_tables() {
    let base = tmp_dir("v095_compound_cascade_fix");
    let lib_dir = base.join("CompoundStack.trovelib");
    let mut st = Store::create_managed(&lib_dir, "CompoundStack").unwrap();
    let now = now_ms();

    let make_asset = |id: &str, rel: &str, name: &str, ext: &str| AssetUpsert {
        asset: AssetRow {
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
            width: Some(4000.0),
            height: Some(3000.0),
            size_bytes: 1024,
            duration_sec: None,
            btime_ms: now,
            mtime_ms: now,
            file_mtime_ns: now * 1_000_000,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: vec![],
        tags: vec![],
        shadow_tags: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: vec![],
    };

    // Case A: Secondary `JPG1` is `stacks.lead_asset_id` of `ST_LEAD` (JPG1 + OTHER1) and holds
    //         all v2/v3 child rows; `RAW1` is primary and NOT in any stack.
    // Case B: Secondary `JPG2` is `stacks.lead_asset_id` of `ST_CONFLICT` (JPG2 + OTHER2),
    //         while `RAW2` already belongs to a DIFFERENT stack `ST_RAW2` (RAW2 + OTHER3).
    st.upsert_assets_batch(
        &[
            make_asset("RAW1", "shoot/IMG_0001.cr3", "IMG_0001", "cr3"),
            make_asset("JPG1", "shoot/IMG_0001.jpg", "IMG_0001", "jpg"),
            make_asset("OTHER1", "shoot/OTHER_1.jpg", "OTHER_1", "jpg"),
            make_asset("RAW2", "shoot/IMG_0002.cr3", "IMG_0002", "cr3"),
            make_asset("JPG2", "shoot/IMG_0002.jpg", "IMG_0002", "jpg"),
            make_asset("OTHER2", "shoot/OTHER_2.jpg", "OTHER_2", "jpg"),
            make_asset("OTHER3", "shoot/OTHER_3.jpg", "OTHER_3", "jpg"),
        ],
        "seed compound cascade test",
    )
    .unwrap();

    {
        let c = st.conn();
        // Stack where secondary JPG1 is the lead_asset_id!
        c.execute(
            "INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES ('ST_LEAD', 'LeadStack', 'JPG1', ?1)",
            params![now],
        )
        .unwrap();
        c.execute(
            "INSERT INTO stack_members (stack_id, asset_id, position) VALUES ('ST_LEAD', 'JPG1', 0), ('ST_LEAD', 'OTHER1', 1)",
            [],
        )
        .unwrap();

        // Two distinct stacks for Case B
        c.execute(
            "INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES ('ST_RAW2', 'Raw2Stack', 'RAW2', ?1), ('ST_CONFLICT', 'Jpg2Stack', 'JPG2', ?1)",
            params![now],
        )
        .unwrap();
        c.execute(
            "INSERT INTO stack_members (stack_id, asset_id, position)
             VALUES ('ST_RAW2', 'RAW2', 0), ('ST_RAW2', 'OTHER3', 1),
                    ('ST_CONFLICT', 'JPG2', 0), ('ST_CONFLICT', 'OTHER2', 1)",
            [],
        )
        .unwrap();

        // Populate all 5 v2/v3 child tables on secondary `JPG1`
        c.execute(
            "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
             VALUES ('JPG1', 0.91, 0, 0.12, 0, 0.88, ?1)",
            params![now],
        )
        .unwrap();
        c.execute(
            "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
             VALUES ('JPG1', 'golden coastline', 'editorial', 'backlit', 'serene', '[\"coast\"]', 'vlm-1', ?1)",
            params![now],
        )
        .unwrap();
        c.execute(
            "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
             VALUES ('JPG1', ?1, 48000, 320, 120.0, ?2)",
            params![vec![10u8, 20, 30, 40], now],
        )
        .unwrap();
        c.execute(
            "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
             VALUES ('JPG1', 0, 0.5, 'kf0.jpg', NULL), ('JPG1', 1, 1.5, 'kf1.jpg', NULL)",
            [],
        )
        .unwrap();
        c.execute(
            "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms)
             VALUES ('JPG1', 'transcript', 0, 0.0, 2.0, 'en', 'live photo speech', ?1)",
            params![now],
        )
        .unwrap();
    }

    let mut dirs = std::collections::BTreeSet::new();
    dirs.insert("shoot".to_string());
    let rep = st
        .reconcile_compound_dirs("managed", &dirs, &HashMap::new())
        .unwrap();
    assert_eq!(rep.bundles_formed, 2);
    assert_eq!(rep.members_absorbed, 2);

    // Verify Case A: ST_LEAD survived CASCADE and migrated lead_asset_id -> RAW1!
    let lead_a: String = st
        .conn()
        .query_row("SELECT lead_asset_id FROM stacks WHERE id = 'ST_LEAD'", [], |r| r.get(0))
        .expect("ST_LEAD must NOT be cascade-deleted when secondary lead is absorbed");
    assert_eq!(lead_a, "RAW1");
    let members_a: Vec<String> = {
        let mut stmt = st
            .conn()
            .prepare("SELECT asset_id FROM stack_members WHERE stack_id = 'ST_LEAD' ORDER BY asset_id")
            .unwrap();
        stmt.query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap()
    };
    assert_eq!(members_a, vec!["OTHER1", "RAW1"]);

    // Verify Case B: BOTH stacks survived without UNIQUE(asset_id) violation; ST_CONFLICT promoted OTHER2!
    let lead_b: String = st
        .conn()
        .query_row("SELECT lead_asset_id FROM stacks WHERE id = 'ST_CONFLICT'", [], |r| r.get(0))
        .expect("ST_CONFLICT must survive when primary is already in another stack");
    assert_eq!(lead_b, "OTHER2");
    let lead_r2: String = st
        .conn()
        .query_row("SELECT lead_asset_id FROM stacks WHERE id = 'ST_RAW2'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(lead_r2, "RAW2");

    // Verify all 5 v2/v3 child tables were preserved onto primary `RAW1`!
    let agg = st.load_asset_aggregate_by_id("RAW1").unwrap().unwrap();
    assert!((agg.quality.as_ref().unwrap().aesthetic_score.unwrap() - 0.91).abs() < 1e-6);
    assert_eq!(agg.ai_enrichment.as_ref().unwrap().caption, "golden coastline");
    assert_eq!(agg.ai_enrichment.as_ref().unwrap().mood, "serene");
    let wf_peaks: Vec<u8> = st
        .conn()
        .query_row("SELECT peaks FROM audio_waveforms WHERE asset_id = 'RAW1'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(wf_peaks, vec![10u8, 20, 30, 40]);
    let kf_count: i64 = st
        .conn()
        .query_row("SELECT COUNT(*) FROM video_keyframes WHERE asset_id = 'RAW1'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(kf_count, 2);
    assert_eq!(agg.text_chunks.len(), 1);
    assert_eq!(agg.text_chunks[0].text, "live photo speech");

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v095_p1_all_cloud_providers_auto_enable_sync_safe_delete_mode() {
    let base = tmp_dir("v095_all_cloud_sync_safe");

    let provider_cases: &[(&[&str], &str)] = &[
        (&["Library", "Mobile Documents", "com~apple~CloudDocs"], "icloud"),
        (&["Dropbox"], "dropbox"),
        (&["OneDrive - Studio"], "onedrive"),
        (&["Google Drive"], "google_drive"),
        (&["Box Sync"], "box"),
        (&["pCloud Drive"], "pcloud"),
        (&["MEGAsync"], "mega"),
        (&["Nextcloud"], "nextcloud"),
        (&["坚果云"], "nutstore"),
        (&["Library", "CloudStorage", "Box-Box"], "box"),
        (&["Library", "CloudStorage", "MEGA"], "mega"),
        (&["Library", "CloudStorage", "Nextcloud-Work"], "nextcloud"),
    ];

    for (idx, (segs, expected_provider)) in provider_cases.iter().enumerate() {
        let mut dir = base.join(format!("p_{idx}"));
        for s in *segs {
            dir = dir.join(s);
        }
        fs::create_dir_all(&dir).unwrap();
        assert_eq!(
            cloud_provider_for_path(&dir),
            Some(*expected_provider),
            "provider detection mismatch for {}",
            dir.display()
        );
        assert!(is_cloud_synced_path(&dir));

        let lib_path = dir.join("CloudLib.trovelib");
        let st = Store::create_managed(&lib_path, "CloudLib").unwrap();
        assert!(
            st.is_sync_safe_mode(),
            "Sync-Safe must auto-enable for provider `{expected_provider}`"
        );
        let jm: String = st
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm.to_ascii_lowercase(), "delete");
        assert!(!lib_path.join("catalog.sqlite-wal").exists());
        drop(st);
    }

    // Syncthing (`.stfolder` ancestor) must also auto-enable Sync-Safe (`DELETE`) so WAL never conflicts with `.stignore`
    let st_dir = base.join("SyncthingShare");
    fs::create_dir_all(st_dir.join(".stfolder")).unwrap();
    assert_eq!(cloud_provider_for_path(&st_dir), Some("syncthing"));
    let st_lib = st_dir.join("Synced.trovelib");
    let st_store = Store::create_managed(&st_lib, "Synced").unwrap();
    assert!(st_store.is_sync_safe_mode());
    let st_jm: String = st_store
        .conn()
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .unwrap();
    assert_eq!(st_jm.to_ascii_lowercase(), "delete");
    assert!(!st_lib.join("catalog.sqlite-wal").exists());
    drop(st_store);

    // Moving an existing local WAL `.trovelib` into a Dropbox folder auto-upgrades to Sync-Safe on open!
    let local_lib = base.join("LocalFirst.trovelib");
    let local_st = Store::create_managed(&local_lib, "LocalFirst").unwrap();
    assert!(!local_st.is_sync_safe_mode());
    drop(local_st);
    let moved_into_dropbox = base.join("Dropbox").join("MovedFromLocal.trovelib");
    fs::create_dir_all(moved_into_dropbox.parent().unwrap()).unwrap();
    fs::rename(&local_lib, &moved_into_dropbox).unwrap();
    let opened_moved = Store::open_managed(&moved_into_dropbox).unwrap();
    assert!(opened_moved.is_sync_safe_mode());
    let moved_jm: String = opened_moved
        .conn()
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .unwrap();
    assert_eq!(moved_jm.to_ascii_lowercase(), "delete");
    drop(opened_moved);

    // Explicit opt-out (`Some(false)`) persists across reopen even inside Dropbox
    let optout_lib = base.join("Dropbox").join("ExplicitWal.trovelib");
    let optout_st = Store::create_managed_with_options(&optout_lib, "ExplicitWal", Some(false)).unwrap();
    assert!(!optout_st.is_sync_safe_mode());
    drop(optout_st);
    let optout_reopen = Store::open_managed(&optout_lib).unwrap();
    assert!(!optout_reopen.is_sync_safe_mode());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v100_schema_v4_migration_forward_compat_open_enums_5_tables_and_workflow_kv_cascade() {
    let base = std::env::temp_dir().join(format!(
        "trove_v100_schema_v4_{}_{}",
        std::process::id(),
        now_ms()
    ));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();

    // 1. Construct a strict legacy Schema v3 DB (with old hard enum CHECK constraints + legacy sync_tombstone in workflow_kv)
    {
        let v3_db = base.join("legacy_v3.sqlite");
        let bkp_dir = base.join("backups_v3_v4");
        let conn = Connection::open(&v3_db).unwrap();
        apply_connection_pragmas(&conn).unwrap();
        conn.execute_batch(SCHEMA_V1_DDL).unwrap();
        conn.execute_batch(SCHEMA_V2_TABLES_DDL).unwrap();
        conn.execute_batch(
            "ALTER TABLE assets ADD COLUMN media_flags INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE assets ADD COLUMN domain INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE assets ADD COLUMN representation INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE assets ADD COLUMN traits INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE assets ADD COLUMN parent_asset_id TEXT;
             ALTER TABLE assets ADD COLUMN member_count INTEGER NOT NULL DEFAULT 1;
             ALTER TABLE assets ADD COLUMN semantic_type TEXT;
             CREATE TABLE asset_payloads (
                 asset_id       TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
                 payload_kind   TEXT NOT NULL CHECK (payload_kind IN ('prompt_template','markdown_note','code_snippet','color_palette','web_bookmark','comfy_workflow')),
                 schema_version INTEGER NOT NULL DEFAULT 1,
                 mime           TEXT NOT NULL DEFAULT 'application/json',
                 body_text      TEXT NOT NULL DEFAULT '',
                 body_json      TEXT,
                 preview_text   TEXT NOT NULL DEFAULT '',
                 content_sha256 BLOB,
                 updated_at_ms  INTEGER NOT NULL
             ) STRICT;
             CREATE TABLE asset_text_content (
                 asset_id      TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                 source_kind   TEXT NOT NULL CHECK (source_kind IN ('subtitle','lyrics','pdf_page','doc_body','code_body','caption_vlm','transcript')),
                 chunk_index   INTEGER NOT NULL DEFAULT 0,
                 ts_start_sec  REAL,
                 ts_end_sec    REAL,
                 lang          TEXT,
                 text          TEXT NOT NULL DEFAULT '',
                 updated_at_ms INTEGER NOT NULL,
                 PRIMARY KEY (asset_id, source_kind, chunk_index)
             ) STRICT;
             CREATE TABLE asset_links (
                 src_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                 dst_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                 link_kind     TEXT NOT NULL CHECK (link_kind IN ('prompt_used','workflow_of','model_used','reference_for','derived_from','companion_of','version_of','related')),
                 meta_json     TEXT,
                 created_at_ms INTEGER NOT NULL,
                 PRIMARY KEY (src_asset_id, dst_asset_id, link_kind)
             ) STRICT;
             PRAGMA user_version = 3;",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO library_meta (key, value) VALUES ('library_id', 'trv_v3_test')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO assets (id, root_id, rel_path, name, ext, btime_ms, mtime_ms)
             VALUES ('A1', 'managed', '00/a1.png', 'A1', 'png', 100, 100),
                    ('A2', 'managed', '00/a2.png', 'A2', 'png', 100, 100)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
             VALUES ('sync_tombstones', 'asset:OLD_GONE', '{\"deletedAtMs\":1700000000000}', 1700000000000)",
            [],
        )
        .unwrap();

        // Migrate v3 -> v4 with mandatory VACUUM INTO hot backup
        let bkp = init_or_validate_schema_with_backup(&conn, Some(&v3_db), Some(&bkp_dir))
            .unwrap()
            .expect("v3->v4 must create VACUUM INTO hot backup");
        assert!(bkp.is_file() && fs::metadata(&bkp).unwrap().len() > 0);
        let buv: i32 = Connection::open(&bkp)
            .unwrap()
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(buv, 3, "hot backup must preserve pre-upgrade v3");
        let uv: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
        assert_eq!(uv, SCHEMA_VERSION);

        // Legacy sync_tombstone migrated to structured sync_tombstones table
        let migrated: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sync_tombstones WHERE entity_type='asset' AND entity_id='OLD_GONE' AND edge_key=''",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(migrated, 1, "legacy sync_tombstone must migrate to sync_tombstones");

        // Relaxed CHECK constraints accept future/custom kinds at SQLite level
        conn.execute(
            "INSERT INTO asset_payloads (asset_id, payload_kind, body_text, updated_at_ms)
             VALUES ('A1', 'custom_future_kind', 'hello', 100)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms)
             VALUES ('A1', 'custom_future_source', 0, 'text', 100)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms)
             VALUES ('A1', 'A2', 'custom_future_link', 100)",
            [],
        )
        .unwrap();
        // Empty string still rejected by CHECK(length(col) > 0)
        assert!(conn
            .execute(
                "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms)
                 VALUES ('A2', 'A1', '', 100)",
                [],
            )
            .is_err());
    }

    // 2. Managed Schema v4 library: manifest fields, reserved attachments whitelist, traits_ext, 5 new tables & workflow_kv cascade
    let lib_dir = base.join("V4.trovelib");
    let mut st = Store::create_managed(&lib_dir, "V4").unwrap();
    let manifest: ManifestDoc =
        serde_json::from_str(&fs::read_to_string(lib_dir.join("manifest.json")).unwrap())
            .unwrap();
    assert_eq!(manifest.format_version, SCHEMA_VERSION as u32);
    assert_eq!(manifest.min_reader_schema, Some(SCHEMA_VERSION as u32));
    assert!(manifest.capabilities.contains(&"schema_v4".to_string()));
    assert!(crate::schema::is_reserved_attachment_rel("attachments/oplog/device.log"));
    assert!(crate::schema::is_reserved_attachment_rel("attachments/vault/secret.enc"));
    assert!(crate::schema::is_reserved_attachment_rel("attachments/parity/a1.par2"));
    assert!(!crate::schema::is_reserved_attachment_rel("attachments/random/foo.bin"));

    // Seed 2 assets
    let mk = |id: &str| AssetUpsert {
        asset: AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: format!("00/{id}__pic.png"),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: id.into(),
            ext: "png".into(),
            mime: Some("image/png".into()),
            width: Some(100.0),
            height: Some(100.0),
            size_bytes: 16,
            duration_sec: None,
            btime_ms: 1000,
            mtime_ms: 1000,
            file_mtime_ns: 0,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: Vec::new(),
        tags: Vec::new(),
        shadow_tags: Vec::new(),
        person_ids: Vec::new(),
        exif: None,
        ai_meta: None,
        ocr: None,
    };
    st.upsert_assets_batch(&[mk("V4A1"), mk("V4A2")], "seed").unwrap();

    // traits_ext read/write
    st.set_asset_traits_ext_batch(&["V4A1".into()], 0b1011, 0).unwrap();
    assert_eq!(st.load_asset_traits_ext("V4A1").unwrap(), Some(0b1011));
    st.set_asset_traits_ext_batch(&["V4A1".into()], 0, 0b0010).unwrap();
    assert_eq!(st.load_asset_traits_ext("V4A1").unwrap(), Some(0b1001));

    // Populate moodboard + 2 nodes + moodboard_edge + asset_ref + visual_trail + trail_step + asset_preservation
    st.workflow_mutate_json(
        "moodboard.upsert",
        r#"{"id":"MB1","name":"Board 1","nodes":[{"id":"N1","assetId":"V4A1","x":0,"y":0,"w":100,"h":100},{"id":"N2","assetId":"V4A2","x":200,"y":0,"w":100,"h":100}]}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "moodboard_edge.upsert",
        r#"{"id":"E1","boardId":"MB1","fromNodeId":"N1","toNodeId":"N2","relationKind":"derived","label":"inspired"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "asset_ref.upsert",
        r#"{"id":"REF1","assetId":"V4A1","refKind":"obsidian_backlink","targetUri":"obsidian://vault/note","title":"Design Note"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "visual_trail.upsert",
        r#"{"id":"TR1","name":"Lighting Study","description":"warm dusk"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "trail_step.upsert",
        r#"{"id":"TS1","trailId":"TR1","assetId":"V4A1","refId":"REF1","note":"start","sortOrder":1}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "asset_preservation.upsert",
        r#"{"assetId":"V4A1","memberId":"","preservationTier":2,"lastScrubStatus":"ok","c2paTrustStatus":"verified"}"#,
    )
    .unwrap();

    assert_eq!(
        st.workflow_get_json("moodboard_edges:MB1").unwrap()["edges"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        st.workflow_get_json("asset_refs:V4A1").unwrap()["refs"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        st.workflow_get_json("visual_trails").unwrap()["trails"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        st.workflow_get_json("trail_steps:TR1").unwrap()["steps"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        st.workflow_get_json("asset_preservation:V4A1").unwrap()["entries"]
            .as_array()
            .unwrap()
            .len(),
        1
    );

    // Seed workflow_kv rows referencing V4A1 across all 5 asset-keyed sections
    st.conn()
        .execute_batch(
            "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms) VALUES
             ('watch_stats', 'V4A1', '{\"playCount\":2}', 100),
             ('video_bookmarks', 'V4A1', '[{\"id\":\"b1\",\"timeSec\":1.0}]', 100),
             ('font_activated', 'V4A1', 'true', 100),
             ('shelf', 'default', '[\"V4A1\",\"V4A2\"]', 100),
             ('collected_source_urls', 'map', '{\"https://ex.com/1\":\"V4A1\",\"https://ex.com/2\":\"V4A2\"}', 100);",
        )
        .unwrap();

    // Hard-delete V4A1 -> verify strict FK cascades (`asset_refs`, `trail_steps`, `asset_preservation`)
    // AND `workflow_kv` orphan cleanup!
    st.remove_assets_from_catalog(&["V4A1".into()], "hard delete").unwrap();
    assert_eq!(st.load_asset_refs("V4A1").unwrap().len(), 0);
    assert_eq!(st.load_trail_steps("TR1").unwrap().len(), 0);
    assert_eq!(st.load_asset_preservation("V4A1").unwrap().len(), 0);
    // Deleting the moodboard cascades via FK to `moodboard_nodes` and `moodboard_edges`
    st.workflow_mutate_json("moodboard.delete", r#"{"id":"MB1"}"#).unwrap();
    assert_eq!(st.load_moodboard_edges("MB1").unwrap().len(), 0);
    for sec in ["watch_stats", "video_bookmarks", "font_activated"] {
        let cnt: i64 = st
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM workflow_kv WHERE section = ?1 AND key = 'V4A1'",
                params![sec],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(cnt, 0, "workflow_kv section {sec} for deleted V4A1 must be cleaned");
    }
    let shelf_raw: String = st
        .conn()
        .query_row(
            "SELECT value_json FROM workflow_kv WHERE section = 'shelf' AND key = 'default'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(serde_json::from_str::<Vec<String>>(&shelf_raw).unwrap(), vec!["V4A2"]);
    let urls_raw: String = st
        .conn()
        .query_row(
            "SELECT value_json FROM workflow_kv WHERE section = 'collected_source_urls' AND key = 'map'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let urls_val: serde_json::Value = serde_json::from_str(&urls_raw).unwrap();
    assert!(urls_val.get("https://ex.com/1").is_none());
    assert_eq!(urls_val["https://ex.com/2"], serde_json::json!("V4A2"));

    // 3. Forward-compat read-only downgrade (`user_version = 5`, `min_reader_schema = 4`)
    st.conn()
        .execute_batch(
            "UPDATE library_meta SET value = '5' WHERE key = 'schema_version';
             UPDATE library_meta SET value = '4' WHERE key = 'min_reader_schema';
             PRAGMA user_version = 5;",
        )
        .unwrap();
    drop(st);
    let mut future_manifest = manifest.clone();
    future_manifest.format_version = 5;
    future_manifest.min_reader_schema = Some(4);
    fs::write(
        lib_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&future_manifest).unwrap(),
    )
    .unwrap();

    let mut ro_st = Store::open_managed(&lib_dir).unwrap();
    assert!(ro_st.is_forward_compat_readonly());
    assert!(!ro_st.is_writable());
    let proj = ro_st.load_projection().unwrap();
    assert_eq!(proj.assets.len(), 1);
    assert_eq!(proj.assets[0].id, "V4A2");
    assert!(matches!(
        ro_st.set_asset_traits_ext_batch(&["V4A2".into()], 1, 0),
        Err(StoreError::Conflict(_))
    ));
    drop(ro_st);

    // Incompatible future schema (`min_reader_schema = 5`) must fail closed
    let mut breaking_manifest = future_manifest;
    breaking_manifest.min_reader_schema = Some(5);
    fs::write(
        lib_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&breaking_manifest).unwrap(),
    )
    .unwrap();
    assert!(matches!(
        Store::open_managed(&lib_dir),
        Err(StoreError::UnsupportedSchemaVersion(5))
    ));

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v100_p0_07_fts5_bm25_relevance_ranking_and_short_query_fallback() {
    let base = std::env::temp_dir().join(format!(
        "trove_v100_fts_bm25_{}_{}",
        std::process::id(),
        now_ms()
    ));
    let _ = fs::remove_dir_all(&base);
    let lib_dir = base.join("Bm25.trovelib");
    let mut st = Store::create_managed(&lib_dir, "Bm25").unwrap();

    let mk = |id: &str, name: &str, ann: &str, tags: Vec<&str>, ocr: Option<&str>| AssetUpsert {
        asset: AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: format!("00/{id}.png"),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.into(),
            ext: "png".into(),
            mime: Some("image/png".into()),
            width: Some(100.0),
            height: Some(100.0),
            size_bytes: 16,
            duration_sec: None,
            btime_ms: 1000,
            mtime_ms: 1000,
            file_mtime_ns: 0,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: ann.into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: Vec::new(),
        tags: tags.into_iter().map(String::from).collect(),
        shadow_tags: Vec::new(),
        person_ids: Vec::new(),
        exif: None,
        ai_meta: None,
        ocr: ocr.map(|t| AssetOcrRow {
            asset_id: id.into(),
            text: t.into(),
            empty_stamp: None,
            lang: Some("en".into()),
            updated_at_ms: 1000,
        }),
    };

    // Insert weak matches FIRST so rowid order would put them ahead of strong title match!
    st.upsert_assets_batch(
        &[
            mk(
                "A_OCR_WEAK",
                "Landscape Photo",
                "ordinary mountain shot",
                vec!["nature"],
                Some("distant faint quantumstar reflection in the background clouds and noise"),
            ),
            mk(
                "A_ANN_MID",
                "Studio Render",
                "uses quantumstar lighting reference in secondary corner",
                vec!["studio"],
                None,
            ),
            mk(
                "A_TITLE_STRONG",
                "quantumstar",
                "quantumstar master hero",
                vec!["quantumstar"],
                None,
            ),
        ],
        "seed bm25",
    )
    .unwrap();
    st.ensure_fts_index().unwrap();

    let ranked = st
        .fts_search_ids(&["quantumstar"])
        .unwrap()
        .expect("FTS5 enabled and >=3 chars must return ranked results");
    assert_eq!(ranked.len(), 3, "expected all 3 matches: {ranked:?}");
    assert_eq!(
        ranked[0], "A_TITLE_STRONG",
        "exact title+tag match must rank #1 via bm25() instead of rowid order: {ranked:?}"
    );
    assert_eq!(
        ranked[2], "A_OCR_WEAK",
        "weak OCR-only match must rank last: {ranked:?}"
    );

    // <3-char CJK query MUST still return Ok(None) so caller falls back to Rust substring scan
    assert_eq!(st.fts_search_ids(&["星云"]).unwrap(), None);

    let _ = fs::remove_dir_all(&base);
}
