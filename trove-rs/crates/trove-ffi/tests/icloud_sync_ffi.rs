//! Integration tests for iCloud/cloud sync control-plane, v4 pack/revisions/graph/BagIt,
//! and agent proposals/leases over the C-ABI (`store_ffi`).

use serde_json::{json, Value};
use std::os::raw::c_char;
use trove_ffi::*;
use trove_store::Store;
use std::ffi::{CStr, CString};
use std::time::{SystemTime, UNIX_EPOCH};

unsafe fn take_json(ptr: *mut c_char) -> Value {
    assert!(!ptr.is_null());
    let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
    trove_string_free(ptr);
    serde_json::from_str(&s).unwrap_or_else(|e| panic!("invalid json `{s}`: {e}"))
}

#[test]
fn ffi_zero_slot_sync_control_plane_probe_summary_conflict_and_export_preflight() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_icloud_{}_{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&base).unwrap();

    // 1. `trove_lib_create_managed_json` returns current SCHEMA_VERSION and honors JSON syncSafeMode option
    let lib_dir = base.join("FfiSync.trovelib");
    let p_c = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
    let opts_c = CString::new(r#"{"name":"FfiSync","syncSafeMode":true}"#).unwrap();
    let created = unsafe { take_json(trove_lib_create_managed_json(p_c.as_ptr(), opts_c.as_ptr())) };
    assert_eq!(created["status"], json!("success"), "{created}");
    assert_eq!(created["data"]["formatVersion"], json!(trove_store::SCHEMA_VERSION));
    assert_eq!(created["data"]["syncSafeMode"], json!(true));

    // 2. Open library via C-ABI and import 2 items (then evict 1 via `.icloud` placeholder)
    let lib = trove_lib_open(p_c.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    let img1 = base.join("one.png");
    let img2 = base.join("two.png");
    let mut png = Vec::new();
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&8u32.to_be_bytes());
    png.extend_from_slice(&8u32.to_be_bytes());
    png.extend_from_slice(&[8, 2, 0, 0, 0]);
    png.extend_from_slice(&[0u8; 4]);
    std::fs::write(&img1, &png).unwrap();
    std::fs::write(&img2, &png).unwrap();

    // Set runtime device info (zero DB write yet!)
    let op_dev = CString::new("sync.set_device_info").unwrap();
    let pl_dev = CString::new(r#"{"deviceId":"dev-ffi-1","hostName":"TestMac"}"#).unwrap();
    let dev_res = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_dev.as_ptr(),
            pl_dev.as_ptr(),
        ))
    };
    assert_eq!(dev_res["status"], json!("success"));
    assert_eq!(dev_res["data"]["ok"], json!(true));

    // Import files (writes to DB, persisting last_writer_* in library_meta!)
    let act_imp = CString::new("import.files").unwrap();
    let imp_params = CString::new(
        json!({"paths": [img1.to_string_lossy(), img2.to_string_lossy()]}).to_string(),
    )
    .unwrap();
    let imp_res = unsafe {
        take_json(trove_action_run_json(
            lib,
            act_imp.as_ptr(),
            imp_params.as_ptr(),
            false,
            std::ptr::null(),
        ))
    };
    assert_eq!(imp_res["status"], json!("success"), "{imp_res}");
    let ids: Vec<String> = imp_res["data"]["ids"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    assert_eq!(ids.len(), 2);

    // Evict first item's media file into `.icloud` placeholder
    let first_orig = {
        let h = unsafe { &*lib };
        let r = h.read_lib();
        let idx = r.id_to_idx[&ids[0]];
        r.records[idx].original.clone().unwrap()
    };
    let ph = trove_store::icloud_placeholder_path_for(&first_orig).unwrap();
    std::fs::remove_file(&first_orig).unwrap();
    std::fs::write(&ph, b"bplist").unwrap();

    // 3. `workflow_get("sync_status")` & `workflow_get("sync_dataless_stats")`
    let sec_status = CString::new("sync_status").unwrap();
    let st_json = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_status.as_ptr())) };
    assert_eq!(st_json["status"], json!("success"));
    assert_eq!(st_json["data"]["syncSafeMode"], json!(true));
    assert_eq!(st_json["data"]["storeSuspended"], json!(false));
    assert_eq!(st_json["data"]["isCatalogDataless"], json!(false));
    assert_eq!(st_json["data"]["lastWriterDevice"], json!("dev-ffi-1"));
    assert_eq!(st_json["data"]["lastWriterHost"], json!("TestMac"));
    assert!(st_json["data"]["lastWriterTsMs"].as_i64().is_some());

    let sec_dl = CString::new("sync_dataless_stats").unwrap();
    let dl_json = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_dl.as_ptr())) };
    assert_eq!(dl_json["status"], json!("success"));
    assert_eq!(dl_json["data"]["evictedCount"], json!(1));
    assert_eq!(dl_json["data"]["localCount"], json!(1));
    assert_eq!(dl_json["data"]["evictedItemIds"][0], json!(ids[0]));
    assert_eq!(dl_json["data"]["truncated"], json!(false));

    // 4. `summary_json` & `probe_json` additive fields
    let sum_json = unsafe { take_json(trove_lib_summary_json(lib)) };
    assert_eq!(sum_json["storeSuspended"], json!(false));
    assert_eq!(sum_json["isCatalogDataless"], json!(false));
    assert_eq!(sum_json["lastWriterDevice"], json!("dev-ffi-1"));
    assert_eq!(sum_json["lastWriterHost"], json!("TestMac"));
    assert!(sum_json["dataVersion"].as_i64().is_some());

    let probe_json = unsafe { take_json(trove_lib_probe_json(p_c.as_ptr(), std::ptr::null())) };
    assert_eq!(probe_json["isCatalogDataless"], json!(false));
    assert_eq!(probe_json["storeSuspended"], json!(false));
    assert_eq!(probe_json["lastWriterDevice"], json!("dev-ffi-1"));
    assert_eq!(probe_json["lastWriterHost"], json!("TestMac"));

    // 5. `export.transform` dry-run returns `datalessItems` & `datalessBytes`
    let act_exp = CString::new("export.transform").unwrap();
    let out_dir = base.join("exp_out");
    std::fs::create_dir_all(&out_dir).unwrap();
    let exp_params = CString::new(
        json!({
            "out_dir": out_dir.to_string_lossy(),
            "ids": ids,
            "format": "original",
            "force": false
        })
        .to_string(),
    )
    .unwrap();
    let exp_dry = unsafe {
        take_json(trove_action_run_json(
            lib,
            act_exp.as_ptr(),
            exp_params.as_ptr(),
            true,
            std::ptr::null(),
        ))
    };
    assert_eq!(exp_dry["status"], json!("success"), "{exp_dry}");
    assert_eq!(exp_dry["data"]["datalessItems"].as_array().unwrap().len(), 1);
    assert_eq!(exp_dry["data"]["datalessItems"][0]["id"], json!(ids[0]));
    assert!(exp_dry["data"]["datalessBytes"].as_u64().unwrap() > 0);

    // 6. `sync.suspend_store` -> external DB insert -> `sync.resume_store` reloads cleanly!
    let op_susp = CString::new("sync.suspend_store").unwrap();
    let op_res = CString::new("sync.resume_store").unwrap();
    let empty = CString::new("{}").unwrap();
    let s_res = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_susp.as_ptr(),
            empty.as_ptr(),
        ))
    };
    assert_eq!(s_res["status"], json!("success"));
    assert_eq!(s_res["data"]["suspended"], json!(true));

    // Normal mutation while suspended MUST be rejected!
    let op_wf = CString::new("shelf.set").unwrap();
    let pl_wf = CString::new(r#"{"items":[]}"#).unwrap();
    let blocked = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_wf.as_ptr(),
            pl_wf.as_ptr(),
        ))
    };
    assert_eq!(blocked["status"], json!("error"));

    // External write while suspended (via a separate Store handle simulating another device)
    {
        let mut ext_store = Store::open_managed(&lib_dir).unwrap();
        let ext_asset = trove_store::AssetUpsert {
            asset: trove_store::AssetRow {
                id: "EXT99".into(),
                root_id: "managed".into(),
                rel_path: "00/EXT99__ext.png".into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: "ExtItem".into(),
                ext: "png".into(),
                mime: Some("image/png".into()),
                width: Some(8.0),
                height: Some(8.0),
                size_bytes: 10,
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
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        ext_store.upsert_assets_batch(&[ext_asset], "ext").unwrap();
    }
    let r_res = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_res.as_ptr(),
            empty.as_ptr(),
        ))
    };
    assert_eq!(r_res["status"], json!("success"), "{r_res}");
    assert_eq!(r_res["data"]["resumed"], json!(true));
    assert_eq!(r_res["data"]["dataVersionChanged"], json!(true));
    assert_eq!(r_res["data"]["reloaded"], json!(true));
    assert_eq!(r_res["data"]["itemCount"], json!(3));

    // 7. `conflict.inspect` & `conflict.resolve` with `extraConflictPaths` + `keep_both`
    let extra_db = base.join("staged_conflict.sqlite");
    std::fs::copy(lib_dir.join("catalog.sqlite"), &extra_db).unwrap();
    let act_ci = CString::new("conflict.inspect").unwrap();
    let ci_params =
        CString::new(json!({"extraConflictPaths": [extra_db.to_string_lossy()]}).to_string())
            .unwrap();
    let ci_res = unsafe {
        take_json(trove_action_run_json(
            lib,
            act_ci.as_ptr(),
            ci_params.as_ptr(),
            false,
            std::ptr::null(),
        ))
    };
    assert_eq!(ci_res["status"], json!("success"), "{ci_res}");
    assert_eq!(ci_res["data"]["hasConflict"], json!(true));
    assert_eq!(ci_res["data"]["sqliteDiffs"].as_array().unwrap().len(), 1);

    let act_cr = CString::new("conflict.resolve").unwrap();
    let cr_params = CString::new(
        json!({
            "strategy": "keep_both",
            "extraConflictPaths": [extra_db.to_string_lossy()]
        })
        .to_string(),
    )
    .unwrap();
    let cr_res = unsafe {
        take_json(trove_action_run_json(
            lib,
            act_cr.as_ptr(),
            cr_params.as_ptr(),
            false,
            std::ptr::null(),
        ))
    };
    assert_eq!(cr_res["status"], json!("success"), "{cr_res}");
    assert_eq!(cr_res["data"]["strategy"], json!("keep_both"));
    assert!(cr_res["data"]["remainingConflicts"].as_array().unwrap().is_empty());

    // 8. `sync.reopen_if_replaced` when unchanged returns reloaded=false;
    //    when externally modified or atomically replaced WITHOUT prior `suspend`,
    //    preserves `dataVersionChanged` / `inodeChanged` accurately!
    let op_reopen = CString::new("sync.reopen_if_replaced").unwrap();
    let ro_res = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_reopen.as_ptr(),
            empty.as_ptr(),
        ))
    };
    assert_eq!(ro_res["status"], json!("success"), "{ro_res}");
    assert_eq!(ro_res["data"]["reloaded"], json!(false));
    assert_eq!(ro_res["data"]["inodeChanged"], json!(false));
    assert_eq!(ro_res["data"]["dataVersionChanged"], json!(false));

    // 8b. External in-place DB write while handle is live (not suspended)
    {
        let mut ext_store = Store::open_managed(&lib_dir).unwrap();
        let ext_asset = trove_store::AssetUpsert {
            asset: trove_store::AssetRow {
                id: "EXT100".into(),
                root_id: "managed".into(),
                rel_path: "00/EXT100__ext2.png".into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: "ExtItem2".into(),
                ext: "png".into(),
                mime: Some("image/png".into()),
                width: Some(8.0),
                height: Some(8.0),
                size_bytes: 10,
                duration_sec: None,
                btime_ms: 1001,
                mtime_ms: 1001,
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
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        ext_store.upsert_assets_batch(&[ext_asset], "ext2").unwrap();
    }
    let ro_upd = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_reopen.as_ptr(),
            empty.as_ptr(),
        ))
    };
    assert_eq!(ro_upd["status"], json!("success"), "{ro_upd}");
    assert_eq!(ro_upd["data"]["reloaded"], json!(true), "{ro_upd}");
    assert_eq!(ro_upd["data"]["dataVersionChanged"], json!(true), "{ro_upd}");
    assert_eq!(ro_upd["data"]["itemCount"], json!(4), "{ro_upd}");

    // 8c. External atomic file replacement (new inode) while handle is live (not suspended)
    {
        let tmp_db = lib_dir.join(".tmp_replace_ffi.sqlite");
        std::fs::copy(lib_dir.join("catalog.sqlite"), &tmp_db).unwrap();
        std::fs::rename(&tmp_db, lib_dir.join("catalog.sqlite")).unwrap();
    }
    let ro_ino = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_reopen.as_ptr(),
            empty.as_ptr(),
        ))
    };
    assert_eq!(ro_ino["status"], json!("success"), "{ro_ino}");
    assert_eq!(ro_ino["data"]["reloaded"], json!(true), "{ro_ino}");
    assert_eq!(ro_ino["data"]["inodeChanged"], json!(true), "{ro_ino}");

    trove_lib_free(lib);
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn ffi_apple_photos_zero_slot_sync_uri_cloud_stats_and_probe() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_ap_{}_{nanos}",
        std::process::id()
    ));
    let sentinel = base.join("apple-photos-mount");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&sentinel).unwrap();
    std::fs::create_dir_all(&state_dir).unwrap();

    let root_c = CString::new(sentinel.to_string_lossy().as_ref()).unwrap();
    let state_c = CString::new(state_dir.to_string_lossy().as_ref()).unwrap();
    let opts_c =
        CString::new(r#"{"name":"Apple 照片","initialScan":false,"ignoreGlobs":["**"]}"#)
            .unwrap();
    let lib = trove_lib_open_inplace(root_c.as_ptr(), state_c.as_ptr(), opts_c.as_ptr());
    assert!(!lib.is_null());

    let op_cfg = CString::new("apple_photos.configure").unwrap();
    let pl_cfg = CString::new(r#"{"name":"Apple 照片"}"#).unwrap();
    let r_cfg = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_cfg.as_ptr(),
            pl_cfg.as_ptr(),
        ))
    };
    assert_eq!(r_cfg["status"], json!("success"), "{r_cfg}");

    let op_alb = CString::new("apple_photos.sync_albums").unwrap();
    let pl_alb = CString::new(
        json!({
            "albums": [
                {"id": "apf_fav", "name": "个人收藏", "fsRelDir": "apple-photos://smart/favorites", "sortOrder": 0}
            ]
        })
        .to_string(),
    )
    .unwrap();
    let r_alb = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_alb.as_ptr(),
            pl_alb.as_ptr(),
        ))
    };
    assert_eq!(r_alb["status"], json!("success"), "{r_alb}");

    let op_batch = CString::new("apple_photos.sync_batch").unwrap();
    let pl_batch = CString::new(
        json!({
            "items": [
                {
                    "id": "ap_local_1",
                    "localId": "LOCAL-UUID-1/L0/001",
                    "name": "IMG_0001",
                    "ext": "heic",
                    "width": 4032.0,
                    "height": 3024.0,
                    "sizeBytes": 4200000,
                    "isCloudOnly": false,
                    "hasAdjustments": true,
                    "isLivePhoto": true,
                    "albumIds": ["apf_fav"]
                },
                {
                    "id": "ap_cloud_2",
                    "localId": "CLOUD-UUID-2/L0/001",
                    "name": "VID_0002",
                    "ext": "mov",
                    "width": 1920.0,
                    "height": 1080.0,
                    "sizeBytes": 64000000,
                    "durationSec": 8.0,
                    "isCloudOnly": true,
                    "isVideo": true,
                    "albumIds": []
                }
            ]
        })
        .to_string(),
    )
    .unwrap();
    let r_batch = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_batch.as_ptr(),
            pl_batch.as_ptr(),
        ))
    };
    assert_eq!(r_batch["status"], json!("success"), "{r_batch}");

    let summary = unsafe { take_json(trove_lib_summary_json(lib)) };
    assert_eq!(summary["sourceProvider"], json!("apple_photos"), "{summary}");
    assert_eq!(summary["itemCount"], json!(2), "{summary}");

    // Verify original_path preserves apple-photos:// URI verbatim and detail_json has applePhotos
    let mut found_local = false;
    for idx in 0..2u32 {
        let p_ptr = trove_ffi::trove_item_original_path(lib, idx);
        assert!(!p_ptr.is_null());
        let p_str = unsafe { CStr::from_ptr(p_ptr).to_str().unwrap().to_string() };
        trove_string_free(p_ptr);
        assert!(p_str.starts_with("apple-photos://asset/"), "{p_str}");
        if p_str.contains("LOCAL-UUID-1") {
            found_local = true;
            let det = unsafe { take_json(trove_ffi::trove_item_detail_json(lib, idx)) };
            assert_eq!(det["applePhotos"]["hasAdjustments"], json!(true), "{det}");
            assert_eq!(det["applePhotos"]["isCloudOnly"], json!(false), "{det}");
        }
    }
    assert!(found_local);

    // Verify sync_dataless_stats reports cloud-only Apple Photos items
    let sec_dl = CString::new("sync_dataless_stats").unwrap();
    let dl = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_dl.as_ptr())) };
    assert_eq!(dl["status"], json!("success"), "{dl}");
    assert_eq!(dl["data"]["evictedCount"], json!(1), "{dl}");
    assert_eq!(dl["data"]["localCount"], json!(1), "{dl}");

    // Verify reconcile_paths is a safe no-op
    let rec = unsafe {
        take_json(trove_lib_reconcile_paths_json(
            lib,
            std::ptr::null(),
            true,
        ))
    };
    assert_eq!(rec["status"], json!("success"), "{rec}");
    assert_eq!(rec["data"]["missing"], json!(0), "{rec}");

    // Verify probe reports sourceProvider = apple_photos
    let probed = unsafe { take_json(trove_lib_probe_json(root_c.as_ptr(), state_c.as_ptr())) };
    assert_eq!(probed["sourceProvider"], json!("apple_photos"), "{probed}");

    // Verify incremental reconcile_removals returns `removed` + recomputed `syncState` + `changeTokenBase64`
    let op_rec = CString::new("apple_photos.reconcile_removals").unwrap();
    let pl_rec = CString::new(
        json!({
            "removedAssetIds": ["ap_cloud_2"],
            "recomputeStats": true,
            "syncState": {
                "lastSyncMs": 1700000010000_i64,
                "changeTokenBase64": "FFI_TOKEN_1=="
            }
        })
        .to_string(),
    )
    .unwrap();
    let r_rec = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_rec.as_ptr(),
            pl_rec.as_ptr(),
        ))
    };
    assert_eq!(r_rec["status"], json!("success"), "{r_rec}");
    assert_eq!(r_rec["data"]["removed"], json!(1), "{r_rec}");
    assert_eq!(
        r_rec["data"]["touchedAssetIds"],
        json!(["ap_cloud_2"]),
        "{r_rec}"
    );
    assert_eq!(
        r_rec["data"]["syncState"]["changeTokenBase64"],
        json!("FFI_TOKEN_1=="),
        "{r_rec}"
    );
    assert_eq!(r_rec["data"]["syncState"]["totalCount"], json!(1), "{r_rec}");
    assert_eq!(r_rec["data"]["syncState"]["localCount"], json!(1), "{r_rec}");
    assert_eq!(
        r_rec["data"]["syncState"]["cloudOnlyCount"],
        json!(0),
        "{r_rec}"
    );
    assert_eq!(
        r_rec["data"]["syncState"]["localBytes"],
        json!(4200000),
        "{r_rec}"
    );
    assert_eq!(
        r_rec["data"]["syncState"]["cloudOnlyBytes"],
        json!(0),
        "{r_rec}"
    );

    trove_lib_free(lib);
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn ffi_apple_photos_set_palettes_updates_memory_and_color_search() {
    use trove_ffi::{trove_query_free, trove_query_run_v2, trove_query_total};

    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_ap_pal_{}_{nanos}",
        std::process::id()
    ));
    let root = base.join("apple-photos-root");
    let state = base.join("state");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::create_dir_all(&state).unwrap();

    let root_c = CString::new(root.to_string_lossy().as_ref()).unwrap();
    let state_c = CString::new(state.to_string_lossy().as_ref()).unwrap();
    let opts_c = CString::new(
        r#"{"name":"Apple 照片","ignoreGlobs":["**"],"initialScan":false}"#,
    )
    .unwrap();
    let lib = trove_lib_open_inplace(root_c.as_ptr(), state_c.as_ptr(), opts_c.as_ptr());
    assert!(!lib.is_null());

    let op_cfg = CString::new("apple_photos.configure").unwrap();
    let pl_cfg = CString::new(r#"{"name":"Apple 照片"}"#).unwrap();
    let _ = unsafe { take_json(trove_lib_workflow_mutate_json(lib, op_cfg.as_ptr(), pl_cfg.as_ptr())) };

    let op_batch = CString::new("apple_photos.sync_batch").unwrap();
    let pl_batch = CString::new(
        json!({
            "items": [
                {
                    "id": "ap_crimson",
                    "localId": "UUID-CRIMSON/L0/001",
                    "name": "Crimson Sunset",
                    "ext": "heic",
                    "btimeMs": 1_700_000_100_000_i64,
                    "mtimeMs": 1_700_000_100_000_i64
                },
                {
                    "id": "ap_cobalt",
                    "localId": "UUID-COBALT/L0/001",
                    "name": "Cobalt Sea",
                    "ext": "heic",
                    "btimeMs": 1_700_000_200_000_i64,
                    "mtimeMs": 1_700_000_200_000_i64
                }
            ]
        })
        .to_string(),
    )
    .unwrap();
    let r_batch = unsafe {
        take_json(trove_lib_workflow_mutate_json(lib, op_batch.as_ptr(), pl_batch.as_ptr()))
    };
    assert_eq!(r_batch["status"], json!("success"), "{r_batch}");

    // Before setting palettes: color:#e62020 returns 0 matches and missing_palettes reports 2
    let q_red_c = CString::new("color:#e62020").unwrap();
    let sort_c = CString::new("btime_desc").unwrap();
    let q_before = trove_query_run_v2(
        lib,
        q_red_c.as_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        sort_c.as_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        false,
        false,
        false,
        false,
        false,
        0,
    );
    assert_eq!(trove_query_total(q_before), 0);
    trove_query_free(q_before);

    let sec_miss = CString::new("apple_photos_missing_palettes").unwrap();
    let miss1 = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_miss.as_ptr())) };
    assert_eq!(miss1["status"], json!("success"), "{miss1}");
    assert_eq!(miss1["data"]["missingCount"], json!(2), "{miss1}");

    // Persist palettes via workflowMutate("apple_photos.set_palettes") -> immediate delta sync
    let op_pal = CString::new("apple_photos.set_palettes").unwrap();
    let pl_pal = CString::new(
        json!({
            "items": [
                {
                    "id": "ap_crimson",
                    "palettes": [
                        { "color": [230, 32, 32], "ratio": 75.0 },
                        { "color": [240, 140, 60], "ratio": 25.0 }
                    ]
                },
                {
                    "id": "ap_cobalt",
                    "palettes": [
                        { "color": [24, 72, 230], "ratio": 88.0 }
                    ]
                }
            ]
        })
        .to_string(),
    )
    .unwrap();
    let r_pal = unsafe {
        take_json(trove_lib_workflow_mutate_json(lib, op_pal.as_ptr(), pl_pal.as_ptr()))
    };
    assert_eq!(r_pal["status"], json!("success"), "{r_pal}");
    assert_eq!(r_pal["data"]["updated"], json!(2), "{r_pal}");
    assert_eq!(
        r_pal["data"]["touchedAssetIds"],
        json!(["ap_crimson", "ap_cobalt"]),
        "{r_pal}"
    );

    // Immediately queryable via TokenFilter::Color (`color:#e62020`) without reopening library!
    let q_after = trove_query_run_v2(
        lib,
        q_red_c.as_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        sort_c.as_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        false,
        false,
        false,
        false,
        false,
        0,
    );
    assert_eq!(
        trove_query_total(q_after),
        1,
        "TokenFilter::Color must match ap_crimson immediately after set_palettes delta sync"
    );
    trove_query_free(q_after);

    let miss2 = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_miss.as_ptr())) };
    assert_eq!(miss2["data"]["missingCount"], json!(0), "{miss2}");
    assert_eq!(miss2["data"]["itemIds"], json!([]), "{miss2}");

    trove_lib_free(lib);
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn ffi_v4_grouped_sections_and_pack_import_merge_and_standalone() {
    use trove_ffi::{
        trove_lib_item_count, trove_lib_set_view_meta_json,
        trove_query_free, trove_query_run_v2, TroveCardRectV4, TroveLayoutParamsV3,
        TroveLayoutSummaryV4,
    };

    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_v4_pack_{}_{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&base).unwrap();

    // 1. Build a source .trovelib with 2 items (.png + .jpg) and pack into .trovepack
    let src_lib_dir = base.join("SrcPack.trovelib");
    let mut src_store = Store::create_managed(&src_lib_dir, "SrcPack").unwrap();
    let png_bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde";
    let media_00 = src_lib_dir.join("media").join("00");
    std::fs::create_dir_all(&media_00).unwrap();
    std::fs::write(media_00.join("PK1__one.png"), png_bytes).unwrap();
    std::fs::write(media_00.join("PK2__two.mp4"), b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom").unwrap();
    let mk_row = |id: &str, name: &str, ext: &str| trove_store::AssetUpsert {
        asset: trove_store::AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: format!("00/{id}__{name}.{ext}"),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.into(),
            ext: ext.into(),
            mime: None,
            width: Some(200.0),
            height: Some(200.0),
            size_bytes: 32,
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
        folder_ids: vec![],
        tags: vec![],
        shadow_tags: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: vec![],
    };
    src_store
        .upsert_assets_batch(
            &[
                mk_row("PK1", "one", "png"),
                mk_row("PK2", "two", "mp4"),
            ],
            "seed",
        )
        .unwrap();
    drop(src_store);

    let pack_path = base.join("sample.trovepack");
    trove_migrate::pack_trovelib_to_trovepack(
        &src_lib_dir,
        &pack_path,
        trove_migrate::TrovePackOptions::default(),
    )
    .unwrap();

    // 2. Open an empty destination .trovelib via C-ABI and run `pack.import` to merge into active lib
    let dst_lib_dir = base.join("ActiveDst.trovelib");
    let dst_c = CString::new(dst_lib_dir.to_string_lossy().as_ref()).unwrap();
    let name_c = CString::new("ActiveDst").unwrap();
    let created = unsafe { take_json(trove_lib_create_managed_json(dst_c.as_ptr(), name_c.as_ptr())) };
    assert_eq!(created["status"], json!("success"), "{created}");

    let lib = trove_lib_open(dst_c.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());
    assert_eq!(trove_lib_item_count(lib), 0);

    let op_pack = CString::new("pack.import").unwrap();
    let pl_dry = CString::new(
        json!({"path": pack_path.to_string_lossy(), "dryRun": true}).to_string(),
    )
    .unwrap();
    let r_dry = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_pack.as_ptr(),
            pl_dry.as_ptr(),
        ))
    };
    assert_eq!(r_dry["status"], json!("success"), "{r_dry}");
    assert_eq!(r_dry["data"]["kind"], json!("trovepack"));
    assert_eq!(r_dry["data"]["imported"], json!(2));
    assert_eq!(r_dry["data"]["reloaded"], json!(false));
    assert_eq!(trove_lib_item_count(lib), 0);

    let pl_merge = CString::new(
        json!({"path": pack_path.to_string_lossy(), "merge": true}).to_string(),
    )
    .unwrap();
    let r_merge = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_pack.as_ptr(),
            pl_merge.as_ptr(),
        ))
    };
    assert_eq!(r_merge["status"], json!("success"), "{r_merge}");
    assert_eq!(r_merge["data"]["ok"], json!(true));
    assert_eq!(r_merge["data"]["mergedIntoCurrent"], json!(true));
    assert_eq!(r_merge["data"]["reloaded"], json!(true));
    assert_eq!(r_merge["data"]["imported"], json!(2));
    assert_eq!(trove_lib_item_count(lib), 2);

    // Standalone unpack to a separate dstPath via `pack.import`
    let standalone_dst = base.join("StandaloneOut.trovelib");
    let pl_sa = CString::new(
        json!({
            "path": pack_path.to_string_lossy(),
            "dstPath": standalone_dst.to_string_lossy(),
            "merge": false
        })
        .to_string(),
    )
    .unwrap();
    let r_sa = unsafe {
        take_json(trove_lib_workflow_mutate_json(
            lib,
            op_pack.as_ptr(),
            pl_sa.as_ptr(),
        ))
    };
    assert_eq!(r_sa["status"], json!("success"), "{r_sa}");
    assert_eq!(r_sa["data"]["mergedIntoCurrent"], json!(false));
    assert_eq!(r_sa["data"]["createdNewLibrary"], json!(true));
    assert_eq!(r_sa["data"]["imported"], json!(2));
    assert!(standalone_dst.join("catalog.sqlite").is_file());

    // 3. Test V4 grouped section headers + 256-bucket terrain directly via TLS-free `trove_layout_compute_v4_ex`
    let q = trove_query_run_v2(
        lib,
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        false,
        false,
        false,
        false,
        false,
        0,
    );
    assert!(!q.is_null());

    let mut rects = vec![
        TroveCardRectV4 {
            item_uid: 0,
            y: 0.0,
            item_idx: 0,
            x: 0.0,
            w: 0.0,
            h: 0.0,
            aspect: 1.0,
            duration: 0.0,
            width_px: 0,
            height_px: 0,
            media_flags: 0,
            ext_code: 0,
            stack_count: 0,
            thumb_max_dim: 0,
            r: 0,
            g: 0,
            b: 0,
            has_thumb: 0,
            star: 0,
            is_deleted: 0,
            media_kind: 0,
            flags: 0,
            triage_flag: 0,
            focal_x: 128,
            focal_y: 128,
            rotation_q: 0,
            domain_repr: 0,
            grammar_compound: 0,
        };
        4
    ];
    let mut terrain = [trove_ffi::TroveTerrainBucketV4::default(); 64];
    let mut ex = trove_ffi::TroveLayoutExOutV4 {
        summary: TroveLayoutSummaryV4 {
            total_height: 0.0,
            total_count: 0,
            written_count: 0,
            cols: 1,
        },
        sections_json_utf8: std::ptr::null_mut(),
        section_count: 0,
        terrain_bucket_count: terrain.len() as u32,
        terrain_buckets: terrain.as_mut_ptr(),
    };
    let params_grouped = TroveLayoutParamsV3 {
        viewport_w: 1000.0,
        card_w: 200.0,
        gap_x: 16.0,
        gap_y: 16.0,
        caption_h: 24.0,
        pad_x: 16.0,
        pad_top: 12.0,
        pad_bottom: 24.0,
        section_header_h: 34.0,
        mode: 1,
        group_by_code: 6, // TROVE_GROUP_BY_FORMAT (png + jpg -> 2 sections)
        _pad: [0, 0],
    };
    let n = trove_ffi::trove_layout_compute_v4_ex(
        lib,
        q,
        &params_grouped,
        rects.as_mut_ptr(),
        rects.len(),
        &mut ex,
    );
    assert_eq!(n, 2);
    assert_eq!(ex.section_count, 2);
    assert_eq!(ex.terrain_bucket_count, 64);
    assert_eq!(terrain.iter().map(|b| b.count).sum::<u32>(), 2);
    assert!(!ex.sections_json_utf8.is_null());
    let secs_val = unsafe { take_json(ex.sections_json_utf8) };
    let secs = secs_val.as_array().unwrap();
    assert_eq!(secs.len(), 2, "{secs_val}");
    assert_eq!(secs[0]["y64"].as_f64().unwrap(), 12.0);
    assert_eq!(secs[0]["h"].as_f64().unwrap(), 34.0);
    assert_eq!(secs[0]["collapsed"], json!(false));
    let first_idx = secs[0]["firstRectIdx"].as_u64().unwrap() as usize;
    assert!((rects[first_idx].y - (12.0 + 34.0 + 6.0)).abs() < 1e-6);

    // Collapse first section key and confirm collapsed=true & reduced rect count
    let first_key = secs[0]["key"].as_str().unwrap();
    let cg_c = CString::new(json!([first_key]).to_string()).unwrap();
    trove_lib_set_view_meta_json(lib, cg_c.as_ptr(), std::ptr::null(), std::ptr::null());
    ex.sections_json_utf8 = std::ptr::null_mut();
    ex.terrain_bucket_count = 64;
    let n_col = trove_ffi::trove_layout_compute_v4_ex(
        lib,
        q,
        &params_grouped,
        rects.as_mut_ptr(),
        rects.len(),
        &mut ex,
    );
    assert_eq!(n_col, 1);
    let secs_col = unsafe { take_json(ex.sections_json_utf8) };
    assert_eq!(secs_col[0]["collapsed"], json!(true));
    assert_eq!(secs_col[1]["collapsed"], json!(false));

    // Flat layout resets sections_json_utf8 to NULL & section_count to 0
    let mut params_flat = params_grouped;
    params_flat.group_by_code = 0;
    ex.sections_json_utf8 = std::ptr::null_mut();
    ex.terrain_bucket_count = 0;
    let _ = trove_ffi::trove_layout_compute_v4_ex(
        lib,
        q,
        &params_flat,
        rects.as_mut_ptr(),
        rects.len(),
        &mut ex,
    );
    assert_eq!(ex.section_count, 0);
    assert!(ex.sections_json_utf8.is_null());

    trove_query_free(q);
    trove_lib_free(lib);
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn ffi_s2_v4_graph_trails_refs_preservation_and_bagit_escape_hatch() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_s2_graph_bagit_{}_{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&base).unwrap();

    let lib_dir = base.join("S2Graph.trovelib");
    let p_c = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
    let name_c = CString::new("S2Graph").unwrap();
    let created = unsafe { take_json(trove_lib_create_managed_json(p_c.as_ptr(), name_c.as_ptr())) };
    assert_eq!(created["status"], json!("success"), "{created}");

    let lib = trove_lib_open(p_c.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    let wf_mut = |op: &str, payload: Value| -> Value {
        let oc = CString::new(op).unwrap();
        let pc = CString::new(payload.to_string()).unwrap();
        unsafe { take_json(trove_lib_workflow_mutate_json(lib, oc.as_ptr(), pc.as_ptr())) }
    };
    let wf_get = |sec: &str| -> Value {
        let sc = CString::new(sec).unwrap();
        unsafe { take_json(trove_lib_workflow_get_json(lib, sc.as_ptr())) }
    };

    // Import 2 images via action
    let mut png = Vec::new();
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&4u32.to_be_bytes());
    png.extend_from_slice(&4u32.to_be_bytes());
    png.extend_from_slice(&[8, 2, 0, 0, 0, 0, 0, 0, 0]);
    let img1 = base.join("alpha.png");
    let img2 = base.join("beta.png");
    std::fs::write(&img1, &png).unwrap();
    std::fs::write(&img2, &png).unwrap();

    let act_imp = CString::new("import.files").unwrap();
    let imp_params = CString::new(
        json!({"paths": [img1.to_string_lossy(), img2.to_string_lossy()]}).to_string(),
    )
    .unwrap();
    let imp_res = unsafe {
        take_json(trove_action_run_json(
            lib,
            act_imp.as_ptr(),
            imp_params.as_ptr(),
            false,
            std::ptr::null(),
        ))
    };
    assert_eq!(imp_res["status"], json!("success"), "{imp_res}");
    let ids: Vec<String> = imp_res["data"]["ids"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    assert_eq!(ids.len(), 2);
    let a1 = &ids[0];
    let a2 = &ids[1];

    // Moodboard + moodboard_edge.upsert (sync_asset_link=true)
    assert_eq!(
        wf_mut(
            "moodboard.upsert",
            json!({
                "id": "MB_FFI",
                "name": "FFI Board",
                "nodes": [
                    {"id": "N1", "assetId": a1, "x": 0.0, "y": 0.0, "w": 120.0, "h": 120.0},
                    {"id": "N2", "assetId": a2, "x": 200.0, "y": 0.0, "w": 120.0, "h": 120.0}
                ]
            })
        )["status"],
        json!("success")
    );
    let edge_res = wf_mut(
        "moodboard_edge.upsert",
        json!({
            "id": "E_FFI_1",
            "boardId": "MB_FFI",
            "fromNodeId": "N1",
            "toNodeId": "N2",
            "relationKind": "visual_echo",
            "label": "ffi edge",
            "syncAssetLink": true
        }),
    );
    assert_eq!(edge_res["status"], json!("success"), "{edge_res}");
    assert_eq!(edge_res["data"]["syncedAssetLink"], json!(true));
    let edges_get = wf_get("moodboard_edges:MB_FFI");
    assert_eq!(edges_get["data"]["edges"].as_array().unwrap().len(), 1);

    // Asset ref + URI lookup
    let ref_res = wf_mut(
        "asset_ref.upsert",
        json!({
            "id": "REF_FFI_1",
            "assetId": a1,
            "refKind": "figma_backlink",
            "targetUri": "figma://file/abc/node/1:2",
            "title": "Hero Component"
        }),
    );
    assert_eq!(ref_res["status"], json!("success"), "{ref_res}");
    let by_uri = wf_get("asset_refs_by_uri:figma://file/abc/node/1:2");
    assert_eq!(by_uri["data"]["refs"].as_array().unwrap().len(), 1);

    // Trail + branching steps
    assert_eq!(
        wf_mut("trail.create", json!({"id": "TR_FFI", "name": "FFI Trail"}))["status"],
        json!("success")
    );
    assert_eq!(
        wf_mut(
            "trail_step.add",
            json!({"id": "TS_1", "trailId": "TR_FFI", "assetId": a1, "anchorUri": format!("trove://a/lib/{a1}"), "note": "step1"})
        )["status"],
        json!("success")
    );
    assert_eq!(
        wf_mut(
            "trail_step.add",
            json!({"id": "TS_2", "trailId": "TR_FFI", "parentStepId": "TS_1", "assetId": a2, "note": "branch"})
        )["status"],
        json!("success")
    );
    let trails_get = wf_get("trails");
    assert_eq!(trails_get["data"]["trails"][0]["stepCount"], json!(2));
    let trail_detail = wf_get("trail:TR_FFI");
    assert_eq!(trail_detail["data"]["steps"].as_array().unwrap().len(), 2);
    assert_eq!(trail_detail["data"]["tree"][0]["children"].as_array().unwrap().len(), 1);

    // Asset appearances aggregation
    let app = wf_get(&format!("asset_appearances:{a1}"));
    assert_eq!(app["status"], json!("success"), "{app}");
    assert_eq!(app["data"]["moodboards"].as_array().unwrap().len(), 1);
    assert_eq!(app["data"]["visualTrails"].as_array().unwrap().len(), 1);
    assert_eq!(app["data"]["assetRefs"].as_array().unwrap().len(), 1);
    assert_eq!(app["data"]["assetLinks"].as_array().unwrap().len(), 1);

    // Preservation scrub + summary + detail
    let scrub = wf_mut("preservation.record_scrub", json!({"runBitRotCheck": true}));
    assert_eq!(scrub["status"], json!("success"), "{scrub}");
    assert_eq!(scrub["data"]["okCount"], json!(2));
    let p_sum = wf_get("preservation_summary");
    assert_eq!(p_sum["data"]["totalAssets"], json!(2));
    assert_eq!(p_sum["data"]["okCount"], json!(2));
    assert_eq!(p_sum["data"]["formatLow"]["assetCount"], json!(2));
    let p_det = wf_get(&format!("preservation:{a1}"));
    assert_eq!(p_det["data"]["lastScrubStatus"], json!("ok"));
    assert_eq!(p_det["data"]["formatObsolescence"]["risk"], json!("low"));

    // BagIt export via zero-slot `workflow_mutate("export.bagit", ...)`
    let bag_out = base.join("FfiBagItExport");
    let bag_res = wf_mut(
        "export.bagit",
        json!({
            "outDir": bag_out.to_string_lossy(),
            "sourceOrganization": "Trove FFI Test"
        }),
    );
    assert_eq!(bag_res["status"], json!("success"), "{bag_res}");
    assert_eq!(bag_res["data"]["exportedAssets"], json!(2));
    assert_eq!(bag_res["data"]["exportedMoodboards"], json!(1));
    assert_eq!(bag_res["data"]["exportedMoodboardEdges"], json!(1));
    assert_eq!(bag_res["data"]["exportedRefs"], json!(1));
    assert_eq!(bag_res["data"]["exportedTrails"], json!(1));
    assert!(trove_migrate::verify_bagit_package(&bag_out).unwrap().ok);

    trove_lib_free(lib);
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn v100_ffi_agent_proposals_approve_atomic_undo_reject_and_ocap() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_v100_proposals_{}_{nanos}",
        std::process::id()
    ));
    let state_dir = base.join("state");
    let lib_dir = base.join("AgentFlow.trovelib");
    std::fs::create_dir_all(&state_dir).unwrap();

    let _st = Store::create_managed(&lib_dir, "AgentFlow").unwrap();
    let lib_c = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
    let cache_c = CString::new(state_dir.join("libindex").to_string_lossy().as_ref()).unwrap();
    let lib = trove_ffi::trove_lib_open(lib_c.as_ptr(), cache_c.as_ptr());
    assert!(!lib.is_null());

    let mut png = Vec::new();
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&4u32.to_be_bytes());
    png.extend_from_slice(&4u32.to_be_bytes());
    png.extend_from_slice(&[8, 2, 0, 0, 0, 0, 0, 0, 0]);
    let src1 = base.join("hero1.png");
    let src2 = base.join("hero2.png");
    std::fs::write(&src1, &png).unwrap();
    std::fs::write(&src2, &png).unwrap();
    let act_imp = CString::new("import.files").unwrap();
    let imp_params = CString::new(
        json!({"paths": [src1.to_string_lossy(), src2.to_string_lossy()]}).to_string(),
    )
    .unwrap();
    let imp = unsafe {
        take_json(trove_action_run_json(
            lib,
            act_imp.as_ptr(),
            imp_params.as_ptr(),
            false,
            std::ptr::null(),
        ))
    };
    assert_eq!(imp["status"], json!("success"), "{imp}");
    let ids: Vec<String> = imp["data"]["ids"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    let a1 = ids[0].clone();
    let a2 = ids[1].clone();

    let wf_get = |sec: &str| -> Value {
        let s = CString::new(sec).unwrap();
        unsafe { take_json(trove_lib_workflow_get_json(lib, s.as_ptr())) }
    };
    let wf_mut = |op: &str, payload: Value| -> Value {
        let o = CString::new(op).unwrap();
        let p = CString::new(payload.to_string()).unwrap();
        unsafe { take_json(trove_lib_workflow_mutate_json(lib, o.as_ptr(), p.as_ptr())) }
    };

    // 1. OCap zero-slot controls (`ocap_status`, `ocap.set_default_write_mode`, `ocap.mint`, `ocap.revoke`)
    let st0 = wf_get("ocap_status");
    assert_eq!(st0["status"], json!("success"));
    assert_eq!(st0["data"]["defaultWriteMode"], json!("propose_only"));
    assert_eq!(st0["data"]["sandboxExists"], json!(false));

    let minted = wf_mut(
        "ocap.mint",
        json!({"label": "FigmaBot", "writeMode": "propose_only", "ttlSeconds": 600}),
    );
    assert_eq!(minted["status"], json!("success"), "{minted}");
    let tok = minted["data"]["token"].as_str().unwrap().to_string();
    let jti = minted["data"]["claims"]["jti"].as_str().unwrap().to_string();
    assert!(tok.starts_with("trove_cap_v1."));

    let rev = wf_mut("ocap.revoke", json!({"jti": jti}));
    assert_eq!(rev["data"]["revoked"], json!(true));

    // 2. Stage two proposals in out-of-library `STATE_DIR/agent-sandbox/` (zero pollution in .trovelib)
    let (p_approve_id, p_reject_id) = {
        let handle = unsafe { &*lib };
        let rlib = handle.read_lib();
        let lib_id = trove_mcp::sandbox::resolve_sandbox_library_id(&rlib, &state_dir);
        let sb = trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id).unwrap();
        let op1 = trove_mcp::sandbox::build_item_update_proposal_op(
            &rlib,
            0,
            json!({"id": a1, "star": 5, "add_tags": ["hero"]})
                .as_object()
                .unwrap(),
        )
        .unwrap();
        let op2 = trove_mcp::sandbox::build_item_update_proposal_op(
            &rlib,
            1,
            json!({"id": a2, "star": 4, "add_tags": ["alt"]})
                .as_object()
                .unwrap(),
        )
        .unwrap();
        let p1 = sb
            .create_proposal(
                "CuratorBot",
                "sess_1",
                "",
                "Batch rate hero shots",
                "Top composition",
                1,
                vec![op1, op2],
            )
            .unwrap();
        let op3 = trove_mcp::sandbox::build_item_update_proposal_op(
            &rlib,
            0,
            json!({"id": a1, "star": 1}).as_object().unwrap(),
        )
        .unwrap();
        let p2 = sb
            .create_proposal("NoisyBot", "sess_2", "", "Downgrade", "", 1, vec![op3])
            .unwrap();
        // Also acquire an agent lease on asset `a1` to verify human-priority invalidation
        let _ = sb
            .acquire_lease(&format!("asset:{a1}"), "CuratorBot", "sess_1", "tag", Some(120))
            .unwrap();
        (p1.id, p2.id)
    };
    assert!(!lib_dir.join("agent-sandbox").exists());

    // 3. `workflow_get("agent_proposals")` exposes both pending proposals + diffItems + active lease
    let gp = wf_get("agent_proposals:pending");
    assert_eq!(gp["status"], json!("success"), "{gp}");
    assert_eq!(gp["data"]["pendingCount"], json!(2));
    assert_eq!(gp["data"]["proposals"].as_array().unwrap().len(), 2);
    assert_eq!(gp["data"]["leases"].as_array().unwrap().len(), 1);

    // 4. Reject second proposal -> leaves main library untouched
    let rej = wf_mut(
        "agent_proposal.reject",
        json!({"proposalId": p_reject_id, "feedback": "Keep 5 stars"}),
    );
    assert_eq!(rej["status"], json!("success"), "{rej}");
    assert_eq!(rej["data"]["status"], json!("rejected"));

    // 5. Approve first multi-op proposal -> applies BOTH ops atomically in 1 undo_log entry!
    let app = wf_mut(
        "agent_proposal.approve",
        json!({"proposalId": p_approve_id, "feedback": "Looks great"}),
    );
    assert_eq!(app["status"], json!("success"), "{app}");
    assert_eq!(app["data"]["status"], json!("approved"));
    assert_eq!(app["data"]["appliedOps"], json!(2));

    // Verify both assets updated in TroveLib
    {
        let handle = unsafe { &*lib };
        let rlib = handle.read_lib();
        assert_eq!(rlib.records[rlib.id_to_idx[&a1]].star, Some(5));
        assert_eq!(rlib.records[rlib.id_to_idx[&a2]].star, Some(4));
    }

    // 6. Single ⌘Z (`trove_undo_json`) MUST revert BOTH ops in ONE atomic step!
    let undo = unsafe { take_json(trove_ffi::trove_undo_json(lib, std::ptr::null())) };
    assert_eq!(undo["status"], json!("success"), "{undo}");
    {
        let handle = unsafe { &*lib };
        let rlib = handle.read_lib();
        assert_eq!(rlib.records[rlib.id_to_idx[&a1]].star.unwrap_or(0), 0);
        assert_eq!(rlib.records[rlib.id_to_idx[&a2]].star.unwrap_or(0), 0);
    }

    // 7. Human-priority edit invalidates conflicting agent lease without blocking
    let hum = wf_mut(
        "asset_ref.upsert",
        json!({"id": "r_h1", "assetId": a1, "refKind": "figma", "targetUri": "figma://file/abc", "title": "Hero"}),
    );
    assert_eq!(hum["status"], json!("success"), "{hum}");
    let leases_after = wf_get("agent_leases");
    assert_eq!(
        leases_after["data"]["leases"][0]["invalidatedByHuman"],
        json!(true),
        "human edit MUST preempt conflicting agent lease: {leases_after}"
    );

    trove_lib_free(lib);
    let _ = std::fs::remove_dir_all(&base);
}
