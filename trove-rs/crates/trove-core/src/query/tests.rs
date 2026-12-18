use super::*;
use crate::test_support::{make_asset_row, make_folder, make_upsert, unique_temp_path};
use std::fs;
use std::path::PathBuf;

fn make_query_test_lib() -> PathBuf {
    let dir = unique_temp_path("trove_query_neg", "");
    fs::create_dir_all(dir.join("images")).unwrap();
    fs::write(
        dir.join("metadata.json"),
        r#"{"folders":[{"id":"f1","name":"Design Assets","children":[]},{"id":"f2","name":"Archive","children":[]}]}"#,
    )
    .unwrap();

    let items = [
        ("i1", "Banner Hero", "png", r#"["f1"]"#, r#"["hero","web"]"#, 5, 1000i64),
        ("i2", "Photo Raw", "jpg", r#"["f1"]"#, r#"["photo"]"#, 3, 2000i64),
        ("i3", "Draft Note", "svg", r#"["f2"]"#, r#"["draft","web"]"#, 1, 3000i64),
    ];
    for (id, name, ext, folders, tags, star, btime) in items {
        let idir = dir.join("images").join(format!("{id}.info"));
        fs::create_dir_all(&idir).unwrap();
        fs::write(
            idir.join("metadata.json"),
            format!(
                r#"{{"id":"{id}","name":"{name}","ext":"{ext}","folders":{folders},"tags":{tags},"star":{star},"btime":{btime},"width":800,"height":600}}"#
            ),
        )
        .unwrap();
    }
    dir
}

#[test]
fn indexed_pages_agree_with_record_queries() {
    let dir = make_query_test_lib();
    let lib = Library::open(&dir, None).unwrap();
    fs::remove_dir_all(dir).unwrap();
    for sort in ["btime_desc", "name_asc", "random", "star_desc"] {
        for (offset, limit) in [(0, None), (1, Some(2)), (0, Some(0)), (usize::MAX, Some(1))] {
            let p = QueryParams { sort, offset, limit, need_bytes: true, ..Default::default() };
            let (rows, total, bytes) = query_v2_filtered(&lib, &p, None, None, None, 0);
            let page = query_v2_indices(&lib, &p, None, None, None, 0);
            assert_eq!(page, (rows.iter().map(|r| r.order_pos).collect(), total, bytes));
        }
    }
}

#[test]
fn filtered_default_order_keeps_ties_pages_and_totals() {
    let dir = make_query_test_lib();
    let mut lib = Library::open(&dir, None).unwrap();
    fs::remove_dir_all(dir).unwrap();
    lib.records = (0..259).map(|i| {
        let mut rec = ItemRecord::placeholder();
        rec.id = format!("a{i}");
        rec.item_uid = crate::record::item_uid_for_id(&rec.id);
        rec.set_name_and_lower(format!("asset {i}"));
        rec.btime = Some((i * 17) % 11);
        rec.size = Some(i * 10);
        rec.is_deleted = i % 13 == 0;
        if i % 7 == 0 {
            rec.base_privacy_flags = crate::record::PRIVACY_NO_MCP;
        }
        if i % 3 != 0 {
            rec.tags.push("hero".into());
        }
        if i % 4 == 0 {
            rec.folders.push("f1".into());
        }
        rec
    }).collect();
    lib.reindex();

    let params = QueryParams {
        sort: "btime_desc",
        tag: Some("hero"),
        need_bytes: true,
        ..Default::default()
    };
    let excluded = HashSet::from(["a4".to_string(), "a64".to_string(), "a256".to_string()]);
    let check = |lib: &Library, p: &QueryParams| {
        let mut expected: Vec<_> = lib.records.iter()
            .filter(|r| !p.mcp_context || r.order_pos % 7 != 0)
            .filter(|r| p.include_deleted || !r.is_deleted)
            .filter(|r| !r.tags.is_empty() && !excluded.contains(&r.id))
            .filter(|r| p.folder.is_none() || !r.folders.is_empty())
            .filter(|r| p.q.is_none() || r.name.contains('2'))
            .collect();
        expected.sort_by_key(|r| (std::cmp::Reverse(r.btime), r.order_pos));
        let all_bytes: u64 = expected.iter().map(|r| r.size.unwrap() as u64).sum();
        let (rows, total, bytes) = query_v2_filtered(lib, p, None, Some(&excluded), None, 0);
        let indexed = query_v2_indices(lib, p, None, Some(&excluded), None, 0);
        assert_eq!(indexed, (rows.iter().map(|r| r.order_pos).collect(), total, bytes));
        assert_eq!((total, bytes), (expected.len(), all_bytes));
        let page = expected.iter().skip(p.offset).take(p.limit.unwrap_or(usize::MAX));
        assert!(rows.iter().map(|r| r.order_pos).eq(page.map(|r| r.order_pos)));
    };
    check(&lib, &params);
    lib.default_alive_indices();
    check(&lib, &params);
    for (offset, limit) in [(0, 0), (0, 1), (5, 7), (11, usize::MAX), (usize::MAX, 3)] {
        check(&lib, &QueryParams {
            folder: Some("f1"), offset, limit: Some(limit),
            ..params.clone()
        });
    }
    check(&lib, &QueryParams { q: Some("2"), ..params.clone() });
    check(&lib, &QueryParams { include_deleted: true, ..params.clone() });
    check(&lib, &QueryParams { mcp_context: true, ..params.clone() });
    for direction in [-1, 1] {
        for r in &mut lib.records {
            r.btime = Some(direction * r.order_pos as i64);
        }
        lib.reindex();
        lib.default_alive_indices();
        check(&lib, &params);
    }
}

#[test]
fn default_order_tracks_edits_deletions_and_swap_removal() {
    let dir = make_query_test_lib();
    let mut lib = Library::open(&dir, None).unwrap();
    let mut rec = Library::load_records_from_disk(&dir, &["i2".into()]).pop().unwrap();
    fs::remove_dir_all(dir).unwrap();
    let ids = |lib: &Library| {
        lib.query(&QueryParams::default()).0.iter().map(|r| r.id.clone()).collect::<Vec<_>>()
    };
    assert_eq!(ids(&lib), ["i3", "i2", "i1"]);
    rec.set_name_and_lower("renamed".into());
    rec.tags.push("hero".into());
    lib.apply_records_batch(vec![rec], false);
    assert!(lib.cached_default_order().is_some());
    assert_eq!(ids(&lib), ["i3", "i2", "i1"]);
    let update = |id: &str, time, deleted| {
        let mut rec = ItemRecord::placeholder();
        rec.id = id.into();
        rec.item_uid = crate::record::item_uid_for_id(id);
        rec.btime = Some(time);
        rec.is_deleted = deleted;
        rec
    };
    lib.apply_records_batch(vec![update("i2", 4000, false)], false);
    assert_eq!(ids(&lib), ["i2", "i3", "i1"]);
    lib.apply_records_batch(vec![update("i2", 4000, true)], false);
    assert_eq!(ids(&lib), ["i3", "i1"]);
    lib.apply_records_batch(vec![update("i2", 4000, false)], false);
    assert_eq!(ids(&lib), ["i2", "i3", "i1"]);
    lib.apply_records_batch(vec![update("i4", 1500, false)], false);
    assert_eq!(ids(&lib), ["i2", "i3", "i4", "i1"]);
    lib.apply_delta_batch(crate::library::LibraryDeltaBatch {
        deleted_ids: vec!["i3".into()],
        ..Default::default()
    });
    assert_eq!(ids(&lib), ["i2", "i4", "i1"]);
}

#[test]
fn leading_dash_negation_matches_unequal_operator() {
    let dir = make_query_test_lib();
    let lib = Library::open(&dir, None).unwrap();

    let ids_of = |q: &str| -> Vec<String> {
        let (rows, _, _) = query_ex(&lib, &QueryParams { q: Some(q), sort: "btime_asc", ..Default::default() });
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    // -tag:xxx == tag!=xxx
    assert_eq!(ids_of("-tag:web"), vec!["i2"]);
    assert_eq!(ids_of("-tag:web"), ids_of("tag!=web"));

    // -ext:png == ext!=png
    assert_eq!(ids_of("-ext:png"), vec!["i2", "i3"]);
    assert_eq!(ids_of("-ext:png"), ids_of("ext!=png"));

    // -folder:xxx (by ID or quoted name) == folder!=xxx
    assert_eq!(ids_of("-folder:f1"), vec!["i3"]);
    assert_eq!(ids_of("-folder:f1"), ids_of("folder!=f1"));
    assert_eq!(ids_of(r#"-folder:"Design Assets""#), vec!["i3"]);

    // Combined positive + negative filters (ensuring negative token does not hijack inverted index)
    assert_eq!(ids_of("tag:web -ext:png"), vec!["i3"]);
    assert_eq!(ids_of("folder:f1 -tag:hero"), vec!["i2"]);

    // Numeric and name negations
    assert_eq!(ids_of("-star>=4"), vec!["i2", "i3"]);
    assert_eq!(ids_of("-star:3"), vec!["i1", "i3"]);
    assert_eq!(ids_of("-name:draft"), vec!["i1", "i2"]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn m4_fts5_and_short_cjk_fallback_zero_loss() {
    let dir = unique_temp_path("trove_query_fts", ".trovelib");
    let _ = fs::remove_dir_all(&dir);

    let mut store = trove_store::Store::create_managed(&dir, "FtsTest").unwrap();
    let items = [
        ("F1", "UI 设计规范", "png", vec!["设计", "ui"], "移动端界面"),
        ("F2", "赛博朋克霓虹雨夜", "jpg", vec!["cyberpunk", "设计"], "概念海报"),
        ("F3", "普通风景摄影", "webp", vec!["landscape"], "富士胶片"),
        ("F4", "deleted_cyberpunk_item", "png", vec!["cyberpunk"], ""),
    ];
    let mut upserts = Vec::new();
    for (idx, (id, name, ext, tags, ann)) in items.into_iter().enumerate() {
        upserts.push(trove_store::AssetUpsert {
            tags: tags.into_iter().map(str::to_string).collect(),
            ..make_upsert(trove_store::AssetRow {
                width: Some(800.0),
                height: Some(600.0),
                btime_ms: 1000 + idx as i64 * 100,
                mtime_ms: 1000 + idx as i64 * 100,
                star: 3,
                is_deleted: id == "F4",
                annotation: ann.into(),
                ..make_asset_row(id, name, ext)
            })
        });
    }
    store.upsert_assets_batch(&upserts, "seed").unwrap();
    drop(store);

    let mut lib = Library::open(&dir, None).unwrap();
    let run_q = |l: &Library, q: &str| -> Vec<String> {
        let (rows, _, _) = query_ex(
            l,
            &QueryParams {
                q: Some(q),
                sort: "btime_asc",
                ..Default::default()
            },
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    // Baseline brute-force results BEFORE FTS5 is built
    let queries = [
        ("设", vec!["F1", "F2"]),              // 1-char CJK
        ("设计", vec!["F1", "F2"]),            // 2-char CJK (< 3 chars iron law!)
        ("ui", vec!["F1"]),                    // 2-char ASCII
        ("赛博朋克", vec!["F2"]),               // 4-char CJK (FTS5 eligible)
        ("cyberpunk", vec!["F2"]),             // >=3 ASCII (must still exclude deleted F4!)
        ("设计 cyberpunk", vec!["F2"]),        // Mixed <3 CJK + >=3 ASCII!
        ("富士胶片", vec!["F3"]),               // annotation match via FTS5
        ("不存在的关键词", vec![]),              // 0 hits
    ];
    for (q, expected) in &queries {
        assert_eq!(run_q(&lib, q), *expected, "pre-FTS mismatch for q={q}");
    }

    // Enable FTS5 on demand and re-verify 100% parity
    assert!(lib.ensure_fts_index().unwrap());
    for (q, expected) in &queries {
        assert_eq!(run_q(&lib, q), *expected, "post-FTS mismatch for q={q}");
    }

    // Live mutation stays synced in FTS5
    let rep = {
        let mut st = lib.store.as_ref().unwrap().lock().unwrap();
        st.update_assets_batch(
            &[trove_store::AssetPatch {
                asset_id: "F3".into(),
                annotation: Some("新增赛博朋克测试备注".into()),
                ..Default::default()
            }],
            "update-ann",
        )
        .unwrap()
    };
    lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history)).unwrap();
    assert_eq!(run_q(&lib, "赛博朋克"), vec!["F2", "F3"]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v080_query_dsl_v2_or_parens_ontology_fts_ocr_and_count_only() {
    let dir = unique_temp_path("trove_query_v080", ".trovelib");
    let _ = fs::remove_dir_all(&dir);

    let mut store = trove_store::Store::create_managed(&dir, "DslV2").unwrap();
    // Set up tag ontology: synonym "car" -> "vehicle", parent "vehicle" -> child "sedan"
    store
        .conn()
        .execute(
            "INSERT OR REPLACE INTO tag_synonyms(alias_lower, canonical) VALUES ('car', 'vehicle')",
            [],
        )
        .unwrap();
    store
        .conn()
        .execute(
            "INSERT OR REPLACE INTO tag_parents(child_lower, parent_canonical) VALUES ('sedan', 'vehicle')",
            [],
        )
        .unwrap();

    let mk_row = |id: &str, name: &str, ext: &str, star: i64, triage: i64, dur: Option<f64>, rgb: Option<i64>| {
        trove_store::AssetRow {
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 4096,
            duration_sec: dur,
            star,
            triage,
            dominant_rgb: rgb,
            ..make_asset_row(id, name, ext)
        }
    };

    let upserts = vec![
        trove_store::AssetUpsert {
            tags: vec!["sedan".into(), "portrait".into()],
            ai_meta: Some(trove_store::AssetAiMetaRow {
                asset_id: "Q1".into(),
                generator: Some("ComfyUI".into()),
                prompt: "red sports car in rain".into(),
                negative_prompt: String::new(),
                model_name: Some("flux1-dev".into()),
                model_hash: None,
                sampler: Some("dpmpp_2m".into()),
                scheduler: None,
                seed: Some("987654321".into()),
                steps: Some(30),
                cfg_scale: Some(7.5),
                loras_json: Some(r#"["detail_tweaker:0.8","film_grain:0.5"]"#.into()),
                workflow_json: None,
                raw_params_text: None,
            }),
            ocr: Some(trove_store::AssetOcrRow {
                asset_id: "Q1".into(),
                text: "Invoice Number 2026-ALPHA".into(),
                lang: Some("en".into()),
                updated_at_ms: 1000,
                empty_stamp: None,
            }),
            ..make_upsert(mk_row("Q1", "AI Portrait", "png", 5, 1, None, Some(0x00EE2222)))
        },
        trove_store::AssetUpsert {
            tags: vec!["street".into()],
            exif: Some(trove_store::AssetExifRow {
                asset_id: "Q2".into(),
                camera: Some("Fujifilm X-T5".into()),
                lens: Some("XF 35mm F1.4 R".into()),
                iso: Some(1600.0),
                aperture: Some(1.4),
                focal_length: Some(35.0),
                shutter_sec: Some(0.004),
                taken_at_ms: Some(1_735_689_600_000), // 2025-01-01
                orientation: Some(1),
                color_space: Some("Display P3".into()),
                gps_lat: Some(35.68),
                gps_lon: Some(139.76),
                raw_exif_json: None,
            }),
            ..make_upsert(mk_row("Q2", "Street Photo", "jpg", 4, 2, Some(125.0), Some(0x002244EE)))
        },
        trove_store::AssetUpsert {
            tags: vec!["prop".into()],
            ..make_upsert(mk_row("Q3", "GLB Asset", "glb", 2, 0, None, Some(0x0022CC44)))
        },
    ];
    store.upsert_assets_batch(&upserts, "seed v080").unwrap();
    store.ensure_fts_index().unwrap();
    drop(store);

    let lib = Library::open(&dir, None).unwrap();
    assert!(!lib.ocr_overlay_dirty);

    let ids_of = |q: &str| -> Vec<String> {
        let (rows, total, _) = query_ex(
            &lib,
            &QueryParams {
                q: Some(q),
                sort: "name_asc",
                ..Default::default()
            },
        );
        assert_eq!(
            total,
            query_count_only(&lib, &QueryParams { q: Some(q), ..Default::default() })
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    // 1. Tag ontology expansion: car -> vehicle -> {vehicle, sedan}
    assert_eq!(ids_of("tag:car"), vec!["Q1"]);
    assert_eq!(ids_of("tag:vehicle"), vec!["Q1"]);
    assert_eq!(
        query_count_only(&lib, &QueryParams { tag: Some("car"), ..Default::default() }),
        1
    );

    // 2. Boolean OR & parentheses & negation
    assert_eq!(ids_of("(ext:png OR ext:glb)"), vec!["Q1", "Q3"]);
    assert_eq!(ids_of("(ext:png OR ext:jpg) -(triage:reject)"), vec!["Q1"]);
    assert_eq!(ids_of("lora:detail_tweaker steps>=25 cfg>=7 seed:987654"), vec!["Q1"]);
    assert_eq!(ids_of("sampler:dpmpp triage:pick color:#ee2222"), vec!["Q1"]);
    assert_eq!(ids_of("lens:35mm iso>=800 aperture<=f/2.0 duration>2m"), vec!["Q2"]);
    assert_eq!(ids_of("type:3d"), vec!["Q3"]);

    // 3. FTS5 + OCR (stored in SQLite fts_assets -> NOT short-circuited!)
    assert_eq!(ids_of("2026-ALPHA"), vec!["Q1"]);

    // 4. Smart folder AI/EXIF/OKLab + tag ontology condition
    let sf_cond = serde_json::json!([{
        "match": "AND",
        "rules": [
            {"property": "lora", "method": "union", "value": ["detail_tweaker"]},
            {"property": "tags", "method": "union", "value": ["car"]},
            {"property": "triage", "method": "equal", "value": "pick"},
            {"property": "color", "method": "similar", "value": "#f02020"}
        ]
    }]);
    assert_eq!(
        query_count_only(
            &lib,
            &QueryParams {
                conditions: Some(&sf_cond),
                ..Default::default()
            }
        ),
        1
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn phase2_audio_dsl_v3_camelot_ucs_sort_and_conditions() {
    assert!(
        std::mem::size_of::<crate::ItemRecord>() <= 440,
        "ItemRecord size {} exceeded 440B budget",
        std::mem::size_of::<crate::ItemRecord>()
    );
    let dir = std::env::temp_dir().join(format!("trove_p2_audio_q_{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    let mut store = trove_store::Store::create_managed(&dir, "AudioQ").unwrap();

    let mk_audio = |id: &str, name: &str| {
        make_upsert(trove_store::AssetRow {
            mime: Some("audio/wav".into()),
            size_bytes: 100_000,
            duration_sec: Some(4.0),
            ..make_asset_row(id, name, "wav")
        })
    };

    let upserts = vec![
        mk_audio("A1", "EXPLBoom_Vendor_Cinematic"),
        mk_audio("A2", "MUSCDrum_Loop_128"),
        mk_audio("A3", "RAINHvy_Storm"),
    ];
    store.upsert_assets_batch(&upserts, "seed audio").unwrap();
    let enrichments = vec![
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "A1".into(),
            domain: trove_types::AssetDomain::AudioSound as u8,
            subtype: trove_types::AssetSubtype::AudioTrack as u8,
            card_grammar: trove_types::CardGrammar::AudioWaveform as u8,
            traits: trove_types::trait_bits::AUDIO_WAVEFORM | trove_types::trait_bits::HAS_BPM_KEY,
            frame_count: 1,
            domain_meta: Some(trove_store::AssetDomainMetaRow {
                asset_id: "A1".into(),
                audio_bpm: Some(95.0),
                audio_key: Some("8A".into()), // A minor
                audio_lufs: Some(-14.2),
                audio_ucs_cat: Some("EXPLBoom".into()),
                ..Default::default()
            }),
            ..Default::default()
        },
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "A2".into(),
            domain: trove_types::AssetDomain::AudioSound as u8,
            subtype: trove_types::AssetSubtype::AudioTrack as u8,
            card_grammar: trove_types::CardGrammar::AudioWaveform as u8,
            traits: trove_types::trait_bits::AUDIO_WAVEFORM | trove_types::trait_bits::HAS_BPM_KEY,
            frame_count: 1,
            domain_meta: Some(trove_store::AssetDomainMetaRow {
                asset_id: "A2".into(),
                audio_bpm: Some(128.0),
                audio_key: Some("8B".into()), // C major
                audio_lufs: Some(-9.5),
                audio_ucs_cat: Some("MUSCDrum".into()),
                ..Default::default()
            }),
            ..Default::default()
        },
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "A3".into(),
            domain: trove_types::AssetDomain::AudioSound as u8,
            subtype: trove_types::AssetSubtype::AudioTrack as u8,
            card_grammar: trove_types::CardGrammar::AudioWaveform as u8,
            traits: trove_types::trait_bits::AUDIO_WAVEFORM,
            frame_count: 1,
            domain_meta: Some(trove_store::AssetDomainMetaRow {
                asset_id: "A3".into(),
                audio_bpm: None,
                audio_key: None,
                audio_lufs: Some(-22.0),
                audio_ucs_cat: Some("RAINHvy".into()),
                ..Default::default()
            }),
            ..Default::default()
        },
    ];
    store
        .apply_v3_import_enrichments("managed", &enrichments, &[])
        .unwrap();
    drop(store);

    let lib = Library::open(&dir, None).unwrap();
    let ids_of = |q: &str, sort: &str| -> Vec<String> {
        let (rows, total, _) = query_ex(
            &lib,
            &QueryParams {
                q: if q.is_empty() { None } else { Some(q) },
                sort,
                ..Default::default()
            },
        );
        assert_eq!(
            total,
            query_count_only(
                &lib,
                &QueryParams {
                    q: if q.is_empty() { None } else { Some(q) },
                    ..Default::default()
                }
            )
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    // BPM comparisons & ranges
    assert_eq!(ids_of("bpm:128", "name_asc"), vec!["A2"]);
    assert_eq!(ids_of("bpm>=120", "name_asc"), vec!["A2"]);
    assert_eq!(ids_of("bpm<=100", "name_asc"), vec!["A1"]);
    assert_eq!(ids_of("bpm:90..130", "bpm_asc"), vec!["A1", "A2"]);
    assert_eq!(ids_of("bpm:90-100", "name_asc"), vec!["A1"]);

    // Key matching (both standard names and Camelot Wheel)
    assert_eq!(ids_of("key:Am", "name_asc"), vec!["A1"]);
    assert_eq!(ids_of("key:8A", "name_asc"), vec!["A1"]);
    assert_eq!(ids_of("key:C", "name_asc"), vec!["A2"]);

    // LUFS & UCS (exact CatID + UCS v8.2 human category label)
    assert_eq!(ids_of("lufs<=-14", "name_asc"), vec!["A1", "A3"]);
    assert_eq!(ids_of("lufs:-16..-12", "name_asc"), vec!["A1"]);
    assert_eq!(ids_of("ucs:EXPLBoom", "name_asc"), vec!["A1"]);
    assert_eq!(ids_of("ucs:explosion", "name_asc"), vec!["A1"]);
    assert_eq!(ids_of("ucs:rain", "name_asc"), vec!["A3"]);

    // Sort: bpm_asc / bpm_desc keep NULL BPM last!
    assert_eq!(ids_of("", "bpm_asc"), vec!["A1", "A2", "A3"]);
    assert_eq!(ids_of("", "bpm_desc"), vec!["A2", "A1", "A3"]);
    assert_eq!(ids_of("", "lufs_desc"), vec!["A2", "A1", "A3"]);

    // Smart-folder conditions: bpm, audioKey, audioLufs, audioUcs
    let cond = serde_json::json!([{
        "match": "AND",
        "rules": [
            {"property": "bpm", "method": "between", "value": [90, 100]},
            {"property": "audioKey", "method": "equal", "value": "A minor"},
            {"property": "audioLufs", "method": "<=", "value": [-14.0]},
            {"property": "audioUcs", "method": "contain", "value": "EXPL"}
        ]
    }]);
    let (rows, total, _) = query_ex(
        &lib,
        &QueryParams {
            conditions: Some(&cond),
            ..Default::default()
        },
    );
    assert_eq!(total, 1);
    assert_eq!(rows[0].id, "A1");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn phase3_4_dsl_v3_spatial_aigc_code_doc_site_and_sorts() {
    use crate::library::Library;
    use std::fs;
    use trove_store::{AssetDomainMetaRow, Store};

    let dir = unique_temp_path("trove_phase34_dsl", ".trovelib");
    fs::create_dir_all(&dir).unwrap();
    let mut store = Store::create_managed(&dir, "P34Q").unwrap();

    let mk = |id: &str, name: &str, ext: &str, url: &str| {
        make_upsert(trove_store::AssetRow {
            url: url.into(),
            ..make_asset_row(id, name, ext)
        })
    };

    let upserts = vec![
        mk("M1", "HeroMesh", "glb", "https://sketchfab.com/models/hero"),
        mk("M2", "LowPolyCube", "obj", "https://github.com/org/repo"),
        mk("M3", "ShortGuide", "epub", "https://docs.github.com/guide"),
    ];
    store.upsert_assets_batch(&upserts, "seed p34").unwrap();
    let enrichments = vec![
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "M1".into(),
            domain: trove_types::AssetDomain::Spatial3d as u8,
            subtype: trove_types::AssetSubtype::MeshModel as u8,
            card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
            traits: trove_types::trait_bits::SCENE_3D | trove_types::trait_bits::PBR_MATERIAL,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: "M1".into(),
                mesh_triangles: Some(42_000),
                pbr_slots_mask: 0b0011, // albedo + normal
                ..Default::default()
            }),
            ..Default::default()
        },
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "M2".into(),
            domain: trove_types::AssetDomain::Spatial3d as u8,
            subtype: trove_types::AssetSubtype::MeshModel as u8,
            card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
            traits: trove_types::trait_bits::SCENE_3D,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: "M2".into(),
                mesh_triangles: Some(1_200),
                aigc_arch: Some("sdxl".into()),
                code_lang: Some("rust".into()),
                page_count: Some(24),
                ..Default::default()
            }),
            ..Default::default()
        },
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "M3".into(),
            domain: trove_types::AssetDomain::TextCode as u8,
            subtype: trove_types::AssetSubtype::EbookComic as u8,
            card_grammar: trove_types::CardGrammar::TypoText as u8,
            traits: trove_types::trait_bits::EBOOK_SPREAD,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: "M3".into(),
                page_count: Some(8),
                ..Default::default()
            }),
            ..Default::default()
        },
    ];
    store
        .apply_v3_import_enrichments("managed", &enrichments, &[])
        .unwrap();
    drop(store);

    let lib = Library::open(&dir, None).unwrap();
    let ids_of = |q: &str, sort: &str| -> Vec<String> {
        let (rows, total, _) = query_ex(
            &lib,
            &QueryParams {
                q: if q.is_empty() { None } else { Some(q) },
                sort,
                ..Default::default()
            },
        );
        assert_eq!(
            total,
            query_count_only(
                &lib,
                &QueryParams {
                    q: if q.is_empty() { None } else { Some(q) },
                    ..Default::default()
                }
            )
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    assert_eq!(ids_of("tris>=10000", "name_asc"), vec!["M1"]);
    assert_eq!(ids_of("tris:1000..5000", "name_asc"), vec!["M2"]);
    assert_eq!(ids_of("pbr:normal", "name_asc"), vec!["M1"]);
    assert_eq!(ids_of("arch:sdxl", "name_asc"), vec!["M2"]);
    assert_eq!(ids_of("lang:rust", "name_asc"), vec!["M2"]);
    assert_eq!(ids_of("pages>=10", "name_asc"), vec!["M2"]);
    assert_eq!(ids_of("site:github.com", "name_asc"), vec!["M2", "M3"]);

    // Sorts keep NULLs last
    assert_eq!(ids_of("", "tris_desc"), vec!["M1", "M2", "M3"]);
    assert_eq!(ids_of("", "tris_asc"), vec!["M2", "M1", "M3"]);
    assert_eq!(ids_of("", "pages_asc"), vec!["M3", "M2", "M1"]);
    assert_eq!(ids_of("", "pages_desc"), vec!["M2", "M3", "M1"]);

    // Smart-folder conditions
    let cond = serde_json::json!([{
        "match": "AND",
        "rules": [
            {"property": "meshTriangles", "method": ">=", "value": [10000]},
            {"property": "pbrSlots", "method": "intersection", "value": ["normal"]}
        ]
    }]);
    let (rows, total, _) = query_ex(
        &lib,
        &QueryParams {
            conditions: Some(&cond),
            ..Default::default()
        },
    );
    assert_eq!(total, 1);
    assert_eq!(rows[0].id, "M1");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn wave1_video_dsl_ai_seed_and_live_video_bookmark_search_with_fts() {
    use std::fs;
    use trove_store::{AssetAiMetaRow, AssetDomainMetaRow, AssetRow, AssetUpsert, Store};

    let dir = unique_temp_path("trove_q_wave1", ".trovelib");
    let mut store = Store::create_managed(&dir, "QWave1").unwrap();
    store.ensure_fts_index().unwrap();

    let mk = |id: &str, name: &str, ext: &str, w: f64, h: f64, dur: Option<f64>, ai: Option<AssetAiMetaRow>| AssetUpsert {
        ai_meta: ai,
        ..make_upsert(AssetRow {
            rel_path: format!("00/{id}__{name}.{ext}"),
            width: Some(w),
            height: Some(h),
            size_bytes: 5_000_000,
            duration_sec: dur,
            star: 4,
            ..make_asset_row(id, name, ext)
        })
    };

    store
        .upsert_assets_batch(
            &[
                mk("V1", "cine_shot", "mov", 3840.0, 2160.0, Some(12.0), None),
                mk("V2", "vertical_reel", "mp4", 1080.0, 1920.0, Some(6.0), None),
                mk(
                    "A1",
                    "ai_render",
                    "png",
                    1024.0,
                    1024.0,
                    None,
                    Some(AssetAiMetaRow {
                        asset_id: "A1".into(),
                        generator: Some("ComfyUI".into()),
                        prompt: "volumetric fog".into(),
                        negative_prompt: String::new(),
                        model_name: Some("flux1".into()),
                        model_hash: None,
                        sampler: Some("dpmpp_2m_sde".into()),
                        scheduler: None,
                        steps: Some(28),
                        cfg_scale: Some(7.0),
                        seed: Some("8844221199".into()),
                        loras_json: None,
                        workflow_json: None,
                        raw_params_text: None,
                    }),
                ),
            ],
            "seed wave1",
        )
        .unwrap();

    let enrichments = vec![
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "V1".into(),
            domain: trove_types::AssetDomain::MotionVideo as u8,
            subtype: trove_types::AssetSubtype::VideoClip as u8,
            card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
            traits: trove_types::trait_bits::ANIMATED
                | trove_types::trait_bits::HAS_AUDIO
                | trove_types::trait_bits::HAS_ALPHA
                | trove_types::trait_bits::LOG_COLOR_SPACE
                | trove_types::trait_bits::TIMED_SUBTITLE,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: "V1".into(),
                meta_json: Some(
                    serde_json::json!({
                        "fps": 23.976,
                        "videoCodec": "prores_4444",
                        "bitrateKbps": 180000,
                        "hasAudio": true,
                        "hasAlpha": true,
                        "audioChannels": 2,
                        "logProfile": "S-Log3",
                        "startTimecode": "01:00:00:00"
                    })
                    .to_string(),
                ),
                ..Default::default()
            }),
            ..Default::default()
        },
        trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: "V2".into(),
            domain: trove_types::AssetDomain::MotionVideo as u8,
            subtype: trove_types::AssetSubtype::VideoClip as u8,
            card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
            traits: trove_types::trait_bits::ANIMATED,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: "V2".into(),
                meta_json: Some(
                    serde_json::json!({
                        "fps": 60.0,
                        "isVfr": true,
                        "videoCodec": "hevc",
                        "bitrateKbps": 22000,
                        "hasAudio": false
                    })
                    .to_string(),
                ),
                ..Default::default()
            }),
            ..Default::default()
        },
    ];
    store
        .apply_v3_import_enrichments("managed", &enrichments, &[])
        .unwrap();
    store
        .workflow_mutate_json(
            "video_bookmarks.set",
            r#"{"assetId":"V1","bookmarks":[{"ts":2.5,"label":"HeroTurn","note":"golden hour flare"},{"ts":8.0,"label":"CutOut"}]}"#,
        )
        .unwrap();
    drop(store);

    let mut lib = Library::open(&dir, None).unwrap();
    let ids_of = |lib: &Library, q: &str| -> Vec<String> {
        let (rows, total, _) = query_ex(
            lib,
            &QueryParams {
                q: Some(q),
                sort: "name_asc",
                ..Default::default()
            },
        );
        assert_eq!(
            total,
            query_count_only(
                lib,
                &QueryParams {
                    q: Some(q),
                    ..Default::default()
                }
            ),
            "count_only parity failed for `{q}`"
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    assert_eq!(ids_of(&lib, "fps:24"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "fps:23.5..24.5"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "fps>=60"), vec!["V2"]);
    assert_eq!(ids_of(&lib, "codec:prores"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "codec:h265"), vec!["V2"]);
    assert_eq!(ids_of(&lib, "ratio:16:9"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "ratio:9:16"), vec!["V2"]);
    assert_eq!(ids_of(&lib, "res:4k"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "res>=1080p"), vec!["V1", "V2"]);
    assert_eq!(ids_of(&lib, "bitrate>=50"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "hasaudio:true"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "silent:true"), vec!["V2"]);
    assert_eq!(ids_of(&lib, "log:slog3"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "has:log"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "has:alpha"), vec!["A1", "V1"]);
    assert_eq!(ids_of(&lib, "domain:motion_video has:alpha"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "has:transcript"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "has:markers"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "has:bookmarks"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "markers>=2"), vec!["V1"]);
    // Free-text matches AI seed, AI sampler, AND video bookmark label/note under FTS5!
    assert_eq!(ids_of(&lib, "8844221199"), vec!["A1"]);
    assert_eq!(ids_of(&lib, "dpmpp_2m_sde"), vec!["A1"]);
    assert_eq!(ids_of(&lib, "HeroTurn"), vec!["V1"]);
    assert_eq!(ids_of(&lib, "golden"), vec!["V1"]);

    // Live sync_from_store_delta after updating V2 bookmarks reflects immediately in RAM!
    {
        let rep = {
            let mut g = lib.store.as_ref().unwrap().lock().unwrap();
            g.workflow_mutate_json(
                "video_bookmarks.set",
                r#"{"assetId":"V2","bookmarks":[{"ts":1.0,"label":"BeatDrop","note":"bass hit"}]}"#,
            )
            .unwrap()
        };
        lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history)).unwrap();
    }
    assert_eq!(ids_of(&lib, "has:markers"), vec!["V1", "V2"]);
    assert_eq!(ids_of(&lib, "BeatDrop"), vec!["V2"]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn collector_watch_stats_dsl_sorts_vault_exclusion_and_nfo_search_with_fts() {
    use trove_store::{AssetDomainMetaRow, AssetRow, AssetUpsert, FolderCreate, Store};
    use trove_types::{AssetDomain, AssetSubtype, CardGrammar};

    let dir = unique_temp_path("trove_collector_query", ".trovelib");
    let mut store = Store::create_managed(&dir, "CollectorQuery").unwrap();
    let _ = store.ensure_fts_index();

    // Create folder hierarchy: F_PUB, F_VAULT -> F_VAULT_SUB
    store
        .create_folders_batch(
            &[
                make_folder("F_PUB", "Public"),
                FolderCreate { sort_order: 1, ..make_folder("F_VAULT", "Secret Vault") },
                FolderCreate {
                    parent_id: Some("F_VAULT".into()),
                    sort_order: 2,
                    ..make_folder("F_VAULT_SUB", "Nested Private")
                },
            ],
            "seed folders",
        )
        .unwrap();

    let mk_video = |id: &str, name: &str, fids: Vec<String>| AssetUpsert {
        folder_ids: fids,
        ..make_upsert(AssetRow {
            rel_path: format!("00/{id}__{name}.mp4"),
            mime: Some("video/mp4".into()),
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 1_000_000,
            duration_sec: Some(120.0),
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
            ..make_asset_row(id, name, "mp4")
        })
    };

    store
        .upsert_assets_batch(
            &[
                mk_video("V1", "Alpha", vec!["F_PUB".into()]),
                mk_video("V2", "Beta", vec!["F_PUB".into()]),
                mk_video("V3", "Gamma", vec!["F_VAULT".into()]),
                mk_video("V4", "Delta", vec!["F_VAULT_SUB".into()]),
                mk_video("V5", "Dual", vec!["F_PUB".into(), "F_VAULT".into()]),
            ],
            "seed videos",
        )
        .unwrap();

    // Attach NFO metadata to V1 under asset_domain_meta.meta_json["nfo"]
    store
        .apply_v3_import_enrichments(
            "managed",
            &[trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "V1".into(),
                domain: AssetDomain::MotionVideo as u8,
                subtype: AssetSubtype::VideoClip as u8,
                card_grammar: CardGrammar::VisualCanvas as u8,
                traits: 0,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "V1".into(),
                    meta_json: Some(
                        serde_json::json!({
                            "nfo": {
                                "title": "星际穿越",
                                "originalTitle": "Interstellar",
                                "year": 2014,
                                "studio": "Paramount Pictures",
                                "director": "Christopher Nolan",
                                "actors": ["Matthew McConaughey", "Anne Hathaway"],
                                "genres": ["Sci-Fi", "Adventure"],
                                "series": "Space Odyssey Pack"
                            }
                        })
                        .to_string(),
                    ),
                    ..Default::default()
                }),
                ..Default::default()
            }],
            &[],
        )
        .unwrap();

    let now_ms = chrono::Utc::now().timestamp_millis();
    let d45 = now_ms - 45 * DAY_MS;
    let d2 = now_ms - 2 * DAY_MS;
    // V1: played 4x, last viewed 45 days ago; V2: played 1x, last viewed 2 days ago; V3..V5 unwatched
    for _ in 0..4 {
        store
            .workflow_mutate_json(
                "watch_stats.record",
                &serde_json::json!({"itemId": "V1", "deltaSeconds": 30.0, "viewedAtMs": d45, "incrementPlay": true}).to_string(),
            )
            .unwrap();
    }
    store
        .workflow_mutate_json(
            "watch_stats.record",
            &serde_json::json!({"itemId": "V2", "deltaSeconds": 10.0, "viewedAtMs": d2, "incrementPlay": true}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
        .unwrap();
    drop(store);

    let mut lib = Library::open(&dir, None).unwrap();
    assert_eq!(lib.watch_stats_by_id.get("V1").map(|s| s.pc), Some(4));
    assert!(lib.vault_folder_ids.contains("F_VAULT"));
    assert!(lib.effective_vault_folder_ids.contains("F_VAULT_SUB"));

    let ids_of = |lib: &Library, q: Option<&str>, sort: &str| -> Vec<String> {
        let (rows, _, _) = query_ex(
            lib,
            &QueryParams {
                q,
                sort,
                ..Default::default()
            },
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    // 1. Watch Footprint DSL
    assert_eq!(ids_of(&lib, Some("watched:true"), "name_asc"), vec!["V1", "V2"]);
    assert_eq!(ids_of(&lib, Some("unwatched:true"), "name_asc"), vec!["V4", "V5", "V3"]);
    assert_eq!(ids_of(&lib, Some("playcount:0"), "name_asc"), vec!["V4", "V5", "V3"]);
    assert_eq!(ids_of(&lib, Some("playcount>=3"), "name_asc"), vec!["V1"]);
    assert_eq!(ids_of(&lib, Some("playcount:1..5"), "name_asc"), vec!["V1", "V2"]);
    assert_eq!(ids_of(&lib, Some("lastviewed>=30"), "name_asc"), vec!["V1"]);
    assert_eq!(ids_of(&lib, Some("lastviewed<=7"), "name_asc"), vec!["V2"]);

    // 2. Canonical conditions via ItemWithWatch
    let cond_stale = serde_json::json!([{
        "match": "AND",
        "rules": [
            {"property": "playCount", "method": ">=", "value": [3]},
            {"property": "lastViewedDays", "method": ">=", "value": [30]}
        ]
    }]);
    let (cond_rows, _, _) = query_ex(
        &lib,
        &QueryParams {
            conditions: Some(&cond_stale),
            sort: "name_asc",
            ..Default::default()
        },
    );
    assert_eq!(
        cond_rows.into_iter().map(|r| r.id.clone()).collect::<Vec<_>>(),
        vec!["V1"]
    );

    // 3. Sorts: playcount_desc/asc, lastviewed_desc/asc, deterministic random_seed_<u64>
    assert_eq!(ids_of(&lib, None, "playcount_desc")[..2], ["V1", "V2"]);
    assert_eq!(ids_of(&lib, None, "playcount_asc")[3..], ["V2", "V1"]);
    assert_eq!(ids_of(&lib, None, "lastviewed_desc")[..2], ["V2", "V1"]);
    assert_eq!(ids_of(&lib, None, "lastviewed_asc")[..2], ["V1", "V2"]);

    let shuf_a1 = ids_of(&lib, None, "random_seed_42");
    let shuf_a2 = ids_of(&lib, None, "random_seed_42");
    let shuf_b = ids_of(&lib, None, "random_seed_999999");
    let shuf_fb = ids_of(&lib, None, "random");
    assert_eq!(shuf_a1, shuf_a2, "same random_seed must be deterministic");
    assert_eq!(shuf_a1.len(), 5);
    assert_eq!(shuf_fb.len(), 5);
    assert_ne!(shuf_a1, shuf_b, "different random_seed must permute order");

    // 4. `-folder:<id>` and `-folder:"<id>"` exclude vault folder + descendants + dual-folder items
    assert_eq!(ids_of(&lib, Some("-folder:F_VAULT"), "name_asc"), vec!["V1", "V2"]);
    assert_eq!(ids_of(&lib, Some(r#"-folder:"F_VAULT""#), "name_asc"), vec!["V1", "V2"]);

    // 5. NFO free-text search works even with FTS5 active (actor / director / studio / series / title)
    assert_eq!(ids_of(&lib, Some("McConaughey"), "name_asc"), vec!["V1"]);
    assert_eq!(ids_of(&lib, Some("Christopher Nolan"), "name_asc"), vec!["V1"]);
    assert_eq!(ids_of(&lib, Some("Paramount"), "name_asc"), vec!["V1"]);
    assert_eq!(ids_of(&lib, Some("Space Odyssey"), "name_asc"), vec!["V1"]);
    assert_eq!(ids_of(&lib, Some("星际穿越"), "name_asc"), vec!["V1"]);

    // 6. Live sync_from_store_delta reflects watch_stats.reset immediately without reload
    {
        let rep = {
            let mut g = lib.store.as_ref().unwrap().lock().unwrap();
            g.workflow_mutate_json("watch_stats.reset", r#"{"itemId":"V1"}"#)
                .unwrap()
        };
        lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history)).unwrap();
    }
    assert_eq!(ids_of(&lib, Some("watched:true"), "name_asc"), vec!["V2"]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn count_only_pure_index_fast_path_matches_full_query() {
    let dir = unique_temp_path("trove_count_only_parity", ".trovelib");
    let _ = fs::remove_dir_all(&dir);
    let mut store = trove_store::Store::create_managed(&dir, "CountParity").unwrap();
    let mk_folder = |id: &str, parent: Option<&str>, name: &str, sort_order: i64| {
        trove_store::FolderCreate {
            parent_id: parent.map(str::to_string),
            sort_order,
            ..make_folder(id, name)
        }
    };
    store
        .create_folders_batch(
            &[
                mk_folder("F_ROOT", None, "Root", 0),
                mk_folder("F_CHILD", Some("F_ROOT"), "Child", 1),
                mk_folder("F_VAULT", None, "Vault", 2),
            ],
            "seed folders",
        )
        .unwrap();

    let mk_upsert = |id: &str,
                     ext: &str,
                     folders: Vec<&str>,
                     tags: Vec<&str>,
                     is_deleted: bool,
                     star: i64| trove_store::AssetUpsert {
        folder_ids: folders.into_iter().map(str::to_string).collect(),
        tags: tags.into_iter().map(str::to_string).collect(),
        ..make_upsert(trove_store::AssetRow {
            width: Some(1280.0),
            height: Some(720.0),
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
            star,
            is_deleted,
            deleted_at_ms: if is_deleted { Some(1_700_000_001_000) } else { None },
            ..make_asset_row(id, id, ext)
        })
    };

    store
        .upsert_assets_batch(
            &[
                mk_upsert("I1", "png", vec!["F_ROOT"], vec!["hero"], false, 5),
                mk_upsert("I2", "jpg", vec!["F_CHILD"], vec!["hero", "extra"], false, 3),
                mk_upsert("I3", "png", vec![], vec![], false, 0),
                mk_upsert("I4", "png", vec!["F_VAULT"], vec!["hero"], false, 5),
                mk_upsert("I5", "mp4", vec!["F_ROOT"], vec!["hero"], true, 4),
            ],
            "seed",
        )
        .unwrap();
    store
        .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
        .unwrap();
    drop(store);

    let lib = Library::open(&dir, None).unwrap();
    let assert_parity = |label: &str, p: QueryParams<'_>| {
        let mut full_p = p.clone();
        full_p.count_only = false;
        let (rows, full_total, _) = query_v2(&lib, &full_p, None, 0);
        let fast_cnt = query_count_only(&lib, &p);
        assert_eq!(rows.len(), full_total, "{label}: rows.len vs full_total");
        assert_eq!(fast_cnt, full_total, "{label}: count_only vs full_total");
    };

    // Pure single-index O(1) cases
    assert_parity("tag_hero", QueryParams { tag: Some("hero"), ..Default::default() });
    assert_parity("tag_upper", QueryParams { tag: Some("HERO"), ..Default::default() });
    assert_parity("ext_png", QueryParams { ext: Some("png"), ..Default::default() });
    assert_parity("folder_leaf", QueryParams { folder: Some("F_CHILD"), ..Default::default() });
    assert_parity("folder_tree", QueryParams { folder: Some("F_ROOT"), ..Default::default() });
    assert_parity("untagged", QueryParams { untagged: true, ..Default::default() });
    assert_parity("unfiled", QueryParams { unfiled: true, ..Default::default() });
    assert_parity("deleted_only", QueryParams { deleted_only: true, ..Default::default() });

    // Compound / MCP cases MUST NOT skip secondary filters
    assert_parity(
        "tag_and_ext",
        QueryParams {
            tag: Some("hero"),
            ext: Some("png"),
            ..Default::default()
        },
    );
    assert_parity(
        "tag_and_q",
        QueryParams {
            tag: Some("hero"),
            q: Some("star>=5"),
            ..Default::default()
        },
    );
    assert_parity(
        "tag_mcp_hides_vault",
        QueryParams {
            tag: Some("hero"),
            mcp_context: true,
            ..Default::default()
        },
    );
    assert_eq!(
        query_count_only(
            &lib,
            &QueryParams {
                tag: Some("hero"),
                ..Default::default()
            }
        ),
        3
    );
    assert_eq!(
        query_count_only(
            &lib,
            &QueryParams {
                tag: Some("hero"),
                mcp_context: true,
                ..Default::default()
            }
        ),
        2
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn query_parser_depth_cap_not_collapse_pagination_oob_and_nan_sort_safety() {
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_store::{AssetRow, AssetUpsert, Store};
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_q_hard_{}_{nanos}", std::process::id()));
    let mut store = Store::create_managed(&dir, "QHard").unwrap();
    let make_row = |id: &str, name: &str, dur: Option<f64>| AssetUpsert {
        asset: AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: format!("00/{id}__{name}.mp4"),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.into(),
            ext: "mp4".into(),
            mime: Some("video/mp4".into()),
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 100,
            duration_sec: dur,
            btime_ms: 1000,
            mtime_ms: 1000,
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
    store
        .upsert_assets_batch(
            &[
                make_row("A1", "cat_clip", Some(5.0)),
                make_row("A2", "dog_clip", Some(12.0)),
            ],
            "seed",
        )
        .unwrap();
    drop(store);

    let mut lib = Library::open(&dir, None).unwrap();

    // 1. Deeply nested parens & consecutive NOT chains must NOT stack-overflow
    let deep_parens = format!("{}cat{}", "(".repeat(20_000), ")".repeat(20_000));
    let (_, _, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some(&deep_parens),
            ..Default::default()
        },
        None,
        0,
    );

    let deep_neg_parens = format!("{}cat{}", "-(".repeat(20_000), ")".repeat(20_000));
    let (_, _, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some(&deep_neg_parens),
            ..Default::default()
        },
        None,
        0,
    );

    let even_nots = format!("{}cat", "NOT ".repeat(20_000));
    let (rows_even, tot_even, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some(&even_nots),
            ..Default::default()
        },
        None,
        0,
    );
    assert_eq!(tot_even, 1);
    assert_eq!(rows_even[0].id, "A1");

    let odd_nots = format!("{}cat", "NOT ".repeat(20_001));
    let (rows_odd, tot_odd, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some(&odd_nots),
            ..Default::default()
        },
        None,
        0,
    );
    assert_eq!(tot_odd, 1);
    assert_eq!(rows_odd[0].id, "A2");

    // 2. limit: None + offset > total must NOT panic (both default-sorted & custom-sorted paths)
    let (rows_oob1, tot_oob1, _) = query_v2(
        &lib,
        &QueryParams {
            sort: "name_asc",
            offset: 999,
            limit: None,
            ..Default::default()
        },
        None,
        0,
    );
    assert!(rows_oob1.is_empty());
    assert_eq!(tot_oob1, 2);

    let (rows_oob2, tot_oob2, _) = query_v2(
        &lib,
        &QueryParams {
            sort: "btime_desc",
            offset: 999,
            limit: None,
            ..Default::default()
        },
        None,
        0,
    );
    assert!(rows_oob2.is_empty());
    assert_eq!(tot_oob2, 2);

    // 3. NaN floats in duration / px / bpm / lufs must sort cleanly via total_cmp without panic
    lib.records[0].duration = Some(f32::NAN);
    lib.records[0].px = f64::NAN;
    let mut dm0 = crate::record::DomainMetaSummary::default();
    dm0.audio_bpm = Some(f32::NAN as _);
    dm0.audio_lufs = Some(f32::NAN as _);
    lib.records[0].domain_meta = Some(Box::new(dm0));
    let mut dm1 = crate::record::DomainMetaSummary::default();
    dm1.audio_bpm = Some(120.0 as _);
    dm1.audio_lufs = Some(-14.0 as _);
    lib.records[1].domain_meta = Some(Box::new(dm1));

    for sort in ["duration_asc", "duration_desc", "px_asc", "bpm_asc", "lufs_desc"] {
        let (sorted, total, _) = query_v2(
            &lib,
            &QueryParams {
                sort,
                ..Default::default()
            },
            None,
            0,
        );
        assert_eq!(total, 2);
        assert_eq!(sorted.len(), 2);
    }

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn wave2_bilingual_relative_dates_parsing_and_query() {
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_store::Store;

    // 1. Bilingual parity assertions
    let today = parse_date_value("today").expect("today");
    assert_eq!(parse_date_value("TODAY"), Some(today));
    assert_eq!(parse_date_value("今天"), Some(today));
    assert_eq!(parse_date_value("今日"), Some(today));

    let yesterday = parse_date_value("yesterday").expect("yesterday");
    assert_eq!(parse_date_value("昨天"), Some(yesterday));
    assert_eq!(parse_date_value("昨日"), Some(yesterday));
    assert!(yesterday.1 < today.0);

    let this_week = parse_date_value("thisweek").expect("thisweek");
    assert_eq!(parse_date_value("this_week"), Some(this_week));
    assert_eq!(parse_date_value("本周"), Some(this_week));
    assert_eq!(parse_date_value("这周"), Some(this_week));
    assert!(this_week.0 <= today.0 && this_week.1 == today.1);

    let this_month = parse_date_value("thismonth").expect("thismonth");
    assert_eq!(parse_date_value("本月"), Some(this_month));
    assert_eq!(parse_date_value("这个月"), Some(this_month));
    assert!(this_month.0 <= today.0 && this_month.1 == today.1);

    let this_year = parse_date_value("thisyear").expect("thisyear");
    assert_eq!(parse_date_value("今年"), Some(this_year));
    assert_eq!(parse_date_value("本年"), Some(this_year));
    assert!(this_year.0 <= this_month.0 && this_year.1 == today.1);

    let last7d = parse_date_value("last7d").expect("last7d");
    assert_eq!(parse_date_value("7d"), Some(last7d));
    assert_eq!(parse_date_value("最近7天"), Some(last7d));
    assert_eq!(parse_date_value("近7天"), Some(last7d));
    assert_eq!(parse_date_value("最近一周"), Some(last7d));
    assert!(last7d.0 < yesterday.0 && last7d.1 == today.1);

    let last30d = parse_date_value("last30d").expect("last30d");
    assert_eq!(parse_date_value("30d"), Some(last30d));
    assert_eq!(parse_date_value("最近30天"), Some(last30d));
    assert_eq!(parse_date_value("近30天"), Some(last30d));
    assert_eq!(parse_date_value("最近一月"), Some(last30d));
    assert!(last30d.0 < last7d.0 && last30d.1 == today.1);

    // 2. End-to-end btime DSL query with bilingual relative dates
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_w2_dates_{nanos}.trovelib"));
    let mut store = Store::create_managed(&dir, "DatesTest").unwrap();
    let mut row_today = make_asset_row("D_TODAY", "today_shot", "png");
    row_today.btime_ms = today.0 + 3_600_000;
    let mut row_yday = make_asset_row("D_YDAY", "yday_shot", "png");
    row_yday.btime_ms = yesterday.0 + 3_600_000;
    let mut row_old = make_asset_row("D_OLD", "old_shot", "png");
    row_old.btime_ms = last30d.0 - 10 * DAY_MS;
    store
        .upsert_assets_batch(
            &[make_upsert(row_today), make_upsert(row_yday), make_upsert(row_old)],
            "seed dates",
        )
        .unwrap();
    drop(store);

    let lib = Library::open(&dir, None).unwrap();
    let ids_for = |q: &str| -> Vec<String> {
        let (rows, _, _) = query_v2(
            &lib,
            &QueryParams {
                q: Some(q),
                sort: "name_asc",
                ..Default::default()
            },
            None,
            0,
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    assert_eq!(ids_for("btime:today"), vec!["D_TODAY"]);
    assert_eq!(ids_for("btime:今天"), vec!["D_TODAY"]);
    assert_eq!(ids_for("btime:yesterday"), vec!["D_YDAY"]);
    assert_eq!(ids_for("btime:昨天"), vec!["D_YDAY"]);
    assert_eq!(ids_for("btime:last7d"), vec!["D_TODAY", "D_YDAY"]);
    assert_eq!(ids_for("btime:最近7天"), vec!["D_TODAY", "D_YDAY"]);
    assert_eq!(ids_for("btime:last30d"), vec!["D_TODAY", "D_YDAY"]);
    assert_eq!(ids_for("btime:最近30天"), vec!["D_TODAY", "D_YDAY"]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn wave2_dsl_v3_conditions_sparse_lookups_fts5_short_cjk_and_delta_sync() {
    use serde_json::json;
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_store::{AssetAiMetaRow, Store};
    use trove_types::{AssetDomain, AssetRepresentation, AssetSubtype};

    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_w2_full_{nanos}.trovelib"));
    let mut store = Store::create_managed(&dir, "Wave2Full").unwrap();
    store.ensure_fts_index().unwrap();

    let mut hero = make_asset_row("A_HERO", "hero_portrait", "png");
    hero.annotation = "Client approved hero look".into();
    let mut blur_ai = make_asset_row("A_BLUR", "blurry_gen", "mp4");
    blur_ai.annotation = "".into();
    let plain = make_asset_row("A_PLAIN", "bare_ref", "jpg");
    let model = make_asset_row("A_MODEL", "flux_dev_v1", "safetensors");

    let mut hero_up = make_upsert(hero);
    hero_up.ai_meta = Some(AssetAiMetaRow {
        asset_id: "A_HERO".into(),
        generator: Some("ComfyUI".into()),
        prompt: "neon portrait in rain".into(),
        negative_prompt: String::new(),
        model_name: Some("flux_dev_v1.safetensors".into()),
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
    let blur_up = make_upsert(blur_ai);

    store
        .upsert_assets_batch(
            &[hero_up, blur_up, make_upsert(plain), make_upsert(model)],
            "seed wave2",
        )
        .unwrap();
    store
        .conn()
        .execute(
            "UPDATE assets SET domain = ?1, subtype = ?2, representation = ?3 WHERE id = 'A_MODEL'",
            [
                AssetDomain::CreativeAi as i64,
                AssetSubtype::AigcModel as i64,
                AssetRepresentation::Atomic as i64,
            ],
        )
        .unwrap();

    // Populate C2PA domain_meta JSON on A_HERO & A_BLUR
    store
        .workflow_mutate_json(
            "domain_meta.upsert",
            &json!({
                "assetId": "A_HERO",
                "metaJson": json!({
                    "c2pa": {
                        "hasC2pa": true,
                        "issuer": "Sony Corporation",
                        "digitalSourceType": "camera",
                        "claimGenerator": "Sony ILCE-1",
                        "actions": ["c2pa.captured"],
                        "verifiedChain": true
                    }
                }).to_string()
            })
            .to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "domain_meta.upsert",
            &json!({
                "assetId": "A_BLUR",
                "metaJson": json!({
                    "c2pa": {
                        "hasC2pa": true,
                        "issuer": "OpenAI",
                        "digitalSourceType": "ai_generated",
                        "claimGenerator": "DALL-E",
                        "actions": ["c2pa.created"],
                        "verifiedChain": true
                    }
                }).to_string()
            })
            .to_string(),
        )
        .unwrap();

    // Batch upsert quality & AI enrichment (with shadow tags + FTS5)
    let (_, q_res) = store
        .workflow_mutate_with_result_json(
            "asset_quality.batch_upsert",
            &json!({
                "items": [
                    {"assetId": "A_HERO", "aestheticScore": 0.92, "sharpScore": 0.88, "blurScore": 0.08, "eyesClosed": false, "isUtility": false},
                    {"assetId": "A_BLUR", "aestheticScore": 0.28, "sharpScore": 0.14, "blurScore": 0.84, "eyesClosed": true, "isUtility": true}
                ]
            })
            .to_string(),
        )
        .unwrap();
    assert_eq!(q_res, Some(json!({"upserted": 2})));

    let (_, ai_res) = store
        .workflow_mutate_with_result_json(
            "asset_ai_enrichment.batch_upsert",
            &json!({
                "items": [
                    {
                        "assetId": "A_HERO",
                        "caption": "霓虹雨夜街头人像特写",
                        "style": "Cyberpunk Noir",
                        "lighting": "Volumetric Rim",
                        "mood": "Melancholic",
                        "shadowTags": ["霓虹", "雨夜", "neon_street"]
                    },
                    {
                        "assetId": "A_BLUR",
                        "caption": "blurry receipt scan",
                        "style": "Utility Doc",
                        "lighting": "Flat Overhead",
                        "mood": "Neutral",
                        "shadowTags": ["receipt"]
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();
    assert_eq!(ai_res, Some(json!({"upserted": 2})));

    // Video bookmark comment on A_BLUR (so `comments` matches without annotation)
    store
        .workflow_mutate_json(
            "video_bookmarks.upsert",
            &json!({
                "assetId": "A_BLUR",
                "bookmarks": [{"timeSec": 4.2, "label": "重点转场镜头", "note": "Need trim"}]
            })
            .to_string(),
        )
        .unwrap();

    // Timed transcript on A_BLUR (sets HAS_TRANSCRIPT + cold text + FTS5)
    let (_, txt_res) = store
        .workflow_mutate_with_result_json(
            "asset_text.replace",
            &json!({
                "assetId": "A_BLUR",
                "sourceKind": "transcript",
                "lang": "zh-Hans",
                "chunks": [
                    {"chunkIndex": 0, "tsStartSec": 1.5, "tsEndSec": 5.0, "text": "光影转场测试台词"}
                ]
            })
            .to_string(),
        )
        .unwrap();
    assert_eq!(txt_res, Some(json!({"written": 1})));

    // Reconcile AIGC lineage links (A_MODEL -> A_HERO model_sample)
    let (_, link_res) = store
        .workflow_mutate_with_result_json("aigc_links.reconcile", r#"{}"#)
        .unwrap();
    assert_eq!(link_res, Some(json!({"created": 1, "skipped": 0})));

    // Add 2 revision rows to A_HERO via `asset_members(role='revision')`
    store
        .conn()
        .execute(
            "INSERT INTO asset_members (id, parent_asset_id, role, rel_path, ext, size_bytes, sort_order) \
                 VALUES ('REV1', 'A_HERO', 'revision', 'media/a_/A_HERO__rev1__hero.png', 'png', 1024, 1), \
                        ('REV2', 'A_HERO', 'revision', 'media/a_/A_HERO__rev2__hero.png', 'png', 2048, 2)",
            [],
        )
        .unwrap();
    drop(store);

    let mut lib = Library::open(&dir, None).unwrap();

    // 1. Verify read-only sparse RAM lookups for `#78 card_meta_slab` bits 7..=10
    let hero_idx = lib.id_to_idx["A_HERO"];
    let blur_idx = lib.id_to_idx["A_BLUR"];
    let plain_idx = lib.id_to_idx["A_PLAIN"];

    let q_hero = lib.quality_meta_for(hero_idx).expect("hero quality");
    assert!((q_hero.aesthetic_score.unwrap() - 0.92).abs() < 1e-4);
    assert!(!q_hero.eyes_closed && !q_hero.is_utility);
    assert!(lib.quality_meta_for(plain_idx).is_none());

    let ai_hero = lib.ai_enrichment_for(hero_idx).expect("hero ai");
    assert_eq!(ai_hero.style, "Cyberpunk Noir");
    assert!(lib.ai_enrichment_for(plain_idx).is_none());

    assert_eq!(lib.rev_link_counts_for(hero_idx), Some((2, 1)));
    assert!(lib.rev_link_counts_for(plain_idx).is_none());

    let c2pa_hero = lib.c2pa_summary_for(hero_idx).expect("hero c2pa");
    assert_eq!(c2pa_hero.digital_source_type, "camera");
    assert_eq!(c2pa_hero.issuer.as_deref(), Some("Sony Corporation"));
    assert_eq!(
        lib.c2pa_summary_for(blur_idx).map(|c| c.digital_source_type.as_str()),
        Some("ai_generated")
    );
    assert!(lib.c2pa_summary_for(plain_idx).is_none());

    // Helper for DSL queries
    let run_q = |lib: &Library, q: &str| -> Vec<String> {
        let (rows, _, _) = query_v2(
            lib,
            &QueryParams {
                q: Some(q),
                sort: "name_asc",
                ..Default::default()
            },
            None,
            0,
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };

    // 2. DSL v3 prefixes + negations + ranges
    assert_eq!(run_q(&lib, "aesthetic>=0.85"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "aesthetic:0.8..0.95"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "sharp>=0.8"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "blur<=0.2"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "is:blur"), vec!["A_BLUR"]);
    assert_eq!(run_q(&lib, "is:eyesclosed"), vec!["A_BLUR"]);
    assert_eq!(run_q(&lib, "is:utility"), vec!["A_BLUR"]);
    assert!(!run_q(&lib, "-is:utility").contains(&"A_BLUR".to_string()));
    assert_eq!(run_q(&lib, "vlm:街头"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "vlm:neon_street"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "caption:雨夜"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "style:cyberpunk"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "lighting:volumetric"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "mood:melancholic"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "link:model_sample"), vec!["A_MODEL", "A_HERO"]);
    assert_eq!(run_q(&lib, "has:links"), vec!["A_MODEL", "A_HERO"]);
    assert_eq!(run_q(&lib, "link:none"), vec!["A_PLAIN", "A_BLUR"]);
    assert_eq!(run_q(&lib, "has:revisions"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "revs>=2"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "revs:1..3"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "c2pa:camera"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "c2pa:ai_generated"), vec!["A_BLUR"]);
    assert_eq!(run_q(&lib, "c2pa:sony"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "has:c2pa"), vec!["A_BLUR", "A_HERO"]);
    assert_eq!(run_q(&lib, "c2pa:none"), vec!["A_PLAIN", "A_MODEL"]);
    assert_eq!(run_q(&lib, "has:transcript"), vec!["A_BLUR"]);
    assert_eq!(run_q(&lib, "comments:approved"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "comments:转场"), vec!["A_BLUR"]);

    // 3. FTS5 (>=3-char) + <3-char CJK Rust memory fallback on VLM, shadow tags & timed transcript
    assert_eq!(run_q(&lib, "霓虹"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "雨夜"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "Cyberpunk"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "neon_street"), vec!["A_HERO"]);
    assert_eq!(run_q(&lib, "光影转场"), vec!["A_BLUR"]);

    // 4. Smart Folder conditions (unblocked `comments` + all 12 new properties) via `ItemWithSparse`
    let run_cond = |lib: &Library, cond: serde_json::Value| -> Vec<String> {
        let (rows, _, _) = query_v2(
            lib,
            &QueryParams {
                conditions: Some(&cond),
                sort: "name_asc",
                ..Default::default()
            },
            None,
            0,
        );
        rows.into_iter().map(|r| r.id.clone()).collect()
    };
    assert_eq!(
        run_cond(&lib, json!([{"match":"AND","rules":[{"property":"comments","method":"contain","value":"重点转场"}]}])),
        vec!["A_BLUR"]
    );
    assert_eq!(
        run_cond(&lib, json!([{"match":"AND","rules":[{"property":"comments","method":"contain","value":"Client approved"}]}])),
        vec!["A_HERO"]
    );
    assert_eq!(
        run_cond(&lib, json!([{"match":"AND","rules":[
            {"property":"aestheticScore","method":">=","value":[0.9]},
            {"property":"sharpScore","method":">","value":[0.8]},
            {"property":"blurScore","method":"<=","value":[0.1]},
            {"property":"eyesClosed","method":"equal","value":"false"},
            {"property":"isUtility","method":"equal","value":"false"},
            {"property":"vlmCaption","method":"contain","value":"街头人像"},
            {"property":"vlmStyle","method":"contain","value":"Cyberpunk"},
            {"property":"vlmLighting","method":"contain","value":"Volumetric"},
            {"property":"vlmMood","method":"contain","value":"Melancholic"},
            {"property":"linkKind","method":"intersection","value":["model_sample"]},
            {"property":"revisionCount","method":">=","value":[2]},
            {"property":"c2paSource","method":"equal","value":"camera"}
        ]}])),
        vec!["A_HERO"]
    );
    assert_eq!(
        run_cond(&lib, json!([{"match":"AND","rules":[
            {"property":"eyesClosed","method":"equal","value":"true"},
            {"property":"isUtility","method":"equal","value":"true"},
            {"property":"c2paSource","method":"equal","value":"ai_generated"}
        ]}])),
        vec!["A_BLUR"]
    );

    // 5. Incremental `sync_from_store_delta` refreshes sparse RAM maps without reopening
    let (touched, hist) = {
        let mtx = lib.store.as_ref().unwrap();
        let mut s = mtx.lock().unwrap();
        let (rep1, _) = s
            .workflow_mutate_with_result_json(
                "asset_quality.batch_upsert",
                r#"{"items":[{"assetId":"A_PLAIN","aestheticScore":0.97,"sharpScore":0.95,"blurScore":0.02}]}"#,
            )
            .unwrap();
        let (rep2, _) = s
            .workflow_mutate_with_result_json(
                "asset_ai_enrichment.batch_upsert",
                r#"{"items":[{"assetId":"A_PLAIN","caption":"极简几何建筑","style":"Bauhaus","shadowTags":["极简"]}]}"#,
            )
            .unwrap();
        let mut ids = rep1.touched_asset_ids;
        ids.extend(rep2.touched_asset_ids);
        (ids, rep2.history)
    };
    lib.sync_from_store_delta(&touched, false, Some(hist)).unwrap();

    let plain_idx_after = lib.id_to_idx["A_PLAIN"];
    assert!((lib.quality_meta_for(plain_idx_after).unwrap().aesthetic_score.unwrap() - 0.97).abs() < 1e-4);
    assert_eq!(lib.ai_enrichment_for(plain_idx_after).unwrap().style, "Bauhaus");
    assert_eq!(run_q(&lib, "aesthetic>=0.95"), vec!["A_PLAIN"]);
    assert_eq!(run_q(&lib, "style:bauhaus"), vec!["A_PLAIN"]);
    assert_eq!(run_q(&lib, "极简"), vec!["A_PLAIN"]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn p0_07_bm25f_ranks_old_exact_title_first_over_newer_body_and_ocr_hits() {
    let dir = unique_temp_path("trove_p0_07_bm25f", ".trovelib");
    let _ = fs::remove_dir_all(&dir);
    let mut store = trove_store::Store::create_managed(&dir, "BM25FTest").unwrap();
    store
        .create_folders_batch(&[make_folder("f_cyber", "Cyberpunk City")], "seed folders")
        .unwrap();

    let mk = |id: &str, name: &str, ext: &str, btime_ms: i64, ann: &str, folders: Vec<&str>, tags: Vec<&str>| {
        let mut row = make_asset_row(id, name, ext);
        row.btime_ms = btime_ms;
        row.mtime_ms = btime_ms;
        row.annotation = ann.to_string();
        let mut u = make_upsert(row);
        u.folder_ids = folders.into_iter().map(str::to_string).collect();
        u.tags = tags.into_iter().map(str::to_string).collect();
        u
    };

    store
        .upsert_assets_batch(
            &[
                // 1. VERY OLD item (2018) with exact title "Neon Samurai"
                mk("A_OLD_EXACT", "Neon Samurai", "png", 1_514_764_800_000, "", vec![], vec![]),
                // 2. NEWER item (2025) with verbose title containing "Neon Samurai" amidst noise
                mk(
                    "A_NEW_VERBOSE",
                    "Reference moodboard draft copy Neon Samurai concept art v12 final backup",
                    "png",
                    1_750_000_000_000,
                    "general archive",
                    vec![],
                    vec![],
                ),
                // 3. BRAND-NEW item (2026) with unrelated title, "Neon Samurai" in tag & annotation
                mk(
                    "A_NEW_TAG",
                    "Street Shot 042",
                    "jpg",
                    1_780_000_000_000,
                    "inspired by neon samurai aesthetics",
                    vec!["f_cyber"],
                    vec!["neon samurai"],
                ),
                // 4. BRAND-NEW item (2026+) with unrelated title, "Neon Samurai" buried only in long OCR
                mk("A_NEW_OCR", "Scan Page 99", "png", 1_790_000_000_000, "", vec![], vec![]),
                // 5. Old exact CJK title vs newer CJK OCR mention
                mk("A_OLD_CJK", "赛博朋克", "png", 1_500_000_000_000, "", vec![], vec![]),
                mk("A_NEW_CJK_OCR", "杂志扫描件08", "png", 1_795_000_000_000, "", vec![], vec![]),
            ],
            "seed bm25f",
        )
        .unwrap();
    drop(store);

    let mut lib = Library::open(&dir, None).unwrap();
    let mut ocr_map = HashMap::new();
    ocr_map.insert(
        "A_NEW_OCR".to_string(),
        "This long scanned magazine page mentions neon samurai once among dozens of unrelated paragraphs about typography layout grid systems and photography".to_string(),
    );
    ocr_map.insert(
        "A_NEW_CJK_OCR".to_string(),
        "这是一段很长的扫描正文，其中只顺带提到了赛博朋克风格一次，其余内容全部是关于传统印刷版式与纸张工艺的介绍".to_string(),
    );
    lib.set_ocr_map(ocr_map);

    // Contrast: legacy btime_desc puts newest OCR hit first and buries old exact title last!
    let (by_time, total_t, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some("neon samurai"),
            sort: "btime_desc",
            ..Default::default()
        },
        None,
        0,
    );
    assert_eq!(total_t, 4);
    assert_eq!(by_time[0].id, "A_NEW_OCR");
    assert_eq!(by_time[3].id, "A_OLD_EXACT");

    // P0-07 BM25F: old exact title MUST rank #1, followed by concise/title & tag hits before buried OCR!
    let (by_bm25, total_b, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some("neon samurai"),
            sort: "bm25_desc",
            ..Default::default()
        },
        None,
        0,
    );
    assert_eq!(total_b, 4);
    assert_eq!(
        by_bm25[0].id, "A_OLD_EXACT",
        "old exact title hit must rank #1 under bm25_desc, got: {:?}",
        by_bm25.iter().map(|r| &r.id).collect::<Vec<_>>()
    );
    assert_eq!(
        by_bm25.last().unwrap().id,
        "A_NEW_OCR",
        "buried long-OCR hit should rank last"
    );

    // Verify exact CJK title from old btime also beats newer long-OCR CJK hit
    let (cjk_rows, cjk_total, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some("赛博朋克"),
            sort: "bm25_desc",
            ..Default::default()
        },
        None,
        0,
    );
    assert_eq!(cjk_total, 2);
    assert_eq!(cjk_rows[0].id, "A_OLD_CJK");
    assert_eq!(cjk_rows[1].id, "A_NEW_CJK_OCR");

    // Verify bm25_asc reverses order cleanly
    let (bm25_asc, _, _) = query_v2(
        &lib,
        &QueryParams {
            q: Some("neon samurai"),
            sort: "bm25_asc",
            ..Default::default()
        },
        None,
        0,
    );
    assert_eq!(bm25_asc[0].id, "A_NEW_OCR");
    assert_eq!(bm25_asc.last().unwrap().id, "A_OLD_EXACT");

    // Verify O(|excluded|) ID blacklist filtering works across default fast-path,
    // single-index `count_only` fast-path, and combined whitelist+blacklist queries.
    let bl: HashSet<String> = HashSet::from(["A_OLD_EXACT".into(), "A_NEW_CJK_OCR".into()]);
    let (bl_rows, bl_total, _) = query_v2_filtered(
        &lib,
        &QueryParams {
            sort: "btime_desc",
            ..Default::default()
        },
        None,
        Some(&bl),
        None,
        0,
    );
    assert_eq!(bl_total, 4);
    assert!(bl_rows.iter().all(|r| !bl.contains(&r.id)));

    let (_, bl_cnt_only, _) = query_v2_filtered(
        &lib,
        &QueryParams {
            ext: Some("png"),
            count_only: true,
            need_bytes: false,
            ..Default::default()
        },
        None,
        Some(&bl),
        None,
        0,
    );
    assert_eq!(bl_cnt_only, 3);

    let wl: HashSet<String> =
        HashSet::from(["A_OLD_EXACT".into(), "A_NEW_OCR".into(), "A_OLD_CJK".into()]);
    let (both_rows, both_total, _) = query_v2_filtered(
        &lib,
        &QueryParams {
            sort: "btime_desc",
            ..Default::default()
        },
        Some(&wl),
        Some(&bl),
        None,
        0,
    );
    assert_eq!(both_total, 2);
    let both_ids: HashSet<String> = both_rows.iter().map(|r| r.id.clone()).collect();
    assert_eq!(both_ids, HashSet::from(["A_NEW_OCR".into(), "A_OLD_CJK".into()]));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn people_filters_preserve_quoted_names_union_exclusion_and_head_count() {
    let dir = make_query_test_lib();
    let mut lib = Library::open(&dir, None).unwrap();
    fs::remove_dir_all(dir).unwrap();
    lib.replace_people_map(HashMap::from([
        ("i1".into(), vec!["A \"B\"".into(), "Ｃ".into()]),
        ("i2".into(), vec!["Ｃ".into()]),
        ("i3".into(), vec!["D".into()]),
    ]));
    let count = |q: &str| {
        let params = QueryParams {
            q: Some(q),
            ..Default::default()
        };
        query_v2_indices(&lib, &params, None, None, None, 0).1
    };
    assert_eq!(count(r#"person:"A ""B""" person:Ｃ"#), 1);
    assert_eq!(count(r#"(person:"A ""B""" OR person:Ｃ)"#), 2);
    assert_eq!(count(r#"person:Ｃ -person:"A ""B""""#), 1);
    assert_eq!(count("peoplecount:1"), 2);
    assert_eq!(count("peoplecount>=2 shot:1970"), 1);
    assert_eq!(count("peoplecount>=2 shot:1..31536000000"), 1);
    assert_eq!(count("peoplecount>=2 shot:1700000000000..1700000000001"), 0);
    assert_eq!(count("peoplecount>=3"), 0);
}

#[test]
fn people_timeline_omits_hidden_and_deleted_assets() {
    use serde_json::{json, Value};
    let dir = make_query_test_lib();
    let mut lib = Library::open(&dir, None).unwrap();
    fs::remove_dir_all(dir).unwrap();
    for n in 0..3 {
        let mut rec = ItemRecord::placeholder();
        rec.people = vec!["A".into(), format!("guest{n}")];
        rec.btime = Some(1700000000000);
        rec.is_deleted = n == 2;
        if n == 1 {
            rec.folders = vec!["vault".into()];
        }
        lib.records.push(rec);
    }
    let mut input = json!({"revision":lib.rev,"person":"A","hidden":["vault"]});
    let out: Value =
        serde_json::from_str(&lib.people_insights_json(&input.to_string()).unwrap()).unwrap();
    assert_eq!(out["peers"], json!({"guest0":1}));
    let days = out["days"].as_object().unwrap();
    assert_eq!(days.len(), 1);
    let (day, count) = days.iter().next().unwrap();
    assert_eq!(count, 1);
    assert_eq!(out["sessions"][day][0]["count"], 1);
    assert_eq!(out["sessions"][day][0]["total"], 1);
    let (lo, hi) = crate::query::parse_date_value(day).unwrap();
    assert!((lo..=hi).contains(&1700000000000));
    input["revision"] = json!(lib.rev + 1);
    assert_eq!(
        lib.people_insights_json(&input.to_string()).unwrap_err(),
        "selection_changed"
    );
}
