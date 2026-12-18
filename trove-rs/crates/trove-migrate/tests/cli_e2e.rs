//! End-to-end integration tests for the unified `trove` CLI 1.0 (`trove_migrate::cli`).

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use trove_migrate::cli::{
    extract_count_field, run_cli, run_cli_with_stdin, EXIT_CONFLICT, EXIT_OK, EXIT_PRIVACY_DENIED,
};
use trove_store::Store;
use std::fs;
use std::time::{SystemTime, UNIX_EPOCH};

fn tmp_dir(tag: &str) -> PathBuf {
    let ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let p = std::env::temp_dir().join(format!("trove_cli_{tag}_{}_{ns}", std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

fn svec(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| s.to_string()).collect()
}

#[test]
fn unified_cli_end_to_end_import_search_pack_unpack_export_health_compact() {
    let base = tmp_dir("e2e");
    let lib_dir = base.join("Demo.trovelib");
    let _s = Store::create_managed(&lib_dir, "CLI Demo").unwrap();
    drop(_s);

    // Create sample assets on disk outside library
    let inbox = base.join("inbox");
    fs::create_dir_all(&inbox).unwrap();
    let img1 = inbox.join("alpha.png");
    let img2 = inbox.join("beta.jpg");
    // Valid 1x1 PNG
    fs::write(
        &img1,
        b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82",
    )
    .unwrap();
    fs::write(&img2, b"\xFF\xD8\xFF\xD9").unwrap();

    // 1. `trove import`
    let r_imp = run_cli(&svec(&[
        "import",
        lib_dir.to_str().unwrap(),
        img1.to_str().unwrap(),
        img2.to_str().unwrap(),
        "--tags",
        "Hero,UI",
        "--json",
    ]));
    assert_eq!(r_imp.exit_code, 0, "import stderr={}", r_imp.stderr);

    // 2. `trove search --json`
    let r_search = run_cli(&svec(&[
        "search",
        lib_dir.to_str().unwrap(),
        "--tag",
        "Hero",
        "--json",
    ]));
    assert_eq!(r_search.exit_code, 0, "search stderr={}", r_search.stderr);
    let sv: Value = serde_json::from_str(&r_search.stdout).unwrap();
    assert_eq!(sv["ok"], true);
    assert_eq!(sv["total"], 2);

    // 3. `trove health --json`
    let r_health = run_cli(&svec(&["health", lib_dir.to_str().unwrap(), "--json"]));
    assert_eq!(r_health.exit_code, 0);
    let hv: Value = serde_json::from_str(&r_health.stdout).unwrap();
    assert_eq!(hv["ok"], true);
    assert_eq!(hv["assetCount"], 2);

    // 4. `trove compact --json`
    let r_compact = run_cli(&svec(&["compact", lib_dir.to_str().unwrap(), "--json"]));
    assert_eq!(r_compact.exit_code, 0, "compact stderr={}", r_compact.stderr);

    // 5. `trove pack` + `trove unpack --inspect` + `trove unpack`
    let pack_file = base.join("Demo.trovepack");
    let r_pack = run_cli(&svec(&[
        "pack",
        "--from",
        lib_dir.to_str().unwrap(),
        "--to",
        pack_file.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_pack.exit_code, 0, "pack stdout={} stderr={}", r_pack.stdout, r_pack.stderr);

    let r_insp = run_cli(&svec(&[
        "unpack",
        "--from",
        pack_file.to_str().unwrap(),
        "--inspect",
        "--json",
    ]));
    assert_eq!(r_insp.exit_code, 0);
    let iv: Value = serde_json::from_str(&r_insp.stdout).unwrap();
    assert_eq!(iv["itemCount"], 2);

    let unpacked = base.join("Unpacked.trovelib");
    let r_unp = run_cli(&svec(&[
        "unpack",
        "--from",
        pack_file.to_str().unwrap(),
        "--to",
        unpacked.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_unp.exit_code, 0, "unpack stdout={} stderr={}", r_unp.stdout, r_unp.stderr);

    // 6. `trove export --format dir` & `--format eagle` & `--format original --all`
    let dir_out = base.join("DirExport");
    let r_exp_dir = run_cli(&svec(&[
        "export",
        unpacked.to_str().unwrap(),
        "--out",
        dir_out.to_str().unwrap(),
        "--format",
        "dir",
        "--json",
    ]));
    assert_eq!(r_exp_dir.exit_code, 0, "dir export: {}", r_exp_dir.stdout);
    assert!(dir_out.join("trove-export-manifest.json").is_file());

    let eagle_out = base.join("EagleExport.library");
    let r_exp_eagle = run_cli(&svec(&[
        "export",
        unpacked.to_str().unwrap(),
        "--out",
        eagle_out.to_str().unwrap(),
        "--format",
        "eagle",
        "--json",
    ]));
    assert_eq!(r_exp_eagle.exit_code, 0, "eagle export: {}", r_exp_eagle.stdout);
    assert!(eagle_out.join("metadata.json").is_file());

    let asset_out = base.join("AssetExport");
    let r_exp_orig = run_cli(&svec(&[
        "export",
        unpacked.to_str().unwrap(),
        "--out",
        asset_out.to_str().unwrap(),
        "--format",
        "original",
        "--all",
        "--json",
    ]));
    assert_eq!(r_exp_orig.exit_code, 0, "orig export: {}", r_exp_orig.stdout);

    // 7. `trove migrate` (Eagle -> .trovelib)
    let remigrated = base.join("ReMigrated.trovelib");
    let r_mig = run_cli(&svec(&[
        "migrate",
        "--from",
        eagle_out.to_str().unwrap(),
        "--to",
        remigrated.to_str().unwrap(),
        "--verify-sha256",
        "--json",
    ]));
    assert_eq!(r_mig.exit_code, 0, "migrate: {}", r_mig.stdout);
    let mv: Value = serde_json::from_str(&r_mig.stdout).unwrap();
    assert_eq!(mv["migratedItems"], 2);

    // 8. `--version` and `--help`
    assert_eq!(run_cli(&svec(&["--version"])).exit_code, 0);
    assert_eq!(run_cli(&svec(&["--help"])).exit_code, 0);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn wave1a_cli_text_counts_force_flag_and_compact_sync_conflict_guard() {
    let base = tmp_dir("wave1a_cli");
    let lib_dir = base.join("Wave1A.trovelib");
    let state_dir = base.join("state");
    fs::create_dir_all(&state_dir).unwrap();
    let _s = Store::create_managed(&lib_dir, "Wave1A").unwrap();
    drop(_s);

    // 1. Help text documents explicit opt-in --force on import
    let r_help = run_cli(&svec(&["import", "--help"]));
    assert_eq!(r_help.exit_code, 0);
    assert!(
        r_help.stdout.contains("--force"),
        "import --help should document --force: {}",
        r_help.stdout
    );

    // 2. Text-mode import prints real imported count (not 0 item(s))
    let inbox = base.join("inbox");
    fs::create_dir_all(&inbox).unwrap();
    let img1 = inbox.join("one.png");
    let img2 = inbox.join("two.png");
    let png_1x1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
    fs::write(&img1, png_1x1).unwrap();
    fs::write(&img2, png_1x1).unwrap();

    let r_imp_txt = run_cli(&svec(&[
        "import",
        lib_dir.to_str().unwrap(),
        img1.to_str().unwrap(),
        img2.to_str().unwrap(),
        "--state-dir",
        state_dir.to_str().unwrap(),
    ]));
    assert_eq!(r_imp_txt.exit_code, 0, "stderr={}", r_imp_txt.stderr);
    assert!(
        r_imp_txt.stdout.contains("Imported 2 item(s)"),
        "expected 'Imported 2 item(s)' in stdout, got: {}",
        r_imp_txt.stdout
    );

    // 3. Text-mode export prints real exported count (not 0 item(s))
    let out_dir = base.join("out_txt");
    let r_exp_txt = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--out",
        out_dir.to_str().unwrap(),
        "--format",
        "original",
        "--all",
        "--state-dir",
        state_dir.to_str().unwrap(),
    ]));
    assert_eq!(r_exp_txt.exit_code, 0, "stderr={}", r_exp_txt.stderr);
    assert!(
        r_exp_txt.stdout.contains("Exported 2 asset(s)"),
        "expected 'Exported 2 asset(s)' in stdout, got: {}",
        r_exp_txt.stdout
    );

    // 4. extract_count_field handles int, array, and nested /result/<field>
    assert_eq!(extract_count_field(&json!({"imported": 3}), "imported"), 3);
    assert_eq!(
        extract_count_field(&json!({"imported": ["A", "B"]}), "imported"),
        2
    );
    assert_eq!(
        extract_count_field(&json!({"result": {"exported": 4}}), "exported"),
        4
    );

    // 5. Sync-conflict file triggers write guard on both `compact` and `import` (default force=false)
    let conflict_file = lib_dir.join("catalog.sqlite-conflict-20260101");
    fs::write(&conflict_file, b"conflict").unwrap();

    let r_compact = run_cli(&svec(&[
        "compact",
        lib_dir.to_str().unwrap(),
        "--state-dir",
        state_dir.to_str().unwrap(),
    ]));
    assert_ne!(
        r_compact.exit_code, 0,
        "compact must refuse when sync conflict file exists"
    );

    let img3 = inbox.join("three.png");
    fs::write(&img3, png_1x1).unwrap();
    let r_imp_blocked = run_cli(&svec(&[
        "import",
        lib_dir.to_str().unwrap(),
        img3.to_str().unwrap(),
        "--state-dir",
        state_dir.to_str().unwrap(),
    ]));
    assert_ne!(
        r_imp_blocked.exit_code, 0,
        "import without --force must respect write guard on sync conflict"
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn cli_action_list_matches_catalog() {
    let r_list = run_cli(&svec(&["action", "--list", "--json"]));
    assert_eq!(r_list.exit_code, 0);
    let lv: Value = serde_json::from_str(&r_list.stdout).unwrap();
    let actions = trove_write::list_actions();
    assert_eq!(lv["count"], json!(actions.len()));
    assert_eq!(lv["actions"], json!(actions));
}

#[test]
fn wave2_cli_auto_discovery_health_bitrot_action_open_semantic_and_collect() {
    use std::net::TcpListener;
    use std::thread;

    let base = tmp_dir("wave2_cli");
    let lib_dir = base.join("AutoLib.trovelib");
    let state_dir = base.join("state");
    fs::create_dir_all(&state_dir).unwrap();
    let _s = Store::create_managed(&lib_dir, "AutoLib").unwrap();
    drop(_s);

    // Seed 1 image via explicit import
    let inbox = base.join("inbox");
    fs::create_dir_all(&inbox).unwrap();
    let png_1x1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
    let src_img = inbox.join("sunset_neon.png");
    fs::write(&src_img, png_1x1).unwrap();

    // Write `recent-libraries.json` so CLI auto-discovers library without `<LIB>` / `--lib`!
    fs::write(
        state_dir.join("recent-libraries.json"),
        serde_json::to_vec(&json!([{"path": lib_dir.to_string_lossy()}])).unwrap(),
    )
    .unwrap();

    // 1. Auto-discovered `trove import` (omitting <LIB>!)
    let r_imp = run_cli(&svec(&[
        "import",
        src_img.to_str().unwrap(),
        "--tags",
        "Cyberpunk",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_imp.exit_code, 0, "auto import failed: {} {}", r_imp.stdout, r_imp.stderr);
    let imp_v: Value = serde_json::from_str(&r_imp.stdout).unwrap();
    let asset_id = imp_v["ids"][0].as_str().unwrap().to_string();

    // 2. Auto-discovered `trove search "sunset"` (positional query, no <LIB>!)
    let r_s = run_cli(&svec(&[
        "search",
        "sunset",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_s.exit_code, 0, "auto search failed: {} {}", r_s.stdout, r_s.stderr);
    let sv: Value = serde_json::from_str(&r_s.stdout).unwrap();
    assert_eq!(sv["total"], json!(1));
    assert_eq!(sv["items"][0]["id"], json!(asset_id));

    // 3. Action dry-run default vs `--apply`
    let r_dry = run_cli(&svec(&[
        "action",
        "item.update",
        "--param",
        &format!("id={asset_id}"),
        "--param",
        "star=5",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_dry.exit_code, 0, "dry action failed: {}", r_dry.stdout);
    let dv: Value = serde_json::from_str(&r_dry.stdout).unwrap();
    assert_eq!(dv["dry_run"], json!(true));

    let r_apply = run_cli(&svec(&[
        "action",
        "item.update",
        "--param",
        &format!("id={asset_id}"),
        "--param",
        "star=5",
        "--apply",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_apply.exit_code, 0, "apply action failed: {}", r_apply.stdout);
    let r_chk = run_cli(&svec(&[
        "search",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    let cv: Value = serde_json::from_str(&r_chk.stdout).unwrap();
    assert_eq!(cv["items"][0]["star"], json!(5));

    // 4. `trove open --dry-run` (library, asset ID, --tag, --settings, --reveal)
    let r_open_lib = run_cli(&svec(&[
        "open",
        "--dry-run",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_open_lib.exit_code, 0);
    let ol: Value = serde_json::from_str(&r_open_lib.stdout).unwrap();
    assert!(ol["target"].as_str().unwrap().starts_with("trove://open?path="));

    let r_open_item = run_cli(&svec(&[
        "open",
        &asset_id,
        "--dry-run",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_open_item.exit_code, 0);
    let oi: Value = serde_json::from_str(&r_open_item.stdout).unwrap();
    assert_eq!(oi["target"], json!(format!("trove://item/{asset_id}")));

    let r_open_rev = run_cli(&svec(&[
        "open",
        &asset_id,
        "--reveal",
        "--dry-run",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_open_rev.exit_code, 0);
    let orev: Value = serde_json::from_str(&r_open_rev.stdout).unwrap();
    assert_eq!(orev["mode"], json!("reveal"));
    assert!(Path::new(orev["target"].as_str().unwrap()).is_file());

    let r_open_set = run_cli(&svec(&["open", "--settings=general", "--dry-run"]));
    assert_eq!(r_open_set.exit_code, 0);
    assert_eq!(r_open_set.stdout, "trove://settings/general");

    // 5. `trove semantic` offline lexical fallback + `--no-fallback` error
    let r_sem_fb = run_cli(&svec(&[
        "semantic",
        "sunset",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_sem_fb.exit_code, 0, "semantic fallback failed: {}", r_sem_fb.stdout);
    let sfb: Value = serde_json::from_str(&r_sem_fb.stdout).unwrap();
    assert_eq!(sfb["mode"], json!("lexical_fallback"));
    assert_eq!(sfb["total"], json!(1));

    let r_sem_nofb = run_cli(&svec(&[
        "semantic",
        "sunset",
        "--no-fallback",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_ne!(r_sem_nofb.exit_code, 0);

    // 6. `trove collect --bookmark` offline fallback creates real virtual web_bookmark
    let r_bm_off = run_cli(&svec(&[
        "collect",
        "https://example.com/design-system",
        "--bookmark",
        "--name",
        "Design System",
        "--tags",
        "Ref,Web",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_bm_off.exit_code, 0, "offline bookmark failed: {}", r_bm_off.stdout);
    let bmv: Value = serde_json::from_str(&r_bm_off.stdout).unwrap();
    assert_eq!(bmv["mode"], json!("offline_bookmark"));
    assert!(bmv["id"].as_str().is_some_and(|s| !s.is_empty()));

    // 7. Mock loopback GUI server + `ingest-runtime.json` -> tests `semantic` ANE + `collect` HTTP + discovery
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let asset_id_srv = asset_id.clone();
    let server_handle = thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).unwrap();
            let req_str = String::from_utf8_lossy(&buf[..n]).into_owned();
            assert!(
                req_str.contains("X-Trove-Token: tok-w2"),
                "expected X-Trove-Token header, got: {req_str}"
            );
            let body = if req_str.starts_with("POST /api/ai/semantic-search ") {
                json!({
                    "ok": true,
                    "data": {
                        "model": "siglip2-base",
                        "indexedCount": 1,
                        "items": [{"id": asset_id_srv, "score": 0.94}]
                    }
                })
                .to_string()
            } else {
                json!({
                    "ok": true,
                    "data": {"imported": 1, "ids": ["COL_99"]}
                })
                .to_string()
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            stream.write_all(resp.as_bytes()).unwrap();
        }
    });

    fs::write(
        state_dir.join("ingest-runtime.json"),
        serde_json::to_vec(&json!({
            "pid": std::process::id(),
            "host": "127.0.0.1",
            "port": port,
            "libraryPath": lib_dir.to_string_lossy(),
            "authRequired": true,
            "token": "tok-w2",
            "updatedAtMs": 1_700_000_000_000i64
        }))
        .unwrap(),
    )
    .unwrap();

    let r_sem_ane = run_cli(&svec(&[
        "semantic",
        "neon skyline",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_sem_ane.exit_code, 0, "semantic ANE failed: {}", r_sem_ane.stdout);
    let sane: Value = serde_json::from_str(&r_sem_ane.stdout).unwrap();
    assert_eq!(
        sane["mode"],
        json!("semantic_ane"),
        "expected semantic_ane, got: {sane}"
    );
    assert_eq!(sane["items"][0]["id"], json!(asset_id));
    assert_eq!(sane["items"][0]["name"], json!("sunset_neon"));

    let r_col_gui = run_cli(&svec(&[
        "collect",
        "https://example.com/poster.png",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_col_gui.exit_code, 0, "gui collect failed: {}", r_col_gui.stdout);
    let cgv: Value = serde_json::from_str(&r_col_gui.stdout).unwrap();
    assert_eq!(cgv["mode"], json!("gui_loopback"));
    server_handle.join().unwrap();

    // 8. `trove health --verify-sha256` passes clean, then detects silent 1-byte bit-rot!
    let r_hc_ok = run_cli(&svec(&[
        "health",
        "--verify-sha256",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_hc_ok.exit_code, 0, "clean bit-rot check failed: {}", r_hc_ok.stdout);
    let hok: Value = serde_json::from_str(&r_hc_ok.stdout).unwrap();
    // 1 imported PNG asset + 1 offline virtual bookmark in `asset_payloads` (P0-01 full bit-rot)
    assert_eq!(hok["bitRot"]["checked"], json!(2));
    assert_eq!(hok["bitRot"]["corrupted"], json!([]));

    // Flip 1 byte in stored media file
    let media_path = PathBuf::from(orev["target"].as_str().unwrap());
    let mut flipped = fs::read(&media_path).unwrap();
    flipped[10] ^= 0xFF;
    fs::write(&media_path, &flipped).unwrap();

    let r_hc_rot = run_cli(&svec(&[
        "health",
        "--verify-sha256",
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_hc_rot.exit_code, 1, "bit-rot check must exit 1 on corruption");
    let hrot: Value = serde_json::from_str(&r_hc_rot.stdout).unwrap();
    assert_eq!(hrot["ok"], json!(false));
    assert_eq!(hrot["bitRot"]["corrupted"].as_array().unwrap().len(), 1);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v100_p0_03_cli_default_private_vault_isolation_and_privacy_safe_flag() {
    let base = tmp_dir("v100_p0_03_vault");
    let lib_dir = base.join("VaultCLI.trovelib");
    let state_dir = base.join("state");
    fs::create_dir_all(&state_dir).unwrap();

    let mut store = Store::create_managed(&lib_dir, "VaultCLI").unwrap();
    store
        .create_folders_batch(
            &[
                trove_store::FolderCreate {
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
                    sort_increase: false,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: true,
                    blueprint_json: None,
                    extra_json: None,
                },
                trove_store::FolderCreate {
                    id: "F_VAULT".into(),
                    parent_id: None,
                    name: "Private Vault".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 1,
                    order_by: "GLOBAL".into(),
                    sort_increase: false,
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
                trove_store::FolderCreate {
                    id: "F_VAULT_SUB".into(),
                    parent_id: Some("F_VAULT".into()),
                    name: "Nested Secret".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 2,
                    order_by: "GLOBAL".into(),
                    sort_increase: false,
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
            ],
            "seed folders",
        )
        .unwrap();
    // Register F_VAULT as a Private Vault root (F_VAULT_SUB inherits vault status!)
    store
        .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
        .unwrap();
    drop(store);

    let inbox = base.join("inbox");
    fs::create_dir_all(&inbox).unwrap();
    let png_1x1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
    let f_pub = inbox.join("public_skyline.png");
    let f_vroot = inbox.join("secret_root_doc.png");
    let f_vsub = inbox.join("secret_nested_blueprint.png");
    fs::write(&f_pub, png_1x1).unwrap();
    fs::write(&f_vroot, png_1x1).unwrap();
    fs::write(&f_vsub, png_1x1).unwrap();

    let imp_one = |file: &Path, fid: &str| -> String {
        let r = run_cli(&svec(&[
            "import",
            lib_dir.to_str().unwrap(),
            file.to_str().unwrap(),
            "--folder",
            fid,
            "--tags",
            "SharedTag",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r.exit_code, 0, "import failed: {} {}", r.stdout, r.stderr);
        serde_json::from_str::<Value>(&r.stdout).unwrap()["ids"][0]
            .as_str()
            .unwrap()
            .to_string()
    };
    let pub_id = imp_one(&f_pub, "F_PUB");
    let vroot_id = imp_one(&f_vroot, "F_VAULT");
    let vsub_id = imp_one(&f_vsub, "F_VAULT_SUB");

    // 1. Default `search` & explicit `--privacy-safe search` isolate vault root + nested subfolder assets
    for extra in [vec![], vec!["--privacy-safe"]] {
        let mut argv = vec!["search", lib_dir.to_str().unwrap(), "--tag", "SharedTag", "--json"];
        argv.extend(extra.iter().copied());
        let r = run_cli(&svec(&argv));
        assert_eq!(r.exit_code, 0);
        let v: Value = serde_json::from_str(&r.stdout).unwrap();
        assert_eq!(v["privacySafe"], json!(true));
        assert_eq!(v["total"], json!(1), "vault items must be hidden: {v}");
        assert_eq!(v["items"][0]["id"], json!(pub_id));
        assert!(!r.stdout.contains("secret_root_doc"));
        assert!(!r.stdout.contains("secret_nested_blueprint"));
    }

    // Targeting a vault folder or nested vault subfolder returns 0 items
    for vfid in ["F_VAULT", "F_VAULT_SUB"] {
        let r = run_cli(&svec(&[
            "search",
            lib_dir.to_str().unwrap(),
            "--folder",
            vfid,
            "--json",
        ]));
        assert_eq!(r.exit_code, 0);
        let v: Value = serde_json::from_str(&r.stdout).unwrap();
        assert_eq!(v["total"], json!(0), "vault folder {vfid} must yield 0 items");
    }

    // 2. `trove --privacy-safe list` (assets & `--folders`) hides vault folders & descendants
    let r_list = run_cli(&svec(&[
        "--privacy-safe",
        "list",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_list.exit_code, 0);
    let lv: Value = serde_json::from_str(&r_list.stdout).unwrap();
    assert_eq!(lv["total"], json!(1));
    assert_eq!(lv["items"][0]["id"], json!(pub_id));

    let r_list_f = run_cli(&svec(&[
        "list",
        lib_dir.to_str().unwrap(),
        "--folders",
        "--json",
    ]));
    assert_eq!(r_list_f.exit_code, 0);
    let lfv: Value = serde_json::from_str(&r_list_f.stdout).unwrap();
    assert_eq!(lfv["total"], json!(1));
    assert_eq!(lfv["folders"][0]["id"], json!("F_PUB"));

    // 3. `trove info` isolates counts AND refuses direct lookup of vault assets & folders
    let r_info_lib = run_cli(&svec(&["info", lib_dir.to_str().unwrap(), "--json"]));
    assert_eq!(r_info_lib.exit_code, 0);
    let ilv: Value = serde_json::from_str(&r_info_lib.stdout).unwrap();
    assert_eq!(ilv["activeItems"], json!(1));
    assert_eq!(ilv["folderCount"], json!(1));

    let r_info_pub = run_cli(&svec(&["info", lib_dir.to_str().unwrap(), &pub_id, "--json"]));
    assert_eq!(r_info_pub.exit_code, 0);

    for secret_target in [vroot_id.as_str(), vsub_id.as_str(), "F_VAULT", "F_VAULT_SUB"] {
        let r_info_sec = run_cli(&svec(&[
            "info",
            lib_dir.to_str().unwrap(),
            secret_target,
            "--json",
        ]));
        assert_ne!(
            r_info_sec.exit_code, 0,
            "info must fail-closed for vault target {secret_target}"
        );
        assert!(!r_info_sec.stdout.contains("secret_root_doc"));
        assert!(!r_info_sec.stdout.contains("secret_nested_blueprint"));
    }

    // 4. `trove export`: --all, explicit --ids, --format dir, and --format eagle NEVER leak vault items
    let out_orig = base.join("exp_orig");
    let r_exp_all = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--out",
        out_orig.to_str().unwrap(),
        "--format",
        "original",
        "--all",
        "--json",
    ]));
    assert_eq!(r_exp_all.exit_code, 0, "export --all failed: {}", r_exp_all.stdout);
    let exp_files: Vec<_> = fs::read_dir(&out_orig).unwrap().collect();
    assert_eq!(exp_files.len(), 1, "only public asset may be exported");

    let out_ids = base.join("exp_ids");
    let r_exp_ids = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--out",
        out_ids.to_str().unwrap(),
        "--ids",
        &format!("{vroot_id},{vsub_id}"),
        "--json",
    ]));
    assert_ne!(
        r_exp_ids.exit_code, 0,
        "exporting exclusively vault --ids must fail closed"
    );

    let out_dir = base.join("exp_dir");
    let r_exp_dir = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--out",
        out_dir.to_str().unwrap(),
        "--format",
        "dir",
        "--json",
    ]));
    assert_eq!(r_exp_dir.exit_code, 0, "export dir failed: {}", r_exp_dir.stdout);
    let dir_rep: Value = serde_json::from_str(&r_exp_dir.stdout).unwrap();
    assert_eq!(dir_rep["exportedItems"], json!(1));
    let manifest_raw = fs::read_to_string(out_dir.join("trove-export-manifest.json")).unwrap();
    assert!(!manifest_raw.contains("F_VAULT"));
    assert!(!manifest_raw.contains("secret_nested_blueprint"));

    let out_eagle = base.join("exp_eagle.library");
    let r_exp_eagle = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--out",
        out_eagle.to_str().unwrap(),
        "--format",
        "eagle",
        "--json",
    ]));
    assert_eq!(r_exp_eagle.exit_code, 0, "export eagle failed: {}", r_exp_eagle.stdout);
    let eagle_rep: Value = serde_json::from_str(&r_exp_eagle.stdout).unwrap();
    assert_eq!(eagle_rep["exportedItems"], json!(1));
    assert_eq!(eagle_rep["foldersExported"], json!(1));

    // 5. `semantic` fallback, `open --reveal`, `pack`, `action`, and `--no-privacy-safe` fail-closed
    let r_sem = run_cli(&svec(&[
        "semantic",
        "secret_nested",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_sem.exit_code, 0);
    let sem_v: Value = serde_json::from_str(&r_sem.stdout).unwrap();
    assert_eq!(sem_v["total"], json!(0));

    let r_open_rev = run_cli(&svec(&[
        "open",
        &vsub_id,
        "--lib",
        lib_dir.to_str().unwrap(),
        "--reveal",
        "--dry-run",
        "--json",
    ]));
    assert_ne!(r_open_rev.exit_code, 0, "open --reveal must block vault asset");
    assert!(!r_open_rev.stdout.contains("secret_nested_blueprint"));

    let r_open_vf = run_cli(&svec(&[
        "open",
        "--folder",
        "F_VAULT_SUB",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--dry-run",
        "--json",
    ]));
    assert_ne!(r_open_vf.exit_code, 0, "open --folder must block vault folder");

    let pack_out = base.join("safe.trovepack");
    let r_pack = run_cli(&svec(&[
        "pack",
        "--from",
        lib_dir.to_str().unwrap(),
        "--to",
        pack_out.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_pack.exit_code, 0, "pack failed: {} {}", r_pack.stdout, r_pack.stderr);
    let pv: Value = serde_json::from_str(&r_pack.stdout).unwrap();
    assert_eq!(pv["itemCount"], json!(1), "CLI pack must exclude vault items");
    assert_eq!(pv["folderCount"], json!(1), "CLI pack must exclude vault folders");

    let r_act = run_cli(&svec(&[
        "action",
        lib_dir.to_str().unwrap(),
        "item.update",
        "--param",
        &format!("id={vsub_id}"),
        "--param",
        "star=5",
        "--json",
    ]));
    assert_ne!(r_act.exit_code, 0, "CLI action must block targeting vault asset");

    let r_bypass = run_cli(&svec(&["--no-privacy-safe", "list", lib_dir.to_str().unwrap()]));
    assert_eq!(r_bypass.exit_code, 2, "disabling privacy-safe must be rejected fail-closed");

    // 5. `trove export --format bagit`: default excludes vault, `--include-vault` opts in
    let bag_safe = base.join("cli_bagit_safe");
    let r_bag = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--format",
        "bagit",
        "--out",
        bag_safe.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_bag.exit_code, 0, "bagit export failed: {} {}", r_bag.stdout, r_bag.stderr);
    let bag_v: Value = serde_json::from_str(&r_bag.stdout).unwrap();
    assert_eq!(bag_v["exportedAssets"], json!(1));
    assert_eq!(bag_v["vaultExcluded"], json!(true));
    assert_eq!(bag_v["vaultSkippedAssets"], json!(2));
    assert!(trove_migrate::verify_bagit_package(&bag_safe).unwrap().ok);

    let bag_inc = base.join("cli_bagit_with_vault");
    let r_bag_v = run_cli(&svec(&[
        "export",
        lib_dir.to_str().unwrap(),
        "--format",
        "bagit",
        "--include-vault",
        "--out",
        bag_inc.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_bag_v.exit_code, 0, "bagit --include-vault failed: {} {}", r_bag_v.stdout, r_bag_v.stderr);
    let bag_iv: Value = serde_json::from_str(&r_bag_v.stdout).unwrap();
    assert_eq!(bag_iv["exportedAssets"], json!(3));
    assert_eq!(bag_iv["vaultExcluded"], json!(false));
    assert!(trove_migrate::verify_bagit_package(&bag_inc).unwrap().ok);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v100_cli_1_0_schema_formats_stdin_resolve_events_refs_mount_completions() {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_cli10_test_{}_{nanos}",
        std::process::id()
    ));
    let state_dir = base.join("state");
    let lib_dir = base.join("Cli10.trovelib");
    fs::create_dir_all(&state_dir).unwrap();

    // Create managed library with 2 public assets and 1 Private Vault asset
    let mut st = Store::create_managed(&lib_dir, "Cli10").unwrap();
    st.create_folders_batch(
        &[
            trove_store::FolderCreate {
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
            trove_store::FolderCreate {
                id: "F_SEC".into(),
                parent_id: None,
                name: "Vault".into(),
                description: String::new(),
                icon: String::new(),
                icon_color: String::new(),
                source: "virtual".into(),
                fs_rel_dir: None,
                sort_order: 1,
                order_by: "GLOBAL".into(),
                sort_increase: true,
                ai_indexing_allowed: false,
                mcp_visible: false,
                cloud_ai_allowed: false,
                blueprint_json: None,
                extra_json: None,
            },
        ],
        "seed-folders",
    )
    .unwrap();
    st.workflow_mutate_with_result_json("vault_folders.set", r#"{"folderIds":["F_SEC"]}"#)
        .unwrap();
    drop(st);

    let f1 = base.join("poster_one.txt");
    let f2 = base.join("poster_two.txt");
    let f_sec = base.join("secret_vault.txt");
    fs::write(&f1, b"poster one unique content for cas sha256").unwrap();
    fs::write(&f2, b"poster two unique content for pipeline").unwrap();
    fs::write(&f_sec, b"secret vault top confidential payload").unwrap();

    let r_i1 = run_cli(&svec(&[
        "import",
        lib_dir.to_str().unwrap(),
        f1.to_str().unwrap(),
        "--folder",
        "F_PUB",
        "--json",
    ]));
    assert_eq!(r_i1.exit_code, EXIT_OK, "{} {}", r_i1.stdout, r_i1.stderr);
    let id1 = serde_json::from_str::<Value>(&r_i1.stdout).unwrap()["ids"][0]
        .as_str()
        .unwrap()
        .to_string();

    let r_i2 = run_cli(&svec(&[
        "import",
        lib_dir.to_str().unwrap(),
        f2.to_str().unwrap(),
        "--folder",
        "F_PUB",
        "--json",
    ]));
    assert_eq!(r_i2.exit_code, EXIT_OK);
    let id2 = serde_json::from_str::<Value>(&r_i2.stdout).unwrap()["ids"][0]
        .as_str()
        .unwrap()
        .to_string();

    let r_isec = run_cli(&svec(&[
        "import",
        lib_dir.to_str().unwrap(),
        f_sec.to_str().unwrap(),
        "--folder",
        "F_SEC",
        "--json",
    ]));
    assert_eq!(r_isec.exit_code, EXIT_OK);
    let id_sec = serde_json::from_str::<Value>(&r_isec.stdout).unwrap()["ids"][0]
        .as_str()
        .unwrap()
        .to_string();

    // Populate 32-byte BLOB content_sha256 for CAS self-healing test
    let sha1_bytes: [u8; 32] = [
        0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6, 0x07, 0x18, 0x29, 0x3a, 0x4b, 0x5c, 0x6d, 0x7e,
        0x8f, 0x90, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6, 0x07, 0x18, 0x29, 0x3a, 0x4b, 0x5c,
        0x6d, 0x7e, 0x8f, 0x90,
    ];
    let sha1_hex = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";
    {
        let st = Store::open_managed(&lib_dir).unwrap();
        st.conn()
            .execute(
                "UPDATE assets SET content_sha256 = ?1 WHERE id = ?2",
                rusqlite::params![&sha1_bytes[..], &id1],
            )
            .unwrap();
    }

    // 1. Unified schemaVersion=1 + enriched canonicalUri/libraryId/sha256 + --format variants
    let r_s_json = run_cli(&svec(&["search", lib_dir.to_str().unwrap(), "--json"]));
    assert_eq!(r_s_json.exit_code, EXIT_OK);
    let sj: Value = serde_json::from_str(&r_s_json.stdout).unwrap();
    assert_eq!(sj["schemaVersion"], json!(1));
    assert_eq!(sj["ok"], json!(true));
    assert_eq!(sj["returned"], json!(2));
    let item1 = sj["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|it| it["id"] == id1)
        .unwrap();
    assert!(item1["canonicalUri"]
        .as_str()
        .unwrap()
        .contains(&format!("/{id1}?sha256=a1b2c3d4e5f60718")));
    assert_eq!(item1["sha256"], json!(sha1_hex));

    let r_ndjson = run_cli(&svec(&[
        "search",
        lib_dir.to_str().unwrap(),
        "--format",
        "ndjson",
    ]));
    assert_eq!(r_ndjson.exit_code, EXIT_OK);
    let nd_lines: Vec<&str> = r_ndjson.stdout.lines().collect();
    assert_eq!(nd_lines.len(), 2);
    let nd0: Value = serde_json::from_str(nd_lines[0]).unwrap();
    assert_eq!(nd0["schemaVersion"], json!(1));

    let r_ids = run_cli(&svec(&[
        "list",
        lib_dir.to_str().unwrap(),
        "--format",
        "ids",
    ]));
    assert_eq!(r_ids.exit_code, EXIT_OK);
    assert_eq!(r_ids.stdout.lines().count(), 2);

    let r_uris = run_cli(&svec(&[
        "list",
        lib_dir.to_str().unwrap(),
        "--format",
        "uris",
    ]));
    assert_eq!(r_uris.exit_code, EXIT_OK);
    assert!(r_uris.stdout.contains("trove://a/"));

    let r_null = run_cli(&svec(&["search", lib_dir.to_str().unwrap(), "-0"]));
    assert_eq!(r_null.exit_code, EXIT_OK);
    assert_eq!(r_null.stdout.split('\0').filter(|s| !s.is_empty()).count(), 2);

    // 2. `--ids -` stdin piping into `info` and `export`
    let pipe_in = format!("{id1}\n{id2}\n");
    let r_info_pipe = run_cli_with_stdin(
        &svec(&[
            "info",
            lib_dir.to_str().unwrap(),
            "--ids",
            "-",
            "--json",
        ]),
        Some(&pipe_in),
    );
    assert_eq!(r_info_pipe.exit_code, EXIT_OK, "{}", r_info_pipe.stdout);
    let ipj: Value = serde_json::from_str(&r_info_pipe.stdout).unwrap();
    assert_eq!(ipj["schemaVersion"], json!(1));
    assert_eq!(ipj["returned"], json!(2));

    let exp_pipe_dir = base.join("exp_pipe");
    let r_exp_pipe = run_cli_with_stdin(
        &svec(&[
            "export",
            lib_dir.to_str().unwrap(),
            "--ids",
            "-",
            "--out",
            exp_pipe_dir.to_str().unwrap(),
            "--format",
            "original",
            "--json",
        ]),
        Some(&format!("{id1}\n")),
    );
    assert_eq!(r_exp_pipe.exit_code, EXIT_OK, "{}", r_exp_pipe.stdout);
    assert_eq!(fs::read_dir(&exp_pipe_dir).unwrap().count(), 1);

    // 3. `trove resolve`: direct URI with anchors, CAS self-healing on broken ID, OpenAssetIO, Vault exit 4
    let res_direct = run_cli(&svec(&[
        "resolve",
        &format!("trove://a/anylib/{id1}?sha256=a1b2c3d4e5f60718&t=12.5&xywh=0.1,0.2,0.5,0.5"),
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(res_direct.exit_code, EXIT_OK, "{}", res_direct.stdout);
    let rdj: Value = serde_json::from_str(&res_direct.stdout).unwrap();
    assert_eq!(rdj["schemaVersion"], json!(1));
    assert_eq!(rdj["resolvedId"], json!(id1));
    assert_eq!(rdj["healed"], json!(false));
    assert_eq!(rdj["anchor"]["t"], json!("12.5"));
    assert_eq!(rdj["anchor"]["xywh"], json!("0.1,0.2,0.5,0.5"));

    // CAS Self-Healing when primary ID was rotated/missing!
    let res_heal = run_cli(&svec(&[
        "resolve",
        "trove://a/oldlib/DEAD_OLD_ID?sha256=a1b2c3d4e5f60718",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--format",
        "openassetio",
    ]));
    assert_eq!(res_heal.exit_code, EXIT_OK, "{}", res_heal.stdout);
    let rhj: Value = serde_json::from_str(&res_heal.stdout).unwrap();
    assert_eq!(rhj["schemaVersion"], json!(1));
    assert_eq!(rhj["traits"]["trove:asset.Identity"]["healed"], json!(true));
    assert_eq!(
        rhj["traits"]["trove:asset.Identity"]["resolvedBy"],
        json!("sha256_cas")
    );
    assert_eq!(rhj["traits"]["trove:asset.Identity"]["assetId"], json!(id1));

    let res_vault = run_cli(&svec(&[
        "resolve",
        &format!("trove://a/any/{id_sec}"),
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(res_vault.exit_code, EXIT_PRIVACY_DENIED);
    let rvj: Value = serde_json::from_str(&res_vault.stdout).unwrap();
    assert_eq!(rvj["schemaVersion"], json!(1));
    assert_eq!(rvj["exitCode"], json!(EXIT_PRIVACY_DENIED));

    // 4. `trove events`: offline catalog fallback + live Unix Domain Socket mock
    let ev_off = run_cli(&svec(&[
        "events",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--state-dir",
        state_dir.to_str().unwrap(),
        "--since",
        "0",
        "--json",
    ]));
    assert_eq!(ev_off.exit_code, EXIT_OK, "{}", ev_off.stdout);
    let eoj: Value = serde_json::from_str(&ev_off.stdout).unwrap();
    assert_eq!(eoj["schemaVersion"], json!(1));
    assert_eq!(eoj["source"], json!("catalog_undo_log"));
    assert!(eoj["count"].as_u64().unwrap() >= 1);

    #[cfg(unix)]
    {
        use std::os::unix::net::UnixListener;
        let short_sock = PathBuf::from(format!(
            "/tmp/tcli10_{}_{}.sock",
            std::process::id(),
            nanos % 100_000
        ));
        let _ = fs::remove_file(&short_sock);
        let listener = UnixListener::bind(&short_sock).unwrap();
        let srv = std::thread::spawn(move || {
            if let Ok((mut s, _)) = listener.accept() {
                let mut rdr = BufReader::new(s.try_clone().unwrap());
                let mut line = String::new();
                let _ = rdr.read_line(&mut line);
                let resp = json!({
                    "ok": true,
                    "events": [{"seq": 7, "kind": "asset.updated", "assetId": "PUB1"}]
                });
                let _ = writeln!(s, "{resp}");
                let _ = s.flush();
            }
        });
        let ev_uds = run_cli(&svec(&[
            "events",
            "--socket",
            short_sock.to_str().unwrap(),
            "--since",
            "1",
            "--json",
        ]));
        srv.join().unwrap();
        let _ = fs::remove_file(&short_sock);
        assert_eq!(ev_uds.exit_code, EXIT_OK, "{}", ev_uds.stdout);
        let euj: Value = serde_json::from_str(&ev_uds.stdout).unwrap();
        assert_eq!(euj["source"], json!("uds_bus"));
        assert_eq!(euj["count"], json!(1));
        assert_eq!(euj["events"][0]["kind"], json!("asset.updated"));
    }

    // 5. `trove refs <add|list|remove>` + Vault exit 4
    let r_ref_add = run_cli(&svec(&[
        "refs",
        "add",
        &id1,
        "--uri",
        "obsidian://open?vault=Studio&file=Brief",
        "--kind",
        "obsidian",
        "--title",
        "Brief Note",
        "--id",
        "ref_cli_1",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_ref_add.exit_code, EXIT_OK, "{}", r_ref_add.stdout);

    let r_ref_ls = run_cli(&svec(&[
        "refs",
        "list",
        &id1,
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_ref_ls.exit_code, EXIT_OK, "{}", r_ref_ls.stdout);
    let rlj: Value = serde_json::from_str(&r_ref_ls.stdout).unwrap();
    assert_eq!(rlj["count"], json!(1));
    assert_eq!(rlj["refs"][0]["id"], json!("ref_cli_1"));

    let r_ref_vault = run_cli(&svec(&[
        "refs",
        "add",
        &id_sec,
        "--uri",
        "figma://file/nope",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_ref_vault.exit_code, EXIT_PRIVACY_DENIED);

    let r_ref_rm = run_cli(&svec(&[
        "refs",
        "remove",
        "ref_cli_1",
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_ref_rm.exit_code, EXIT_OK);
    assert_eq!(
        serde_json::from_str::<Value>(&r_ref_rm.stdout).unwrap()["removed"],
        json!(true)
    );

    // 6. `trove mount`: APFS clonefile + manifest + stdin `--ids -` + conflict exit 3 + Vault exit 4
    let mnt_dir = base.join("mounted_proj");
    let r_mnt = run_cli_with_stdin(
        &svec(&[
            "mount",
            "--lib",
            lib_dir.to_str().unwrap(),
            "--ids",
            "-",
            "--verify-sha256",
            mnt_dir.to_str().unwrap(),
            "--json",
        ]),
        Some(&format!("{id1}\n")),
    );
    assert_eq!(r_mnt.exit_code, EXIT_OK, "{} {}", r_mnt.stdout, r_mnt.stderr);
    let mj: Value = serde_json::from_str(&r_mnt.stdout).unwrap();
    assert_eq!(mj["schemaVersion"], json!(1));
    assert_eq!(mj["mountedCount"], json!(1));
    assert!(mnt_dir.join(trove_migrate::MOUNT_MANIFEST_FILENAME).is_file());

    let r_mnt_bad = run_cli(&svec(&[
        "mount",
        "all",
        lib_dir.join("inside_bad").to_str().unwrap(),
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_mnt_bad.exit_code, EXIT_CONFLICT);

    let r_mnt_vault = run_cli(&svec(&[
        "mount",
        "F_SEC",
        base.join("mnt_vault").to_str().unwrap(),
        "--lib",
        lib_dir.to_str().unwrap(),
        "--json",
    ]));
    assert_eq!(r_mnt_vault.exit_code, EXIT_PRIVACY_DENIED);

    // 7. `trove completions <zsh|bash|fish>`
    for sh in ["zsh", "bash", "fish"] {
        let rc = run_cli(&svec(&["completions", sh]));
        assert_eq!(rc.exit_code, EXIT_OK);
        assert!(rc.stdout.contains("resolve"));
        assert!(rc.stdout.contains("mount"));
        assert!(rc.stdout.contains("refs"));
        assert!(rc.stdout.contains("events"));
    }

    let _ = fs::remove_dir_all(&base);
}
