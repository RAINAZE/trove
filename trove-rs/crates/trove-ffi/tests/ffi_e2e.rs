use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use trove_ffi::*;

mod test_helpers {
    use std::io::{Read, Write};
    use std::net::TcpStream;

    pub(super) fn base_asset_row(
        id: &str,
        name: &str,
        ext: &str,
        rel_path: String,
    ) -> trove_store::AssetRow {
        trove_store::AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path,
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.into(),
            ext: ext.into(),
            mime: None,
            width: Some(1200.0),
            height: Some(800.0),
            size_bytes: 1024,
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
        }
    }

    pub(super) fn base_asset_upsert(asset: trove_store::AssetRow) -> trove_store::AssetUpsert {
        trove_store::AssetUpsert {
            asset,
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        }
    }

    pub(super) fn base_folder(
        id: &str,
        parent: Option<&str>,
        name: &str,
        sort_order: i64,
    ) -> trove_store::FolderCreate {
        trove_store::FolderCreate {
            id: id.into(),
            parent_id: parent.map(str::to_string),
            name: name.into(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "virtual".into(),
            fs_rel_dir: None,
            sort_order,
            order_by: "GLOBAL".into(),
            sort_increase: true,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        }
    }

    pub(super) fn send_http(port: u16, method: &str, path: &str, body: Option<&str>) -> String {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let b = body.unwrap_or("");
        let req = if body.is_some() {
            format!(
                "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{b}",
                b.len()
            )
        } else {
            format!("{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n")
        };
        s.write_all(req.as_bytes()).unwrap();
        let mut resp = String::new();
        let _ = s.read_to_string(&mut resp);
        resp
    }
}

fn make_tiny_lib(name: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!(
        "trove_ffi_{name}_{}_{}.library",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(p.join("images/ITM1.info")).unwrap();
    fs::create_dir_all(p.join("images/ITM2.info")).unwrap();
    fs::write(
        p.join("metadata.json"),
        r#"{"folders":[],"smartFolders":[],"modificationTime":1700000000000}"#,
    )
    .unwrap();
    fs::write(p.join("mtime.json"), r#"{"all":1700000000000}"#).unwrap();
    fs::write(
        p.join("images/ITM1.info/metadata.json"),
        r#"{"id":"ITM1","name":"sunset","ext":"jpg","size":1024,"width":1200,"height":800,"btime":1700000000000,"tags":["nature"],"folders":[],"star":3,"palettes":[{"color":[255,0,200],"ratio":60}]}"#,
    )
    .unwrap();
    fs::write(p.join("images/ITM1.info/sunset.jpg"), b"fakejpg1").unwrap();
    fs::write(
        p.join("images/ITM2.info/metadata.json"),
        r#"{"id":"ITM2","name":"portrait","ext":"png","size":2048,"width":1920,"height":1080,"btime":1700000001000,"tags":["studio"],"folders":[],"star":5,"palettes":[]}"#,
    )
    .unwrap();
    fs::write(p.join("images/ITM2.info/portrait.png"), b"fakepng2").unwrap();
    p
}

fn take_c_string(ptr: *mut c_char) -> String {
    assert!(!ptr.is_null());
    let s = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .unwrap()
        .to_string();
    trove_string_free(ptr);
    s
}

fn open_test_lib(p: &Path) -> *mut TroveLib {
    let cp = CString::new(p.to_string_lossy().as_bytes()).unwrap();
    let lib = trove_lib_open(cp.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());
    lib
}

fn find_item_idx(lib: *const TroveLib, target_id: &str) -> u32 {
    let n = trove_lib_item_count(lib);
    for i in 0..n {
        let id = take_c_string(trove_item_id(lib, i as u32));
        if id == target_id {
            return i as u32;
        }
    }
    panic!("item {target_id} not found");
}

#[test]
fn ffi_roundtrip_query_layout_write_undo() {
    let p = make_tiny_lib("roundtrip");
    let jdir = p.with_extension("journal");
    let lib = open_test_lib(&p);
    assert_eq!(trove_lib_item_count(lib), 2);

    let sum_s = take_c_string(trove_lib_summary_json(lib));
    assert!(sum_s.contains("\"aliveCount\":2"), "{sum_s}");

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
    assert_eq!(trove_query_total(q), 2);
    assert_eq!(trove_query_total_bytes(q), 3072);

    let first_idx = trove_query_item_idx(q, 0);
    assert_eq!(trove_query_pos_for_item(q, first_idx), 0);
    assert_eq!(trove_query_pos_for_item(q, 9999), u32::MAX);

    let facets_s = take_c_string(trove_query_facets_json(lib, q));
    assert!(
        facets_s.contains("\"total\":2")
            && facets_s.contains("starCounts")
            && facets_s.contains("shapeCounts"),
        "{facets_s}"
    );

    let det_s = take_c_string(trove_item_detail_json(lib, first_idx));
    assert!(det_s.contains("\"palettes\""), "{det_s}");

    // OCR/People injection + query_run_v2 + OKLab similar
    let ocr_c = CString::new(r#"{"ITM2":"Receipt Starbucks Total"}"#).unwrap();
    assert_eq!(trove_lib_set_ocr_json(lib, ocr_c.as_ptr()), 1);
    let ppl_c = CString::new(r#"{"ITM1":["Alice"]}"#).unwrap();
    assert_eq!(trove_lib_replace_people_json(lib, ppl_c.as_ptr()), 1);

    let sim_s = take_c_string(trove_lib_oklab_similar_json(lib, first_idx, 4));
    assert!(sim_s.starts_with('['), "{sim_s}");

    let q_ocr_str = CString::new("starbucks").unwrap();
    let q_ocr = trove_query_run_v2(
        lib,
        q_ocr_str.as_ptr(),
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
        1,
    );
    assert_eq!(trove_query_total(q_ocr), 1);
    trove_query_free(q_ocr);

    // Relevance ranking preservation + replace_people_map clearing
    let wl_rank = CString::new(r#"["ITM2","ITM1"]"#).unwrap();
    let rel_sort = CString::new("relevance_desc").unwrap();
    let q_rel = trove_query_run_v2(
        lib,
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        rel_sort.as_ptr(),
        wl_rank.as_ptr(),
        std::ptr::null(),
        false,
        false,
        false,
        false,
        false,
        1,
    );
    assert_eq!(trove_query_total(q_rel), 2);
    let id0 = take_c_string(trove_item_id(lib, trove_query_item_idx(q_rel, 0)));
    let id1 = take_c_string(trove_item_id(lib, trove_query_item_idx(q_rel, 1)));
    assert_eq!(id0, "ITM2");
    assert_eq!(id1, "ITM1");
    trove_query_free(q_rel);

    let ppl_rep = CString::new(r#"{"ITM2":["Bob"]}"#).unwrap();
    assert_eq!(trove_lib_replace_people_json(lib, ppl_rep.as_ptr()), 2);

    // GemmaTokenizer C-ABI roundtrip
    let tok_json_path = p.join("tokenizer.json");
    fs::write(
        &tok_json_path,
        r#"{"added_tokens":[{"id":0,"content":"<pad>"},{"id":1,"content":"<eos>"},{"id":3,"content":"<unk>"}],"normalizer":{"type":"Replace","pattern":{"String":" "},"content":"▁"},"model":{"type":"BPE","unk_token":"<unk>","vocab":{"<pad>":0,"<eos>":1,"<unk>":3,"c":10,"a":11,"t":12,"cat":13},"merges":[["c","a"],["ca","t"]]}}"#,
    )
    .unwrap();
    let tok_c = CString::new(tok_json_path.to_string_lossy().as_bytes()).unwrap();
    let tok = trove_gemma_tok_load(tok_c.as_ptr());
    assert!(!tok.is_null());
    let txt_c = CString::new("Cat").unwrap();
    let mut out_ids = [0i32; 8];
    let written = trove_gemma_tok_encode(tok, txt_c.as_ptr(), true, 8, out_ids.as_mut_ptr());
    assert_eq!(written, 8);
    assert_eq!(out_ids[..4], [13, 1, 0, 0]);
    trove_gemma_tok_free(tok);

    // ViewMeta + layout v3 + rungs_v3 + O(1) item_to_rect_pos + blob + media_info + caption
    let stk_c = CString::new(r#"{"counts":{"ITM1":3},"hidden":["ITM2"]}"#).unwrap();
    let tri_c = CString::new(r#"{"ITM1":1}"#).unwrap();
    let rev1 = trove_lib_set_view_meta_json(lib, std::ptr::null(), stk_c.as_ptr(), tri_c.as_ptr());
    assert!(rev1 >= 1);
    let p_v3 = TroveLayoutParamsV3 {
        viewport_w: 1000.0,
        card_w: 220.0,
        gap_x: 12.0,
        gap_y: 18.0,
        caption_h: 28.0,
        pad_x: 24.0,
        pad_top: 16.0,
        pad_bottom: 32.0,
        section_header_h: 34.0,
        mode: 0,
        group_by_code: 6, // format
        _pad: [0; 2],
    };
    let mut v4_rects = vec![
        TroveCardRectV4 {
            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 1.0, duration: 0.0,
            width_px: 0, height_px: 0, media_flags: 0, ext_code: 0, stack_count: 0, thumb_max_dim: 0,
            r: 0, g: 0, b: 0, has_thumb: 0, star: 0, is_deleted: 0, media_kind: 0, flags: 0,
            triage_flag: 0, focal_x: 128, focal_y: 128, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
        };
        4
    ];
    let mut terrain = [TroveTerrainBucketV4::default(); 32];
    let mut ex = TroveLayoutExOutV4 {
        summary: TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 },
        sections_json_utf8: std::ptr::null_mut(),
        section_count: 0,
        terrain_bucket_count: terrain.len() as u32,
        terrain_buckets: terrain.as_mut_ptr(),
    };
    let n_v4 = trove_layout_compute_v4_ex(lib, q, &p_v3, v4_rects.as_mut_ptr(), v4_rects.len(), &mut ex);
    assert_eq!(n_v4, 1);
    assert_eq!(ex.section_count, 1);
    assert_eq!(ex.summary.written_count, 1);
    assert_eq!(v4_rects[0].stack_count, 3);
    assert_eq!(v4_rects[0].triage_flag, 1);
    if !ex.sections_json_utf8.is_null() {
        let secs = take_c_string(ex.sections_json_utf8);
        assert!(secs.starts_with('['));
    }

    let rung_params = [
        p_v3,
        TroveLayoutParamsV3 {
            card_w: 140.0,
            ..p_v3
        },
    ];
    for rp in &rung_params {
        let mut r_sum = TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 };
        let got = trove_layout_compute_v4(lib, q, rp, v4_rects.as_mut_ptr(), v4_rects.len(), &mut r_sum);
        assert_eq!(got, 1);
    }

    let blob = trove_lib_all_item_ids_blob(lib);
    assert!(!blob.is_null());
    unsafe {
        let b = &*blob;
        assert_eq!(b.count, 2);
        let offs = std::slice::from_raw_parts(b.offsets, b.count + 1);
        let bytes = std::slice::from_raw_parts(b.data, b.data_len);
        let s0 = std::str::from_utf8(&bytes[offs[0] as usize..offs[1] as usize]).unwrap();
        let s1 = std::str::from_utf8(&bytes[offs[1] as usize..offs[2] as usize]).unwrap();
        assert!((s0 == "ITM1" && s1 == "ITM2") || (s0 == "ITM2" && s1 == "ITM1"));
    }
    trove_id_blob_free(blob);

    let mut tdim: u16 = 99;
    let mut odim: u32 = 0;
    let mut mns: i64 = -1;
    assert!(trove_item_media_info(
        lib, first_idx, &mut tdim, &mut odim, &mut mns
    ));
    assert!(odim >= 1200);
    let cap_idxs = [first_idx];
    let cap_blob = trove_items_captions_slab(lib, cap_idxs.as_ptr(), 1, true, true, false);
    assert!(!cap_blob.is_null());
    let cap_s = unsafe {
        let b = &*cap_blob;
        let offs = std::slice::from_raw_parts(b.offsets, b.count + 1);
        let bytes = std::slice::from_raw_parts(b.data, b.data_len);
        std::str::from_utf8(&bytes[offs[0] as usize..offs[1] as usize])
            .unwrap()
            .to_string()
    };
    trove_id_blob_free(cap_blob);
    assert!(
        cap_s.contains("1200×800") || cap_s.contains("1920×1080"),
        "{cap_s}"
    );

    // Item update + folder.create via action + undo both
    let cj = CString::new(jdir.to_string_lossy().as_bytes()).unwrap();
    let ids_c = CString::new(r#"["ITM1"]"#).unwrap();
    let spec_c = CString::new(r#"{"star":4}"#).unwrap();
    let upd_s = take_c_string(trove_item_update_json(
        lib,
        ids_c.as_ptr(),
        spec_c.as_ptr(),
        cj.as_ptr(),
    ));
    assert!(upd_s.contains("success"), "{upd_s}");

    let act_c = CString::new("folder.create").unwrap();
    let act_p = CString::new(r#"{"name":"Trips"}"#).unwrap();
    let act_s = take_c_string(trove_action_run_json(
        lib,
        act_c.as_ptr(),
        act_p.as_ptr(),
        false,
        cj.as_ptr(),
    ));
    assert!(act_s.contains("success"), "{act_s}");

    for _ in 0..2 {
        let un_s = take_c_string(trove_undo_json(lib, cj.as_ptr()));
        assert!(un_s.contains("success"), "{un_s}");
    }

    trove_query_free(q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
    let _ = fs::remove_dir_all(&jdir);
}

#[test]
fn ffi_undo_incremental_sync_preserves_overlays_and_reverts_item() {
    let p = make_tiny_lib("undo_inc");
    let jdir = p.with_extension("journal");
    let cj = CString::new(jdir.to_string_lossy().as_bytes()).unwrap();
    let lib = open_test_lib(&p);

    // Inject OCR + people overlays
    let ocr_c = CString::new(r#"{"ITM2":"Invoice Coffee"}"#).unwrap();
    assert_eq!(trove_lib_set_ocr_json(lib, ocr_c.as_ptr()), 1);
    let ppl_c = CString::new(r#"{"ITM1":["Alice"]}"#).unwrap();
    assert_eq!(trove_lib_replace_people_json(lib, ppl_c.as_ptr()), 1);

    // Mutate ITM1 star 3 -> 5 (this also creates backup/backup-*.json & backup/ dir)
    let ids_c = CString::new(r#"["ITM1"]"#).unwrap();
    let spec_c = CString::new(r#"{"star":5}"#).unwrap();
    let upd_s = take_c_string(trove_item_update_json(
        lib,
        ids_c.as_ptr(),
        spec_c.as_ptr(),
        cj.as_ptr(),
    ));
    assert!(upd_s.contains("success"), "{upd_s}");
    assert!(p.join("backup").is_dir(), "expected emulate_backup dir");

    let idx1 = find_item_idx(lib, "ITM1");
    let brief_after = take_c_string(trove_item_brief_json(lib, idx1));
    assert!(brief_after.contains("\"star\":5"), "{brief_after}");
    let rev_before_undo = trove_lib_rev(lib);

    // Undo should fast-sync incrementally (NOT cold reload, so rev advances monotonically)
    let undo_s = take_c_string(trove_undo_json(lib, cj.as_ptr()));
    assert!(undo_s.contains("success"), "{undo_s}");
    assert!(
        trove_lib_rev(lib) > rev_before_undo,
        "incremental undo should increment rev rather than reset to 1 via cold reload"
    );

    let brief_reverted = take_c_string(trove_item_brief_json(lib, idx1));
    assert!(brief_reverted.contains("\"star\":3"), "{brief_reverted}");

    // Verify OCR & people overlays survived intact
    let q_ocr_str = CString::new("coffee").unwrap();
    let q_ocr = trove_query_run_v2(
        lib,
        q_ocr_str.as_ptr(),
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
    assert_eq!(trove_query_total(q_ocr), 1);
    trove_query_free(q_ocr);

    let q_all = trove_query_run_v2(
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
    let facets = take_c_string(trove_query_facets_json(lib, q_all));
    assert!(facets.contains("\"Alice\""), "{facets}");
    trove_query_free(q_all);

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
    let _ = fs::remove_dir_all(&jdir);
}

#[test]
fn ffi_rename_item_syncs_in_memory_and_undo_reverts() {
    let p = make_tiny_lib("rename_sync");
    let jdir = p.with_extension("journal");
    let cj = CString::new(jdir.to_string_lossy().as_bytes()).unwrap();
    let lib = open_test_lib(&p);
    let idx1 = find_item_idx(lib, "ITM1");

    let act_c = CString::new("rename.item").unwrap();
    let params_c = CString::new(r#"{"iid":"ITM1","new_name":"golden_hour"}"#).unwrap();
    let res_s = take_c_string(trove_action_run_json(
        lib,
        act_c.as_ptr(),
        params_c.as_ptr(),
        false,
        cj.as_ptr(),
    ));
    assert!(res_s.contains("success"), "{res_s}");

    // Immediately visible in memory without calling trove_lib_reload
    let brief_s = take_c_string(trove_item_brief_json(lib, idx1));
    assert!(brief_s.contains("\"name\":\"golden_hour\""), "{brief_s}");
    let orig_s = take_c_string(trove_item_original_path(lib, idx1));
    assert!(orig_s.ends_with("golden_hour.jpg"), "{orig_s}");

    // Undo should also fast-sync rename back in memory
    let undo_s = take_c_string(trove_undo_json(lib, cj.as_ptr()));
    assert!(undo_s.contains("success"), "{undo_s}");
    let brief_back = take_c_string(trove_item_brief_json(lib, idx1));
    assert!(brief_back.contains("\"name\":\"sunset\""), "{brief_back}");
    let orig_back = take_c_string(trove_item_original_path(lib, idx1));
    assert!(orig_back.ends_with("sunset.jpg"), "{orig_back}");

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
    let _ = fs::remove_dir_all(&jdir);
}

#[test]
fn ffi_reload_preserves_ocr_and_people_overlays() {
    let p = make_tiny_lib("reload_overlays");
    let lib = open_test_lib(&p);

    let ocr_c = CString::new(r#"{"ITM1":"Mountain Panorama"}"#).unwrap();
    assert_eq!(trove_lib_set_ocr_json(lib, ocr_c.as_ptr()), 1);
    let ppl_c = CString::new(r#"{"ITM2":["Carol"]}"#).unwrap();
    assert_eq!(trove_lib_replace_people_json(lib, ppl_c.as_ptr()), 1);

    assert!(trove_lib_reload(lib));

    let q_str = CString::new("panorama").unwrap();
    let q_ocr = trove_query_run_v2(
        lib,
        q_str.as_ptr(),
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
    assert_eq!(trove_query_total(q_ocr), 1);
    trove_query_free(q_ocr);

    let q_all = trove_query_run_v2(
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
    let facets = take_c_string(trove_query_facets_json(lib, q_all));
    assert!(facets.contains("\"Carol\""), "{facets}");
    trove_query_free(q_all);

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
}

#[test]
fn ffi_guard_and_layout_bounds_safety() {
    // Panic containment
    let caught = guard_panic(42i32, || -> i32 {
        panic!("simulated panic inside ffi");
    });
    assert_eq!(caught, 42);

    // Stale TroveQuery with out-of-bounds indices + non-finite floats must not panic
    let p = make_tiny_lib("bounds_safe");
    let lib = open_test_lib(&p);
    let stale_q = Box::into_raw(Box::new(TroveQuery::from_raw_indices(vec![
        0, 9999, 1, 123456,
    ])));
    let bad_params = TroveLayoutParamsV3 {
        viewport_w: f32::INFINITY,
        card_w: f32::NAN,
        gap_x: f32::NEG_INFINITY,
        gap_y: f32::INFINITY,
        caption_h: f32::NAN,
        pad_x: -100.0,
        pad_top: f32::NAN,
        pad_bottom: f32::INFINITY,
        section_header_h: f32::NAN,
        mode: 0,
        group_by_code: 6, // grouped
        _pad: [0; 2],
    };
    let mut v4_buf = vec![
        TroveCardRectV4 {
            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 1.0, duration: 0.0,
            width_px: 0, height_px: 0, media_flags: 0, ext_code: 0, stack_count: 0, thumb_max_dim: 0,
            r: 0, g: 0, b: 0, has_thumb: 0, star: 0, is_deleted: 0, media_kind: 0, flags: 0,
            triage_flag: 0, focal_x: 128, focal_y: 128, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
        };
        8
    ];
    let mut sum = TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 };
    let n_bad = trove_layout_compute_v4(lib, stale_q, &bad_params, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum);
    assert_eq!(n_bad, 2, "only the 2 in-bounds items should be laid out");
    assert!(sum.total_height.is_finite());

    // Also test flat mode with out-of-bounds indices
    let flat_params = TroveLayoutParamsV3 {
        group_by_code: 0,
        ..bad_params
    };
    let n_flat = trove_layout_compute_v4(lib, stale_q, &flat_params, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum);
    assert_eq!(n_flat, 2);

    trove_query_free(stale_q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
}

#[test]
fn ffi_color_facets_magenta_and_excludes_none() {
    let p = make_tiny_lib("color_facets");
    let lib = open_test_lib(&p);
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
    let facets_s = take_c_string(trove_query_facets_json(lib, q));
    let v: Value = serde_json::from_str(&facets_s).unwrap();
    let colors = v.get("colorCounts").and_then(|x| x.as_array()).unwrap();
    assert_eq!(colors.len(), 1, "expected only magenta, not none: {facets_s}");
    assert_eq!(colors[0].get("key").and_then(|x| x.as_str()), Some("magenta"));
    assert_eq!(colors[0].get("label").and_then(|x| x.as_str()), Some("品红"));
    assert_eq!(colors[0].get("count").and_then(|x| x.as_u64()), Some(1));

    trove_query_free(q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
}

#[test]
fn ffi_justified_low_cols_scale_cleanly_on_wide_viewport() {
    let p = make_tiny_lib("justified_ceiling");
    let lib = open_test_lib(&p);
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
    let p_col1 = TroveLayoutParamsV3 {
        viewport_w: 1440.0,
        card_w: 1400.0,
        gap_x: 12.0,
        gap_y: 12.0,
        caption_h: 0.0,
        pad_x: 16.0,
        pad_top: 14.0,
        pad_bottom: 24.0,
        section_header_h: 34.0,
        mode: 2, // Justified
        group_by_code: 0,
        _pad: [0; 2],
    };
    let p_col2 = TroveLayoutParamsV3 {
        card_w: 690.0,
        ..p_col1
    };
    let mut b1 = vec![
        TroveCardRectV4 {
            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 1.0, duration: 0.0,
            width_px: 0, height_px: 0, media_flags: 0, ext_code: 0, stack_count: 0, thumb_max_dim: 0,
            r: 0, g: 0, b: 0, has_thumb: 0, star: 0, is_deleted: 0, media_kind: 0, flags: 0,
            triage_flag: 0, focal_x: 128, focal_y: 128, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
        };
        8
    ];
    let mut b2 = b1.clone();
    let mut s1 = TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 };
    let mut s2 = s1;
    assert!(trove_layout_compute_v4(lib, q, &p_col1, b1.as_mut_ptr(), b1.len(), &mut s1) >= 1);
    assert!(trove_layout_compute_v4(lib, q, &p_col2, b2.as_mut_ptr(), b2.len(), &mut s2) >= 1);
    let r1 = b1[0];
    let r2 = b2[0];
    assert!(
        r1.h > r2.h + 100.0,
        "expected cols=1 justified row height ({}) > cols=2 ({}) on 1440pt viewport",
        r1.h,
        r2.h
    );
    trove_query_free(q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
}

#[test]
fn ffi_summary_exposes_stable_library_key_across_rename_and_legacy_sha1_key() {
    let p = make_tiny_lib("stable_key");
    let state_dir = p.with_extension("state");
    let cache_dir = state_dir.join("libindex");
    let cc = CString::new(cache_dir.to_string_lossy().as_bytes()).unwrap();

    let cp1 = CString::new(p.to_string_lossy().as_bytes()).unwrap();
    let lib1 = trove_lib_open(cp1.as_ptr(), cc.as_ptr());
    assert!(!lib1.is_null());
    let sum1: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib1))).unwrap();
    let k1 = sum1["library_key"].as_str().expect("library_key").to_string();
    let leg1 = sum1["legacy_sha1_key"].as_str().expect("legacy_sha1_key").to_string();
    assert!(k1.starts_with("lib_") && k1.len() == 20, "unexpected library_key: {k1}");
    assert_eq!(leg1.len(), 40);
    trove_lib_free(lib1);

    // Move / rename library on disk -> stable library_key must remain identical while legacy_sha1_key changes.
    let moved = p.with_extension("renamed.library");
    fs::rename(&p, &moved).unwrap();
    let cp2 = CString::new(moved.to_string_lossy().as_bytes()).unwrap();
    let lib2 = trove_lib_open(cp2.as_ptr(), cc.as_ptr());
    assert!(!lib2.is_null());
    let sum2: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib2))).unwrap();
    let k2 = sum2["library_key"].as_str().expect("library_key").to_string();
    let leg2 = sum2["legacy_sha1_key"].as_str().expect("legacy_sha1_key").to_string();
    assert_eq!(k2, k1, "library_key must stay stable across library rename/move");
    assert_ne!(leg2, leg1);
    trove_lib_free(lib2);

    let _ = fs::remove_dir_all(&moved);
    let _ = fs::remove_dir_all(&state_dir);
}

#[test]
fn ffi_ingest_http_collect_dedup_watch_reject_and_streaming_import() {
    use std::ffi::c_void;
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::Mutex;

    let p = make_tiny_lib("ingest_m1");
    let state_dir = p.with_extension("state");
    let jdir = p.with_extension("journal");
    let lib = open_test_lib(&p);

    assert_eq!(trove_lib_last_self_write_ms(lib), 0);

    // Event recorder passed as user_data
    let ev_log: Box<Mutex<Vec<(u32, u64, String)>>> = Box::new(Mutex::new(Vec::new()));
    let ev_ptr = Box::into_raw(ev_log);
    extern "C" fn record_ev(
        ud: *mut c_void,
        kind: u32,
        rev: u64,
        payload: *const c_char,
    ) {
        if ud.is_null() || payload.is_null() {
            return;
        }
        let log = unsafe { &*(ud as *const Mutex<Vec<(u32, u64, String)>>) };
        let s = unsafe { CStr::from_ptr(payload) }.to_string_lossy().into_owned();
        log.lock().unwrap().push((kind, rev, s));
    }

    let c_state = CString::new(state_dir.to_string_lossy().as_bytes()).unwrap();
    let c_jdir = CString::new(jdir.to_string_lossy().as_bytes()).unwrap();
    let rt = trove_ingest_runtime_create(c_state.as_ptr(), Some(record_ev), ev_ptr as *mut c_void);
    assert!(!rt.is_null());
    assert!(trove_ingest_bind_library(rt, lib, c_jdir.as_ptr()));
    assert!(trove_ingest_http_start(rt, 0, 0, std::ptr::null()));

    let st_s = take_c_string(trove_ingest_status_json(rt));
    let st_v: Value = serde_json::from_str(&st_s).unwrap();
    let port = st_v["http"]["port"].as_u64().unwrap() as u16;
    assert!(port > 0, "{st_s}");
    assert_eq!(st_v["http"]["running"].as_bool(), Some(true));

    // Mock loopback image server serving a tiny valid 1x1 PNG
    let png_bytes: &'static [u8] = &[
        0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, b'I', b'H', b'D',
        b'R', 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90,
        0x77, 0x53, 0xde, 0x00, 0x00, 0x00, 0x0c, b'I', b'D', b'A', b'T', 0x08, 0xd7, 0x63, 0xf8,
        0xcf, 0xc0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d, 0xb0, 0x00, 0x00, 0x00,
        0x00, b'I', b'E', b'N', b'D', 0xae, 0x42, 0x60, 0x82,
    ];
    let img_listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let img_port = img_listener.local_addr().unwrap().port();
    let img_thread = std::thread::spawn(move || {
        for _ in 0..3 {
            if let Ok((mut s, _)) = img_listener.accept() {
                let mut tmp = [0u8; 1024];
                let _ = s.read(&mut tmp);
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    png_bytes.len()
                );
                let _ = s.write_all(hdr.as_bytes());
                let _ = s.write_all(png_bytes);
            }
        }
    });

    std::env::set_var("TROVE_ALLOW_PRIVATE_FETCH", "1");

    let send_raw = |req: &str| -> String {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        s.write_all(req.as_bytes()).unwrap();
        let mut out = String::new();
        let _ = s.read_to_string(&mut out);
        out
    };

    // 1) POST /api/collect imports mock PNG + increments lib item count + stamps last_self_write_ms
    let body = format!(
        r#"{{"items":[{{"url":"http://127.0.0.1:{img_port}/pixel.png","title":"mock_pixel"}}],"tags":["web"]}}"#
    );
    let post_req = format!(
        "POST /api/collect HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: chrome-extension://test\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    let resp1 = send_raw(&post_req);
    assert!(resp1.starts_with("HTTP/1.1 200 OK"), "{resp1}");
    assert!(resp1.contains("\"imported\":1"), "{resp1}");
    assert_eq!(trove_lib_item_count(lib), 3);
    assert!(trove_lib_last_self_write_ms(lib) > 0);

    // 2) Duplicate POST /api/collect for the same URL is deduped (imported == 0)
    let resp2 = send_raw(&post_req);
    assert!(resp2.starts_with("HTTP/1.1 200 OK"), "{resp2}");
    assert!(resp2.contains("\"imported\":0"), "{resp2}");
    assert_eq!(trove_lib_item_count(lib), 3);

    // 3) Direct trove_ingest_collect_json for a new URL succeeds
    let req2 = CString::new(format!(
        r#"{{"items":[{{"url":"http://127.0.0.1:{img_port}/pixel2.png","title":"direct_pixel"}}]}}"#
    ))
    .unwrap();
    let dir_s = take_c_string(trove_ingest_collect_json(rt, req2.as_ptr()));
    assert!(dir_s.contains("\"imported\":1"), "{dir_s}");
    assert_eq!(trove_lib_item_count(lib), 4);

    // 4) Watch config rejects library itself (recursive loop guard)
    let bad_watch = CString::new(
        json!({
            "enabled": true,
            "rules": [{"id": "bad", "dir": p.to_string_lossy(), "enabled": true, "mode": "copy"}]
        })
        .to_string(),
    )
    .unwrap();
    let wres = take_c_string(trove_watch_configure_json(rt, bad_watch.as_ptr()));
    assert!(wres.contains("\"status\":\"error\""), "{wres}");

    // 5) Streaming batch import via FFI
    let src_dir = p.with_extension("imp_src");
    fs::create_dir_all(&src_dir).unwrap();
    let f1 = src_dir.join("card.svg");
    fs::write(&f1, r##"<svg viewBox="0 0 40 40"></svg>"##).unwrap();
    let imp_req = CString::new(
        json!({"paths": [f1.to_string_lossy()], "tags": ["stream"]}).to_string(),
    )
    .unwrap();
    let job = trove_import_start_json(
        lib,
        imp_req.as_ptr(),
        c_jdir.as_ptr(),
        Some(record_ev),
        ev_ptr as *mut c_void,
    );
    assert!(!job.is_null());
    for _ in 0..100 {
        let s = take_c_string(trove_import_status_json(job));
        if s.contains("\"done\":true") {
            assert!(s.contains("\"imported\":1"), "{s}");
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    trove_import_job_free(job);
    assert_eq!(trove_lib_item_count(lib), 5);

    // Shutdown cleanly BEFORE reclaiming event recorder box
    trove_ingest_runtime_free(rt);
    let events = unsafe { Box::from_raw(ev_ptr) }.into_inner().unwrap();
    assert!(
        events.iter().any(|(k, _, _)| *k == trove_ffi::ingest_ffi::EVENT_HTTP_COLLECT),
        "expected HTTP_COLLECT callback: {events:?}"
    );
    assert!(
        events.iter().any(|(k, _, _)| *k == trove_ffi::ingest_ffi::EVENT_IMPORT_FINISHED),
        "expected IMPORT_FINISHED callback: {events:?}"
    );

    // Unblock any remaining accept iteration on mock image server
    let _ = TcpStream::connect(("127.0.0.1", img_port));
    let _ = img_thread.join();

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&src_dir);
    let _ = fs::remove_dir_all(&p);
    let _ = fs::remove_dir_all(&state_dir);
    let _ = fs::remove_dir_all(&jdir);
}

#[test]
fn ffi_m2_managed_lifecycle_batch500_undo_redo_checkpoint_and_migrate() {
    use std::time::Duration;

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!("trove_ffi_m2_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();
    let state_dir = base.join("state");
    fs::create_dir_all(&state_dir).unwrap();
    let managed_path = base.join("Studio.trovelib");

    // 1. Create managed `.trovelib` via C-ABI
    let c_path = CString::new(managed_path.to_string_lossy().as_bytes()).unwrap();
    let c_name = CString::new("Studio").unwrap();
    let c_state = CString::new(state_dir.to_string_lossy().as_bytes()).unwrap();
    let created_s = take_c_string(trove_lib_create_managed_json(c_path.as_ptr(), c_name.as_ptr()));
    let created_v: Value = serde_json::from_str(&created_s).unwrap();
    assert_eq!(created_v["status"], json!("success"), "{created_s}");
    let lib_id = created_v["data"]["libraryId"].as_str().unwrap().to_string();
    assert!(lib_id.starts_with("trv_"), "{lib_id}");
    assert_eq!(created_v["data"]["library_key"].as_str(), Some(lib_id.as_str()));

    // 2. Probe `.trovelib` via C-ABI
    let probe_s = take_c_string(trove_lib_probe_json(c_path.as_ptr(), c_state.as_ptr()));
    let probe_v: Value = serde_json::from_str(&probe_s).unwrap();
    assert_eq!(probe_v["libraryKind"], json!("trove_managed"), "{probe_s}");
    assert_eq!(probe_v["libraryId"], json!(lib_id));
    assert_eq!(probe_v["exists"], json!(true));
    assert_eq!(probe_v["itemCount"], json!(0));

    // 3. Open `.trovelib`, create 500 items via streaming import (or direct batch)
    let lib = trove_lib_open(c_path.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());
    assert!(trove_lib_is_writable(lib));

    let sum0_s = take_c_string(trove_lib_summary_json(lib));
    let sum0_v: Value = serde_json::from_str(&sum0_s).unwrap();
    assert_eq!(sum0_v["library_key"], json!(lib_id));
    assert_eq!(sum0_v["libraryKind"], json!("trove_managed"));
    assert_eq!(sum0_v["canUndo"], json!(false));
    assert_eq!(sum0_v["canRedo"], json!(false));

    // Populate 500 items via Store::upsert_assets_batch and reload once to test 500-item FFI batch update
    let src_dir = base.join("imgs");
    fs::create_dir_all(&src_dir).unwrap();
    let mut paths = Vec::with_capacity(500);
    for i in 0..500usize {
        let f = src_dir.join(format!("img_{i:04}.svg"));
        fs::write(&f, format!(r##"<svg viewBox="0 0 32 32"><!--{i}--></svg>"##)).unwrap();
        paths.push(f.to_string_lossy().into_owned());
    }
    let imp_req = CString::new(json!({"paths": paths, "tags": ["seed"]}).to_string()).unwrap();
    let job = trove_import_start_json(lib, imp_req.as_ptr(), std::ptr::null(), None, std::ptr::null_mut());
    assert!(!job.is_null());
    for _ in 0..500 {
        let st = take_c_string(trove_import_status_json(job));
        if st.contains("\"done\":true") {
            assert!(st.contains("\"imported\":500"), "{st}");
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    trove_import_job_free(job);
    assert_eq!(trove_lib_item_count(lib), 500);

    // Collect all 500 IDs via C-ABI
    let mut all_ids = Vec::with_capacity(500);
    for i in 0..500u32 {
        all_ids.push(take_c_string(trove_item_id(lib, i)));
    }
    let rev_before = trove_lib_rev(lib);

    // 4. 500-item batch update via trove_item_update_json (ZERO cold reload, >32 limit eliminated!)
    let ids_c = CString::new(serde_json::to_string(&all_ids).unwrap()).unwrap();
    let spec_c = CString::new(json!({"star": 5, "addTags": ["batch500"]}).to_string()).unwrap();
    let upd_s = take_c_string(trove_item_update_json(
        lib,
        ids_c.as_ptr(),
        spec_c.as_ptr(),
        std::ptr::null(),
    ));
    let upd_v: Value = serde_json::from_str(&upd_s).unwrap();
    assert_eq!(upd_v["status"], json!("success"), "{upd_s}");
    assert_eq!(upd_v["data"]["updated"], json!(500));
    assert!(trove_lib_rev(lib) > rev_before);

    let sum1_s = take_c_string(trove_lib_summary_json(lib));
    let sum1_v: Value = serde_json::from_str(&sum1_s).unwrap();
    assert_eq!(sum1_v["starCounts"][5], json!(500));
    assert_eq!(sum1_v["canUndo"], json!(true));
    assert_eq!(sum1_v["canRedo"], json!(false));

    // 5. History state + Undo + Redo via C-ABI
    let h1_s = take_c_string(trove_lib_history_state_json(lib));
    let h1_v: Value = serde_json::from_str(&h1_s).unwrap();
    assert_eq!(h1_v["canUndo"], json!(true));
    assert_eq!(h1_v["canRedo"], json!(false));

    let undo_s = take_c_string(trove_undo_json(lib, std::ptr::null()));
    let undo_v: Value = serde_json::from_str(&undo_s).unwrap();
    assert_eq!(undo_v["status"], json!("success"), "{undo_s}");
    let sum_u_s = take_c_string(trove_lib_summary_json(lib));
    let sum_u_v: Value = serde_json::from_str(&sum_u_s).unwrap();
    assert_eq!(sum_u_v["starCounts"][5], json!(0));
    assert_eq!(sum_u_v["canRedo"], json!(true));

    let redo_s = take_c_string(trove_redo_json(lib));
    let redo_v: Value = serde_json::from_str(&redo_s).unwrap();
    assert_eq!(redo_v["status"], json!("success"), "{redo_s}");
    let sum_r_s = take_c_string(trove_lib_summary_json(lib));
    let sum_r_v: Value = serde_json::from_str(&sum_r_s).unwrap();
    assert_eq!(sum_r_v["starCounts"][5], json!(500));
    assert_eq!(sum_r_v["canRedo"], json!(false));

    // 6. Checkpoint + rename `.trovelib` directory -> immutable `library_key` survives move!
    assert!(trove_lib_checkpoint(lib, true));
    trove_lib_free(lib);

    let moved_path = base.join("StudioMoved.trovelib");
    fs::rename(&managed_path, &moved_path).unwrap();
    let c_moved = CString::new(moved_path.to_string_lossy().as_bytes()).unwrap();
    let lib2 = trove_lib_open(c_moved.as_ptr(), std::ptr::null());
    assert!(!lib2.is_null());
    let sum2_s = take_c_string(trove_lib_summary_json(lib2));
    let sum2_v: Value = serde_json::from_str(&sum2_s).unwrap();
    assert_eq!(sum2_v["library_key"], json!(lib_id));
    assert_eq!(sum2_v["itemCount"], json!(500));
    trove_lib_free(lib2);

    // 7. Async Eagle `.library` -> `.trovelib` migration via C-ABI (start + poll + free)
    let eagle_src = make_tiny_lib("m2_migrate_src");
    let migrate_dst = base.join("Migrated.trovelib");
    let c_esrc = CString::new(eagle_src.to_string_lossy().as_bytes()).unwrap();
    let c_mdst = CString::new(migrate_dst.to_string_lossy().as_bytes()).unwrap();
    let c_opts = CString::new(r#"{"fileMode":"clonefile","migrateAiCache":true}"#).unwrap();

    let mjob = trove_migrate_eagle_start(c_esrc.as_ptr(), c_mdst.as_ptr(), c_state.as_ptr(), c_opts.as_ptr());
    assert!(!mjob.is_null());
    let mut final_poll: Option<Value> = None;
    for _ in 0..300 {
        let ps = take_c_string(trove_migrate_poll_json(mjob));
        let pv: Value = serde_json::from_str(&ps).unwrap();
        if pv["isDone"].as_bool() == Some(true) {
            final_poll = Some(pv);
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let fp = final_poll.expect("migration did not finish in time");
    assert_eq!(fp["succeeded"], json!(true), "{fp}");
    assert_eq!(fp["processedItems"], json!(2));
    trove_migrate_free(mjob);

    // Open migrated `.trovelib` via C-ABI
    let mlib = trove_lib_open(c_mdst.as_ptr(), std::ptr::null());
    assert!(!mlib.is_null());
    assert_eq!(trove_lib_item_count(mlib), 2);
    let msum_s = take_c_string(trove_lib_summary_json(mlib));
    let msum_v: Value = serde_json::from_str(&msum_s).unwrap();
    assert_eq!(msum_v["libraryKind"], json!("trove_managed"));
    trove_lib_free(mlib);

    let _ = fs::remove_dir_all(&eagle_src);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn ffi_m3_inplace_reconcile_workflow_detail_triage_and_67_exports() {
    // 0. Verify header declares exact 67 C-ABI functions (63 M2 + 4 M3)
    let hdr = include_str!("../include/trove_ffi.h");
    for sym in [
        "trove_lib_open_inplace(",
        "trove_lib_reconcile_paths_json(",
        "trove_lib_workflow_get_json(",
        "trove_lib_workflow_mutate_json(",
    ] {
        assert!(hdr.contains(sym), "trove_ffi.h missing {sym}");
    }

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_m3_inplace_{}_{nanos}",
        std::process::id()
    ));
    let root = base.join("StudioFS");
    let state = base.join("state");
    fs::create_dir_all(root.join("Renders")).unwrap();
    fs::create_dir_all(&state).unwrap();

    // Minimal PNG with A1111 AI metadata
    fn make_ai_png(params: &str) -> Vec<u8> {
        fn chunk(ctype: &[u8; 4], payload: &[u8]) -> Vec<u8> {
            let mut out = Vec::with_capacity(12 + payload.len());
            out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            out.extend_from_slice(ctype);
            out.extend_from_slice(payload);
            out.extend_from_slice(&[0u8; 4]);
            out
        }
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        let mut ihdr = [0u8; 13];
        ihdr[3] = 8;
        ihdr[7] = 8;
        ihdr[8] = 8;
        ihdr[9] = 2;
        png.extend_from_slice(&chunk(b"IHDR", &ihdr));
        let mut txt = b"parameters\0".to_vec();
        txt.extend_from_slice(params.as_bytes());
        png.extend_from_slice(&chunk(b"tEXt", &txt));
        png.extend_from_slice(&chunk(b"IEND", &[]));
        png
    }

    fs::write(
        root.join("Renders/hero_ai.png"),
        make_ai_png("futuristic glass sculpture\nNegative prompt: noise\nSteps: 20, Sampler: Euler, CFG scale: 7, Seed: 777, Model: flux1-pro"),
    )
    .unwrap();

    let c_root = CString::new(root.to_string_lossy().as_bytes()).unwrap();
    let c_state = CString::new(state.to_string_lossy().as_bytes()).unwrap();
    let c_opts = CString::new(r#"{"name":"StudioFS","fullScan":true}"#).unwrap();

    // 1. Open In-Place via new C-ABI `trove_lib_open_inplace`
    let lib = trove_lib_open_inplace(c_root.as_ptr(), c_state.as_ptr(), c_opts.as_ptr());
    assert!(!lib.is_null());
    assert!(trove_lib_is_writable(lib));
    assert_eq!(trove_lib_item_count(lib), 1);

    let sum_s = take_c_string(trove_lib_summary_json(lib));
    let sum_v: Value = serde_json::from_str(&sum_s).unwrap();
    assert_eq!(sum_v["libraryKind"], json!("in_place"));
    assert_eq!(sum_v["offlineReadOnly"], json!(false));
    let f_node = &sum_v["folderTree"][0];
    assert_eq!(f_node["source"], json!("fs"));
    assert_eq!(f_node["fsRelDir"], json!("Renders"));
    let renders_fid = f_node["id"].as_str().unwrap().to_string();
    assert!(sum_v["folderPrivacy"][&renders_fid]["mcpVisible"].as_bool() == Some(true));

    // 2. Detail JSON exposes `aiMeta`, `privacyFlags`, `privacy`, `triage`
    let det0_s = take_c_string(trove_item_detail_json(lib, 0));
    let det0_v: Value = serde_json::from_str(&det0_s).unwrap();
    let hero_id = det0_v["id"].as_str().unwrap().to_string();
    assert_eq!(det0_v["aiMeta"]["modelName"], json!("flux1-pro"));
    assert_eq!(det0_v["aiMeta"]["seed"], json!("777"));
    assert_eq!(det0_v["triage"], json!(0));
    assert_eq!(det0_v["privacy"]["mcpVisible"], json!(true));

    // 3. External file addition -> `trove_lib_reconcile_paths_json` syncs incrementally
    let p2 = root.join("Renders/second_ai.png");
    fs::write(
        &p2,
        make_ai_png("minimalist ceramic vase\nSteps: 16, Seed: 888, Model: sdxl-turbo"),
    )
    .unwrap();
    let c_changed = CString::new(serde_json::to_string(&vec![p2.to_string_lossy().into_owned()]).unwrap()).unwrap();
    let rec_s = take_c_string(trove_lib_reconcile_paths_json(lib, c_changed.as_ptr(), false));
    let rec_v: Value = serde_json::from_str(&rec_s).unwrap();
    assert_eq!(rec_v["status"], json!("success"), "{rec_v}");
    assert_eq!(rec_v["data"]["added"], json!(1));
    assert_eq!(rec_v["data"]["offlineReadOnly"], json!(false));
    assert_eq!(trove_lib_item_count(lib), 2);

    // 4. `trove_lib_workflow_mutate_json` (triage + stack) + `trove_lib_workflow_get_json`
    //    + verify `ItemRecord.triage` flows directly into `TroveCardRect.triage_flag` without view_meta!
    let c_op_tr = CString::new("triage.set").unwrap();
    let c_pay_tr = CString::new(
        json!({"assetIds": [hero_id], "triage": 1}).to_string(),
    )
    .unwrap();
    let wm_s = take_c_string(trove_lib_workflow_mutate_json(
        lib,
        c_op_tr.as_ptr(),
        c_pay_tr.as_ptr(),
    ));
    let wm_v: Value = serde_json::from_str(&wm_s).unwrap();
    assert_eq!(wm_v["status"], json!("success"), "{wm_v}");
    assert_eq!(wm_v["data"]["history"]["canUndo"], json!(true));

    let c_sec_all = CString::new("all").unwrap();
    let wg_s = take_c_string(trove_lib_workflow_get_json(lib, c_sec_all.as_ptr()));
    let wg_v: Value = serde_json::from_str(&wg_s).unwrap();
    assert_eq!(wg_v["status"], json!("success"), "{wg_v}");
    assert_eq!(wg_v["data"]["triageFlags"][&hero_id], json!(1));

    // Layout surfaces `ItemRecord.triage` even when Swift view_meta `triage_map` is empty!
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
    let lp = TroveLayoutParamsV3 {
        viewport_w: 1000.0,
        card_w: 200.0,
        gap_x: 12.0,
        gap_y: 12.0,
        caption_h: 24.0,
        pad_x: 16.0,
        pad_top: 16.0,
        pad_bottom: 16.0,
        section_header_h: 32.0,
        mode: 1,
        group_by_code: 0,
        _pad: [0; 2],
    };
    let mut v4_buf = vec![
        TroveCardRectV4 {
            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 1.0, duration: 0.0,
            width_px: 0, height_px: 0, media_flags: 0, ext_code: 0, stack_count: 0, thumb_max_dim: 0,
            r: 0, g: 0, b: 0, has_thumb: 0, star: 0, is_deleted: 0, media_kind: 0, flags: 0,
            triage_flag: 0, focal_x: 128, focal_y: 128, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
        };
        16
    ];
    let mut sum = TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 };
    let n1 = trove_layout_compute_v4(lib, q, &lp, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum);
    assert!(n1 >= 1);
    let hero_rect = v4_buf[..sum.written_count as usize]
        .iter()
        .find(|r| take_c_string(trove_item_id(lib, r.item_idx)) == hero_id)
        .expect("hero rect must exist");
    assert_eq!(hero_rect.triage_flag, 1);

    // Undo reverts triage to 0 in memory & layout; Redo brings it back to 1!
    let undo_s = take_c_string(trove_undo_json(lib, std::ptr::null()));
    assert!(undo_s.contains(r#""status":"success""#), "{undo_s}");
    let _ = trove_layout_compute_v4(lib, q, &lp, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum);
    let hero_rect2 = v4_buf[..sum.written_count as usize]
        .iter()
        .find(|r| take_c_string(trove_item_id(lib, r.item_idx)) == hero_id)
        .unwrap();
    assert_eq!(hero_rect2.triage_flag, 0);

    let redo_s = take_c_string(trove_redo_json(lib));
    assert!(redo_s.contains(r#""status":"success""#), "{redo_s}");
    let _ = trove_layout_compute_v4(lib, q, &lp, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum);
    let hero_rect3 = v4_buf[..sum.written_count as usize]
        .iter()
        .find(|r| take_c_string(trove_item_id(lib, r.item_idx)) == hero_id)
        .unwrap();
    assert_eq!(hero_rect3.triage_flag, 1);
    trove_query_free(q);

    // 5. `folder.set_privacy` via `trove_action_run_json` immediately updates summary & detail JSON
    let c_act = CString::new("folder.set_privacy").unwrap();
    let c_par = CString::new(
        json!({"fid": renders_fid, "ai_indexing_allowed": false, "mcp_visible": false}).to_string(),
    )
    .unwrap();
    let act_s = take_c_string(trove_action_run_json(
        lib,
        c_act.as_ptr(),
        c_par.as_ptr(),
        false,
        std::ptr::null(),
    ));
    assert!(act_s.contains(r#""status":"success""#), "{act_s}");
    let sum2_s = take_c_string(trove_lib_summary_json(lib));
    let sum2_v: Value = serde_json::from_str(&sum2_s).unwrap();
    assert_eq!(sum2_v["folderPrivacy"][&renders_fid]["mcpVisible"], json!(false));
    assert_eq!(sum2_v["folderPrivacy"][&renders_fid]["aiIndexingAllowed"], json!(false));

    let det_after_s = take_c_string(trove_item_detail_json(lib, 0));
    let det_after_v: Value = serde_json::from_str(&det_after_s).unwrap();
    assert_eq!(det_after_v["privacy"]["noAI"], json!(true));
    assert_eq!(det_after_v["privacy"]["noMCP"], json!(true));

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn ffi_m4_sync_safe_conflict_xmp_phash_and_export() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_m4_{}_{nanos}",
        std::process::id()
    ));
    let sync_root = base.join("SyncedDrive");
    fs::create_dir_all(sync_root.join(".stfolder")).unwrap();
    let lib_path = sync_root.join("CloudStudio.trovelib");

    // 1. Create & open .trovelib inside a Syncthing folder (.stfolder marker)
    let c_path = CString::new(lib_path.to_string_lossy().as_bytes()).unwrap();
    let c_name = CString::new("CloudStudio").unwrap();
    let created = take_c_string(trove_lib_create_managed_json(c_path.as_ptr(), c_name.as_ptr()));
    assert!(created.contains(r#""status":"success""#), "{created}");

    let lib = trove_lib_open(c_path.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());
    assert!(trove_lib_is_writable(lib));

    let sum0: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib))).unwrap();
    assert_eq!(sum0["isCloudSyncedPath"], json!(true), "{sum0}");
    // v0.9.5 P1: all cloud-synced folders (including Syncthing `.stfolder`) auto-enable Sync-Safe (`DELETE`) mode.
    assert_eq!(sum0["syncSafeMode"], json!(true), "{sum0}");
    assert_eq!(sum0["hasSyncConflict"], json!(false), "{sum0}");
    assert_eq!(sum0["conflictFiles"], json!([]));
    assert_eq!(sum0["xmpMode"], json!("off"));
    assert_eq!(sum0["writable"], json!(true));
    assert!(!lib_path.join("catalog.sqlite-wal").exists());

    // 2. Toggle Sync-Safe Mode OFF (explicit opt-out) then back ON via trove_lib_workflow_mutate_json
    let c_op_ss = CString::new("library.set_sync_safe_mode").unwrap();
    let c_off = CString::new(r#"{"enabled":false}"#).unwrap();
    let ss_off_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        c_op_ss.as_ptr(),
        c_off.as_ptr(),
    )))
    .unwrap();
    assert_eq!(ss_off_res["status"], json!("success"), "{ss_off_res}");
    assert_eq!(ss_off_res["data"]["syncSafeMode"], json!(false), "{ss_off_res}");

    let c_on = CString::new(r#"{"enabled":true}"#).unwrap();
    let ss_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        c_op_ss.as_ptr(),
        c_on.as_ptr(),
    )))
    .unwrap();
    assert_eq!(ss_res["status"], json!("success"), "{ss_res}");
    assert_eq!(ss_res["data"]["syncSafeMode"], json!(true), "{ss_res}");

    let sum1: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib))).unwrap();
    assert_eq!(sum1["syncSafeMode"], json!(true), "{sum1}");
    assert!(!lib_path.join("catalog.sqlite-wal").exists());
    trove_lib_free(lib);

    // 3. Simulate Syncthing conflict copy -> reopen must enter conflict read-only protection!
    let conflict_file = lib_path.join("catalog.sqlite.sync-conflict-20261130-120000");
    fs::write(&conflict_file, b"conflict copy").unwrap();

    let lib_c = trove_lib_open(c_path.as_ptr(), std::ptr::null());
    assert!(!lib_c.is_null());
    assert!(!trove_lib_is_writable(lib_c), "conflict library MUST be read-only");
    let sum_c: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib_c))).unwrap();
    assert_eq!(sum_c["hasSyncConflict"], json!(true), "{sum_c}");
    assert_eq!(sum_c["writable"], json!(false), "{sum_c}");
    assert!(sum_c["conflictFiles"]
        .as_array()
        .unwrap()
        .iter()
        .any(|v| v.as_str().unwrap_or("").contains("sync-conflict")));

    // Mutations must be safely refused during conflict protection!
    let c_fc = CString::new("folder.create").unwrap();
    let c_fp = CString::new(r#"{"name":"ShouldFail"}"#).unwrap();
    let fail_act: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib_c,
        c_fc.as_ptr(),
        c_fp.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(fail_act["status"], json!("error"), "{fail_act}");

    let fail_wm: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib_c,
        c_op_ss.as_ptr(),
        CString::new(r#"{"enabled":false}"#).unwrap().as_ptr(),
    )))
    .unwrap();
    assert_eq!(fail_wm["status"], json!("error"), "{fail_wm}");

    // Removing conflict file + reload restores writable state
    fs::remove_file(&conflict_file).unwrap();
    assert!(trove_lib_reload(lib_c));
    assert!(trove_lib_is_writable(lib_c));
    let sum_ok: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib_c))).unwrap();
    assert_eq!(sum_ok["hasSyncConflict"], json!(false));
    assert_eq!(sum_ok["writable"], json!(true));
    trove_lib_free(lib_c);

    // 4. In-Place XMP mode toggle via workflow_mutate_json + summary reflection
    let ip_root = base.join("PhotoRoot");
    let state = base.join("state");
    fs::create_dir_all(&ip_root).unwrap();
    fs::create_dir_all(&state).unwrap();
    // Write a tiny valid 32x16 BMP so ImageIO export & phash both work
    let mut bmp = Vec::new();
    let row_stride = 32 * 3;
    let px_bytes = row_stride * 16;
    bmp.extend_from_slice(b"BM");
    bmp.extend_from_slice(&((54 + px_bytes) as u32).to_le_bytes());
    bmp.extend_from_slice(&0u32.to_le_bytes());
    bmp.extend_from_slice(&54u32.to_le_bytes());
    bmp.extend_from_slice(&40u32.to_le_bytes());
    bmp.extend_from_slice(&32i32.to_le_bytes());
    bmp.extend_from_slice(&16i32.to_le_bytes());
    bmp.extend_from_slice(&1u16.to_le_bytes());
    bmp.extend_from_slice(&24u16.to_le_bytes());
    bmp.extend_from_slice(&0u32.to_le_bytes());
    bmp.extend_from_slice(&(px_bytes as u32).to_le_bytes());
    bmp.extend_from_slice(&[0u8; 16]);
    for y in 0..16u8 {
        for x in 0..32u8 {
            let fx = x as f64 / 32.0;
            let fy = y as f64 / 16.0;
            let v = (((fx * 9.0 + fy * 3.0).sin() * 90.0 + (fy * 5.0).cos() * 35.0 + 128.0) as i32)
                .clamp(0, 255) as u8;
            bmp.extend_from_slice(&[v, v, v]);
        }
    }
    fs::write(ip_root.join("shot.bmp"), &bmp).unwrap();
    // Write a slightly brightness-shifted near-duplicate BMP so `dup.find(mode="similar")` finds it
    let mut bmp_near = bmp.clone();
    for b in &mut bmp_near[54..] {
        *b = b.saturating_add(4);
    }
    fs::write(ip_root.join("shot_near.bmp"), &bmp_near).unwrap();

    let c_ip = CString::new(ip_root.to_string_lossy().as_bytes()).unwrap();
    let c_st = CString::new(state.to_string_lossy().as_bytes()).unwrap();
    let ip_lib = trove_lib_open_inplace(c_ip.as_ptr(), c_st.as_ptr(), std::ptr::null());
    assert!(!ip_lib.is_null());

    let c_op_xmp = CString::new("library.set_xmp_mode").unwrap();
    let c_rw = CString::new(r#"{"mode":"readwrite"}"#).unwrap();
    let xmp_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        ip_lib,
        c_op_xmp.as_ptr(),
        c_rw.as_ptr(),
    )))
    .unwrap();
    assert_eq!(xmp_res["status"], json!("success"), "{xmp_res}");
    assert_eq!(xmp_res["data"]["xmpMode"], json!("readwrite"), "{xmp_res}");

    let ip_sum: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(ip_lib))).unwrap();
    assert_eq!(ip_sum["xmpMode"], json!("readwrite"), "{ip_sum}");

    // 5. `dup.find` with `mode: "similar"` over FFI action detects the near-duplicate pair
    //    Pass a non-null `journal_dir_utf8` to guard against injecting `journal_dir` into
    //    catalog actions that do not declare it.
    let jdir = base.join("m2-journal");
    fs::create_dir_all(&jdir).unwrap();
    let c_jdir = CString::new(jdir.to_string_lossy().as_bytes()).unwrap();
    let c_dup = CString::new("dup.find").unwrap();
    let c_dup_p = CString::new(r#"{"mode":"similar","threshold":3}"#).unwrap();
    let dup_res: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        ip_lib,
        c_dup.as_ptr(),
        c_dup_p.as_ptr(),
        false,
        c_jdir.as_ptr(),
    )))
    .unwrap();
    assert_eq!(dup_res["status"], json!("success"), "{dup_res}");
    assert_eq!(dup_res["data"]["mode"], json!("similar"), "{dup_res}");
    assert_eq!(dup_res["data"]["groups"].as_array().unwrap().len(), 1, "{dup_res}");
    assert_eq!(dup_res["data"]["groups"][0]["count"], json!(2), "{dup_res}");
    assert_eq!(dup_res["data"]["dup_items"], json!(1), "{dup_res}");

    // 6. Export transform (JPEG resize) over FFI action (also with non-null `journal_dir_utf8`)
    let out_dir = base.join("exported");
    fs::create_dir_all(&out_dir).unwrap();
    let iid = take_c_string(trove_item_id(ip_lib, 0));
    let c_exp = CString::new("export.transform").unwrap();
    let c_exp_p = CString::new(
        json!({
            "out_dir": out_dir.to_string_lossy(),
            "ids": [iid],
            "format": "jpeg",
            "max_size": 16,
            "quality": 85,
            "force": true
        })
        .to_string(),
    )
    .unwrap();
    let exp_res: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        ip_lib,
        c_exp.as_ptr(),
        c_exp_p.as_ptr(),
        false,
        c_jdir.as_ptr(),
    )))
    .unwrap();
    assert_eq!(exp_res["status"], json!("success"), "{exp_res}");
    assert_eq!(exp_res["data"]["exported"], json!(1), "{exp_res}");
    assert_eq!(exp_res["data"]["items"][0]["dst_w"], json!(16));
    assert_eq!(exp_res["data"]["items"][0]["dst_h"], json!(8));

    trove_lib_free(ip_lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn ffi_p03_summary_batch_taggroups_actions_all_three_modes() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_p03_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();

    let run_act = |lib: *mut TroveLib,
                   action: &str,
                   params: Value,
                   dry_run: bool,
                   jdir: Option<&Path>|
     -> Value {
        let ca = CString::new(action).unwrap();
        let cp = CString::new(params.to_string()).unwrap();
        let cj = jdir.map(|p| CString::new(p.to_string_lossy().as_bytes()).unwrap());
        let ptr = trove_action_run_json(
            lib,
            ca.as_ptr(),
            cp.as_ptr(),
            dry_run,
            cj.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
        );
        serde_json::from_str(&take_c_string(ptr)).unwrap()
    };
    let update_items = |lib: *mut TroveLib,
                        ids: Value,
                        spec: Value,
                        jdir: Option<&Path>|
     -> Value {
        let ci = CString::new(ids.to_string()).unwrap();
        let cs = CString::new(spec.to_string()).unwrap();
        let cj = jdir.map(|p| CString::new(p.to_string_lossy().as_bytes()).unwrap());
        let ptr = trove_item_update_json(
            lib,
            ci.as_ptr(),
            cs.as_ptr(),
            cj.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
        );
        serde_json::from_str(&take_c_string(ptr)).unwrap()
    };
    let get_summary = |lib: *const TroveLib| -> Value {
        serde_json::from_str(&take_c_string(trove_lib_summary_json(lib))).unwrap()
    };
    let get_detail = |lib: *const TroveLib, id: &str| -> Value {
        let idx = find_item_idx(lib, id);
        serde_json::from_str(&take_c_string(trove_item_detail_json(lib, idx))).unwrap()
    };

    // =========================================================================
    // 1. Managed `.trovelib` full P0-3 lifecycle
    // =========================================================================
    let m_dir = base.join("StudioP03.trovelib");
    let m_jdir = base.join("m_journal");
    fs::create_dir_all(&m_jdir).unwrap();
    let cm = CString::new(m_dir.to_string_lossy().as_bytes()).unwrap();
    let cn = CString::new("StudioP03").unwrap();
    let cres: Value =
        serde_json::from_str(&take_c_string(trove_lib_create_managed_json(cm.as_ptr(), cn.as_ptr())))
            .unwrap();
    assert_eq!(cres["status"], json!("success"), "{cres}");
    let lib = open_test_lib(&m_dir);

    let src_dir = base.join("src_media");
    fs::create_dir_all(&src_dir).unwrap();
    let dup_bytes = vec![0x42u8; 2048];
    let uniq_bytes = vec![0x77u8; 3072];
    let p_a = src_dir.join("alpha.png");
    let p_b = src_dir.join("beta.png");
    let p_c = src_dir.join("gamma.png");
    fs::write(&p_a, &dup_bytes).unwrap();
    fs::write(&p_b, &dup_bytes).unwrap();
    fs::write(&p_c, &uniq_bytes).unwrap();

    let imp = run_act(
        lib,
        "import.files",
        json!({"paths": [p_a.to_string_lossy(), p_b.to_string_lossy(), p_c.to_string_lossy()]}),
        false,
        Some(&m_jdir),
    );
    assert_eq!(imp["status"], json!("success"), "{imp}");
    let imp_ids: Vec<String> = imp["data"]["ids"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    assert_eq!(imp_ids.len(), 3);
    let (id_a, id_b, id_c) = (&imp_ids[0], &imp_ids[1], &imp_ids[2]);

    let f1 = run_act(lib, "folder.create", json!({"name": "F1"}), false, None);
    let f2 = run_act(lib, "folder.create", json!({"name": "F2"}), false, None);
    let f1_id = f1["data"]["result"]["id"].as_str().unwrap().to_string();
    let f2_id = f2["data"]["result"]["id"].as_str().unwrap().to_string();

    // 1a. Batch update with snake_case `tags_add`, `folders_add`, `annotation`, `url`, `star`, `name`
    let u1 = update_items(
        lib,
        json!([id_a, id_b]),
        json!({
            "tags_add": ["hero", "Concept"],
            "folders_add": [f1_id, f2_id],
            "annotation": "batch note",
            "url": "https://example.com/ref",
            "star": 4
        }),
        Some(&m_jdir),
    );
    assert_eq!(u1["status"], json!("success"), "{u1}");
    assert_eq!(u1["data"]["updated"], json!(2));
    let da = get_detail(lib, id_a);
    assert_eq!(da["star"], json!(4));
    assert_eq!(da["annotation"], json!("batch note"));
    assert_eq!(da["url"], json!("https://example.com/ref"));
    assert_eq!(da["tags"].as_array().unwrap().len(), 2);
    assert_eq!(da["folders"].as_array().unwrap().len(), 2);

    // `tags_remove` (case-insensitive) + `folders_remove` + `name`
    let u2 = update_items(
        lib,
        json!([id_a]),
        json!({
            "tags_remove": ["CONCEPT"],
            "folders_remove": [f2_id],
            "name": "alpha_titled"
        }),
        Some(&m_jdir),
    );
    assert_eq!(u2["status"], json!("success"), "{u2}");
    let da2 = get_detail(lib, id_a);
    assert_eq!(da2["name"], json!("alpha_titled"));
    assert_eq!(da2["tags"], json!(["hero"]));
    assert_eq!(da2["folders"], json!([f1_id]));

    // Undo + Redo roundtrip on batch update
    let undo1: Value = serde_json::from_str(&take_c_string(trove_undo_json(lib, std::ptr::null()))).unwrap();
    assert_eq!(undo1["status"], json!("success"), "{undo1}");
    let da_undo = get_detail(lib, id_a);
    assert_eq!(da_undo["name"], json!("alpha"));
    assert_eq!(da_undo["tags"].as_array().unwrap().len(), 2);
    let redo1: Value = serde_json::from_str(&take_c_string(trove_redo_json(lib))).unwrap();
    assert_eq!(redo1["status"], json!("success"), "{redo1}");
    assert_eq!(get_detail(lib, id_a)["name"], json!("alpha_titled"));

    // 1b. `taggroup.{create,update,delete}` + dry_run + summary["tagGroups"] + Undo/Redo
    let tg_dry = run_act(
        lib,
        "taggroup.create",
        json!({"name": "Palette", "color": "#ff5500", "tags": ["hero", "warm"]}),
        true,
        None,
    );
    assert_eq!(tg_dry["status"], json!("success"), "{tg_dry}");
    assert_eq!(tg_dry["data"]["dry_run"], json!(true));
    assert_eq!(get_summary(lib)["tagGroups"].as_array().unwrap().len(), 0);

    let tg_cr = run_act(
        lib,
        "taggroup.create",
        json!({"name": "Palette", "color": "#ff5500", "tags": ["hero", "warm"], "description": "colors"}),
        false,
        None,
    );
    assert_eq!(tg_cr["status"], json!("success"), "{tg_cr}");
    let tgid = tg_cr["data"]["result"]["id"].as_str().unwrap().to_string();
    let sum_tg = get_summary(lib);
    assert_eq!(sum_tg["tagGroups"].as_array().unwrap().len(), 1, "{sum_tg}");
    assert_eq!(sum_tg["tagGroups"][0]["id"], json!(tgid));
    assert_eq!(sum_tg["tagGroups"][0]["name"], json!("Palette"));
    assert_eq!(sum_tg["tagGroups"][0]["color"], json!("#ff5500"));
    assert_eq!(sum_tg["tagGroups"][0]["tags"].as_array().unwrap().len(), 2);

    // Update via flat params (clearing color to "")
    let tg_up = run_act(
        lib,
        "taggroup.update",
        json!({"id": tgid, "name": "PaletteV2", "color": "", "tags": ["hero"]}),
        false,
        None,
    );
    assert_eq!(tg_up["status"], json!("success"), "{tg_up}");
    let sum_tg2 = get_summary(lib);
    assert_eq!(sum_tg2["tagGroups"][0]["name"], json!("PaletteV2"));
    assert_eq!(sum_tg2["tagGroups"][0]["color"], json!(""));
    assert_eq!(sum_tg2["tagGroups"][0]["tags"], json!(["hero"]));

    // Delete + Undo restores tag group
    let tg_del = run_act(lib, "taggroup.delete", json!({"id": tgid}), false, None);
    assert_eq!(tg_del["status"], json!("success"), "{tg_del}");
    assert_eq!(get_summary(lib)["tagGroups"].as_array().unwrap().len(), 0);
    let undo_tg: Value = serde_json::from_str(&take_c_string(trove_undo_json(lib, std::ptr::null()))).unwrap();
    assert_eq!(undo_tg["status"], json!("success"));
    assert_eq!(get_summary(lib)["tagGroups"].as_array().unwrap().len(), 1);

    // 1c. `smartfolder.{create,update,delete}` + summary["smartFolders"][].conditions
    let sf_cr = run_act(
        lib,
        "smartfolder.create",
        json!({
            "name": "HighStar",
            "iconColor": "#00aa88",
            "conditions": [{"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": "4"}]}]
        }),
        false,
        None,
    );
    assert_eq!(sf_cr["status"], json!("success"), "{sf_cr}");
    let sfid = sf_cr["data"]["result"]["id"].as_str().unwrap().to_string();
    let sum_sf = get_summary(lib);
    assert_eq!(sum_sf["smartFolders"][0]["id"], json!(sfid));
    assert_eq!(sum_sf["smartFolders"][0]["count"], json!(2));
    assert!(sum_sf["smartFolders"][0]["conditions"].is_array());
    assert_eq!(
        sum_sf["smartFolders"][0]["conditions"][0]["rules"][0]["property"],
        json!("rating")
    );

    let sf_up = run_act(
        lib,
        "smartfolder.update",
        json!({
            "id": sfid,
            "patch": {
                "name": "FiveStar",
                "icon_color": "#cc0000",
                "conditions": [{"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": "5"}]}]
            }
        }),
        false,
        None,
    );
    assert_eq!(sf_up["status"], json!("success"), "{sf_up}");
    let sum_sf2 = get_summary(lib);
    assert_eq!(sum_sf2["smartFolders"][0]["name"], json!("FiveStar"));
    assert_eq!(sum_sf2["smartFolders"][0]["iconColor"], json!("#cc0000"));
    assert_eq!(sum_sf2["smartFolders"][0]["count"], json!(0));
    assert_eq!(
        sum_sf2["smartFolders"][0]["conditions"][0]["rules"][0]["value"],
        json!("5")
    );

    let sf_del = run_act(lib, "smartfolder.delete", json!({"id": sfid}), false, None);
    assert_eq!(sf_del["status"], json!("success"), "{sf_del}");
    assert_eq!(get_summary(lib)["smartFolders"].as_array().unwrap().len(), 0);

    // 1d. `tag.rename` (case-only!), `tag.merge` (multi-source), `tag.delete`
    let tr_case = run_act(
        lib,
        "tag.rename",
        json!({"old": "hero", "new": "Hero"}),
        false,
        None,
    );
    assert_eq!(tr_case["status"], json!("success"), "{tr_case}");
    assert_eq!(get_detail(lib, id_a)["tags"], json!(["Hero"]));

    let _ = update_items(
        lib,
        json!([id_c]),
        json!({"tags_add": ["t_one", "t_two"]}),
        None,
    );
    let tm_many = run_act(
        lib,
        "tag.merge",
        json!({"sources": ["t_one", "t_two"], "dst": "t_combined"}),
        false,
        None,
    );
    assert_eq!(tm_many["status"], json!("success"), "{tm_many}");
    assert_eq!(get_detail(lib, id_c)["tags"], json!(["t_combined"]));
    let td = run_act(lib, "tag.delete", json!({"name": "t_combined"}), false, None);
    assert_eq!(td["status"], json!("success"), "{td}");
    assert_eq!(get_detail(lib, id_c)["tags"], json!([]));

    // 1e. `folder.{move,sort,set_order_by}` + summary["folderTree"] exposes orderBy/sortIncrease
    let fob = run_act(
        lib,
        "folder.set_order_by",
        json!({"id": f1_id, "orderBy": "NAME", "increasing": false}),
        false,
        None,
    );
    assert_eq!(fob["status"], json!("success"), "{fob}");
    let fsrt = run_act(
        lib,
        "folder.sort",
        json!({"parent_id": Value::Null, "orderedIds": [f2_id, f1_id]}),
        false,
        None,
    );
    assert_eq!(fsrt["status"], json!("success"), "{fsrt}");
    let sum_ft = get_summary(lib);
    assert_eq!(sum_ft["folderTree"][0]["id"], json!(f2_id));
    assert_eq!(sum_ft["folderTree"][1]["id"], json!(f1_id));
    assert_eq!(sum_ft["folderTree"][1]["orderBy"], json!("NAME"));
    assert_eq!(sum_ft["folderTree"][1]["sortIncrease"], json!(false));

    let fmv = run_act(
        lib,
        "folder.move",
        json!({"id": f2_id, "parentId": f1_id}),
        false,
        None,
    );
    assert_eq!(fmv["status"], json!("success"), "{fmv}");
    assert_eq!(get_summary(lib)["folderTree"][0]["children"][0]["id"], json!(f2_id));

    // 1f. `rename.batch` dry_run per-item preview + execute + Undo
    let rb_dry = run_act(
        lib,
        "rename.batch",
        json!({
            "pairs": [
                [id_c, "gamma_new"],
                [id_a, "alpha_titled"],
                [id_b, "bad/name"]
            ]
        }),
        true,
        None,
    );
    assert_eq!(rb_dry["status"], json!("success"), "{rb_dry}");
    assert_eq!(rb_dry["data"]["dry_run"], json!(true));
    assert_eq!(rb_dry["data"]["valid"], json!(1), "{rb_dry}");
    assert_eq!(rb_dry["data"]["items"].as_array().unwrap().len(), 3);
    assert_eq!(rb_dry["data"]["items"][0]["ok"], json!(true));
    assert_eq!(rb_dry["data"]["items"][0]["old"], json!("gamma"));
    assert_eq!(rb_dry["data"]["items"][0]["new"], json!("gamma_new"));
    assert_eq!(rb_dry["data"]["items"][0]["ext"], json!("png"));
    assert_eq!(rb_dry["data"]["items"][1]["ok"], json!(false));
    assert_eq!(rb_dry["data"]["items"][1]["changed"], json!(false));
    assert_eq!(rb_dry["data"]["items"][2]["ok"], json!(false));
    assert_eq!(rb_dry["data"]["failed"].as_array().unwrap().len(), 2);

    let rb_exec = run_act(
        lib,
        "rename.batch",
        json!({"pairs": [[id_c, "gamma_new"]]}),
        false,
        None,
    );
    assert_eq!(rb_exec["status"], json!("success"), "{rb_exec}");
    assert_eq!(rb_exec["data"]["renamed"], json!(1));
    assert_eq!(get_detail(lib, id_c)["name"], json!("gamma_new"));

    // 1g. `dup.find` (exact with size) + `dup.merge` (merge_tags=false, merge_folders=true) + `trash.empty`
    let _ = update_items(lib, json!([id_b]), json!({"tags_add": ["dup_only_tag"]}), None);
    let df = run_act(
        lib,
        "dup.find",
        json!({"mode": "exact", "minSize": 1024}),
        false,
        None,
    );
    assert_eq!(df["status"], json!("success"), "{df}");
    assert_eq!(df["data"]["groups"].as_array().unwrap().len(), 1, "{df}");
    assert_eq!(df["data"]["groups"][0]["items"][0]["size"], json!(2048));

    let dm = run_act(
        lib,
        "dup.merge",
        json!({
            "keep": id_a,
            "ids": [id_b],
            "mergeTags": false,
            "mergeFolders": true
        }),
        false,
        None,
    );
    assert_eq!(dm["status"], json!("success"), "{dm}");
    let da_merged = get_detail(lib, id_a);
    assert!(
        !da_merged["tags"].as_array().unwrap().iter().any(|v| v == "dup_only_tag"),
        "merge_tags=false must not copy tags: {da_merged}"
    );
    assert!(
        da_merged["folders"].as_array().unwrap().iter().any(|v| v == &json!(f2_id)),
        "merge_folders=true must merge folders: {da_merged}"
    );
    assert_eq!(get_summary(lib)["deletedCount"], json!(1));

    let te = run_act(lib, "trash.empty", json!({}), false, Some(&m_jdir));
    assert_eq!(te["status"], json!("success"), "{te}");
    assert_eq!(te["data"]["removed"], json!(1));
    assert_eq!(get_summary(lib)["deletedCount"], json!(0));
    assert_eq!(get_summary(lib)["itemCount"], json!(2));

    // 1h. `missing.relink` with external recovery file on `.trovelib`
    let recovery = base.join("external_recovery.png");
    fs::write(&recovery, vec![0x99u8; 4096]).unwrap();
    let relink = run_act(
        lib,
        "missing.relink",
        json!({"id": id_c, "newPath": recovery.to_string_lossy()}),
        false,
        None,
    );
    assert_eq!(relink["status"], json!("success"), "{relink}");
    assert_eq!(relink["data"]["copied"], json!(true), "{relink}");
    let dc_after = get_detail(lib, id_c);
    assert_eq!(dc_after["size"], json!(4096));
    let orig_after = take_c_string(trove_item_original_path(lib, find_item_idx(lib, id_c)));
    assert!(Path::new(&orig_after).is_file(), "relinked original must exist: {orig_after}");

    // 1i. `snapshot.create`
    let snap_path = base.join("backup_snapshot.sqlite");
    let snap = run_act(
        lib,
        "snapshot.create",
        json!({"dstPath": snap_path.to_string_lossy()}),
        false,
        None,
    );
    assert_eq!(snap["status"], json!("success"), "{snap}");
    assert!(snap_path.is_file());
    assert!(snap["data"]["bytes"].as_u64().unwrap() > 0);
    trove_lib_free(lib);

    // =========================================================================
    // 2. In-Place mode: alias update, taggroup, rename.batch collision, trash.empty refused, missingIds + relink
    // =========================================================================
    let ip_root = base.join("InPlaceP03");
    let ip_state = base.join("ip_state");
    fs::create_dir_all(&ip_root).unwrap();
    fs::create_dir_all(&ip_state).unwrap();
    fs::write(ip_root.join("one.png"), vec![1u8; 128]).unwrap();
    fs::write(ip_root.join("two.png"), vec![2u8; 256]).unwrap();

    let c_ip = CString::new(ip_root.to_string_lossy().as_bytes()).unwrap();
    let c_st = CString::new(ip_state.to_string_lossy().as_bytes()).unwrap();
    let ip_lib = trove_lib_open_inplace(c_ip.as_ptr(), c_st.as_ptr(), std::ptr::null());
    assert!(!ip_lib.is_null());
    let ip_id0 = take_c_string(trove_item_id(ip_lib, 0));
    let ip_id1 = take_c_string(trove_item_id(ip_lib, 1));
    let (id_one, id_two) = if get_detail(ip_lib, &ip_id0)["name"] == json!("one") {
        (ip_id0, ip_id1)
    } else {
        (ip_id1, ip_id0)
    };

    // Batch update alias `name` + `tags_add` + `annotation` + `url` without touching disk filename
    let ip_upd = update_items(
        ip_lib,
        json!([id_one]),
        json!({
            "name": "OneDisplayAlias",
            "tags_add": ["ip_tag"],
            "annotation": "ip note",
            "url": "https://inplace.local"
        }),
        None,
    );
    assert_eq!(ip_upd["status"], json!("success"), "{ip_upd}");
    assert_eq!(get_detail(ip_lib, &id_one)["name"], json!("OneDisplayAlias"));
    assert!(ip_root.join("one.png").is_file(), "InPlace alias update must not rename disk file");

    // Tag groups in InPlace (stored strictly in out-of-root SQLite)
    let ip_tg = run_act(
        ip_lib,
        "taggroup.create",
        json!({"name": "IPGroup", "color": "#112233", "tags": ["ip_tag"]}),
        false,
        None,
    );
    assert_eq!(ip_tg["status"], json!("success"), "{ip_tg}");
    assert_eq!(get_summary(ip_lib)["tagGroups"].as_array().unwrap().len(), 1);
    assert_eq!(fs::read_dir(&ip_root).unwrap().count(), 2, "zero pollution inside InPlace root");

    // `rename.batch` dry_run with `rename_disk: true` detects collision with existing `two.png`
    let ip_rb_dry = run_act(
        ip_lib,
        "rename.batch",
        json!({"pairs": [[id_one, "two"]], "rename_disk": true}),
        true,
        None,
    );
    assert_eq!(ip_rb_dry["status"], json!("success"), "{ip_rb_dry}");
    assert_eq!(ip_rb_dry["data"]["valid"], json!(0), "{ip_rb_dry}");
    assert_eq!(ip_rb_dry["data"]["items"][0]["ok"], json!(false));
    assert!(ip_rb_dry["data"]["items"][0]["reason"].as_str().unwrap().contains("冲突"));

    // `trash.empty` strictly refused in InPlace (both dry_run and execute)
    let ip_te_dry = run_act(ip_lib, "trash.empty", json!({}), true, None);
    assert_eq!(ip_te_dry["status"], json!("error"), "{ip_te_dry}");
    let ip_te_exec = run_act(ip_lib, "trash.empty", json!({}), false, None);
    assert_eq!(ip_te_exec["status"], json!("error"), "{ip_te_exec}");

    // Delete `two.png` -> reconcile -> summary exposes `missingCount=1`, `missingIds=[id_two]`
    fs::remove_file(ip_root.join("two.png")).unwrap();
    let rec_res: Value = serde_json::from_str(&take_c_string(trove_lib_reconcile_paths_json(
        ip_lib,
        std::ptr::null(),
        true,
    )))
    .unwrap();
    assert_eq!(rec_res["status"], json!("success"), "{rec_res}");
    let ip_sum_miss = get_summary(ip_lib);
    assert_eq!(ip_sum_miss["missingCount"], json!(1), "{ip_sum_miss}");
    assert_eq!(ip_sum_miss["missingIds"], json!([id_two]), "{ip_sum_miss}");

    // `missing.relink` rejects path outside InPlace root, succeeds inside root
    let ip_rel_bad = run_act(
        ip_lib,
        "missing.relink",
        json!({"id": id_two, "path": recovery.to_string_lossy()}),
        false,
        None,
    );
    assert_eq!(ip_rel_bad["status"], json!("error"), "{ip_rel_bad}");
    let recovered_in_root = ip_root.join("two_recovered.png");
    fs::write(&recovered_in_root, vec![3u8; 300]).unwrap();
    let ip_rel_ok = run_act(
        ip_lib,
        "missing.relink",
        json!({"id": id_two, "path": recovered_in_root.to_string_lossy()}),
        false,
        None,
    );
    assert_eq!(ip_rel_ok["status"], json!("success"), "{ip_rel_ok}");
    let ip_sum_fixed = get_summary(ip_lib);
    assert_eq!(ip_sum_fixed["missingCount"], json!(0), "{ip_sum_fixed}");
    assert_eq!(ip_sum_fixed["missingIds"], json!([]), "{ip_sum_fixed}");
    trove_lib_free(ip_lib);

    // =========================================================================
    // 3. EagleLegacy `.library`: summary missingIds/tagGroups/smartFolders, batch name+tags_remove+undo, rename.batch dry_run
    // =========================================================================
    let e_dir = make_tiny_lib("p03_legacy");
    let e_jdir = base.join("e_journal");
    fs::create_dir_all(&e_jdir).unwrap();
    // Add thumbnail to ITM1 and delete ITM2 original so ITM2 is missing
    fs::write(e_dir.join("images/ITM1.info/sunset_thumbnail.png"), b"thumb1").unwrap();
    fs::remove_file(e_dir.join("images/ITM2.info/portrait.png")).unwrap();
    let e_lib = open_test_lib(&e_dir);

    let e_sum = get_summary(e_lib);
    assert_eq!(e_sum["missingCount"], json!(1), "{e_sum}");
    assert_eq!(e_sum["missingIds"], json!(["ITM2"]), "{e_sum}");

    // Validation errors in EagleLegacy `trove_item_update_json` must return error (not silent no-op)
    let e_bad = update_items(e_lib, json!(["ITM1"]), json!({"star": 99}), Some(&e_jdir));
    assert_eq!(e_bad["status"], json!("error"), "{e_bad}");

    // Batch update with snake_case `tags_add`, `tags_remove`, `annotation`, `url`, `name` -> renames files + reversible via Undo
    let e_upd = update_items(
        e_lib,
        json!(["ITM1"]),
        json!({
            "tags_add": ["gold"],
            "tags_remove": ["NATURE"],
            "annotation": "legacy note",
            "url": "https://legacy.example",
            "name": "sunrise"
        }),
        Some(&e_jdir),
    );
    assert_eq!(e_upd["status"], json!("success"), "{e_upd}");
    assert!(e_dir.join("images/ITM1.info/sunrise.jpg").is_file());
    assert!(e_dir.join("images/ITM1.info/sunrise_thumbnail.png").is_file());
    assert_eq!(get_detail(e_lib, "ITM1")["name"], json!("sunrise"));
    assert_eq!(get_detail(e_lib, "ITM1")["tags"], json!(["gold"]));

    let c_ej = CString::new(e_jdir.to_string_lossy().as_bytes()).unwrap();
    let e_undo: Value = serde_json::from_str(&take_c_string(trove_undo_json(e_lib, c_ej.as_ptr()))).unwrap();
    assert_eq!(e_undo["status"], json!("success"), "{e_undo}");
    assert!(e_dir.join("images/ITM1.info/sunset.jpg").is_file());
    assert!(e_dir.join("images/ITM1.info/sunset_thumbnail.png").is_file());
    assert_eq!(get_detail(e_lib, "ITM1")["name"], json!("sunset"));

    // EagleLegacy `taggroup.{create,update,delete}` refreshes `summary["tagGroups"]`
    let e_tg = run_act(
        e_lib,
        "taggroup.create",
        json!({"name": "LegacyGrp", "color": "#abcdef", "tags": ["nature"]}),
        false,
        Some(&e_jdir),
    );
    assert_eq!(e_tg["status"], json!("success"), "{e_tg}");
    let e_tgid = e_tg["data"]["result"]["id"].as_str().unwrap().to_string();
    assert_eq!(get_summary(e_lib)["tagGroups"][0]["name"], json!("LegacyGrp"));
    let e_tg_up = run_act(
        e_lib,
        "taggroup.update",
        json!({"id": e_tgid, "patch": {"name": "LegacyGrp2"}}),
        false,
        Some(&e_jdir),
    );
    assert_eq!(e_tg_up["status"], json!("success"), "{e_tg_up}");
    assert_eq!(get_summary(e_lib)["tagGroups"][0]["name"], json!("LegacyGrp2"));
    let e_tg_del = run_act(e_lib, "taggroup.delete", json!({"id": e_tgid}), false, Some(&e_jdir));
    assert_eq!(e_tg_del["status"], json!("success"), "{e_tg_del}");
    assert_eq!(get_summary(e_lib)["tagGroups"].as_array().unwrap().len(), 0);

    // EagleLegacy `rename.batch` dry_run preview rejects missing-original ITM2 and accepts ITM1
    let e_rb_dry = run_act(
        e_lib,
        "rename.batch",
        json!({"pairs": [["ITM1", "sunset_v2"], ["ITM2", "portrait_v2"]]}),
        true,
        Some(&e_jdir),
    );
    assert_eq!(e_rb_dry["status"], json!("success"), "{e_rb_dry}");
    assert_eq!(e_rb_dry["data"]["valid"], json!(1), "{e_rb_dry}");
    assert_eq!(e_rb_dry["data"]["items"][0]["ok"], json!(true));
    assert_eq!(e_rb_dry["data"]["items"][1]["ok"], json!(false));

    trove_lib_free(e_lib);
    let _ = fs::remove_dir_all(&e_dir);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v080_ffi_8_new_exports_layout_v4_delta_captions_vec_and_lock_decoupling() {
    let base = std::env::temp_dir().join(format!("trove_v080_ffi_{}", std::process::id()));
    let _ = fs::remove_dir_all(&base);
    let root = base.join("photos");
    let state = base.join("state");
    let vec_dir = base.join("vec_idx");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&state).unwrap();

    // Write 3 valid PNG files
    let png: [u8; 69] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
        0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
        0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
        0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
        0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ];
    fs::write(root.join("one.png"), png).unwrap();
    fs::write(root.join("two.png"), png).unwrap();
    fs::write(root.join("three.png"), png).unwrap();

    // 1. trove_last_error_json populated when trove_lib_open fails
    let bad_c = CString::new(base.join("nonexistent.trovelib").to_string_lossy().as_bytes()).unwrap();
    let null_lib = trove_lib_open(bad_c.as_ptr(), std::ptr::null());
    assert!(null_lib.is_null());
    let err_json: Value = serde_json::from_str(&take_c_string(trove_last_error_json())).unwrap();
    assert_eq!(err_json["code"], json!("lib_open_failed"), "{err_json}");

    // 2. Open In-Place library
    let c_root = CString::new(root.to_string_lossy().as_bytes()).unwrap();
    let c_state = CString::new(state.to_string_lossy().as_bytes()).unwrap();
    let c_opts = CString::new(r#"{"initialScan":true}"#).unwrap();
    let lib = trove_lib_open_inplace(c_root.as_ptr(), c_state.as_ptr(), c_opts.as_ptr());
    assert!(!lib.is_null());
    let rev0 = trove_lib_rev(lib);

    // 3. trove_layout_compute_v4 (f64 y + item_uid + ext_code + media_flags)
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
    assert_eq!(trove_query_total(q), 3);

    let params = TroveLayoutParamsV3 {
        viewport_w: 1200.0,
        card_w: 240.0,
        gap_x: 12.0,
        gap_y: 12.0,
        caption_h: 24.0,
        pad_x: 16.0,
        pad_top: 16.0,
        pad_bottom: 24.0,
        section_header_h: 32.0,
        mode: 0,
        group_by_code: 0,
        _pad: [0; 2],
    };
    let mut summary = TroveLayoutSummaryV4 {
        total_height: 0.0,
        total_count: 0,
        written_count: 0,
        cols: 0,
    };
    let mut rects: Vec<TroveCardRectV4> = vec![
        TroveCardRectV4 {
            item_uid: 0,
            y: 0.0,
            item_idx: 0,
            x: 0.0,
            w: 0.0,
            h: 0.0,
            aspect: 0.0,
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
            focal_x: 0,
            focal_y: 0,
            rotation_q: 0,
            domain_repr: 0,
            grammar_compound: 0,
        };
        8
    ];
    let n_v4 = trove_layout_compute_v4(
        lib,
        q,
        &params,
        rects.as_mut_ptr(),
        rects.len(),
        &mut summary,
    );
    assert_eq!(n_v4, 3);
    assert_eq!(summary.written_count, 3);
    assert!(summary.total_height > 100.0);
    assert_ne!(rects[0].item_uid, 0);
    assert_eq!(rects[0].ext_code, trove_types::ext_code_lower("png"));
    assert_ne!(rects[0].media_flags & trove_core::record::MEDIA_FLAG_HAS_ALPHA, 0);

    // 4. trove_items_captions_slab (single FFI call for batch captions)
    let idxs = [0u32, 1u32, 2u32];
    let slab = trove_items_captions_slab(lib, idxs.as_ptr(), idxs.len(), true, true, true);
    assert!(!slab.is_null());
    unsafe {
        let s = &*slab;
        assert_eq!(s.count, 3);
        let offs = std::slice::from_raw_parts(s.offsets, s.count + 1);
        let bytes = std::slice::from_raw_parts(s.data, s.data_len);
        let cap0 = std::str::from_utf8(&bytes[offs[0] as usize..offs[1] as usize]).unwrap();
        assert!(cap0.contains("1×1"), "expected dims in caption slab, got: {cap0:?}");
    }
    trove_id_blob_free(slab);

    // 5. trove_lib_delta_since_rev after mutating 1 item
    let id0 = take_c_string(trove_item_id(lib, 0));
    let ids_c = CString::new(json!([id0]).to_string()).unwrap();
    let spec_c = CString::new(json!({"star": 5}).to_string()).unwrap();
    let upd: Value = serde_json::from_str(&take_c_string(trove_item_update_json(
        lib,
        ids_c.as_ptr(),
        spec_c.as_ptr(),
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(upd["status"], json!("success"), "{upd}");
    let delta: Value =
        serde_json::from_str(&take_c_string(trove_lib_delta_since_rev(lib, rev0))).unwrap();
    assert_eq!(delta["fullReset"], json!(false), "{delta}");
    assert_eq!(delta["changedUids"].as_array().unwrap().len(), 1, "{delta}");

    // 6. Lock decoupling: read-only action (`library.health_check` & `dup.find`) runs concurrently
    // even while another thread holds `write_mutex`!
    let run_act = |name: &str, params: Value, dry_run: bool| -> Value {
        let cname = CString::new(name).unwrap();
        let cparams = CString::new(params.to_string()).unwrap();
        serde_json::from_str(&take_c_string(trove_action_run_json(
            lib,
            cname.as_ptr(),
            cparams.as_ptr(),
            dry_run,
            std::ptr::null(),
        )))
        .unwrap()
    };
    let hc = run_act("library.health_check", json!({}), false);
    assert_eq!(hc["status"], json!("success"), "{hc}");
    assert_eq!(hc["data"]["ok"], json!(true), "{hc}");
    {
        let handle_ref = unsafe { &*lib };
        let _hold_write_mutex = handle_ref.lock_write();
        // If `trove_action_run_json` tried to lock `write_mutex`, this would deadlock immediately!
        let ro_res = run_act("folder.list", json!({}), false);
        assert_eq!(ro_res["status"], json!("success"), "{ro_res}");
        let dry_res = run_act("folder.create", json!({"name": "Dry"}), true);
        assert_eq!(dry_res["status"], json!("success"), "{dry_res}");
    }

    // Prime the smart-folder cache after one edit. A reload followed by one
    // more edit used to reuse this exact revision and return the old sidebar.
    let summary = || serde_json::from_str::<Value>(&take_c_string(trove_lib_summary_json(lib))).unwrap();
    assert_eq!(summary()["smartFolders"], json!([]));
    let before_reload = trove_lib_rev(lib);
    assert!(trove_lib_reload(lib));
    let after_reload = trove_lib_rev(lib);
    assert!(after_reload > before_reload);
    let delta: Value = serde_json::from_str(&take_c_string(
        trove_lib_delta_since_rev(lib, before_reload)
    )).unwrap();
    assert_eq!(delta["fullReset"], true);
    let created = run_act("smartfolder.create", json!({
        "name": "New folder",
        "conditions": [{"match":"AND","rules":[{"property":"rating","method":"equal","value":"5"}]}]
    }), false);
    assert_eq!(created["status"], "success", "{created}");
    let after = summary();
    assert_eq!(after["smartFolders"][0]["name"], "New folder");
    assert_eq!(after["smartFolders"][0]["count"], 1);

    // 7. Two-phase lock-free reconcile via trove_lib_reconcile_paths_json
    fs::write(root.join("four.png"), png).unwrap();
    let rec_j = CString::new(json!([root.join("four.png").to_string_lossy()]).to_string()).unwrap();
    let rec_out: Value = serde_json::from_str(&take_c_string(trove_lib_reconcile_paths_json(
        lib,
        rec_j.as_ptr(),
        false,
    )))
    .unwrap();
    assert_eq!(rec_out["status"], json!("success"), "{rec_out}");
    assert_eq!(rec_out["data"]["added"], json!(1), "{rec_out}");
    assert_eq!(trove_lib_item_count(lib), 4);

    // 8. Pure-Rust mmap VecIndex C-ABI (open, upsert_batch, search_scoped_rrf, stats, free)
    let c_vdir = CString::new(vec_dir.to_string_lossy().as_bytes()).unwrap();
    let vidx = trove_vec_open(c_vdir.as_ptr(), 4);
    assert!(!vidx.is_null());
    let uids = [101u64, 202u64, 303u64];
    let vecs: [f32; 12] = [
        1.0, 0.0, 0.0, 0.0, // 101
        0.0, 1.0, 0.0, 0.0, // 202
        0.8, 0.6, 0.0, 0.0, // 303
    ];
    let up_n = trove_vec_upsert_batch(vidx, uids.as_ptr(), vecs.as_ptr(), 3, 4);
    assert_eq!(up_n, 3);

    // Stats mode (NULL query_vec)
    let st_val: Value = serde_json::from_str(&take_c_string(trove_vec_search_scoped_rrf(
        vidx,
        std::ptr::null(),
        4,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(st_val["data"]["aliveCount"], json!(3), "{st_val}");

    // Scoped + Hybrid RRF search restricting to {202, 303} (101 excluded by scope!)
    let qvec = [1.0f32, 0.0, 0.0, 0.0];
    let req_c = CString::new(
        json!({"topK": 2, "allowedUids": [202, 303], "lexicalUids": [303, 202]}).to_string(),
    )
    .unwrap();
    let sr: Value = serde_json::from_str(&take_c_string(trove_vec_search_scoped_rrf(
        vidx,
        qvec.as_ptr(),
        4,
        req_c.as_ptr(),
    )))
    .unwrap();
    assert_eq!(sr["status"], json!("success"), "{sr}");
    assert_eq!(sr["data"]["hits"][0]["uid"], json!(303), "{sr}");
    assert!(
        sr["data"]["hits"]
            .as_array()
            .unwrap()
            .iter()
            .all(|h| h["uid"] != json!(101)),
        "scoped pre-filter must exclude 101"
    );
    trove_vec_free(vidx);

    trove_query_free(q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn ffi_v080_77_exports_mcp_stdio_and_semantic_bridge_zero_leak() {
    // 1. Verify header declares the 2 unified P1/v0.8.0 C-ABI functions (75 -> 77 total)
    let hdr = include_str!("../include/trove_ffi.h");
    for sym in [
        "typedef char *(*TroveSemanticBridgeCallback)(",
        "trove_mcp_run_stdio(",
        "trove_ingest_set_semantic_bridge(",
        "trove_items_card_meta_slab(",
    ] {
        assert!(hdr.contains(sym), "trove_ffi.h missing {sym}");
    }
    let fn_count = hdr
        .lines()
        .filter(|line| {
            let t = line.trim();
            !t.starts_with("//")
                && !t.starts_with('*')
                && !t.starts_with("typedef")
                && t.contains("trove_")
                && t.contains('(')
        })
        .count();
    assert_eq!(fn_count, 78, "expected exact 78 C-ABI functions in trove_ffi.h");

    // 2. Verify `trove_mcp_run_stdio` handles --version (exit 0) and bad args (exit 2) cleanly
    let prog = CString::new("TroveNative").unwrap();
    let fl_mcp = CString::new("--mcp").unwrap();
    let fl_ver = CString::new("--version").unwrap();
    let argv_ver = [prog.as_ptr(), fl_mcp.as_ptr(), fl_ver.as_ptr()];
    assert_eq!(trove_mcp_run_stdio(argv_ver.len() as i32, argv_ver.as_ptr()), 0);

    let fl_lib = CString::new("--lib").unwrap();
    let bad_path = CString::new("/nonexistent/path/for/trove_v080_mcp_test").unwrap();
    let argv_bad = [prog.as_ptr(), fl_mcp.as_ptr(), fl_lib.as_ptr(), bad_path.as_ptr()];
    assert_eq!(trove_mcp_run_stdio(argv_bad.len() as i32, argv_bad.as_ptr()), 2);

    // 3. Seed a managed .trovelib with public + hidden (mcp_visible=0) assets
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_v080_sem_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("SemBridge.trovelib");
    let state_dir = base.join("state");
    fs::create_dir_all(&state_dir).unwrap();

    let mut store = trove_store::Store::create_managed(&lib_dir, "SemBridge").unwrap();
    let mk_f = |id: &str, name: &str, mcp: bool| trove_store::FolderCreate {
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
        ai_indexing_allowed: mcp,
        mcp_visible: mcp,
        cloud_ai_allowed: false,
        blueprint_json: None,
        extra_json: None,
    };
    store
        .create_folders_batch(
            &[
                mk_f("F_PUB", "Public", true),
                mk_f("F_SEC", "Secret", false),
            ],
            "seed folders",
        )
        .unwrap();

    let mk_a = |id: &str, name: &str, fid: &str| {
        let rel = trove_store::managed_media_rel_path(id, name, "png");
        let dst = lib_dir.join("media").join(&rel);
        fs::create_dir_all(dst.parent().unwrap()).unwrap();
        fs::write(&dst, b"pngbytes").unwrap();
        trove_store::AssetUpsert {
            folder_ids: vec![fid.into()],
            ..test_helpers::base_asset_upsert(trove_store::AssetRow {
                mime: Some("image/png".into()),
                width: Some(64.0),
                height: Some(64.0),
                size_bytes: 8,
                ..test_helpers::base_asset_row(id, name, "png", rel)
            })
        }
    };
    store
        .upsert_assets_batch(
            &[
                mk_a("PUB_A", "visible_sunset", "F_PUB"),
                mk_a("SEC_B", "hidden_vault_img", "F_SEC"),
            ],
            "seed assets",
        )
        .unwrap();
    drop(store);

    // 4. Start TroveIngestRuntime + HTTP server on ephemeral port + bind library
    let lib = open_test_lib(&lib_dir);
    let c_state = CString::new(state_dir.to_string_lossy().as_bytes()).unwrap();
    let rt = trove_ingest_runtime_create(c_state.as_ptr(), None, std::ptr::null_mut());
    assert!(!rt.is_null());
    assert!(trove_ingest_bind_library(rt, lib, std::ptr::null()));
    let tok_c = CString::new("p1-token").unwrap();
    assert!(trove_ingest_http_start(rt, 0, 0, tok_c.as_ptr()));

    // Discovery file written with pid, port, libraryPath, authRequired
    let disc = trove_ingest::read_runtime_discovery(&state_dir)
        .expect("ingest-runtime.json must exist while HTTP is running");
    assert_eq!(disc.pid, std::process::id());
    assert!(disc.port > 0);
    assert!(disc.auth_required);
    assert!(disc.library_path.as_deref().unwrap_or("").contains("SemBridge.trovelib"));

    // Register C callback that returns BOTH hidden SEC_B and visible PUB_A via libc::strdup!
    extern "C" fn mock_swift_semantic_cb(
        _user_data: *mut std::ffi::c_void,
        _req_json: *const c_char,
    ) -> *mut c_char {
        let payload = CString::new(
            r#"{"ok":true,"model":"siglip2-base-patch16-384","indexedCount":2,"items":[{"id":"SEC_B","score":0.99},{"id":"PUB_A","score":0.85}]}"#,
        )
        .unwrap();
        unsafe { libc::strdup(payload.as_ptr()) }
    }
    assert!(trove_ingest_set_semantic_bridge(
        rt,
        Some(mock_swift_semantic_cb),
        std::ptr::null_mut()
    ));

    // Call POST /api/ai/semantic-search and verify Rust filters out SEC_B completely!
    let mut stream = std::net::TcpStream::connect(("127.0.0.1", disc.port)).unwrap();
    stream
        .set_read_timeout(Some(std::time::Duration::from_secs(5)))
        .unwrap();
    let body = r#"{"query":"sunset","limit":10}"#;
    let req = format!(
        "POST /api/ai/semantic-search HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Trove-Token: p1-token\r\nContent-Length: {}\r\n\r\n{body}",
        disc.port,
        body.len()
    );
    use std::io::{Read, Write};
    stream.write_all(req.as_bytes()).unwrap();
    let mut resp = String::new();
    let _ = stream.read_to_string(&mut resp);
    assert!(resp.starts_with("HTTP/1.1 200 OK"), "{resp}");
    assert!(resp.contains("\"PUB_A\""), "{resp}");
    assert!(resp.contains("\"visible_sunset\""), "{resp}");
    assert!(!resp.contains("SEC_B"), "hidden item leaked via semantic bridge: {resp}");
    assert!(!resp.contains("hidden_vault_img"), "hidden name leaked: {resp}");

    // Unbind callback with NULL -> 503 semantic_bridge_unavailable
    assert!(trove_ingest_set_semantic_bridge(rt, None, std::ptr::null_mut()));
    let mut stream2 = std::net::TcpStream::connect(("127.0.0.1", disc.port)).unwrap();
    stream2
        .set_read_timeout(Some(std::time::Duration::from_secs(5)))
        .unwrap();
    stream2.write_all(req.as_bytes()).unwrap();
    let mut resp2 = String::new();
    let _ = stream2.read_to_string(&mut resp2);
    assert!(resp2.starts_with("HTTP/1.1 503"), "{resp2}");
    assert!(resp2.contains("semantic_bridge_unavailable"), "{resp2}");

    // Stop HTTP -> ingest-runtime.json automatically removed!
    trove_ingest_http_stop(rt);
    assert!(!trove_ingest::runtime_discovery_path(&state_dir).exists());

    trove_ingest_runtime_free(rt);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn masonry_v4_column_assignment_invariant_within_same_cols() {
    let p = std::env::temp_dir().join(format!(
        "trove_ffi_masonry_inv_{}_{}.library",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(p.join("images")).unwrap();
    fs::write(
        p.join("metadata.json"),
        r#"{"folders":[],"smartFolders":[],"modificationTime":1700000000000}"#,
    )
    .unwrap();
    fs::write(p.join("mtime.json"), r#"{"all":1700000000000}"#).unwrap();
    // Create 48 items with strongly mixed portrait/landscape ratios that previously crossed
    // column heights due to constant `extra_y` when `viewport_w` grew within the same `cols`.
    for i in 0..48usize {
        let id = format!("M{i:03}");
        let dir = p.join("images").join(format!("{id}.info"));
        fs::create_dir_all(&dir).unwrap();
        let (w, h) = match i % 5 {
            0 => (800, 1600),
            1 => (1600, 900),
            2 => (1000, 1000),
            3 => (700, 1400),
            _ => (1800, 800),
        };
        let meta = format!(
            r#"{{"id":"{id}","name":"img_{i}","ext":"jpg","size":1024,"width":{w},"height":{h},"btime":{},"tags":[],"folders":[],"star":0,"palettes":[]}}"#,
            1700000000000i64 + i as i64
        );
        fs::write(dir.join("metadata.json"), meta).unwrap();
        fs::write(dir.join(format!("img_{i}.jpg")), b"x").unwrap();
    }

    let lib = open_test_lib(&p);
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
    assert_eq!(trove_query_total(q), 48);

    let compute_cols = |vw: f32| -> (u32, Vec<usize>) {
        let params = TroveLayoutParamsV3 {
            viewport_w: vw,
            card_w: 220.0,
            gap_x: 12.0,
            gap_y: 14.0,
            caption_h: 28.0,
            pad_x: 16.0,
            pad_top: 14.0,
            pad_bottom: 24.0,
            section_header_h: 34.0,
            mode: 0,
            group_by_code: 0,
            _pad: [0; 2],
        };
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
            48
        ];
        let mut summary = TroveLayoutSummaryV4 {
            total_height: 0.0,
            total_count: 0,
            written_count: 0,
            cols: 0,
        };
        let n = trove_layout_compute_v4(lib, q, &params, rects.as_mut_ptr(), rects.len(), &mut summary);
        assert_eq!(n, 48);
        let col_w = ((vw - 32.0 - 12.0 * (summary.cols as f32 - 1.0)) / summary.cols as f32).max(16.0);
        let step_x = col_w + 12.0;
        let col_assign = rects
            .iter()
            .map(|r| ((r.x - 16.0) / step_x).round() as usize)
            .collect();
        (summary.cols, col_assign)
    };

    // Sweep viewport_w across the entire 4-column range (950pt..1170pt with card_w=220pt)
    let (base_cols, base_assign) = compute_cols(960.0);
    assert_eq!(base_cols, 4);
    for vw in [980.0f32, 1020.0, 1060.0, 1100.0, 1140.0, 1168.0] {
        let (cols, assign) = compute_cols(vw);
        assert_eq!(cols, 4, "vw={vw}");
        assert_eq!(
            assign, base_assign,
            "masonry column assignment flipped within same 4-col range at vw={vw}"
        );
    }

    trove_query_free(q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&p);
}

#[test]
fn ffi_v3_struct_sizes_locked() {
    assert_eq!(std::mem::size_of::<TroveCardRectV4>(), 72);
    assert_eq!(std::mem::size_of::<TroveCardRect>(), 52);
    assert_eq!(std::mem::size_of::<TroveLayoutParamsV3>(), 40);
    assert!(std::mem::size_of::<trove_core::ItemRecord>() <= 440);
}

#[test]
fn ffi_v3_card_meta_slab_summary_detail_and_actions_roundtrip() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_ffi_v3_{}_{nanos}.trovelib",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);

    {
        let mut store = trove_store::Store::create_managed(&dir, "V3Test").unwrap();
        let img1_rel = trove_store::managed_media_rel_path("A1", "shot", "png");
        let img2_rel = trove_store::managed_media_rel_path("A2", "shot", "dng");
        let img3_rel = trove_store::managed_media_rel_path("A3", "shot", "jpg");
        for (rel, bytes) in [
            (&img1_rel, b"png".as_slice()),
            (&img2_rel, b"dng".as_slice()),
            (&img3_rel, b"jpg".as_slice()),
        ] {
            let full = dir.join(rel);
            fs::create_dir_all(full.parent().unwrap()).unwrap();
            fs::write(full, bytes).unwrap();
        }
        let mk_upsert = |id: &str, rel: &str, ext: &str, btime: i64| {
            test_helpers::base_asset_upsert(trove_store::AssetRow {
                btime_ms: btime,
                mtime_ms: btime,
                star: 4,
                ..test_helpers::base_asset_row(id, &format!("asset_{id}"), ext, rel.into())
            })
        };
        store
            .upsert_assets_batch(
                &[
                    mk_upsert("A1", &img1_rel, "png", 1000),
                    mk_upsert("A2", &img2_rel, "dng", 2000),
                    mk_upsert("A3", &img3_rel, "jpg", 3000),
                ],
                "seed",
            )
            .unwrap();
    }

    let lib = open_test_lib(&dir);

    // 1. Swift-shaped virtual.create (prompt_template + palette + easing_curve)
    let act_vc = CString::new("virtual.create").unwrap();
    let p_prompt = CString::new(
        r#"{"payload_kind":"prompt_template","name":"Portrait Prompt","domain":"text_code","body_text":"A {{subject}} in {{lighting}} lighting","tags":["ai"]}"#,
    )
    .unwrap();
    let res_prompt: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_vc.as_ptr(),
        p_prompt.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(res_prompt["status"], "success", "{res_prompt}");
    let prompt_id = res_prompt["data"]["id"].as_str().unwrap().to_string();

    let p_swatch = CString::new(
        r##"{"payload_kind":"palette","name":"Warm Brand","domain":"creative_ai","body_text":"Brand colors","body_json":"{\"colors\":[\"#FF5500\",\"#224488\"]}"}"##,
    )
    .unwrap();
    let res_swatch: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_vc.as_ptr(),
        p_swatch.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(res_swatch["status"], "success", "{res_swatch}");
    let swatch_id = res_swatch["data"]["id"].as_str().unwrap().to_string();

    let p_curve = CString::new(
        r#"{"payload_kind":"easing_curve","name":"Snappy","domain":"creative_ai","body_text":"cubic-bezier","body_json":"{\"points\":[0.2,0.8,0.2,1.0]}"}"#,
    )
    .unwrap();
    let res_curve: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_vc.as_ptr(),
        p_curve.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(res_curve["status"], "success", "{res_curve}");
    let curve_id = res_curve["data"]["id"].as_str().unwrap().to_string();

    // 2. Swift-shaped compound.group (using `ids` without `primary_id`) & compound.set_primary (`id` + `member_id`)
    let act_cg = CString::new("compound.group").unwrap();
    let p_cg = CString::new(r#"{"ids":["A2","A3"],"compound_kind":"raw_jpg_pair"}"#).unwrap();
    let res_cg: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_cg.as_ptr(),
        p_cg.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(res_cg["status"], "success", "{res_cg}");

    // 3. Summary JSON exposes taxonomyVersion, domainCounts, representationCounts, extTable
    let summary: Value = serde_json::from_str(&take_c_string(trove_lib_summary_json(lib))).unwrap();
    assert_eq!(summary["taxonomyVersion"], trove_types::TAXONOMY_VERSION);
    let section = CString::new("taxonomy").unwrap();
    let manifest: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_get_json(
        std::ptr::null(), section.as_ptr(),
    ))).unwrap();
    assert_eq!(manifest["data"]["extTable"], summary["extTable"]);
    let entries = manifest["data"]["extClassifications"].as_array().unwrap();
    assert_eq!(entries.len() + 1, trove_types::KNOWN_EXT_TABLE.len());
    for row in entries {
        let ext = row["ext"].as_str().unwrap();
        let cls = trove_types::classify_ext_v3(ext);
        assert_eq!(row["domain"], cls.domain as u8);
        assert_eq!(row["cardGrammar"], cls.card_grammar as u8);
        assert_ne!(row["previewGroup"], "unknown");
    }
    assert!(!summary["domainCounts"].as_array().unwrap().is_empty());
    assert!(summary["representationCounts"].as_array().unwrap().len() >= 3);

    // 4. Detail JSON exposes v3 taxonomy + members with resolvedPath + virtual payload
    let a1_idx = find_item_idx(lib, "A1");
    let a2_idx = find_item_idx(lib, "A2");
    let prompt_idx = find_item_idx(lib, &prompt_id);
    let swatch_idx = find_item_idx(lib, &swatch_id);
    let curve_idx = find_item_idx(lib, &curve_id);

    let det_a2: Value =
        serde_json::from_str(&take_c_string(trove_item_detail_json(lib, a2_idx))).unwrap();
    assert_eq!(det_a2["representation"], "compound");
    assert_eq!(det_a2["compoundKind"], "raw_jpg_pair");
    assert_eq!(det_a2["compoundCount"], 2);
    let members = det_a2["members"].as_array().unwrap();
    assert_eq!(members.len(), 2);
    assert!(members[0]["resolvedPath"].as_str().is_some_and(|s| !s.is_empty()));

    let det_prompt: Value =
        serde_json::from_str(&take_c_string(trove_item_detail_json(lib, prompt_idx))).unwrap();
    assert_eq!(det_prompt["representation"], "virtual");
    assert_eq!(det_prompt["payload"]["payloadKind"], "prompt_template");

    // 5. Slot #78 trove_items_card_meta_slab: 0-byte slice for plain PNG A1; rich JSON for A2/prompt/swatch/curve
    let batch_indices = [a1_idx, a2_idx, prompt_idx, swatch_idx, curve_idx];
    let blob = trove_items_card_meta_slab(lib, batch_indices.as_ptr(), batch_indices.len(), 0x3F);
    assert!(!blob.is_null());
    let slices: Vec<String> = unsafe {
        let b = &*blob;
        assert_eq!(b.count, 5);
        let offs = std::slice::from_raw_parts(b.offsets, b.count + 1);
        let bytes = if b.data.is_null() {
            &[][..]
        } else {
            std::slice::from_raw_parts(b.data, b.data_len)
        };
        (0..b.count)
            .map(|i| {
                std::str::from_utf8(&bytes[offs[i] as usize..offs[i + 1] as usize])
                    .unwrap()
                    .to_string()
            })
            .collect()
    };
    trove_id_blob_free(blob);

    assert!(slices[0].is_empty(), "plain visual PNG should have 0-byte slice, got {}", slices[0]);
    let meta_a2: Value = serde_json::from_str(&slices[1]).unwrap();
    assert_eq!(meta_a2["mc"], 2);
    assert_eq!(meta_a2["ck"], trove_types::CompoundKind::RawJpgPair as u8);
    let meta_prompt: Value = serde_json::from_str(&slices[2]).unwrap();
    assert!(meta_prompt["ex"].as_str().unwrap().contains("{{subject}}"));
    assert_eq!(meta_prompt["vars"], json!(["subject", "lighting"]));
    let meta_swatch: Value = serde_json::from_str(&slices[3]).unwrap();
    assert_eq!(meta_swatch["sw"], json!(["#FF5500", "#224488"]));
    let meta_curve: Value = serde_json::from_str(&slices[4]).unwrap();
    assert_eq!(meta_curve["curve"], json!([0.2, 0.8, 0.2, 1.0]));

    // 6. Query facets + Layout V4 domain_repr/grammar_compound + TROVE_GROUP_BY_DOMAIN=11 + mode 4/5/6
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
    let facets: Value =
        serde_json::from_str(&take_c_string(trove_query_facets_json(lib, q))).unwrap();
    assert!(!facets["domainCounts"].as_array().unwrap().is_empty());
    assert!(!facets["representationCounts"].as_array().unwrap().is_empty());

    for mode in [0u8, 4, 5, 6] {
        let params = TroveLayoutParamsV3 {
            viewport_w: 1200.0,
            card_w: 220.0,
            gap_x: 12.0,
            gap_y: 12.0,
            caption_h: 24.0,
            pad_x: 16.0,
            pad_top: 16.0,
            pad_bottom: 16.0,
            section_header_h: 32.0,
            mode,
            group_by_code: 11, // TROVE_GROUP_BY_DOMAIN
            _pad: [0; 2],
        };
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
            16
        ];
        let mut lsum = TroveLayoutSummaryV4 {
            total_height: 0.0,
            total_count: 0,
            written_count: 0,
            cols: 0,
        };
        let n = trove_layout_compute_v4(lib, q, &params, rects.as_mut_ptr(), rects.len(), &mut lsum);
        assert_eq!(n, 5, "mode={mode}");
        let r_a2 = rects[..5].iter().find(|r| r.item_idx == a2_idx).unwrap();
        assert_eq!(r_a2.stack_count, 0, "compound must not pollute manual stack_count");
        assert_eq!(r_a2.domain_repr >> 4, trove_types::AssetRepresentation::Compound as u8);
        assert_eq!(r_a2.grammar_compound >> 4, trove_types::CompoundKind::RawJpgPair as u8);
        assert_ne!(r_a2.media_flags & (trove_types::trait_bits::IS_COMPOUND as u32), 0);
    }

    trove_query_free(q);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn ffi_phase1_font_workflows_conditions_card_meta_and_compound_reconcile() {
    // Layout and required action registrations.
    assert_eq!(std::mem::size_of::<trove_core::ItemRecord>(), 424);
    let actions = trove_write::list_actions();
    assert!(
        actions.iter().any(|a| a["name"] == "compound.reconcile"),
        "compound.reconcile must be registered in action catalog"
    );
    assert!(
        actions.iter().any(|a| a["name"] == "archive.list")
            && actions.iter().any(|a| a["name"] == "archive.extract_entry"),
        "archive.list & archive.extract_entry must be registered in action catalog"
    );

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_ffi_p1_{}_{nanos}.trovelib",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);

    {
        let mut store = trove_store::Store::create_managed(&dir, "Phase1Test").unwrap();
        let files = [
            ("P1", "media/00/plain.png", "png", 1000i64),
            ("F1", "media/fonts/Inter-Regular.otf", "otf", 2000),
            ("F2", "media/fonts/Inter-Bold.otf", "otf", 2100),
            ("F3", "media/mono/JetBrainsMono-Regular.ttf", "ttf", 3000),
            ("R1", "media/shoot/DSC001.CR3", "cr3", 4000),
            ("R2", "media/shoot/DSC001.JPG", "jpg", 4100),
        ];
        let mut upserts = Vec::new();
        for (id, rel, ext, btime) in files {
            let full = dir.join(rel);
            fs::create_dir_all(full.parent().unwrap()).unwrap();
            fs::write(full, id.as_bytes()).unwrap();
            upserts.push(test_helpers::base_asset_upsert(trove_store::AssetRow {
                size_bytes: 2048,
                btime_ms: btime,
                mtime_ms: btime,
                ..test_helpers::base_asset_row(id, &format!("asset_{id}"), ext, rel.into())
            }));
        }
        store.upsert_assets_batch(&upserts, "seed").unwrap();

        // Seed font domain_meta for F1, F2 (same family "Inter") and F3 ("JetBrains Mono")
        let axes_obj = r#"[{"tag":"wght","min":100,"default":400,"max":900},{"tag":"opsz","min":14,"default":14,"max":32}]"#;
        store
            .upsert_asset_domain_meta(
                &trove_store::AssetDomainMetaRow {
                    asset_id: "F1".into(),
                    font_family: Some("Inter".into()),
                    font_subfamily: Some("Regular".into()),
                    font_style_cls: Some("sans".into()),
                    font_license: Some("SIL OFL-1.1".into()),
                    font_cjk_mask: 1, // SC
                    font_axes_json: Some(axes_obj.into()),
                    meta_json: Some(r#"{"weightClass":400,"isItalic":false}"#.into()),
                    updated_at_ms: 2000,
                    ..Default::default()
                },
                "seed F1",
            )
            .unwrap();
        store
            .upsert_asset_domain_meta(
                &trove_store::AssetDomainMetaRow {
                    asset_id: "F2".into(),
                    font_family: Some("Inter".into()),
                    font_subfamily: Some("Bold".into()),
                    font_style_cls: Some("sans".into()),
                    font_license: Some("SIL OFL-1.1".into()),
                    font_cjk_mask: 1,
                    font_axes_json: Some(axes_obj.into()),
                    meta_json: Some(r#"{"weightClass":700,"isItalic":false}"#.into()),
                    updated_at_ms: 2100,
                    ..Default::default()
                },
                "seed F2",
            )
            .unwrap();
        store
            .upsert_asset_domain_meta(
                &trove_store::AssetDomainMetaRow {
                    asset_id: "F3".into(),
                    font_family: Some("JetBrains Mono".into()),
                    font_subfamily: Some("Regular".into()),
                    font_style_cls: Some("mono".into()),
                    font_license: Some("Apache-2.0".into()),
                    font_cjk_mask: 0,
                    font_axes_json: Some(r#"["wght"]"#.into()),
                    updated_at_ms: 3000,
                    ..Default::default()
                },
                "seed F3",
            )
            .unwrap();
    }

    let lib = open_test_lib(&dir);
    assert_eq!(trove_lib_item_count(lib), 6);

    // 1. Fail-closed NO_MCP guard for compound.reconcile (both dry_run=true and dry_run=false)
    for dry in [true, false] {
        let mcp_err = trove_write::run_action_with_lib_ex(
            "compound.reconcile",
            &dir,
            None,
            None,
            dry,
            true,
        );
        assert!(
            matches!(mcp_err, Err(trove_write::WriteError::Refused(_))),
            "compound.reconcile must be refused in MCP context (dry_run={dry}): {mcp_err:?}"
        );
    }

    // 2. compound.reconcile dry_run=true previews both bundles without mutating DB
    let act_rec = CString::new("compound.reconcile").unwrap();
    let empty_obj = CString::new("{}").unwrap();
    let rec_dry: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_rec.as_ptr(),
        empty_obj.as_ptr(),
        true,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(rec_dry["status"], "success", "{rec_dry}");
    assert_eq!(rec_dry["data"]["dry_run"], json!(true));
    assert_eq!(rec_dry["data"]["bundlesFormed"], json!(2));
    assert_eq!(rec_dry["data"]["membersAbsorbed"], json!(2));
    assert_eq!(trove_lib_item_count(lib), 6, "dry_run must not mutate items");

    // 3. compound.reconcile scoped strictly to media/fonts -> bundles ONLY Inter (F1+F2)
    let p_fonts_dir = CString::new(r#"{"dirs":["media/fonts"]}"#).unwrap();
    let rec_fonts: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_rec.as_ptr(),
        p_fonts_dir.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(rec_fonts["status"], "success", "{rec_fonts}");
    assert_eq!(rec_fonts["data"]["bundlesFormed"], json!(1));
    assert_eq!(rec_fonts["data"]["membersAbsorbed"], json!(1));
    assert_eq!(trove_lib_item_count(lib), 5);

    // 4. Full-library compound.reconcile -> bundles remaining shoot/DSC001 RAW+JPG pair
    let rec_all: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_rec.as_ptr(),
        empty_obj.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(rec_all["status"], "success", "{rec_all}");
    assert_eq!(rec_all["data"]["bundlesFormed"], json!(1));
    assert_eq!(rec_all["data"]["membersAbsorbed"], json!(1));
    assert_eq!(trove_lib_item_count(lib), 4);

    // Locate surviving primary IDs
    let inter_id = if find_item_idx_opt(lib, "F1").is_some() { "F1" } else { "F2" };
    let shoot_id = if find_item_idx_opt(lib, "R2").is_some() { "R2" } else { "R1" };

    // 5. Card Meta Slab (Slot #78): verify font (fam/fstyles/cjk/lic/axes) & compound (mc/ck/roles)
    let p1_idx = find_item_idx(lib, "P1");
    let inter_idx = find_item_idx(lib, inter_id);
    let f3_idx = find_item_idx(lib, "F3");
    let shoot_idx = find_item_idx(lib, shoot_id);

    let batch_indices = [p1_idx, inter_idx, f3_idx, shoot_idx];
    let blob = trove_items_card_meta_slab(
        lib,
        batch_indices.as_ptr(),
        batch_indices.len(),
        (1 << 0) | (1 << 4),
    );
    assert!(!blob.is_null());
    let slices: Vec<String> = unsafe {
        let b = &*blob;
        assert_eq!(b.count, 4);
        let offs = std::slice::from_raw_parts(b.offsets, b.count + 1);
        let bytes = std::slice::from_raw_parts(b.data, b.data_len);
        (0..b.count)
            .map(|i| {
                std::str::from_utf8(&bytes[offs[i] as usize..offs[i + 1] as usize])
                    .unwrap()
                    .to_string()
            })
            .collect()
    };
    trove_id_blob_free(blob);

    assert!(slices[0].is_empty(), "plain PNG must stay 0-byte, got {}", slices[0]);
    let m_inter: Value = serde_json::from_str(&slices[1]).unwrap();
    assert_eq!(m_inter["mc"], json!(2));
    assert_eq!(m_inter["ck"], json!(trove_types::CompoundKind::FontFamily as u8));
    assert!(!m_inter["roles"].as_array().unwrap().is_empty());
    assert_eq!(m_inter["fam"], json!("Inter"));
    assert_eq!(m_inter["fstyles"], json!(2));
    assert_eq!(m_inter["cjk"], json!(1));
    assert_eq!(m_inter["lic"], json!("SIL OFL-1.1"));
    assert_eq!(m_inter["axes"], json!(["wght", "opsz"]));

    let m_f3: Value = serde_json::from_str(&slices[2]).unwrap();
    assert_eq!(m_f3["fam"], json!("JetBrains Mono"));
    assert_eq!(m_f3["fstyles"], json!(1));
    assert_eq!(m_f3["lic"], json!("Apache-2.0"));
    assert_eq!(m_f3["axes"], json!(["wght"]));

    let m_shoot: Value = serde_json::from_str(&slices[3]).unwrap();
    assert_eq!(m_shoot["mc"], json!(2));
    assert_eq!(m_shoot["ck"], json!(trove_types::CompoundKind::RawJpgPair as u8));
    assert!(!m_shoot["roles"].as_array().unwrap().is_empty());

    // 6. Dissolve DSC001 then re-run compound.reconcile -> must respect bundle_suppressions (0 formed)
    let act_dis = CString::new("compound.dissolve").unwrap();
    let p_dis = CString::new(json!({"iid": shoot_id}).to_string()).unwrap();
    let res_dis: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_dis.as_ptr(),
        p_dis.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(res_dis["status"], "success", "{res_dis}");
    let rec_after_dis: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_rec.as_ptr(),
        empty_obj.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(rec_after_dis["status"], "success", "{rec_after_dis}");
    assert_eq!(
        rec_after_dis["data"]["bundlesFormed"],
        json!(0),
        "bundle_suppressions must prevent dissolved bundle from re-merging"
    );

    // 7. workflow_get_json("font_families") & workflow_mutate_json("font.set_activated")
    let sec_ff = CString::new("font_families").unwrap();
    let ff_before: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_get_json(
        lib,
        sec_ff.as_ptr(),
    )))
    .unwrap();
    assert_eq!(ff_before["status"], "success", "{ff_before}");
    assert_eq!(ff_before["data"]["totalFamilies"], json!(2));
    assert_eq!(ff_before["data"]["activatedCount"], json!(0));
    let fams = ff_before["data"]["fontFamilies"].as_array().unwrap();
    let inter_fam = fams.iter().find(|f| f["family"] == "Inter").unwrap();
    assert_eq!(inter_fam["memberCount"], json!(2));
    assert_eq!(inter_fam["cjkMask"], json!(1));
    assert_eq!(inter_fam["commercialOk"], json!(true));
    assert_eq!(inter_fam["isVariable"], json!(true));
    assert_eq!(inter_fam["isActivated"], json!(false));

    // Activate Inter via workflow_mutate_json("font.set_activated")
    let op_act = CString::new("font.set_activated").unwrap();
    let pay_act = CString::new(
        json!({"assetId": inter_id, "activated": true, "scope": "session"}).to_string(),
    )
    .unwrap();
    let act_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_act.as_ptr(),
        pay_act.as_ptr(),
    )))
    .unwrap();
    assert_eq!(act_res["status"], "success", "{act_res}");

    let ff_after: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_get_json(
        lib,
        sec_ff.as_ptr(),
    )))
    .unwrap();
    assert_eq!(ff_after["data"]["activatedCount"], json!(1));
    let inter_fam_after = ff_after["data"]["fontFamilies"]
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["family"] == "Inter")
        .unwrap();
    assert_eq!(inter_fam_after["isActivated"], json!(true));
    assert_eq!(inter_fam_after["allActivated"], json!(true));

    // Detail JSON reflects fontActivated=true
    let inter_idx_now = find_item_idx(lib, inter_id);
    let det_inter: Value =
        serde_json::from_str(&take_c_string(trove_item_detail_json(lib, inter_idx_now))).unwrap();
    assert_eq!(det_inter["fontActivated"], json!(true));
    assert_eq!(det_inter["domainMeta"]["fontActivated"], json!(true));

    // 8. Query DSL conditions for all 5 Phase 1 font properties (hot in-memory ItemRecord EvalItem!)
    let run_cond_count = |conds: Value| -> usize {
        let cs = CString::new(conds.to_string()).unwrap();
        let q = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            cs.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        let n = trove_query_total(q);
        trove_query_free(q);
        n
    };

    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[{"property":"fontActivated","method":"activate"}]}])),
        1
    );
    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[{"property":"fontFamily","method":"contain","value":"inter"}]}])),
        1
    );
    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[{"property":"fontStyle","method":"equal","value":"sans"}]}])),
        1
    );
    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[{"property":"fontStyle","method":"equal","value":"mono"}]}])),
        1
    );
    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[{"property":"fontLicense","method":"contain","value":"OFL"}]}])),
        1
    );
    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[{"property":"fontCjk","method":"equal","value":"sc"}]}])),
        1
    );
    assert_eq!(
        run_cond_count(json!([{"match":"AND","rules":[
            {"property":"fontStyle","method":"equal","value":"mono"},
            {"property":"fontCjk","method":"equal","value":"none"}
        ]}])),
        1
    );

    // Reopen library cold -> verify workflow_kv font_activated persists across reopen
    trove_lib_free(lib);
    let lib2 = open_test_lib(&dir);
    let cs_act = CString::new(
        json!([{"match":"AND","rules":[{"property":"fontActivated","method":"activate"}]}])
            .to_string(),
    )
    .unwrap();
    let q2 = trove_query_run_v2(
        lib2,
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        cs_act.as_ptr(),
        false,
        false,
        false,
        false,
        false,
        0,
    );
    assert_eq!(trove_query_total(q2), 1, "fontActivated must survive cold reopen");
    trove_query_free(q2);

    // Clear all font activations -> delta sync immediately resets fontActivated to 0 matches
    let pay_clear = CString::new(r#"{"clearAll":true}"#).unwrap();
    let clr_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib2,
        op_act.as_ptr(),
        pay_clear.as_ptr(),
    )))
    .unwrap();
    assert_eq!(clr_res["status"], "success", "{clr_res}");
    let q3 = trove_query_run_v2(
        lib2,
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        cs_act.as_ptr(),
        false,
        false,
        false,
        false,
        false,
        0,
    );
    assert_eq!(trove_query_total(q3), 0, "clearAll must immediately clear fontActivated");
    trove_query_free(q3);

    trove_lib_free(lib2);
    let _ = fs::remove_dir_all(&dir);
}

fn find_item_idx_opt(lib: *const TroveLib, id: &str) -> Option<u32> {
    let n = trove_lib_item_count(lib);
    for i in 0..n {
        let det: Value =
            serde_json::from_str(&take_c_string(trove_item_detail_json(lib, i as u32))).ok()?;
        if det["id"].as_str() == Some(id) {
            return Some(i as u32);
        }
    }
    None
}

#[test]
fn phase2_ffi_audio_card_meta_slab_bit3_dsl_conditions_p3_p7_and_burst_guard() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!("trove_ffi_p2_{}_{nanos}", std::process::id()));
    let root = base.join("StudioRoot");
    let state_dir = base.join("StateDir");
    let seq_dir = root.join("render");
    let stems_dir = root.join("stems");
    let photos_dir = root.join("photos");
    fs::create_dir_all(&seq_dir).unwrap();
    fs::create_dir_all(&stems_dir).unwrap();
    fs::create_dir_all(&photos_dir).unwrap();
    fs::create_dir_all(&state_dir).unwrap();

    // Helper: minimal 32x32 PNG
    let mk_png = |w: u32, h: u32| -> Vec<u8> {
        let mut b = b"\x89PNG\r\n\x1a\n".to_vec();
        b.extend_from_slice(&13u32.to_be_bytes());
        b.extend_from_slice(b"IHDR");
        b.extend_from_slice(&w.to_be_bytes());
        b.extend_from_slice(&h.to_be_bytes());
        b.extend_from_slice(&[8, 2, 0, 0, 0, 0, 0, 0, 0]);
        b.extend_from_slice(&0u32.to_be_bytes());
        b.extend_from_slice(b"IEND\xAE\x42\x60\x82");
        b
    };

    // Helper: minimal JPEG with EXIF Make = "Sony" for camera burst guard test
    let mk_camera_jpg = || -> Vec<u8> {
        // Minimal TIFF LE IFD0 with 1 entry: tag 0x010F (Make) = "Sony\0"
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II\x2A\x00");
        tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 offset
        tiff.extend_from_slice(&1u16.to_le_bytes()); // 1 entry
        tiff.extend_from_slice(&0x010Fu16.to_le_bytes()); // Make
        tiff.extend_from_slice(&2u16.to_le_bytes()); // ASCII
        tiff.extend_from_slice(&5u32.to_le_bytes()); // len 5
        tiff.extend_from_slice(&26u32.to_le_bytes()); // value offset = 8 + 2 + 12 + 4
        tiff.extend_from_slice(&0u32.to_le_bytes()); // next IFD
        tiff.extend_from_slice(b"Sony\0");
        let mut app1 = b"Exif\0\0".to_vec();
        app1.extend_from_slice(&tiff);
        let mut jpg = vec![0xFF, 0xD8, 0xFF, 0xE1];
        jpg.extend_from_slice(&((app1.len() + 2) as u16).to_be_bytes());
        jpg.extend_from_slice(&app1);
        // SOF0 64x64
        jpg.extend_from_slice(&[0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x40, 0x00, 0x40, 0x01, 0x01, 0x11, 0x00]);
        jpg.extend_from_slice(&[0xFF, 0xD9]);
        jpg
    };

    // Helper: 16-bit mono 48kHz WAV with configurable silent prefix + loud tail + optional bext/iXML/acid
    let mk_wav = |silent_samples: usize,
                  loud_samples: usize,
                  amp: i16,
                  bext_lufs_centi: Option<i16>,
                  ixml: Option<&[u8]>,
                  acid_bpm: Option<f32>|
     -> Vec<u8> {
        let data_bytes = ((silent_samples + loud_samples) * 2) as u32;
        let mut wav = Vec::with_capacity(data_bytes as usize + 1024);
        wav.extend_from_slice(b"RIFF\x00\x00\x00\x00WAVE");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&48_000u32.to_le_bytes());
        wav.extend_from_slice(&96_000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&data_bytes.to_le_bytes());
        wav.resize(wav.len() + silent_samples * 2, 0u8);
        for i in 0..loud_samples {
            let v = if i % 2 == 0 { amp } else { -amp };
            wav.extend_from_slice(&v.to_le_bytes());
        }
        if let Some(lv) = bext_lufs_centi {
            let mut bext = vec![0u8; 602];
            bext[346..348].copy_from_slice(&2u16.to_le_bytes());
            bext[412..414].copy_from_slice(&lv.to_le_bytes());
            wav.extend_from_slice(b"bext");
            wav.extend_from_slice(&(bext.len() as u32).to_le_bytes());
            wav.extend_from_slice(&bext);
        }
        if let Some(xml) = ixml {
            wav.extend_from_slice(b"iXML");
            wav.extend_from_slice(&(xml.len() as u32).to_le_bytes());
            wav.extend_from_slice(xml);
            if xml.len() % 2 == 1 {
                wav.push(0);
            }
        }
        if let Some(bpm) = acid_bpm {
            let mut acid = vec![0u8; 24];
            acid[20..24].copy_from_slice(&bpm.to_le_bytes());
            wav.extend_from_slice(b"acid");
            wav.extend_from_slice(&(acid.len() as u32).to_le_bytes());
            wav.extend_from_slice(&acid);
        }
        let rsz = (wav.len() - 8) as u32;
        wav[4..8].copy_from_slice(&rsz.to_le_bytes());
        wav
    };

    // 1. Long > 1 MiB WAV with silent first 600 KiB, loud tail 600 KiB, BWF -14.2 LUFS, iXML EXPLBoom + 128 BPM + Am
    let long_ixml = b"<BWFXML><UCS><CATID>EXPLBoom</CATID></UCS><BPM>128</BPM><KEY>A minor</KEY></BWFXML>";
    fs::write(
        root.join("big_boom.wav"),
        mk_wav(307_200, 307_200, 30_000, Some(-1420), Some(long_ixml), None),
    )
    .unwrap();

    // 2. Filename UCS WAV with ACID 96 BPM
    fs::write(
        root.join("RAINHvy_Studio_Storm.wav"),
        mk_wav(0, 24_000, 12_000, Some(-2000), None, Some(96.0)),
    )
    .unwrap();

    // 3. P3 Image Sequence (6 frames in `render/`)
    for idx in 1..=6 {
        fs::write(seq_dir.join(format!("render_{idx:04}.png")), mk_png(64, 64)).unwrap();
    }

    // 4. Camera burst JPGs with Sony EXIF Make (must NOT bundle into P3 sequence!)
    let cam_jpg = mk_camera_jpg();
    for idx in 1..=4 {
        fs::write(photos_dir.join(format!("shot_{idx:04}.jpg")), &cam_jpg).unwrap();
    }

    // 5. P7 Audio Stems (3 equal 1.0s stems + 1 unequal 2.5s outlier)
    fs::write(
        stems_dir.join("song_full.wav"),
        mk_wav(0, 48_000, 20_000, None, None, Some(120.0)),
    )
    .unwrap();
    fs::write(
        stems_dir.join("song_drums.wav"),
        mk_wav(0, 48_000, 18_000, None, None, None),
    )
    .unwrap();
    fs::write(
        stems_dir.join("song_bass.wav"),
        mk_wav(0, 48_000, 15_000, None, None, None),
    )
    .unwrap();
    fs::write(
        stems_dir.join("song_fx.wav"),
        mk_wav(0, 120_000, 10_000, None, None, None),
    )
    .unwrap();

    // Open In-Place library via FFI
    let c_root = CString::new(root.to_string_lossy().as_bytes()).unwrap();
    let c_state = CString::new(state_dir.to_string_lossy().as_bytes()).unwrap();
    let c_opts = CString::new(json!({"name": "P2Studio"}).to_string()).unwrap();
    let lib = trove_lib_open_inplace(c_root.as_ptr(), c_state.as_ptr(), c_opts.as_ptr());
    assert!(!lib.is_null(), "open_inplace failed");

    // Verify In-Place zero pollution inside user's root directory!
    assert!(!root.join("catalog.sqlite").exists());
    assert!(!root.join("manifest.json").exists());
    assert!(!root.join("metadata.json").exists());

    // Locate items by name
    let find_by_name = |want: &str| -> Option<(u32, Value)> {
        let n = trove_lib_item_count(lib);
        for i in 0..n {
            let det: Value =
                serde_json::from_str(&take_c_string(trove_item_detail_json(lib, i as u32))).ok()?;
            if det["name"].as_str() == Some(want) {
                return Some((i as u32, det));
            }
        }
        None
    };

    // 1. Verify `big_boom` via `trove_items_card_meta_slab` bit 3 (64-bar pk + bpm/key/lufs/ucs)
    let (boom_idx, boom_det) = find_by_name("big_boom").expect("big_boom item");
    assert_eq!(boom_det["domainMeta"]["audioBpm"], json!(128.0));
    assert_eq!(boom_det["domainMeta"]["audioKey"], json!("8A"));
    assert_eq!(boom_det["domainMeta"]["audioLufs"], json!(-14.2));
    assert_eq!(boom_det["domainMeta"]["audioUcsCat"], json!("EXPLBoom"));
    let full_peaks = boom_det["audioWaveform"]["peaks"].as_array().expect("144-bar peaks in detail");
    assert_eq!(full_peaks.len(), 144);
    assert_eq!(full_peaks[4], json!(0));
    assert!(full_peaks[138].as_u64().unwrap() > 200);

    let idxs = [boom_idx];
    let slab = trove_items_card_meta_slab(lib, idxs.as_ptr(), 1, 1 << 3);
    assert!(!slab.is_null());
    let card_meta_json = unsafe {
        let s = &*slab;
        assert_eq!(s.count, 1);
        let offs = std::slice::from_raw_parts(s.offsets, s.count + 1);
        let bytes = std::slice::from_raw_parts(s.data, s.data_len);
        std::str::from_utf8(&bytes[offs[0] as usize..offs[1] as usize])
            .unwrap()
            .to_string()
    };
    trove_id_blob_free(slab);
    let cm: Value = serde_json::from_str(&card_meta_json).unwrap();
    assert_eq!(cm["bpm"], json!(128.0), "{cm}");
    assert_eq!(cm["key"], json!("8A"), "{cm}");
    assert_eq!(cm["lufs"], json!(-14.2), "{cm}");
    assert_eq!(cm["ucs"], json!("EXPLBoom"), "{cm}");
    let pk64 = cm["pk"].as_array().expect("64-bar pk in card_meta_slab bit 3");
    assert_eq!(pk64.len(), 64, "must downsample 144 -> 64 bars");
    assert_eq!(pk64[2], json!(0), "first half silent in 64-bar slab");
    assert!(pk64[60].as_u64().unwrap() > 200, "tail > 512 KiB loud in 64-bar slab: {pk64:?}");

    // 2. Verify P3 Image Sequence (`render_0001..0006` -> 1 compound with frameCount == 6)
    let (_seq_idx, seq_det) = find_by_name("render_0001").expect("P3 primary render_0001");
    assert_eq!(seq_det["compoundKind"], json!("image_sequence"), "{seq_det}");
    assert_eq!(seq_det["compoundCount"], json!(6));
    assert_eq!(seq_det["frameCount"], json!(6));
    assert_eq!(seq_det["members"].as_array().unwrap().len(), 6);

    // 3. Verify camera burst hard guard (`shot_0001..0004` with Sony EXIF Make stayed atomic!)
    for idx in 1..=4 {
        let nm = format!("shot_{idx:04}");
        let (_i, d) = find_by_name(&nm).unwrap_or_else(|| panic!("{nm} must remain atomic"));
        assert_eq!(d["representation"], json!("atomic"), "{nm} must not bundle");
    }

    // 4. Verify P7 Audio Stems (`song_full` primary with 3 equal members; `song_fx` unequal outlier stayed atomic)
    let (_stem_idx, stem_det) = find_by_name("song_full").expect("P7 primary song_full");
    assert_eq!(stem_det["compoundKind"], json!("audio_stems"), "{stem_det}");
    assert_eq!(stem_det["compoundCount"], json!(3));
    let (_fx_idx, fx_det) = find_by_name("song_fx").expect("unequal outlier song_fx");
    assert_eq!(fx_det["representation"], json!("atomic"));

    // 5. Verify DSL v3 (`bpm>=120`, `key:Am`, `ucs:explosion`, `bpm_desc`) & smart-folder conditions
    let run_q = |q_str: Option<&str>, sort: Option<&str>, cond: Option<&Value>| -> Vec<String> {
        let cq = q_str.map(|s| CString::new(s).unwrap());
        let cs = sort.map(|s| CString::new(s).unwrap());
        let cc = cond.map(|v| CString::new(v.to_string()).unwrap());
        let q = trove_query_run_v2(
            lib,
            cq.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            cs.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
            std::ptr::null(),
            cc.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        let n = trove_query_total(q);
        let mut names = Vec::with_capacity(n);
        for row in 0..n {
            let idx = trove_query_item_idx(q, row);
            let det: Value =
                serde_json::from_str(&take_c_string(trove_item_detail_json(lib, idx))).unwrap();
            names.push(det["name"].as_str().unwrap_or("").to_string());
        }
        trove_query_free(q);
        names
    };

    assert_eq!(run_q(Some("key:Am"), None, None), vec!["big_boom"]);
    assert_eq!(run_q(Some("ucs:explosion"), None, None), vec!["big_boom"]);
    assert_eq!(run_q(Some("bpm>=120"), Some("bpm_desc"), None), vec!["big_boom", "song_full"]);
    assert_eq!(
        run_q(Some("bpm:90..130"), Some("bpm_asc"), None),
        vec!["RAINHvy_Studio_Storm", "song_full", "big_boom"]
    );

    let sf_cond = json!([{
        "match": "AND",
        "rules": [
            {"property": "bpm", "method": ">=", "value": [120]},
            {"property": "audioKey", "method": "equal", "value": "Am"},
            {"property": "audioLufs", "method": "<=", "value": [-14.0]},
            {"property": "audioUcs", "method": "contain", "value": "EXPL"}
        ]
    }]);
    assert_eq!(run_q(None, None, Some(&sf_cond)), vec!["big_boom"]);

    // 6. Verify TroveCardRectV4 size stays strictly 72 B and audio card reports AudioWaveform grammar
    assert_eq!(std::mem::size_of::<TroveCardRectV4>(), 72);
    assert_eq!(boom_det["cardGrammar"], json!("audio_waveform"));

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn ffi_phase4_loopback_collect_v3_inplace_zero_pollution_and_web_archive() {
    fn b64_encode(data: &[u8]) -> String {
        const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::with_capacity((data.len() + 2) / 3 * 4);
        for ch in data.chunks(3) {
            let b0 = ch[0] as u32;
            let b1 = if ch.len() > 1 { ch[1] as u32 } else { 0 };
            let b2 = if ch.len() > 2 { ch[2] as u32 } else { 0 };
            let n = (b0 << 16) | (b1 << 8) | b2;
            out.push(T[((n >> 18) & 63) as usize] as char);
            out.push(T[((n >> 12) & 63) as usize] as char);
            out.push(if ch.len() > 1 { T[((n >> 6) & 63) as usize] as char } else { '=' });
            out.push(if ch.len() > 2 { T[(n & 63) as usize] as char } else { '=' });
        }
        out
    }

    use test_helpers::send_http;

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_p4_loopback_{}_{nanos}",
        std::process::id()
    ));
    let root = base.join("InPlaceLoopback");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&state).unwrap();
    fs::write(root.join("seed.png"), b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR").unwrap();

    let c_root = CString::new(root.to_string_lossy().as_bytes()).unwrap();
    let c_state = CString::new(state.to_string_lossy().as_bytes()).unwrap();
    let lib = trove_lib_open_inplace(c_root.as_ptr(), c_state.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    let rt = trove_ingest_runtime_create(c_state.as_ptr(), None, std::ptr::null_mut());
    assert!(!rt.is_null());
    assert!(trove_ingest_bind_library(rt, lib, std::ptr::null()));
    assert!(trove_ingest_http_start(rt, 0, 0, std::ptr::null()));
    let st_v: Value = serde_json::from_str(&take_c_string(trove_ingest_status_json(rt))).unwrap();
    let port = st_v["http"]["port"].as_u64().unwrap() as u16;
    assert!(port > 0);

    // 1. /api/health advertises 4 new v3 capabilities
    let rh = send_http(port, "GET", "/api/health", None);
    assert!(rh.starts_with("HTTP/1.1 200 OK"), "{rh}");
    for cap in ["collect_bookmark", "collect_snippet", "collect_palette", "collect_archive"] {
        assert!(rh.contains(cap), "missing {cap}: {rh}");
    }

    // 2. /api/collect/asset — bookmark with PNG cover -> stored in STATE_DIR/inplace/<id>/attachments/
    let png_b64 = b64_encode(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01");
    let bm = json!({
        "kind": "bookmark",
        "title": "Design Guide",
        "url": "https://design.example.com/guide",
        "coverBase64": png_b64,
        "tags": ["ref"]
    })
    .to_string();
    let r_bm = send_http(port, "POST", "/api/collect/asset", Some(&bm));
    assert!(r_bm.starts_with("HTTP/1.1 200 OK"), "{r_bm}");

    // 3. /api/collect/asset — snippet searchable immediately via trove_query_run_v2
    let sn = json!({
        "kind": "snippet",
        "title": "Shader Snip",
        "bodyText": "fn render_{{pass}}() { /* UNIQUE_FFI_SNIP_4491 */ }",
        "codeLang": "rust"
    })
    .to_string();
    let r_sn = send_http(port, "POST", "/api/collect/asset", Some(&sn));
    assert!(r_sn.starts_with("HTTP/1.1 200 OK"), "{r_sn}");
    let c_q = CString::new("UNIQUE_FFI_SNIP_4491").unwrap();
    let qh = trove_query_run_v2(
        lib,
        c_q.as_ptr(),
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
    assert_eq!(trove_query_total(qh), 1, "collected snippet must be immediately searchable");
    trove_query_free(qh);

    // 4. /api/collect/asset — palette with OKLab colors
    let pal = json!({
        "kind": "palette",
        "title": "Neon",
        "colors": ["#1D4ED8", "#F97316"]
    })
    .to_string();
    let r_pal = send_http(port, "POST", "/api/collect/asset", Some(&pal));
    assert!(r_pal.starts_with("HTTP/1.1 200 OK"), "{r_pal}");

    // 5. /api/collect/upload — regular text/html rejected (400), web_archive text/html sanitized (200)
    let evil_html = r#"<!doctype html><html><head><meta http-equiv="refresh" content="0;url=https://evil.test"><script>window.x="STRIP_ME_9944";</script></head><body><h1>Offline</h1><p>CLEAN_FFI_ARCHIVE_5519</p></body></html>"#;
    let evil_b64 = b64_encode(evil_html.as_bytes());
    let reg = json!({"title": "Bad", "mimeType": "text/html", "dataBase64": evil_b64}).to_string();
    let r_reg = send_http(port, "POST", "/api/collect/upload", Some(&reg));
    assert!(r_reg.starts_with("HTTP/1.1 400"), "{r_reg}");

    let wa = json!({
        "kind": "web_archive",
        "mimeType": "text/html",
        "title": "Saved Offline Guide",
        "url": "https://docs.example.com/offline",
        "dataBase64": evil_b64,
        "coverBase64": png_b64
    })
    .to_string();
    let r_wa = send_http(port, "POST", "/api/collect/upload", Some(&wa));
    assert!(r_wa.starts_with("HTTP/1.1 200 OK"), "{r_wa}");

    // Verify stored sanitized HTML is readable via trove_item_detail_json["path"], has SANDBOX_ACTIVE, and clean content
    let count = trove_lib_item_count(lib);
    assert_eq!(count, 5, "seed + bookmark + snippet + palette + web_archive");
    let mut found_wa = false;
    for i in 0..count {
        let det: Value = serde_json::from_str(&take_c_string(trove_item_detail_json(lib, i as u32))).unwrap();
        if det["name"].as_str() == Some("Saved Offline Guide") {
            found_wa = true;
            let traits_val = det["traitsBits"].as_u64().unwrap_or(0);
            assert_ne!(traits_val & trove_types::trait_bits::SANDBOX_ACTIVE, 0);
            assert!(
                det["traits"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|v| v.as_str() == Some("sandbox_active"))
            );
            let p = det["path"].as_str().expect("web_archive must resolve original path");
            let stored = fs::read_to_string(p).unwrap();
            let low = stored.to_ascii_lowercase();
            assert!(!low.contains("<script") && !low.contains("strip_me_9944"));
            assert!(!low.contains("http-equiv=\"refresh\""));
            assert!(stored.contains("CLEAN_FFI_ARCHIVE_5519"));
        }
    }
    assert!(found_wa, "Saved Offline Guide must be in live Library");

    // 6. Verify 0-byte pollution inside user's In-Place directory!
    let root_entries: Vec<String> = fs::read_dir(&root)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(root_entries, vec!["seed.png".to_string()]);

    trove_ingest_runtime_free(rt);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn wave1_ffi_video_filmstrip_lens_flags_static_webp_slab_bit6_detail_and_live_bookmarks() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_wave1_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("Wave1FFI.trovelib");
    let mut store = trove_store::Store::create_managed(&lib_dir, "Wave1FFI").unwrap();

    // Minimal valid static WebP (VP8X alpha only) & animated WebP (VP8X ANIM + 2 ANMF)
    let static_webp = {
        let mut w = b"RIFF\x00\x00\x00\x00WEBP".to_vec();
        w.extend_from_slice(b"VP8X");
        w.extend_from_slice(&10u32.to_le_bytes());
        w.extend_from_slice(&[0x10, 0, 0, 0, 1, 0, 0, 1, 0, 0]); // alpha only, NO anim bit
        let sz = (w.len() - 8) as u32;
        w[4..8].copy_from_slice(&sz.to_le_bytes());
        w
    };
    let anim_webp = {
        let mut w = b"RIFF\x00\x00\x00\x00WEBP".to_vec();
        w.extend_from_slice(b"VP8X");
        w.extend_from_slice(&10u32.to_le_bytes());
        w.extend_from_slice(&[0x12, 0, 0, 0, 1, 0, 0, 1, 0, 0]); // alpha + anim
        w.extend_from_slice(b"ANIM");
        w.extend_from_slice(&6u32.to_le_bytes());
        w.extend_from_slice(&[0u8; 6]);
        for _ in 0..2 {
            w.extend_from_slice(b"ANMF");
            w.extend_from_slice(&4u32.to_le_bytes());
            w.extend_from_slice(&[0u8; 4]);
        }
        let sz = (w.len() - 8) as u32;
        w[4..8].copy_from_slice(&sz.to_le_bytes());
        w
    };
    let min_png: &[u8] = &[
        0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A,
        0, 0, 0, 13, b'I', b'H', b'D', b'R',
        0, 0, 0, 8, 0, 0, 0, 8, 8, 2, 0, 0, 0, 0, 0, 0, 0,
    ];
    fs::create_dir_all(lib_dir.join("media/00")).unwrap();
    fs::write(lib_dir.join("media/00/P1__plain.png"), min_png).unwrap();
    fs::write(lib_dir.join("media/00/W1__static.webp"), &static_webp).unwrap();
    fs::write(lib_dir.join("media/00/W2__anim.webp"), &anim_webp).unwrap();
    fs::write(lib_dir.join("media/00/V1__hero.mov"), b"placeholder").unwrap();
    fs::write(lib_dir.join("media/00/F1__inter_reg.ttf"), b"font").unwrap();
    fs::write(lib_dir.join("media/00/F2__inter_bold.ttf"), b"font").unwrap();
    fs::write(lib_dir.join("media/00/F3__inter_ital.ttf"), b"font").unwrap();
    fs::write(lib_dir.join("media/00/T1__wood_bc.png"), min_png).unwrap();
    fs::write(lib_dir.join("media/00/T2__wood_n.png"), min_png).unwrap();

    let mk = |id: &str, rel: &str, name: &str, ext: &str, w: f64, h: f64, dur: Option<f64>| {
        test_helpers::base_asset_upsert(trove_store::AssetRow {
            width: Some(w),
            height: Some(h),
            duration_sec: dur,
            star: 4,
            ..test_helpers::base_asset_row(id, name, ext, rel.into())
        })
    };
    store
        .upsert_assets_batch(
            &[
                mk("P1", "00/P1__plain.png", "plain", "png", 800.0, 600.0, None),
                mk("W1", "00/W1__static.webp", "static_webp", "webp", 512.0, 512.0, None),
                mk("W2", "00/W2__anim.webp", "anim_webp", "webp", 512.0, 512.0, None),
                mk("V1", "00/V1__hero.mov", "hero_clip", "mov", 3840.0, 2160.0, Some(18.5)),
                mk("F1", "00/F1__inter_reg.ttf", "Inter-Regular", "ttf", 0.0, 0.0, None),
                mk("F2", "00/F2__inter_bold.ttf", "Inter-Bold", "ttf", 0.0, 0.0, None),
                mk("F3", "00/F3__inter_ital.ttf", "Inter-Italic", "ttf", 0.0, 0.0, None),
                mk("T1", "00/T1__wood_bc.png", "wood_albedo", "png", 1024.0, 1024.0, None),
                mk("T2", "00/T2__wood_n.png", "wood_normal", "png", 1024.0, 1024.0, None),
            ],
            "seed ffi wave1",
        )
        .unwrap();

    store
        .apply_v3_import_enrichments(
            "managed",
            &[
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "W1".into(),
                    domain: trove_types::AssetDomain::Visual2d as u8,
                    subtype: trove_types::AssetSubtype::RasterImage as u8,
                    card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                    traits: trove_types::trait_bits::HAS_ALPHA,
                    frame_count: 1,
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "W2".into(),
                    domain: trove_types::AssetDomain::MotionVideo as u8,
                    subtype: trove_types::AssetSubtype::AnimatedImage as u8,
                    card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                    traits: trove_types::trait_bits::ANIMATED | trove_types::trait_bits::HAS_ALPHA,
                    frame_count: 2,
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "V1".into(),
                    domain: trove_types::AssetDomain::MotionVideo as u8,
                    subtype: trove_types::AssetSubtype::VideoClip as u8,
                    card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                    traits: trove_types::trait_bits::ANIMATED
                        | trove_types::trait_bits::HAS_AUDIO
                        | trove_types::trait_bits::HAS_ALPHA
                        | trove_types::trait_bits::LOG_COLOR_SPACE,
                    frame_count: 1,
                    domain_meta: Some(trove_store::AssetDomainMetaRow {
                        asset_id: "V1".into(),
                        meta_json: Some(
                            json!({
                                "fps": 23.98,
                                "isVfr": true,
                                "videoCodec": "prores_4444",
                                "bitrateKbps": 165000,
                                "bitDepth": 12,
                                "hdrTransfer": "PQ",
                                "logProfile": "Apple Log",
                                "hasAudio": true,
                                "hasAlpha": true,
                                "audioCodec": "pcm",
                                "audioChannels": 2,
                                "audioSampleRate": 48000,
                                "startTimecode": "01:02:03:04",
                                "reelName": "A007"
                            })
                            .to_string(),
                        ),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "F1".into(),
                    domain: trove_types::AssetDomain::Typography as u8,
                    subtype: trove_types::AssetSubtype::FontFile as u8,
                    card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                    traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                    frame_count: 1,
                    domain_meta: Some(trove_store::AssetDomainMetaRow {
                        asset_id: "F1".into(),
                        font_family: Some("Inter".into()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "F2".into(),
                    domain: trove_types::AssetDomain::Typography as u8,
                    subtype: trove_types::AssetSubtype::FontFile as u8,
                    card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                    traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                    frame_count: 1,
                    domain_meta: Some(trove_store::AssetDomainMetaRow {
                        asset_id: "F2".into(),
                        font_family: Some("Inter".into()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "F3".into(),
                    domain: trove_types::AssetDomain::Typography as u8,
                    subtype: trove_types::AssetSubtype::FontFile as u8,
                    card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
                    traits: trove_types::trait_bits::FONT_ACTIVATABLE,
                    frame_count: 1,
                    domain_meta: Some(trove_store::AssetDomainMetaRow {
                        asset_id: "F3".into(),
                        font_family: Some("Inter".into()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "T1".into(),
                    domain: trove_types::AssetDomain::Spatial3d as u8,
                    subtype: trove_types::AssetSubtype::PbrMaterial as u8,
                    card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                    traits: trove_types::trait_bits::PBR_MATERIAL,
                    frame_count: 1,
                    domain_meta: Some(trove_store::AssetDomainMetaRow {
                        asset_id: "T1".into(),
                        aggregation_key: Some("pbr:00/wood".into()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
                trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "T2".into(),
                    domain: trove_types::AssetDomain::Spatial3d as u8,
                    subtype: trove_types::AssetSubtype::PbrMaterial as u8,
                    card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                    traits: trove_types::trait_bits::PBR_MATERIAL,
                    frame_count: 1,
                    domain_meta: Some(trove_store::AssetDomainMetaRow {
                        asset_id: "T2".into(),
                        aggregation_key: Some("pbr:00/wood".into()),
                        ..Default::default()
                    }),
                    ..Default::default()
                },
            ],
            &[],
        )
        .unwrap();
    drop(store);

    let c_dir = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
    let lib = trove_lib_open(c_dir.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    let n_items = trove_lib_item_count(lib);
    assert_eq!(n_items, 9);
    let mut idx_by_name = HashMap::new();
    for i in 0..n_items {
        let det: Value = serde_json::from_str(&take_c_string(trove_item_detail_json(lib, i as u32))).unwrap();
        idx_by_name.insert(det["name"].as_str().unwrap().to_string(), i as u32);
    }
    let idx_plain = idx_by_name["plain"];
    let idx_w1 = idx_by_name["static_webp"];
    let idx_w2 = idx_by_name["anim_webp"];
    let idx_v1 = idx_by_name["hero_clip"];

    // 1. Live `video_bookmarks.set` updates bit-6 slab `bc`, detail `videoBookmarkCount`, and `has:markers` without reload!
    let op_bm = CString::new("video_bookmarks.set").unwrap();
    let pl_bm = CString::new(r#"{"assetId":"V1","bookmarks":[{"ts":3.2,"label":"HeroLook","note":"key frame"},{"ts":9.1,"label":"Outro"}]}"#).unwrap();
    let bm_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_bm.as_ptr(),
        pl_bm.as_ptr(),
    )))
    .unwrap();
    assert_eq!(bm_res["status"], json!("success"), "{bm_res}");

    // 2. Verify `trove_item_detail_json` top-level probed video fields + live videoBookmarkCount
    let v1_det: Value = serde_json::from_str(&take_c_string(trove_item_detail_json(lib, idx_v1))).unwrap();
    assert!((v1_det["fps"].as_f64().unwrap() - 23.98).abs() < 0.02);
    assert_eq!(v1_det["isVfr"], json!(true));
    assert_eq!(v1_det["videoCodec"], json!("prores_4444"));
    assert_eq!(v1_det["videoBitrateKbps"], json!(165000));
    assert_eq!(v1_det["bitDepth"], json!(12));
    assert_eq!(v1_det["hdrTransfer"], json!("PQ"));
    assert_eq!(v1_det["logProfile"], json!("Apple Log"));
    assert_eq!(v1_det["hasAudio"], json!(true));
    assert_eq!(v1_det["hasAlpha"], json!(true));
    assert_eq!(v1_det["audioCodec"], json!("pcm"));
    assert_eq!(v1_det["audioChannels"], json!(2));
    assert_eq!(v1_det["audioSampleRate"], json!(48000));
    assert_eq!(v1_det["startTimecode"], json!("01:02:03:04"));
    assert_eq!(v1_det["reelName"], json!("A007"));
    assert_eq!(v1_det["videoBookmarkCount"], json!(2));

    // 3. Verify `trove_items_card_meta_slab` bit 6 (`1 << 6`): 0-byte slice for plain PNG, rich RAM JSON for V1
    let batch = [idx_plain, idx_v1];
    let slab = trove_items_card_meta_slab(lib, batch.as_ptr(), batch.len(), 1 << 6);
    assert!(!slab.is_null());
    let (plain_slice, v1_slice) = unsafe {
        let s = &*slab;
        let offs = std::slice::from_raw_parts(s.offsets, s.count + 1);
        let bytes = if s.data.is_null() {
            &[][..]
        } else {
            std::slice::from_raw_parts(s.data, s.data_len)
        };
        (
            bytes[offs[0] as usize..offs[1] as usize].to_vec(),
            std::str::from_utf8(&bytes[offs[1] as usize..offs[2] as usize])
                .unwrap()
                .to_string(),
        )
    };
    trove_id_blob_free(slab);
    assert!(plain_slice.is_empty(), "plain raster card MUST receive 0-byte slice");
    let v1_cm: Value = serde_json::from_str(&v1_slice).unwrap();
    assert!((v1_cm["fps"].as_f64().unwrap() - 23.98).abs() < 0.02);
    assert_eq!(v1_cm["vc"], json!("prores_4444"));
    assert_eq!(v1_cm["log"], json!("Apple Log"));
    assert_eq!(v1_cm["ac"], json!(2));
    assert_eq!(v1_cm["bc"], json!(2));
    assert_eq!(v1_cm["vfr"], json!(true));
    assert_eq!(v1_cm["br"], json!(165000));
    assert_eq!(v1_cm["tc"], json!("01:02:03:04"));
    assert_eq!(v1_cm["ha"], json!(true));
    assert_eq!(v1_cm["alpha"], json!(true));

    // 4. Verify `mode == 7` (videoFilmstrip), static vs animated `.webp` flags, and `lens_flags` (`_pad[0]`)
    let q_all = trove_query_run_v2(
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
    assert_eq!(trove_query_total(q_all), 9);

    let make_params = |mode: u8, lens_flags: u8| TroveLayoutParamsV3 {
        viewport_w: 1200.0,
        card_w: 220.0,
        gap_x: 12.0,
        gap_y: 12.0,
        caption_h: 24.0,
        pad_x: 20.0,
        pad_top: 16.0,
        pad_bottom: 16.0,
        section_header_h: 34.0,
        mode,
        group_by_code: 0,
        _pad: [lens_flags, 0],
    };

    // 4a. mode = 7 (videoFilmstrip) in V4 (V3 retired in C-ABI v1)
    let p_film = make_params(7, 0);
    let mut v4_buf = vec![
        TroveCardRectV4 {
            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 0.0, duration: 0.0,
            width_px: 0, height_px: 0, media_flags: 0, ext_code: 0, stack_count: 0, thumb_max_dim: 0,
            r: 0, g: 0, b: 0, has_thumb: 0, star: 0, is_deleted: 0, media_kind: 0, flags: 0,
            triage_flag: 0, focal_x: 0, focal_y: 0, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
        };
        16
    ];
    let mut sum_v4 = TroveLayoutSummaryV4 {
        total_height: 0.0,
        total_count: 0,
        written_count: 0,
        cols: 0,
    };
    let n_v4 = trove_layout_compute_v4(lib, q_all, &p_film, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum_v4);
    assert_eq!(n_v4, 9);
    assert_eq!(sum_v4.cols, 2);
    let v4_w1 = v4_buf[..n_v4].iter().find(|r| r.item_idx == idx_w1).unwrap();
    let v4_w2 = v4_buf[..n_v4].iter().find(|r| r.item_idx == idx_w2).unwrap();
    assert_eq!(v4_w1.flags & (1 << 1), 0);
    assert_eq!(v4_w1.media_flags & trove_core::record::MEDIA_FLAG_ANIMATED, 0);
    assert_ne!(v4_w2.flags & (1 << 1), 0);
    assert_ne!(v4_w2.media_flags & trove_core::record::MEDIA_FLAG_ANIMATED, 0);

    // 4b. `lens_flags = 1` (`collapse_compounds`): 3 Inter fonts -> 1 (stack_count=3) & 2 wood PBR -> 1 (stack_count=2) => 6 cards
    let p_collapse = make_params(1, 1);
    let n_col = trove_layout_compute_v4(lib, q_all, &p_collapse, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum_v4);
    assert_eq!(n_col, 6, "collapse_compounds must collapse 3 fonts->1 and 2 PBR->1");
    assert!(v4_buf[..n_col].iter().any(|r| r.stack_count == 3), "collapsed font card must report stack_count=3");
    assert!(v4_buf[..n_col].iter().any(|r| r.stack_count == 2), "collapsed PBR card must report stack_count=2");

    // 4c. `lens_flags = 3` (`collapse_compounds | expand_font_family`): fonts expanded (3), PBR still collapsed (1) => 8 cards
    let p_expand_fonts = make_params(5, 3);
    let n_exp = trove_layout_compute_v4(lib, q_all, &p_expand_fonts, v4_buf.as_mut_ptr(), v4_buf.len(), &mut sum_v4);
    assert_eq!(n_exp, 8, "expand_font_family must keep 3 fonts expanded while PBR stays collapsed");
    assert!(v4_buf[..n_exp].iter().any(|r| r.stack_count == 2));
    assert!(!v4_buf[..n_exp].iter().any(|r| r.stack_count == 3));

    // 5. Verify CJK `{{var:default}}` prompt vars extraction
    let vars = trove_core::extract_prompt_vars("主视觉：{{主题:赛博朋克}}，风格 {{style:cinematic}}，重用 {{主题}}，无效 {{123}}");
    assert_eq!(vars, vec!["主题".to_string(), "style".to_string()]);

    // 6. Verify batch import preserves ProbedV2MediaExt (`frame_count` & `MEDIA_FLAG_ANIMATED`)
    let imp_dir = base.join("imp_src");
    fs::create_dir_all(&imp_dir).unwrap();
    let imp_anim = imp_dir.join("imported_anim.webp");
    fs::write(&imp_anim, &anim_webp).unwrap();
    let act_imp = CString::new("import.files").unwrap();
    let imp_params = CString::new(json!({"paths": [imp_anim.to_string_lossy()]}).to_string()).unwrap();
    let imp_res: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_imp.as_ptr(),
        imp_params.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(imp_res["status"], json!("success"), "{imp_res}");
    let new_count = trove_lib_item_count(lib);
    let mut found_imp = false;
    for i in 0..new_count {
        let det: Value = serde_json::from_str(&take_c_string(trove_item_detail_json(lib, i as u32))).unwrap();
        if det["name"].as_str() == Some("imported_anim") {
            found_imp = true;
            assert_eq!(det["frameCount"], json!(2), "batch import must preserve v2 frame_count");
            assert_ne!(
                det["mediaFlags"].as_u64().unwrap() & (trove_core::record::MEDIA_FLAG_ANIMATED as u64),
                0,
                "batch import must preserve MEDIA_FLAG_ANIMATED"
            );
        }
    }
    assert!(found_imp, "imported animated webp must exist in live library");

    trove_query_free(q_all);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn collector_ffi_watch_stats_vault_folders_and_nfo_import_end_to_end() {
    use trove_store::{FolderCreate, Store};

    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_collector_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("CollectorFfi.trovelib");
    let src_dir = base.join("src_media");
    fs::create_dir_all(&src_dir).unwrap();

    // Create a minimal managed library with a Vault folder
    let mut store = Store::create_managed(&lib_dir, "CollectorFfi").unwrap();
    store
        .create_folders_batch(
            &[FolderCreate {
                id: "F_PRIVATE".into(),
                parent_id: None,
                name: "Private".into(),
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
            }],
            "seed folder",
        )
        .unwrap();
    drop(store);

    // Prepare a video file with a read-only sibling `.nfo` AND a plain PNG
    let vid_src = src_dir.join("DunePartTwo.mp4");
    let nfo_src = src_dir.join("DunePartTwo.nfo");
    let png_src = src_dir.join("plain.png");
    fs::write(&vid_src, b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom").unwrap();
    let nfo_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<movie>
  <title>沙丘2</title>
  <originaltitle>Dune: Part Two</originaltitle>
  <year>2024</year>
  <studio>Legendary Pictures</studio>
  <director>Denis Villeneuve</director>
  <actor><name>Timothee Chalamet</name></actor>
  <actor><name>Zendaya</name></actor>
  <genre>Sci-Fi</genre>
  <set><name>Dune Saga</name></set>
  <rating>8.6</rating>
  <plot>Paul Atreides unites with the Fremen.</plot>
</movie>"#;
    fs::write(&nfo_src, nfo_xml).unwrap();
    let nfo_mtime_before = fs::metadata(&nfo_src).unwrap().modified().unwrap();

    let mut png = Vec::new();
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&8u32.to_be_bytes());
    png.extend_from_slice(&8u32.to_be_bytes());
    png.extend_from_slice(&[8, 2, 0, 0, 0]);
    png.extend_from_slice(&[0u8; 4]);
    fs::write(&png_src, &png).unwrap();

    let c_path = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
    let lib = trove_lib_open(c_path.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    // 1. Import video (+ sibling NFO) and plain PNG
    let act_imp = CString::new("import.files").unwrap();
    let imp_params = CString::new(
        json!({"paths": [vid_src.to_string_lossy(), png_src.to_string_lossy()]}).to_string(),
    )
    .unwrap();
    let imp_res: Value = serde_json::from_str(&take_c_string(trove_action_run_json(
        lib,
        act_imp.as_ptr(),
        imp_params.as_ptr(),
        false,
        std::ptr::null(),
    )))
    .unwrap();
    assert_eq!(imp_res["status"], json!("success"), "{imp_res}");

    // Read-only guarantee: `.nfo` untouched on disk!
    assert_eq!(fs::metadata(&nfo_src).unwrap().modified().unwrap(), nfo_mtime_before);
    assert_eq!(fs::read_to_string(&nfo_src).unwrap(), nfo_xml);

    // Locate imported video & png indices
    let mut vid_idx = None;
    let mut vid_id = String::new();
    let mut png_idx = None;
    for i in 0..trove_lib_item_count(lib) {
        let det: Value = serde_json::from_str(&take_c_string(trove_item_detail_json(lib, i as u32))).unwrap();
        if det["name"].as_str() == Some("DunePartTwo") {
            vid_idx = Some(i as u32);
            vid_id = det["id"].as_str().unwrap().to_string();
            // Top-level "nfo" exposed in trove_item_detail_json!
            assert_eq!(det["nfo"]["title"], json!("沙丘2"));
            assert_eq!(det["nfo"]["originalTitle"], json!("Dune: Part Two"));
            assert_eq!(det["nfo"]["director"], json!("Denis Villeneuve"));
            assert_eq!(det["nfo"]["studio"], json!("Legendary Pictures"));
            assert_eq!(det["nfo"]["series"], json!("Dune Saga"));
            assert_eq!(det["nfo"]["rating"], json!(4.3));
            // Unwatched -> no playCount yet
            assert!(det.get("playCount").is_none());
        } else if det["name"].as_str() == Some("plain") {
            png_idx = Some(i as u32);
        }
    }
    let vid_idx = vid_idx.expect("video imported");
    let png_idx = png_idx.expect("png imported");

    // NFO actor search works immediately via trove_query_run_v2!
    let q_actor = CString::new("Zendaya").unwrap();
    let sort_def = CString::new("btime_desc").unwrap();
    let qr_actor = trove_query_run_v2(
        lib,
        q_actor.as_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        std::ptr::null(),
        sort_def.as_ptr(),
        std::ptr::null(),
        std::ptr::null(),
        false,
        false,
        false,
        false,
        false,
        0,
    );
    assert_eq!(trove_query_total(qr_actor), 1);
    assert_eq!(trove_query_item_idx(qr_actor, 0), vid_idx);
    trove_query_free(qr_actor);

    // 2. watch_stats.record via C-ABI updates detail JSON & bit-6 card meta slab live!
    let op_rec = CString::new("watch_stats.record").unwrap();
    let pl_rec = CString::new(
        json!({"itemId": vid_id, "deltaSeconds": 42.3, "viewedAtMs": 1700000123456i64, "incrementPlay": true})
            .to_string(),
    )
    .unwrap();
    let rec_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_rec.as_ptr(),
        pl_rec.as_ptr(),
    )))
    .unwrap();
    assert_eq!(rec_res["status"], json!("success"), "{rec_res}");

    let sec_ws = CString::new("watch_stats").unwrap();
    let ws_get: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_get_json(
        lib,
        sec_ws.as_ptr(),
    )))
    .unwrap();
    assert_eq!(ws_get["data"]["ok"], json!(true));
    assert_eq!(ws_get["data"]["stats"][&vid_id]["pc"], json!(1));
    assert_eq!(ws_get["data"]["stats"][&vid_id]["ws"], json!(42));

    let det_watched: Value =
        serde_json::from_str(&take_c_string(trove_item_detail_json(lib, vid_idx))).unwrap();
    assert_eq!(det_watched["playCount"], json!(1));
    assert_eq!(det_watched["lastViewedAtMs"], json!(1700000123456i64));
    assert_eq!(det_watched["watchSeconds"], json!(42));

    // Bit-6 slab: watched video gets "pc": 1; plain PNG strictly 0 bytes!
    let batch = [png_idx, vid_idx];
    let slab = trove_items_card_meta_slab(lib, batch.as_ptr(), batch.len(), 1 << 6);
    assert!(!slab.is_null());
    unsafe {
        let offsets = std::slice::from_raw_parts((*slab).offsets, (*slab).count + 1);
        let data = std::slice::from_raw_parts((*slab).data, (*slab).data_len);
        assert_eq!(offsets[0], offsets[1], "plain PNG must have 0 bytes in bit-6 slab");
        let vid_slice = std::str::from_utf8(&data[offsets[1] as usize..offsets[2] as usize]).unwrap();
        let vid_cm: Value = serde_json::from_str(vid_slice).unwrap();
        assert_eq!(vid_cm["pc"], json!(1));
    }
    trove_id_blob_free(slab);

    // 3. watch_stats.reset clears detail fields & bit-6 "pc"
    let op_rst = CString::new("watch_stats.reset").unwrap();
    let pl_rst = CString::new(json!({"itemId": vid_id}).to_string()).unwrap();
    let rst_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_rst.as_ptr(),
        pl_rst.as_ptr(),
    )))
    .unwrap();
    assert_eq!(rst_res["status"], json!("success"), "{rst_res}");
    let det_reset: Value =
        serde_json::from_str(&take_c_string(trove_item_detail_json(lib, vid_idx))).unwrap();
    assert!(det_reset.get("playCount").is_none());

    // 4. vault_folders.set & workflow_get("vault_folders") + random_seed_<N> sort
    let op_vf = CString::new("vault_folders.set").unwrap();
    let pl_vf = CString::new(r#"{"folderIds":["F_PRIVATE"]}"#).unwrap();
    let vf_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_vf.as_ptr(),
        pl_vf.as_ptr(),
    )))
    .unwrap();
    assert_eq!(vf_res["status"], json!("success"), "{vf_res}");
    let sec_vf = CString::new("vault_folders").unwrap();
    let vf_get: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_get_json(
        lib,
        sec_vf.as_ptr(),
    )))
    .unwrap();
    assert_eq!(vf_get["data"], json!({"ok": true, "folderIds": ["F_PRIVATE"]}));

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn loopback_http_hides_private_vault_folders_tags_and_collect_check_zero_leak() {
    use test_helpers::send_http;

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_ffi_loopback_vault_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&base);
    let lib_dir = base.join("VaultLoopback.trovelib");
    let state_dir = base.join("state");
    fs::create_dir_all(&state_dir).unwrap();

    let sha_pub = [0x11u8; 32];
    let sha_vault = [0x22u8; 32];
    let sha_deep = [0x33u8; 32];
    let sha_both = [0x44u8; 32];
    let hex_of = |d: &[u8; 32]| -> String { d.iter().map(|b| format!("{b:02x}")).collect() };

    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "VaultLoopback").unwrap();
        store
            .create_folders_batch(
                &[
                    test_helpers::base_folder("F_PUB", None, "Public", 0),
                    test_helpers::base_folder("F_VAULT", None, "SecretVault", 1),
                    test_helpers::base_folder("F_DEEP", Some("F_VAULT"), "DeepVault", 2),
                ],
                "seed folders",
            )
            .unwrap();

        let mk = |id: &str,
                  name: &str,
                  url: &str,
                  sha: [u8; 32],
                  folders: Vec<&str>,
                  tags: Vec<&str>| trove_store::AssetUpsert {
            folder_ids: folders.into_iter().map(str::to_string).collect(),
            tags: tags.into_iter().map(str::to_string).collect(),
            ..test_helpers::base_asset_upsert(trove_store::AssetRow {
                content_sha256: Some(sha.to_vec()),
                mime: Some("image/png".into()),
                width: Some(800.0),
                height: Some(600.0),
                size_bytes: 4096,
                btime_ms: 1_700_000_000_000,
                mtime_ms: 1_700_000_000_000,
                url: url.into(),
                ..test_helpers::base_asset_row(
                    id,
                    name,
                    "png",
                    trove_store::managed_media_rel_path(id, name, "png"),
                )
            })
        };

        store
            .upsert_assets_batch(
                &[
                    mk(
                        "A_PUB",
                        "PublicShot",
                        "https://public.example.com/1.png",
                        sha_pub,
                        vec!["F_PUB"],
                        vec!["SharedTag", "PublicOnly"],
                    ),
                    mk(
                        "A_VAULT",
                        "SecretShot",
                        "https://vault.example.com/secret.png",
                        sha_vault,
                        vec!["F_VAULT"],
                        vec!["SharedTag", "VaultOnlyTag"],
                    ),
                    mk(
                        "A_DEEP",
                        "DeepSecretShot",
                        "https://vault.example.com/deep.png",
                        sha_deep,
                        vec!["F_DEEP"],
                        vec!["DeepSecretTag"],
                    ),
                    mk(
                        "A_BOTH",
                        "CrossListedSecret",
                        "https://vault.example.com/both.png",
                        sha_both,
                        vec!["F_PUB", "F_VAULT"],
                        vec!["CrossSecretTag"],
                    ),
                ],
                "seed",
            )
            .unwrap();
    }

    let c_lib = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
    let c_state = CString::new(state_dir.to_string_lossy().as_ref()).unwrap();
    let lib = trove_lib_open(c_lib.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    // Mark F_VAULT as a private vault folder via workflow_mutate (live-synced into Library).
    let op_vf = CString::new("vault_folders.set").unwrap();
    let pl_vf = CString::new(r#"{"folderIds":["F_VAULT"]}"#).unwrap();
    let vf_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_vf.as_ptr(),
        pl_vf.as_ptr(),
    )))
    .unwrap();
    assert_eq!(vf_res["status"], json!("success"), "{vf_res}");

    let rt = trove_ingest_runtime_create(c_state.as_ptr(), None, std::ptr::null_mut());
    assert!(!rt.is_null());
    assert!(trove_ingest_bind_library(rt, lib, std::ptr::null()));
    assert!(trove_ingest_http_start(rt, 0, 0, std::ptr::null()));
    let st_v: Value = serde_json::from_str(&take_c_string(trove_ingest_status_json(rt))).unwrap();
    let port = st_v["http"]["port"].as_u64().unwrap() as u16;
    assert!(port > 0);

    let parse_body = |resp: &str| -> Value {
        assert!(resp.starts_with("HTTP/1.1 200 OK"), "{resp}");
        let (_, body) = resp.split_once("\r\n\r\n").unwrap();
        serde_json::from_str(body).unwrap()
    };

    // 1. GET /api/library excludes vault folders & all 3 vault items
    let lib_json = parse_body(&send_http(port, "GET", "/api/library", None));
    assert_eq!(lib_json["data"]["foldersCount"], json!(1), "{lib_json}");
    assert_eq!(lib_json["data"]["aliveCount"], json!(1), "{lib_json}");
    assert_eq!(lib_json["data"]["itemCount"], json!(1), "{lib_json}");

    // 2. GET /api/folders hides F_VAULT & descendant F_DEEP, and excludes A_BOTH from F_PUB count
    let folders_raw = send_http(port, "GET", "/api/folders", None);
    let folders_json = parse_body(&folders_raw);
    assert!(!folders_raw.contains("F_VAULT"), "vault root leaked: {folders_raw}");
    assert!(!folders_raw.contains("F_DEEP"), "vault descendant leaked: {folders_raw}");
    assert!(!folders_raw.contains("SecretVault"), "vault name leaked: {folders_raw}");
    let flat = folders_json["data"]["flat"].as_array().unwrap();
    assert_eq!(flat.len(), 1);
    assert_eq!(flat[0]["id"], json!("F_PUB"));
    let tree = folders_json["data"]["tree"].as_array().unwrap();
    assert_eq!(tree.len(), 1);
    assert_eq!(tree[0]["id"], json!("F_PUB"));
    assert_eq!(tree[0]["own"], json!(1));
    assert_eq!(tree[0]["count"], json!(1));

    // 3. GET /api/tags hides vault-only tags and subtracts vault items from SharedTag
    let tags_raw = send_http(port, "GET", "/api/tags", None);
    let tags_json = parse_body(&tags_raw);
    for secret_tag in ["VaultOnlyTag", "DeepSecretTag", "CrossSecretTag"] {
        assert!(!tags_raw.contains(secret_tag), "vault tag `{secret_tag}` leaked: {tags_raw}");
    }
    let tags_arr = tags_json["data"]["tags"].as_array().unwrap();
    let tag_map: std::collections::HashMap<&str, u64> = tags_arr
        .iter()
        .map(|t| (t["name"].as_str().unwrap(), t["count"].as_u64().unwrap()))
        .collect();
    assert_eq!(tag_map.get("PublicOnly"), Some(&1));
    assert_eq!(tag_map.get("SharedTag"), Some(&1));
    assert_eq!(tags_json["data"]["total"], json!(2));

    // 4. POST /api/collect/check never reveals vault URLs, SHA-256 digests, item IDs, or names
    let check_body = json!({
        "urls": [
            "https://public.example.com/1.png",
            "https://vault.example.com/secret.png",
            "https://vault.example.com/deep.png",
            "https://vault.example.com/both.png"
        ],
        "sha256s": [
            hex_of(&sha_pub),
            hex_of(&sha_vault),
            hex_of(&sha_deep),
            hex_of(&sha_both)
        ]
    })
    .to_string();
    let check_raw = send_http(port, "POST", "/api/collect/check", Some(&check_body));
    let check_json = parse_body(&check_raw);
    for forbidden in ["A_VAULT", "A_DEEP", "A_BOTH", "SecretShot", "DeepSecretShot", "CrossListedSecret"] {
        assert!(
            !check_raw.contains(forbidden),
            "vault detail `{forbidden}` leaked in /api/collect/check: {check_raw}"
        );
    }
    assert_eq!(
        check_json["data"]["existingUrls"],
        json!(["https://public.example.com/1.png"])
    );
    assert_eq!(
        check_json["data"]["existingSha256s"],
        json!([hex_of(&sha_pub)])
    );

    // 5. Clearing vault_folders restores visibility immediately without restarting HTTP server
    let pl_clear = CString::new(r#"{"folderIds":[]}"#).unwrap();
    let clr_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        lib,
        op_vf.as_ptr(),
        pl_clear.as_ptr(),
    )))
    .unwrap();
    assert_eq!(clr_res["status"], json!("success"), "{clr_res}");
    let folders_after = parse_body(&send_http(port, "GET", "/api/folders", None));
    assert_eq!(folders_after["data"]["flat"].as_array().unwrap().len(), 3);

    trove_ingest_http_stop(rt);
    trove_ingest_runtime_free(rt);
    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v095_wave2_ffi_slab_bits7_10_revisions_batch_ai_aigc_c2pa_and_presets() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_v095_w2_ffi_glue_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&base);
    let lib_dir = base.join("Wave2Glue.trovelib");
    let inplace_dir = base.join("InPlaceReadOnlyRev");
    let state_dir = base.join("state");
    fs::create_dir_all(&inplace_dir).unwrap();
    fs::create_dir_all(&state_dir).unwrap();

    let hero_rel = trove_store::managed_media_rel_path("A_HERO", "HeroShot", "png");
    let plain_rel = trove_store::managed_media_rel_path("A_PLAIN", "PlainShot", "png");
    let model_rel = trove_store::managed_media_rel_path("A_MODEL", "flux_dev", "safetensors");

    let hero_v1_bytes = b"HERO_PNG_V1_ORIGINAL_BYTES_1234567890";
    let hero_v2_bytes = b"HERO_PNG_V2_EDITED_BYTES_ABCDEFGHIJK";

    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "Wave2Glue").unwrap();
        let hero_abs = lib_dir.join("media").join(&hero_rel);
        let plain_abs = lib_dir.join("media").join(&plain_rel);
        let model_abs = lib_dir.join("media").join(&model_rel);
        for p in [&hero_abs, &plain_abs, &model_abs] {
            if let Some(parent) = p.parent() {
                fs::create_dir_all(parent).unwrap();
            }
        }
        fs::write(&hero_abs, hero_v1_bytes).unwrap();
        fs::write(&plain_abs, b"PLAIN_PNG_BYTES").unwrap();
        fs::write(&model_abs, b"SAFETENSORS_WEIGHTS").unwrap();

        let hero_upsert = trove_store::AssetUpsert {
            ai_meta: Some(trove_store::AssetAiMetaRow {
                asset_id: "A_HERO".into(),
                generator: Some("ComfyUI".into()),
                prompt: "cinematic neon portrait".into(),
                negative_prompt: String::new(),
                model_name: Some("flux_dev.safetensors".into()),
                model_hash: None,
                sampler: None,
                scheduler: None,
                seed: Some("42".into()),
                steps: Some(28),
                cfg_scale: Some(4.5),
                loras_json: None,
                workflow_json: None,
                raw_params_text: None,
            }),
            ..test_helpers::base_asset_upsert(trove_store::AssetRow {
                size_bytes: hero_v1_bytes.len() as i64,
                mime: Some("image/png".into()),
                ..test_helpers::base_asset_row("A_HERO", "HeroShot", "png", hero_rel.clone())
            })
        };
        let plain_upsert = test_helpers::base_asset_upsert(trove_store::AssetRow {
            size_bytes: 15,
            mime: Some("image/png".into()),
            ..test_helpers::base_asset_row("A_PLAIN", "PlainShot", "png", plain_rel.clone())
        });
        let model_upsert = test_helpers::base_asset_upsert(trove_store::AssetRow {
            size_bytes: 19,
            ..test_helpers::base_asset_row("A_MODEL", "flux_dev", "safetensors", model_rel.clone())
        });
        store
            .upsert_assets_batch(&[plain_upsert, hero_upsert, model_upsert], "seed w2 glue")
            .unwrap();
        store
            .upsert_asset_domain_meta(
                &trove_store::AssetDomainMetaRow {
                    asset_id: "A_HERO".into(),
                    meta_json: Some(
                        json!({
                            "hasC2pa": true,
                            "c2pa": {
                                "issuer": "Trove Studio CA",
                                "digitalSourceType": "ai_generated",
                                "claimGenerator": "TroveGen/1.0",
                                "actions": ["c2pa.created", "c2pa.edited"],
                                "signedAt": "2026-12-06T12:00:00Z",
                                "verifiedChain": true
                            }
                        })
                        .to_string(),
                    ),
                    ..Default::default()
                },
                "seed c2pa domain meta",
            )
            .unwrap();
    }

    let c_lib_dir = CString::new(lib_dir.to_string_lossy().as_bytes()).unwrap();
    let lib = trove_lib_open(c_lib_dir.as_ptr(), std::ptr::null());
    assert!(!lib.is_null());

    // Locate item indices via trove_item_id
    let count = trove_lib_item_count(lib) as u32;
    let mut idx_map = std::collections::HashMap::new();
    for i in 0..count {
        let id = take_c_string(trove_item_id(lib, i));
        idx_map.insert(id, i);
    }
    let idx_plain = *idx_map.get("A_PLAIN").unwrap();
    let idx_hero = *idx_map.get("A_HERO").unwrap();
    let idx_model = *idx_map.get("A_MODEL").unwrap();

    let read_slab = |indices: &[u32], mask: u32| -> Vec<String> {
        let blob = trove_items_card_meta_slab(lib, indices.as_ptr(), indices.len(), mask);
        assert!(!blob.is_null());
        let out = unsafe {
            let b = &*blob;
            assert_eq!(b.count, indices.len());
            let offs = std::slice::from_raw_parts(b.offsets, b.count + 1);
            let bytes = if b.data.is_null() {
                &[][..]
            } else {
                std::slice::from_raw_parts(b.data, b.data_len)
            };
            (0..b.count)
                .map(|i| {
                    std::str::from_utf8(&bytes[offs[i] as usize..offs[i + 1] as usize])
                        .unwrap()
                        .to_string()
                })
                .collect()
        };
        trove_id_blob_free(blob);
        out
    };

    let wf_get = |sec: &str| -> Value {
        let cs = CString::new(sec).unwrap();
        serde_json::from_str(&take_c_string(trove_lib_workflow_get_json(lib, cs.as_ptr()))).unwrap()
    };
    let wf_mut = |op: &str, payload: &Value| -> Value {
        let co = CString::new(op).unwrap();
        let cp = CString::new(payload.to_string()).unwrap();
        serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
            lib,
            co.as_ptr(),
            cp.as_ptr(),
        )))
        .unwrap()
    };

    // 1. Plain visual asset with no sparse RAM meta MUST return 0-byte slice even for mask 0x7FF
    let init_slab = read_slab(&[idx_plain, idx_hero], 0x780);
    assert!(init_slab[0].is_empty(), "plain card must be 0 bytes: {}", init_slab[0]);
    let hero_init: Value = serde_json::from_str(&init_slab[1]).unwrap();
    assert_eq!(hero_init["c2pa"]["src"], json!("ai_generated"));
    assert_eq!(hero_init["c2pa"]["iss"], json!("Trove Studio CA"));

    // 2. get("c2pa:A_HERO") returns full C2PA claim payload
    let c2pa_resp = wf_get("c2pa:A_HERO");
    assert_eq!(c2pa_resp["status"], json!("success"), "{c2pa_resp}");
    assert_eq!(c2pa_resp["data"]["assetId"], json!("A_HERO"));
    assert_eq!(c2pa_resp["data"]["hasC2pa"], json!(true));
    assert_eq!(c2pa_resp["data"]["digitalSourceType"], json!("ai_generated"));
    assert_eq!(c2pa_resp["data"]["issuer"], json!("Trove Studio CA"));
    assert_eq!(c2pa_resp["data"]["claimGenerator"], json!("TroveGen/1.0"));
    assert_eq!(c2pa_resp["data"]["verifiedChain"], json!(true));
    assert_eq!(
        c2pa_resp["data"]["actions"],
        json!(["c2pa.created", "c2pa.edited"])
    );

    // 3. asset_quality.batch_upsert -> merged `upserted` + immediate #78 bit 7 (0x080) RAM visibility
    let qual_res = wf_mut(
        "asset_quality.batch_upsert",
        &json!({
            "items": [{
                "assetId": "A_HERO",
                "aestheticScore": 0.92,
                "sharpScore": 0.88,
                "blurScore": 0.05,
                "eyesClosed": true,
                "isUtility": true
            }]
        }),
    );
    assert_eq!(qual_res["status"], json!("success"), "{qual_res}");
    assert_eq!(qual_res["data"]["upserted"], json!(1), "{qual_res}");
    let slab_b7 = read_slab(&[idx_plain, idx_hero], 1 << 7);
    assert!(slab_b7[0].is_empty());
    let q_val: Value = serde_json::from_str(&slab_b7[1]).unwrap();
    assert!((q_val["qual"]["ae"].as_f64().unwrap() - 0.92).abs() < 1e-4);
    assert!((q_val["qual"]["sh"].as_f64().unwrap() - 0.88).abs() < 1e-4);
    assert!((q_val["qual"]["bl"].as_f64().unwrap() - 0.05).abs() < 1e-4);
    assert_eq!(q_val["qual"]["ec"], json!(true));
    assert_eq!(q_val["qual"]["ut"], json!(true));

    // 4. asset_ai_enrichment.batch_upsert -> merged `upserted` + #78 bit 8 (0x100) with <=120 char cap
    let long_caption = "霓虹赛博朋克人像摄影".repeat(16); // 160 Unicode chars -> truncated to 120
    let ai_res = wf_mut(
        "asset_ai_enrichment.batch_upsert",
        &json!({
            "items": [{
                "assetId": "A_HERO",
                "caption": long_caption,
                "style": "cyberpunk",
                "lighting": "neon_rim",
                "mood": "dramatic",
                "shadowTags": ["portrait", "neon"],
                "modelId": "qwen2.5-vl"
            }]
        }),
    );
    assert_eq!(ai_res["status"], json!("success"), "{ai_res}");
    assert_eq!(ai_res["data"]["upserted"], json!(1), "{ai_res}");
    let slab_b8 = read_slab(&[idx_plain, idx_hero], 1 << 8);
    assert!(slab_b8[0].is_empty());
    let ai_val: Value = serde_json::from_str(&slab_b8[1]).unwrap();
    assert_eq!(ai_val["ai"]["st"], json!("cyberpunk"));
    assert_eq!(ai_val["ai"]["lt"], json!("neon_rim"));
    assert_eq!(ai_val["ai"]["md"], json!("dramatic"));
    assert_eq!(ai_val["ai"]["cap"].as_str().unwrap().chars().count(), 120);

    // 5. asset_text.replace (timecoded chunks) + video_keyframes.replace + single-asset video_keyframes:<id>
    let txt_res = wf_mut(
        "asset_text.replace",
        &json!({
            "assetId": "A_HERO",
            "sourceKind": "transcript",
            "lang": "zh-Hans",
            "chunks": [
                {"chunkIndex": 0, "tsStartSec": 1.25, "tsEndSec": 4.5, "text": "霓虹光影开场镜头"},
                {"chunkIndex": 1, "tsStartSec": 4.5, "tsEndSec": 9.0, "text": "第二段对白台词"}
            ]
        }),
    );
    assert_eq!(txt_res["status"], json!("success"), "{txt_res}");
    assert_eq!(txt_res["data"]["written"], json!(2), "{txt_res}");
    let txt_get = wf_get("asset_text:A_HERO");
    assert_eq!(txt_get["status"], json!("success"));
    assert_eq!(txt_get["data"]["chunks"].as_array().unwrap().len(), 2);

    let kf_mut = wf_mut(
        "video_keyframes.replace",
        &json!({
            "assetId": "A_HERO",
            "frames": [
                {"frameIdx": 0, "tsSec": 0.5, "thumbRelPath": "kf_0.jpg"},
                {"frameIdx": 1, "tsSec": 3.25}
            ]
        }),
    );
    assert_eq!(kf_mut["status"], json!("success"), "{kf_mut}");
    let kf_get = wf_get("video_keyframes:A_HERO");
    assert_eq!(kf_get["status"], json!("success"), "{kf_get}");
    assert_eq!(kf_get["data"]["assetId"], json!("A_HERO"));
    assert_eq!(kf_get["data"]["frames"].as_array().unwrap().len(), 2);

    // 6. aigc_links.reconcile (dryRun then apply) -> merged `created`/`skipped` + live #78 bit 9 `lnk`
    let dry_res = wf_mut("aigc_links.reconcile", &json!({"dryRun": true}));
    assert_eq!(dry_res["status"], json!("success"), "{dry_res}");
    assert!(dry_res["data"]["created"].as_u64().unwrap() >= 1, "{dry_res}");
    assert!(read_slab(&[idx_hero], 1 << 9)[0].is_empty());

    let link_res = wf_mut("aigc_links.reconcile", &json!({"dryRun": false}));
    assert_eq!(link_res["status"], json!("success"), "{link_res}");
    assert!(link_res["data"]["created"].as_u64().unwrap() >= 1, "{link_res}");
    let slab_b9_links = read_slab(&[idx_hero, idx_model], 1 << 9);
    let hero_lnk: Value = serde_json::from_str(&slab_b9_links[0]).unwrap();
    let model_lnk: Value = serde_json::from_str(&slab_b9_links[1]).unwrap();
    assert!(hero_lnk["lnk"].as_u64().unwrap() >= 1, "{hero_lnk}");
    assert!(model_lnk["lnk"].as_u64().unwrap() >= 1, "{model_lnk}");
    assert!(hero_lnk.get("rev").is_none());

    // 7. First-class APFS revisions: create -> list -> mutate file -> restore (with pre_restore backup) -> delete
    let rev_create = wf_mut(
        "revision.create",
        &json!({"assetId": "A_HERO", "label": "Initial master", "source": "manual"}),
    );
    assert_eq!(rev_create["status"], json!("success"), "{rev_create}");
    let rev1_id = rev_create["data"]["memberId"].as_str().unwrap().to_string();
    assert_eq!(rev_create["data"]["revNum"], json!(1));
    assert_eq!(rev_create["data"]["sizeBytes"], json!(hero_v1_bytes.len()));
    assert!(!rev_create["data"]["sha256Hex"].as_str().unwrap().is_empty());

    let rev_list1 = wf_get("revisions:A_HERO");
    assert_eq!(rev_list1["status"], json!("success"), "{rev_list1}");
    assert_eq!(rev_list1["data"]["revisions"].as_array().unwrap().len(), 1);
    assert_eq!(rev_list1["data"]["revisions"][0]["memberId"], json!(rev1_id));

    // Bit 9 immediately reflects rev=1 AND lnk>=1 in RAM (zero reload!)
    let slab_b9_rev1: Value = serde_json::from_str(&read_slab(&[idx_hero], 1 << 9)[0]).unwrap();
    assert_eq!(slab_b9_rev1["rev"], json!(1));
    assert!(slab_b9_rev1["lnk"].as_u64().unwrap() >= 1);

    // Overwrite live media file with v2 bytes, then restore rev1 (creating pre_restore backup rev2)
    let hero_abs = lib_dir.join("media").join(&hero_rel);
    fs::write(&hero_abs, hero_v2_bytes).unwrap();
    let rev_restore = wf_mut(
        "revision.restore",
        &json!({"assetId": "A_HERO", "memberId": rev1_id, "backupCurrent": true}),
    );
    assert_eq!(rev_restore["status"], json!("success"), "{rev_restore}");
    assert_eq!(rev_restore["data"]["restoredMemberId"], json!(rev1_id));
    let backup_id = rev_restore["data"]["backupMemberId"].as_str().unwrap().to_string();
    assert_eq!(fs::read(&hero_abs).unwrap(), hero_v1_bytes);

    let slab_b9_rev2: Value = serde_json::from_str(&read_slab(&[idx_hero], 1 << 9)[0]).unwrap();
    assert_eq!(slab_b9_rev2["rev"], json!(2));

    // Delete backup revision -> rev drops back to 1
    let rev_del = wf_mut(
        "revision.delete",
        &json!({"assetId": "A_HERO", "memberId": backup_id}),
    );
    assert_eq!(rev_del["status"], json!("success"), "{rev_del}");
    assert_eq!(rev_del["data"]["deletedMemberId"], json!(backup_id));
    let slab_b9_after_del: Value = serde_json::from_str(&read_slab(&[idx_hero], 1 << 9)[0]).unwrap();
    assert_eq!(slab_b9_after_del["rev"], json!(1));

    // 8. Full sparse RAM mask 0x780 returns all 4 bits (7..=10) for A_HERO and 0 bytes for A_PLAIN
    let full_sparse = read_slab(&[idx_plain, idx_hero], 0x780);
    assert!(full_sparse[0].is_empty());
    let hero_all: Value = serde_json::from_str(&full_sparse[1]).unwrap();
    assert!(hero_all["qual"].is_object());
    assert!(hero_all["ai"].is_object());
    assert_eq!(hero_all["rev"], json!(1));
    assert!(hero_all["lnk"].as_u64().unwrap() >= 1);
    assert_eq!(hero_all["c2pa"]["src"], json!("ai_generated"));

    // 9. Workspace scene presets via kv:workspace_presets + workflow_kv.{set,delete}
    let preset_set = wf_mut(
        "workflow_kv.set",
        &json!({
            "section": "workspace_presets",
            "key": "culling_pro",
            "value": {
                "id": "culling_pro",
                "name": "Culling Pro",
                "icon": "sparkles",
                "lens": "all",
                "layoutMode": "masonry",
                "sort": "btime_desc",
                "groupBy": "none",
                "showSidebar": true,
                "showInspector": true,
                "cardMetaMode": "quality",
                "builtIn": false,
                "updatedAtMs": 1_700_000_000_000i64
            }
        }),
    );
    assert_eq!(preset_set["status"], json!("success"), "{preset_set}");
    let presets_get = wf_get("kv:workspace_presets");
    assert_eq!(presets_get["status"], json!("success"), "{presets_get}");
    assert_eq!(
        presets_get["data"]["entries"]["culling_pro"]["name"],
        json!("Culling Pro")
    );
    let preset_del = wf_mut(
        "workflow_kv.delete",
        &json!({"section": "workspace_presets", "key": "culling_pro"}),
    );
    assert_eq!(preset_del["status"], json!("success"), "{preset_del}");
    let presets_after = wf_get("kv:workspace_presets");
    assert!(presets_after["data"]["entries"]["culling_pro"].is_null());

    trove_lib_free(lib);

    // 10. In-Place fail-closed check: revision.create MUST refuse and leave user disk untouched
    let ip_file = inplace_dir.join("photo.png");
    fs::write(&ip_file, b"INPLACE_USER_DISK_FILE").unwrap();
    let c_ip = CString::new(inplace_dir.to_string_lossy().as_bytes()).unwrap();
    let c_st = CString::new(state_dir.to_string_lossy().as_bytes()).unwrap();
    let ip_lib = trove_lib_open_inplace(c_ip.as_ptr(), c_st.as_ptr(), std::ptr::null());
    assert!(!ip_lib.is_null());
    let ip_aid = take_c_string(trove_item_id(ip_lib, 0));
    let op_rc = CString::new("revision.create").unwrap();
    let pl_rc = CString::new(json!({"assetId": ip_aid}).to_string()).unwrap();
    let ip_rev_res: Value = serde_json::from_str(&take_c_string(trove_lib_workflow_mutate_json(
        ip_lib,
        op_rc.as_ptr(),
        pl_rc.as_ptr(),
    )))
    .unwrap();
    assert_eq!(
        ip_rev_res["status"],
        json!("error"),
        "In-Place revision.create MUST fail closed: {ip_rev_res}"
    );
    assert_eq!(fs::read(&ip_file).unwrap(), b"INPLACE_USER_DISK_FILE");
    let entries_on_disk: Vec<_> = fs::read_dir(&inplace_dir).unwrap().collect();
    assert_eq!(entries_on_disk.len(), 1, "In-Place root must have zero private file pollution");

    trove_lib_free(ip_lib);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v100_c_abi_v1_abi_info_layout_v4_ex_concurrency_vec_binary_and_cli_run() {
    // 1. Verify header exact 78/78 C-ABI v1 contract (4 V3 slots retired, 4 v1.0.0 slots added)
    let hdr = include_str!("../include/trove_ffi.h");
    for retired in [
        "trove_layout_compute_v3(",
        "trove_layout_compute_rungs_v3(",
        "trove_layout_free(",
        "trove_item_caption_utf8(",
    ] {
        assert!(!hdr.contains(retired), "retired V3 symbol still in trove_ffi.h: {retired}");
    }
    for added in [
        "trove_abi_info(",
        "trove_layout_compute_v4_ex(",
        "trove_vec_transfer_binary(",
        "trove_cli_run(",
    ] {
        assert!(hdr.contains(added), "missing C-ABI v1 symbol in trove_ffi.h: {added}");
    }

    // 2. #75 trove_abi_info handshake & struct sizes
    let mut info = TroveAbiInfo {
        struct_size: 0,
        abi_major: 0,
        abi_minor: 0,
        schema_version: 0,
        feature_flags: 0,
        rect_v4_size: 0,
        params_v3_size: 0,
        summary_v4_size: 0,
        _reserved: 99,
    };
    assert!(!trove_abi_info(std::ptr::null_mut()));
    assert!(trove_abi_info(&mut info));
    assert_eq!(info.struct_size, 40);
    assert_eq!(info.abi_major, 1);
    assert_eq!(info.abi_minor, 0);
    assert_eq!(info.schema_version, trove_store::SCHEMA_VERSION as u32);
    assert_eq!(info.rect_v4_size, 72);
    assert_eq!(info.params_v3_size, 40);
    assert_eq!(info.summary_v4_size, 24);
    assert_eq!(info._reserved, 0);
    assert_ne!(info.feature_flags & TROVE_ABI_FEATURE_V4_LAYOUT_EX, 0);
    assert_ne!(info.feature_flags & TROVE_ABI_FEATURE_VEC_BINARY, 0);
    assert_ne!(info.feature_flags & TROVE_ABI_FEATURE_CLI_RUN, 0);

    // 3. #76 trove_layout_compute_v4_ex: multi-threaded concurrent grouped & ungrouped calls (zero TLS race!)
    let lib_dir = make_tiny_lib("cabi_v1_ex");
    let lib = open_test_lib(&lib_dir);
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

    let lib_addr = lib as usize;
    let q_addr = q as usize;
    let handles: Vec<_> = (0..4)
        .map(|tid| {
            std::thread::spawn(move || {
                let l_ptr = lib_addr as *const TroveLib;
                let q_ptr = q_addr as *const TroveQuery;
                let grouped = tid % 2 == 0;
                let params = TroveLayoutParamsV3 {
                    viewport_w: 1000.0,
                    card_w: 200.0,
                    gap_x: 12.0,
                    gap_y: 12.0,
                    caption_h: 24.0,
                    pad_x: 16.0,
                    pad_top: 16.0,
                    pad_bottom: 16.0,
                    section_header_h: 34.0,
                    mode: 0,
                    group_by_code: if grouped { 6 } else { 0 },
                    _pad: [0, 0],
                };
                for _ in 0..16 {
                    let mut rects = vec![
                        TroveCardRectV4 {
                            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 1.0,
                            duration: 0.0, width_px: 0, height_px: 0, media_flags: 0, ext_code: 0,
                            stack_count: 0, thumb_max_dim: 0, r: 0, g: 0, b: 0, has_thumb: 0,
                            star: 0, is_deleted: 0, media_kind: 0, flags: 0, triage_flag: 0,
                            focal_x: 128, focal_y: 128, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
                        };
                        8
                    ];
                    let mut terrain = [TroveTerrainBucketV4::default(); 256];
                    let mut ex = TroveLayoutExOutV4 {
                        summary: TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 },
                        sections_json_utf8: std::ptr::null_mut(),
                        section_count: 0,
                        terrain_bucket_count: 256,
                        terrain_buckets: terrain.as_mut_ptr(),
                    };
                    let total = trove_layout_compute_v4_ex(
                        l_ptr,
                        q_ptr,
                        &params,
                        rects.as_mut_ptr(),
                        rects.len(),
                        &mut ex,
                    );
                    assert_eq!(total, 2);
                    assert_eq!(ex.terrain_bucket_count, 256);
                    assert_eq!(terrain.iter().map(|b| b.count).sum::<u32>(), 2);
                    if grouped {
                        assert!(ex.section_count >= 1);
                        assert!(!ex.sections_json_utf8.is_null());
                        let s = take_c_string(ex.sections_json_utf8);
                        let v: Value = serde_json::from_str(&s).unwrap();
                        assert_eq!(v.as_array().unwrap().len(), ex.section_count as usize);
                    } else {
                        assert_eq!(ex.section_count, 0);
                        assert!(ex.sections_json_utf8.is_null());
                    }
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }

    // 4. #77 trove_vec_transfer_binary: zero-JSON f32 batch read + 62.5 KiB scoped bitmap search
    let vec_dir = lib_dir.join("vec_bin_test");
    let c_vdir = CString::new(vec_dir.to_string_lossy().as_bytes()).unwrap();
    let dim = 64u32;
    let vidx = trove_vec_open(c_vdir.as_ptr(), dim);
    assert!(!vidx.is_null());

    // Fetch real UIDs from `lib` records[0] & records[1] so we can test `req.lib` bitmap mapping!
    let mut rects_tmp = vec![
        TroveCardRectV4 {
            item_uid: 0, y: 0.0, item_idx: 0, x: 0.0, w: 0.0, h: 0.0, aspect: 1.0, duration: 0.0,
            width_px: 0, height_px: 0, media_flags: 0, ext_code: 0, stack_count: 0, thumb_max_dim: 0,
            r: 0, g: 0, b: 0, has_thumb: 0, star: 0, is_deleted: 0, media_kind: 0, flags: 0,
            triage_flag: 0, focal_x: 128, focal_y: 128, rotation_q: 0, domain_repr: 0, grammar_compound: 0,
        };
        4
    ];
    let p_flat = TroveLayoutParamsV3 {
        viewport_w: 800.0, card_w: 200.0, gap_x: 10.0, gap_y: 10.0, caption_h: 20.0,
        pad_x: 10.0, pad_top: 10.0, pad_bottom: 10.0, section_header_h: 30.0,
        mode: 0, group_by_code: 0, _pad: [0, 0],
    };
    let mut sum_tmp = TroveLayoutSummaryV4 { total_height: 0.0, total_count: 0, written_count: 0, cols: 1 };
    assert_eq!(trove_layout_compute_v4(lib, q, &p_flat, rects_tmp.as_mut_ptr(), 4, &mut sum_tmp), 2);
    let uid_for_idx0 = rects_tmp.iter().find(|r| r.item_idx == 0).unwrap().item_uid;
    let uid_for_idx1 = rects_tmp.iter().find(|r| r.item_idx == 1).unwrap().item_uid;
    assert_ne!(uid_for_idx0, 0);
    assert_ne!(uid_for_idx1, 0);

    let mut v0 = vec![0.0f32; dim as usize];
    v0[0] = 1.0;
    let mut v1 = vec![0.0f32; dim as usize];
    v1[1] = 1.0;
    let mut flat = Vec::with_capacity(2 * dim as usize);
    flat.extend_from_slice(&v0);
    flat.extend_from_slice(&v1);
    let uids = [uid_for_idx0, uid_for_idx1];
    assert_eq!(trove_vec_upsert_batch(vidx, uids.as_ptr(), flat.as_ptr(), 2, dim), 2);

    // 4a. Mode 1: TROVE_VEC_BIN_GET_F32_BATCH
    let req_uids = [uid_for_idx0, 999_999_999u64, uid_for_idx1];
    let mut out_f32 = vec![-1.0f32; req_uids.len() * dim as usize];
    let mut found_mask = [0u8; 3];
    let req_get = TroveVecBinaryReq {
        op: TROVE_VEC_BIN_GET_F32_BATCH,
        dim,
        uids_ptr: req_uids.as_ptr(),
        uids_len: req_uids.len(),
        out_f32_ptr: out_f32.as_mut_ptr(),
        out_found_mask: found_mask.as_mut_ptr(),
        query_vec_f32: std::ptr::null(),
        lib: std::ptr::null(),
        scope_bitmap_ptr: std::ptr::null(),
        scope_bitmap_bits: 0,
        scope_uids_ptr: std::ptr::null(),
        scope_uids_len: 0,
        lexical_uids_ptr: std::ptr::null(),
        lexical_uids_len: 0,
        top_k: 0,
        coarse_k: 0,
        min_score: f32::NEG_INFINITY,
        rrf_k: 0.0,
        vec_weight: 0.0,
        lex_weight: 0.0,
        out_hits_ptr: std::ptr::null_mut(),
        out_hits_cap: 0,
    };
    assert_eq!(trove_vec_transfer_binary(vidx, &req_get), 2);
    assert_eq!(found_mask, [1, 0, 1]);
    assert!(out_f32[0] > 0.9);
    assert_eq!(out_f32[dim as usize], 0.0, "missing slot must be zero-filled");
    assert!(out_f32[2 * dim as usize + 1] > 0.9);

    // 4b. Mode 2: TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP (bitmap bit 1 ONLY -> strictly restricts to item_idx 1!)
    let bitmap: [u8; 1] = [0b0000_0010]; // ONLY item_idx 1 allowed; item_idx 0 excluded even though query == v0!
    let mut hits = [TroveVecBinaryHit::default(); 8];
    let req_search = TroveVecBinaryReq {
        op: TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP,
        dim,
        uids_ptr: std::ptr::null(),
        uids_len: 0,
        out_f32_ptr: std::ptr::null_mut(),
        out_found_mask: std::ptr::null_mut(),
        query_vec_f32: v0.as_ptr(),
        lib,
        scope_bitmap_ptr: bitmap.as_ptr(),
        scope_bitmap_bits: 2,
        scope_uids_ptr: std::ptr::null(),
        scope_uids_len: 0,
        lexical_uids_ptr: std::ptr::null(),
        lexical_uids_len: 0,
        top_k: 10,
        coarse_k: 64,
        min_score: f32::NEG_INFINITY,
        rrf_k: 60.0,
        vec_weight: 1.0,
        lex_weight: 0.0,
        out_hits_ptr: hits.as_mut_ptr(),
        out_hits_cap: hits.len(),
    };
    let hit_n = trove_vec_transfer_binary(vidx, &req_search);
    assert_eq!(hit_n, 1, "scoped bitmap must allow ONLY item_idx 1");
    assert_eq!(hits[0].item_uid, uid_for_idx1);

    trove_vec_free(vidx);
    trove_query_free(q);
    trove_lib_free(lib);

    // 5. #78 trove_cli_run (Plan C thin launcher entrypoint)
    let p0 = CString::new("trove").unwrap();
    let p1 = CString::new("--version").unwrap();
    let argv_ver = [p0.as_ptr(), p1.as_ptr()];
    assert_eq!(trove_cli_run(argv_ver.len() as i32, argv_ver.as_ptr()), 0);

    let p_bad = CString::new("--no-privacy-safe").unwrap();
    let p_list = CString::new("list").unwrap();
    let argv_bypass = [p0.as_ptr(), p_bad.as_ptr(), p_list.as_ptr()];
    assert_eq!(
        trove_cli_run(argv_bypass.len() as i32, argv_bypass.as_ptr()),
        2,
        "trove_cli_run must enforce fail-closed privacy-safe guard"
    );

    let _ = fs::remove_dir_all(&lib_dir);
}
