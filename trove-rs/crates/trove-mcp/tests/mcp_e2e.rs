use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::io::{Cursor, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;
use trove_core::{is_valid_library_dir, Library};
use trove_mcp::semantic_client::parse_loopback_gui_url;
use trove_mcp::*;
use trove_store::InPlaceOpenOptions;

mod test_helpers {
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
            width: Some(128.0),
            height: Some(128.0),
            size_bytes: 0,
            duration_sec: None,
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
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
}

fn temp_base(tag: &str) -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_mcp_{tag}_{}_{nanos}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn make_wave_bmp(w: u32, h: u32, bias: i16, invert: bool) -> Vec<u8> {
    let row_stride = ((w as usize * 3) + 3) & !3;
    let px_bytes = row_stride * h as usize;
    let file_size = 54 + px_bytes;
    let mut out = Vec::with_capacity(file_size);
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(file_size as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&54u32.to_le_bytes());
    out.extend_from_slice(&40u32.to_le_bytes());
    out.extend_from_slice(&(w as i32).to_le_bytes());
    out.extend_from_slice(&(h as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&24u16.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&(px_bytes as u32).to_le_bytes());
    out.extend_from_slice(&[0u8; 16]);
    let mut row = vec![0u8; row_stride];
    for y in 0..h as usize {
        for x in 0..w as usize {
            let fx = x as f64 / w as f64;
            let fy = y as f64 / h as f64;
            let wave = ((fx * 9.0 + fy * 3.0).sin() * 90.0
                + (fy * 7.0).cos() * 40.0
                + 128.0) as i16;
            let v = (if invert { 255 - wave } else { wave } + bias).clamp(0, 255) as u8;
            row[x * 3] = v;
            row[x * 3 + 1] = v;
            row[x * 3 + 2] = v;
        }
        out.extend_from_slice(&row);
    }
    out
}

fn mk_folder(id: &str, parent: Option<&str>, name: &str, mcp: bool) -> trove_store::FolderCreate {
    trove_store::FolderCreate {
        id: id.into(),
        parent_id: parent.map(str::to_string),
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
    }
}

#[allow(clippy::too_many_arguments)]
fn mk_asset_rich(
    lib_dir: &Path,
    id: &str,
    name: &str,
    ext: &str,
    bytes: &[u8],
    folders: Vec<&str>,
    tags: Vec<&str>,
    btime: i64,
    star: i64,
    triage: i64,
    deleted: bool,
    dominant_rgb: Option<[u8; 3]>,
    ocr_text: Option<&str>,
    person_ids: Vec<&str>,
) -> trove_store::AssetUpsert {
    let rel = trove_store::managed_media_rel_path(id, name, ext);
    let dst = lib_dir.join("media").join(&rel);
    std::fs::create_dir_all(dst.parent().unwrap()).unwrap();
    std::fs::write(&dst, bytes).unwrap();
    let dom_i64 = dominant_rgb
        .map(|rgb| ((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64));
    let pal_json = dominant_rgb.map(|rgb| {
        json!([{"color": [rgb[0], rgb[1], rgb[2]], "ratio": 80.0}]).to_string()
    });
    trove_store::AssetUpsert {
        folder_ids: folders.into_iter().map(str::to_string).collect(),
        tags: tags.into_iter().map(str::to_string).collect(),
        ocr: ocr_text.map(|t| trove_store::AssetOcrRow {
            asset_id: id.into(),
            text: t.into(),
            empty_stamp: None,
            lang: Some("zh-Hans".into()),
            updated_at_ms: btime,
        }),
        person_ids: person_ids.into_iter().map(str::to_string).collect(),
        ..test_helpers::base_asset_upsert(trove_store::AssetRow {
            mime: Some("image/png".into()),
            size_bytes: bytes.len() as i64,
            btime_ms: btime,
            mtime_ms: btime,
            star,
            triage,
            is_deleted: deleted,
            deleted_at_ms: if deleted { Some(btime + 100) } else { None },
            dominant_rgb: dom_i64,
            palettes_json: pal_json,
            ..test_helpers::base_asset_row(id, name, ext, rel)
        })
    }
}

#[test]
fn mcp2_protocol_negotiation_branding_and_tool_annotations() {
    let base = temp_base("proto");
    let lib_dir = base.join("Proto.trovelib");
    let _store = trove_store::Store::create_managed(&lib_dir, "Proto").unwrap();
    let mut sess = Session::new(lib_dir.clone(), None, None, false, true, None, None);

    // Default / 2025-03-26 / 2025-06-18 / 2024-11-05 negotiation
    for (req_ver, expect_ver) in [
        (Some("2025-03-26"), "2025-03-26"),
        (Some("2025-06-18"), "2025-06-18"),
        (Some("2024-11-05"), "2024-11-05"),
        (Some("2099-01-01"), "2025-03-26"),
        (None, "2025-03-26"),
    ] {
        let params = match req_ver {
            Some(v) => json!({"protocolVersion": v}),
            None => json!({}),
        };
        let resp = handle_msg(
            &mut sess,
            &json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": params}),
        )
        .unwrap();
        assert_eq!(resp["result"]["protocolVersion"], json!(expect_ver));
        let title = resp["result"]["serverInfo"]["title"].as_str().unwrap();
        assert!(title.contains("Trove 资源库"), "bad title: {title}");
        assert!(!title.contains("Eagle 库"), "stale Eagle copy in title: {title}");
        assert!(resp["result"]["capabilities"]["resources"].is_object());
        assert!(resp["result"]["capabilities"]["prompts"].is_object());
    }

    // Verify exact unified MCP 3.0 tool counts: 33 read-only, 84 total
    // (zero duplicate names; excludes restricted admin/privacy/host-FS-escape actions)
    let ro_tools = build_tools(false);
    assert_eq!(ro_tools.len(), 33, "expected exact 33 read-only MCP 3.0 tools");

    let tools_resp = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
    )
    .unwrap();
    let tools = tools_resp["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 84, "expected exact 84 unified MCP 3.0 tools");
    let mut names: HashSet<&str> = HashSet::new();
    for t in tools {
        let n = t.get("name").and_then(|v| v.as_str()).unwrap();
        assert!(names.insert(n), "duplicate tool name in tools/list: {n}");
    }
    for required_tool in [
        "list_libraries",
        "switch_library",
        "library_info",
        "library_health_check",
        "search_items",
        "item_get",
        "item_thumbnail",
        "item_contact_sheet",
        "item_reveal_in_gui",
        "ocr_search",
        "workflow_query",
        "semantic_search",
        "color_similar",
        "people_list",
        "item_update",
        "item_batch_update",
        "moodboard_create",
        "moodboard_update",
        "stack_create",
        "stack_update",
        "stack_dissolve",
        "video_bookmarks_get",
        "video_bookmarks_mutate",
        "export_to_root",
        "import_from_root",
        "collect_url",
        "undo",
        "redo",
    ] {
        assert!(names.contains(required_tool), "missing tool: {required_tool}");
    }
    for t in tools {
        let ann = t
            .get("annotations")
            .and_then(|v| v.as_object())
            .unwrap_or_else(|| panic!("missing annotations on tool {}", t["name"]));
        for hint in ["readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"] {
            assert!(
                ann.get(hint).and_then(|v| v.as_bool()).is_some(),
                "missing {hint} on tool {}",
                t["name"]
            );
        }
    }
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn duplicates_schema_declares_exact_and_similar_modes() {
    let tools = build_tools(false);
    let dup = tools
        .iter()
        .find(|t| t.get("name").and_then(|v| v.as_str()) == Some("duplicates"))
        .expect("duplicates tool must exist");
    let props = dup["inputSchema"]["properties"].as_object().unwrap();
    assert_eq!(props["mode"]["enum"], json!(["exact", "similar"]));
    assert!(props.get("threshold").is_some());
}

#[test]
fn mcp_duplicates_similar_mode_finds_near_matches_with_zero_leak() {
    let base = temp_base("sim_dup");
    let lib_dir = base.join("SimMcp.trovelib");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let mut store = trove_store::Store::create_managed(&lib_dir, "SimMcp").unwrap();
    store
        .create_folders_batch(
            &[
                mk_folder("F_PUB", None, "Public", true),
                mk_folder("F_HIDDEN", None, "HiddenVault", false),
            ],
            "seed folders",
        )
        .unwrap();

    let mk_asset = |id: &str, name: &str, bytes: &[u8], fid: &str, btime: i64| {
        mk_asset_rich(
            &lib_dir,
            id,
            name,
            "bmp",
            bytes,
            vec![fid],
            vec![],
            btime,
            0,
            0,
            false,
            None,
            None,
            vec![],
        )
    };
    store
        .upsert_assets_batch(
            &[
                mk_asset("PUB_1", "public_one", &make_wave_bmp(64, 64, 0, false), "F_PUB", 1000),
                mk_asset("PUB_2", "public_two", &make_wave_bmp(48, 48, 6, false), "F_PUB", 2000),
                mk_asset("SEC_3", "secret_clone", &make_wave_bmp(64, 64, 0, false), "F_HIDDEN", 1500),
                mk_asset("PUB_DIFF", "public_diff", &make_wave_bmp(64, 64, 0, true), "F_PUB", 3000),
            ],
            "seed",
        )
        .unwrap();
    drop(store);

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        false,
        None,
        None,
    );
    let res = call_tool(
        &mut sess,
        "duplicates",
        json!({"mode": "similar", "threshold": 3, "minSize": 0})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(res["mode"], json!("similar"));
    assert_eq!(res["groupTotal"], json!(1));
    assert_eq!(res["scanned"], json!(3));
    let ser = serde_json::to_string(&res).unwrap();
    assert!(ser.contains("PUB_1") && ser.contains("PUB_2"));
    assert!(!ser.contains("SEC_3") && !ser.contains("secret_clone"));

    assert!(call_tool(
        &mut sess,
        "duplicates",
        json!({"mode": "similar", "threshold": 99})
            .as_object()
            .unwrap()
    )
    .is_err());

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp2_multimodal_resources_prompts_semantic_color_people_workflow_and_data_version_sync() {
    let base = temp_base("mcp2_full");
    let lib_dir = base.join("Studio.trovelib");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let mut store = trove_store::Store::create_managed(&lib_dir, "Studio").unwrap();
    let lib_id = store.library_id().to_string();
    store
        .create_folders_batch(
            &[
                mk_folder("F_PUB", None, "Editorial", true),
                mk_folder("F_PRIV", None, "PrivateVault", false),
            ],
            "seed folders",
        )
        .unwrap();

    let bmp_large = make_wave_bmp(640, 480, 0, false);
    let write_media = |id: &str, name: &str| {
        let rel = trove_store::managed_media_rel_path(id, name, "bmp");
        let dst = lib_dir.join("media").join(&rel);
        std::fs::create_dir_all(dst.parent().unwrap()).unwrap();
        std::fs::write(&dst, &bmp_large).unwrap();
        rel
    };
    let rel_a = write_media("ITEM_A", "sunset_portrait");
    let rel_b = write_media("ITEM_B", "ocean_blue");
    let rel_s = write_media("ITEM_SEC", "secret_plan");

    let wf_json = r#"{"1":{"class_type":"KSampler","inputs":{"seed":42}}}"#;
    let mk_upsert = |id: &str, name: &str, rel: String, fid: &str, rgb: [u8; 3], ai: bool, ocr: Option<&str>| {
        let dom = ((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64);
        let pal = json!([{"color": rgb, "ratio": 85.0}]).to_string();
        trove_store::AssetUpsert {
            folder_ids: vec![fid.into()],
            tags: vec![format!("tag_{name}")],
            ai_meta: if ai {
                Some(trove_store::AssetAiMetaRow {
                    asset_id: id.into(),
                    generator: Some("ComfyUI".into()),
                    prompt: "golden hour portrait cinematic".into(),
                    negative_prompt: "blurry".into(),
                    model_name: Some("flux-dev".into()),
                    model_hash: Some("deadbeef".into()),
                    sampler: Some("euler".into()),
                    scheduler: Some("normal".into()),
                    seed: Some("42".into()),
                    steps: Some(28),
                    cfg_scale: Some(4.5),
                    loras_json: Some(r#"["film_grain:0.8","portrait_v2:0.6"]"#.into()),
                    workflow_json: Some(wf_json.into()),
                    raw_params_text: Some("Steps: 28, Seed: 42".into()),
                })
            } else {
                None
            },
            ocr: ocr.map(|t| trove_store::AssetOcrRow {
                asset_id: id.into(),
                text: t.into(),
                empty_stamp: None,
                lang: Some("en".into()),
                updated_at_ms: 1000,
            }),
            ..test_helpers::base_asset_upsert(trove_store::AssetRow {
                mime: Some("image/bmp".into()),
                width: Some(640.0),
                height: Some(480.0),
                size_bytes: bmp_large.len() as i64,
                btime_ms: 1000,
                mtime_ms: 1000,
                star: 4,
                triage: 1,
                annotation: format!("note for {name}"),
                dominant_rgb: Some(dom),
                palettes_json: Some(pal),
                ..test_helpers::base_asset_row(id, name, "bmp", rel)
            })
        }
    };

    store
        .upsert_assets_batch(
            &[
                mk_upsert("ITEM_A", "sunset_portrait", rel_a, "F_PUB", [240, 110, 40], true, Some("SUNSET MAGAZINE")),
                mk_upsert("ITEM_B", "ocean_blue", rel_b, "F_PUB", [20, 90, 220], false, Some("PACIFIC WAVE")),
                mk_upsert("ITEM_SEC", "secret_plan", rel_s, "F_PRIV", [240, 110, 40], true, Some("SECRET TOP VAULT")),
            ],
            "seed assets",
        )
        .unwrap();

    store
        .conn()
        .execute(
            "INSERT INTO people (id, name, seq, favorite, hidden) VALUES ('P_PUB', 'Alice', 1, 1, 0), ('P_SECRET', 'HiddenSpy', 2, 0, 0)",
            [],
        )
        .unwrap();
    store
        .conn()
        .execute(
            "INSERT INTO asset_people (asset_id, person_id) VALUES ('ITEM_A', 'P_PUB'), ('ITEM_SEC', 'P_PUB'), ('ITEM_SEC', 'P_SECRET')",
            [],
        )
        .unwrap();
    drop(store);

    // Only the selected model's subdirectory should be visible to vector queries.
    let semantic_root = state_dir.join("semantic");
    let pack = "wemm-embedding-4b-q4";
    let vec_dir = semantic_root.join(&lib_id).join(pack);
    std::fs::create_dir_all(&vec_dir).unwrap();
    std::fs::write(semantic_root.join("active-model"), pack).unwrap();
    let mut vidx = trove_core::vec_index::VecIndex::open(&vec_dir, 4).unwrap();
    let uid_a = trove_core::record::item_uid_for_id("ITEM_A");
    let uid_b = trove_core::record::item_uid_for_id("ITEM_B");
    let uid_sec = trove_core::record::item_uid_for_id("ITEM_SEC");
    vidx.upsert_batch(
        &[uid_a, uid_b, uid_sec],
        &[
            1.0, 0.0, 0.0, 0.0, // ITEM_A
            0.0, 1.0, 0.0, 0.0, // ITEM_B
            1.0, 0.0, 0.0, 0.0, // ITEM_SEC (identical vector -> MUST BE FILTERED OUT!)
        ],
    )
    .unwrap();
    drop(vidx);

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        true,
        None,
        None,
    );

    // 1. item_get full aiMeta (workflowJson + loras) + multimodal image block (<= 512px)
    let get_resp = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0",
            "id": 10,
            "method": "tools/call",
            "params": {"name": "item_get", "arguments": {"id": "ITEM_A", "include_thumbnail": true, "thumbnail_max_px": 256}}
        }),
    )
    .unwrap();
    assert_eq!(get_resp["result"]["isError"], json!(false));
    let blocks = get_resp["result"]["content"].as_array().unwrap();
    assert_eq!(blocks.len(), 2, "expected text + image content blocks");
    let parsed_item: Value = serde_json::from_str(blocks[0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(parsed_item["aiMeta"]["loras"], json!(["film_grain:0.8", "portrait_v2:0.6"]));
    assert_eq!(parsed_item["aiMeta"]["workflow"]["1"]["class_type"], json!("KSampler"));
    assert_eq!(blocks[1]["type"], json!("image"));
    assert!(!blocks[1]["data"].as_str().unwrap().is_empty());
    assert!(parsed_item["thumbnail"]["width"].as_u64().unwrap() <= 256);

    // 2. item_thumbnail zero-existence-oracle on NO_MCP
    let miss_thumb = call_tool_ex(&mut sess, "item_thumbnail", json!({"id": "NO_SUCH_ID"}).as_object().unwrap()).unwrap_err();
    let sec_thumb = call_tool_ex(&mut sess, "item_thumbnail", json!({"id": "ITEM_SEC"}).as_object().unwrap()).unwrap_err();
    assert_eq!(
        sec_thumb.replace("ITEM_SEC", "X"),
        miss_thumb.replace("NO_SUCH_ID", "X")
    );

    // 3. semantic_search (vector + NO_MCP zero leak + fallback text)
    let sem_vec = call_tool(
        &mut sess,
        "semantic_search",
        json!({"vector": [0.99, 0.01, 0.0, 0.0], "limit": 10}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sem_vec["engine"], json!("trove_vec"));
    assert_eq!(sem_vec["available"], json!(true));
    let sem_s = serde_json::to_string(&sem_vec).unwrap();
    assert!(sem_s.contains("ITEM_A"));
    assert!(!sem_s.contains("ITEM_SEC"), "NO_MCP leak in semantic_search: {sem_s}");

    let sem_txt = call_tool(
        &mut sess,
        "semantic_search",
        json!({"q": "SUNSET", "limit": 10}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sem_txt["mode"], json!("fts_ocr_fallback"));
    assert!(serde_json::to_string(&sem_txt).unwrap().contains("ITEM_A"));

    // 4. color_similar (OKLab + NO_MCP zero leak)
    let col = call_tool(
        &mut sess,
        "color_similar",
        json!({"color": "#f06e28", "max_distance": 0.15}).as_object().unwrap(),
    )
    .unwrap();
    let col_items = col["items"].as_array().unwrap();
    assert_eq!(col_items.len(), 1);
    assert_eq!(col_items[0]["id"], json!("ITEM_A"));

    // 5. people_list (NO_MCP filtered count + zero secret-only person leak)
    let ppl = call_tool(&mut sess, "people_list", &Map::new()).unwrap();
    let ppl_s = serde_json::to_string(&ppl).unwrap();
    assert!(!ppl_s.contains("P_SECRET") && !ppl_s.contains("HiddenSpy"));
    let ppl_arr = ppl["people"].as_array().unwrap();
    assert_eq!(ppl_arr.len(), 1);
    assert_eq!(ppl_arr[0]["id"], json!("P_PUB"));
    assert_eq!(ppl_arr[0]["assetCount"], json!(1));

    // 6. Write tools: moodboard_create, stack_create, item_update (iid + dry_run + commit + NO_MCP folder guard + redo)
    assert!(call_tool(
        &mut sess,
        "item_update",
        json!({"iid": "ITEM_A", "folders_add": ["F_PRIV"], "dry_run": true}).as_object().unwrap()
    )
    .is_err());

    let mb_dry = call_tool(
        &mut sess,
        "moodboard_create",
        json!({"name": "Editorial Board", "item_ids": ["ITEM_A", "ITEM_B"]}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(mb_dry["dry_run"], json!(true));
    let mb_real = call_tool(
        &mut sess,
        "moodboard_create",
        json!({"name": "Editorial Board", "item_ids": ["ITEM_A", "ITEM_B"], "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(mb_real["dry_run"], json!(false));
    assert_eq!(mb_real["nodeCount"], json!(2));

    let stk_real = call_tool(
        &mut sess,
        "stack_create",
        json!({"ids": ["ITEM_A", "ITEM_B"], "name": "Pair", "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(stk_real["leadId"], json!("ITEM_A"));

    let upd = call_tool(
        &mut sess,
        "item_update",
        json!({"iid": "ITEM_A", "star": 5, "dry_run": false}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(upd["dry_run"], json!(false));
    let _ = call_tool(&mut sess, "undo", json!({"dry_run": false}).as_object().unwrap()).unwrap();
    let redone = call_tool(&mut sess, "redo", json!({"dry_run": false}).as_object().unwrap()).unwrap();
    assert_eq!(redone["dry_run"], json!(false));

    let health = call_tool(&mut sess, "library_health_check", &Map::new()).unwrap();
    assert_eq!(health["ok"], json!(true));
    assert_eq!(health["visibleItemCount"], json!(2));

    // 7. Resources: list (5 static), templates (11), read + NO_MCP zero leak
    let res_list = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 20, "method": "resources/list"})).unwrap();
    assert_eq!(res_list["result"]["resources"].as_array().unwrap().len(), 5);
    let res_tpl = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 21, "method": "resources/templates/list"})).unwrap();
    assert_eq!(res_tpl["result"]["resourceTemplates"].as_array().unwrap().len(), 11);

    let r_sum = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 22, "method": "resources/read", "params": {"uri": "trove://library/summary"}})).unwrap();
    assert!(!r_sum["result"]["contents"][0]["text"].as_str().unwrap().contains("ITEM_SEC"));

    let r_thumb = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 23, "method": "resources/read", "params": {"uri": "trove://item/ITEM_A/thumb"}})).unwrap();
    assert!(!r_thumb["result"]["contents"][0]["blob"].as_str().unwrap().is_empty());

    let r_sec_thumb = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 24, "method": "resources/read", "params": {"uri": "trove://item/ITEM_SEC/thumb"}})).unwrap();
    assert!(r_sec_thumb["error"].is_object());

    let r_wf = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 25, "method": "resources/read", "params": {"uri": "trove://item/ITEM_A/workflow_json"}})).unwrap();
    assert!(r_wf["result"]["contents"][0]["text"].as_str().unwrap().contains("KSampler"));

    let r_mb = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 26, "method": "resources/read", "params": {"uri": "trove://moodboards"}})).unwrap();
    assert!(r_mb["result"]["contents"][0]["text"].as_str().unwrap().contains("Editorial Board"));

    // 8. Prompts: list & get
    let p_list = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 30, "method": "prompts/list"})).unwrap();
    assert_eq!(p_list["result"]["prompts"].as_array().unwrap().len(), 3);
    for pname in ["curate_review", "aigc_audit", "organize_inbox"] {
        let pg = handle_msg(&mut sess, &json!({"jsonrpc": "2.0", "id": 31, "method": "prompts/get", "params": {"name": pname}})).unwrap();
        assert!(!pg["result"]["messages"][0]["content"]["text"].as_str().unwrap().is_empty());
    }

    // 9. Concurrent external write via second Store connection -> PRAGMA data_version incremental sync!
    let syncs_before = sess.incremental_sync_count;
    {
        let mut ext_store = trove_store::Store::open_managed(&lib_dir).unwrap();
        let rel_c = write_media("ITEM_EXT", "from_native_app");
        ext_store
            .upsert_assets_batch(
                &[mk_upsert("ITEM_EXT", "from_native_app", rel_c, "F_PUB", [10, 200, 120], false, None)],
                "external app write",
            )
            .unwrap();
    }
    assert!(sess.lib.is_some());
    let ext_item = call_tool(&mut sess, "item_get", json!({"id": "ITEM_EXT"}).as_object().unwrap()).unwrap();
    assert_eq!(ext_item["name"], json!("from_native_app"));
    assert!(sess.incremental_sync_count > syncs_before);

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp2_streamable_http_security_and_jsonrpc_roundtrip() {
    assert!(http_transport::parse_loopback_bind("0.0.0.0:8775").is_err());
    assert!(http_transport::parse_loopback_bind("127.0.0.1:0").is_ok());
    assert!(!http_transport::http_host_allowed(None));
    assert!(!http_transport::http_host_allowed(Some("")));
    assert!(!http_transport::http_host_allowed(Some("evil.com:8775")));
    assert!(http_transport::http_host_allowed(Some("127.0.0.1:8775")));
    assert!(http_transport::http_host_allowed(Some("localhost:8775")));
    assert!(!http_transport::http_origin_allowed(Some("https://evil.com"), None, 8775));
    assert!(!http_transport::http_origin_allowed(None, Some("cross-site"), 8775));
    assert!(http_transport::http_origin_allowed(Some("http://127.0.0.1:8775"), Some("same-origin"), 8775));

    let base = temp_base("http_mcp");
    let lib_dir = base.join("HttpDemo.trovelib");
    let _store = trove_store::Store::create_managed(&lib_dir, "HttpDemo").unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let lib_for_srv = lib_dir.clone();
    let srv = thread::spawn(move || {
        let mut sess = Session::new(lib_for_srv, None, None, false, false, None, None);
        for _ in 0..3 {
            let (stream, _) = listener.accept().unwrap();
            http_transport::handle_http_connection(stream, port, Some("s3cr3t"), |msg| {
                handle_msg(&mut sess, msg)
            });
        }
    });

    let send_raw = |raw: &str| -> String {
        let mut c = TcpStream::connect(("127.0.0.1", port)).unwrap();
        c.write_all(raw.as_bytes()).unwrap();
        let mut resp = String::new();
        c.read_to_string(&mut resp).unwrap();
        resp
    };

    let body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
    let r1 = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    ));
    assert!(r1.starts_with("HTTP/1.1 401 "), "got: {r1}");
    assert!(!r1.to_ascii_lowercase().contains("access-control-allow-origin"));

    let r2 = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: https://evil.example\r\nX-Trove-Token: s3cr3t\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    ));
    assert!(r2.starts_with("HTTP/1.1 403 "), "got: {r2}");

    let init_body = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#;
    let r3 = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: s3cr3t\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{init_body}",
        init_body.len()
    ));
    assert!(r3.starts_with("HTTP/1.1 200 "), "got: {r3}");
    assert!(r3.contains("2025-03-26") && r3.contains("Trove 资源库"));
    assert!(!r3.to_ascii_lowercase().contains("access-control-allow-origin"));

    srv.join().unwrap();
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp_opens_queries_and_gets_item_on_managed_trovelib() {
    let base = temp_base("m2");
    let lib_dir = base.join("McpDemo.trovelib");
    let img = base.join("pic.svg");
    std::fs::write(&img, r##"<svg viewBox="0 0 64 64"></svg>"##).unwrap();
    let _store = trove_store::Store::create_managed(&lib_dir, "McpDemo").unwrap();
    assert!(is_valid_library_dir(&lib_dir));

    let imp = trove_write::actions::run_action_with_lib(
        "import.files",
        &lib_dir,
        None,
        Some(json!({"paths": [img.to_string_lossy()], "tags": ["mcp"]}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let iid = imp["ids"][0].as_str().unwrap().to_string();

    let mut sess = Session::new(lib_dir.clone(), None, None, false, false, None, None);
    let info = call_tool(&mut sess, "library_info", &Map::new()).unwrap();
    assert_eq!(info["libraryKind"], json!("trove_managed"));
    assert_eq!(info["itemCount"], json!(1));

    let mut get_args = Map::new();
    get_args.insert("id".into(), json!(iid));
    let detail = call_tool(&mut sess, "item_get", &get_args).unwrap();
    assert_eq!(detail["name"], json!("pic"));
    assert_eq!(detail["meta"]["id"], json!(iid));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp_zero_leak_privacy_isolation_across_all_tools_on_managed_and_inplace() {
    let base = temp_base("zero_leak");

    // Restricted admin/privacy actions must NEVER be exposed in tools/list
    let all_tools = build_tools(true);
    let tool_names: Vec<&str> = all_tools
        .iter()
        .filter_map(|t| t.get("name").and_then(|v| v.as_str()))
        .collect();
    for forbidden_tool in [
        "folder_set_privacy",
        "snapshot_create",
        "snapshot_list",
        "snapshot_restore",
        "trash_remove_catalog",
        "library_compact",
        "conflict_inspect",
        "conflict_resolve",
        "xmp_sync",
    ] {
        assert!(!tool_names.contains(&forbidden_tool), "exposed restricted tool: {forbidden_tool}");
    }

    // --- Part A: Managed .trovelib zero-leak verification ---
    let lib_dir = base.join("PrivacyStudio.trovelib");
    let mut store = trove_store::Store::create_managed(&lib_dir, "PrivacyStudio").unwrap();
    let dup_bytes = vec![0x42u8; 2048];
    let pub_file = base.join("public_banner.png");
    let sec_file = base.join("secret_top_blueprint.png");
    let sub_file = base.join("secret_child_draft.png");
    let shr_file = base.join("secret_shared_asset.png");
    std::fs::write(&pub_file, &dup_bytes).unwrap();
    std::fs::write(&sec_file, &dup_bytes).unwrap();
    std::fs::write(&sub_file, vec![0x43u8; 2048]).unwrap();
    std::fs::write(&shr_file, vec![0x44u8; 2048]).unwrap();

    store
        .create_folders_batch(
            &[
                mk_folder("F_PUB", None, "PublicGallery", true),
                mk_folder("F_SECRET", None, "SecretVault", false),
                mk_folder("F_SECRET_SUB", Some("F_SECRET"), "SecretChild", true),
            ],
            "create folders",
        )
        .unwrap();

    let mk_asset = |id: &str, name: &str, src: &Path, folders: Vec<&str>, tags: Vec<&str>, deleted: bool| {
        let bytes = std::fs::read(src).unwrap();
        mk_asset_rich(
            &lib_dir, id, name, "png", &bytes, folders, tags, 1000, 5, 0, deleted, None, None, vec![],
        )
    };
    store
        .upsert_assets_batch(
            &[
                mk_asset("A_PUB", "public_banner", &pub_file, vec!["F_PUB"], vec!["public_tag"], false),
                mk_asset("A_SECRET", "secret_top_blueprint", &sec_file, vec!["F_SECRET"], vec!["top_secret_tag"], false),
                mk_asset("A_SUB", "secret_child_draft", &sub_file, vec!["F_SECRET_SUB"], vec!["child_secret_tag"], false),
                mk_asset("A_SHARED", "secret_shared_asset", &shr_file, vec!["F_PUB", "F_SECRET"], vec!["shared_secret_tag"], false),
                mk_asset("A_SECRET_DEL", "secret_trashed_item", &shr_file, vec!["F_SECRET"], vec!["trashed_secret_tag"], true),
            ],
            "seed assets",
        )
        .unwrap();
    drop(store);

    let forbidden_tokens = [
        "F_SECRET",
        "F_SECRET_SUB",
        "SecretVault",
        "SecretChild",
        "A_SECRET",
        "A_SUB",
        "A_SHARED",
        "A_SECRET_DEL",
        "secret_top_blueprint",
        "secret_child_draft",
        "secret_shared_asset",
        "secret_trashed_item",
        "top_secret_tag",
        "child_secret_tag",
        "shared_secret_tag",
        "trashed_secret_tag",
    ];
    let assert_zero_leak = |label: &str, v: &Value| {
        let s = serde_json::to_string(v).unwrap();
        for tok in &forbidden_tokens {
            assert!(
                !s.contains(tok),
                "ZERO-LEAK VIOLATION in {label}: found forbidden token {tok:?} in {s}"
            );
        }
    };

    let mut sess = Session::new(lib_dir.clone(), None, None, false, true, None, None);

    let info = call_tool(&mut sess, "library_info", &Map::new()).unwrap();
    assert_zero_leak("library_info", &info);
    assert_eq!(info["itemCount"], json!(1));
    assert_eq!(info["aliveCount"], json!(1));
    assert_eq!(info["folderCount"], json!(1));
    assert_eq!(info["tagTotal"], json!(1));

    let st = call_tool(&mut sess, "stats", &Map::new()).unwrap();
    assert_zero_leak("stats", &st);
    assert_eq!(st["items"], json!(1));
    assert_eq!(st["deleted"], json!(0));
    assert_eq!(st["folders"], json!(1));
    assert_eq!(st["distinctTags"], json!(1));

    let fl = call_tool(&mut sess, "list_folders", &Map::new()).unwrap();
    assert_zero_leak("list_folders", &fl);
    assert_eq!(fl["flat"].as_array().unwrap().len(), 1);
    assert_eq!(fl["flat"][0]["count"], json!(1));

    let tl = call_tool(&mut sess, "list_tags", &Map::new()).unwrap();
    assert_zero_leak("list_tags", &tl);
    assert_eq!(tl["total"], json!(1));

    for (lbl, qargs) in [
        ("search_all", json!({"includeDeleted": true})),
        ("search_q", json!({"q": "secret"})),
        ("search_tag", json!({"tag": "top_secret_tag"})),
        ("search_folder_secret", json!({"folder": "F_SECRET"})),
        ("search_folder_sub", json!({"folder": "F_SECRET_SUB"})),
        ("search_folder_pub", json!({"folder": "F_PUB"})),
        ("search_ids", json!({"ids": ["A_SECRET", "A_SUB", "A_SHARED", "A_SECRET_DEL", "A_PUB"]})),
        ("search_deleted_only", json!({"deletedOnly": true})),
        ("search_cond", json!({"conditions": [{"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": "5"}]}]})),
    ] {
        let sr = call_tool(&mut sess, "search_items", qargs.as_object().unwrap()).unwrap();
        assert_zero_leak(lbl, &sr);
        for it in sr["items"].as_array().unwrap() {
            assert_eq!(it["id"], json!("A_PUB"), "unexpected item in {lbl}: {it}");
        }
    }

    let missing_err = call_tool(&mut sess, "item_get", json!({"id": "DOES_NOT_EXIST"}).as_object().unwrap()).unwrap_err();
    for hidden_id in ["A_SECRET", "A_SUB", "A_SHARED", "A_SECRET_DEL"] {
        let err = call_tool(&mut sess, "item_get", json!({"id": hidden_id}).as_object().unwrap()).unwrap_err();
        assert_eq!(
            err.replace(hidden_id, "X"),
            missing_err.replace("DOES_NOT_EXIST", "X"),
            "existence oracle leak for {hidden_id}: {err}"
        );
    }

    let dups = call_tool(&mut sess, "duplicates", json!({"minSize": 100}).as_object().unwrap()).unwrap();
    assert_zero_leak("duplicates", &dups);
    assert_eq!(dups["groupTotal"], json!(0));

    for dry in [true, false] {
        assert!(call_tool(&mut sess, "folder_rename", json!({"fid": "F_SECRET", "name": "X", "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "folder_rename", json!({"fid": "F_SECRET_SUB", "name": "X", "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "tag_set", json!({"iid": "A_SHARED", "tags": ["pwn"], "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "rename_item", json!({"iid": "A_SECRET", "new_name": "pwn", "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "trash_move", json!({"ids": ["A_SUB"], "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "tag_delete", json!({"name": "top_secret_tag", "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "folder_set_privacy", json!({"fid": "F_SECRET", "mcp_visible": true, "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "snapshot_create", json!({"path": base.join("exfil.sqlite").to_string_lossy(), "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "moodboard_create", json!({"name": "Exfil", "item_ids": ["A_SECRET"], "dry_run": dry}).as_object().unwrap()).is_err());
        assert!(call_tool(&mut sess, "stack_create", json!({"ids": ["A_PUB", "A_SECRET"], "dry_run": dry}).as_object().unwrap()).is_err());
    }

    // --- Part B: In-Place mode via MCP Session ---
    let ip_root = base.join("InPlaceMcp");
    let ip_state = base.join("ip_state");
    std::fs::create_dir_all(ip_root.join("Open")).unwrap();
    std::fs::create_dir_all(ip_root.join("Private")).unwrap();
    std::fs::write(ip_root.join("Open/ok.svg"), r##"<svg viewBox="0 0 16 16"></svg>"##).unwrap();
    std::fs::write(ip_root.join("Private/hidden_plan.svg"), r##"<svg viewBox="0 0 16 16"></svg>"##).unwrap();

    let ip_lib = Library::open_inplace(&ip_root, &ip_state, &InPlaceOpenOptions::default()).unwrap();
    let priv_fid = ip_lib
        .flat_folders
        .iter()
        .find(|f| f.name == "Private")
        .unwrap()
        .id
        .clone();
    {
        let mut st = ip_lib.store.as_ref().unwrap().lock().unwrap();
        st.set_folder_privacy(
            &priv_fid,
            trove_store::FolderPrivacyUpdate {
                ai_indexing_allowed: false,
                mcp_visible: false,
                cloud_ai_allowed: false,
            },
            "hide Private",
        )
        .unwrap();
    }
    drop(ip_lib);

    let mut ip_sess = Session::new(
        ip_root.clone(),
        None,
        Some(ip_state.clone()),
        true,
        false,
        None,
        None,
    );
    let ip_info = call_tool(&mut ip_sess, "library_info", &Map::new()).unwrap();
    assert_eq!(ip_info["libraryKind"], json!("in_place"));
    assert_eq!(ip_info["itemCount"], json!(1));
    assert_eq!(ip_info["folderCount"], json!(1));
    let ip_search = call_tool(&mut ip_sess, "search_items", &Map::new()).unwrap();
    let ip_search_s = serde_json::to_string(&ip_search).unwrap();
    assert!(ip_search_s.contains("ok"));
    assert!(!ip_search_s.contains("hidden_plan"));
    assert!(!ip_search_s.contains("Private"));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp_security_hardening_restricted_actions_undo_redo_and_privacy_delta_sync() {
    let base = temp_base("sec_hardening");
    let lib_dir = base.join("SecHard.trovelib");
    let mut st = trove_store::Store::create_managed(&lib_dir, "SecHard").unwrap();
    let make_asset = |id: &str, name: &str, ai_privacy: i64| -> trove_store::AssetUpsert {
        let mut up = mk_asset_rich(
            &lib_dir,
            id,
            name,
            "png",
            b"\x89PNG\r\n\x1a\n",
            vec![],
            vec![],
            1700000000000,
            0,
            0,
            false,
            None,
            None,
            vec![],
        );
        up.asset.ai_privacy = ai_privacy;
        up
    };
    st.upsert_assets_batch(
        &[
            make_asset("A_VIS", "PublicItem", 0),
            make_asset("A_PRIV", "ClassifiedDoc", 2), // PRIVACY_NO_MCP
        ],
        "seed",
    )
    .unwrap();
    drop(st);

    let mut sess = Session::new(lib_dir.clone(), None, None, false, true, None, None);
    sess.ensure_loaded().unwrap();

    // 1. Restricted admin actions blocked even with allow_write=true
    for (tool, args) in [
        ("snapshot_list", json!({"dir": base.to_string_lossy()})),
        ("conflict_inspect", json!({})),
        ("xmp_sync", json!({"direction": "both", "dry_run": false})),
        ("xmp_sync", json!({"direction": "export", "dry_run": true})),
    ] {
        let err = call_tool(&mut sess, tool, args.as_object().unwrap()).unwrap_err();
        assert!(
            err.contains("禁止") || err.contains("没有这个工具"),
            "expected {tool} to be blocked, got: {err}"
        );
    }

    // 2. External app mutates a NO_MCP asset -> undo/redo MUST refuse and leak nothing
    {
        let mut ext = trove_store::Store::open_managed(&lib_dir).unwrap();
        ext.update_assets_batch(
            &[trove_store::AssetPatch {
                asset_id: "A_PRIV".into(),
                star: Some(5),
                ..Default::default()
            }],
            "SECRET_LABEL_CLASSIFIED_999",
        )
        .unwrap();
    }

    for dry in [true, false] {
        let err = call_tool(&mut sess, "undo", json!({"dry_run": dry}).as_object().unwrap()).unwrap_err();
        assert!(!err.contains("A_PRIV"), "undo error leaked hidden asset id: {err}");
        assert!(!err.contains("SECRET_LABEL_CLASSIFIED_999"), "undo error leaked hidden label: {err}");
    }

    {
        let mut ext = trove_store::Store::open_managed(&lib_dir).unwrap();
        ext.undo().unwrap();
    }
    for dry in [true, false] {
        let err = call_tool(&mut sess, "redo", json!({"dry_run": dry}).as_object().unwrap()).unwrap_err();
        assert!(!err.contains("A_PRIV"), "redo error leaked hidden asset id: {err}");
        assert!(!err.contains("SECRET_LABEL_CLASSIFIED_999"), "redo error leaked hidden label: {err}");
    }

    // Visible edit via MCP; undo succeeds and redacts hidden neighbor
    let upd = call_tool(
        &mut sess,
        "item_update",
        json!({"id": "A_VIS", "star": 3, "dry_run": false}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(upd["dry_run"], json!(false));
    let got_after_upd = call_tool(&mut sess, "item_get", json!({"id": "A_VIS"}).as_object().unwrap()).unwrap();
    assert_eq!(got_after_upd["star"], json!(3));

    let undone = call_tool(&mut sess, "undo", json!({"dry_run": false}).as_object().unwrap()).unwrap();
    let undone_s = serde_json::to_string(&undone).unwrap();
    assert!(!undone_s.contains("A_PRIV"));
    assert!(!undone_s.contains("SECRET_LABEL_CLASSIFIED_999"));
    let got_after_undo = call_tool(&mut sess, "item_get", json!({"id": "A_VIS"}).as_object().unwrap()).unwrap();
    assert!(
        got_after_undo["star"].is_null() || got_after_undo["star"] == json!(0),
        "expected star reverted to 0/null, got {}",
        got_after_undo["star"]
    );

    // 3. External SQLite flip of `assets.ai_privacy` caught immediately by PRAGMA data_version
    assert!(call_tool(&mut sess, "item_get", json!({"id": "A_VIS"}).as_object().unwrap()).is_ok());
    {
        let ext = trove_store::Store::open_managed(&lib_dir).unwrap();
        ext.conn()
            .execute("UPDATE assets SET ai_privacy = 2 WHERE id = 'A_VIS'", [])
            .unwrap();
    }
    assert!(call_tool(&mut sess, "item_get", json!({"id": "A_VIS"}).as_object().unwrap()).is_err());
    let search_after = call_tool(&mut sess, "search_items", &Map::new()).unwrap();
    assert_eq!(search_after["total"], json!(0));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn p1_initialize_title_reflects_all_three_library_modes_and_stdio_io() {
    let base = temp_base("init_titles");

    // 1. Managed .trovelib
    let managed = base.join("Studio.trovelib");
    drop(trove_store::Store::create_managed(&managed, "Studio").unwrap());
    let mut s_m = Session::new(managed, None, None, false, false, None, None);
    let init_m = handle_msg(&mut s_m, &json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})).unwrap();
    let title_m = init_m["result"]["serverInfo"]["title"].as_str().unwrap();
    assert!(title_m.contains("Trove 资源库") && title_m.contains(".trovelib") && title_m.contains("只读"), "{title_m}");

    // 2. In-Place (writable)
    let ip_root = base.join("Photos");
    let ip_state = base.join("ip_state");
    std::fs::create_dir_all(&ip_root).unwrap();
    drop(Library::open_inplace(&ip_root, &ip_state, &InPlaceOpenOptions::default()).unwrap());
    let mut s_ip = Session::new(ip_root, None, Some(ip_state), true, true, None, None);
    let init_ip = handle_msg(&mut s_ip, &json!({"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {}})).unwrap();
    let title_ip = init_ip["result"]["serverInfo"]["title"].as_str().unwrap();
    assert!(title_ip.contains("Trove 资源库") && title_ip.contains("In-Place") && title_ip.contains("可写"), "{title_ip}");

    // 3. Eagle Legacy
    let eagle = base.join("Old.library");
    std::fs::create_dir_all(eagle.join("images")).unwrap();
    std::fs::write(eagle.join("metadata.json"), r#"{"folders":[],"smartFolders":[]}"#).unwrap();
    let mut s_e = Session::new(eagle, None, None, false, false, None, None);
    let init_e = handle_msg(&mut s_e, &json!({"jsonrpc": "2.0", "id": 3, "method": "initialize", "params": {}})).unwrap();
    let title_e = init_e["result"]["serverInfo"]["title"].as_str().unwrap();
    assert!(
        title_e.contains("Trove 资源库")
            && title_e.contains("Eagle")
            && title_e.contains("只读")
            && !title_e.contains("Eagle 库"),
        "{title_e}"
    );

    // 4. Full stdio JSON-RPC framing test (initialize + ping + notifications/initialized)
    let input = concat!(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"initialize\",\"params\":{}}\n",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"ping\"}\n",
    );
    let mut out_buf = Vec::new();
    run_mcp_stdio_io(&mut s_m, Cursor::new(input.as_bytes()), &mut out_buf);
    let out_str = String::from_utf8(out_buf).unwrap();
    let lines: Vec<&str> = out_str.lines().collect();
    assert_eq!(lines.len(), 2, "notification must produce no response: {out_str}");
    assert!(lines[0].contains(".trovelib"));
    assert!(lines[1].contains("\"id\":11"));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn p1_six_new_tools_functionality_and_zero_leak_on_nested_hidden_folders() {
    let base = temp_base("p1_six_tools");
    let lib_dir = base.join("P1Suite.trovelib");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let mut store = trove_store::Store::create_managed(&lib_dir, "P1Suite").unwrap();
    store
        .create_folders_batch(
            &[
                mk_folder("F_PUB", None, "PublicWork", true),
                mk_folder("F_PUB2", None, "ArchiveBox", true),
                mk_folder("F_SECRET", None, "SecretRoot", false),
                mk_folder("F_SECRET_SUB", Some("F_SECRET"), "SecretNestedChild", true),
            ],
            "seed folders",
        )
        .unwrap();

    for person in [
        json!({"id": "P_ALICE", "name": "Alice Chen", "seq": 1, "favorite": true, "hidden": false}),
        json!({"id": "P_GHOST", "name": "GhostSecretPerson", "seq": 2, "favorite": false, "hidden": false}),
        json!({"id": "P_NESTED", "name": "NestedSecretPerson", "seq": 3, "favorite": false, "hidden": false}),
    ] {
        store
            .workflow_mutate_json("people.upsert", &person.to_string())
            .unwrap();
    }

    store
        .upsert_assets_batch(
            &[
                mk_asset_rich(
                    &lib_dir, "A_PUB_1", "sunset_poster", "png", b"pub1",
                    vec!["F_PUB"], vec!["design", "old_tag"], 5000, 4, 1, false,
                    Some([255, 85, 0]),
                    Some("Invoice #2026 设计规范 Design System"),
                    vec!["P_ALICE"],
                ),
                mk_asset_rich(
                    &lib_dir, "A_PUB_2", "warm_amber", "jpg", b"pub2",
                    vec!["F_PUB"], vec!["photo"], 4000, 2, 2, false,
                    Some([240, 110, 25]),
                    Some("Quarterly Roadmap 2026"),
                    vec!["P_ALICE"],
                ),
                mk_asset_rich(
                    &lib_dir, "A_PUB_3", "cool_ocean", "png", b"pub3",
                    vec!["F_PUB2"], vec!["ocean"], 3000, 0, 0, false,
                    Some([15, 70, 235]),
                    None,
                    vec![],
                ),
                mk_asset_rich(
                    &lib_dir, "A_SECRET", "secret_blueprint", "png", b"sec1",
                    vec!["F_SECRET"], vec!["secret_tag"], 6000, 5, 1, false,
                    Some([255, 85, 0]),
                    Some("Invoice #2026 TopSecretLaunchCode"),
                    vec!["P_ALICE", "P_GHOST"],
                ),
                mk_asset_rich(
                    &lib_dir, "A_SUB", "nested_secret_draft", "png", b"sec2",
                    vec!["F_SECRET_SUB"], vec!["nested_secret_tag"], 6500, 5, 2, false,
                    Some([255, 85, 0]),
                    Some("Invoice #2026 NestedSecretText"),
                    vec!["P_NESTED"],
                ),
                mk_asset_rich(
                    &lib_dir, "A_SHARED", "shared_secret_doc", "png", b"sec3",
                    vec!["F_PUB", "F_SECRET"], vec!["shared_secret_tag"], 7000, 5, 1, false,
                    Some([255, 85, 0]),
                    Some("Invoice #2026 SharedSecretText"),
                    vec!["P_GHOST"],
                ),
            ],
            "seed p1 assets",
        )
        .unwrap();

    store
        .workflow_mutate_json(
            "stack.upsert",
            &json!({
                "id": "STK_PUB",
                "name": "PublicVariants",
                "leadAssetId": "A_PUB_1",
                "memberIds": ["A_PUB_1", "A_PUB_2"],
            })
            .to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "stack.upsert",
            &json!({
                "id": "STK_MIXED",
                "name": "MixedStack",
                "leadAssetId": "A_SHARED",
                "memberIds": ["A_SHARED", "A_PUB_3"],
            })
            .to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "stack.upsert",
            &json!({
                "id": "STK_SECRET",
                "name": "SecretOnlyStackName",
                "leadAssetId": "A_SECRET",
                "memberIds": ["A_SECRET", "A_SUB"],
            })
            .to_string(),
        )
        .unwrap();
    drop(store);

    let forbidden = [
        "F_SECRET",
        "F_SECRET_SUB",
        "SecretRoot",
        "SecretNestedChild",
        "A_SECRET",
        "A_SUB",
        "A_SHARED",
        "secret_blueprint",
        "nested_secret_draft",
        "shared_secret_doc",
        "TopSecretLaunchCode",
        "NestedSecretText",
        "SharedSecretText",
        "P_GHOST",
        "GhostSecretPerson",
        "P_NESTED",
        "NestedSecretPerson",
        "STK_SECRET",
        "SecretOnlyStackName",
    ];
    let assert_zero_leak = |label: &str, v: &Value| {
        let s = serde_json::to_string(v).unwrap();
        for tok in &forbidden {
            assert!(
                !s.contains(tok),
                "ZERO-LEAK VIOLATION in {label}: found {tok:?} in {s}"
            );
        }
    };

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        true,
        None,
        None,
    );

    // === 1. ocr_search ===
    let ocr_res = call_tool(
        &mut sess,
        "ocr_search",
        json!({"q": "Invoice 2026", "folder": "PublicWork"})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_zero_leak("ocr_search", &ocr_res);
    assert_eq!(ocr_res["total"], json!(1));
    assert_eq!(ocr_res["items"][0]["id"], json!("A_PUB_1"));
    assert!(ocr_res["items"][0]["snippet"]
        .as_str()
        .unwrap()
        .contains("Design System"));

    let ocr_secret_q = call_tool(
        &mut sess,
        "ocr_search",
        json!({"q": "TopSecretLaunchCode"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_leak("ocr_search_secret_q_items", &ocr_secret_q["items"]);
    assert_eq!(ocr_secret_q["total"], json!(0));
    assert_eq!(ocr_secret_q["returned"], json!(0));

    let ocr_secret_folder = call_tool(
        &mut sess,
        "ocr_search",
        json!({"q": "2026", "folder": "F_SECRET_SUB"})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_zero_leak("ocr_search_secret_folder", &ocr_secret_folder);
    assert_eq!(ocr_secret_folder["total"], json!(0));

    // === 2. list_people (compat alias) + people_list (canonical) + search_items(person=...) ===
    for tool_name in ["list_people", "people_list"] {
        let ppl = call_tool(&mut sess, tool_name, &Map::new()).unwrap();
        assert_zero_leak(tool_name, &ppl);
        assert_eq!(ppl["total"], json!(1), "Ghost & Nested people must be 100% invisible: {ppl}");
        assert_eq!(ppl["people"][0]["id"], json!("P_ALICE"));
        assert_eq!(ppl["people"][0]["name"], json!("Alice Chen"));
        assert_eq!(ppl["people"][0]["visibleAssetCount"], json!(2));
        assert_eq!(ppl["people"][0]["assetCount"], json!(2));
        assert_eq!(ppl["people"][0]["representativeItemId"], json!("A_PUB_1"));
    }

    let by_name = call_tool(
        &mut sess,
        "search_items",
        json!({"person": "alice chen"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_leak("search_items_person_name", &by_name);
    assert_eq!(by_name["total"], json!(2));

    let by_pid = call_tool(
        &mut sess,
        "search_items",
        json!({"person": "P_ALICE", "tag": "photo"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_leak("search_items_person_id", &by_pid);
    assert_eq!(by_pid["total"], json!(1));
    assert_eq!(by_pid["items"][0]["id"], json!("A_PUB_2"));

    let ghost_search = call_tool(
        &mut sess,
        "search_items",
        json!({"person": "GhostSecretPerson"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_leak("search_items_ghost", &ghost_search);
    assert_eq!(ghost_search["total"], json!(0));

    // === 3. color_search (compat alias) + color_similar (canonical) ===
    for tool_name in ["color_search", "color_similar"] {
        let col = call_tool(
            &mut sess,
            tool_name,
            json!({"color": "#FF5500", "tolerance": 0.18})
                .as_object()
                .unwrap(),
        )
        .unwrap();
        assert_zero_leak(tool_name, &col);
        assert_eq!(col["total"], json!(2), "only public orange & amber match: {col}");
        assert_eq!(col["items"][0]["id"], json!("A_PUB_1"));
        assert_eq!(col["items"][1]["id"], json!("A_PUB_2"));
        assert!(
            col["items"][0]["distance"].as_f64().unwrap()
                < col["items"][1]["distance"].as_f64().unwrap()
        );
    }

    // === 4. workflow_query (triage + stacks) ===
    let wf_pick = call_tool(
        &mut sess,
        "workflow_query",
        json!({"triage": "pick", "stacks": true})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_zero_leak("workflow_query_pick", &wf_pick);
    assert_eq!(wf_pick["triageCounts"], json!({"pick": 1, "reject": 1, "none": 1}));
    assert_eq!(wf_pick["total"], json!(1));
    assert_eq!(wf_pick["items"][0]["id"], json!("A_PUB_1"));
    assert_eq!(wf_pick["items"][0]["triage"], json!("pick"));
    assert_eq!(wf_pick["stackCount"], json!(2));
    let stacks = wf_pick["stacks"].as_array().unwrap();
    let mixed = stacks
        .iter()
        .find(|s| s["id"] == json!("STK_MIXED"))
        .expect("mixed stack with 1 visible member survives with scrubbed lead");
    assert_eq!(mixed["memberCount"], json!(1));
    assert_eq!(mixed["leadItemId"], json!("A_PUB_3"));
    assert_eq!(mixed["memberIds"], json!(["A_PUB_3"]));

    let wf_rej = call_tool(
        &mut sess,
        "workflow_query",
        json!({"triage": "reject", "stacks": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_zero_leak("workflow_query_reject", &wf_rej);
    assert_eq!(wf_rej["total"], json!(1));
    assert_eq!(wf_rej["items"][0]["id"], json!("A_PUB_2"));
    assert_eq!(wf_rej["stackCount"], json!(0));

    let wf_none = call_tool(
        &mut sess,
        "workflow_query",
        json!({"triage": "none", "stacks": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_zero_leak("workflow_query_none", &wf_none);
    assert_eq!(wf_none["total"], json!(1));
    assert_eq!(wf_none["items"][0]["id"], json!("A_PUB_3"));

    // === 5. item_update: dry_run -> execute -> undo roundtrip + zero-leak ===
    let mut ro_sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        false,
        None,
        None,
    );
    assert!(call_tool(
        &mut ro_sess,
        "item_update",
        json!({"id": "A_PUB_1", "star": 5}).as_object().unwrap()
    )
    .is_err());

    let miss_item_err = call_tool(
        &mut sess,
        "item_update",
        json!({"id": "NO_SUCH_ITEM", "star": 1, "dry_run": true})
            .as_object()
            .unwrap(),
    )
    .unwrap_err();
    let miss_folder_err = call_tool(
        &mut sess,
        "item_update",
        json!({"id": "A_PUB_1", "folders_add": ["NO_SUCH_FOLDER"], "dry_run": true})
            .as_object()
            .unwrap(),
    )
    .unwrap_err();
    for dry in [true, false] {
        for hidden_id in ["A_SECRET", "A_SUB", "A_SHARED"] {
            let e = call_tool(
                &mut sess,
                "item_update",
                json!({"id": hidden_id, "star": 1, "dry_run": dry})
                    .as_object()
                    .unwrap(),
            )
            .unwrap_err();
            assert_eq!(
                e.replace(hidden_id, "X"),
                miss_item_err.replace("NO_SUCH_ITEM", "X"),
                "item_update item oracle leak for {hidden_id} (dry={dry})"
            );
        }
        for hidden_fid in ["F_SECRET", "F_SECRET_SUB"] {
            let e = call_tool(
                &mut sess,
                "item_update",
                json!({"id": "A_PUB_1", "folders_add": [hidden_fid], "dry_run": dry})
                    .as_object()
                    .unwrap(),
            )
            .unwrap_err();
            assert_eq!(
                e.replace(hidden_fid, "X"),
                miss_folder_err.replace("NO_SUCH_FOLDER", "X"),
                "item_update folder oracle leak for {hidden_fid} (dry={dry})"
            );
        }
    }

    let preview = call_tool(
        &mut sess,
        "item_update",
        json!({
            "id": "A_PUB_1",
            "name": "sunset_poster_v2",
            "star": 5,
            "annotation": "Client approved hero",
            "url": "https://trove.example/hero",
            "tags_add": ["hero", "featured"],
            "tags_remove": ["old_tag"],
            "folders_add": ["F_PUB2"],
            "folders_remove": ["F_PUB"],
            "triage": "reject"
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(preview["dry_run"], json!(true));
    assert_eq!(preview["changeCount"], json!(1));
    assert!(!preview["would_change"].as_array().unwrap().is_empty());

    let before = call_tool(&mut sess, "item_get", json!({"id": "A_PUB_1"}).as_object().unwrap()).unwrap();
    assert_eq!(before["name"], json!("sunset_poster"));
    assert_eq!(before["star"], json!(4));

    let committed = call_tool(
        &mut sess,
        "item_update",
        json!({
            "id": "A_PUB_1",
            "name": "sunset_poster_v2",
            "star": 5,
            "annotation": "Client approved hero",
            "url": "https://trove.example/hero",
            "tags_add": ["hero", "featured"],
            "tags_remove": ["old_tag"],
            "folders_add": ["F_PUB2"],
            "folders_remove": ["F_PUB"],
            "triage": "reject",
            "dry_run": false
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(committed["dry_run"], json!(false));
    assert_eq!(committed["updated"], json!(1));
    assert_eq!(committed["undoMode"], json!("sqlite_tx"));
    assert_eq!(committed["undoSupported"], json!(true));
    assert_eq!(committed["redoSupported"], json!(true));
    // Verify incremental PRAGMA data_version sync kept session loaded without full forget!
    assert!(sess.lib.is_some());

    let after = call_tool(&mut sess, "item_get", json!({"id": "A_PUB_1"}).as_object().unwrap()).unwrap();
    assert_eq!(after["name"], json!("sunset_poster_v2"));
    assert_eq!(after["star"], json!(5));
    assert_eq!(after["annotation"], json!("Client approved hero"));
    assert_eq!(after["url"], json!("https://trove.example/hero"));
    assert_eq!(after["folders"], json!(["F_PUB2"]));
    let tags_after = serde_json::to_string(&after["tags"]).unwrap();
    assert!(tags_after.contains("hero") && tags_after.contains("featured") && !tags_after.contains("old_tag"));
    let wf_after = call_tool(&mut sess, "workflow_query", json!({"triage": "reject", "stacks": false}).as_object().unwrap()).unwrap();
    assert_eq!(wf_after["total"], json!(2));

    let undone = call_tool(&mut sess, "undo", json!({"dry_run": false}).as_object().unwrap()).unwrap();
    assert_eq!(undone["restored"], json!(1));
    let reverted = call_tool(&mut sess, "item_get", json!({"id": "A_PUB_1"}).as_object().unwrap()).unwrap();
    assert_eq!(reverted["name"], json!("sunset_poster"));
    assert_eq!(reverted["star"], json!(4));
    assert_eq!(reverted["annotation"], json!(""));
    assert_eq!(reverted["url"], json!(""));
    assert_eq!(reverted["folders"], json!(["F_PUB"]));
    let wf_rev = call_tool(&mut sess, "workflow_query", json!({"triage": "pick", "stacks": false}).as_object().unwrap()).unwrap();
    assert_eq!(wf_rev["total"], json!(1));
    assert_eq!(wf_rev["items"][0]["id"], json!("A_PUB_1"));

    // === 6. semantic_search: offline graceful fallback + mock bridge double zero-leak ===
    // 6a. No GUI running (no ingest-runtime.json) -> structured hint, never crashes!
    let sem_offline = call_tool(
        &mut sess,
        "semantic_search",
        json!({"query": "golden sunset"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sem_offline["available"], json!(false));
    assert_eq!(sem_offline["code"], json!("gui_not_running"));
    assert!(!sem_offline["hint"].as_str().unwrap().is_empty());

    // 6b. Mock loopback server returning model_not_installed (503)
    {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv_handle = thread::spawn(move || {
            if let Ok((mut s, _)) = listener.accept() {
                let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
                let mut buf = [0u8; 4096];
                let _ = s.read(&mut buf);
                let body = r#"{"status":"error","code":"model_not_installed","message":"SigLIP 2 模型未安装"}"#;
                let resp = format!(
                    "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = s.write_all(resp.as_bytes());
            }
        });
        let mut s_mock = Session::new(
            lib_dir.clone(),
            None,
            Some(state_dir.clone()),
            false,
            false,
            Some(format!("http://127.0.0.1:{port}")),
            None,
        );
        let sem_nomodel = call_tool(
            &mut s_mock,
            "semantic_search",
            json!({"query": "sunset"}).as_object().unwrap(),
        )
        .unwrap();
        srv_handle.join().unwrap();
        assert_eq!(sem_nomodel["available"], json!(false));
        assert_eq!(sem_nomodel["code"], json!("model_not_installed"));
        assert!(sem_nomodel["hint"].as_str().unwrap().contains("语义模型"));
    }

    // 6c. Mock loopback server auto-discovered via STATE_DIR/ingest-runtime.json that maliciously
    // returns hidden items A_SECRET / A_SUB / A_SHARED -> Rust MCP MUST strip 100% of them!
    {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let disc_json = json!({
            "pid": std::process::id(),
            "host": "127.0.0.1",
            "port": port,
            "libraryPath": lib_dir.to_string_lossy(),
            "authRequired": true,
            "token": "pair-secret-77",
            "updatedAtMs": 1700000000000i64,
        });
        std::fs::write(
            state_dir.join("ingest-runtime.json"),
            serde_json::to_vec(&disc_json).unwrap(),
        )
        .unwrap();

        let srv_handle = thread::spawn(move || -> String {
            let (mut s, _) = listener.accept().unwrap();
            let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
            let mut raw = Vec::new();
            let mut buf = [0u8; 4096];
            loop {
                match s.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        raw.extend_from_slice(&buf[..n]);
                        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                            let head = String::from_utf8_lossy(&raw[..pos]);
                            let cl: usize = head
                                .lines()
                                .find_map(|l| {
                                    let (k, v) = l.split_once(':')?;
                                    if k.trim().eq_ignore_ascii_case("content-length") {
                                        v.trim().parse().ok()
                                    } else {
                                        None
                                    }
                                })
                                .unwrap_or(0);
                            if raw.len() >= pos + 4 + cl {
                                break;
                            }
                        }
                    }
                }
            }
            let req_text = String::from_utf8_lossy(&raw).into_owned();
            let body = json!({
                "status": "success",
                "data": {
                    "items": [
                        {"id": "A_SECRET", "score": 0.99},
                        {"id": "A_PUB_1", "score": 0.91},
                        {"id": "A_SUB", "score": 0.88},
                        {"id": "A_SHARED", "score": 0.84},
                        {"id": "A_PUB_2", "score": 0.72},
                    ],
                    "model": "siglip2-base-patch16-384",
                    "indexedCount": 6
                }
            })
            .to_string();
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = s.write_all(resp.as_bytes());
            req_text
        });

        let sem_ok = call_tool(
            &mut sess,
            "semantic_search",
            json!({"query": "warm sunset", "negative_query": "ocean", "limit": 10})
                .as_object()
                .unwrap(),
        )
        .unwrap();
        let captured_req = srv_handle.join().unwrap();
        assert!(captured_req.contains("X-Trove-Token: pair-secret-77"), "{captured_req}");
        assert!(captured_req.contains("\"negativeQuery\":\"ocean\""), "{captured_req}");
        assert_zero_leak("semantic_search_double_filter", &sem_ok);
        assert_eq!(sem_ok["available"], json!(true));
        assert_eq!(sem_ok["mode"], json!("gui_bridge"));
        assert_eq!(sem_ok["engine"], json!("siglip2_bridge"));
        assert_eq!(sem_ok["returned"], json!(2));
        assert_eq!(sem_ok["items"][0]["id"], json!("A_PUB_1"));
        assert_eq!(sem_ok["items"][1]["id"], json!("A_PUB_2"));
        assert_eq!(sem_ok["model"], json!("siglip2-base-patch16-384"));
    }

    // 6d. Non-loopback --gui-url rejected
    assert!(parse_loopback_gui_url("http://evil.example.com:8770").is_err());
    assert!(parse_loopback_gui_url("https://127.0.0.1:8770").is_err());

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn p1_item_update_eagle_legacy_sha256_journal_undo_roundtrip() {
    let base = temp_base("p1_legacy_update");
    let lib_dir = base.join("Legacy.library");
    let jdir = base.join("m2-journal");
    std::fs::create_dir_all(lib_dir.join("images/ITM1.info")).unwrap();
    std::fs::write(
        lib_dir.join("metadata.json"),
        r#"{"folders":[{"id":"F1","name":"Inbox","children":[]}],"smartFolders":[]}"#,
    )
    .unwrap();
    std::fs::write(lib_dir.join("mtime.json"), r#"{"all":1700000000000}"#).unwrap();
    std::fs::write(
        lib_dir.join("images/ITM1.info/metadata.json"),
        r#"{"id":"ITM1","name":"hero","ext":"png","size":128,"width":64,"height":64,"btime":1700000000000,"tags":["old"],"folders":[],"star":1}"#,
    )
    .unwrap();
    std::fs::write(lib_dir.join("images/ITM1.info/hero.png"), b"fakepng").unwrap();

    let mut sess = Session::new(lib_dir.clone(), None, None, false, true, None, None);

    // triage rejected cleanly on EagleLegacy
    assert!(call_tool(
        &mut sess,
        "item_update",
        json!({"id": "ITM1", "triage": "pick"}).as_object().unwrap()
    )
    .is_err());

    // dry_run preview
    let prev = call_tool(
        &mut sess,
        "item_update",
        json!({
            "id": "ITM1",
            "star": 5,
            "annotation": "legacy note",
            "url": "https://legacy.example",
            "tags_add": ["gold"],
            "tags_remove": ["old"],
            "folders_add": ["F1"],
            "name": "hero_v2"
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(prev["dry_run"], json!(true));
    assert_eq!(prev["changeCount"], json!(1));
    assert!(lib_dir.join("images/ITM1.info/hero.png").is_file());

    // execute with SHA-256 journal
    let exec = call_tool(
        &mut sess,
        "item_update",
        json!({
            "id": "ITM1",
            "star": 5,
            "annotation": "legacy note",
            "url": "https://legacy.example",
            "tags_add": ["gold"],
            "tags_remove": ["old"],
            "folders_add": ["F1"],
            "name": "hero_v2",
            "journal_dir": jdir.to_string_lossy(),
            "dry_run": false
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(exec["dry_run"], json!(false));
    assert_eq!(exec["undoMode"], json!("sha256_journal"));
    assert_eq!(exec["updated"], json!(1));
    assert!(lib_dir.join("images/ITM1.info/hero_v2.png").is_file());

    // undo via MCP restores original name/file/metadata
    let un = call_tool(
        &mut sess,
        "undo",
        json!({"journal_dir": jdir.to_string_lossy(), "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert!(un["restored"].as_u64().unwrap_or(0) >= 1, "{un}");
    assert!(lib_dir.join("images/ITM1.info/hero.png").is_file());
    let detail = call_tool(&mut sess, "item_get", json!({"id": "ITM1"}).as_object().unwrap()).unwrap();
    assert_eq!(detail["name"], json!("hero"));
    assert_eq!(detail["star"], json!(1));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn v080_unified_semantic_3tier_aliases_and_inplace_item_update_guard() {
    let base = temp_base("v080_unified");
    let ip_root = base.join("Photos");
    let state_dir = base.join("state");
    std::fs::create_dir_all(ip_root.join("ShootA")).unwrap();
    std::fs::create_dir_all(ip_root.join("ShootB")).unwrap();
    std::fs::create_dir_all(&state_dir).unwrap();
    let png = make_wave_bmp(32, 32, 0, false);
    std::fs::write(ip_root.join("ShootA/alpha.bmp"), &png).unwrap();
    std::fs::write(ip_root.join("ShootB/beta.bmp"), &png).unwrap();

    let ip_lib = Library::open_inplace(&ip_root, &state_dir, &InPlaceOpenOptions::default()).unwrap();
    let fs_fid_b = ip_lib
        .flat_folders
        .iter()
        .find(|f| f.name == "ShootB" && f.source == "fs")
        .unwrap()
        .id
        .clone();
    let alpha_id = ip_lib
        .records
        .iter()
        .find(|r| r.name == "alpha")
        .unwrap()
        .id
        .clone();
    drop(ip_lib);

    let mut sess = Session::new(
        ip_root.clone(),
        None,
        Some(state_dir.clone()),
        true,
        true,
        None,
        None,
    );

    // 1. In-Place `item_update` MUST reject adding physical `source == "fs"` folder even in dry_run!
    let fs_err = call_tool(
        &mut sess,
        "item_update",
        json!({"iid": alpha_id, "folders_add": [fs_fid_b], "dry_run": true})
            .as_object()
            .unwrap(),
    )
    .unwrap_err();
    assert!(fs_err.contains("fs_folder_readonly"), "expected fs_folder_readonly, got: {fs_err}");

    // 2. `item_update` accepts `iid` + `patch` + string triage, and dirty-check skips no-op repeat!
    let r1 = call_tool(
        &mut sess,
        "item_update",
        json!({"iid": alpha_id, "patch": {"triage": "pick", "star": 4}, "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(r1["updated"], json!(1));
    let r2_noop = call_tool(
        &mut sess,
        "item_update",
        json!({"iid": alpha_id, "patch": {"triage": "pick", "star": 4}, "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(r2_noop["updated"], json!(0), "repeat identical triage/star should be a no-op");

    // 3. Tier 2 GUI bridge library_mismatch detection via discovery file
    let disc_mismatch = json!({
        "pid": std::process::id(),
        "host": "127.0.0.1",
        "port": 18770,
        "libraryPath": base.join("OtherLib.trovelib").to_string_lossy(),
        "authRequired": false,
        "updatedAtMs": 1700000000000i64,
    });
    std::fs::write(
        state_dir.join("ingest-runtime.json"),
        serde_json::to_vec(&disc_mismatch).unwrap(),
    )
    .unwrap();
    let sem_mm = call_tool(
        &mut sess,
        "semantic_search",
        json!({"query": "portrait"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sem_mm["available"], json!(false));
    assert_eq!(sem_mm["code"], json!("library_mismatch"));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp_v3_multimodal_tools_resources_bidirectional_links_and_undo_privacy_zero_leak() {
    let base = temp_base("v3_zero_leak");
    let lib_dir = base.join("V3Mcp.trovelib");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let bmp_bytes = make_wave_bmp(16, 16, 0, false);
    let pub_prompt_id: String;
    let sec_prompt_id: String;
    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "V3Mcp").unwrap();
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", None, "Public", true),
                    mk_folder("F_SEC", None, "SecretVault", false),
                ],
                "seed folders",
            )
            .unwrap();

        let pub1 = mk_asset_rich(
            &lib_dir,
            "PUB_RAW",
            "sunset_raw",
            "dng",
            &bmp_bytes,
            vec!["F_PUB"],
            vec!["pub"],
            1000,
            4,
            1,
            false,
            Some([255, 80, 0]),
            None,
            vec![],
        );
        let pub2 = mk_asset_rich(
            &lib_dir,
            "PUB_JPG",
            "sunset_jpg",
            "jpg",
            &bmp_bytes,
            vec!["F_PUB"],
            vec!["pub"],
            1001,
            4,
            0,
            false,
            Some([255, 80, 0]),
            None,
            vec![],
        );
        let pub_zip = mk_asset_rich(
            &lib_dir,
            "PUB_ZIP",
            "kit_pack",
            "zip",
            b"PK\x03\x04fake",
            vec!["F_PUB"],
            vec!["pack"],
            1002,
            3,
            0,
            false,
            None,
            None,
            vec![],
        );
        let sec1 = mk_asset_rich(
            &lib_dir,
            "SEC_ITEM",
            "topsecret_vault",
            "png",
            &bmp_bytes,
            vec!["F_SEC"],
            vec!["secret_tag"],
            1003,
            5,
            0,
            false,
            None,
            Some("SECRET_OCR_TOKEN_XYZ"),
            vec![],
        );
        let sec2 = mk_asset_rich(
            &lib_dir,
            "SEC_COMPANION",
            "topsecret_pair",
            "jpg",
            &bmp_bytes,
            vec!["F_SEC"],
            vec![],
            1004,
            0,
            0,
            false,
            None,
            None,
            vec![],
        );
        store
            .upsert_assets_batch(&[pub1, pub2, pub_zip, sec1, sec2], "seed")
            .unwrap();

        // Group public & secret compounds
        store
            .group_compound_assets(
                "PUB_RAW",
                &["PUB_JPG".to_string()],
                trove_types::CompoundKind::RawJpgPair,
                None,
                "group pub",
            )
            .unwrap();
        store
            .group_compound_assets(
                "SEC_ITEM",
                &["SEC_COMPANION".to_string()],
                trove_types::CompoundKind::RawJpgPair,
                None,
                "group sec",
            )
            .unwrap();

        // Virtual prompts: one public, one inside NO_MCP folder
        let (p_id, _) = store
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    payload_kind: "prompt_template".into(),
                    name: "Public Portrait".into(),
                    body_text: "Studio portrait of {{subject}} in {{mood}} light".into(),
                    folder_ids: vec!["F_PUB".into()],
                    tags: vec!["prompt".into()],
                    ..Default::default()
                },
                "create pub prompt",
            )
            .unwrap();
        pub_prompt_id = p_id;

        let (s_id, _) = store
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    payload_kind: "prompt_template".into(),
                    name: "Secret Prompt Vault".into(),
                    body_text: "SECRET_PROMPT_PHRASE_999 {{classified_target}}".into(),
                    folder_ids: vec!["F_SEC".into()],
                    ..Default::default()
                },
                "create sec prompt",
            )
            .unwrap();
        sec_prompt_id = s_id;

        // Transcript chunks for public & secret assets
        store
            .replace_asset_text_chunks(
                "PUB_RAW",
                "transcript",
                &[trove_store::AssetTextChunkRow {
                    asset_id: "PUB_RAW".into(),
                    source_kind: "transcript".into(),
                    chunk_index: 0,
                    ts_start_sec: Some(12.5),
                    ts_end_sec: Some(18.0),
                    lang: Some("zh".into()),
                    text: "公开录音关键词：光影构图".into(),
                    updated_at_ms: 1000,
                }],
            )
            .unwrap();
        store
            .replace_asset_text_chunks(
                "SEC_ITEM",
                "transcript",
                &[trove_store::AssetTextChunkRow {
                    asset_id: "SEC_ITEM".into(),
                    source_kind: "transcript".into(),
                    chunk_index: 0,
                    ts_start_sec: Some(1.0),
                    ts_end_sec: Some(3.0),
                    lang: Some("en".into()),
                    text: "SECRET_TRANSCRIPT_PHRASE_888".into(),
                    updated_at_ms: 1000,
                }],
            )
            .unwrap();

        // Archive manifest chunks on PUB_ZIP
        store
            .replace_asset_text_chunks(
                "PUB_ZIP",
                "archive_names",
                &[trove_store::AssetTextChunkRow {
                    asset_id: "PUB_ZIP".into(),
                    source_kind: "archive_names".into(),
                    chunk_index: 0,
                    ts_start_sec: None,
                    ts_end_sec: None,
                    lang: None,
                    text: "textures/albedo.png\ntextures/roughness.png\nreadme.md".into(),
                    updated_at_ms: 1000,
                }],
            )
            .unwrap();

        // Cross-asset links:
        // 1) pub_prompt -> PUB_RAW (BOTH public -> MUST show)
        store
            .link_assets(&pub_prompt_id, "PUB_RAW", "prompt_output", None, false, "link pub")
            .unwrap();
        // 2) PUB_RAW -> SEC_ITEM (one side NO_MCP -> MUST be hidden bidirectionally AND block undo!)
        store
            .link_assets("PUB_RAW", "SEC_ITEM", "derived_from", None, false, "link secret")
            .unwrap();
    }

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        true,
        None,
        None,
    );

    let assert_zero_secret = |label: &str, v: &Value| {
        let s = serde_json::to_string(v).unwrap();
        for tok in [
            "SEC_ITEM",
            "SEC_COMPANION",
            "topsecret",
            "SecretVault",
            "SECRET_PROMPT_PHRASE_999",
            "SECRET_TRANSCRIPT_PHRASE_888",
            "SECRET_OCR_TOKEN_XYZ",
            sec_prompt_id.as_str(),
        ] {
            assert!(!s.contains(tok), "{label} leaked secret token {tok}: {s}");
        }
    };

    // 1. library_info: v3 domainCounts / representationCounts exclude NO_MCP items
    let info = call_tool(&mut sess, "library_info", &Map::new()).unwrap();
    assert_zero_secret("library_info", &info);
    assert_eq!(info["taxonomyVersion"], json!(trove_types::TAXONOMY_VERSION));
    let dom_total: u64 = info["domainCounts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["count"].as_u64().unwrap())
        .sum();
    assert_eq!(dom_total, 3, "only PUB_RAW, PUB_ZIP, pub_prompt are visible: {info}");

    // 2. prompt_render: renders public template & zero-oracle rejects secret prompt
    let rendered = call_tool(
        &mut sess,
        "prompt_render",
        json!({"id": pub_prompt_id, "vars": {"subject": "fox"}})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(rendered["rendered"], json!("Studio portrait of fox in {{mood}} light"));
    assert_eq!(rendered["substituted"], json!(["subject"]));
    assert_eq!(rendered["missingVars"], json!(["mood"]));

    let miss_pr_err = call_tool(
        &mut sess,
        "prompt_render",
        json!({"id": "NO_SUCH_PROMPT"}).as_object().unwrap(),
    )
    .unwrap_err();
    let sec_pr_err = call_tool(
        &mut sess,
        "prompt_render",
        json!({"id": sec_prompt_id}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(
        sec_pr_err.replace(&sec_prompt_id, "X"),
        miss_pr_err.replace("NO_SUCH_PROMPT", "X")
    );

    // 3. text_search: hits public transcript & public prompt, ZERO secret leaks
    let ts_pub = call_tool(
        &mut sess,
        "text_search",
        json!({"q": "光影"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_secret("text_search_pub", &ts_pub);
    assert_eq!(ts_pub["total"], json!(1));
    assert_eq!(ts_pub["matches"][0]["tsStartSec"], json!(12.5));

    for sec_q in ["SECRET_PROMPT_PHRASE_999", "SECRET_TRANSCRIPT_PHRASE_888", "SECRET_OCR_TOKEN_XYZ"] {
        let ts_sec = call_tool(
            &mut sess,
            "text_search",
            json!({"q": sec_q}).as_object().unwrap(),
        )
        .unwrap();
        assert_zero_secret("text_search_sec_matches", &ts_sec["matches"]);
        assert_eq!(ts_sec["total"], json!(0), "secret query {sec_q} leaked: {ts_sec}");
    }

    // 4. compound_members & archive_inspect + zero-oracle NO_MCP rejection
    let cm = call_tool(
        &mut sess,
        "compound_members",
        json!({"id": "PUB_RAW"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_secret("compound_members", &cm);
    assert_eq!(cm["compoundCount"], json!(2));
    assert_eq!(cm["members"].as_array().unwrap().len(), 2);

    let sec_cm_err = call_tool(
        &mut sess,
        "compound_members",
        json!({"id": "SEC_ITEM"}).as_object().unwrap(),
    )
    .unwrap_err();
    let miss_cm_err = call_tool(
        &mut sess,
        "compound_members",
        json!({"id": "NO_SUCH"}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(sec_cm_err.replace("SEC_ITEM", "X"), miss_cm_err.replace("NO_SUCH", "X"));

    let ai = call_tool(
        &mut sess,
        "archive_inspect",
        json!({"id": "PUB_ZIP", "q": "albedo"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(ai["readOnly"], json!(true));
    assert_eq!(ai["totalEntries"], json!(3));
    assert_eq!(ai["returned"], json!(1));

    // 5. item_get: bidirectional NO_MCP link hiding!
    let pub_det = call_tool(
        &mut sess,
        "item_get",
        json!({"id": "PUB_RAW"}).as_object().unwrap(),
    )
    .unwrap();
    assert_zero_secret("item_get_pub_links", &pub_det);
    let links = pub_det["links"].as_array().unwrap();
    assert_eq!(links.len(), 1, "only pub_prompt -> PUB_RAW link should be visible: {links:?}");
    assert_eq!(links[0]["srcAssetId"], json!(pub_prompt_id));

    // 6. MCP Resources: trove://prompts + payload/members/transcript + NO_MCP zero-leak
    let res_prompts = read_resource(&mut sess, "trove://prompts").unwrap();
    assert_zero_secret("resource_prompts", &res_prompts);
    let prompts_txt = res_prompts["contents"][0]["text"].as_str().unwrap();
    assert!(prompts_txt.contains(&pub_prompt_id));

    assert!(read_resource(&mut sess, &format!("trove://item/{pub_prompt_id}/payload")).is_ok());
    assert!(read_resource(&mut sess, "trove://item/PUB_RAW/members").is_ok());
    let tr_res = read_resource(&mut sess, "trove://item/PUB_RAW/transcript").unwrap();
    assert!(tr_res["contents"][0]["text"].as_str().unwrap().contains("光影构图"));

    assert!(read_resource(&mut sess, &format!("trove://item/{sec_prompt_id}/payload")).is_err());
    assert!(read_resource(&mut sess, "trove://item/SEC_ITEM/members").is_err());
    assert!(read_resource(&mut sess, "trove://item/SEC_ITEM/transcript").is_err());

    // 7. Restricted actions: virtual.materialize & archive.extract_entry blocked from tools/list & execution
    let tools = build_tools(true);
    for forbidden in ["virtual_materialize", "archive_extract_entry"] {
        assert!(
            !tools.iter().any(|t| t["name"] == json!(forbidden)),
            "{forbidden} must not be exposed in MCP tools/list"
        );
        assert!(call_tool(&mut sess, forbidden, &Map::new()).is_err());
    }
    assert!(is_mcp_restricted_action("virtual.materialize"));
    assert!(is_mcp_restricted_action("archive.extract_entry"));

    // 8. UndoOp v3 privacy pre-check: top undo entry is `link_assets(PUB_RAW -> SEC_ITEM)`, MUST be blocked!
    let undo_err = call_tool(
        &mut sess,
        "undo",
        json!({"dry_run": false}).as_object().unwrap(),
    )
    .unwrap_err();
    assert!(
        undo_err.contains("隐私保护"),
        "MCP undo must block v3 UndoOp touching NO_MCP asset, got: {undo_err}"
    );

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn phase4_mcp_live_archive_inspect_security_and_no_mcp_zero_leak() {
    fn crc32(data: &[u8]) -> u32 {
        let mut crc: u32 = 0xFFFF_FFFF;
        for &b in data {
            crc ^= b as u32;
            for _ in 0..8 {
                crc = if (crc & 1) != 0 { (crc >> 1) ^ 0xEDB8_8320 } else { crc >> 1 };
            }
        }
        crc ^ 0xFFFF_FFFF
    }
    fn stored_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        for &(name, data) in entries {
            let nb = name.as_bytes();
            let c = crc32(data);
            let off = out.len() as u32;
            out.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&c.to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(nb);
            out.extend_from_slice(data);

            cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd.extend_from_slice(&0x031Eu16.to_le_bytes());
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&c.to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&(0o100644u32 << 16).to_le_bytes());
            cd.extend_from_slice(&off.to_le_bytes());
            cd.extend_from_slice(nb);
        }
        let cd_off = out.len() as u32;
        out.extend_from_slice(&cd);
        out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(cd.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_mcp_p4_arch_{}_{nanos}",
        std::process::id()
    ));
    let root = base.join("InPlaceArchMcp");
    let state = base.join("state");
    std::fs::create_dir_all(root.join("SecretVault")).unwrap();
    std::fs::create_dir_all(&state).unwrap();

    std::fs::write(
        root.join("clean_pack.zip"),
        stored_zip(&[
            ("readme.txt", b"Hello Trove"),
            ("preview.png", b"\x89PNG\r\n\x1a\n"),
            ("src/main.rs", b"fn main() {}"),
        ]),
    )
    .unwrap();
    std::fs::write(
        root.join("evil_slip.zip"),
        stored_zip(&[("../pwn.txt", b"BAD")]),
    )
    .unwrap();
    std::fs::write(
        root.join("SecretVault/private_pack.zip"),
        stored_zip(&[("top_secret.txt", b"SECRET_MCP_TOKEN_99")]),
    )
    .unwrap();

    let lib = trove_core::Library::open_inplace(
        &root,
        &state,
        &trove_store::InPlaceOpenOptions::default(),
    )
    .unwrap();
    let clean_id = lib.records.iter().find(|r| r.name == "clean_pack").unwrap().id.clone();
    let evil_id = lib.records.iter().find(|r| r.name == "evil_slip").unwrap().id.clone();
    let secret_id = lib.records.iter().find(|r| r.name == "private_pack").unwrap().id.clone();
    let secret_fid = lib.flat_folders.iter().find(|f| f.name == "SecretVault").unwrap().id.clone();

    // Mark SecretVault as mcp_visible = false
    trove_write::run_action_with_lib(
        "folder.set_privacy",
        &root,
        Some(&lib),
        Some(json!({"fid": secret_fid, "mcp_visible": false}).as_object().unwrap()),
        false,
    )
    .unwrap();
    drop(lib);

    let mut sess = Session::new(root.clone(), None, Some(state.clone()), true, true, None, None);

    // 1. archive_inspect reads live ZIP Central Directory & returns rich summary
    let insp = call_tool(
        &mut sess,
        "archive_inspect",
        json!({"id": clean_id}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(insp["readOnly"], json!(true));
    assert_eq!(insp["totalEntries"], json!(3));
    assert_eq!(insp["summary"]["previewEntry"], json!("preview.png"));
    assert_eq!(insp["summary"]["fileCount"], json!(3));

    // Filter by q
    let insp_q = call_tool(
        &mut sess,
        "archive_inspect",
        json!({"id": clean_id, "q": "readme"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(insp_q["returned"], json!(1));

    // 2. Malicious zip-slip archive fails closed in archive_inspect
    let err_evil = call_tool(
        &mut sess,
        "archive_inspect",
        json!({"id": evil_id}).as_object().unwrap(),
    );
    assert!(err_evil.is_err(), "zip-slip archive must fail closed");

    // 3. NO_MCP archive fails with identical zero-existence-oracle error as missing ID
    let err_sec = call_tool(
        &mut sess,
        "archive_inspect",
        json!({"id": secret_id}).as_object().unwrap(),
    )
    .unwrap_err();
    let err_miss = call_tool(
        &mut sess,
        "archive_inspect",
        json!({"id": "NONEXISTENT_ID"}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(
        err_sec.replace(&secret_id, "X"),
        err_miss.replace("NONEXISTENT_ID", "X")
    );

    // 4. archive.extract_entry strictly blocked both in tools/list and direct tool call
    let tools = build_tools(true);
    assert!(!tools.iter().any(|t| t["name"] == json!("archive_extract_entry")));
    assert!(!tools.iter().any(|t| t["name"] == json!("archive.extract_entry")));
    assert!(call_tool(&mut sess, "archive_extract_entry", &Map::new()).is_err());
    assert!(call_tool(&mut sess, "archive.extract_entry", &Map::new()).is_err());

    // 5. prompt_render supports `{{var:default}}`: explicit override + fallback to default + missing var
    let mut store = trove_store::Store::open_inplace_in_state_dir(
        &root,
        &state,
        &trove_store::InPlaceOpenOptions {
            initial_scan: Some(false),
            ..Default::default()
        },
    )
    .unwrap();
    let (def_prompt_id, _) = store
        .create_virtual_asset(
            trove_store::VirtualAssetCreate {
                payload_kind: "prompt_template".into(),
                name: "DefaultPrompt".into(),
                body_text: "Portrait of {{subject}} in {{style:cinematic}} with {{lighting}}".into(),
                ..Default::default()
            },
            "seed default prompt",
        )
        .unwrap();
    drop(store);
    let mut sess2 = Session::new(root.clone(), None, Some(state.clone()), true, false, None, None);

    // Override both subject and style
    let r_over = call_tool(
        &mut sess2,
        "prompt_render",
        json!({"id": def_prompt_id, "vars": {"subject": "Cyber Samurai", "style": "sumi-e"}})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(r_over["variables"], json!(["subject", "style", "lighting"]));
    assert_eq!(
        r_over["rendered"],
        json!("Portrait of Cyber Samurai in sumi-e with {{lighting}}")
    );
    assert_eq!(r_over["substituted"], json!(["subject", "style"]));
    assert_eq!(r_over["missingVars"], json!(["lighting"]));

    // Omit style -> falls back to default "cinematic"; empty string style also falls back to default
    let r_def = call_tool(
        &mut sess2,
        "prompt_render",
        json!({"id": def_prompt_id, "vars": {"subject": "Cyber Samurai", "style": ""}})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        r_def["rendered"],
        json!("Portrait of Cyber Samurai in cinematic with {{lighting}}")
    );
    assert_eq!(r_def["substituted"], json!(["subject", "style"]));
    assert_eq!(r_def["missingVars"], json!(["lighting"]));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn collector_mcp_hides_private_vault_folders_and_descendants_zero_leak() {
    use trove_store::{AssetRow, AssetUpsert, FolderCreate, Store};

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_mcp_vault_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("VaultMcp.trovelib");
    let mut store = Store::create_managed(&lib_dir, "VaultMcp").unwrap();

    // All folders have sql mcp_visible = true — ONLY workflow_kv vault_folders isolates F_VAULT!
    store
        .create_folders_batch(
            &[
                FolderCreate {
                    id: "F_PUB".into(),
                    parent_id: None,
                    name: "Public".into(),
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
                },
                FolderCreate {
                    id: "F_VAULT".into(),
                    parent_id: None,
                    name: "TouchIDVault".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 1,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
                FolderCreate {
                    id: "F_VAULT_CHILD".into(),
                    parent_id: Some("F_VAULT".into()),
                    name: "VaultSub".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 2,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
            ],
            "seed folders",
        )
        .unwrap();

    let dup_bmp = make_wave_bmp(64, 64, 0, false);
    let media_dir = lib_dir.join("media").join("00");
    std::fs::create_dir_all(&media_dir).unwrap();
    let mk_item = |id: &str, name: &str, fids: Vec<String>, tags: Vec<String>| {
        let rel_path = format!("00/{id}__{name}.bmp");
        std::fs::write(lib_dir.join("media").join(&rel_path), &dup_bmp).unwrap();
        AssetUpsert {
            folder_ids: fids,
            tags,
            ..test_helpers::base_asset_upsert(AssetRow {
                mime: Some("image/bmp".into()),
                width: Some(64.0),
                height: Some(64.0),
                size_bytes: dup_bmp.len() as i64,
                star: 5,
                ..test_helpers::base_asset_row(id, name, "bmp", rel_path)
            })
        }
    };

    store
        .upsert_assets_batch(
            &[
                mk_item("A_PUB", "PublicClip", vec!["F_PUB".into()], vec!["public_tag".into()]),
                mk_item("A_VAULT", "SecretRootClip", vec!["F_VAULT".into()], vec!["secret_tag".into()]),
                mk_item("A_CHILD", "SecretNestedClip", vec!["F_VAULT_CHILD".into()], vec!["nested_secret".into()]),
            ],
            "seed assets",
        )
        .unwrap();
    store
        .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
        .unwrap();
    drop(store);

    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();
    let mut sess = Session::new(lib_dir.clone(), None, Some(state_dir), true, true, None, None);

    // 1. search_items only returns A_PUB
    let search_res = call_tool(&mut sess, "search_items", &Map::new()).unwrap();
    assert_eq!(search_res["total"], json!(1));
    assert_eq!(search_res["items"][0]["id"], json!("A_PUB"));

    // 2. list_folders omits F_VAULT and F_VAULT_CHILD completely
    let folders_res = call_tool(&mut sess, "list_folders", &Map::new()).unwrap();
    let flat_ids: Vec<&str> = folders_res["flat"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|f| f["id"].as_str())
        .collect();
    assert_eq!(flat_ids, vec!["F_PUB"]);

    // 3. item_get rejects vault assets with identical zero-existence-oracle error
    let err_vault = call_tool(
        &mut sess,
        "item_get",
        json!({"id": "A_VAULT"}).as_object().unwrap(),
    )
    .unwrap_err();
    let err_child = call_tool(
        &mut sess,
        "item_get",
        json!({"id": "A_CHILD"}).as_object().unwrap(),
    )
    .unwrap_err();
    let err_miss = call_tool(
        &mut sess,
        "item_get",
        json!({"id": "A_NO_SUCH"}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(
        err_vault.replace("A_VAULT", "X"),
        err_miss.replace("A_NO_SUCH", "X")
    );
    assert_eq!(
        err_child.replace("A_CHILD", "X"),
        err_miss.replace("A_NO_SUCH", "X")
    );

    // 4. list_tags must NOT leak secret_tag or nested_secret
    let tags_res = call_tool(&mut sess, "list_tags", &Map::new()).unwrap();
    let tag_names: Vec<&str> = tags_res["tags"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    assert_eq!(tag_names, vec!["public_tag"]);

    // 5. duplicates (`mode=exact` and `mode=similar`) MUST NOT leak identical vault assets!
    let dups_exact = call_tool(
        &mut sess,
        "duplicates",
        json!({"mode": "exact", "minSize": 1}).as_object().unwrap(),
    )
    .unwrap();
    let exact_str = dups_exact.to_string();
    assert_eq!(dups_exact["groupTotal"], json!(0), "exact dup scan leaked vault asset: {exact_str}");
    assert_eq!(dups_exact["scanned"], json!(1), "exact dup scan must only see A_PUB: {exact_str}");
    assert!(dups_exact["groups"].as_array().unwrap().is_empty());
    assert!(!exact_str.contains("A_VAULT") && !exact_str.contains("A_CHILD"));

    let dups_similar = call_tool(
        &mut sess,
        "duplicates",
        json!({"mode": "similar", "minSize": 1, "threshold": 6})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    let similar_str = dups_similar.to_string();
    assert_eq!(dups_similar["groupTotal"], json!(0), "similar dup scan leaked vault asset: {similar_str}");
    assert!(dups_similar["groups"].as_array().unwrap().is_empty());
    assert!(!similar_str.contains("A_VAULT") && !similar_str.contains("A_CHILD"));

    // 6. Write-guard rejects touching vault folder or vault asset
    assert!(call_tool(
        &mut sess,
        "folder_rename",
        json!({"fid": "F_VAULT", "name": "Hacked", "dry_run": true})
            .as_object()
            .unwrap()
    )
    .is_err());
    assert!(call_tool(
        &mut sess,
        "rename_item",
        json!({"iid": "A_CHILD", "new_name": "Hacked", "dry_run": true})
            .as_object()
            .unwrap()
    )
    .is_err());

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn wave1a_mcp_text_search_document_mapping_and_cli_flags() {
    let base = temp_base("wave1a_text_search_doc");
    let lib_dir = base.join("Docs.trovelib");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    // 1. CLI flag parsing: --help exits 0, unknown flags and missing flag values exit non-zero
    assert_eq!(
        trove_mcp::run_mcp_stdio_from_args(&["trove-mcp".into(), "--help".into()]),
        0
    );
    assert_eq!(
        trove_mcp::run_mcp_stdio_from_args(&["trove-mcp".into(), "-h".into()]),
        0
    );
    assert_ne!(
        trove_mcp::run_mcp_stdio_from_args(&["trove-mcp".into(), "--bogus-flag".into()]),
        0
    );
    assert_ne!(
        trove_mcp::run_mcp_stdio_from_args(&["trove-mcp".into(), "--lib".into()]),
        0
    );
    assert_ne!(
        trove_mcp::run_mcp_stdio_from_args(&[
            "trove-mcp".into(),
            "--state-dir".into(),
            state_dir.to_string_lossy().into_owned(),
        ]),
        0
    );

    // 2. text_search(source_kind="document") matches doc_page, body, web_text, document
    //    and excludes unrelated source kinds (code/ocr) and asset_payloads.

    let mut store = trove_store::Store::create_managed(&lib_dir, "Docs").unwrap();
    let mk_doc = |id: &str, name: &str, ext: &str| {
        let rel = trove_store::managed_media_rel_path(id, name, ext);
        let dst = lib_dir.join("media").join(&rel);
        std::fs::create_dir_all(dst.parent().unwrap()).unwrap();
        std::fs::write(&dst, b"stub").unwrap();
        test_helpers::base_asset_upsert(test_helpers::base_asset_row(id, name, ext, rel))
    };
    store
        .upsert_assets_batch(
            &[
                mk_doc("DOC_PDF", "SpecManual", "pdf"),
                mk_doc("DOC_MD", "Notes", "md"),
                mk_doc("DOC_WEB", "WebClip", "html"),
                mk_doc("CODE_RS", "MainRs", "rs"),
            ],
            "seed doc assets",
        )
        .unwrap();
    // Add virtual note payload with the same keyword to verify document filter excludes payloads
    store
        .create_virtual_asset(
            trove_store::VirtualAssetCreate {
                id: Some("VIRT_NOTE".into()),
                payload_kind: "markdown_note".into(),
                name: "VirtualNote".into(),
                body_text: "QuantumFlux virtual note payload".into(),
                ..Default::default()
            },
            "seed virtual note",
        )
        .unwrap();

    store
        .conn()
        .execute(
            "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, lang, text, updated_at_ms) VALUES
             ('DOC_PDF', 'doc_page', 1, 'en', 'QuantumFlux architecture overview page one', 1000),
             ('DOC_MD', 'body', 0, 'en', 'QuantumFlux markdown specification body', 1000),
             ('DOC_WEB', 'web_text', 0, 'en', 'QuantumFlux archived article paragraph', 1000),
             ('CODE_RS', 'code', 0, 'rust', 'fn QuantumFlux_compute() {}', 1000)",
            [],
        )
        .unwrap();
    drop(store);

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        true,
        true,
        None,
        None,
    );

    let doc_res = call_tool(
        &mut sess,
        "text_search",
        json!({"q": "quantumflux", "source_kind": "document", "limit": 20})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    let doc_ids: std::collections::HashSet<&str> = doc_res["matches"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|h| h["id"].as_str())
        .collect();
    assert_eq!(
        doc_ids,
        std::collections::HashSet::from(["DOC_PDF", "DOC_MD", "DOC_WEB"]),
        "source_kind='document' should match doc_page, body, and web_text only: {doc_res}"
    );

    // Unfiltered search finds all 5 (including code + virtual payload)
    let all_res = call_tool(
        &mut sess,
        "text_search",
        json!({"q": "QuantumFlux", "limit": 20})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    let all_ids: std::collections::HashSet<&str> = all_res["matches"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|h| h["id"].as_str())
        .collect();
    assert_eq!(
        all_ids,
        std::collections::HashSet::from(["DOC_PDF", "DOC_MD", "DOC_WEB", "CODE_RS", "VIRT_NOTE"]),
        "unfiltered text_search should return all 5 hits: {all_res}"
    );

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp_http_caps_oversized_lines_and_handles_concurrent_nonblocking_requests() {
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::atomic::AtomicUsize;
    use std::sync::{Arc, Mutex};
    use std::time::Instant;

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let active = Arc::new(AtomicUsize::new(0));
    let disp = Arc::new(Mutex::new(|msg: &Value| {
        Some(json!({"jsonrpc": "2.0", "id": msg.get("id").cloned().unwrap_or(Value::Null), "result": {"ok": true}}))
    }));

    // Accept 4 connections concurrently via bounded workers
    let active_srv = Arc::clone(&active);
    let disp_srv = Arc::clone(&disp);
    let srv = std::thread::spawn(move || {
        for _ in 0..4 {
            if let Ok((stream, _)) = listener.accept() {
                http_transport::spawn_http_connection_bounded(
                    stream,
                    port,
                    None,
                    &active_srv,
                    &disp_srv,
                );
            }
        }
    });

    // 1. Oversized request line (> 8192 bytes without newline) -> 414 URI Too Long immediately
    {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let huge = format!("GET /{} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n", "a".repeat(12_000));
        let _ = s.write_all(huge.as_bytes());
        let mut resp = String::new();
        let _ = s.read_to_string(&mut resp);
        assert!(resp.starts_with("HTTP/1.1 414 "), "expected 414, got: {resp}");
    }

    // 2. Oversized header line (> 8192 bytes) -> 431 Request Header Fields Too Large
    {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let huge_hdr = format!(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Evil: {}\r\n\r\n",
            "b".repeat(12_000)
        );
        let _ = s.write_all(huge_hdr.as_bytes());
        let mut resp = String::new();
        let _ = s.read_to_string(&mut resp);
        assert!(resp.starts_with("HTTP/1.1 431 "), "expected 431, got: {resp}");
    }

    // 3. Slowloris stalling socket MUST NOT block a concurrent legitimate request!
    let mut slow = TcpStream::connect(("127.0.0.1", port)).unwrap();
    slow.write_all(b"GET /hea").unwrap(); // incomplete request line, intentionally stalled!

    let t0 = Instant::now();
    {
        let mut fast = TcpStream::connect(("127.0.0.1", port)).unwrap();
        fast.write_all(format!("GET /health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n").as_bytes())
            .unwrap();
        let mut resp = String::new();
        fast.read_to_string(&mut resp).unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 "), "concurrent request failed: {resp}");
    }
    assert!(
        t0.elapsed().as_secs() < 2,
        "legitimate request was blocked by stalled connection ({:?})",
        t0.elapsed()
    );

    drop(slow);
    srv.join().unwrap();
}

#[test]
fn mcp_overview_filters_vault_smartfolders_corrupt_and_blocks_fs_actions_and_uses_fts5() {
    let base = temp_base("overview_fts5");
    let lib_dir = base.join("FtsVault.trovelib");
    let _st = trove_store::Store::create_managed(&lib_dir, "FtsVault").unwrap();

    // 1. Restricted actions check: import.files, import.tree, export.transform NOT exposed
    let tools = build_tools(true);
    let names: Vec<&str> = tools.iter().filter_map(|t| t["name"].as_str()).collect();
    for blocked in ["import_files", "import_tree", "export_transform"] {
        assert!(!names.contains(&blocked), "should not expose {blocked}");
    }
    assert!(is_mcp_restricted_action("import.files"));
    assert!(is_mcp_restricted_action("import.tree"));
    assert!(is_mcp_restricted_action("export.transform"));

    // 2. Populate public + vault folders, smart folder referencing vault, text_content + payload + OCR, and enable FTS5
    let f_pub = trove_write::actions::run_action(
        "folder.create",
        &lib_dir,
        Some(json!({"name": "Public"}).as_object().unwrap()),
        false,
    )
    .unwrap()["result"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let f_vault = trove_write::actions::run_action(
        "folder.create",
        &lib_dir,
        Some(json!({"name": "SecretVault"}).as_object().unwrap()),
        false,
    )
    .unwrap()["result"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let mut st = trove_store::Store::open_managed(&lib_dir).unwrap();
    st.workflow_mutate_json("vault_folders.set", &json!({"folderIds": [&f_vault]}).to_string()).unwrap();

    let now = 1_700_000_000_000i64;
    let mk_asset = |id: &str, folder: &str| {
        let rel = trove_store::managed_media_rel_path(id, id, "txt");
        let dst = lib_dir.join("media").join(&rel);
        std::fs::create_dir_all(dst.parent().unwrap()).unwrap();
        std::fs::write(&dst, b"stub").unwrap();
        let mut up = test_helpers::base_asset_upsert(test_helpers::base_asset_row(id, id, "txt", rel));
        up.folder_ids = vec![folder.into()];
        up
    };
    st.upsert_assets_batch(&[mk_asset("PUB_DOC", &f_pub), mk_asset("PUB_OCR", &f_pub), mk_asset("SEC_DOC", &f_vault)], "seed").unwrap();
    st.conn().execute(
        "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms) VALUES ('PUB_DOC', 'body', 0, 'NebulaProtocol 架构设计说明', ?1)",
        rusqlite::params![now],
    ).unwrap();
    st.conn().execute(
        "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms) VALUES ('SEC_DOC', 'body', 0, 'NebulaProtocol 机密方案', ?1)",
        rusqlite::params![now],
    ).unwrap();
    st.conn().execute(
        "INSERT INTO asset_ocr (asset_id, text, lang, updated_at_ms) VALUES ('PUB_OCR', 'NebulaProtocol OCR 字幕设计', 'zh', ?1)",
        rusqlite::params![now],
    ).unwrap();
    // Create one public smart folder and one vault-referencing smart folder
    st.conn().execute(
        "INSERT INTO smart_folders (id, name, icon, icon_color, conditions_json, sort_order, updated_at_ms)
         VALUES ('SF_PUB', 'PublicSF', '', '', ?1, 0, ?2)",
        rusqlite::params![json!([{"rules": [{"property": "folder", "method": "equal", "value": &f_pub}]}]).to_string(), now],
    ).unwrap();
    st.conn().execute(
        "INSERT INTO smart_folders (id, name, icon, icon_color, conditions_json, sort_order, updated_at_ms)
         VALUES ('SF_VAULT', 'SecretSF', '', '', ?1, 1, ?2)",
        rusqlite::params![json!([{"rules": [{"property": "folder", "method": "equal", "value": &f_vault}]}]).to_string(), now],
    ).unwrap();
    st.ensure_fts_index().unwrap();
    assert!(st.has_fts_index());
    drop(st);

    let mut sess = Session::new(lib_dir.clone(), None, None, false, false, None, None);
    // Inject synthetic corrupt entries (one for hidden SEC_DOC, one for visible PUB_DOC)
    let _ = sess.lib_mut().unwrap();
    if let Some(lib) = sess.lib.as_mut().and_then(std::sync::Arc::get_mut) {
        lib.corrupt.push("SEC_DOC.info/metadata.json: broken".into());
        lib.corrupt.push("PUB_DOC.info/metadata.json: warning".into());
    }
    let info = call_tool(&mut sess, "library_info", &Map::new()).unwrap();
    let sf_ids: Vec<&str> = info["smartFolders"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|s| s["id"].as_str())
        .collect();
    assert!(sf_ids.contains(&"SF_PUB"), "{info}");
    assert!(!sf_ids.contains(&"SF_VAULT"), "vault smartFolder leaked: {info}");
    let corrupt_list: Vec<&str> = info["corrupt"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|s| s.as_str())
        .collect();
    assert!(corrupt_list.iter().any(|c| c.contains("PUB_DOC")), "{info}");
    assert!(!corrupt_list.iter().any(|c| c.contains("SEC_DOC")), "vault corrupt leaked: {info}");

    // 3. FTS5-backed text_search (>=3 char term) finds PUB_DOC & PUB_OCR, hides SEC_DOC
    let fts_res = call_tool(
        &mut sess,
        "text_search",
        json!({"q": "NebulaProtocol", "limit": 20}).as_object().unwrap(),
    )
    .unwrap();
    let hit_ids: std::collections::HashSet<&str> = fts_res["matches"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|h| h["id"].as_str())
        .collect();
    assert_eq!(hit_ids, std::collections::HashSet::from(["PUB_DOC", "PUB_OCR"]), "{fts_res}");

    // 4. Short 2-char CJK fallback (`设计`) still finds BOTH PUB_DOC & PUB_OCR via fallback!
    let short_res = call_tool(
        &mut sess,
        "text_search",
        json!({"q": "设计", "limit": 20}).as_object().unwrap(),
    )
    .unwrap();
    let short_ids: std::collections::HashSet<&str> = short_res["matches"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|h| h["id"].as_str())
        .collect();
    assert_eq!(short_ids, std::collections::HashSet::from(["PUB_DOC", "PUB_OCR"]), "{short_res}");

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_toolset_tiers_and_cli_allow_root_parsing() {
    assert_eq!(Toolset::parse("core").unwrap(), Toolset::Core);
    assert_eq!(Toolset::parse("CURATE").unwrap(), Toolset::Curate);
    assert_eq!(Toolset::parse("Full").unwrap(), Toolset::Full);
    assert!(Toolset::parse("bogus").is_err());

    let core_ro = trove_mcp::build_tools_for_toolset(false, Toolset::Core);
    let curate_ro = trove_mcp::build_tools_for_toolset(false, Toolset::Curate);
    let full_ro = trove_mcp::build_tools_for_toolset(false, Toolset::Full);
    assert_eq!(core_ro.len(), 13, "core RO count");
    assert_eq!(curate_ro.len(), 32, "curate RO count");
    assert_eq!(full_ro.len(), 33, "full RO count");
    assert!(core_ro.len() < curate_ro.len() && curate_ro.len() < full_ro.len());

    let core_rw = trove_mcp::build_tools_for_toolset(true, Toolset::Core);
    let curate_rw = trove_mcp::build_tools_for_toolset(true, Toolset::Curate);
    let full_rw = trove_mcp::build_tools_for_toolset(true, Toolset::Full);
    assert_eq!(core_rw.len(), 18, "core RW count");
    assert_eq!(curate_rw.len(), 56, "curate RW count");
    assert_eq!(full_rw.len(), 84, "full RW count");
    assert!(core_rw.len() < curate_rw.len() && curate_rw.len() < full_rw.len());

    // Session `tools/list` honors configured toolset
    let base = temp_base("mcp25_toolset");
    let lib_dir = base.join("Tier.trovelib");
    let _st = trove_store::Store::create_managed(&lib_dir, "Tier").unwrap();
    let mut sess = Session::new(lib_dir.clone(), None, None, false, true, None, None)
        .with_toolset(Toolset::Core);
    let resp = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}),
    )
    .unwrap();
    let list = resp["result"]["tools"].as_array().unwrap();
    assert_eq!(list.len(), 18);
    let names: HashSet<&str> = list.iter().filter_map(|t| t["name"].as_str()).collect();
    assert!(names.contains("export_to_root"));
    assert!(names.contains("import_from_root"));
    assert!(names.contains("collect_url"));
    assert!(names.contains("item_contact_sheet"));
    assert!(names.contains("list_libraries"));
    assert!(names.contains("switch_library"));
    assert!(!names.contains("taggroup_create"));

    // CLI argument validation for --toolset and --allow-root
    assert_eq!(run_mcp_stdio_from_args(&["trove-mcp".into(), "--help".into()]), 0);
    assert_eq!(
        run_mcp_stdio_from_args(&["trove-mcp".into(), "--toolset".into(), "invalid".into()]),
        2
    );
    assert_eq!(
        run_mcp_stdio_from_args(&["trove-mcp".into(), "--toolset".into()]),
        2
    );
    assert_eq!(
        run_mcp_stdio_from_args(&["trove-mcp".into(), "--allow-root".into()]),
        2
    );

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_list_libraries_and_switch_library_with_vault_isolation() {
    let base = temp_base("mcp25_multilib");
    let state_dir = base.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let lib_a = base.join("Alpha.trovelib");
    let lib_b = base.join("Beta.trovelib");
    let img = make_wave_bmp(64, 64, 0, false);

    // Seed LibA
    {
        let mut st_a = trove_store::Store::create_managed(&lib_a, "Alpha").unwrap();
        st_a.create_folders_batch(
            &[
                mk_folder("FA_PUB", None, "AlphaPub", true),
                mk_folder("FA_SEC", None, "AlphaSecret", false),
            ],
            "folders A",
        )
        .unwrap();
        st_a.upsert_assets_batch(
            &[
                mk_asset_rich(&lib_a, "A_PUB", "AlphaPublic", "bmp", &img, vec!["FA_PUB"], vec!["alpha"], 1000, 4, 1, false, None, None, vec![]),
                mk_asset_rich(&lib_a, "A_SEC", "AlphaHidden", "bmp", &img, vec!["FA_SEC"], vec!["secret_a"], 1001, 5, 1, false, None, None, vec![]),
            ],
            "seed A",
        )
        .unwrap();
    }

    // Seed LibB with Private Vault folder
    let lib_b_id: String;
    {
        let mut st_b = trove_store::Store::create_managed(&lib_b, "Beta").unwrap();
        lib_b_id = trove_store::probe_library(&lib_b, Some(&state_dir))
            .library_id
            .unwrap();
        st_b.create_folders_batch(
            &[
                mk_folder("FB_PUB", None, "BetaPub", true),
                mk_folder("FB_VAULT", None, "BetaVault", true),
            ],
            "folders B",
        )
        .unwrap();
        st_b.workflow_mutate_json("vault_folders.set", r#"{"folderIds":["FB_VAULT"]}"#)
            .unwrap();
        st_b.upsert_assets_batch(
            &[
                mk_asset_rich(&lib_b, "B_PUB", "BetaPublic", "bmp", &img, vec!["FB_PUB"], vec!["beta"], 2000, 5, 1, false, None, None, vec![]),
                mk_asset_rich(&lib_b, "B_VAULT", "BetaSecretVault", "bmp", &img, vec!["FB_VAULT"], vec!["vault_b"], 2001, 5, 1, false, None, None, vec![]),
            ],
            "seed B",
        )
        .unwrap();
    }

    let lib_a_id = trove_store::probe_library(&lib_a, Some(&state_dir))
        .library_id
        .unwrap();

    // Write `ingest-runtime.json` pointing to LibB (simulating user switched GUI to Beta)
    // and `recent-libraries.json` containing both Alpha and Beta.
    std::fs::write(
        state_dir.join("ingest-runtime.json"),
        serde_json::to_vec(&json!({
            "pid": 4242,
            "host": "127.0.0.1",
            "port": 8770,
            "libraryPath": lib_b.to_string_lossy(),
            "authRequired": false,
        }))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        state_dir.join("recent-libraries.json"),
        serde_json::to_vec(&json!([
            {"path": lib_a.to_string_lossy(), "name": "Alpha", "itemCount": 2, "lastOpened": 100.0, "isPinned": true, "libraryId": lib_a_id},
            {"path": lib_b.to_string_lossy(), "name": "Beta", "itemCount": 2, "lastOpened": 200.0, "libraryId": lib_b_id},
        ]))
        .unwrap(),
    )
    .unwrap();

    let mut sess = Session::new(
        lib_a.clone(),
        None,
        Some(state_dir.clone()),
        false,
        false,
        None,
        None,
    );

    // 1. `list_libraries` discovers both Alpha (current) and Beta (running in GUI)
    let listed = call_tool(&mut sess, "list_libraries", &Map::new()).unwrap();
    assert_eq!(listed["count"], json!(2));
    assert_eq!(listed["runningGui"]["running"], json!(true));
    assert_eq!(listed["runningGui"]["matchesCurrent"], json!(false));
    let libs = listed["libraries"].as_array().unwrap();
    assert!(libs.iter().any(|l| l["name"] == json!("Alpha") && l["isCurrent"] == json!(true) && l["isPinned"] == json!(true)));
    assert!(libs.iter().any(|l| l["name"] == json!("Beta") && l["isRunningInGui"] == json!(true)));

    // 2. `switch_library(running: true)` switches cleanly to Beta & enforces Beta's Private Vault!
    let sw_b = call_tool(
        &mut sess,
        "switch_library",
        json!({"running": true}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sw_b["switched"], json!(true));
    assert_eq!(sw_b["name"], json!("Beta"));
    assert_eq!(sw_b["matchesRunningGui"], json!(true));
    assert_eq!(sw_b["aliveCount"], json!(1), "vault item in Beta MUST be hidden!");

    let search_b = call_tool(&mut sess, "search_items", &Map::new()).unwrap();
    let ids_b: Vec<&str> = search_b["items"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|i| i["id"].as_str())
        .collect();
    assert_eq!(ids_b, vec!["B_PUB"]);
    assert!(call_tool(&mut sess, "item_get", json!({"id": "B_VAULT"}).as_object().unwrap()).is_err());

    // 3. `switch_library(library_id: lib_a_id)` switches back to Alpha
    let sw_a = call_tool(
        &mut sess,
        "switch_library",
        json!({"library_id": lib_a_id}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sw_a["switched"], json!(true));
    assert_eq!(sw_a["name"], json!("Alpha"));
    assert_eq!(sw_a["aliveCount"], json!(1));

    // 4. Failed switch leaves Alpha intact (transactional guarantee)
    let bad_dir = base.join("not_a_lib");
    std::fs::create_dir_all(&bad_dir).unwrap();
    assert!(call_tool(
        &mut sess,
        "switch_library",
        json!({"path": bad_dir.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());
    let info_still_a = call_tool(&mut sess, "library_info", &Map::new()).unwrap();
    assert_eq!(info_still_a["name"], json!("Alpha"));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_item_contact_sheet_4x4_and_reveal_in_gui_no_mcp_zero_leak() {
    use base64::Engine as _;
    use std::sync::Mutex;

    static REVEALED_URLS: Mutex<Vec<String>> = Mutex::new(Vec::new());
    fn mock_reveal(url: &str) -> Result<(), String> {
        REVEALED_URLS.lock().unwrap().push(url.to_string());
        Ok(())
    }

    let base = temp_base("mcp25_sheet_reveal");
    let lib_dir = base.join("Sheet.trovelib");
    let mut store = trove_store::Store::create_managed(&lib_dir, "Sheet").unwrap();
    store
        .create_folders_batch(
            &[
                mk_folder("F_PUB", None, "Public", true),
                mk_folder("F_SEC", None, "Private", false),
            ],
            "folders",
        )
        .unwrap();

    let mut assets = Vec::new();
    let mut pub_ids = Vec::new();
    for i in 1..=16usize {
        let id = format!("PUB_{i:02}");
        let bmp = make_wave_bmp(48, 36, (i as i16) * 5, i % 2 == 0);
        assets.push(mk_asset_rich(
            &lib_dir,
            &id,
            &format!("Shot_{i:02}"),
            "bmp",
            &bmp,
            vec!["F_PUB"],
            vec!["sheet"],
            1000 + i as i64,
            (i % 5) as i64,
            1,
            false,
            None,
            None,
            vec![],
        ));
        pub_ids.push(id);
    }
    let sec_bmp = make_wave_bmp(48, 36, 0, false);
    assets.push(mk_asset_rich(
        &lib_dir,
        "SEC_01",
        "SecretShot",
        "bmp",
        &sec_bmp,
        vec!["F_SEC"],
        vec!["secret"],
        9999,
        5,
        1,
        false,
        None,
        None,
        vec![],
    ));
    store.upsert_assets_batch(&assets, "seed 16+1").unwrap();
    drop(store);

    let mut sess = Session::new(lib_dir.clone(), None, None, false, false, None, None);
    sess.reveal_hook = Some(mock_reveal);

    // 1. 16-item 4x4 contact sheet (JPEG default)
    let out_jpg = call_tool_ex(
        &mut sess,
        "item_contact_sheet",
        json!({"ids": pub_ids, "cell_size": 96}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(out_jpg.payload["count"], json!(16));
    assert_eq!(out_jpg.payload["columns"], json!(4));
    assert_eq!(out_jpg.payload["rows"], json!(4));
    assert_eq!(out_jpg.images.len(), 1);
    assert_eq!(out_jpg.images[0]["type"], json!("image"));
    let mapping = out_jpg.payload["mapping"].as_array().unwrap();
    assert_eq!(mapping.len(), 16);
    assert_eq!(mapping[0]["label"], json!("#1"));
    assert_eq!(mapping[0]["id"], json!("PUB_01"));
    assert_eq!(mapping[0]["hasImage"], json!(true));
    assert_eq!(mapping[15]["label"], json!("#16"));
    assert_eq!(mapping[15]["id"], json!("PUB_16"));
    let raw_jpg = base64::engine::general_purpose::STANDARD
        .decode(out_jpg.images[0]["data"].as_str().unwrap())
        .unwrap();
    #[cfg(target_os = "macos")]
    {
        assert_eq!(out_jpg.images[0]["mimeType"], json!("image/jpeg"));
        assert!(raw_jpg.starts_with(&[0xFF, 0xD8, 0xFF]), "valid JPEG magic");
    }

    // 2. PNG contact sheet for 3 items (2x2 grid)
    let out_png = call_tool_ex(
        &mut sess,
        "item_contact_sheet",
        json!({"ids": ["PUB_01", "PUB_02", "PUB_03"], "format": "png", "cell_size": 80})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(out_png.payload["columns"], json!(2));
    assert_eq!(out_png.payload["rows"], json!(2));
    #[cfg(target_os = "macos")]
    {
        assert_eq!(out_png.images[0]["mimeType"], json!("image/png"));
        let raw_png = base64::engine::general_purpose::STANDARD
            .decode(out_png.images[0]["data"].as_str().unwrap())
            .unwrap();
        assert!(raw_png.starts_with(b"\x89PNG\r\n\x1a\n"), "valid PNG magic");
    }

    // 3. Reject 0 items and 17 items
    assert!(call_tool_ex(&mut sess, "item_contact_sheet", json!({"ids": []}).as_object().unwrap()).is_err());
    let mut too_many = pub_ids.clone();
    too_many.push("EXTRA_17".into());
    assert!(call_tool_ex(&mut sess, "item_contact_sheet", json!({"ids": too_many}).as_object().unwrap()).is_err());

    // 4. NO_MCP zero-oracle guard on contact sheet
    let err_sec = call_tool_ex(
        &mut sess,
        "item_contact_sheet",
        json!({"ids": ["PUB_01", "SEC_01"]}).as_object().unwrap(),
    )
    .unwrap_err();
    let err_miss = call_tool_ex(
        &mut sess,
        "item_contact_sheet",
        json!({"ids": ["PUB_01", "NO_SUCH_ID"]}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(err_sec.replace("SEC_01", "X"), err_miss.replace("NO_SUCH_ID", "X"));

    // 5. `item_reveal_in_gui`: visible item launches `trove://item/PUB_01`, NO_MCP is blocked BEFORE launch!
    REVEALED_URLS.lock().unwrap().clear();
    let rev_dry = call_tool(
        &mut sess,
        "item_reveal_in_gui",
        json!({"id": "PUB_01", "dry_run": true}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(rev_dry["url"], json!("trove://item/PUB_01"));
    assert_eq!(rev_dry["revealed"], json!(false));
    assert!(REVEALED_URLS.lock().unwrap().is_empty());

    let rev_ok = call_tool(
        &mut sess,
        "item_reveal_in_gui",
        json!({"id": "PUB_01"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(rev_ok["revealed"], json!(true));
    assert_eq!(rev_ok["url"], json!("trove://item/PUB_01"));
    assert_eq!(REVEALED_URLS.lock().unwrap().as_slice(), &["trove://item/PUB_01"]);

    let rev_sec_err = call_tool(
        &mut sess,
        "item_reveal_in_gui",
        json!({"id": "SEC_01"}).as_object().unwrap(),
    )
    .unwrap_err();
    let rev_miss_err = call_tool(
        &mut sess,
        "item_reveal_in_gui",
        json!({"id": "NO_SUCH_ID"}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(rev_sec_err.replace("SEC_01", "X"), rev_miss_err.replace("NO_SUCH_ID", "X"));
    assert_eq!(
        REVEALED_URLS.lock().unwrap().len(),
        1,
        "NO_MCP reveal MUST NOT invoke launcher"
    );

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_roots_export_import_security_symlink_escape_cloud_evicted_and_exec_blacklist() {
    use std::os::unix::fs::symlink;

    let base = temp_base("mcp25_roots_sec");
    let state_dir = base.join("state");
    let lib_dir = base.join("Work.trovelib");
    let other_lib = base.join("Other.trovelib");
    let root_ok = base.join("allowed_root");
    let outside_dir = base.join("outside_secret");
    std::fs::create_dir_all(&state_dir).unwrap();
    std::fs::create_dir_all(&other_lib).unwrap();
    std::fs::create_dir_all(&root_ok).unwrap();
    std::fs::create_dir_all(&outside_dir).unwrap();

    let bmp = make_wave_bmp(64, 48, 10, false);
    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "Work").unwrap();
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", None, "Public", true),
                    mk_folder("F_SEC", None, "Hidden", false),
                ],
                "folders",
            )
            .unwrap();
        // Also seed a cloud-evicted `.icloud` placeholder asset
        let ev_rel = trove_store::managed_media_rel_path("PUB_CLOUD", "CloudPhoto", "png");
        let ev_dst = lib_dir.join("media").join(&ev_rel);
        std::fs::create_dir_all(ev_dst.parent().unwrap()).unwrap();
        let ev_placeholder = ev_dst
            .parent()
            .unwrap()
            .join(format!(".{}.icloud", ev_dst.file_name().unwrap().to_string_lossy()));
        std::fs::write(&ev_placeholder, b"bplist00").unwrap();
        let ev_asset = trove_store::AssetUpsert {
            folder_ids: vec!["F_PUB".into()],
            ..test_helpers::base_asset_upsert(test_helpers::base_asset_row(
                "PUB_CLOUD",
                "CloudPhoto",
                "png",
                ev_rel,
            ))
        };

        store
            .upsert_assets_batch(
                &[
                    mk_asset_rich(&lib_dir, "PUB_IMG", "HeroFrame", "bmp", &bmp, vec!["F_PUB"], vec!["hero"], 1000, 5, 1, false, None, None, vec![]),
                    mk_asset_rich(&lib_dir, "SEC_IMG", "SecretFrame", "bmp", &bmp, vec!["F_SEC"], vec!["secret"], 1001, 5, 1, false, None, None, vec![]),
                    ev_asset,
                ],
                "seed",
            )
            .unwrap();
    }

    // Read-only session rejects export_to_root / import_from_root
    let mut ro_sess = Session::new(lib_dir.clone(), None, Some(state_dir.clone()), false, false, None, None)
        .with_allow_roots(vec![root_ok.clone()]);
    assert!(call_tool(
        &mut ro_sess,
        "export_to_root",
        json!({"ids": ["PUB_IMG"], "out_dir": root_ok.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());

    // Writable session with NO roots configured MUST fail closed!
    let mut no_root_sess = Session::new(lib_dir.clone(), None, Some(state_dir.clone()), false, true, None, None);
    let err_noroot = call_tool(
        &mut no_root_sess,
        "export_to_root",
        json!({"ids": ["PUB_IMG"], "out_dir": root_ok.to_string_lossy()}).as_object().unwrap(),
    )
    .unwrap_err();
    assert!(err_noroot.contains("根目录") || err_noroot.contains("roots"), "{err_noroot}");

    // Writable session with `root_ok` whitelisted
    let mut sess = Session::new(lib_dir.clone(), None, Some(state_dir.clone()), false, true, None, None)
        .with_allow_roots(vec![root_ok.clone()]);

    // 1. Out-of-root, traversal, library interior, `.trovelib`, STATE_DIR, `/etc` all BLOCKED
    for bad_dir in [
        outside_dir.clone(),
        lib_dir.clone(),
        lib_dir.join("media"),
        other_lib.clone(),
        state_dir.clone(),
        PathBuf::from("/etc"),
    ] {
        assert!(
            call_tool(
                &mut sess,
                "export_to_root",
                json!({"ids": ["PUB_IMG"], "out_dir": bad_dir.to_string_lossy()}).as_object().unwrap(),
            )
            .is_err(),
            "MUST reject export to {}",
            bad_dir.display()
        );
    }
    assert!(call_tool(
        &mut sess,
        "export_to_root",
        json!({"ids": ["PUB_IMG"], "root": root_ok.to_string_lossy(), "sub_dir": "../outside_secret"})
            .as_object()
            .unwrap(),
    )
    .is_err());

    // 2. Symlink directory escape & dangling symlink escape BLOCKED
    let sym_dir = root_ok.join("escape_dir");
    symlink(&outside_dir, &sym_dir).unwrap();
    assert!(
        call_tool(
            &mut sess,
            "export_to_root",
            json!({"ids": ["PUB_IMG"], "out_dir": sym_dir.to_string_lossy(), "dry_run": false})
                .as_object()
                .unwrap(),
        )
        .is_err(),
        "symlink dir escape MUST fail"
    );
    let dangling_dir = root_ok.join("dangling_escape");
    symlink(outside_dir.join("brand_new_subdir"), &dangling_dir).unwrap();
    assert!(
        call_tool(
            &mut sess,
            "export_to_root",
            json!({"ids": ["PUB_IMG"], "out_dir": dangling_dir.to_string_lossy(), "dry_run": false})
                .as_object()
                .unwrap(),
        )
        .is_err(),
        "dangling symlink escape MUST fail"
    );

    // 3. NO_MCP item export BLOCKED with zero existence oracle
    let err_sec = call_tool(
        &mut sess,
        "export_to_root",
        json!({"ids": ["SEC_IMG"], "out_dir": root_ok.to_string_lossy()}).as_object().unwrap(),
    )
    .unwrap_err();
    let err_miss = call_tool(
        &mut sess,
        "export_to_root",
        json!({"ids": ["NONEXISTENT"], "out_dir": root_ok.to_string_lossy()}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(err_sec.replace("SEC_IMG", "X"), err_miss.replace("NONEXISTENT", "X"));

    // 4. Cloud-evicted source detected on dry_run preflight
    let cloud_dry = call_tool(
        &mut sess,
        "export_to_root",
        json!({"ids": ["PUB_CLOUD"], "out_dir": root_ok.to_string_lossy()}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(cloud_dry["dry_run"], json!(true));
    assert_eq!(cloud_dry["datalessCount"], json!(1));

    // 5. Default `dry_run=true` does NOT create `sub_dir`, then `dry_run=false` writes transcoded PNG!
    let sub_target = root_ok.join("deliverables");
    let exp_dry = call_tool(
        &mut sess,
        "export_to_root",
        json!({
            "ids": ["PUB_IMG"],
            "root": root_ok.to_string_lossy(),
            "sub_dir": "deliverables",
            "format": "png",
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(exp_dry["dry_run"], json!(true));
    assert_eq!(exp_dry["willCreateDir"], json!(true));
    assert!(!sub_target.exists(), "dry_run=true MUST NOT create directory");

    let exp_real = call_tool(
        &mut sess,
        "export_to_root",
        json!({
            "ids": ["PUB_IMG"],
            "root": root_ok.to_string_lossy(),
            "sub_dir": "deliverables",
            "format": "png",
            "dry_run": false,
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(exp_real["dry_run"], json!(false));
    assert_eq!(exp_real["exported"], json!(1));
    let out_files = exp_real["files"].as_array().unwrap();
    assert_eq!(out_files.len(), 1);
    let exported_path = PathBuf::from(out_files[0].as_str().unwrap());
    assert!(exported_path.is_file());
    #[cfg(target_os = "macos")]
    {
        let bytes = std::fs::read(&exported_path).unwrap();
        assert!(bytes.starts_with(b"\x89PNG\r\n\x1a\n"), "exported file should be valid PNG");
    }

    // 6. `import_from_root` security guards: symlink escape, executables, disguised magic, cloud evicted, NO_MCP folder
    let outside_img = outside_dir.join("secret_host.bmp");
    std::fs::write(&outside_img, &bmp).unwrap();
    let sym_file = root_ok.join("escape_file.bmp");
    symlink(&outside_img, &sym_file).unwrap();
    assert!(call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": sym_file.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());

    let sh_file = root_ok.join("runme.sh");
    std::fs::write(&sh_file, b"#!/bin/sh\necho pwn\n").unwrap();
    assert!(call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": sh_file.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());

    // Disguised ELF / Mach-O / shebang with `.png` extension MUST be rejected!
    let fake_elf = root_ok.join("disguised_elf.png");
    std::fs::write(&fake_elf, b"\x7FELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00").unwrap();
    assert!(call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": fake_elf.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());

    let fake_macho = root_ok.join("disguised_macho.png");
    std::fs::write(&fake_macho, &[0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).unwrap();
    assert!(call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": fake_macho.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());

    // Cloud-evicted `.icloud` placeholder rejected
    let icloud_ph = root_ok.join(".remote_shot.png.icloud");
    std::fs::write(&icloud_ph, b"bplist00").unwrap();
    assert!(call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": icloud_ph.to_string_lossy()}).as_object().unwrap(),
    )
    .is_err());

    // Legitimate image inside root_ok
    let good_in = root_ok.join("fresh_render.bmp");
    std::fs::write(&good_in, &bmp).unwrap();

    // Target hidden `NO_MCP` folder rejected with zero oracle
    assert!(call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": good_in.to_string_lossy(), "folder_id": "F_SEC"}).as_object().unwrap(),
    )
    .is_err());

    // Default dry_run=true previews without writing
    let imp_dry = call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": good_in.to_string_lossy(), "folder_id": "F_PUB", "tags": ["from_root"]})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(imp_dry["dry_run"], json!(true));
    assert_eq!(imp_dry["acceptedCount"], json!(1));

    // Real import (`dry_run=false`) imports cleanly and preserves host source file!
    let imp_real = call_tool(
        &mut sess,
        "import_from_root",
        json!({
            "path": good_in.to_string_lossy(),
            "folder_id": "F_PUB",
            "tags": ["from_root"],
            "dry_run": false,
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(imp_real["dry_run"], json!(false));
    assert_eq!(imp_real["imported"], json!(1));
    assert!(good_in.is_file(), "import_from_root MUST NOT move/delete host workspace file");

    let searched = call_tool(
        &mut sess,
        "search_items",
        json!({"tag": "from_root"}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(searched["total"], json!(1));

    // Directory scan skips symlink escape & executable files into `rejected`, only accepts valid media
    let scan_dry = call_tool(
        &mut sess,
        "import_from_root",
        json!({"path": root_ok.to_string_lossy()}).as_object().unwrap(),
    )
    .unwrap();
    assert!(scan_dry["rejectedCount"].as_u64().unwrap() >= 4, "expected rejected symlink/exec/cloud entries: {scan_dry}");
    assert_eq!(scan_dry["acceptedCount"], json!(1));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_stdio_dynamic_roots_list_and_list_changed_refresh() {
    let base = temp_base("mcp25_stdio_roots");
    let state_dir = base.join("state");
    let lib_dir = base.join("StdioRoots.trovelib");
    let root_a = base.join("root_a");
    let root_b = base.join("root_b");
    std::fs::create_dir_all(&state_dir).unwrap();
    std::fs::create_dir_all(&root_a).unwrap();
    std::fs::create_dir_all(&root_b).unwrap();

    let bmp = make_wave_bmp(32, 32, 0, false);
    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "StdioRoots").unwrap();
        store
            .upsert_assets_batch(
                &[mk_asset_rich(&lib_dir, "ITEM_1", "Frame", "bmp", &bmp, vec![], vec![], 1000, 0, 0, false, None, None, vec![])],
                "seed",
            )
            .unwrap();
    }

    let uri_a = format!("file://{}", root_a.to_string_lossy());
    let uri_b = format!("file://{}", root_b.to_string_lossy());

    // Script a full bidirectional stdio conversation:
    // 1. initialize (with capabilities.roots.listChanged = true) + notifications/initialized
    // 2. client answers server's `roots/list` ("trove-roots-1") with [root_a]
    // 3. export_to_root(root_a) -> OK; export_to_root(root_b) -> ERROR
    // 4. notifications/roots/list_changed -> client answers server's `roots/list` ("trove-roots-2") with [root_b]
    // 5. export_to_root(root_a) -> ERROR (revoked!); export_to_root(root_b) -> OK!
    let transcript = [
        json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{"listChanged":true}}}}),
        json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
        json!({"jsonrpc":"2.0","id":"trove-roots-1","result":{"roots":[{"uri":uri_a,"name":"RootA"}]}}),
        json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"export_to_root","arguments":{"ids":["ITEM_1"],"out_dir":root_a.to_string_lossy()}}}),
        json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"export_to_root","arguments":{"ids":["ITEM_1"],"out_dir":root_b.to_string_lossy()}}}),
        json!({"jsonrpc":"2.0","method":"notifications/roots/list_changed"}),
        json!({"jsonrpc":"2.0","id":"trove-roots-2","result":{"roots":[{"uri":uri_b,"name":"RootB"}]}}),
        json!({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"export_to_root","arguments":{"ids":["ITEM_1"],"out_dir":root_a.to_string_lossy()}}}),
        json!({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"export_to_root","arguments":{"ids":["ITEM_1"],"out_dir":root_b.to_string_lossy()}}}),
    ]
    .iter()
    .map(|v| serde_json::to_string(v).unwrap())
    .collect::<Vec<_>>()
    .join("\n")
        + "\n";

    let mut sess = Session::new(lib_dir.clone(), None, Some(state_dir), false, true, None, None);
    let mut out_buf: Vec<u8> = Vec::new();
    run_mcp_stdio_io(&mut sess, Cursor::new(transcript.as_bytes()), &mut out_buf);

    let out_str = String::from_utf8(out_buf).unwrap();
    let msgs: Vec<Value> = out_str
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();

    // Server MUST have emitted both `roots/list` requests!
    let roots_reqs: Vec<&Value> = msgs
        .iter()
        .filter(|m| m.get("method").and_then(|v| v.as_str()) == Some("roots/list"))
        .collect();
    assert_eq!(roots_reqs.len(), 2, "expected 2 server->client roots/list requests: {msgs:?}");

    let by_id = |id: i64| -> &Value {
        msgs.iter()
            .find(|m| m.get("id").and_then(|v| v.as_i64()) == Some(id))
            .unwrap()
    };
    assert_eq!(by_id(2)["result"]["isError"], json!(false), "root_a allowed initially");
    assert_eq!(by_id(3)["result"]["isError"], json!(true), "root_b denied initially");
    assert_eq!(by_id(4)["result"]["isError"], json!(true), "root_a MUST be revoked after list_changed");
    assert_eq!(by_id(5)["result"]["isError"], json!(false), "root_b allowed after list_changed");

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_collect_url_ssrf_184ext_no_mcp_and_loopback_bridge() {
    let base = temp_base("mcp25_collect_url");
    let state_dir = base.join("state");
    let lib_dir = base.join("Collect.trovelib");
    let other_lib = base.join("Other.trovelib");
    std::fs::create_dir_all(&state_dir).unwrap();

    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "Collect").unwrap();
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", None, "Public", true),
                    mk_folder("F_SEC", None, "Hidden", false),
                ],
                "folders",
            )
            .unwrap();
        let _other = trove_store::Store::create_managed(&other_lib, "Other").unwrap();
    }

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        true,
        None,
        None,
    );

    // 1. Reject non-http(s), credentials, SSRF private/loopback/metadata/IPv6/NAT64, executables, unknown ext
    for bad_url in [
        "file:///etc/passwd",
        "ftp://example.com/a.png",
        "javascript:alert(1)",
        "data:image/png;base64,AAAA",
        "https://user:pass@example.com/a.png",
        "http://127.0.0.1/a.png",
        "http://localhost:8080/a.png",
        "http://169.254.169.254/latest/meta-data",
        "http://10.0.0.1/a.png",
        "http://192.168.1.1/a.png",
        "http://172.16.0.5/a.png",
        "http://[::1]/a.png",
        "http://[::ffff:127.0.0.1]/a.png",
        "http://[64:ff9b::10.0.0.1]/a.png",
        "https://example.com/payload.sh",
        "https://example.com/installer.dmg",
        "https://example.com/img?format=exe",
        "https://example.com/bad.xyzunknown",
    ] {
        assert!(
            call_tool(
                &mut sess,
                "collect_url",
                json!({"url": bad_url}).as_object().unwrap(),
            )
            .is_err(),
            "collect_url MUST reject {bad_url}"
        );
    }

    // 2. Reject hidden NO_MCP target folder
    assert!(call_tool(
        &mut sess,
        "collect_url",
        json!({"url": "https://example.com/art.png", "folder_id": "F_SEC"})
            .as_object()
            .unwrap(),
    )
    .is_err());

    // 3. Accept 184-ext creative URLs & extensionless CDN URLs in dry_run=true preview
    let dry = call_tool(
        &mut sess,
        "collect_url",
        json!({
            "urls": [
                "https://images.unsplash.com/photo-123456?w=1080",
                "https://cdn.example.com/model.glb",
                "https://cdn.example.com/poster.webp",
            ],
            "folder_id": "F_PUB",
            "tags": ["ref"],
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(dry["dry_run"], json!(true));
    assert_eq!(dry["itemCount"], json!(3));

    // 4. `dry_run=false` with no running GUI -> structured `gui_not_running`
    let no_gui = call_tool(
        &mut sess,
        "collect_url",
        json!({"url": "https://93.184.216.34/pic.png", "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(no_gui["ok"], json!(false));
    assert_eq!(no_gui["code"], json!("gui_not_running"));

    // 5. `dry_run=false` with GUI running a DIFFERENT library -> structured `library_mismatch`
    std::fs::write(
        state_dir.join("ingest-runtime.json"),
        serde_json::to_vec(&json!({
            "pid": 1111,
            "host": "127.0.0.1",
            "port": 1,
            "libraryPath": other_lib.to_string_lossy(),
            "authRequired": false,
        }))
        .unwrap(),
    )
    .unwrap();
    let mismatch = call_tool(
        &mut sess,
        "collect_url",
        json!({"url": "https://93.184.216.34/pic.png", "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(mismatch["ok"], json!(false));
    assert_eq!(mismatch["code"], json!("library_mismatch"));

    // 6. `dry_run=false` with mock loopback `/api/collect` matching library + X-Trove-Token -> succeeds!
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::fs::write(
        state_dir.join("ingest-runtime.json"),
        serde_json::to_vec(&json!({
            "pid": 2222,
            "host": "127.0.0.1",
            "port": port,
            "libraryPath": lib_dir.to_string_lossy(),
            "authRequired": true,
            "token": "tok_collect_123",
        }))
        .unwrap(),
    )
    .unwrap();

    let srv = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0u8; 4096];
        let n = stream.read(&mut buf).unwrap();
        let req_str = String::from_utf8_lossy(&buf[..n]).into_owned();
        assert!(req_str.starts_with("POST /api/collect HTTP/1.1"));
        assert!(req_str.contains("X-Trove-Token: tok_collect_123"));
        assert!(req_str.contains("https://93.184.216.34/pic.png"));
        let resp_body = r#"{"status":"ok","data":{"imported":1,"ids":["COL_01"],"skipped":[],"enlarged":0,"matched":0}}"#;
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
            resp_body.len()
        );
        stream.write_all(resp.as_bytes()).unwrap();
    });

    let ok_res = call_tool(
        &mut sess,
        "collect_url",
        json!({
            "url": "https://93.184.216.34/pic.png",
            "folder_id": "F_PUB",
            "tags": ["web"],
            "dry_run": false,
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    srv.join().unwrap();
    assert_eq!(ok_res["ok"], json!(true));
    assert_eq!(ok_res["imported"], json!(1));
    assert_eq!(ok_res["ids"], json!(["COL_01"]));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_moodboard_update_stack_update_dissolve_and_video_bookmarks_with_no_mcp() {
    let base = temp_base("mcp25_workflows");
    let lib_dir = base.join("Workflow25.trovelib");
    let bmp = make_wave_bmp(48, 48, 0, false);

    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "Workflow25").unwrap();
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", None, "Public", true),
                    mk_folder("F_SEC", None, "Secret", false),
                ],
                "folders",
            )
            .unwrap();
        store
            .upsert_assets_batch(
                &[
                    mk_asset_rich(&lib_dir, "P1", "Clip1", "bmp", &bmp, vec!["F_PUB"], vec![], 1000, 4, 1, false, None, None, vec![]),
                    mk_asset_rich(&lib_dir, "P2", "Clip2", "bmp", &bmp, vec!["F_PUB"], vec![], 1001, 5, 1, false, None, None, vec![]),
                    mk_asset_rich(&lib_dir, "P3", "Clip3", "bmp", &bmp, vec!["F_PUB"], vec![], 1002, 3, 0, false, None, None, vec![]),
                    mk_asset_rich(&lib_dir, "S1", "Sec1", "bmp", &bmp, vec!["F_SEC"], vec![], 1003, 5, 1, false, None, None, vec![]),
                    mk_asset_rich(&lib_dir, "S2", "Sec2", "bmp", &bmp, vec!["F_SEC"], vec![], 1004, 5, 1, false, None, None, vec![]),
                ],
                "seed",
            )
            .unwrap();

        // Seed a moodboard that contains BOTH a visible node (P1) and a hidden NO_MCP node (S1)!
        store
            .mutate_workflow(
                &trove_store::WorkflowMutation::UpsertMoodboard(trove_store::MoodboardRow {
                    id: "mb_mixed".into(),
                    name: "Initial Board".into(),
                    canvas_state_json: None,
                    updated_at_ms: 1000,
                    nodes: vec![
                        trove_store::MoodboardNodeRow {
                            id: "n_p1".into(),
                            board_id: "mb_mixed".into(),
                            asset_id: "P1".into(),
                            x: 0.0,
                            y: 0.0,
                            w: 200.0,
                            h: 200.0,
                            z_index: 0,
                            note: String::new(),
                            rotation: 0.0,
                            locked: false,
                            kind: "asset".into(),
                            meta_json: None,
                        },
                        trove_store::MoodboardNodeRow {
                            id: "n_s1".into(),
                            board_id: "mb_mixed".into(),
                            asset_id: "S1".into(),
                            x: 300.0,
                            y: 0.0,
                            w: 200.0,
                            h: 200.0,
                            z_index: 1,
                            note: "top-secret".into(),
                            rotation: 0.0,
                            locked: false,
                            kind: "asset".into(),
                            meta_json: None,
                        },
                    ],
                }),
                "seed mixed moodboard",
            )
            .unwrap();

        // Seed a hidden-only stack and a mixed stack directly in store
        store
            .mutate_workflow(
                &trove_store::WorkflowMutation::UpsertStack(trove_store::StackRow {
                    id: "stk_sec_only".into(),
                    name: "SecretStack".into(),
                    lead_asset_id: "S1".into(),
                    created_at_ms: 1000,
                    member_ids: vec!["S1".into(), "S2".into()],
                }),
                "seed secret stack",
            )
            .unwrap();
        store
            .mutate_workflow(
                &trove_store::WorkflowMutation::UpsertStack(trove_store::StackRow {
                    id: "stk_mixed".into(),
                    name: "MixedStack".into(),
                    lead_asset_id: "P1".into(),
                    created_at_ms: 1001,
                    member_ids: vec!["P1".into(), "S1".into()],
                }),
                "seed mixed stack",
            )
            .unwrap();
    }

    let mut sess = Session::new(lib_dir.clone(), None, None, false, true, None, None);

    // 1. `moodboard_update`: add P2, rename board, attempt removing hidden node ID -> hidden node MUST remain untouched in SQLite!
    let mb_dry = call_tool(
        &mut sess,
        "moodboard_update",
        json!({"id": "mb_mixed", "name": "Curated Board", "add_item_ids": ["P2"], "remove_node_ids": ["n_s1"]})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(mb_dry["dry_run"], json!(true));
    assert_eq!(mb_dry["visibleNodeCount"], json!(2));
    assert_eq!(mb_dry["removedCount"], json!(0), "hidden node n_s1 MUST NOT be removed");

    // Trying to add or remove a NO_MCP item ID fails closed
    assert!(call_tool(
        &mut sess,
        "moodboard_update",
        json!({"id": "mb_mixed", "add_item_ids": ["S1"]}).as_object().unwrap(),
    )
    .is_err());

    let mb_ok = call_tool(
        &mut sess,
        "moodboard_update",
        json!({"id": "mb_mixed", "name": "Curated Board", "add_item_ids": ["P2"], "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(mb_ok["dry_run"], json!(false));
    assert_eq!(mb_ok["name"], json!("Curated Board"));
    assert_eq!(mb_ok["visibleNodeCount"], json!(2));

    // Verify in SQLite that hidden node `n_s1` was preserved untouched while `P2` was added!
    {
        let lib = sess.lib_mut().unwrap();
        let mtx = lib.store.as_ref().unwrap();
        let store = mtx.lock().unwrap();
        let cnt: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM moodboard_nodes WHERE board_id = 'mb_mixed'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(cnt, 3, "2 visible + 1 preserved hidden node");
        let sec_exists: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM moodboard_nodes WHERE id = 'n_s1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(sec_exists, 1);
    }

    // 2. `stack_create` -> `stack_update` -> `stack_dissolve` + NO_MCP isolation
    let sc = call_tool(
        &mut sess,
        "stack_create",
        json!({"ids": ["P1", "P2"], "name": "Shots", "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    let sid = sc["id"].as_str().unwrap().to_string();

    let su_dry = call_tool(
        &mut sess,
        "stack_update",
        json!({"id": sid, "name": "Hero Shots", "add_ids": ["P3"], "lead_id": "P3"})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(su_dry["dry_run"], json!(true));
    assert_eq!(su_dry["memberCount"], json!(3));

    let su_ok = call_tool(
        &mut sess,
        "stack_update",
        json!({"id": sid, "name": "Hero Shots", "add_ids": ["P3"], "lead_id": "P3", "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(su_ok["dry_run"], json!(false));
    assert_eq!(su_ok["leadId"], json!("P3"));
    assert_eq!(su_ok["memberCount"], json!(3));

    // Reject reducing below 2 members
    assert!(call_tool(
        &mut sess,
        "stack_update",
        json!({"id": sid, "ids": ["P1"], "dry_run": false}).as_object().unwrap(),
    )
    .is_err());

    // Hidden-only stack -> zero-oracle not found; mixed stack -> privacy refusal!
    let err_sec_stk = call_tool(
        &mut sess,
        "stack_dissolve",
        json!({"id": "stk_sec_only", "dry_run": false}).as_object().unwrap(),
    )
    .unwrap_err();
    let err_miss_stk = call_tool(
        &mut sess,
        "stack_dissolve",
        json!({"id": "stk_nonexistent", "dry_run": false}).as_object().unwrap(),
    )
    .unwrap_err();
    assert_eq!(
        err_sec_stk.replace("stk_sec_only", "X"),
        err_miss_stk.replace("stk_nonexistent", "X")
    );
    assert!(call_tool(
        &mut sess,
        "stack_update",
        json!({"id": "stk_mixed", "name": "Hack", "dry_run": false}).as_object().unwrap(),
    )
    .is_err());
    assert!(call_tool(
        &mut sess,
        "stack_dissolve",
        json!({"id": "stk_mixed", "dry_run": false}).as_object().unwrap(),
    )
    .is_err());

    // Dissolve public stack cleanly
    let sd_ok = call_tool(
        &mut sess,
        "stack_dissolve",
        json!({"id": sid, "dry_run": false}).as_object().unwrap(),
    )
    .unwrap();
    assert_eq!(sd_ok["dissolved"], json!(true));
    assert!(call_tool(
        &mut sess,
        "stack_dissolve",
        json!({"id": sid}).as_object().unwrap(),
    )
    .is_err());

    // 3. `video_bookmarks_get` & `video_bookmarks_mutate` (add, sort, remove, clear + NO_MCP)
    let bm0 = call_tool(&mut sess, "video_bookmarks_get", json!({"id": "P1"}).as_object().unwrap()).unwrap();
    assert_eq!(bm0["count"], json!(0));

    let bm_dry = call_tool(
        &mut sess,
        "video_bookmarks_mutate",
        json!({
            "id": "P1",
            "mode": "add",
            "bookmarks": [
                {"id": "b2", "ts": 42.5, "endTs": 55.0, "label": "Climax", "note": "Great cut", "color": "rose"},
                {"id": "b1", "ts": 10.0, "label": "Intro", "color": "teal"},
            ]
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(bm_dry["dry_run"], json!(true));
    assert_eq!(bm_dry["nextCount"], json!(2));

    let bm_add = call_tool(
        &mut sess,
        "video_bookmarks_mutate",
        json!({
            "id": "P1",
            "mode": "add",
            "bookmarks": [
                {"id": "b2", "ts": 42.5, "endTs": 55.0, "label": "Climax", "note": "Great cut", "color": "rose"},
                {"id": "b1", "ts": 10.0, "label": "Intro", "color": "teal"},
            ],
            "dry_run": false,
        })
        .as_object()
        .unwrap(),
    )
    .unwrap();
    assert_eq!(bm_add["count"], json!(2));
    assert_eq!(bm_add["bookmarks"][0]["id"], json!("b1"), "sorted by timestampSeconds");
    assert_eq!(bm_add["bookmarks"][1]["endTs"], json!(55.0));

    let bm_get = call_tool(&mut sess, "video_bookmarks_get", json!({"id": "P1"}).as_object().unwrap()).unwrap();
    assert_eq!(bm_get["count"], json!(2));

    let bm_rem = call_tool(
        &mut sess,
        "video_bookmarks_mutate",
        json!({"id": "P1", "mode": "remove", "remove_ids": ["b1"], "dry_run": false})
            .as_object()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(bm_rem["count"], json!(1));
    assert_eq!(bm_rem["bookmarks"][0]["id"], json!("b2"));

    // NO_MCP zero-oracle guard on video_bookmarks_get & mutate
    assert!(call_tool(&mut sess, "video_bookmarks_get", json!({"id": "S1"}).as_object().unwrap()).is_err());
    assert!(call_tool(
        &mut sess,
        "video_bookmarks_mutate",
        json!({"id": "S1", "mode": "clear", "dry_run": false}).as_object().unwrap(),
    )
    .is_err());

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn mcp25_new_resources_text_bookmarks_completion_complete_and_http_session_id() {
    let base = temp_base("mcp25_proto_res");
    let lib_dir = base.join("Proto25.trovelib");
    let bmp = make_wave_bmp(32, 32, 0, false);

    {
        let mut store = trove_store::Store::create_managed(&lib_dir, "Proto25").unwrap();
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", None, "EditorialPub", true),
                    mk_folder("F_SEC", None, "SecretVaultFolder", false),
                ],
                "folders",
            )
            .unwrap();
        let mut pub_item = mk_asset_rich(
            &lib_dir,
            "PUB_TXT",
            "StoryDoc",
            "bmp",
            &bmp,
            vec!["F_PUB"],
            vec!["editorial", "cinema"],
            2000,
            5,
            1,
            false,
            None,
            Some("OCR Banner Line"),
            vec![],
        );
        pub_item.ai_meta = Some(trove_store::AssetAiMetaRow {
            asset_id: "PUB_TXT".into(),
            generator: Some("ComfyUI".into()),
            prompt: "cinematic".into(),
            negative_prompt: String::new(),
            model_name: Some("FluxPro".into()),
            model_hash: None,
            sampler: None,
            scheduler: None,
            seed: None,
            steps: None,
            cfg_scale: None,
            loras_json: None,
            workflow_json: None,
            raw_params_text: None,
        });
        let mut sec_item = mk_asset_rich(
            &lib_dir,
            "SEC_TXT",
            "PrivateDoc",
            "bmp",
            &bmp,
            vec!["F_SEC"],
            vec!["secret_tag_only"],
            2001,
            5,
            1,
            false,
            None,
            Some("TopSecretOCR"),
            vec![],
        );
        sec_item.ai_meta = Some(trove_store::AssetAiMetaRow {
            asset_id: "SEC_TXT".into(),
            generator: Some("SecretGenOnly".into()),
            prompt: "classified".into(),
            negative_prompt: String::new(),
            model_name: Some("SecretModel".into()),
            model_hash: None,
            sampler: None,
            scheduler: None,
            seed: None,
            steps: None,
            cfg_scale: None,
            loras_json: None,
            workflow_json: None,
            raw_params_text: None,
        });
        store
            .upsert_assets_batch(&[pub_item, sec_item], "seed")
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO asset_text_content(asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms) \
                 VALUES ('PUB_TXT', 'transcript', 0, 1.5, 4.0, 'en', 'Hello from transcript chunk', 2000), \
                        ('SEC_TXT', 'transcript', 0, 0.0, 2.0, 'en', 'Secret transcript', 2001)",
                [],
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "video_bookmarks.set",
                r#"{"assetId":"PUB_TXT","bookmarks":[{"id":"bm1","ts":12.5,"label":"Beat Drop"}]}"#,
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "video_bookmarks.set",
                r#"{"assetId":"SEC_TXT","bookmarks":[{"id":"bm_sec","ts":3.0,"label":"SecretMark"}]}"#,
            )
            .unwrap();
    }

    let mut sess = Session::new(lib_dir.clone(), None, None, false, false, None, None);

    // 1. `initialize` advertises `completions` capability
    let init = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
    )
    .unwrap();
    assert!(init["result"]["capabilities"]["completions"].is_object());

    // 2. New Resources: `trove://item/{id}/text` & `trove://item/{id}/bookmarks` + NO_MCP block
    let r_txt = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 2, "method": "resources/read", "params": {"uri": "trove://item/PUB_TXT/text"}}),
    )
    .unwrap();
    let txt_body: Value = serde_json::from_str(r_txt["result"]["contents"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(txt_body["hasText"], json!(true));
    assert!(txt_body["fullText"].as_str().unwrap().contains("Hello from transcript chunk"));
    assert!(txt_body["fullText"].as_str().unwrap().contains("OCR Banner Line"));
    assert_eq!(txt_body["chunkCount"], json!(1));

    let r_txt_sec = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 3, "method": "resources/read", "params": {"uri": "trove://item/SEC_TXT/text"}}),
    )
    .unwrap();
    assert!(r_txt_sec["error"].is_object());

    let r_bm = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 4, "method": "resources/read", "params": {"uri": "trove://item/PUB_TXT/bookmarks"}}),
    )
    .unwrap();
    let bm_body: Value = serde_json::from_str(r_bm["result"]["contents"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(bm_body["count"], json!(1));
    assert_eq!(bm_body["bookmarks"][0]["label"], json!("Beat Drop"));

    let r_bm_sec = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 5, "method": "resources/read", "params": {"uri": "trove://item/SEC_TXT/bookmarks"}}),
    )
    .unwrap();
    assert!(r_bm_sec["error"].is_object());

    // 3. `completion/complete` for tags, folders, fields, item IDs, generators (ZERO NO_MCP leak!)
    let c_tag = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0", "id": 10, "method": "completion/complete",
            "params": {"ref": {"type": "ref/prompt", "name": "organize_inbox"}, "argument": {"name": "tag", "value": ""}}
        }),
    )
    .unwrap();
    let tag_vals: Vec<&str> = c_tag["result"]["completion"]["values"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert!(tag_vals.contains(&"editorial"));
    assert!(!tag_vals.contains(&"secret_tag_only"), "NO_MCP tag leaked: {tag_vals:?}");

    let c_folder = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0", "id": 11, "method": "completion/complete",
            "params": {"ref": {"type": "ref/prompt", "name": "curate_review"}, "argument": {"name": "folder", "value": ""}}
        }),
    )
    .unwrap();
    let folder_vals: Vec<&str> = c_folder["result"]["completion"]["values"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert!(folder_vals.contains(&"EditorialPub"));
    assert!(!folder_vals.contains(&"SecretVaultFolder"));
    assert!(!folder_vals.contains(&"F_SEC"));

    let c_field = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0", "id": 12, "method": "completion/complete",
            "params": {"ref": {"type": "ref/tool", "name": "search_items"}, "argument": {"name": "field", "value": "st"}}
        }),
    )
    .unwrap();
    let field_vals: Vec<&str> = c_field["result"]["completion"]["values"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert!(field_vals.contains(&"steps") && field_vals.contains(&"fontStyle"), "{field_vals:?}");

    let c_id = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0", "id": 13, "method": "completion/complete",
            "params": {"ref": {"type": "ref/resource", "uri": "trove://item/{id}/text"}, "argument": {"name": "id", "value": ""}}
        }),
    )
    .unwrap();
    let id_vals: Vec<&str> = c_id["result"]["completion"]["values"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert_eq!(id_vals, vec!["PUB_TXT"]);

    let c_gen = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0", "id": 14, "method": "completion/complete",
            "params": {"ref": {"type": "ref/prompt", "name": "aigc_audit"}, "argument": {"name": "generator", "value": ""}}
        }),
    )
    .unwrap();
    let gen_vals: Vec<&str> = c_gen["result"]["completion"]["values"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert_eq!(gen_vals, vec!["ComfyUI"]);

    // 4. Streamable HTTP `Mcp-Session-Id` lifecycle: issue on initialize -> validate -> DELETE -> 404 after close!
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let lib_for_srv = lib_dir.clone();
    let srv = thread::spawn(move || {
        let sessions = http_transport::HttpSessionRegistry::new();
        let mut http_sess = Session::new(lib_for_srv, None, None, false, false, None, None);
        for _ in 0..5 {
            let (stream, _) = listener.accept().unwrap();
            http_transport::handle_http_connection_with_sessions(
                stream,
                port,
                None,
                &sessions,
                |msg| handle_msg(&mut http_sess, msg),
            );
        }
    });

    let send_raw = |raw: &str| -> String {
        let mut c = TcpStream::connect(("127.0.0.1", port)).unwrap();
        c.write_all(raw.as_bytes()).unwrap();
        let mut resp = String::new();
        c.read_to_string(&mut resp).unwrap();
        resp
    };

    // 4a. Initialize mints Mcp-Session-Id
    let init_body = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#;
    let r_init = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Length: {}\r\n\r\n{init_body}",
        init_body.len()
    ));
    assert!(r_init.starts_with("HTTP/1.1 200 "), "{r_init}");
    let sid = r_init
        .lines()
        .find_map(|l| l.strip_prefix("Mcp-Session-Id:").map(|v| v.trim().to_string()))
        .expect("initialize response MUST include Mcp-Session-Id header");
    assert!(sid.starts_with("trove_mcp_"), "sid={sid}");
    assert!(!r_init.to_ascii_lowercase().contains("access-control-allow-origin"));

    // 4b. Valid Mcp-Session-Id succeeds and echoes header
    let ping_body = r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#;
    let r_ping = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nMcp-Session-Id: {sid}\r\nContent-Length: {}\r\n\r\n{ping_body}",
        ping_body.len()
    ));
    assert!(r_ping.starts_with("HTTP/1.1 200 "), "{r_ping}");
    assert!(r_ping.contains(&format!("Mcp-Session-Id: {sid}")));

    // 4c. Unknown/forged Mcp-Session-Id -> 404 Not Found
    let r_forged = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nMcp-Session-Id: trove_mcp_forged\r\nContent-Length: {}\r\n\r\n{ping_body}",
        ping_body.len()
    ));
    assert!(r_forged.starts_with("HTTP/1.1 404 "), "{r_forged}");

    // 4d. DELETE /mcp closes session -> 200 OK
    let r_del = send_raw(&format!(
        "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nMcp-Session-Id: {sid}\r\n\r\n"
    ));
    assert!(r_del.starts_with("HTTP/1.1 200 "), "{r_del}");
    assert!(r_del.contains("\"closed\":true"));

    // 4e. Using terminated session -> 404 Not Found
    let r_after = send_raw(&format!(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nMcp-Session-Id: {sid}\r\nContent-Length: {}\r\n\r\n{ping_body}",
        ping_body.len()
    ));
    assert!(r_after.starts_with("HTTP/1.1 404 "), "{r_after}");

    srv.join().unwrap();
    let _ = std::fs::remove_dir_all(&base);
}

fn build_test_trovelib_with_bmp(
    lib_dir: &Path,
    lib_name: &str,
    asset_id: &str,
    asset_name: &str,
    bmp_bias: i16,
) {
    let mut st = trove_store::Store::create_managed(lib_dir, lib_name).unwrap();
    let rel = format!("media/aa/{asset_id}.bmp");
    let abs = lib_dir.join(&rel);
    std::fs::create_dir_all(abs.parent().unwrap()).unwrap();
    let bytes = make_wave_bmp(16, 16, bmp_bias, false);
    std::fs::write(&abs, &bytes).unwrap();
    let mut row = test_helpers::base_asset_row(asset_id, asset_name, "bmp", rel);
    row.width = Some(16.0);
    row.height = Some(16.0);
    row.size_bytes = bytes.len() as i64;
    st.upsert_assets_batch(&[test_helpers::base_asset_upsert(row)], "test-seed")
        .unwrap();
}

fn http_post_mcp(
    port: u16,
    sid: Option<&str>,
    body: &Value,
) -> (u16, Option<String>, Value) {
    let body_str = serde_json::to_string(body).unwrap();
    let mut raw = format!("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n");
    if let Some(s) = sid {
        raw.push_str(&format!("Mcp-Session-Id: {s}\r\n"));
    }
    raw.push_str(&format!(
        "Content-Length: {}\r\n\r\n{body_str}",
        body_str.len()
    ));
    let mut c = TcpStream::connect(("127.0.0.1", port)).unwrap();
    c.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    c.write_all(raw.as_bytes()).unwrap();
    let mut resp = String::new();
    c.read_to_string(&mut resp).unwrap();
    let (head, payload) = resp
        .split_once("\r\n\r\n")
        .unwrap_or((resp.as_str(), ""));
    let status: u16 = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let out_sid = head.lines().find_map(|l| {
        let (k, v) = l.split_once(':')?;
        if k.eq_ignore_ascii_case("mcp-session-id") {
            Some(v.trim().to_string())
        } else {
            None
        }
    });
    let json_body: Value = if payload.trim().is_empty() {
        Value::Null
    } else {
        serde_json::from_str(payload).unwrap_or(Value::String(payload.to_string()))
    };
    (status, out_sid, json_body)
}

fn parse_tool_call_json(resp: &Value) -> (bool, Value) {
    let is_err = resp["result"]["isError"].as_bool().unwrap_or(false);
    let text = resp["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or("");
    let val = serde_json::from_str(text).unwrap_or_else(|_| Value::String(text.to_string()));
    (is_err, val)
}

#[test]
fn p0_04_http_multi_session_isolation_switch_library_roots_and_shared_pool() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::Arc;

    let base = temp_base("p0_04_isolation");
    let state_dir = base.join("state");
    let lib_a = base.join("LibA.trovelib");
    let lib_b = base.join("LibB.trovelib");
    let root_a = base.join("RootA");
    let root_b = base.join("RootB");
    std::fs::create_dir_all(&state_dir).unwrap();
    std::fs::create_dir_all(&root_a).unwrap();
    std::fs::create_dir_all(&root_b).unwrap();

    build_test_trovelib_with_bmp(&lib_a, "LibraryAlpha", "ASSET_A1", "Alpha Poster", 10);
    build_test_trovelib_with_bmp(&lib_b, "LibraryBeta", "ASSET_B1", "Beta Concept", -10);

    let cfg = SessionConfig {
        default_path: lib_a.clone(),
        cache_dir: None,
        state_dir: Some(state_dir.clone()),
        inplace: false,
        allow_write: true,
        write_mode: trove_mcp::ocap::CapWriteMode::DirectWrite,
        capability: None,
        agent_label: "TestAgent".into(),
        gui_url: None,
        gui_token: None,
        toolset: Toolset::Full,
        allow_roots: Vec::new(),
    };

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let sessions = Arc::new(http_transport::HttpSessionRegistry::with_template(cfg));
    let active_slots = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));

    let srv_sessions = Arc::clone(&sessions);
    let srv_slots = Arc::clone(&active_slots);
    let srv_stop = Arc::clone(&stop);
    let srv = thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            if srv_stop.load(Ordering::Acquire) {
                break;
            }
            http_transport::spawn_http_connection_isolated(
                stream,
                port,
                None,
                &srv_slots,
                &srv_sessions,
            );
        }
    });

    let root_a_uri = format!("file://{}", std::fs::canonicalize(&root_a).unwrap().display());
    let root_b_uri = format!("file://{}", std::fs::canonicalize(&root_b).unwrap().display());

    // 1. Initialize two independent sessions with distinct client roots
    let (st1, sid1_opt, _) = http_post_mcp(
        port,
        None,
        &json!({
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {"protocolVersion": "2025-03-26", "roots": [{"uri": root_a_uri}]}
        }),
    );
    assert_eq!(st1, 200);
    let sid1 = sid1_opt.expect("session 1 must receive Mcp-Session-Id");

    let (st2, sid2_opt, _) = http_post_mcp(
        port,
        None,
        &json!({
            "jsonrpc": "2.0", "id": 2, "method": "initialize",
            "params": {"protocolVersion": "2025-03-26", "roots": [{"uri": root_b_uri}]}
        }),
    );
    assert_eq!(st2, 200);
    let sid2 = sid2_opt.expect("session 2 must receive Mcp-Session-Id");
    assert_ne!(sid1, sid2);
    assert_eq!(sessions.session_count(), 2);

    // 2. Session 1 switches to LibB while Session 2 stays on LibA
    let (st_sw, _, resp_sw) = http_post_mcp(
        port,
        Some(&sid1),
        &json!({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "switch_library", "arguments": {"path": lib_b.to_string_lossy()}}
        }),
    );
    assert_eq!(st_sw, 200);
    let (sw_err, sw_val) = parse_tool_call_json(&resp_sw);
    assert!(!sw_err, "switch_library failed: {sw_val}");
    assert_eq!(sw_val["switched"], true);
    assert_eq!(sw_val["name"], "LibraryBeta");

    // 3. Concurrent queries on both sessions MUST never cross-talk active library!
    let s1 = sid1.clone();
    let s2 = sid2.clone();
    let t1 = thread::spawn(move || {
        for i in 0..8 {
            let (st, _, resp) = http_post_mcp(
                port,
                Some(&s1),
                &json!({
                    "jsonrpc": "2.0", "id": 100 + i, "method": "tools/call",
                    "params": {"name": "search_items", "arguments": {"limit": 10}}
                }),
            );
            assert_eq!(st, 200);
            let (is_err, v) = parse_tool_call_json(&resp);
            assert!(!is_err, "{v}");
            let ids: Vec<&str> = v["items"]
                .as_array()
                .unwrap()
                .iter()
                .filter_map(|x| x["id"].as_str())
                .collect();
            assert_eq!(ids, vec!["ASSET_B1"], "session 1 leaked LibA: {ids:?}");
        }
    });
    let t2 = thread::spawn(move || {
        for i in 0..8 {
            let (st, _, resp) = http_post_mcp(
                port,
                Some(&s2),
                &json!({
                    "jsonrpc": "2.0", "id": 200 + i, "method": "tools/call",
                    "params": {"name": "search_items", "arguments": {"limit": 10}}
                }),
            );
            assert_eq!(st, 200);
            let (is_err, v) = parse_tool_call_json(&resp);
            assert!(!is_err, "{v}");
            let ids: Vec<&str> = v["items"]
                .as_array()
                .unwrap()
                .iter()
                .filter_map(|x| x["id"].as_str())
                .collect();
            assert_eq!(ids, vec!["ASSET_A1"], "session 2 leaked LibB: {ids:?}");
        }
    });
    t1.join().unwrap();
    t2.join().unwrap();

    // SharedLibraryPool holds exactly 2 cached libraries (LibA + LibB), zero per-session duplication.
    assert_eq!(sessions.pool().cached_library_count(), 2);

    // 4. Per-session `roots` isolation: Session 1 can export only to RootA; Session 2 only to RootB.
    let (_, _, r1_bad) = http_post_mcp(
        port,
        Some(&sid1),
        &json!({
            "jsonrpc": "2.0", "id": 301, "method": "tools/call",
            "params": {"name": "export_to_root", "arguments": {
                "ids": ["ASSET_B1"], "out_dir": root_b.to_string_lossy(), "dry_run": true
            }}
        }),
    );
    let (r1_bad_err, _) = parse_tool_call_json(&r1_bad);
    assert!(r1_bad_err, "session 1 MUST NOT export into session 2's RootB: {r1_bad}");

    let (_, _, r1_ok) = http_post_mcp(
        port,
        Some(&sid1),
        &json!({
            "jsonrpc": "2.0", "id": 302, "method": "tools/call",
            "params": {"name": "export_to_root", "arguments": {
                "ids": ["ASSET_B1"], "out_dir": root_a.to_string_lossy(), "dry_run": true
            }}
        }),
    );
    let (r1_ok_err, _) = parse_tool_call_json(&r1_ok);
    assert!(!r1_ok_err, "session 1 MUST export into its own RootA: {r1_ok}");

    let (_, _, r2_bad) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({
            "jsonrpc": "2.0", "id": 303, "method": "tools/call",
            "params": {"name": "export_to_root", "arguments": {
                "ids": ["ASSET_A1"], "out_dir": root_a.to_string_lossy(), "dry_run": true
            }}
        }),
    );
    let (r2_bad_err, _) = parse_tool_call_json(&r2_bad);
    assert!(r2_bad_err, "session 2 MUST NOT export into session 1's RootA: {r2_bad}");

    let (_, _, r2_ok) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({
            "jsonrpc": "2.0", "id": 304, "method": "tools/call",
            "params": {"name": "export_to_root", "arguments": {
                "ids": ["ASSET_A1"], "out_dir": root_b.to_string_lossy(), "dry_run": true
            }}
        }),
    );
    let (r2_ok_err, _) = parse_tool_call_json(&r2_ok);
    assert!(!r2_ok_err, "session 2 MUST export into its own RootB: {r2_ok}");

    // 5. Closing Session 1 via DELETE /mcp leaves Session 2 alive and bound to LibA.
    let mut del_c = TcpStream::connect(("127.0.0.1", port)).unwrap();
    del_c
        .write_all(
            format!("DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nMcp-Session-Id: {sid1}\r\n\r\n")
                .as_bytes(),
        )
        .unwrap();
    let mut del_resp = String::new();
    del_c.read_to_string(&mut del_resp).unwrap();
    assert!(del_resp.starts_with("HTTP/1.1 200 "), "{del_resp}");

    let (st1_gone, _, _) = http_post_mcp(
        port,
        Some(&sid1),
        &json!({"jsonrpc": "2.0", "id": 401, "method": "ping"}),
    );
    assert_eq!(st1_gone, 404);

    let (st2_alive, _, info2) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({
            "jsonrpc": "2.0", "id": 402, "method": "tools/call",
            "params": {"name": "library_info", "arguments": {}}
        }),
    );
    assert_eq!(st2_alive, 200);
    let (info2_err, info2_val) = parse_tool_call_json(&info2);
    assert!(!info2_err, "{info2_val}");
    assert_eq!(info2_val["name"], "LibraryAlpha");

    stop.store(true, Ordering::Release);
    let _ = TcpStream::connect(("127.0.0.1", port));
    srv.join().unwrap();
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn p0_04_optimistic_concurrency_if_match_rev_across_http_sessions() {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Barrier};

    let base = temp_base("p0_04_if_match_rev");
    let state_dir = base.join("state");
    let lib_dir = base.join("Shared.trovelib");
    std::fs::create_dir_all(&state_dir).unwrap();
    build_test_trovelib_with_bmp(&lib_dir, "SharedLib", "ITEM_RACE", "Race Target", 0);

    let cfg = SessionConfig {
        default_path: lib_dir.clone(),
        cache_dir: None,
        state_dir: Some(state_dir.clone()),
        inplace: false,
        allow_write: true,
        write_mode: trove_mcp::ocap::CapWriteMode::DirectWrite,
        capability: None,
        agent_label: "TestAgent".into(),
        gui_url: None,
        gui_token: None,
        toolset: Toolset::Full,
        allow_roots: Vec::new(),
    };

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let sessions = Arc::new(http_transport::HttpSessionRegistry::with_template(cfg));
    let active_slots = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));

    let srv_sessions = Arc::clone(&sessions);
    let srv_slots = Arc::clone(&active_slots);
    let srv_stop = Arc::clone(&stop);
    let srv = thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            if srv_stop.load(Ordering::Acquire) {
                break;
            }
            http_transport::spawn_http_connection_isolated(
                stream,
                port,
                None,
                &srv_slots,
                &srv_sessions,
            );
        }
    });

    let (_, sid1_opt, _) = http_post_mcp(
        port,
        None,
        &json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
    );
    let (_, sid2_opt, _) = http_post_mcp(
        port,
        None,
        &json!({"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
    );
    let sid1 = sid1_opt.unwrap();
    let sid2 = sid2_opt.unwrap();

    // 1. Both sessions read identical baseline rev
    let (_, _, r1) = http_post_mcp(
        port,
        Some(&sid1),
        &json!({"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "library_info", "arguments": {}}}),
    );
    let (_, info1) = parse_tool_call_json(&r1);
    let r0 = info1["rev"].as_u64().expect("library_info MUST include rev");
    assert_eq!(r0, 1);

    // 2. Session 1 commits with matching if_match_rev=r0 -> rev advances to r0 + 1
    let (_, _, w1) = http_post_mcp(
        port,
        Some(&sid1),
        &json!({
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": {"name": "item_update", "arguments": {
                "id": "ITEM_RACE", "star": 5, "dry_run": false, "if_match_rev": r0
            }}
        }),
    );
    let (w1_err, w1_val) = parse_tool_call_json(&w1);
    assert!(!w1_err, "session 1 write with matching rev failed: {w1_val}");
    assert_eq!(w1_val["rev"].as_u64(), Some(r0 + 1));

    // 3. Session 2 tries stale if_match_rev=r0 -> MUST be rejected with [rev_conflict]
    let (_, _, w2_stale) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": {"name": "item_update", "arguments": {
                "id": "ITEM_RACE", "star": 1, "dry_run": false, "if_match_rev": r0
            }}
        }),
    );
    let (w2_err, w2_val) = parse_tool_call_json(&w2_stale);
    assert!(w2_err, "stale if_match_rev MUST fail: {w2_val}");
    let msg = w2_val.as_str().unwrap_or("");
    assert!(
        msg.contains("rev_conflict") && msg.contains("409 Conflict"),
        "expected rev_conflict / 409 Conflict, got: {msg}"
    );

    // Verify star is still 5 (Session 1's update preserved)
    let (_, _, get_after_reject) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({
            "jsonrpc": "2.0", "id": 13, "method": "tools/call",
            "params": {"name": "item_get", "arguments": {"id": "ITEM_RACE"}}
        }),
    );
    let (g_err, g_val) = parse_tool_call_json(&get_after_reject);
    assert!(!g_err, "{g_val}");
    assert_eq!(g_val["star"].as_i64(), Some(5));

    // 4. Session 2 refreshes rev -> sees r0 + 1 -> commits star=4 -> rev == r0 + 2
    let (_, _, r2) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({"jsonrpc": "2.0", "id": 14, "method": "tools/call", "params": {"name": "library_info", "arguments": {}}}),
    );
    let (_, info2) = parse_tool_call_json(&r2);
    assert_eq!(info2["rev"].as_u64(), Some(r0 + 1));

    let (_, _, w2_ok) = http_post_mcp(
        port,
        Some(&sid2),
        &json!({
            "jsonrpc": "2.0", "id": 15, "method": "tools/call",
            "params": {"name": "item_update", "arguments": {
                "id": "ITEM_RACE", "star": 4, "dry_run": false, "if_match_rev": r0 + 1
            }}
        }),
    );
    let (w2_ok_err, w2_ok_val) = parse_tool_call_json(&w2_ok);
    assert!(!w2_ok_err, "{w2_ok_val}");
    let r2_now = w2_ok_val["rev"].as_u64().unwrap();
    assert_eq!(r2_now, r0 + 2);

    // 5. Simultaneous race: both sessions race with the exact same `if_match_rev = r2_now`.
    // Per-library write serialization guarantees EXACTLY ONE succeeds and EXACTLY ONE gets 409!
    let barrier = Arc::new(Barrier::new(2));
    let b1 = Arc::clone(&barrier);
    let b2 = Arc::clone(&barrier);
    let s1 = sid1.clone();
    let s2 = sid2.clone();
    let h1 = thread::spawn(move || {
        b1.wait();
        let (_, _, resp) = http_post_mcp(
            port,
            Some(&s1),
            &json!({
                "jsonrpc": "2.0", "id": 21, "method": "tools/call",
                "params": {"name": "item_update", "arguments": {
                    "id": "ITEM_RACE", "star": 2, "dry_run": false, "if_match_rev": r2_now
                }}
            }),
        );
        parse_tool_call_json(&resp)
    });
    let h2 = thread::spawn(move || {
        b2.wait();
        let (_, _, resp) = http_post_mcp(
            port,
            Some(&s2),
            &json!({
                "jsonrpc": "2.0", "id": 22, "method": "tools/call",
                "params": {"name": "item_update", "arguments": {
                    "id": "ITEM_RACE", "star": 3, "dry_run": false, "if_match_rev": r2_now
                }}
            }),
        );
        parse_tool_call_json(&resp)
    });
    let (e1, v1) = h1.join().unwrap();
    let (e2, v2) = h2.join().unwrap();
    assert_ne!(
        e1, e2,
        "concurrent same-rev race MUST allow exactly 1 winner and reject 1 loser: e1={e1} ({v1}), e2={e2} ({v2})"
    );
    let loser = if e1 { &v1 } else { &v2 };
    assert!(
        loser.as_str().unwrap_or("").contains("rev_conflict"),
        "loser must fail with rev_conflict: {loser}"
    );
    let winner = if e1 { &v2 } else { &v1 };
    assert_eq!(winner["rev"].as_u64(), Some(r2_now + 1));

    stop.store(true, Ordering::Release);
    let _ = TcpStream::connect(("127.0.0.1", port));
    srv.join().unwrap();
    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn v100_mcp3_ocap_propose_only_output_schema_progress_cancel_and_v10_parity() {
    use trove_mcp::ocap::{CapKeyStore, CapWriteMode, CapabilityClaims};
    use trove_mcp::sandbox::{resolve_sandbox_library_id, AgentSandbox};
    use trove_core::vec_index::VecIndex;
    use trove_store::AssetRefRow;

    let base = temp_base("v100_mcp3_full");
    let state_dir = base.join("state");
    let lib_dir = base.join("StudioV10.trovelib");
    let export_root = base.join("ApprovedRoot");
    std::fs::create_dir_all(&state_dir).unwrap();
    std::fs::create_dir_all(&export_root).unwrap();

    build_test_trovelib_with_bmp(&lib_dir, "StudioV10", "PUB_A1", "Hero Shot", 0);

    // Seed second visible item + a NO_MCP Private Vault item + asset_refs + visual_trail
    let b_id = "PUB_B2".to_string();
    let sec_id = "VAULT_S1".to_string();
    {
        let mut st = trove_store::Store::open_managed(&lib_dir).unwrap();
        let bytes_b = make_wave_bmp(16, 16, 20, false);
        let bytes_s = make_wave_bmp(16, 16, -20, false);
        let rel_b = "media/bb/PUB_B2.bmp".to_string();
        let rel_s = "media/cc/VAULT_S1.bmp".to_string();
        std::fs::create_dir_all(lib_dir.join("media/bb")).unwrap();
        std::fs::create_dir_all(lib_dir.join("media/cc")).unwrap();
        std::fs::write(lib_dir.join(&rel_b), &bytes_b).unwrap();
        std::fs::write(lib_dir.join(&rel_s), &bytes_s).unwrap();

        let mut row_b = test_helpers::base_asset_row(&b_id, "Alt Angle", "bmp", rel_b);
        row_b.width = Some(16.0);
        row_b.height = Some(16.0);
        row_b.size_bytes = bytes_b.len() as i64;
        let mut row_s = test_helpers::base_asset_row(&sec_id, "Vault Secret", "bmp", rel_s);
        row_s.width = Some(16.0);
        row_s.height = Some(16.0);
        row_s.size_bytes = bytes_s.len() as i64;
        st.upsert_assets_batch(
            &[
                test_helpers::base_asset_upsert(row_b),
                test_helpers::base_asset_upsert(row_s),
            ],
            "seed-extra",
        )
        .unwrap();
        // Hide vault item via NO_MCP bit (0x07)
        st.conn()
            .execute("UPDATE assets SET ai_privacy = 7 WHERE id = ?1", [&sec_id])
            .unwrap();

        // Add asset_refs for PUB_A1 and for secret item (secret ref MUST NEVER leak)
        st.upsert_asset_ref_ex(&AssetRefRow {
            id: "ref_pub_1".into(),
            asset_id: "PUB_A1".into(),
            ref_kind: "obsidian".into(),
            target_uri: "obsidian://open?vault=Design&file=Moodboard".into(),
            title: "Design Spec Note".into(),
            anchor_json: None,
            note: "Hero shot ref".into(),
            verified_at_ms: 0,
            updated_at_ms: 0,
        })
        .unwrap();
        st.upsert_asset_ref_ex(&AssetRefRow {
            id: "ref_sec_1".into(),
            asset_id: sec_id.clone(),
            ref_kind: "obsidian".into(),
            target_uri: "obsidian://open?vault=Design&file=Moodboard".into(),
            title: "Secret Note".into(),
            anchor_json: None,
            note: "Secret ref".into(),
            verified_at_ms: 0,
            updated_at_ms: 0,
        })
        .unwrap();

        // Add visual trail containing PUB_A1, b_id, and secret item (secret step MUST be stripped)
        st.create_visual_trail(
            Some("trail_v10"),
            "Lighting Exploration",
            "dramatic key light",
        )
        .unwrap();
        st.add_trail_step(
            Some("step_1"),
            "trail_v10",
            None,
            Some("PUB_A1".into()),
            None,
            String::new(),
            "Start".into(),
            Some(0),
        )
        .unwrap();
        st.add_trail_step(
            Some("step_2"),
            "trail_v10",
            Some("step_1".into()),
            Some(b_id.clone()),
            None,
            String::new(),
            "Branch A".into(),
            Some(1),
        )
        .unwrap();
        st.add_trail_step(
            Some("step_sec"),
            "trail_v10",
            Some("step_1".into()),
            Some(sec_id.clone()),
            None,
            String::new(),
            "Hidden Branch".into(),
            Some(2),
        )
        .unwrap();

        // Seed a small 4D semantic VecIndex so recipe_search + cluster_graph + DPP run real math
        let lib = trove_core::Library::open_auto(&lib_dir, Some(&state_dir), None).unwrap();
        let lid = lib.library_id.clone().unwrap();
        let vec_dir = state_dir.join("semantic").join(&lid);
        let mut vidx = VecIndex::open(&vec_dir, 4).unwrap();
        let pub_uid = lib.records[lib.id_to_idx["PUB_A1"]].item_uid;
        let b_uid = lib.records[lib.id_to_idx[&b_id]].item_uid;
        vidx.upsert_batch(
            &[pub_uid, b_uid],
            &[1.0, 0.0, 0.0, 0.0, 0.8, 0.6, 0.0, 0.0],
        )
        .unwrap();
    }

    // 1. Mint OCap token defaulting to `propose_only`
    let ks = CapKeyStore::load_or_create(&state_dir).unwrap();
    let claims_in = CapabilityClaims {
        label: "CuratorBot".into(),
        write_mode: CapWriteMode::ProposeOnly,
        ops: vec!["*".into()],
        allowed_roots: vec![export_root.to_string_lossy().into_owned()],
        exp_ms: Some(trove_mcp::now_ms() + 3_600_000),
        ..Default::default()
    };
    let tok = ks.mint_token(&claims_in).unwrap();
    let claims = ks.verify_token(&tok, trove_mcp::now_ms()).unwrap();

    let mut sess = Session::new(
        lib_dir.clone(),
        None,
        Some(state_dir.clone()),
        false,
        true,
        None,
        None,
    )
    .with_capability(claims)
    .with_session_id("sess_mcp3_test");

    // 2. Verify `outputSchema` in `tools/list` & `structuredContent` in `tools/call`
    let list_resp = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}),
    )
    .unwrap();
    let tools = list_resp["result"]["tools"].as_array().unwrap();
    let item_get_def = tools.iter().find(|t| t["name"] == "item_get").unwrap();
    assert!(
        item_get_def["outputSchema"].is_object(),
        "MCP 3.0 tools/list MUST include outputSchema"
    );

    let ig_resp = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "item_get",
                "arguments": {"id": "PUB_A1"},
                "_meta": {"progressToken": "pt-item-get"}
            }
        }),
    )
    .unwrap();
    assert!(
        ig_resp["result"]["structuredContent"].is_object(),
        "MCP 3.0 tools/call MUST include structuredContent"
    );
    let ig_sc = &ig_resp["result"]["structuredContent"];
    assert!(ig_sc["canonicalUri"]
        .as_str()
        .unwrap_or("")
        .starts_with("trove://a/"));
    assert!(ig_sc["c2pa"].is_object());
    assert!(ig_sc["revisions"].is_object());

    // Progress notifications MUST have been queued for `_meta.progressToken`
    let notifs = sess.drain_notifications();
    assert!(
        notifs.iter().any(|n| {
            n["method"] == "notifications/progress"
                && n["params"]["progressToken"] == "pt-item-get"
        }),
        "expected notifications/progress for progressToken: {notifs:?}"
    );

    // 3. `propose_only` MUST intercept `item_update(dry_run=false)` into out-of-library agent-sandbox
    let upd_resp = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "item_update",
                "arguments": {"id": "PUB_A1", "star": 5, "add_tags": ["featured"], "dry_run": false}
            }
        }),
    )
    .unwrap();
    let upd_sc = &upd_resp["result"]["structuredContent"];
    assert_eq!(upd_sc["proposed"], json!(true));
    assert_eq!(upd_sc["writeMode"], json!("propose_only"));
    let pid = upd_sc["proposalId"].as_str().unwrap().to_string();

    // Main catalog MUST remain untouched (star still 0) & zero sandbox files inside `.trovelib`
    {
        let st = trove_store::Store::open_managed(&lib_dir).unwrap();
        let star: i64 = st
            .conn()
            .query_row("SELECT star FROM assets WHERE id = 'PUB_A1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(star, 0, "propose_only must NEVER mutate main catalog directly");
    }
    assert!(
        !lib_dir.join("agent-sandbox").exists(),
        "agent-sandbox must strictly live under STATE_DIR, zero pollution in .trovelib"
    );
    let lib_id = {
        let lib = sess.lib.as_ref().unwrap();
        resolve_sandbox_library_id(lib, &state_dir)
    };
    let sb = AgentSandbox::open(&state_dir, &lib_id).unwrap();
    assert!(
        sb.db_path().is_file(),
        "sandbox SQLite must exist under STATE_DIR/agent-sandbox/"
    );

    // Verify `proposal_list`, `proposal_get`, `trove://proposals`, `lease_acquire`, `lease_list`, `lease_release`
    let plist = call_tool(&mut sess, "proposal_list", &Map::new()).unwrap();
    assert_eq!(plist["pendingCount"], json!(1));
    let mut pget_args = Map::new();
    pget_args.insert("proposal_id".into(), json!(pid));
    let pget = call_tool(&mut sess, "proposal_get", &pget_args).unwrap();
    assert_eq!(pget["ops"][0]["diffItems"][0]["after"]["star"], json!(5));

    let res_props = handle_msg(
        &mut sess,
        &json!({"jsonrpc": "2.0", "id": 4, "method": "resources/read", "params": {"uri": "trove://proposals"}}),
    )
    .unwrap();
    assert!(res_props["result"]["contents"][0]["text"]
        .as_str()
        .unwrap()
        .contains(&pid));

    let mut l_args = Map::new();
    l_args.insert("resource_key".into(), json!("folder:root"));
    let lacq = call_tool(&mut sess, "lease_acquire", &l_args).unwrap();
    assert_eq!(lacq["acquired"], json!(true));
    let llist = call_tool(&mut sess, "lease_list", &Map::new()).unwrap();
    assert_eq!(llist["leases"].as_array().unwrap().len(), 1);
    let lrel = call_tool(&mut sess, "lease_release", &l_args).unwrap();
    assert_eq!(lrel["released"], json!(true));

    // 4. Verify v1.0 parity tools: `recipe_search`, `cluster_graph`, `asset_refs`, `asset_lineage_graph`, `trails_query`, `export_bagit`
    let mut rec_args = Map::new();
    rec_args.insert(
        "terms".into(),
        json!([{"id": "PUB_A1", "weight": 1.0}]),
    );
    let rec_out = call_tool(&mut sess, "recipe_search", &rec_args).unwrap();
    assert_eq!(rec_out["mode"], json!("recipe"));
    assert!(rec_out["items"].is_array());

    let cg_out = call_tool(&mut sess, "cluster_graph", &Map::new()).unwrap();
    assert!(cg_out["clusters"].is_array());

    let mut refs_args = Map::new();
    refs_args.insert(
        "target_uri".into(),
        json!("obsidian://open?vault=Design&file=Moodboard"),
    );
    let refs_out = call_tool(&mut sess, "asset_refs", &refs_args).unwrap();
    let ref_rows = refs_out["refs"].as_array().unwrap();
    assert_eq!(ref_rows.len(), 1, "NO_MCP secret ref must NEVER leak");
    assert_eq!(ref_rows[0]["assetId"], json!("PUB_A1"));

    let mut lin_args = Map::new();
    lin_args.insert("id".into(), json!("PUB_A1"));
    let lin_out = call_tool(&mut sess, "asset_lineage_graph", &lin_args).unwrap();
    assert_eq!(lin_out["seedId"], json!("PUB_A1"));

    let mut trail_args = Map::new();
    trail_args.insert("trail_id".into(), json!("trail_v10"));
    let trail_out = call_tool(&mut sess, "trails_query", &trail_args).unwrap();
    let steps = trail_out["steps"].as_array().unwrap();
    assert_eq!(steps.len(), 2, "NO_MCP trail step must be filtered out");
    assert!(
        !serde_json::to_string(&trail_out)
            .unwrap()
            .contains("VAULT_S1"),
        "NO_MCP trail step must NEVER leak in steps OR tree: {trail_out}"
    );

    // Export 2.0 format completion includes `heic10`, `avif`, `heics`
    let comp = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "completion/complete",
            "params": {
                "ref": {"type": "ref/tool", "name": "export_to_root"},
                "argument": {"name": "format", "value": "hei"}
            }
        }),
    )
    .unwrap();
    let vals = comp["result"]["completion"]["values"].as_array().unwrap();
    assert!(vals.iter().any(|v| v == "heic10"));
    assert!(vals.iter().any(|v| v == "heics"));

    // BagIt export to whitelisted root succeeds & excludes Vault secret
    let bag_dir = export_root.join("studio_bag");
    let mut bag_args = Map::new();
    bag_args.insert("out_dir".into(), json!(bag_dir.to_string_lossy()));
    bag_args.insert("dry_run".into(), json!(false));
    let bag_out = call_tool(&mut sess, "export_bagit", &bag_args).unwrap();
    assert_eq!(bag_out["action"], json!("export_bagit"));
    assert_eq!(bag_out["vaultExcluded"], json!(true));
    assert!(bag_dir.join("bagit.txt").is_file());
    let manifest_txt = std::fs::read_to_string(bag_dir.join("manifest-sha256.txt")).unwrap();
    assert!(
        !manifest_txt.contains("VAULT_S1"),
        "BagIt export must NEVER include Vault secret assets"
    );

    // 5. Real cancellation via `notifications/cancelled`
    sess.cancel_registry.register("999");
    let _ = handle_msg(
        &mut sess,
        &json!({
            "jsonrpc": "2.0",
            "method": "notifications/cancelled",
            "params": {"requestId": 999, "reason": "user aborted"}
        }),
    );
    assert!(sess.cancel_registry.is_cancelled("999"));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn v100_mcp3_http_sse_subscribe_and_x_trove_cap_enforcement() {
    use trove_mcp::ocap::{CapKeyStore, CapWriteMode, CapabilityClaims};
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::thread;

    let base = temp_base("v100_mcp3_http_sse");
    let state_dir = base.join("state");
    let lib_dir = base.join("SseLib.trovelib");
    std::fs::create_dir_all(&state_dir).unwrap();
    build_test_trovelib_with_bmp(&lib_dir, "SseLib", "SSE_ITEM", "SSE Asset", 0);

    let ks = CapKeyStore::load_or_create(&state_dir).unwrap();
    let cap_token = ks
        .mint_token(&CapabilityClaims {
            label: "SseAgent".into(),
            write_mode: CapWriteMode::ProposeOnly,
            ops: vec!["*".into()],
            exp_ms: Some(trove_mcp::now_ms() + 3_600_000),
            ..Default::default()
        })
        .unwrap();

    let cfg = SessionConfig {
        default_path: lib_dir.clone(),
        cache_dir: None,
        state_dir: Some(state_dir.clone()),
        inplace: false,
        allow_write: false,
        write_mode: CapWriteMode::ReadOnly,
        capability: None,
        agent_label: "Default".into(),
        gui_url: None,
        gui_token: None,
        toolset: Toolset::Full,
        allow_roots: Vec::new(),
    };

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let sessions = Arc::new(http_transport::HttpSessionRegistry::with_template(cfg));
    let active_slots = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));

    let srv_sessions = Arc::clone(&sessions);
    let srv_slots = Arc::clone(&active_slots);
    let srv_stop = Arc::clone(&stop);
    let srv = thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            if srv_stop.load(Ordering::Acquire) {
                break;
            }
            http_transport::spawn_http_connection_isolated(
                stream,
                port,
                None,
                &srv_slots,
                &srv_sessions,
            );
        }
    });

    // Helper for HTTP POST with optional X-Trove-Cap
    let post_with_cap = |sid: Option<&str>, cap: Option<&str>, body: &Value| -> (u16, Option<String>, String) {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let bytes = serde_json::to_vec(body).unwrap();
        let mut req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n",
            bytes.len()
        );
        if let Some(id) = sid {
            req.push_str(&format!("Mcp-Session-Id: {id}\r\n"));
        }
        if let Some(c) = cap {
            req.push_str(&format!("X-Trove-Cap: {c}\r\n"));
        }
        req.push_str("\r\n");
        s.write_all(req.as_bytes()).unwrap();
        s.write_all(&bytes).unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        let (head, body_str) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
        let status = head
            .lines()
            .next()
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|c| c.parse::<u16>().ok())
            .unwrap_or(0);
        let out_sid = head.lines().find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case("mcp-session-id")
                .then(|| v.trim().to_string())
        });
        assert!(
            !head.to_ascii_lowercase().contains("access-control-allow-origin"),
            "zero CORS headers enforced"
        );
        (status, out_sid, body_str.to_string())
    };

    // 1. Tampered X-Trove-Cap MUST return 401
    let (st_bad, _, _) = post_with_cap(
        None,
        Some("trove_cap_v1.bogus.sig"),
        &json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}),
    );
    assert_eq!(st_bad, 401);

    // 2. Valid X-Trove-Cap initializes session
    let (st_ok, sid_opt, _) = post_with_cap(
        None,
        Some(&cap_token),
        &json!({"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}),
    );
    assert_eq!(st_ok, 200);
    let sid = sid_opt.expect("Mcp-Session-Id");

    // 3. Subscribe to `trove://proposals`
    let (st_sub, _, _) = post_with_cap(
        Some(&sid),
        None,
        &json!({"jsonrpc": "2.0", "id": 3, "method": "resources/subscribe", "params": {"uri": "trove://proposals"}}),
    );
    assert_eq!(st_sub, 200);

    // 4. Open `GET /mcp?maxEvents=1&timeoutMs=3000` SSE stream in a client thread
    let sid_sse = sid.clone();
    let sse_client = thread::spawn(move || {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let req = format!(
            "GET /mcp?maxEvents=1&timeoutMs=3000 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: text/event-stream\r\nMcp-Session-Id: {sid_sse}\r\n\r\n"
        );
        s.write_all(req.as_bytes()).unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        raw
    });

    // Wait briefly for SSE stream to register on hub
    for _ in 0..50 {
        if sessions.sse_hub().active_stream_count() > 0 {
            break;
        }
        thread::sleep(std::time::Duration::from_millis(15));
    }
    assert!(sessions.sse_hub().active_stream_count() >= 1);

    // 5. Trigger write under OCap `propose_only` -> emits `notifications/resources/updated` for `trove://proposals`
    let (st_upd, _, upd_body) = post_with_cap(
        Some(&sid),
        None,
        &json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "item_update", "arguments": {"id": "SSE_ITEM", "star": 4, "dry_run": false}}
        }),
    );
    assert_eq!(st_upd, 200);
    let upd_val: Value = serde_json::from_str(&upd_body).unwrap();
    assert_eq!(upd_val["result"]["structuredContent"]["proposed"], json!(true));

    let sse_raw = sse_client.join().unwrap();
    let (sse_head, sse_body) = sse_raw.split_once("\r\n\r\n").unwrap_or((&sse_raw, ""));
    assert!(sse_head.contains("200 OK"), "SSE status must be 200: {sse_head}");
    assert!(
        sse_head.to_ascii_lowercase().contains("text/event-stream"),
        "SSE must return text/event-stream: {sse_head}"
    );
    assert!(
        !sse_head.to_ascii_lowercase().contains("access-control-allow-origin"),
        "SSE MUST emit zero CORS headers"
    );
    assert!(
        sse_body.contains("notifications/resources/updated")
            && sse_body.contains("trove://proposals"),
        "SSE stream must deliver subscribed resource update: {sse_body}"
    );

    stop.store(true, Ordering::Release);
    let _ = TcpStream::connect(("127.0.0.1", port));
    srv.join().unwrap();
    let _ = std::fs::remove_dir_all(&base);
}
