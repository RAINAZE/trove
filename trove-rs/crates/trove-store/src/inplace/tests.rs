use super::*;
use crate::{probe_library, AssetPatch, FolderCreate, LibraryKind, TagMutation};
use serde_json::json;
use std::sync::atomic::{AtomicU64, Ordering};

static INPLACE_TEST_SEQ: AtomicU64 = AtomicU64::new(1);

fn temp_dir(tag: &str) -> PathBuf {
    let n = INPLACE_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "trove_inplace_test_{}_{}_{}",
        tag,
        std::process::id(),
        n
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

/// Minimal valid PNG header (8-byte sig + IHDR chunk) with chosen dimensions + unique payload.
fn make_png_bytes(w: u32, h: u32, salt: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(64 + salt.len());
    out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    out.extend_from_slice(&13u32.to_be_bytes());
    out.extend_from_slice(b"IHDR");
    out.extend_from_slice(&w.to_be_bytes());
    out.extend_from_slice(&h.to_be_bytes());
    out.extend_from_slice(&[8, 2, 0, 0, 0]); // 8-bit RGB
    out.extend_from_slice(&[0, 0, 0, 0]); // dummy CRC
    out.extend_from_slice(salt);
    out
}

fn collect_all_rel_entries(root: &Path) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(d) = stack.pop() {
        if let Ok(rd) = fs::read_dir(&d) {
            for e in rd.flatten() {
                let p = e.path();
                if let Ok(rel) = p.strip_prefix(root) {
                    out.insert(rel.to_string_lossy().replace('\\', "/"));
                }
                if e.file_type().is_ok_and(|t| t.is_dir()) {
                    stack.push(p);
                }
            }
        }
    }
    out
}

#[test]
fn inplace_zero_pollution_ignore_globs_packages_and_fs_vs_virtual_folders() {
    let base = temp_dir("zero_poll");
    let state_dir = base.join("state");
    let user_root = base.join("MyProject");

    // 3 nested subdirs + ignored dirs + package bundle + custom glob ignored dir
    fs::create_dir_all(user_root.join("2025/Portrait/Final")).unwrap();
    fs::create_dir_all(user_root.join(".git/objects")).unwrap();
    fs::create_dir_all(user_root.join("node_modules/pkg")).unwrap();
    fs::create_dir_all(user_root.join("target/debug")).unwrap();
    fs::create_dir_all(user_root.join("cache_tmp")).unwrap();
    fs::create_dir_all(user_root.join("MockUI.sketch/pages")).unwrap();
    fs::create_dir_all(user_root.join("Helper.app/Contents/Resources")).unwrap();

    fs::write(user_root.join("root_shot.png"), make_png_bytes(800, 600, b"root")).unwrap();
    fs::write(
        user_root.join("2025/Portrait/Final/hero.png"),
        make_png_bytes(1920, 1080, b"hero"),
    )
    .unwrap();
    fs::write(user_root.join(".git/objects/leak.png"), make_png_bytes(10, 10, b"git")).unwrap();
    fs::write(
        user_root.join("node_modules/pkg/icon.png"),
        make_png_bytes(16, 16, b"nm"),
    )
    .unwrap();
    fs::write(
        user_root.join("target/debug/out.png"),
        make_png_bytes(32, 32, b"tgt"),
    )
    .unwrap();
    fs::write(user_root.join(".DS_Store"), b"junk").unwrap();
    fs::write(user_root.join(".hidden.png"), make_png_bytes(10, 10, b"hid")).unwrap();
    fs::write(
        user_root.join("cache_tmp/skip.png"),
        make_png_bytes(10, 10, b"glob"),
    )
    .unwrap();
    fs::write(user_root.join("MockUI.sketch/document.json"), b"{}").unwrap();
    fs::write(
        user_root.join("MockUI.sketch/pages/preview.png"),
        make_png_bytes(100, 100, b"inner"),
    )
    .unwrap();
    fs::write(
        user_root.join("Helper.app/Contents/Resources/app.png"),
        make_png_bytes(64, 64, b"app"),
    )
    .unwrap();

    let snapshot_before = collect_all_rel_entries(&user_root);

    let opts = InPlaceOpenOptions {
        name: Some("MyProject".into()),
        ignore_globs: Some(vec!["cache_tmp/**".into()]),
        ..Default::default()
    };
    let mut store = Store::open_inplace_in_state_dir(&user_root, &state_dir, &opts).unwrap();
    assert!(!store.is_offline());
    let rep = store.reconcile_paths(&[], true).unwrap();

    // Hard invariant: ZERO files added/modified inside user_root!
    let snapshot_after = collect_all_rel_entries(&user_root);
    assert_eq!(
        snapshot_before, snapshot_after,
        "In-Place mode MUST write ZERO files inside user directory!"
    );
    assert!(state_dir.join("inplace_registry.json").is_file());
    assert!(inplace_catalog_path(&state_dir, store.library_id()).is_file());

    // Expect exactly 3 assets: root_shot.png, 2025/Portrait/Final/hero.png, MockUI.sketch
    assert_eq!(rep.added, 3, "rep={rep:?}");
    assert!(rep.skipped_ignored >= 6, "rep={rep:?}");

    let proj = store.load_projection().unwrap();
    assert_eq!(proj.assets.len(), 3);
    let hero = proj
        .assets
        .iter()
        .find(|a| a.rel_path == "2025/Portrait/Final/hero.png")
        .unwrap();
    assert_eq!(hero.width, Some(1920.0));
    assert_eq!(hero.height, Some(1080.0));
    assert!(proj.assets.iter().any(|a| a.rel_path == "MockUI.sketch" && a.ext == "sketch"));
    assert!(!proj.assets.iter().any(|a| a.rel_path.contains("preview.png")));

    // Verify physical folder hierarchy projected (`2025` -> `2025/Portrait` -> `2025/Portrait/Final`)
    let fs_folders: Vec<&FolderRow> = proj.folders.iter().filter(|f| f.source == "fs").collect();
    assert_eq!(fs_folders.len(), 3);
    let final_fld = fs_folders
        .iter()
        .find(|f| f.fs_rel_dir.as_deref() == Some("2025/Portrait/Final"))
        .unwrap();
    assert_eq!(
        proj.asset_folders.get(&hero.id).unwrap(),
        &vec![final_fld.id.clone()]
    );

    // Create a virtual collection and assign hero to it -> rescan must preserve virtual folder & link!
    store
        .create_folders_batch(
            &[FolderCreate {
                id: "virt_fav".into(),
                parent_id: None,
                name: "Favorites".into(),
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
            "建虚拟合集",
        )
        .unwrap();
    store
        .update_assets_batch(
            &[AssetPatch {
                asset_id: hero.id.clone(),
                folder_ids: Some(vec![final_fld.id.clone(), "virt_fav".into()]),
                ..Default::default()
            }],
            "加入合集",
        )
        .unwrap();

    let rep2 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(rep2.unchanged, 3);
    assert_eq!(rep2.added, 0);
    let proj2 = store.load_projection().unwrap();
    assert!(proj2.folders.iter().any(|f| f.id == "virt_fav" && f.source == "virtual"));
    assert!(proj2.asset_folders[&hero.id].contains(&"virt_fav".to_string()));

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn inplace_l1_move_rename_chain_swap_and_atomic_save_inode_swap() {
    let base = temp_dir("l1_moves");
    let state_dir = base.join("state");
    let root = base.join("Photos");
    fs::create_dir_all(root.join("dir_a")).unwrap();
    fs::create_dir_all(root.join("dir_b")).unwrap();
    fs::write(root.join("dir_a/alpha.png"), make_png_bytes(400, 300, b"alpha_v1")).unwrap();
    fs::write(root.join("dir_a/beta.png"), make_png_bytes(500, 500, b"beta_v1")).unwrap();
    fs::write(root.join("dir_a/gamma.png"), make_png_bytes(600, 400, b"gamma_v1")).unwrap();

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
            .unwrap();
    store.reconcile_paths(&[], true).unwrap();
    let p0 = store.load_projection().unwrap();
    let alpha_id = p0.assets.iter().find(|a| a.rel_path == "dir_a/alpha.png").unwrap().id.clone();
    let beta_id = p0.assets.iter().find(|a| a.rel_path == "dir_a/beta.png").unwrap().id.clone();
    let gamma_id = p0.assets.iter().find(|a| a.rel_path == "dir_a/gamma.png").unwrap().id.clone();

    // Add virtual collection + custom alias + tags + star + triage on alpha
    store
        .create_folders_batch(
            &[FolderCreate {
                id: "v_board".into(),
                parent_id: None,
                name: "Mood".into(),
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
            "建合集",
        )
        .unwrap();
    let dir_a_fid = p0
        .folders
        .iter()
        .find(|f| f.fs_rel_dir.as_deref() == Some("dir_a"))
        .unwrap()
        .id
        .clone();
    store
        .update_assets_batch(
            &[AssetPatch {
                asset_id: alpha_id.clone(),
                name: Some("Custom Alias Title".into()),
                star: Some(5),
                triage: Some(1),
                tags: Some(vec!["hero".into(), "keep".into()]),
                folder_ids: Some(vec![dir_a_fid, "v_board".into()]),
                ..Default::default()
            }],
            "标记",
        )
        .unwrap();

    // L1 Move alpha across dirs -> test incremental reconcile with ONLY the new path!
    fs::rename(root.join("dir_a/alpha.png"), root.join("dir_b/alpha_moved.png")).unwrap();
    let rep_mv = store
        .reconcile_paths(&[root.join("dir_b/alpha_moved.png").to_string_lossy().into_owned()], false)
        .unwrap();
    assert_eq!(rep_mv.moved, 1, "rep={rep_mv:?}");
    assert_eq!(rep_mv.added, 0);

    let p1 = store.load_projection().unwrap();
    let alpha_after = p1.assets.iter().find(|a| a.id == alpha_id).unwrap();
    assert_eq!(alpha_after.rel_path, "dir_b/alpha_moved.png");
    assert_eq!(alpha_after.name, "Custom Alias Title", "custom alias must be preserved");
    assert_eq!(alpha_after.star, 5);
    assert_eq!(alpha_after.triage, 1);
    assert_eq!(p1.asset_tags[&alpha_id].len(), 2);
    let dir_b_fid = p1
        .folders
        .iter()
        .find(|f| f.fs_rel_dir.as_deref() == Some("dir_b"))
        .unwrap()
        .id
        .clone();
    assert!(p1.asset_folders[&alpha_id].contains(&dir_b_fid));
    assert!(p1.asset_folders[&alpha_id].contains(&"v_board".to_string()));

    // Chain rename: gamma -> tmp, beta -> gamma, tmp -> beta (swap in one batch!)
    fs::rename(root.join("dir_a/gamma.png"), root.join("dir_a/swap_tmp.png")).unwrap();
    fs::rename(root.join("dir_a/beta.png"), root.join("dir_a/gamma.png")).unwrap();
    fs::rename(root.join("dir_a/swap_tmp.png"), root.join("dir_a/beta.png")).unwrap();
    let rep_swap = store
        .reconcile_paths(
            &["dir_a/beta.png".into(), "dir_a/gamma.png".into()],
            false,
        )
        .unwrap();
    // Because both paths existed in DB, swapping inodes at existing paths updates both in place cleanly!
    assert_eq!(rep_swap.added, 0);
    assert_eq!(rep_swap.missing, 0);

    // Chain rename to brand new path: dir_a/gamma.png -> dir_b/gamma2.png AND dir_a/beta.png -> dir_a/gamma.png
    fs::rename(root.join("dir_a/gamma.png"), root.join("dir_b/gamma2.png")).unwrap();
    fs::rename(root.join("dir_a/beta.png"), root.join("dir_a/gamma.png")).unwrap();
    let rep_chain = store
        .reconcile_paths(
            &[
                "dir_a/beta.png".into(),
                "dir_a/gamma.png".into(),
                "dir_b/gamma2.png".into(),
            ],
            false,
        )
        .unwrap();
    assert_eq!(rep_chain.added, 0, "chain={rep_chain:?}");
    assert_eq!(rep_chain.missing, 0, "chain={rep_chain:?}");
    let _ = (beta_id, gamma_id);

    // Atomic-save inode swap at same rel_path (write temp file then rename over alpha_moved.png)
    let old_ino = alpha_after.fs_ino;
    let tmp_save = base.join("atomic_save.tmp");
    fs::write(&tmp_save, make_png_bytes(2560, 1440, b"alpha_v2_bigger_payload")).unwrap();
    fs::rename(&tmp_save, root.join("dir_b/alpha_moved.png")).unwrap();

    let rep_atomic = store
        .reconcile_paths(&["dir_b/alpha_moved.png".into()], false)
        .unwrap();
    assert_eq!(rep_atomic.updated, 1, "rep={rep_atomic:?}");
    assert_eq!(rep_atomic.added, 0);
    let p2 = store.load_projection().unwrap();
    let alpha_v2 = p2.assets.iter().find(|a| a.id == alpha_id).unwrap();
    assert_ne!(alpha_v2.fs_ino, old_ino);
    assert_eq!(alpha_v2.width, Some(2560.0));
    assert_eq!(alpha_v2.height, Some(1440.0));
    assert_eq!(alpha_v2.star, 5);
    assert_eq!(p2.asset_tags[&alpha_id].len(), 2);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn inplace_l2_cross_volume_unique_match_and_ambiguity_guard() {
    let base = temp_dir("l2_xvol");
    let state_dir = base.join("state");
    let root = base.join("CrossVol");
    fs::create_dir_all(root.join("dst")).unwrap();

    fs::write(root.join("unique.png"), make_png_bytes(640, 480, b"unique_content_xyz")).unwrap();
    fs::write(root.join("dup1.png"), make_png_bytes(320, 240, b"identical_dup_bytes")).unwrap();
    fs::write(root.join("dup2.png"), make_png_bytes(320, 240, b"identical_dup_bytes")).unwrap();

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
            .unwrap();
    store.reconcile_paths(&[], true).unwrap();
    let p0 = store.load_projection().unwrap();
    let uniq_id = p0.assets.iter().find(|a| a.rel_path == "unique.png").unwrap().id.clone();
    store
        .mutate_tags(
            &TagMutation::AddToAssets {
                asset_ids: vec![uniq_id.clone()],
                tags: vec!["xvol_tag".into()],
                is_shadow: false,
            },
            "加标签",
        )
        .unwrap();

    // Simulate cross-volume move of unique.png (copy -> new inode, then delete original)
    fs::copy(root.join("unique.png"), root.join("dst/unique_xvol.png")).unwrap();
    fs::remove_file(root.join("unique.png")).unwrap();

    let rep = store
        .reconcile_paths(&["unique.png".into(), "dst/unique_xvol.png".into()], false)
        .unwrap();
    assert_eq!(rep.moved, 1, "rep={rep:?}");
    assert_eq!(rep.relinked, 1, "rep={rep:?}");
    assert_eq!(rep.added, 0);
    assert_eq!(rep.missing, 0);
    let p1 = store.load_projection().unwrap();
    let uniq_after = p1.assets.iter().find(|a| a.id == uniq_id).unwrap();
    assert_eq!(uniq_after.rel_path, "dst/unique_xvol.png");
    assert_eq!(p1.asset_tags[&uniq_id], vec!["xvol_tag".to_string()]);

    // Ambiguity guard: both identical dup1 & dup2 cross-volume moved -> MUST NOT mis-match
    fs::copy(root.join("dup1.png"), root.join("dst/dup_a.png")).unwrap();
    fs::copy(root.join("dup2.png"), root.join("dst/dup_b.png")).unwrap();
    fs::remove_file(root.join("dup1.png")).unwrap();
    fs::remove_file(root.join("dup2.png")).unwrap();

    let rep_dup = store
        .reconcile_paths(
            &[
                "dup1.png".into(),
                "dup2.png".into(),
                "dst/dup_a.png".into(),
                "dst/dup_b.png".into(),
            ],
            false,
        )
        .unwrap();
    assert_eq!(rep_dup.relinked, 0, "ambiguous L2 match must not relink");
    assert_eq!(rep_dup.missing, 2);
    assert_eq!(rep_dup.added, 2);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn inplace_l3_missing_relink_offline_root_rename_and_is_deleted_iron_law() {
    let base = temp_dir("l3_iron_law");
    let state_dir = base.join("state");
    let root = base.join("CameraRoll");
    fs::create_dir_all(root.join("sub")).unwrap();
    fs::write(root.join("keep.png"), make_png_bytes(100, 100, b"keep")).unwrap();
    fs::write(root.join("hide_me.png"), make_png_bytes(100, 100, b"hide")).unwrap();
    fs::write(root.join("vanish.png"), make_png_bytes(100, 100, b"vanish")).unwrap();

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
            .unwrap();
    let lib_id = store.library_id().to_string();
    store.reconcile_paths(&[], true).unwrap();
    let p0 = store.load_projection().unwrap();
    let hide_id = p0.assets.iter().find(|a| a.rel_path == "hide_me.png").unwrap().id.clone();
    let vanish_id = p0.assets.iter().find(|a| a.rel_path == "vanish.png").unwrap().id.clone();

    // Iron law: mark hide_me.png as is_deleted = 1 (hide from Trove index without touching disk)
    store
        .update_assets_batch(
            &[AssetPatch {
                asset_id: hide_id.clone(),
                is_deleted: Some(true),
                deleted_at_ms: Some(Some(now_ms())),
                ..Default::default()
            }],
            "仅从 Trove 隐藏",
        )
        .unwrap();
    assert!(root.join("hide_me.png").is_file(), "disk file must remain untouched");

    // Full rescan + incremental rescan MUST preserve is_deleted = 1!
    store.reconcile_paths(&[], true).unwrap();
    store.reconcile_paths(&["hide_me.png".into()], false).unwrap();
    let p1 = store.load_projection().unwrap();
    assert!(
        p1.assets.iter().find(|a| a.id == hide_id).unwrap().is_deleted,
        "is_deleted=1 MUST survive full and incremental rescans!"
    );

    // Undo restores hide_me.png cleanly
    store.undo().unwrap();
    assert!(
        !store
            .load_projection()
            .unwrap()
            .assets
            .iter()
            .find(|a| a.id == hide_id)
            .unwrap()
            .is_deleted
    );

    // L3 missing + relink_missing_asset + boundary guard
    fs::remove_file(root.join("vanish.png")).unwrap();
    let rep_miss = store.reconcile_paths(&["vanish.png".into()], false).unwrap();
    assert_eq!(rep_miss.missing, 1);
    assert!(
        store
            .load_projection()
            .unwrap()
            .assets
            .iter()
            .find(|a| a.id == vanish_id)
            .unwrap()
            .is_missing
    );

    // Reject relink outside root boundary
    let outside = base.join("outside.png");
    fs::write(&outside, make_png_bytes(50, 50, b"out")).unwrap();
    assert!(store
        .relink_missing_asset(&vanish_id, &outside.to_string_lossy(), "越界重连")
        .is_err());

    // Valid relink inside root
    fs::write(root.join("sub/found.png"), make_png_bytes(120, 120, b"found")).unwrap();
    store
        .relink_missing_asset(&vanish_id, "sub/found.png", "重定位缺失文件")
        .unwrap();
    let p_rel = store.load_projection().unwrap();
    let v_row = p_rel.assets.iter().find(|a| a.id == vanish_id).unwrap();
    assert!(!v_row.is_missing);
    assert_eq!(v_row.rel_path, "sub/found.png");
    drop(store);

    // Root directory rename/move auto-reconnection via (volume_uuid/dev, root_ino)!
    let renamed_root = base.join("CameraRoll_Renamed");
    fs::rename(&root, &renamed_root).unwrap();
    let probe_moved = probe_library(&renamed_root, Some(&state_dir));
    assert_eq!(probe_moved.library_kind, LibraryKind::InPlace);
    assert_eq!(probe_moved.library_id.as_deref(), Some(lib_id.as_str()));

    let reopened = Store::open_inplace_in_state_dir(
        &renamed_root,
        &state_dir,
        &InPlaceOpenOptions::default(),
    )
    .unwrap();
    assert_eq!(reopened.library_id(), lib_id);
    assert!(!reopened.is_offline());
    assert_eq!(reopened.load_projection().unwrap().assets.len(), 3);
    drop(reopened);

    // Offline volume simulation: move root away so registered path is unreachable!
    let hidden_away = base.join("DetachedVolume");
    fs::rename(&renamed_root, &hidden_away).unwrap();
    let probe_off = probe_library(&renamed_root, Some(&state_dir));
    assert_eq!(probe_off.library_kind, LibraryKind::InPlace);
    assert!(!probe_off.exists);

    let mut offline_store = Store::open_inplace_in_state_dir(
        &renamed_root,
        &state_dir,
        &InPlaceOpenOptions::default(),
    )
    .unwrap();
    assert!(offline_store.is_offline(), "unmounted root must open offline");
    let rep_off = offline_store.reconcile_paths(&[], true).unwrap();
    assert!(rep_off.offline);
    assert_eq!(rep_off.missing, 0);
    // All 3 records MUST remain intact and NOT marked missing!
    let p_off = offline_store.load_projection().unwrap();
    assert_eq!(p_off.assets.len(), 3);
    assert!(p_off.assets.iter().all(|a| !a.is_missing));

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn workflow_json_crud_undo_redo_snapshot_and_delta_exif_ai() {
    let base = temp_dir("workflow_json");
    let state_dir = base.join("state");
    let root = base.join("StudioDir");
    fs::create_dir_all(&root).unwrap();
    for i in 0..20 {
        fs::write(
            root.join(format!("img_{i:02}.png")),
            make_png_bytes(1024, 768, format!("img_{i}").as_bytes()),
        )
        .unwrap();
    }

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state_dir, &InPlaceOpenOptions::default())
            .unwrap();
    // Use reconcile_paths_with_probe to inject synthetic EXIF & AI meta
    let rep = store
        .reconcile_paths_with_probe(&[], true, |path, ext, is_pkg| {
            let mut pr = basic_file_probe(path, ext, is_pkg);
            pr.exif = Some(AssetExifRow {
                asset_id: String::new(),
                camera: Some("Leica Q3".into()),
                lens: Some("Summilux 28mm f/1.7".into()),
                iso: Some(100.0),
                aperture: Some(1.7),
                focal_length: Some(28.0),
                shutter_sec: Some(0.002),
                taken_at_ms: Some(1_710_000_000_000),
                orientation: Some(1),
                color_space: Some("Display P3".into()),
                gps_lat: None,
                gps_lon: None,
                raw_exif_json: None,
            });
            pr.ai_meta = Some(AssetAiMetaRow {
                asset_id: String::new(),
                generator: Some("ComfyUI".into()),
                prompt: "cinematic studio portrait lighting".into(),
                negative_prompt: "blurry, watermark".into(),
                model_name: Some("flux1-dev".into()),
                model_hash: None,
                sampler: Some("euler".into()),
                scheduler: None,
                seed: Some("42".into()),
                steps: Some(28),
                cfg_scale: Some(3.5),
                loras_json: None,
                workflow_json: None,
                raw_params_text: None,
            });
            pr
        })
        .unwrap();
    assert_eq!(rep.added, 20);

    // Verify load_asset_deltas_by_ids populates exif & ai_meta in BOTH <=16 and >16 paths!
    let all_ids = rep.touched_ids.clone();
    let (small_deltas, _) = store.load_asset_deltas_by_ids(&all_ids[..3]).unwrap();
    assert_eq!(small_deltas.len(), 3);
    assert_eq!(
        small_deltas[0].exif.as_ref().unwrap().camera.as_deref(),
        Some("Leica Q3")
    );
    assert_eq!(
        small_deltas[0].ai_meta.as_ref().unwrap().prompt,
        "cinematic studio portrait lighting"
    );
    let (bulk_deltas, _) = store.load_asset_deltas_by_ids(&all_ids).unwrap();
    assert_eq!(bulk_deltas.len(), 20);
    assert!(bulk_deltas.iter().all(|d| d.exif.is_some() && d.ai_meta.is_some()));

    let a1 = all_ids[0].clone();
    let a2 = all_ids[1].clone();
    let a3 = all_ids[2].clone();

    // 1. Triage + Undo/Redo
    store
        .workflow_mutate_json(
            "triage.set",
            &json!({"itemIds": [&a1, &a2], "triage": 1}).to_string(),
        )
        .unwrap();
    let t_get = store.workflow_get_json("triage").unwrap();
    assert_eq!(t_get["triageFlags"][&a1], 1);
    assert_eq!(t_get["triageFlags"][&a2], 1);
    store.undo().unwrap();
    assert!(store.workflow_get_json("triage").unwrap()["triageFlags"]
        .as_object()
        .unwrap()
        .is_empty());
    store.redo().unwrap();
    assert_eq!(store.workflow_get_json("triage").unwrap()["triageFlags"][&a1], 1);

    // 2. Stacks + member stealing + Undo/Redo
    store
        .workflow_mutate_json(
            "stack.upsert",
            &json!({"id": "stk_1", "name": "Burst", "leadItemId": &a1, "memberIds": [&a1, &a2]})
                .to_string(),
        )
        .unwrap();
    assert_eq!(
        store.workflow_get_json("stacks").unwrap()["stacks"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    // Stealing a1 into stk_2 leaves stk_1 with <2 members -> stk_1 auto-dissolved!
    store
        .workflow_mutate_json(
            "stack.upsert",
            &json!({"id": "stk_2", "name": "NewBurst", "leadItemId": &a3, "memberIds": [&a3, &a1]})
                .to_string(),
        )
        .unwrap();
    let stacks_now = store.workflow_get_json("stacks").unwrap();
    assert_eq!(stacks_now["stacks"].as_array().unwrap().len(), 1);
    assert_eq!(stacks_now["stacks"][0]["id"], "stk_2");
    store.undo().unwrap();
    let stacks_undo = store.workflow_get_json("stacks").unwrap();
    assert_eq!(stacks_undo["stacks"].as_array().unwrap().len(), 1);
    assert_eq!(stacks_undo["stacks"][0]["id"], "stk_1");

    // 3. Tag synonyms, parents, shadow tags, exclusive groups, blueprints, auto rules, moodboards, people, ocr
    store
        .create_folders_batch(
            &[FolderCreate {
                id: "vf1".into(),
                parent_id: None,
                name: "Drafts".into(),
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
            "建夹",
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "tag_synonym.set",
            &json!({"alias": "ux", "canonical": "UI"}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "tag_parent.add",
            &json!({"child": "button", "parent": "UI"}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "shadow_tags.add",
            &json!({"itemId": &a1, "tags": ["auto_dark"]}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "exclusive_group.upsert",
            &json!({"id": "eg1", "name": "Status", "folderIds": ["vf1"]}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "folder_blueprint.set",
            &json!({"folderId": "vf1", "blueprint": {"autoTags": ["draft"], "autoStar": 3}})
                .to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "auto_triage_rule.upsert",
            &json!({"id": "ar1", "name": "HiRes", "enabled": true, "minWidth": 1000, "addTags": ["hd"]})
                .to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "moodboard.upsert",
            &json!({"id": "mb1", "name": "Board 1", "items": [{"id": "n1", "itemId": &a1, "x": 10.0, "y": 20.0, "w": 200.0, "h": 150.0, "zIndex": 1, "note": "hero"}]})
                .to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "people.upsert",
            &json!({"id": "p1", "name": "Alice", "seq": 1, "favorite": true}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "people.set_assets",
            &json!({"personId": "p1", "assetIds": [&a1]}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "ocr.merge",
            &json!({"entries": {&a1: "Hello Trove OCR"}}).to_string(),
        )
        .unwrap();
    store
        .workflow_mutate_json(
            "ocr.merge_empty",
            &json!({"entries": {&a2: "123:456"}}).to_string(),
        )
        .unwrap();

    let all = store.workflow_get_json("all").unwrap();
    assert_eq!(all["version"], 7);
    assert_eq!(all["tagSynonyms"]["ux"], "UI");
    assert_eq!(all["tagParents"]["button"], json!(["UI"]));
    assert_eq!(all["shadowTags"][&a1], json!(["auto_dark"]));
    assert_eq!(all["exclusiveFolderGroups"][0]["folderIds"], json!(["vf1"]));
    assert_eq!(all["folderBlueprints"]["vf1"]["autoStar"], 3);
    assert_eq!(all["autoTriageRules"][0]["minWidth"], 1000);
    assert_eq!(all["moodboards"][0]["items"][0]["itemId"], a1);
    assert_eq!(all["people"][0]["name"], "Alice");
    assert_eq!(all["assetPeople"][&a1], json!(["p1"]));
    assert_eq!(all["ocr"][&a1], "Hello Trove OCR");
    assert_eq!(all["ocrEmpty"][&a2], "123:456");

    // 4. Atomic VACUUM INTO snapshot
    let snap_path = base.join("snapshots/snap_v1.sqlite");
    store.create_snapshot_vacuum_into(&snap_path).unwrap();
    assert!(snap_path.is_file());
    let snap_conn = rusqlite::Connection::open(&snap_path).unwrap();
    let snap_count: i64 = snap_conn
        .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
        .unwrap();
    assert_eq!(snap_count, 20);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn inplace_xmp_sidecar_readwrite_and_off_roundtrip() {
    let base = std::env::temp_dir().join(format!(
        "trove_inplace_xmp_test_{}",
        generate_library_id()
    ));
    let root_dir = base.join("photos");
    let state_dir = base.join("state");
    fs::create_dir_all(&root_dir).unwrap();
    fs::create_dir_all(&state_dir).unwrap();

    let img_path = root_dir.join("hero.png");
    fs::write(&img_path, make_png_bytes(32, 24, b"xmp-hero")).unwrap();

    // 1. Default xmp_mode = Off: mutating star/tags/annotation writes ZERO .xmp files!
    let mut store = Store::open_inplace_in_state_dir(
        &root_dir,
        &state_dir,
        &InPlaceOpenOptions::default(),
    )
    .unwrap();
    assert_eq!(store.xmp_mode(), XmpMode::Off);
    let r0 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r0.added, 1);
    let aid = r0.touched_ids[0].clone();

    store
        .update_assets_batch(
            &[AssetPatch {
                asset_id: aid.clone(),
                star: Some(3),
                annotation: Some("no xmp yet".into()),
                ..Default::default()
            }],
            "rate-off",
        )
        .unwrap();
    assert!(
        !root_dir.join("hero.xmp").exists() && !root_dir.join("hero.png.xmp").exists(),
        "xmp_mode=off must NEVER create sidecar files"
    );

    // 2. Switch to xmp_mode = ReadWrite via workflow_mutate_json
    store
        .workflow_mutate_json("library.set_xmp_mode", r#"{"mode":"readwrite"}"#)
        .unwrap();
    assert_eq!(store.xmp_mode(), XmpMode::ReadWrite);

    store
        .update_assets_batch(
            &[AssetPatch {
                asset_id: aid.clone(),
                star: Some(4),
                annotation: Some("Lightroom 互通注释".into()),
                tags: Some(vec!["设计".into(), "hero".into()]),
                ..Default::default()
            }],
            "rate-4",
        )
        .unwrap();

    let xmp_path = root_dir.join("hero.xmp");
    assert!(xmp_path.is_file(), "readwrite mode must write hero.xmp");
    let xml = fs::read_to_string(&xmp_path).unwrap();
    assert!(xml.contains("xmp:Rating=\"4\""));
    assert!(xml.contains("dc:subject"));
    assert!(xml.contains("设计"));
    assert!(xml.contains("dc:description"));
    assert!(xml.contains("Lightroom 互通注释"));

    // 3. Externally edit hero.xmp (simulate Adobe Lightroom updating rating to 5 + adding a tag)
    let edited = xml
        .replace("xmp:Rating=\"4\"", "xmp:Rating=\"5\"")
        .replace(
            "<rdf:li>hero</rdf:li>",
            "<rdf:li>hero</rdf:li>\n        <rdf:li>lr_picked</rdf:li>",
        );
    fs::write(&xmp_path, edited).unwrap();

    // Incremental reconcile triggered by the .xmp path alone!
    let r1 = store.reconcile_paths(&["hero.xmp".to_string()], false).unwrap();
    assert_eq!(r1.updated, 1);
    assert!(r1.touched_ids.contains(&aid));

    let proj = store.load_projection().unwrap();
    let row = proj.assets.iter().find(|a| a.id == aid).unwrap();
    assert_eq!(row.star, 5);
    let tags = proj.asset_tags.get(&aid).cloned().unwrap_or_default();
    assert!(tags.iter().any(|t| t == "lr_picked"));
    assert!(tags.iter().any(|t| t == "设计"));

    // 4. Full scan with external rating change to 2
    let xml2 = fs::read_to_string(&xmp_path)
        .unwrap()
        .replace("xmp:Rating=\"5\"", "xmp:Rating=\"2\"");
    fs::write(&xmp_path, xml2).unwrap();
    let r2 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r2.updated, 1);
    let proj2 = store.load_projection().unwrap();
    assert_eq!(
        proj2.assets.iter().find(|a| a.id == aid).unwrap().star,
        2
    );

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn inplace_evicted_icloud_placeholder_preserves_metadata_and_never_sets_missing() {
    let nanos = std::time::SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_inplace_icloud_{}_{nanos}",
        std::process::id()
    ));
    let root = base.join("Photos");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();

    // 1. Seed a valid minimal 16x12 PNG file and reconcile
    let mut png = Vec::new();
    png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&16u32.to_be_bytes());
    png.extend_from_slice(&12u32.to_be_bytes());
    png.extend_from_slice(&[8, 2, 0, 0, 0]);
    png.extend_from_slice(&[0u8; 4]);
    let img_path = root.join("shot.png");
    fs::write(&img_path, &png).unwrap();

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state, &InPlaceOpenOptions::default()).unwrap();
    let r1 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r1.added, 1);
    let p1 = store.load_projection().unwrap();
    assert_eq!(p1.assets.len(), 1);
    let a1 = &p1.assets[0];
    assert_eq!(a1.width, Some(16.0));
    assert_eq!(a1.height, Some(12.0));
    assert!(!a1.is_missing);
    let orig_size = a1.size_bytes;

    // 2. Evict shot.png -> replace with legacy `.shot.png.icloud` AND add a brand-new `.remote.jpg.icloud`
    fs::remove_file(&img_path).unwrap();
    fs::write(root.join(".shot.png.icloud"), b"bplist").unwrap();
    fs::write(root.join(".remote.jpg.icloud"), b"bplist-remote").unwrap();

    // Full scan with probe counter MUST NOT invoke probe on evicted items and MUST NOT mark missing!
    let probe_calls = std::sync::atomic::AtomicUsize::new(0);
    let r2 = store
        .reconcile_paths_with_probe(&[], true, |p, ext, is_pkg| {
            probe_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            basic_file_probe(p, ext, is_pkg)
        })
        .unwrap();
    assert_eq!(probe_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
    assert_eq!(r2.missing, 0);
    assert_eq!(r2.added, 1);
    assert_eq!(r2.skipped_cloud_evicted, 2);

    let p2 = store.load_projection().unwrap();
    assert_eq!(p2.assets.len(), 2);
    let shot = p2.assets.iter().find(|a| a.rel_path == "shot.png").unwrap();
    assert!(!shot.is_missing, "evicted file MUST NEVER be marked missing");
    assert_eq!(shot.width, Some(16.0), "existing dims must be preserved");
    assert_eq!(shot.height, Some(12.0));
    assert_eq!(shot.size_bytes, orig_size);

    let remote = p2.assets.iter().find(|a| a.rel_path == "remote.jpg").unwrap();
    assert!(!remote.is_missing);
    assert_eq!(remote.ext, "jpg");
    assert_eq!(remote.mime.as_deref(), Some("image/jpeg"));

    // 3. Incremental event referencing `.shot.png.icloud` also preserves non-missing state!
    let r3 = store
        .reconcile_paths(
            &[root.join(".shot.png.icloud").to_string_lossy().into_owned()],
            false,
        )
        .unwrap();
    assert_eq!(r3.missing, 0);
    assert_eq!(r3.skipped_cloud_evicted, 1);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn phase1_inplace_p2_p5_p6_bundling_primary_promotion_and_suppression() {
    let base = temp_dir("phase1_compound");
    let root = base.join("library_dir");
    let state = base.join("state");
    fs::create_dir_all(root.join("shoot")).unwrap();
    fs::create_dir_all(root.join("fonts")).unwrap();
    fs::create_dir_all(root.join("sprites")).unwrap();
    fs::create_dir_all(&state).unwrap();

    // P2 RAW+JPG pair + P5 2-weight Font family + P6 Sprite Atlas JSON (image arrives in batch 2!)
    fs::write(root.join("shoot/DSCF010.RAF"), b"FUJIFILMCCD-RAW placeholder").unwrap();
    fs::write(root.join("shoot/DSCF010.JPG"), b"\xFF\xD8\xFF\xE0fakejpg\xFF\xD9").unwrap();
    fs::write(root.join("fonts/Inter-Regular.otf"), b"OTTOregular").unwrap();
    fs::write(root.join("fonts/Inter-Bold.otf"), b"OTTObold").unwrap();
    fs::write(root.join("sprites/hero.json"), br#"{"frames":{"a":{}},"meta":{"image":"hero.png"}}"#).unwrap();

    let opts = InPlaceOpenOptions {
        initial_scan: Some(false),
        ..Default::default()
    };
    let mut store = Store::open_inplace_in_state_dir(&root, &state, &opts).unwrap();

    let v3_probe = |p: &Path, ext: &str, is_pkg: bool| -> InPlaceFileProbe {
        let mut pr = basic_file_probe(p, ext, is_pkg);
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if name == "Inter-Regular.otf" {
            pr.v3_domain = trove_types::AssetDomain::Typography as u8;
            pr.v3_subtype = trove_types::AssetSubtype::FontFile as u8;
            pr.v3_card_grammar = trove_types::CardGrammar::FontSpecimen as u8;
            pr.v3_traits = trove_types::trait_bits::FONT_ACTIVATABLE | trove_types::trait_bits::FONT_COMMERCIAL_OK;
            pr.domain_meta = Some(AssetDomainMetaRow {
                font_family: Some("Inter".into()),
                font_subfamily: Some("Regular".into()),
                font_style_cls: Some("sans".into()),
                font_license: Some("OFL-1.1".into()),
                meta_json: Some(r#"{"weightClass":400,"isItalic":false}"#.into()),
                ..Default::default()
            });
            pr.compound_hint = Some(CompoundHint {
                font_family: Some("Inter".into()),
                font_weight: Some(400),
                font_italic: Some(false),
                ..Default::default()
            });
        } else if name == "Inter-Bold.otf" {
            pr.v3_domain = trove_types::AssetDomain::Typography as u8;
            pr.v3_subtype = trove_types::AssetSubtype::FontFile as u8;
            pr.v3_card_grammar = trove_types::CardGrammar::FontSpecimen as u8;
            pr.v3_traits = trove_types::trait_bits::FONT_ACTIVATABLE | trove_types::trait_bits::FONT_COMMERCIAL_OK;
            pr.domain_meta = Some(AssetDomainMetaRow {
                font_family: Some("Inter".into()),
                font_subfamily: Some("Bold".into()),
                font_style_cls: Some("sans".into()),
                font_license: Some("OFL-1.1".into()),
                meta_json: Some(r#"{"weightClass":700,"isItalic":false}"#.into()),
                ..Default::default()
            });
            pr.compound_hint = Some(CompoundHint {
                font_family: Some("Inter".into()),
                font_weight: Some(700),
                font_italic: Some(false),
                ..Default::default()
            });
        } else if name == "hero.json" {
            pr.v3_domain = trove_types::AssetDomain::Visual2d as u8;
            pr.v3_subtype = trove_types::AssetSubtype::SpriteAtlas as u8;
            pr.v3_card_grammar = trove_types::CardGrammar::VisualCanvas as u8;
            pr.v3_traits = trove_types::trait_bits::SPRITE_SHEET;
            pr.domain_meta = Some(AssetDomainMetaRow {
                meta_json: Some(r#"{"format":"sprite_atlas","image":"hero.png","frameCount":1}"#.into()),
                ..Default::default()
            });
            pr.compound_hint = Some(CompoundHint {
                referenced_rel_paths: vec!["hero.png".into()],
                ..Default::default()
            });
        }
        pr
    };

    // 1. Initial scan forms P2 RAW+JPG and P5 FontFamily (Regular=primary), leaves hero.json atomic
    store.reconcile_paths_with_probe(&[], true, &v3_probe).unwrap();
    let raw_row: (String, i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT id, representation, compound_kind, compound_count FROM assets WHERE rel_path = 'shoot/DSCF010.RAF'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(raw_row.1, trove_types::AssetRepresentation::Compound as i64);
    assert_eq!(raw_row.2, trove_types::CompoundKind::RawJpgPair as i64);
    assert_eq!(raw_row.3, 2);

    let font_row: (String, i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT id, representation, compound_kind, compound_count FROM assets WHERE rel_path = 'fonts/Inter-Regular.otf'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(font_row.1, trove_types::AssetRepresentation::Compound as i64);
    assert_eq!(font_row.2, trove_types::CompoundKind::FontFamily as i64);
    assert_eq!(font_row.3, 2);

    // Attach a star + tag onto the RAW+JPG bundle before deleting primary RAW!
    store
        .conn()
        .execute("UPDATE assets SET star = 5 WHERE id = ?1", params![&raw_row.0])
        .unwrap();

    // 2. Split-batch arrival: `hero.png` arrives later -> hydrates `hero.json`'s sprite_atlas ref from SQLite!
    fs::write(root.join("sprites/hero.png"), b"\x89PNG\r\n\x1a\nfake").unwrap();
    store
        .reconcile_paths_with_probe(
            &[root.join("sprites/hero.png").to_string_lossy().into_owned()],
            false,
            &v3_probe,
        )
        .unwrap();
    let sp_row: (i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT representation, compound_kind, compound_count FROM assets WHERE rel_path = 'sprites/hero.png'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(sp_row.0, trove_types::AssetRepresentation::Compound as i64);
    assert_eq!(sp_row.1, trove_types::CompoundKind::SpriteSheet as i64);
    assert_eq!(sp_row.2, 2);

    // 3. Delete primary RAW on disk -> JPG auto-promotes to primary keeping exact `asset_id` & `star = 5`!
    fs::remove_file(root.join("shoot/DSCF010.RAF")).unwrap();
    store
        .reconcile_paths_with_probe(
            &[root.join("shoot/DSCF010.RAF").to_string_lossy().into_owned()],
            false,
            &v3_probe,
        )
        .unwrap();
    let promoted: (String, String, i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT id, rel_path, star, is_missing, representation FROM assets WHERE id = ?1",
            params![&raw_row.0],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    assert_eq!(promoted.0, raw_row.0, "asset_id must stay identical on primary promotion");
    assert_eq!(promoted.1, "shoot/DSCF010.JPG");
    assert_eq!(promoted.2, 5, "star metadata must be preserved on primary promotion");
    assert_eq!(promoted.3, 0, "promoted asset must NOT be missing");
    assert_eq!(promoted.4, trove_types::AssetRepresentation::Atomic as i64);

    // 4. Suppression exemption: add bundle_suppression for `raw_jpg:dscf010`, restore RAF, rescan -> MUST NOT re-merge!
    let root_id = store.primary_root_id().unwrap();
    store
        .conn()
        .execute(
            "INSERT INTO bundle_suppressions (root_id, dir_rel, group_key, created_at_ms)
                 VALUES (?1, 'shoot', 'raw_jpg:dscf010', 1000)",
            params![&root_id],
        )
        .unwrap();
    fs::write(root.join("shoot/DSCF010.RAF"), b"FUJIFILMCCD-RAW restored").unwrap();
    store
        .reconcile_paths_with_probe(
            &[root.join("shoot/DSCF010.RAF").to_string_lossy().into_owned()],
            false,
            &v3_probe,
        )
        .unwrap();
    let shoot_count: i64 = store
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM assets WHERE rel_path LIKE 'shoot/%' AND representation = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(shoot_count, 2, "suppressed pair must remain two separate atomic assets");

    // 5. IRON LAW: ZERO private files inside user's mounted directory!
    assert!(!root.join("catalog.sqlite").exists());
    assert!(!root.join("manifest.json").exists());
    assert!(!root.join(".trovelib").exists());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn phase2_inplace_p1_p3_p7_bundling_burst_guard_and_waveforms() {
    let base = temp_dir("phase2_compound");
    let root = base.join("media_root");
    let state = base.join("state");
    fs::create_dir_all(root.join("seq_pass")).unwrap();
    fs::create_dir_all(root.join("vacation")).unwrap();
    fs::create_dir_all(root.join("stems")).unwrap();
    fs::create_dir_all(root.join("live")).unwrap();
    fs::create_dir_all(&state).unwrap();

    // P3 valid 6-frame PNG sequence
    for i in 1..=6 {
        fs::write(root.join(format!("seq_pass/render_{i:04}.png")), b"\x89PNG\r\n\x1a\nfake").unwrap();
    }
    // Camera burst JPGs with EXIF camera Make/Model -> MUST NOT auto-bundle
    for i in 1..=5 {
        fs::write(root.join(format!("vacation/beach_{i:04}.jpg")), b"\xFF\xD8\xFF\xE0fake\xFF\xD9").unwrap();
    }
    // P7 stems: 3 equal-duration + 1 unequal outlier
    fs::write(root.join("stems/song_full.wav"), b"RIFF0000WAVE").unwrap();
    fs::write(root.join("stems/song_drums.wav"), b"RIFF0000WAVE").unwrap();
    fs::write(root.join("stems/song_bass.wav"), b"RIFF0000WAVE").unwrap();
    fs::write(root.join("stems/song_fx.wav"), b"RIFF0000WAVE").unwrap();
    // P1 Live Photo: still arrives in scan 1, motion MOV arrives in scan 2!
    fs::write(root.join("live/IMG_9001.heic"), b"fakeheic").unwrap();

    let opts = InPlaceOpenOptions {
        initial_scan: Some(false),
        ..Default::default()
    };
    let mut store = Store::open_inplace_in_state_dir(&root, &state, &opts).unwrap();

    let probe = |p: &Path, ext: &str, is_pkg: bool| -> InPlaceFileProbe {
        let mut pr = basic_file_probe(p, ext, is_pkg);
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if name.starts_with("render_") {
            pr.width = Some(1920.0);
            pr.height = Some(1080.0);
        } else if name.starts_with("beach_") {
            pr.width = Some(4000.0);
            pr.height = Some(3000.0);
            pr.exif = Some(AssetExifRow {
                asset_id: String::new(),
                camera: Some("Sony ILCE-7M4".into()),
                lens: None,
                iso: None,
                aperture: None,
                focal_length: None,
                shutter_sec: None,
                taken_at_ms: None,
                orientation: None,
                color_space: None,
                gps_lat: None,
                gps_lon: None,
                raw_exif_json: None,
            });
            pr.compound_hint = Some(CompoundHint {
                has_camera_make: true,
                ..Default::default()
            });
        } else if name.starts_with("song_") {
            let dur = if name == "song_fx.wav" { 1.0 } else { 4.0 };
            pr.duration_sec = Some(dur);
            pr.audio_waveform = Some(AudioWaveformPayload {
                peaks: vec![128u8; 144],
                sample_rate: Some(48_000),
                bitrate_kbps: Some(1536),
                bpm: Some(124.0),
            });
            pr.domain_meta = Some(AssetDomainMetaRow {
                audio_bpm: Some(124.0),
                audio_key: Some("8A".into()),
                audio_lufs: Some(-14.2),
                audio_ucs_cat: Some("MUSCLoop".into()),
                ..Default::default()
            });
            pr.compound_hint = Some(CompoundHint {
                duration_sec: Some(dur),
                ..Default::default()
            });
        } else if name == "IMG_9001.heic" {
            pr.domain_meta = Some(AssetDomainMetaRow {
                meta_json: Some(r#"{"livePhotoContentId":"ABCD-1234"}"#.into()),
                ..Default::default()
            });
            pr.compound_hint = Some(CompoundHint {
                live_photo_content_id: Some("ABCD-1234".into()),
                ..Default::default()
            });
        } else if name == "IMG_9001.mov" {
            pr.duration_sec = Some(2.6);
            pr.domain_meta = Some(AssetDomainMetaRow {
                meta_json: Some(r#"{"livePhotoContentId":"ABCD-1234"}"#.into()),
                ..Default::default()
            });
            pr.compound_hint = Some(CompoundHint {
                live_photo_content_id: Some("ABCD-1234".into()),
                duration_sec: Some(2.6),
                ..Default::default()
            });
        }
        pr
    };

    store.reconcile_paths_with_probe(&[], true, &probe).unwrap();

    // Check P3 sequence bundled with frame_count = 6 and ordered frame_index
    let (seq_id, seq_repr, seq_ck, seq_mc, seq_fc): (String, i64, i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT id, representation, compound_kind, compound_count, frame_count
                 FROM assets WHERE rel_path = 'seq_pass/render_0001.png'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    assert_eq!(seq_repr, trove_types::AssetRepresentation::Compound as i64);
    assert_eq!(seq_ck, trove_types::CompoundKind::ImageSequence as i64);
    assert_eq!(seq_mc, 6);
    assert_eq!(seq_fc, 6, "P3 primary asset frame_count must equal 6");
    let frame_indices: Vec<i64> = {
        let mut st = store
            .conn()
            .prepare("SELECT frame_index FROM asset_members WHERE parent_asset_id = ?1 ORDER BY sort_order ASC")
            .unwrap();
        st.query_map(params![&seq_id], |r| r.get::<_, i64>(0))
            .unwrap()
            .map(|x| x.unwrap())
            .collect()
    };
    assert_eq!(frame_indices, vec![1, 2, 3, 4, 5, 6]);

    // Check camera burst was NOT bundled (5 separate atomic assets)
    let burst_atomic: i64 = store
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM assets WHERE rel_path LIKE 'vacation/%' AND representation = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(burst_atomic, 5, "camera EXIF burst must remain 5 atomic assets");

    // Check P7 stems: song_full primary with 3 members; song_fx remains separate atomic; waveform persisted!
    let (stem_id, stem_ck, stem_mc): (String, i64, i64) = store
        .conn()
        .query_row(
            "SELECT id, compound_kind, compound_count FROM assets WHERE rel_path = 'stems/song_full.wav'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(stem_ck, trove_types::CompoundKind::AudioStems as i64);
    assert_eq!(stem_mc, 3);
    let fx_repr: i64 = store
        .conn()
        .query_row(
            "SELECT representation FROM assets WHERE rel_path = 'stems/song_fx.wav'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(fx_repr, 0, "unequal 1.0s outlier track must stay atomic");
    let peaks = store.load_audio_waveform_peaks(&stem_id).unwrap().unwrap();
    assert_eq!(peaks.len(), 144);

    // Split-batch P1 Live Photo: MOV arrives later -> hydrates HEIC ContentIdentifier from SQLite!
    fs::write(root.join("live/IMG_9001.mov"), b"fakemov").unwrap();
    store
        .reconcile_paths_with_probe(
            &[root.join("live/IMG_9001.mov").to_string_lossy().into_owned()],
            false,
            &probe,
        )
        .unwrap();
    let (lp_repr, lp_ck, lp_mc): (i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT representation, compound_kind, compound_count FROM assets WHERE rel_path = 'live/IMG_9001.heic'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(lp_repr, trove_types::AssetRepresentation::Compound as i64);
    assert_eq!(lp_ck, trove_types::CompoundKind::LivePhoto as i64);
    assert_eq!(lp_mc, 2);

    // Zero pollution in mounted directory
    assert!(!root.join("catalog.sqlite").exists());
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn same_tick_and_explicit_xmp_edit_is_not_skipped() {
    let base = std::env::temp_dir().join(format!(
        "trove_inplace_xmp_sametick_{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&base);
    let root = base.join("photos");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&state).unwrap();

    let img = root.join("shot.png");
    let xmp = root.join("shot.xmp");
    fs::write(&img, make_png_bytes(32, 24, b"xmp-sametick")).unwrap();
    let d0 = XmpSidecarData {
        rating: Some(2),
        subjects: vec!["alpha".to_string()],
        has_subjects_block: true,
        ..Default::default()
    };
    fs::write(&xmp, crate::merge_or_build_xmp_xml(None, &d0)).unwrap();

    let mut store = Store::open_inplace_in_state_dir(
        &root,
        &state,
        &InPlaceOpenOptions::default(),
    )
    .unwrap();
    store.set_xmp_mode(XmpMode::ReadWrite).unwrap();
    store.reconcile_paths(&[], true).unwrap();

    let (aid, star0): (String, i64) = store
        .conn()
        .query_row(
            "SELECT id, star FROM assets WHERE rel_path = 'shot.png'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(star0, 2);

    // Overwrite sidecar with new metadata and force its mtime_ns in DB to match the new file's mtime,
    // simulating a same-tick filesystem write (prev_mtime_ns == mtime_ns).
    let d1 = XmpSidecarData {
        rating: Some(5),
        subjects: vec!["beta".to_string()],
        has_subjects_block: true,
        ..Default::default()
    };
    fs::write(&xmp, crate::merge_or_build_xmp_xml(None, &d1)).unwrap();
    let (_, cur_mt) = crate::sidecar_mtime_ns_for_asset(&img);
    store
        .conn()
        .execute(
            "UPDATE assets SET xmp_mtime_ns = ?1 WHERE id = ?2",
            params![cur_mt, aid],
        )
        .unwrap();

    // Explicit `.xmp` dirty path must bypass prev_mtime_ns skip even on identical mtime.
    let rep = store
        .reconcile_paths(&[xmp.to_string_lossy().into_owned()], false)
        .unwrap();
    assert_eq!(rep.updated, 1, "explicit xmp edit must reconcile: {rep:?}");
    let star1: i64 = store
        .conn()
        .query_row("SELECT star FROM assets WHERE id = ?1", params![aid], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(star1, 5);

    // Also verify full-scan within the 2s racy-mtime window does not skip a same-tick edit.
    let d2 = XmpSidecarData {
        rating: Some(4),
        subjects: vec!["gamma".to_string()],
        has_subjects_block: true,
        ..Default::default()
    };
    fs::write(&xmp, crate::merge_or_build_xmp_xml(None, &d2)).unwrap();
    let (_, cur_mt2) = crate::sidecar_mtime_ns_for_asset(&img);
    store
        .conn()
        .execute(
            "UPDATE assets SET xmp_mtime_ns = ?1 WHERE id = ?2",
            params![cur_mt2, aid],
        )
        .unwrap();
    let rep2 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(rep2.updated, 1, "racy-window full scan must reconcile: {rep2:?}");
    let star2: i64 = store
        .conn()
        .query_row("SELECT star FROM assets WHERE id = ?1", params![aid], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(star2, 4);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn net_reconcile_concurrency_clamps_and_mount_subpath_normalizes() {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute(
        "CREATE TABLE library_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        [],
    )
    .unwrap();
    assert_eq!(resolve_net_reconcile_concurrency(&conn), 6);
    conn.execute(
        "INSERT INTO library_meta (key, value) VALUES (?1, '2')",
        params![NET_RECONCILE_CONCURRENCY_META_KEY],
    )
    .unwrap();
    assert_eq!(resolve_net_reconcile_concurrency(&conn), 4);
    conn.execute(
        "UPDATE library_meta SET value = '32' WHERE key = ?1",
        params![NET_RECONCILE_CONCURRENCY_META_KEY],
    )
    .unwrap();
    assert_eq!(resolve_net_reconcile_concurrency(&conn), 8);
    conn.execute(
        "UPDATE library_meta SET value = '7' WHERE key = ?1",
        params![NET_RECONCILE_CONCURRENCY_META_KEY],
    )
    .unwrap();
    assert_eq!(resolve_net_reconcile_concurrency(&conn), 7);
    conn.execute(
        "UPDATE library_meta SET value = 'invalid' WHERE key = ?1",
        params![NET_RECONCILE_CONCURRENCY_META_KEY],
    )
    .unwrap();
    assert_eq!(resolve_net_reconcile_concurrency(&conn), 6);

    assert_eq!(
        compute_mount_subpath(Path::new("/Volumes/NAS"), Path::new("/Volumes/NAS")).as_deref(),
        Some("")
    );
    assert_eq!(
        compute_mount_subpath(
            Path::new("/Volumes/NAS/Design/Photos"),
            Path::new("/Volumes/NAS")
        )
        .as_deref(),
        Some("Design/Photos")
    );
    assert_eq!(
        compute_mount_subpath(Path::new("/Volumes/Other/Foo"), Path::new("/Volumes/NAS")),
        None
    );
}
