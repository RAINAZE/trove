use super::*;
use std::time::{SystemTime, UNIX_EPOCH};

fn tmp_store(tag: &str) -> (PathBuf, Store) {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_s2_graph_{tag}_{}_{nanos}",
        std::process::id()
    ));
    let lib_dir = base.join("Graph.trovelib");
    let st = Store::create_managed(&lib_dir, "GraphTest").unwrap();
    (base, st)
}

fn seed_asset(
    st: &mut Store,
    id: &str,
    name: &str,
    ext: &str,
    bytes: &[u8],
    folder_ids: Vec<String>,
    ai_privacy: i64,
) {
    let rel = crate::managed_media_rel_path(id, name, ext);
    let abs = st.resolve_asset_abs_path("managed", &rel).unwrap();
    std::fs::create_dir_all(abs.parent().unwrap()).unwrap();
    std::fs::write(&abs, bytes).unwrap();
    let sha = crate::sha256_bytes(bytes).to_vec();
    let row = AssetUpsert {
        asset: AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: rel,
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: Some(sha),
            name: name.into(),
            ext: ext.into(),
            mime: None,
            width: Some(640.0),
            height: Some(480.0),
            size_bytes: bytes.len() as i64,
            duration_sec: None,
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
            file_mtime_ns: 0,
            star: 4,
            triage: 1,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy,
            extra_json: None,
        },
        folder_ids,
        tags: vec![],
        shadow_tags: vec![],
        person_ids: vec![],
        exif: None,
        ai_meta: None,
        ocr: None,
    };
    st.upsert_assets_batch(&[row], "seed").unwrap();
}

#[test]
fn moodboard_edges_sync_asset_links_tombstones_and_legacy_migration() {
    let (base, mut st) = tmp_store("mb_edges");
    seed_asset(&mut st, "A1", "hero", "png", b"hero_bytes", vec![], 0);
    seed_asset(&mut st, "A2", "ref", "png", b"ref_bytes", vec![], 0);
    seed_asset(&mut st, "A3", "alt", "jpg", b"alt_bytes", vec![], 0);

    st.workflow_mutate_json(
        "moodboard.upsert",
        r#"{"id":"MB1","name":"Warburg Atlas","nodes":[
            {"id":"N1","assetId":"A1","x":0,"y":0,"w":200,"h":200},
            {"id":"N2","assetId":"A2","x":300,"y":0,"w":200,"h":200},
            {"id":"N3","assetId":"A3","x":600,"y":0,"w":200,"h":200}
        ]}"#,
    )
    .unwrap();

    // 1. Upsert with sync_asset_link = true -> auto-creates asset_links + HAS_MOODBOARD_EDGES
    let (_, extra) = st
        .workflow_mutate_with_result_json(
            "moodboard_edge.upsert",
            r#"{"id":"E1","boardId":"MB1","fromNodeId":"N1","toNodeId":"N2","relationKind":"visual_echo","label":"diagonal light","syncAssetLink":true}"#,
        )
        .unwrap();
    assert_eq!(extra.unwrap()["syncedAssetLink"], json!(true));
    let links = st.load_asset_links("A1").unwrap();
    assert_eq!(links.len(), 1);
    assert_eq!(links[0].src_asset_id, "A1");
    assert_eq!(links[0].dst_asset_id, "A2");
    assert_eq!(links[0].link_kind, "related");
    assert!(links[0].meta_json.as_deref().unwrap().contains("\"edgeId\":\"E1\""));
    assert!(
        (st.load_asset_traits_ext("A1").unwrap().unwrap_or(0)
            & trove_types::trait_ext_bits::HAS_MOODBOARD_EDGES)
            != 0
    );

    // 2. Flip sync_asset_link -> false removes synced asset_link & records sync_tombstones
    st.workflow_mutate_json(
        "moodboard_edge.upsert",
        r#"{"id":"E1","boardId":"MB1","fromNodeId":"N1","toNodeId":"N2","relationKind":"visual_echo","syncAssetLink":false}"#,
    )
    .unwrap();
    assert!(st.load_asset_links("A1").unwrap().is_empty());
    let tombs = st.load_sync_tombstones().unwrap();
    assert!(tombs
        .iter()
        .any(|t| t.entity_type == "edge:asset_link" && t.entity_id == "A1" && t.edge_key == "A2:related"));

    // 3. Re-enable sync_asset_link -> clears tombstone; reverse delete via link_assets disables sync_asset_link
    st.workflow_mutate_json(
        "moodboard_edge.upsert",
        r#"{"id":"E1","boardId":"MB1","fromNodeId":"N1","toNodeId":"N2","relationKind":"derived_from","syncAssetLink":true}"#,
    )
    .unwrap();
    assert_eq!(st.load_asset_links("A1").unwrap().len(), 1);
    st.link_assets("A1", "A2", "derived_from", None, true, "unlink")
        .unwrap();
    let edges_after_unlink = st.load_moodboard_edges("MB1").unwrap();
    assert!(!edges_after_unlink[0].sync_asset_link);

    // 4. Delete moodboard_edge with sync_asset_link=1 -> deletes asset_link & records both tombstones
    st.workflow_mutate_json(
        "moodboard_edge.upsert",
        r#"{"id":"E2","boardId":"MB1","fromNodeId":"N2","toNodeId":"N3","relationKind":"related","syncAssetLink":true}"#,
    )
    .unwrap();
    assert_eq!(st.load_asset_links("A3").unwrap().len(), 1);
    st.workflow_mutate_json("moodboard_edge.delete", r#"{"id":"E2"}"#)
        .unwrap();
    assert!(st.load_asset_links("A3").unwrap().is_empty());
    let tombs2 = st.load_sync_tombstones().unwrap();
    assert!(tombs2
        .iter()
        .any(|t| t.entity_type == "edge:moodboard_edge" && t.entity_id == "MB1" && t.edge_key == "E2"));
    assert!(tombs2
        .iter()
        .any(|t| t.entity_type == "edge:asset_link" && t.entity_id == "A2" && t.edge_key == "A3:related"));

    // 5. One-time legacy moodboard_connectors.json batch import (skips orphan nodes & duplicates)
    let (_, mig1) = st
        .workflow_mutate_with_result_json(
            "moodboard_edge.migrate_legacy_connectors",
            r##"{"byBoard":{"MB1":[
                {"id":"c_old_1","fromNodeId":"N2","toNodeId":"N3","label":"legacy link","colorHex":"#F59E0B"},
                {"id":"c_dup_e1","fromNodeId":"N1","toNodeId":"N2","label":"already exists"},
                {"id":"c_orphan","fromNodeId":"N1","toNodeId":"N_GONE","label":"orphan"}
            ]}}"##,
        )
        .unwrap();
    let m1 = mig1.unwrap();
    assert_eq!(m1["imported"], json!(1));
    assert_eq!(m1["skipped"], json!(2));
    assert_eq!(m1["syncedAssetLinks"], json!(1));
    assert_eq!(m1["alreadyMigrated"], json!(false));

    // Second run is idempotent and reports alreadyMigrated=true
    let (_, mig2) = st
        .workflow_mutate_with_result_json(
            "moodboard_edge.migrate_legacy_connectors",
            r#"{"byBoard":{"MB1":[{"id":"c_old_1","fromNodeId":"N2","toNodeId":"N3"}]}}"#,
        )
        .unwrap();
    let m2 = mig2.unwrap();
    assert_eq!(m2["imported"], json!(0));
    assert_eq!(m2["skipped"], json!(1));
    assert_eq!(m2["alreadyMigrated"], json!(true));

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn asset_refs_appearances_and_strict_vault_no_mcp_filtering() {
    let (base, mut st) = tmp_store("refs_priv");
    st.create_folders_batch(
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
                name: "Private Vault".into(),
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
                sort_increase: true,
                ai_indexing_allowed: true,
                mcp_visible: true,
                cloud_ai_allowed: false,
                blueprint_json: None,
                extra_json: None,
            },
            FolderCreate {
                id: "F_NOMCP".into(),
                parent_id: None,
                name: "Client NDA".into(),
                description: String::new(),
                icon: String::new(),
                icon_color: String::new(),
                source: "virtual".into(),
                fs_rel_dir: None,
                sort_order: 3,
                order_by: "GLOBAL".into(),
                sort_increase: true,
                ai_indexing_allowed: true,
                mcp_visible: false,
                cloud_ai_allowed: false,
                blueprint_json: None,
                extra_json: None,
            },
        ],
        "folders",
    )
    .unwrap();
    st.workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
        .unwrap();

    seed_asset(&mut st, "PUB1", "poster", "png", b"pub1", vec!["F_PUB".into()], 0);
    seed_asset(&mut st, "PUB2", "sketch", "png", b"pub2", vec!["F_PUB".into()], 0);
    seed_asset(&mut st, "SEC_V", "secret_vault", "png", b"secv", vec!["F_VAULT_SUB".into()], 0);
    seed_asset(&mut st, "SEC_M", "secret_nomcp", "png", b"secm", vec!["F_NOMCP".into()], 0);

    let shared_uri = "obsidian://vault/brand-spec.md";
    st.workflow_mutate_json(
        "asset_ref.upsert",
        &json!({
            "id": "R_PUB",
            "assetId": "PUB1",
            "refKind": "obsidian_backlink",
            "targetUri": shared_uri,
            "title": "Brand Spec",
            "anchor": {"line": 42}
        })
        .to_string(),
    )
    .unwrap();
    st.workflow_mutate_json(
        "asset_ref.upsert",
        &json!({
            "id": "R_VAULT",
            "assetId": "SEC_V",
            "refKind": "obsidian_backlink",
            "targetUri": shared_uri,
            "title": "Secret Note"
        })
        .to_string(),
    )
    .unwrap();
    st.workflow_mutate_json(
        "asset_ref.upsert",
        &json!({
            "id": "R_NOMCP",
            "assetId": "SEC_M",
            "refKind": "figma_backlink",
            "targetUri": shared_uri,
            "title": "NDA Frame"
        })
        .to_string(),
    )
    .unwrap();

    // Moodboard, Trail, and Links touching PUB1 + PUB2 + SEC_V + SEC_M
    st.workflow_mutate_json(
        "moodboard.upsert",
        r#"{"id":"MB_A","name":"Mood A","nodes":[
            {"id":"NA1","assetId":"PUB1","x":0,"y":0,"w":100,"h":100},
            {"id":"NA2","assetId":"PUB2","x":200,"y":0,"w":100,"h":100},
            {"id":"NA3","assetId":"SEC_V","x":400,"y":0,"w":100,"h":100}
        ]}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "moodboard_edge.upsert",
        r#"{"id":"EA1","boardId":"MB_A","fromNodeId":"NA1","toNodeId":"NA2","syncAssetLink":true}"#,
    )
    .unwrap();
    st.link_assets("PUB1", "SEC_V", "related", None, false, "link_secret")
        .unwrap();
    st.link_assets("PUB1", "SEC_M", "derived_from", None, false, "link_nomcp")
        .unwrap();

    st.workflow_mutate_json("trail.create", r#"{"id":"T1","name":"Color Study"}"#)
        .unwrap();
    st.workflow_mutate_json(
        "trail_step.add",
        r#"{"id":"S1","trailId":"T1","assetId":"PUB1","anchorUri":"trove://a/lib/PUB1?xywh=10,10,50,50","note":"focus"}"#,
    )
    .unwrap();

    // 1. `asset_refs_by_uri:<uri>` returns ONLY PUB1 (zero Vault / NO_MCP leakage!)
    let by_uri = st
        .graph_workflow_get_json(&format!("asset_refs_by_uri:{shared_uri}"))
        .unwrap()
        .unwrap();
    let refs_arr = by_uri["refs"].as_array().unwrap();
    assert_eq!(refs_arr.len(), 1);
    assert_eq!(refs_arr[0]["assetId"], json!("PUB1"));

    // 2. `asset_appearances:PUB1` aggregates moodboard + trail + ref + ONLY public asset link (PUB2)
    let app_pub = st
        .graph_workflow_get_json("asset_appearances:PUB1")
        .unwrap()
        .unwrap();
    assert_eq!(app_pub["filtered"], json!(false));
    assert_eq!(app_pub["moodboards"].as_array().unwrap().len(), 1);
    assert_eq!(app_pub["moodboards"][0]["edgeCount"], json!(1));
    assert_eq!(app_pub["visualTrails"].as_array().unwrap().len(), 1);
    assert_eq!(app_pub["assetRefs"].as_array().unwrap().len(), 1);
    let pub_links = app_pub["assetLinks"].as_array().unwrap();
    assert_eq!(pub_links.len(), 1, "secret Vault/NO_MCP peers must be stripped: {pub_links:?}");
    assert_eq!(pub_links[0]["peerAssetId"], json!("PUB2"));

    // 3. `asset_appearances` on Vault or NO_MCP asset returns empty & filtered=true
    for secret_id in ["SEC_V", "SEC_M"] {
        let app_sec = st
            .graph_workflow_get_json(&format!("asset_appearances:{secret_id}"))
            .unwrap()
            .unwrap();
        assert_eq!(app_sec["filtered"], json!(true));
        assert!(app_sec["moodboards"].as_array().unwrap().is_empty());
        assert!(app_sec["visualTrails"].as_array().unwrap().is_empty());
        assert!(app_sec["assetRefs"].as_array().unwrap().is_empty());
        assert!(app_sec["assetLinks"].as_array().unwrap().is_empty());
    }

    // 4. `asset_ref.delete` records tombstone & clears HAS_EXTERNAL_REFS
    st.workflow_mutate_json("asset_ref.delete", r#"{"id":"R_PUB"}"#)
        .unwrap();
    assert!(st.load_asset_refs("PUB1").unwrap().is_empty());
    assert_eq!(
        st.load_asset_traits_ext("PUB1").unwrap().unwrap_or(0)
            & trove_types::trait_ext_bits::HAS_EXTERNAL_REFS,
        0
    );

    let _ = std::fs::remove_dir_all(&base);
}

#[test]
fn visual_trails_branching_updates_cycle_guard_and_preservation_summary() {
    let (base, mut st) = tmp_store("trails_pres");
    seed_asset(&mut st, "P1", "master", "png", b"png_data_ok", vec![], 0);
    seed_asset(&mut st, "P2", "design", "psd", b"psd_data_corrupt", vec![], 0);
    seed_asset(&mut st, "P3", "oldclip", "flv", b"flv_legacy", vec![], 0);
    seed_asset(&mut st, "P4", "rawshot", "cr3", b"cr3_raw", vec![], 0);

    // Create branchable visual trail: S1 -> {S2, S3}, S2 -> S4
    st.workflow_mutate_json(
        "trail.create",
        r#"{"id":"TR_BR","name":"Lighting Branches","description":"v1"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "trail.update",
        r#"{"id":"TR_BR","name":"Lighting Branches v2","description":"updated"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "trail_step.add",
        r#"{"id":"S1","trailId":"TR_BR","assetId":"P1","anchorUri":"trove://a/lib/P1","note":"root"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "trail_step.add",
        r#"{"id":"S2","trailId":"TR_BR","parentStepId":"S1","assetId":"P2","anchorUri":"trove://a/lib/P2?xywh=0,0,50,50","note":"branch A"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "trail_step.add",
        r#"{"id":"S3","trailId":"TR_BR","parentStepId":"S1","assetId":"P3","anchorUri":"trove://a/lib/P3?t=1.0,4.5","note":"branch B"}"#,
    )
    .unwrap();
    st.workflow_mutate_json(
        "trail_step.add",
        r#"{"id":"S4","trailId":"TR_BR","parentStepId":"S2","assetId":"P4","note":"leaf A1"}"#,
    )
    .unwrap();

    // Cycle attempt (making S1 a child of S4) MUST fail!
    let cycle_err = st.workflow_mutate_json(
        "trail_step.update",
        r#"{"id":"S1","parentStepId":"S4"}"#,
    );
    assert!(cycle_err.is_err(), "parent_step_id cycle must be rejected");

    // Update S3 note + verify `trails` and `trail:TR_BR` tree structure
    st.workflow_mutate_json(
        "trail_step.update",
        r#"{"id":"S3","note":"branch B refined"}"#,
    )
    .unwrap();
    let list_val = st.graph_workflow_get_json("trails").unwrap().unwrap();
    assert_eq!(list_val["trails"][0]["name"], json!("Lighting Branches v2"));
    assert_eq!(list_val["trails"][0]["stepCount"], json!(4));
    assert_eq!(list_val["trails"][0]["branchCount"], json!(2));

    let detail = st.graph_workflow_get_json("trail:TR_BR").unwrap().unwrap();
    assert_eq!(detail["steps"].as_array().unwrap().len(), 4);
    assert_eq!(detail["tree"].as_array().unwrap().len(), 1);
    assert_eq!(detail["tree"][0]["children"].as_array().unwrap().len(), 2);

    // Corrupt P2 on disk to test live `preservation.record_scrub(runBitRotCheck: true)`!
    let p2_rel = crate::managed_media_rel_path("P2", "design", "psd");
    let p2_abs = st.resolve_asset_abs_path("managed", &p2_rel).unwrap();
    std::fs::write(&p2_abs, b"BIT_ROT_CORRUPTED").unwrap();

    let (_, scrub_res) = st
        .workflow_mutate_with_result_json(
            "preservation.record_scrub",
            r#"{"runBitRotCheck":true}"#,
        )
        .unwrap();
    let sr = scrub_res.unwrap();
    assert_eq!(sr["recorded"], json!(4));
    assert_eq!(sr["okCount"], json!(3));
    assert_eq!(sr["corruptedCount"], json!(1));

    // Record C2PA trust statuses (verified on P1, tampered on P3) via preservation.record_scrub
    st.workflow_mutate_json(
        "preservation.record_scrub",
        r#"{"entries":[
            {"assetId":"P1","status":"ok","c2paTrustStatus":"verified","preservationTier":2},
            {"assetId":"P3","status":"ok","c2paTrustStatus":"tampered"}
        ]}"#,
    )
    .unwrap();

    let sum = st
        .graph_workflow_get_json("preservation_summary")
        .unwrap()
        .unwrap();
    assert_eq!(sum["totalAssets"], json!(4));
    assert_eq!(sum["scrubbedAssets"], json!(4));
    assert_eq!(sum["okCount"], json!(3));
    assert_eq!(sum["corruptedCount"], json!(1));
    assert_eq!(sum["corruptedAssetIds"], json!(["P2"]));
    assert_eq!(sum["c2paVerified"], json!(1));
    assert_eq!(sum["c2paTampered"], json!(1));
    assert_eq!(sum["formatLow"]["assetCount"], json!(1)); // png
    assert_eq!(sum["formatModerate"]["assetCount"], json!(1)); // cr3
    assert_eq!(sum["formatHigh"]["assetCount"], json!(1)); // psd
    assert_eq!(sum["formatLegacy"]["assetCount"], json!(1)); // flv
    let at_risk = sum["atRiskFormats"].as_array().unwrap();
    assert_eq!(at_risk[0]["ext"], json!("flv"));
    assert_eq!(at_risk[0]["risk"], json!("legacy"));
    assert_eq!(at_risk[1]["ext"], json!("psd"));
    assert_eq!(at_risk[1]["risk"], json!("high"));

    let p2_detail = st
        .graph_workflow_get_json("preservation:P2")
        .unwrap()
        .unwrap();
    assert_eq!(p2_detail["lastScrubStatus"], json!("corrupted"));
    assert_eq!(p2_detail["formatObsolescence"]["risk"], json!("high"));
    assert_eq!(
        p2_detail["formatObsolescence"]["recommendedTarget"],
        json!("tiff/png")
    );

    // Delete trail step & trail
    st.workflow_mutate_json("trail_step.delete", r#"{"id":"S4"}"#)
        .unwrap();
    assert_eq!(st.load_trail_steps("TR_BR").unwrap().len(), 3);
    st.workflow_mutate_json("trail.delete", r#"{"id":"TR_BR"}"#)
        .unwrap();
    assert!(st.load_visual_trails().unwrap().is_empty());

    let _ = std::fs::remove_dir_all(&base);
}
