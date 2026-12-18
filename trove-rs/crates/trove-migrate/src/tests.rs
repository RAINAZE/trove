use super::*;
use std::collections::BTreeMap;
use std::time::SystemTime;

fn temp_test_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let p = std::env::temp_dir().join(format!(
        "trove_migrate_test_{tag}_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

/// Minimal valid 1x1 PNG with an embedded A1111 `tEXt` parameters chunk so `meta_probe`
/// extracts `asset_ai_meta` during migration.
fn make_png_with_ai_text(params_text: &str) -> Vec<u8> {
    fn crc32(data: &[u8]) -> u32 {
        let mut crc: u32 = 0xFFFF_FFFF;
        for &b in data {
            crc ^= b as u32;
            for _ in 0..8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320;
                } else {
                    crc >>= 1;
                }
            }
        }
        !crc
    }
    fn push_chunk(out: &mut Vec<u8>, typ: &[u8; 4], body: &[u8]) {
        out.extend_from_slice(&(body.len() as u32).to_be_bytes());
        let start = out.len();
        out.extend_from_slice(typ);
        out.extend_from_slice(body);
        let crc = crc32(&out[start..]);
        out.extend_from_slice(&crc.to_be_bytes());
    }
    let mut out = Vec::new();
    out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    let ihdr: [u8; 13] = [
        0, 0, 0, 1, // width = 1
        0, 0, 0, 1, // height = 1
        8, 2, 0, 0, 0,
    ];
    push_chunk(&mut out, b"IHDR", &ihdr);
    let mut text_body = Vec::new();
    text_body.extend_from_slice(b"parameters\0");
    text_body.extend_from_slice(params_text.as_bytes());
    push_chunk(&mut out, b"tEXt", &text_body);
    // Minimal zlib stream for 1x1 RGB row (filter 0 + 3 bytes)
    let idat: [u8; 12] = [
        0x78, 0x01, 0x63, 0x60, 0x60, 0x60, 0x00, 0x00, 0x00, 0x05, 0x00, 0x01,
    ];
    push_chunk(&mut out, b"IDAT", &idat);
    push_chunk(&mut out, b"IEND", &[]);
    out
}

/// Minimal valid JPEG with APP1 EXIF IFD containing camera Make/Model and ISO.
fn make_jpeg_with_exif() -> Vec<u8> {
    let mut tiff = Vec::new();
    // Little-endian TIFF header
    tiff.extend_from_slice(b"II");
    tiff.extend_from_slice(&42u16.to_le_bytes());
    tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 offset = 8
    // IFD0: 3 entries (Make, Model, ExifIFD) -> 2 + 3*12 + 4 = 42 bytes -> ends at offset 50
    tiff.extend_from_slice(&3u16.to_le_bytes());
    let make = b"Fujifilm\0"; // 9 bytes at offset 50
    let model = b"X-T5\0"; // 5 bytes at offset 60
    let exif_ifd_off = 68u32;
    // Entry 1: Make (0x010F), ASCII (2), count 9, off 50
    tiff.extend_from_slice(&0x010Fu16.to_le_bytes());
    tiff.extend_from_slice(&2u16.to_le_bytes());
    tiff.extend_from_slice(&(make.len() as u32).to_le_bytes());
    tiff.extend_from_slice(&50u32.to_le_bytes());
    // Entry 2: Model (0x0110), ASCII (2), count 5, off 60
    tiff.extend_from_slice(&0x0110u16.to_le_bytes());
    tiff.extend_from_slice(&2u16.to_le_bytes());
    tiff.extend_from_slice(&(model.len() as u32).to_le_bytes());
    tiff.extend_from_slice(&60u32.to_le_bytes());
    // Entry 3: ExifIFD (0x8769), LONG (4), count 1, val exif_ifd_off
    tiff.extend_from_slice(&0x8769u16.to_le_bytes());
    tiff.extend_from_slice(&4u16.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&exif_ifd_off.to_le_bytes());
    // Next IFD offset = 0
    tiff.extend_from_slice(&0u32.to_le_bytes());
    assert_eq!(tiff.len(), 50);
    tiff.extend_from_slice(make);
    tiff.resize(60, 0);
    tiff.extend_from_slice(model);
    tiff.resize(exif_ifd_off as usize, 0);
    // Exif IFD: 1 entry (ISO 0x8827 = 400)
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0x8827u16.to_le_bytes());
    tiff.extend_from_slice(&3u16.to_le_bytes()); // SHORT
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&400u16.to_le_bytes());
    tiff.extend_from_slice(&0u16.to_le_bytes());
    tiff.extend_from_slice(&0u32.to_le_bytes());

    let mut app1 = Vec::new();
    app1.extend_from_slice(b"Exif\0\0");
    app1.extend_from_slice(&tiff);
    let seg_len = (app1.len() + 2) as u16;

    let mut jpeg = Vec::new();
    jpeg.extend_from_slice(&[0xFF, 0xD8]); // SOI
    jpeg.extend_from_slice(&[0xFF, 0xE1]); // APP1
    jpeg.extend_from_slice(&seg_len.to_be_bytes());
    jpeg.extend_from_slice(&app1);
    jpeg.extend_from_slice(&[0xFF, 0xD9]); // EOI
    jpeg
}

fn snapshot_tree_digests(root: &Path) -> BTreeMap<String, Vec<u8>> {
    fn walk(base: &Path, cur: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
        let mut entries: Vec<_> = fs::read_dir(cur).unwrap().flatten().collect();
        entries.sort_by_key(|e| e.file_name());
        for e in entries {
            let p = e.path();
            let rel = p
                .strip_prefix(base)
                .unwrap()
                .to_string_lossy()
                .into_owned();
            if p.is_dir() {
                out.insert(format!("{rel}/"), Vec::new());
                walk(base, &p, out);
            } else {
                out.insert(rel, fs::read(&p).unwrap());
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(root, root, &mut out);
    out
}

fn build_synthetic_eagle_library(root: &Path, state_dir: &Path) -> PathBuf {
    let lib = root.join("DesignAssets.library");
    fs::create_dir_all(lib.join("images")).unwrap();

    // Root metadata.json: nested folder tree, smartFolders, tagsGroups
    let meta_json = serde_json::json!({
        "name": "Design Assets",
        "applicationVersion": "4.0.0",
        "modificationTime": 1700000000000i64,
        "folders": [
            {
                "id": "FLD_ROOT",
                "name": "Projects",
                "description": "All projects",
                "icon": "folder",
                "iconColor": "#3b82f6",
                "orderBy": "NAME",
                "sortIncrease": false,
                "password": "hashed_secret",
                "passwordTips": "hint",
                "modificationTime": 1700000001000i64,
                "customFolderExtra": 42,
                "children": [
                    {
                        "id": "FLD_CHILD",
                        "name": "Poster",
                        "description": "Posters",
                        "icon": "star",
                        "iconColor": "#ef4444",
                        "orderBy": "GLOBAL",
                        "sortIncrease": true,
                        "password": "",
                        "passwordTips": "",
                        "modificationTime": 1700000002000i64,
                        "children": []
                    }
                ]
            }
        ],
        "smartFolders": [
            {
                "id": "SF_5STAR",
                "name": "Five Star",
                "icon": "sparkle",
                "iconColor": "#f59e0b",
                "description": "Top picks",
                "modificationTime": 1700000003000i64,
                "conditions": [
                    {"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": 5}]}
                ],
                "children": []
            }
        ],
        "tagsGroups": [
            {
                "id": "TG_STYLE",
                "name": "Styles",
                "color": "blue",
                "description": "Visual styles",
                "tags": ["Minimal", "Cyberpunk"]
            }
        ]
    });
    fs::write(
        lib.join("metadata.json"),
        serde_json::to_vec_pretty(&meta_json).unwrap(),
    )
    .unwrap();

    let tags_json = serde_json::json!({
        "historyTags": ["Minimal", "ArchiveOnly"],
        "starredTags": ["Minimal", "StarredOnly"]
    });
    fs::write(
        lib.join("tags.json"),
        serde_json::to_vec_pretty(&tags_json).unwrap(),
    )
    .unwrap();

    let saved_filters = serde_json::json!([
        {
            "id": "SVF_1",
            "name": "Hero Shots",
            "modificationTime": 1700000004000i64,
            "rule": {"q": "hero", "f": {"star": 5}}
        }
    ]);
    fs::write(
        lib.join("saved-filters.json"),
        serde_json::to_vec_pretty(&saved_filters).unwrap(),
    )
    .unwrap();

    // Item 1: PNG with AI prompt metadata, thumbnail, $$hashKey palette leak, unknown field
    let png_bytes = make_png_with_ai_text(
        "cyberpunk neon city, masterpiece\nNegative prompt: blurry, lowres\nSteps: 28, Sampler: Euler a, CFG scale: 7.5, Seed: 123456, Model: flux1-dev",
    );
    let d1 = lib.join("images/ITEM_AI_01.info");
    fs::create_dir_all(&d1).unwrap();
    fs::write(d1.join("Hero Poster.png"), &png_bytes).unwrap();
    fs::write(d1.join("Hero Poster_thumbnail.png"), &png_bytes).unwrap();
    fs::write(
        d1.join("metadata.json"),
        serde_json::to_vec_pretty(&serde_json::json!({
            "id": "ITEM_AI_01",
            "name": "Hero Poster",
            "ext": "png",
            "width": 1920,
            "height": 1080,
            "size": png_bytes.len(),
            "btime": 1700000010000i64,
            "mtime": 1700000020000i64,
            "star": 5,
            "url": "https://example.com/poster",
            "annotation": "Main key visual",
            "tags": ["Minimal", "Cyberpunk"],
            "folders": ["FLD_CHILD", "GHOST_DELETED_FOLDER"],
            "palettes": [
                {"color": [17, 34, 51], "ratio": 65.5, "$$hashKey": "object:101"},
                {"color": [240, 240, 240], "ratio": 34.5, "$$hashKey": "object:102"}
            ],
            "unknownVendorFlag": "preserve-me"
        }))
        .unwrap(),
    )
    .unwrap();

    // Item 2: JPEG with camera EXIF metadata
    let jpg_bytes = make_jpeg_with_exif();
    let d2 = lib.join("images/ITEM_EXIF_02.info");
    fs::create_dir_all(&d2).unwrap();
    fs::write(d2.join("Street Shot.jpg"), &jpg_bytes).unwrap();
    fs::write(
        d2.join("metadata.json"),
        serde_json::to_vec_pretty(&serde_json::json!({
            "id": "ITEM_EXIF_02",
            "name": "Street Shot",
            "ext": "jpg",
            "width": 4000,
            "height": 3000,
            "size": jpg_bytes.len(),
            "btime": 1700000030000i64,
            "mtime": 1700000040000i64,
            "star": 4,
            "tags": ["Street"],
            "folders": ["FLD_ROOT"]
        }))
        .unwrap(),
    )
    .unwrap();

    // Item 3: Deleted item with deletedTime and missing original file
    let d3 = lib.join("images/ITEM_DEL_03.info");
    fs::create_dir_all(&d3).unwrap();
    fs::write(
        d3.join("metadata.json"),
        serde_json::to_vec_pretty(&serde_json::json!({
            "id": "ITEM_DEL_03",
            "name": "Old Draft",
            "ext": "psd",
            "size": 99999,
            "btime": 1700000050000i64,
            "mtime": 1700000060000i64,
            "isDeleted": true,
            "deletedTime": 1700000070000i64,
            "tags": [],
            "folders": []
        }))
        .unwrap(),
    )
    .unwrap();

    // Pre-populate STATE_DIR using legacy FNV64 key (testing Swift TrovePaths parity!)
    let fnv_key = legacy_fnv64_library_key(&lib);
    fs::create_dir_all(state_dir.join("v7_meta")).unwrap();
    fs::create_dir_all(state_dir.join("ocr")).unwrap();
    fs::create_dir_all(state_dir.join("semantic").join(&fnv_key)).unwrap();
    fs::create_dir_all(state_dir.join("facecache").join(&fnv_key)).unwrap();
    fs::create_dir_all(state_dir.join("vision").join(&fnv_key)).unwrap();
    fs::create_dir_all(state_dir.join("thumbcache/native")).unwrap();

    let v7_meta = serde_json::json!({
        "version": 7,
        "triageFlags": {"ITEM_AI_01": 1, "ITEM_EXIF_02": 2},
        "stacks": [
            {"id": "stk_1", "name": "Hero Variants", "leadItemId": "ITEM_AI_01", "memberIds": ["ITEM_AI_01", "ITEM_EXIF_02"]}
        ],
        "tagSynonyms": {"sci-fi": "Cyberpunk"},
        "tagParents": {"cyberpunk": ["Art"]},
        "shadowTags": {"ITEM_AI_01": ["InternalHiddenTag"]},
        "exclusiveFolderGroups": [
            {"id": "eg_1", "name": "Status", "folderIds": ["FLD_ROOT", "FLD_CHILD"]}
        ],
        "folderBlueprints": {
            "FLD_CHILD": {"autoTags": ["Poster"], "autoStar": 5}
        },
        "autoTriageRules": [
            {"id": "ar_1", "name": "Auto Pick 5 Star", "enabled": true, "minStar": 5}
        ],
        "moodboards": [
            {
                "id": "mb_1",
                "name": "Board A",
                "updatedAt": 1700000100.0,
                "items": [
                    {"id": "n_1", "itemId": "ITEM_AI_01", "x": 10.0, "y": 20.0, "w": 200.0, "h": 150.0, "zIndex": 1, "note": "Hero"}
                ]
            }
        ]
    });
    fs::write(
        state_dir.join("v7_meta").join(format!("{fnv_key}.json")),
        serde_json::to_vec_pretty(&v7_meta).unwrap(),
    )
    .unwrap();

    fs::write(
        state_dir.join("ocr").join(format!("{fnv_key}.json")),
        serde_json::to_vec(&serde_json::json!({"ITEM_AI_01": "NEON CYBER CITY"})).unwrap(),
    )
    .unwrap();
    fs::write(
        state_dir.join("ocr").join(format!("{fnv_key}.empty.json")),
        serde_json::to_vec(&serde_json::json!({"ITEM_EXIF_02": "1700000040:128"})).unwrap(),
    )
    .unwrap();

    fs::write(
        state_dir.join("semantic").join(&fnv_key).join("index.json"),
        br#"{"v":1}"#,
    )
    .unwrap();
    fs::write(
        state_dir
            .join("facecache")
            .join(&fnv_key)
            .join("index.json"),
        serde_json::to_vec(&serde_json::json!({
            "v": 2,
            "people": [{"id": "p_alice", "name": "Alice", "seq": 1, "favorite": true, "hidden": false}],
            "assign": {"ITEM_EXIF_02": ["p_alice"]}
        }))
        .unwrap(),
    )
    .unwrap();
    fs::write(
        state_dir
            .join("vision")
            .join(&fnv_key)
            .join("prints_v7.archive"),
        b"OPAQUE_VISION_BYTES",
    )
    .unwrap();
    fs::write(
        state_dir
            .join("thumbcache/native")
            .join(format!("l0_{fnv_key}_128v1.bin")),
        b"OPAQUE_L0_BIN_DO_NOT_PARSE",
    )
    .unwrap();
    fs::write(
        state_dir
            .join("thumbcache/native")
            .join(format!("l0_{fnv_key}_128v1.idx")),
        b"OPAQUE_L0_IDX_DO_NOT_PARSE",
    )
    .unwrap();

    lib
}

#[test]
fn full_lossless_migration_preserves_source_and_inherits_all_state() {
    let base = temp_test_dir("full");
    let state_dir = base.join("state");
    let src_lib = build_synthetic_eagle_library(&base, &state_dir);
    let dst_lib = base.join("Migrated.trovelib");

    let before_src_snapshot = snapshot_tree_digests(&src_lib);
    let before_state_files: Vec<PathBuf> = vec![
        state_dir
            .join("v7_meta")
            .join(format!("{}.json", legacy_fnv64_library_key(&src_lib))),
        state_dir
            .join("thumbcache/native")
            .join(format!("l0_{}_128v1.bin", legacy_fnv64_library_key(&src_lib))),
    ];

    let opts = MigrationOptions {
        file_mode: FileCopyMode::CloneFile,
        migrate_ai_cache: true,
        verify_sha256: true,
        dry_run: false,
        ..MigrationOptions::default()
    };
    let report =
        migrate_eagle_to_trovelib(&src_lib, &dst_lib, Some(&state_dir), opts).unwrap();

    // 1. Source Eagle library MUST have 0 bytes changed
    let after_src_snapshot = snapshot_tree_digests(&src_lib);
    assert_eq!(before_src_snapshot, after_src_snapshot);
    // Source STATE_DIR caches must NEVER be deleted
    for p in &before_state_files {
        assert!(p.is_file(), "source cache deleted: {}", p.display());
    }
    // No leftover `.migrating` directory
    assert!(!staging_path_for(&dst_lib).exists());
    assert!(dst_lib.is_dir());

    // 2. Verify counts & parity
    assert!(report.ok);
    assert!(report.verification.verified_ok);
    assert_eq!(report.migrated_items, 3);
    assert_eq!(report.deleted_items, 1);
    assert_eq!(report.missing_files, 1);
    assert_eq!(report.folders_migrated, 2);
    assert_eq!(report.smart_folders_migrated, 1);
    assert_eq!(report.tag_groups_migrated, 1);
    assert_eq!(report.saved_filters_migrated, 1);
    assert_eq!(report.thumb_files_migrated, 1);
    assert_eq!(report.sha256_verified, 2);
    assert_eq!(report.exif_probed, 1);
    assert_eq!(report.ai_meta_probed, 1);
    #[cfg(target_os = "macos")]
    assert_eq!(report.cloned_files + report.copied_files, 2);

    // 3. Open migrated `.trovelib` via `trove_store::Store` and inspect EVERY table
    let store = Store::open_managed(&dst_lib).unwrap();
    assert_eq!(store.library_id(), report.library_id);
    assert!(store.library_id().starts_with("trv_"));
    let proj = store.load_projection().unwrap();

    assert_eq!(proj.assets.len(), 3);
    assert_eq!(proj.folders.len(), 2);
    assert_eq!(proj.smart_folders.len(), 1);
    assert_eq!(proj.tag_groups.len(), 1);
    assert_eq!(proj.saved_filters.len(), 1);

    // Verify Item 1 (AI PNG + cleaned palette + extra_json + thumbnail + shadow tag + triage + OCR)
    let a1 = proj.assets.iter().find(|a| a.id == "ITEM_AI_01").unwrap();
    assert_eq!(a1.name, "Hero Poster");
    assert_eq!(a1.star, 5);
    assert_eq!(a1.triage, 1);
    assert_eq!(a1.dominant_rgb, Some(0x00112233));
    assert!(a1.palettes_json.as_deref().unwrap().contains("[17,34,51]"));
    assert!(!a1.palettes_json.as_deref().unwrap().contains("$$hashKey"));
    assert!(a1
        .extra_json
        .as_deref()
        .unwrap()
        .contains("preserve-me"));
    assert!(a1
        .extra_json
        .as_deref()
        .unwrap()
        .contains("GHOST_DELETED_FOLDER"));
    assert!(a1.content_sha256.as_ref().is_some_and(|h| h.len() == 32));
    assert!(a1.content_prefix_sha1.as_ref().is_some_and(|h| h.len() == 20));
    assert!(dst_lib.join("media").join(&a1.rel_path).is_file());
    let trel = a1.thumb_rel_path.as_deref().unwrap();
    assert!(trel.starts_with("attachments/"));
    assert!(dst_lib.join(trel).is_file());

    let ai1 = proj.asset_ai_meta.get("ITEM_AI_01").unwrap();
    assert!(ai1.prompt.contains("cyberpunk neon city"));
    assert_eq!(ai1.model_name.as_deref(), Some("flux1-dev"));
    assert_eq!(ai1.steps, Some(28));

    let ocr1 = proj.asset_ocr.get("ITEM_AI_01").unwrap();
    assert_eq!(ocr1.text, "NEON CYBER CITY");
    assert_eq!(
        proj.asset_shadow_tags.get("ITEM_AI_01").cloned(),
        Some(vec!["InternalHiddenTag".to_string()])
    );

    // Verify Item 2 (EXIF + OCR empty stamp + people)
    let a2 = proj.assets.iter().find(|a| a.id == "ITEM_EXIF_02").unwrap();
    assert_eq!(a2.triage, 2);
    let ex2 = proj.asset_exif.get("ITEM_EXIF_02").unwrap();
    assert_eq!(ex2.camera.as_deref(), Some("Fujifilm X-T5"));
    assert_eq!(ex2.iso, Some(400.0));
    let ocr2 = proj.asset_ocr.get("ITEM_EXIF_02").unwrap();
    assert_eq!(ocr2.empty_stamp.as_deref(), Some("1700000040:128"));
    assert_eq!(proj.people.len(), 1);
    assert_eq!(proj.people[0].name, "Alice");
    assert!(proj.people[0].favorite);
    assert_eq!(
        proj.asset_people.get("ITEM_EXIF_02").cloned(),
        Some(vec!["p_alice".to_string()])
    );

    // Verify Item 3 (deleted + missing + deletedTime preserved)
    let a3 = proj.assets.iter().find(|a| a.id == "ITEM_DEL_03").unwrap();
    assert!(a3.is_deleted);
    assert_eq!(a3.deleted_at_ms, Some(1700000070000));
    assert!(a3.is_missing);

    // Verify folder hierarchy + attributes + blueprint + v7 workflow tables
    let f_root = proj.folders.iter().find(|f| f.id == "FLD_ROOT").unwrap();
    assert_eq!(f_root.icon_color, "#3b82f6");
    assert_eq!(f_root.order_by, "NAME");
    assert!(!f_root.sort_increase);
    assert_eq!(f_root.password_hash, "hashed_secret");
    assert!(f_root
        .extra_json
        .as_deref()
        .unwrap()
        .contains("customFolderExtra"));
    let f_child = proj.folders.iter().find(|f| f.id == "FLD_CHILD").unwrap();
    assert_eq!(f_child.parent_id.as_deref(), Some("FLD_ROOT"));
    assert!(f_child
        .blueprint_json
        .as_deref()
        .unwrap()
        .contains("Poster"));

    // Verify tags (`starredTags` + `historyTags`)
    let t_min = proj.tags.iter().find(|t| t.name_lower == "minimal").unwrap();
    assert!(t_min.is_starred);
    assert!(t_min.in_history);
    let t_arch = proj
        .tags
        .iter()
        .find(|t| t.name_lower == "archiveonly")
        .unwrap();
    assert!(!t_arch.is_starred);
    assert!(t_arch.in_history);
    let t_star = proj
        .tags
        .iter()
        .find(|t| t.name_lower == "starredonly")
        .unwrap();
    assert!(t_star.is_starred);

    assert_eq!(proj.stacks.len(), 1);
    assert_eq!(proj.stacks[0].member_ids.len(), 2);
    assert_eq!(
        proj.tag_synonyms.get("sci-fi").map(String::as_str),
        Some("Cyberpunk")
    );
    assert_eq!(
        proj.tag_parents.get("cyberpunk"),
        Some(&vec!["Art".to_string()])
    );
    assert_eq!(proj.exclusive_folder_groups.len(), 1);
    assert_eq!(proj.auto_triage_rules.len(), 1);
    assert_eq!(proj.moodboards.len(), 1);
    assert_eq!(proj.moodboards[0].nodes.len(), 1);

    // Verify STATE_DIR derived caches cloned to new `<library_id>`
    let new_id = &report.library_id;
    assert!(state_dir.join("semantic").join(new_id).join("index.json").is_file());
    assert!(state_dir.join("facecache").join(new_id).join("index.json").is_file());
    assert!(state_dir
        .join("vision")
        .join(new_id)
        .join("prints_v7.archive")
        .is_file());
    assert!(state_dir
        .join("thumbcache/native")
        .join(format!("l0_{new_id}_128v1.bin"))
        .is_file());
    assert!(state_dir
        .join("thumbcache/native")
        .join(format!("l0_{new_id}_128v1.idx"))
        .is_file());
    assert!(state_dir
        .join("v7_meta")
        .join(format!("{new_id}.json"))
        .is_file());
    assert!(state_dir
        .join("ocr")
        .join(format!("{new_id}.json"))
        .is_file());

    // WAL must have been truncated by final `wal_checkpoint(TRUNCATE)`
    let wal_path = dst_lib.join("catalog.sqlite-wal");
    if wal_path.exists() {
        assert_eq!(fs::metadata(&wal_path).unwrap().len(), 0);
    }

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn async_handle_poll_json_and_cancel_cleanup_migrating_dir() {
    let base = temp_test_dir("cancel");
    let state_dir = base.join("state");
    let src_lib = base.join("Large.library");
    fs::create_dir_all(src_lib.join("images")).unwrap();
    fs::write(
        src_lib.join("metadata.json"),
        r#"{"name":"Large","folders":[],"smartFolders":[]}"#,
    )
    .unwrap();
    // Create 600 items so cancellation hits mid-flight reliably
    for i in 0..600 {
        let id = format!("IT_{i:04}");
        let d = src_lib.join("images").join(format!("{id}.info"));
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join(format!("pic_{i}.png")), b"dummy-payload").unwrap();
        fs::write(
            d.join("metadata.json"),
            format!(
                r#"{{"id":"{id}","name":"pic_{i}","ext":"png","size":13,"btime":{},"tags":[],"folders":[]}}"#,
                1700000000000i64 + i as i64
            ),
        )
        .unwrap();
    }

    let dst_cancel = base.join("Cancelled.trovelib");
    let handle = MigrationHandle::start(
        &src_lib,
        &dst_cancel,
        Some(&state_dir),
        MigrationOptions {
            file_mode: FileCopyMode::Copy,
            migrate_ai_cache: false,
            verify_sha256: false,
            dry_run: false,
            ..MigrationOptions::default()
        },
    )
    .unwrap();
    handle.cancel();
    let res = handle.join();
    // Either cancelled mid-flight or finished ultra-fast; if cancelled, zero residue!
    match res {
        Err(MigrationError::Cancelled) => {
            assert!(!dst_cancel.exists());
            assert!(!staging_path_for(&dst_cancel).exists());
        }
        Ok(rep) => {
            assert!(rep.ok);
            assert!(!staging_path_for(&dst_cancel).exists());
        }
        Err(e) => panic!("unexpected error: {e}"),
    }

    // Also test normal async completion + poll_json schema parity
    let dst_ok = base.join("AsyncDone.trovelib");
    let h2 = MigrationHandle::start(
        &src_lib,
        &dst_ok,
        Some(&state_dir),
        MigrationOptions::default(),
    )
    .unwrap();
    while !h2.is_done() {
        thread::sleep(std::time::Duration::from_millis(5));
    }
    let poll_str = h2.poll_json();
    let v: Value = serde_json::from_str(&poll_str).unwrap();
    assert_eq!(v["status"], "done");
    assert_eq!(v["isDone"], true);
    assert_eq!(v["succeeded"], true);
    assert_eq!(v["cancelled"], false);
    assert_eq!(v["totalItems"], 600);
    assert_eq!(v["processedItems"], 600);
    assert!(v["libraryId"].as_str().unwrap().starts_with("trv_"));
    let rep = h2.join().unwrap();
    assert_eq!(rep.migrated_items, 600);
    assert!(!staging_path_for(&dst_ok).exists());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn dry_run_and_hardlink_and_copy_modes_work() {
    let base = temp_test_dir("modes");
    let state_dir = base.join("state");
    let src_lib = build_synthetic_eagle_library(&base, &state_dir);

    // 1. Dry-run creates nothing on disk
    let dst_dry = base.join("Dry.trovelib");
    let rep_dry = migrate_eagle_to_trovelib(
        &src_lib,
        &dst_dry,
        Some(&state_dir),
        MigrationOptions {
            dry_run: true,
            ..MigrationOptions::default()
        },
    )
    .unwrap();
    assert!(rep_dry.ok);
    assert!(rep_dry.dry_run);
    assert_eq!(rep_dry.migrated_items, 3);
    assert!(!dst_dry.exists());
    assert!(!staging_path_for(&dst_dry).exists());

    // 2. HardLink mode
    let dst_hl = base.join("HardLink.trovelib");
    let rep_hl = migrate_eagle_to_trovelib(
        &src_lib,
        &dst_hl,
        Some(&state_dir),
        MigrationOptions {
            file_mode: FileCopyMode::HardLink,
            migrate_ai_cache: false,
            verify_sha256: false,
            dry_run: false,
            ..MigrationOptions::default()
        },
    )
    .unwrap();
    assert!(rep_hl.ok);
    assert_eq!(rep_hl.hardlinked_files, 2);
    assert_eq!(rep_hl.copied_files, 0);

    // 3. Copy mode
    let dst_cp = base.join("Copy.trovelib");
    let rep_cp = migrate_eagle_to_trovelib(
        &src_lib,
        &dst_cp,
        Some(&state_dir),
        MigrationOptions {
            file_mode: FileCopyMode::Copy,
            migrate_ai_cache: false,
            verify_sha256: false,
            dry_run: false,
            ..MigrationOptions::default()
        },
    )
    .unwrap();
    assert!(rep_cp.ok);
    assert_eq!(rep_cp.copied_files, 2);
    assert_eq!(rep_cp.cloned_files, 0);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn legacy_fnv64_key_matches_swift_algorithm() {
    // Exact golden vectors cross-checked against Swift `TrovePaths.legacyFNV64LibraryKey(for:)`:
    assert_eq!(
        legacy_fnv64_library_key(Path::new("/tmp/MyAssets.library")),
        "MyAssets_65a90bd25adcb6c0"
    );
    assert_eq!(
        legacy_fnv64_library_key(Path::new("/tmp/MyAssets.library/")),
        "MyAssets_65a90bd25adcb6c0"
    );
    assert_eq!(
        legacy_fnv64_library_key(Path::new("/Users/rain/Desktop/设计素材库.library")),
        "设计素材库_aeb7857b70a4452f"
    );
    assert_eq!(
        legacy_fnv64_library_key(Path::new(
            "/tmp/a/b/../VeryLongLibraryNameExceedingTwentyFourChars.library"
        )),
        "VeryLongLibraryNameExcee_1de6aa152cee8016"
    );
}

#[test]
fn package_directory_asset_and_corrupt_item_and_error_cleanup() {
    let base = temp_test_dir("edge");
    let state_dir = base.join("state");
    let src_lib = base.join("Edge.library");
    fs::create_dir_all(src_lib.join("images")).unwrap();
    fs::write(
        src_lib.join("metadata.json"),
        r#"{"name":"Edge","folders":[],"smartFolders":[]}"#,
    )
    .unwrap();

    // Item 1: macOS bundle directory (e.g. `.rtfd` package) as original
    let d1 = src_lib.join("images/PKG_01.info");
    fs::create_dir_all(d1.join("Notes.rtfd")).unwrap();
    fs::write(d1.join("Notes.rtfd/TXT.rtf"), b"hello bundle").unwrap();
    fs::write(
        d1.join("metadata.json"),
        r#"{"id":"PKG_01","name":"Notes","ext":"rtfd","size":12,"btime":1700000000000,"tags":["Doc"],"folders":[]}"#,
    )
    .unwrap();

    // Item 2: corrupt metadata.json -> skipped cleanly, does not break valid items
    let d2 = src_lib.join("images/BAD_02.info");
    fs::create_dir_all(&d2).unwrap();
    fs::write(d2.join("metadata.json"), b"{not-valid-json").unwrap();

    // Overlapping destination must fail without creating anything
    assert!(matches!(
        migrate_eagle_to_trovelib(
            &src_lib,
            &src_lib.join("nested.trovelib"),
            Some(&state_dir),
            MigrationOptions::default(),
        ),
        Err(MigrationError::InvalidDestination(_))
    ));

    // Migrate package item across all 3 copy modes
    for (idx, mode) in [
        FileCopyMode::CloneFile,
        FileCopyMode::HardLink,
        FileCopyMode::Copy,
    ]
    .into_iter()
    .enumerate()
    {
        let dst = base.join(format!("Edge_{idx}.trovelib"));
        let rep = migrate_eagle_to_trovelib(
            &src_lib,
            &dst,
            Some(&state_dir),
            MigrationOptions {
                file_mode: mode,
                migrate_ai_cache: false,
                verify_sha256: true,
                dry_run: false,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.migrated_items, 1);
        assert_eq!(rep.skipped_items, 1);
        assert_eq!(rep.corrupt_items.len(), 1);
        let store = Store::open_managed(&dst).unwrap();
        let proj = store.load_projection().unwrap();
        assert_eq!(proj.assets.len(), 1);
        let dst_bundle = dst.join("media").join(&proj.assets[0].rel_path);
        assert!(dst_bundle.is_dir());
        assert_eq!(
            fs::read(dst_bundle.join("TXT.rtf")).unwrap(),
            b"hello bundle"
        );
    }

    // Deterministic pre-set cancel flag cleans up `.migrating` completely
    let dst_cancelled = base.join("DetCancel.trovelib");
    let cancel_flag = Arc::new(AtomicBool::new(true));
    let res = run_migration(
        &src_lib,
        &dst_cancelled,
        Some(&state_dir),
        MigrationOptions::default(),
        None,
        Some(&cancel_flag),
        Instant::now(),
    );
    assert!(matches!(res, Err(MigrationError::Cancelled)));
    assert!(!dst_cancelled.exists());
    assert!(!staging_path_for(&dst_cancelled).exists());

    // StagingGuard removes created `.migrating` directory on drop
    let fake_staging = staging_path_for(&base.join("DropCheck.trovelib"));
    fs::create_dir_all(fake_staging.join("media")).unwrap();
    {
        let _guard = StagingGuard::new(fake_staging.clone());
        assert!(fake_staging.is_dir());
    }
    assert!(!fake_staging.exists());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn options_json_accepts_camel_and_snake_case_aliases() {
    let a: MigrationOptions = serde_json::from_str(
        r#"{"fileMode":"clonefile","migrateAICache":false,"verifySHA256":true,"dryRun":true}"#,
    )
    .unwrap();
    assert_eq!(a.file_mode, FileCopyMode::CloneFile);
    assert!(!a.migrate_ai_cache);
    assert!(a.verify_sha256);
    assert!(a.dry_run);

    let b: MigrationOptions = serde_json::from_str(
        r#"{"file_mode":"hard_link","migrate_ai_cache":true,"verify_sha256":false,"dry_run":false}"#,
    )
    .unwrap();
    assert_eq!(b.file_mode, FileCopyMode::HardLink);
    assert!(b.migrate_ai_cache);
    assert!(!b.verify_sha256);
    assert!(!b.dry_run);
}

#[test]
fn state_migrate_matches_registry_stable_key_and_legacy_sha1_without_mutating_registry() {
    let base = temp_test_dir("multikey");
    let state_dir = base.join("state");
    let src_lib = base.join("RegistryCase.library");
    fs::create_dir_all(src_lib.join("images/IT1.info")).unwrap();
    fs::write(
        src_lib.join("metadata.json"),
        r#"{"name":"RegLib","folders":[],"smartFolders":[]}"#,
    )
    .unwrap();
    fs::write(src_lib.join("images/IT1.info/pic.png"), b"PNGDATA").unwrap();
    fs::write(
        src_lib.join("images/IT1.info/metadata.json"),
        r#"{"id":"IT1","name":"pic","ext":"png","size":7,"btime":1700000000000,"tags":[],"folders":[]}"#,
    )
    .unwrap();

    // Register a custom stable_library_key in `library_registry.json` and place v7_meta under it,
    // and place ocr under the 40-char legacy SHA-1 key.
    let canon = trove_core::platform::canonicalize_best_effort(&src_lib);
    let norm = trove_core::platform::norm_path_str(&canon);
    let sha1_40 = trove_core::platform::legacy_library_key(&canon, 40);
    let stable_key = "lib_customstable1234";

    fs::create_dir_all(state_dir.join("v7_meta")).unwrap();
    fs::create_dir_all(state_dir.join("ocr")).unwrap();
    let reg_bytes = serde_json::to_vec_pretty(&serde_json::json!({
        "version": 1,
        "libraries": [{
            "library_key": stable_key,
            "legacy_library_key": sha1_40,
            "path": canon.to_string_lossy(),
            "norm_path": norm
        }]
    }))
    .unwrap();
    fs::write(state_dir.join("library_registry.json"), &reg_bytes).unwrap();
    fs::write(
        state_dir.join("v7_meta").join(format!("{stable_key}.json")),
        r#"{"version":7,"triageFlags":{"IT1":1}}"#,
    )
    .unwrap();
    fs::write(
        state_dir.join("ocr").join(format!("{sha1_40}.json")),
        r#"{"IT1":"SHA1 OCR TEXT"}"#,
    )
    .unwrap();

    let dst_lib = base.join("Out.trovelib");
    let rep = migrate_eagle_to_trovelib(
        &src_lib,
        &dst_lib,
        Some(&state_dir),
        MigrationOptions::default(),
    )
    .unwrap();
    assert!(rep.ok);
    assert_eq!(rep.state_migration.triage_migrated, 1);
    assert_eq!(rep.state_migration.ocr_entries_migrated, 1);
    // `library_registry.json` MUST remain byte-for-byte untouched (read-only lookup)
    assert_eq!(fs::read(state_dir.join("library_registry.json")).unwrap(), reg_bytes);

    let store = Store::open_managed(&dst_lib).unwrap();
    let proj = store.load_projection().unwrap();
    assert_eq!(proj.assets[0].triage, 1);
    assert_eq!(proj.asset_ocr.get("IT1").unwrap().text, "SHA1 OCR TEXT");

    // Verify CoW isolation: editing the migrated media file MUST NOT affect the source file!
    let migrated_media = dst_lib.join("media").join(&proj.assets[0].rel_path);
    fs::write(&migrated_media, b"MODIFIED_IN_TROVELIB").unwrap();
    assert_eq!(
        fs::read(src_lib.join("images/IT1.info/pic.png")).unwrap(),
        b"PNGDATA"
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn state_migrate_inherits_phash_and_watch_state_ledgers() {
    let base = temp_test_dir("phash_watch");
    let state_dir = base.join("state");
    let src_lib = build_synthetic_eagle_library(&base, &state_dir);
    let fnv_key = legacy_fnv64_library_key(&src_lib);

    // Seed phash and watch-state caches under legacy key
    fs::create_dir_all(state_dir.join("phash")).unwrap();
    fs::create_dir_all(state_dir.join("watch-state")).unwrap();
    fs::write(
        state_dir.join("phash").join(format!("{fnv_key}.sqlite")),
        b"PHASH_DB_PAYLOAD",
    )
    .unwrap();
    fs::write(
        state_dir.join("watch-state").join(format!("{fnv_key}.sqlite")),
        b"WATCH_LEDGER_PAYLOAD",
    )
    .unwrap();

    let dst_lib = base.join("Inherited.trovelib");
    let rep = migrate_eagle_to_trovelib(
        &src_lib,
        &dst_lib,
        Some(&state_dir),
        MigrationOptions::default(),
    )
    .unwrap();
    assert!(rep.ok);
    assert!(rep.state_migration.phash_files_migrated >= 1);
    assert!(rep.state_migration.watch_state_files_migrated >= 1);
    assert_eq!(
        fs::read(
            state_dir
                .join("phash")
                .join(format!("{}.sqlite", rep.library_id))
        )
        .unwrap(),
        b"PHASH_DB_PAYLOAD"
    );
    assert_eq!(
        fs::read(
            state_dir
                .join("watch-state")
                .join(format!("{}.sqlite", rep.library_id))
        )
        .unwrap(),
        b"WATCH_LEDGER_PAYLOAD"
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn checkpoint_and_resume_reuses_placed_media_and_rejects_mismatched_source() {
    let base = temp_test_dir("resume");
    let state_dir = base.join("state");
    let src_lib = build_synthetic_eagle_library(&base, &state_dir);
    let dst_lib = base.join("Resumed.trovelib");

    // Pre-populate a partial `.migrating` staging dir + checkpoint with ITEM_AI_01 already placed
    let staging = staging_path_for(&dst_lib);
    fs::create_dir_all(staging.join("media")).unwrap();
    let rel_ai = managed_media_rel_path("ITEM_AI_01", "Hero Poster", "png");
    let placed_ai = staging.join("media").join(&rel_ai);
    fs::create_dir_all(placed_ai.parent().unwrap()).unwrap();
    fs::copy(
        src_lib.join("images/ITEM_AI_01.info/Hero Poster.png"),
        &placed_ai,
    )
    .unwrap();

    let cp = MigrationCheckpoint {
        version: 1,
        src_path: src_lib.to_string_lossy().into_owned(),
        dst_path: dst_lib.to_string_lossy().into_owned(),
        library_id: "trv_partial_prev".to_string(),
        completed_ids: vec!["ITEM_AI_01".to_string()],
        updated_at_ms: now_ms(),
    };
    save_checkpoint_atomic(&staging, &cp).unwrap();

    // Without `--resume`, existing `.migrating` MUST fail cleanly
    assert!(matches!(
        migrate_eagle_to_trovelib(
            &src_lib,
            &dst_lib,
            Some(&state_dir),
            MigrationOptions::default(),
        ),
        Err(MigrationError::InvalidDestination(_))
    ));

    // Mismatched source with `--resume` MUST fail cleanly
    let other_src = base.join("Other.library");
    fs::create_dir_all(other_src.join("images")).unwrap();
    fs::write(other_src.join("metadata.json"), r#"{"name":"Other","folders":[]}"#).unwrap();
    assert!(matches!(
        migrate_eagle_to_trovelib(
            &other_src,
            &dst_lib,
            Some(&state_dir),
            MigrationOptions {
                resume: true,
                ..MigrationOptions::default()
            },
        ),
        Err(MigrationError::InvalidDestination(_))
    ));

    // With matching source and `--resume`, reuses ITEM_AI_01 and completes full verified library!
    let rep = migrate_eagle_to_trovelib(
        &src_lib,
        &dst_lib,
        Some(&state_dir),
        MigrationOptions {
            resume: true,
            verify_sha256: true,
            file_mode: FileCopyMode::Copy,
            ..MigrationOptions::default()
        },
    )
    .unwrap();
    assert!(rep.ok);
    assert!(rep.verification.verified_ok);
    assert_eq!(rep.migrated_items, 3);
    assert_eq!(rep.resumed_items, 1);
    assert_eq!(rep.copied_files, 1); // only ITEM_EXIF_02 needed copying; ITEM_DEL_03 is missing
    assert_eq!(rep.sha256_verified, 2);
    // Checkpoint file MUST NOT leak into final committed `.trovelib`
    assert!(!dst_lib.join(CHECKPOINT_FILENAME).exists());
    assert!(!staging.exists());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn trovepack_streaming_roundtrip_subset_merge_and_security_checks() {
    let base = temp_test_dir("trovepack");
    let state_dir = base.join("state");
    let src_eagle = build_synthetic_eagle_library(&base, &state_dir);
    let src_trovelib = base.join("Source.trovelib");
    migrate_eagle_to_trovelib(
        &src_eagle,
        &src_trovelib,
        Some(&state_dir),
        MigrationOptions::default(),
    )
    .unwrap();

    // 1. Full streaming pack & unpack roundtrip
    let full_pack = base.join("Full.trovepack");
    let pack_rep = pack_trovelib_to_trovepack(
        &src_trovelib,
        &full_pack,
        TrovePackOptions::default(),
    )
    .unwrap();
    assert!(pack_rep.ok);
    assert!(is_trovepack_file(&full_pack));
    assert_eq!(pack_rep.item_count, 3);
    assert_eq!(pack_rep.folder_count, 2);
    assert!(pack_rep.archive_bytes > 0);

    let inspected = inspect_trovepack(&full_pack).unwrap();
    assert!(inspected.ok);
    assert!(inspected.dry_run);
    assert_eq!(inspected.item_count, 3);

    let unpacked_full = base.join("UnpackedFull.trovelib");
    let unpack_rep = unpack_trovepack_to_trovelib(
        &full_pack,
        &unpacked_full,
        TroveUnpackOptions::default(),
    )
    .unwrap();
    assert!(unpack_rep.ok);
    assert!(unpack_rep.created_new_library);
    assert_eq!(unpack_rep.item_count, 3);
    assert!(unpack_rep.sha256_verified >= 4);

    let reopened = Store::open_managed(&unpacked_full).unwrap();
    let proj = reopened.load_projection().unwrap();
    assert_eq!(proj.assets.len(), 3);
    assert_eq!(proj.folders.len(), 2);
    assert!(proj.asset_ai_meta.contains_key("ITEM_AI_01"));
    assert!(proj.asset_exif.contains_key("ITEM_EXIF_02"));

    // 2. Subset pack (only ITEM_AI_01) + merge into existing fresh `.trovelib`
    let sub_pack = base.join("Subset.trovepack");
    let sub_rep = pack_trovelib_to_trovepack(
        &src_trovelib,
        &sub_pack,
        TrovePackOptions {
            item_ids: Some(vec!["ITEM_AI_01".to_string()]),
            compress_media: true,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(sub_rep.subset);
    assert_eq!(sub_rep.item_count, 1);

    let target_merge = base.join("TargetMerge.trovelib");
    let _seed = Store::create_managed(&target_merge, "Merge Dest").unwrap();
    drop(_seed);
    let merge_rep = unpack_trovepack_to_trovelib(
        &sub_pack,
        &target_merge,
        TroveUnpackOptions {
            merge_into_existing: true,
            dry_run: false,
        },
    )
    .unwrap();
    assert!(merge_rep.ok);
    assert!(!merge_rep.created_new_library);
    assert_eq!(merge_rep.item_count, 1);
    let merged_store = Store::open_managed(&target_merge).unwrap();
    let merged_proj = merged_store.load_projection().unwrap();
    assert_eq!(merged_proj.assets.len(), 1);
    assert_eq!(merged_proj.assets[0].id, "ITEM_AI_01");

    // 3. Zip-slip rejection test (craft malicious ZIP with `../evil.txt`)
    let evil_pack = base.join("EvilSlip.trovepack");
    {
        let mut zw = trovepack::StreamingZipWriter::create(&evil_pack).unwrap();
        zw.add_bytes("../evil.txt", b"pwned", false).unwrap();
        zw.finish().unwrap();
    }
    let evil_dst = base.join("ShouldNotExist.trovelib");
    let slip_err = unpack_trovepack_to_trovelib(
        &evil_pack,
        &evil_dst,
        TroveUnpackOptions::default(),
    );
    assert!(slip_err.is_err());
    assert!(!evil_dst.exists());
    assert!(!base.join("evil.txt").exists());

    // 4. Tampered SHA-256 checksum rejection
    let tampered_pack = base.join("Tampered.trovepack");
    {
        let mut zw = trovepack::StreamingZipWriter::create(&tampered_pack).unwrap();
        let e_db = zw.add_bytes("catalog.sqlite", b"not-a-db", false).unwrap();
        let bad_manifest = TrovePackManifest {
            format: "trovepack".to_string(),
            version: 1,
            created_at_ms: now_ms(),
            library_id: "trv_fake".to_string(),
            library_name: "Fake".to_string(),
            subset: false,
            item_count: 0,
            folder_count: 0,
            entries: vec![PackEntryManifest {
                path: e_db.path,
                size: e_db.size,
                sha256: "0".repeat(64), // intentionally wrong SHA-256
            }],
        };
        let mb = serde_json::to_vec(&bad_manifest).unwrap();
        zw.add_bytes("trovepack.json", &mb, true).unwrap();
        zw.finish().unwrap();
    }
    let bad_dst = base.join("BadHash.trovelib");
    let hash_err = unpack_trovepack_to_trovelib(
        &tampered_pack,
        &bad_dst,
        TroveUnpackOptions::default(),
    );
    assert!(matches!(hash_err, Err(MigrationError::VerificationFailed(_))));
    assert!(!bad_dst.exists());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn inplace_upgrade_and_anti_lockin_exports_work() {
    let base = temp_test_dir("convert_all");
    let state_dir = base.join("state");
    let ip_root = base.join("MyPhotos");
    fs::create_dir_all(ip_root.join("Travel/Tokyo")).unwrap();
    let jpg_bytes = make_jpeg_with_exif();
    let png_bytes = make_png_with_ai_text(
        "serene temple\nNegative prompt: blurry\nSteps: 20, Sampler: Euler a, Model: sdxl",
    );
    fs::write(ip_root.join("Travel/Tokyo/street.jpg"), &jpg_bytes).unwrap();
    fs::write(ip_root.join("poster.png"), &png_bytes).unwrap();

    // Mount & scan as In-Place library, add tag & star
    let mut ip_lib = trove_core::Library::open_inplace(
        &ip_root,
        &state_dir,
        &trove_store::InPlaceOpenOptions {
            initial_scan: Some(true),
            ..Default::default()
        },
    )
    .unwrap();
    let _ = ip_lib.reconcile_inplace(&[], true);
    drop(ip_lib);
    let mut ip_store = Store::open_inplace_in_state_dir(
        &ip_root,
        &state_dir,
        &trove_store::InPlaceOpenOptions {
            initial_scan: Some(false),
            ..Default::default()
        },
    )
    .unwrap();
    let ip_proj = ip_store.load_projection().unwrap();
    assert_eq!(ip_proj.assets.len(), 2);
    let street_id = ip_proj
        .assets
        .iter()
        .find(|a| a.name == "street")
        .unwrap()
        .id
        .clone();
    ip_store
        .update_assets_batch(
            &[trove_store::AssetPatch {
                asset_id: street_id.clone(),
                star: Some(4),
                annotation: Some("Favorite shot".to_string()),
                tags: Some(vec!["Japan".to_string()]),
                ..Default::default()
            }],
            "test",
        )
        .unwrap();
    let first_id = street_id;
    let old_ip_id = ip_store.library_id().to_string();
    drop(ip_store);

    // Seed phash cache under old In-Place library_id
    fs::create_dir_all(state_dir.join("phash")).unwrap();
    fs::write(
        state_dir.join("phash").join(format!("{old_ip_id}.sqlite")),
        b"IP_PHASH_DATA",
    )
    .unwrap();

    let before_ip_snap = snapshot_tree_digests(&ip_root);

    // 1. One-click In-Place → `.trovelib` archival upgrade
    let upgraded = base.join("Upgraded.trovelib");
    let up_rep = migrate_inplace_to_trovelib(
        &ip_root,
        &upgraded,
        Some(&state_dir),
        MigrationOptions {
            verify_sha256: true,
            ..MigrationOptions::default()
        },
    )
    .unwrap();
    assert!(up_rep.ok);
    assert!(up_rep.verification.verified_ok);
    assert_eq!(up_rep.migrated_items, 2);
    assert_eq!(up_rep.sha256_verified, 2);
    assert!(up_rep.state_migration.phash_files_migrated >= 1);
    // Zero pollution in In-Place source folder!
    assert_eq!(before_ip_snap, snapshot_tree_digests(&ip_root));

    // Verify upgraded `.trovelib` converted `fs` folders -> `virtual` and preserved star/tag
    let up_store = Store::open_managed(&upgraded).unwrap();
    let up_proj = up_store.load_projection().unwrap();
    assert_eq!(up_proj.assets.len(), 2);
    assert!(up_proj.folders.iter().all(|f| f.source == "virtual"));
    let upgraded_first = up_proj.assets.iter().find(|a| a.id == first_id).unwrap();
    assert_eq!(upgraded_first.star, 4);
    assert_eq!(upgraded_first.annotation, "Favorite shot");
    drop(up_store);

    // 2. Anti-lock-in export: `.trovelib` → plain directory + `.xmp` sidecars
    let dir_out = base.join("PlainExport");
    let dir_rep = export_trovelib_to_directory(
        &upgraded,
        &dir_out,
        DirExportOptions {
            write_xmp_sidecars: true,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(dir_rep.ok);
    assert_eq!(dir_rep.exported_items, 2);
    assert_eq!(dir_rep.xmp_written, 1);
    assert!(dir_out.join("trove-export-manifest.json").is_file());
    assert!(dir_out.join("Travel/Tokyo/street.jpg").is_file());
    assert!(dir_out.join("Travel/Tokyo/street.xmp").is_file());

    // 3. Anti-lock-in export: `.trovelib` → Eagle `.library` (readable by `trove_core::Library::open`)
    let eagle_out = base.join("ExportedBack.library");
    let eagle_rep = export_trovelib_to_eagle(
        &upgraded,
        &eagle_out,
        EagleExportOptions::default(),
    )
    .unwrap();
    assert!(eagle_rep.ok);
    assert_eq!(eagle_rep.exported_items, 2);
    assert!(eagle_out.join("metadata.json").is_file());
    assert!(eagle_out.join("tags.json").is_file());
    assert!(eagle_out.join("saved-filters.json").is_file());

    let reopened_eagle = trove_core::Library::open(&eagle_out, None).unwrap();
    assert_eq!(reopened_eagle.records.len(), 2);
    let reloaded_first = reopened_eagle
        .records
        .iter()
        .find(|r| r.id == first_id)
        .unwrap();
    assert_eq!(reloaded_first.star, Some(4));
    assert!(reloaded_first.tags.iter().any(|t| t == "Japan"));

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn trovepack_merge_rejects_tampered_sqlite_traversal_and_darwin_symlinks() {
    let base = temp_test_dir("pack_sec");

    // Case A: Legitimate ZIP structure + valid SHA-256 manifest, BUT tampered `catalog.sqlite`
    // with `rel_path = "../../pwned.png"` (and Case B: `thumb_rel_path = "../../thumb_pwn.png"`).
    for (tag, bad_rel, bad_thumb) in [
        ("rel_traversal", "../../pwned.png", None),
        ("thumb_traversal", "00/A1__ok.png", Some("../../thumb_pwn.png")),
        ("thumb_wrong_prefix", "00/A1__ok.png", Some("catalog.sqlite")),
    ] {
        let src_lib = base.join(format!("Src_{tag}.trovelib"));
        let mut st = Store::create_managed(&src_lib, "TamperSrc").unwrap();
        let valid_rel = "00/A1__ok.png";
        let abs_m = src_lib.join("media").join(valid_rel);
        fs::create_dir_all(abs_m.parent().unwrap()).unwrap();
        fs::write(&abs_m, b"PAYLOAD").unwrap();
        st.upsert_assets_batch(
            &[trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: "A1".into(),
                    root_id: "managed".into(),
                    rel_path: valid_rel.into(),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: "ok".into(),
                    ext: "png".into(),
                    mime: Some("image/png".into()),
                    width: Some(1.0),
                    height: Some(1.0),
                    size_bytes: 7,
                    duration_sec: None,
                    btime_ms: 1700000000000,
                    mtime_ms: 1700000000000,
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
            }],
            "seed",
        )
        .unwrap();
        // Tamper SQLite rows directly before packing
        st.conn()
            .execute(
                "UPDATE assets SET rel_path = ?1, thumb_rel_path = ?2 WHERE id = 'A1'",
                params![bad_rel, bad_thumb],
            )
            .unwrap();
        st.checkpoint(true).unwrap();
        drop(st);

        // Pack a structurally valid `.trovepack` with matching SHA-256 for the tampered catalog
        let evil_pack = base.join(format!("Tampered_{tag}.trovepack"));
        let mut zw = trovepack::StreamingZipWriter::create(&evil_pack).unwrap();
        let e_db = zw
            .add_file_stream("catalog.sqlite", &src_lib.join("catalog.sqlite"), false)
            .unwrap();
        let e_man = zw
            .add_file_stream("manifest.json", &src_lib.join("manifest.json"), true)
            .unwrap();
        let manifest = TrovePackManifest {
            format: "trovepack".into(),
            version: 1,
            created_at_ms: now_ms(),
            library_id: "trv_tampered".into(),
            library_name: "Tampered".into(),
            subset: true,
            item_count: 1,
            folder_count: 0,
            entries: vec![e_db, e_man],
        };
        zw.add_bytes(
            "trovepack.json",
            &serde_json::to_vec(&manifest).unwrap(),
            true,
        )
        .unwrap();
        zw.finish().unwrap();

        let dst_merge = base.join(format!("Dst_{tag}.trovelib"));
        let _dst = Store::create_managed(&dst_merge, "MergeDst").unwrap();
        drop(_dst);

        let res = unpack_trovepack_to_trovelib(
            &evil_pack,
            &dst_merge,
            TroveUnpackOptions {
                merge_into_existing: true,
                dry_run: false,
            },
        );
        assert!(
            matches!(res, Err(MigrationError::InvalidSource(_))),
            "expected InvalidSource for {tag}, got: {res:?}"
        );
        assert!(!base.join("pwned.png").exists());
        assert!(!base.join("thumb_pwn.png").exists());
        // Destination catalog MUST remain completely untouched (0 assets inserted)
        let check_store = Store::open_managed(&dst_merge).unwrap();
        assert_eq!(check_store.load_projection().unwrap().assets.len(), 0);
    }

    // Case C: macOS Darwin (ver_made_by host OS = 19) symlink entry in ZIP MUST be rejected
    let darwin_sym_pack = base.join("DarwinSymlink.trovepack");
    {
        let mut raw = Vec::new();
        let name = b"media/00/link.png";
        let payload = b"/etc/passwd";
        let crc = crc32fast::hash(payload);
        // Local file header
        raw.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
        raw.extend_from_slice(&20u16.to_le_bytes()); // version needed
        raw.extend_from_slice(&0u16.to_le_bytes()); // flags
        raw.extend_from_slice(&0u16.to_le_bytes()); // stored
        raw.extend_from_slice(&0u16.to_le_bytes()); // mtime
        raw.extend_from_slice(&0u16.to_le_bytes()); // mdate
        raw.extend_from_slice(&crc.to_le_bytes());
        raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        raw.extend_from_slice(&(name.len() as u16).to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes()); // extra len
        raw.extend_from_slice(name);
        raw.extend_from_slice(payload);

        let cd_off = raw.len() as u32;
        // Central directory header with ver_made_by host OS = 19 (macOS Darwin) + S_IFLNK (0o120777)
        let ver_made_by: u16 = (19u16 << 8) | 20u16;
        let ext_attr: u32 = (0o120_777u32) << 16;
        raw.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
        raw.extend_from_slice(&ver_made_by.to_le_bytes());
        raw.extend_from_slice(&20u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&crc.to_le_bytes());
        raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        raw.extend_from_slice(&(name.len() as u16).to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&ext_attr.to_le_bytes());
        raw.extend_from_slice(&0u32.to_le_bytes()); // local header offset
        raw.extend_from_slice(name);
        let cd_size = (raw.len() as u32) - cd_off;

        // EOCD
        raw.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        raw.extend_from_slice(&1u16.to_le_bytes());
        raw.extend_from_slice(&1u16.to_le_bytes());
        raw.extend_from_slice(&cd_size.to_le_bytes());
        raw.extend_from_slice(&cd_off.to_le_bytes());
        raw.extend_from_slice(&0u16.to_le_bytes());
        fs::write(&darwin_sym_pack, &raw).unwrap();
    }
    let dst_sym = base.join("ShouldRejectDarwinSym.trovelib");
    let sym_res = unpack_trovepack_to_trovelib(
        &darwin_sym_pack,
        &dst_sym,
        TroveUnpackOptions::default(),
    );
    assert!(
        matches!(sym_res, Err(MigrationError::InvalidSource(_))),
        "expected Darwin symlink rejection, got: {sym_res:?}"
    );
    assert!(!dst_sym.exists());

    let _ = fs::remove_dir_all(&base);
}
