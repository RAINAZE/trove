//! Safe, Eagle-compatible transactional write engine & action dispatcher.

pub mod actions;
pub mod archive_ops;
pub mod atomic;
pub mod compound_ops;
pub mod export;
pub mod files;
pub mod folder;
pub mod guard;
pub mod item_update;
pub mod journal;
pub mod meta_tx;
pub mod response;
pub mod savedfilter;
pub mod smartfolder;
pub mod store_ops;
pub mod tag;
pub mod taggroup;
pub mod virtual_ops;

pub use actions::catalog::action_accepts_param;
pub use actions::{list_actions, run_action, run_action_with_lib, run_action_with_lib_ex};
pub use atomic::{atomic_write_bytes, atomic_write_json, jload, new_id, now_ms, ts_name, WResult, WriteError};
pub use guard::{
    acquire_write_lock, acquire_write_lock_for_lib, acquire_write_lock_in,
    acquire_write_lock_timeout, ensure_writable, ensure_writable_for_lib, library_lock_path,
    LibraryWriteLock,
};
pub use item_update::{apply, build_changes};
pub use journal::{latest_journal, undo, Journal};

#[cfg(test)]
mod tests {
    use super::*;
    use crate::folder::folder_create;
    use crate::tag::tag_set;
    use serde_json::json;
    use std::fs;
    use std::path::PathBuf;
    use trove_core::Library;

    fn temp_lib(name: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("trove_test_{name}_{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(p.join("images").join("ITEM000000001.info")).unwrap();
        atomic_write_json(
            &json!({"folders": [], "smartFolders": [], "modificationTime": 1000, "applicationVersion": "5.0.0"}),
            &p.join("metadata.json"),
        )
        .unwrap();
        atomic_write_json(&json!({"historyTags": [], "starredTags": []}), &p.join("tags.json")).unwrap();
        atomic_write_json(&json!({"ITEM000000001": 1000, "all": 1000}), &p.join("mtime.json")).unwrap();
        atomic_write_json(
            &json!({
                "id": "ITEM000000001",
                "name": "sample",
                "ext": "png",
                "size": 128,
                "btime": 1000,
                "mtime": 1000,
                "tags": ["a"],
                "folders": [],
                "isDeleted": false,
                "width": 100,
                "height": 100,
                "palettes": [{"color": [200, 30, 30], "ratio": 100}]
            }),
            &p.join("images/ITEM000000001.info/metadata.json"),
        )
        .unwrap();
        fs::write(p.join("images/ITEM000000001.info/sample.png"), b"PNGDATA").unwrap();
        p
    }

    #[test]
    fn write_and_undo_roundtrip() {
        let lib = temp_lib("roundtrip");
        let jdir = lib.parent().unwrap().join(format!("m2_j_{}", std::process::id()));
        let _ = fs::remove_dir_all(&jdir);

        let r1 = folder_create(&lib, "Demo", None, Some(&jdir), true, false).unwrap();
        let fid = r1["result"]["id"].as_str().unwrap().to_string();
        let l1 = Library::open(&lib, None).unwrap();
        assert_eq!(l1.flat_folders.len(), 1);
        assert_eq!(l1.flat_folders[0].id, fid);

        let r2 = tag_set(&lib, "ITEM000000001", &["b".into(), "B".into(), "c".into()], Some(&jdir), true, false).unwrap();
        assert_eq!(r2["result"]["tags"], json!(["b", "c"]));

        undo(&lib, None, Some(&jdir), true).unwrap();
        let l2 = Library::open(&lib, None).unwrap();
        assert_eq!(l2.records[0].tags, vec!["a"]);

        undo(&lib, None, Some(&jdir), true).unwrap();
        let l3 = Library::open(&lib, None).unwrap();
        assert_eq!(l3.flat_folders.len(), 0);

        let _ = fs::remove_dir_all(&lib);
        let _ = fs::remove_dir_all(&jdir);
    }

    #[test]
    fn ensure_writable_rejects_non_library_even_when_forced() {
        let bad = std::env::temp_dir().join(format!("trove_not_lib_{}", std::process::id()));
        let _ = fs::remove_dir_all(&bad);
        fs::create_dir_all(&bad).unwrap();
        assert!(ensure_writable(&bad, true).is_err());
        let _ = fs::remove_dir_all(&bad);
    }

    #[test]
    fn import_extracts_palette_and_multi_format_dims() {
        use crate::files::import_files;

        let lib = temp_lib("import_meta");
        let src_dir = lib.parent().unwrap().join(format!("trove_imp_src_{}", std::process::id()));
        let jdir = lib.parent().unwrap().join(format!("trove_imp_j_{}", std::process::id()));
        let _ = fs::remove_dir_all(&src_dir);
        let _ = fs::remove_dir_all(&jdir);
        fs::create_dir_all(&src_dir).unwrap();

        // 1) 16x16 24-bit solid crimson BMP
        let bmp = src_dir.join("crimson.bmp");
        let mut bmp_data = Vec::new();
        let row_stride = 16 * 3;
        let px_bytes = row_stride * 16;
        bmp_data.extend_from_slice(b"BM");
        bmp_data.extend_from_slice(&((54 + px_bytes) as u32).to_le_bytes());
        bmp_data.extend_from_slice(&0u32.to_le_bytes());
        bmp_data.extend_from_slice(&54u32.to_le_bytes());
        bmp_data.extend_from_slice(&40u32.to_le_bytes());
        bmp_data.extend_from_slice(&16i32.to_le_bytes());
        bmp_data.extend_from_slice(&16i32.to_le_bytes());
        bmp_data.extend_from_slice(&1u16.to_le_bytes());
        bmp_data.extend_from_slice(&24u16.to_le_bytes());
        bmp_data.extend_from_slice(&0u32.to_le_bytes());
        bmp_data.extend_from_slice(&(px_bytes as u32).to_le_bytes());
        bmp_data.extend_from_slice(&[0u8; 16]);
        for _ in 0..(16 * 16) {
            bmp_data.extend_from_slice(&[35, 30, 220]); // BGR -> RGB(220, 30, 35)
        }
        fs::write(&bmp, &bmp_data).unwrap();

        // 2) PSD header (1920x1080)
        let psd = src_dir.join("mockup.psd");
        let mut psd_data = vec![0u8; 26];
        psd_data[0..4].copy_from_slice(b"8BPS");
        psd_data[5] = 1;
        psd_data[14..18].copy_from_slice(&1080u32.to_be_bytes());
        psd_data[18..22].copy_from_slice(&1920u32.to_be_bytes());
        fs::write(&psd, &psd_data).unwrap();

        // 3) SVG with viewBox and fill color
        let svg = src_dir.join("badge.svg");
        fs::write(&svg, r##"<svg viewBox="0 0 320 240"><rect fill="#2060e0" width="320" height="240"/></svg>"##).unwrap();

        let paths = vec![
            bmp.to_string_lossy().into_owned(),
            psd.to_string_lossy().into_owned(),
            svg.to_string_lossy().into_owned(),
        ];
        let res = import_files(&lib, &paths, None, None, Some(&jdir), true, false, false, None).unwrap();
        assert_eq!(res["imported"].as_u64(), Some(3));

        let loaded = Library::open(&lib, None).unwrap();
        let rec_bmp = loaded.records.iter().find(|r| r.name == "crimson").expect("bmp imported");
        assert_eq!(rec_bmp.width, Some(16.0));
        assert_eq!(rec_bmp.height, Some(16.0));
        assert!(!rec_bmp.palettes.is_empty(), "imported bitmap must have dominant palette");
        assert_eq!(
            trove_types::color_bucket_of_rgb(rec_bmp.first_palette_color),
            "red"
        );
        // Verify OKLab similarity finds the existing red sample item immediately
        let sim = loaded.oklab_similar(rec_bmp.order_pos, 4);
        assert!(!sim.is_empty(), "newly imported item must participate in OKLab similarity");

        let rec_psd = loaded.records.iter().find(|r| r.name == "mockup").expect("psd imported");
        assert_eq!(rec_psd.width, Some(1920.0));
        assert_eq!(rec_psd.height, Some(1080.0));

        let rec_svg = loaded.records.iter().find(|r| r.name == "badge").expect("svg imported");
        assert_eq!(rec_svg.width, Some(320.0));
        assert_eq!(rec_svg.height, Some(240.0));
        assert!(!rec_svg.palettes.is_empty());

        let _ = fs::remove_dir_all(&lib);
        let _ = fs::remove_dir_all(&src_dir);
        let _ = fs::remove_dir_all(&jdir);
    }

    #[test]
    fn trash_empty_uses_state_dir_quarantine_and_restores_both_new_and_legacy() {
        use crate::files::{
            legacy_quarantine_root, list_quarantine_batches, quarantine_root, trash_empty,
        };
        use serde_json::Map;

        let lib = temp_lib("quarantine_path");
        let jdir = lib.parent().unwrap().join(format!("trove_q_j_{}", std::process::id()));
        let _ = fs::remove_dir_all(&jdir);

        // Soft-delete item first
        let mut ch = Map::new();
        ch.insert("isDeleted".into(), json!(true));
        ch.insert("deletedTime".into(), json!(1_700_000_000_000i64));
        apply(&lib, &[("ITEM000000001".into(), ch)], "trash-mark", Some(&jdir), true, false).unwrap();

        let te = trash_empty(&lib, None, Some(&jdir), true).unwrap();
        assert_eq!(te["removed"].as_u64(), Some(1));
        let qdir = PathBuf::from(te["quarantine"].as_str().unwrap());
        let expected_root = quarantine_root(&lib);
        assert!(
            qdir.starts_with(&expected_root),
            "quarantine {qdir:?} must live under STATE_DIR/m2-journal/trash/<lib_key> ({expected_root:?})"
        );
        // Must NOT create legacy `<libname>.trash/` next to the library.
        assert!(!legacy_quarantine_root(&lib).exists());
        let batches = list_quarantine_batches(&lib);
        assert!(batches.iter().any(|b| b["legacy"] == json!(false)));

        // Undo restores item from STATE_DIR quarantine
        undo(&lib, None, Some(&jdir), true).unwrap();
        assert!(lib.join("images/ITEM000000001.info/metadata.json").is_file());

        // Backward-compatibility: legacy `<libname>.trash/<stamp>/ITEM000000001.info` read & restore
        let legacy_batch = legacy_quarantine_root(&lib).join("20250101-000000-000");
        let legacy_item = legacy_batch.join("ITEM000000001.info");
        fs::create_dir_all(&legacy_batch).unwrap();
        fs::rename(lib.join("images/ITEM000000001.info"), &legacy_item).unwrap();
        atomic_write_json(
            &json!({"time": "20250101-000000-000", "count": 1, "ids": ["ITEM000000001"]}),
            &legacy_batch.join("manifest.json"),
        )
        .unwrap();
        assert!(list_quarantine_batches(&lib).iter().any(|b| b["legacy"] == json!(true)));

        let legacy_jp = jdir.join("20250101-000000-000-trash-empty.json");
        atomic_write_json(
            &json!({
                "time": "20250101-000000-000",
                "op": "trash-empty",
                "library": lib.to_string_lossy().into_owned(),
                "consumed": false,
                "state": "committed",
                "touched": ["images/ITEM000000001.info"],
                "created": [],
                "files": [],
                "created_dirs": [],
                "renames": [],
                "moves": [{"from": "images/ITEM000000001.info", "to": legacy_item.to_string_lossy().into_owned()}],
                "adopts": [],
            }),
            &legacy_jp,
        )
        .unwrap();
        undo(&lib, Some(&legacy_jp), Some(&jdir), true).unwrap();
        assert!(lib.join("images/ITEM000000001.info/metadata.json").is_file());

        let _ = fs::remove_dir_all(&qdir);
        let _ = fs::remove_dir(&expected_root);
        let _ = fs::remove_dir_all(legacy_quarantine_root(&lib));
        let _ = fs::remove_dir_all(&lib);
        let _ = fs::remove_dir_all(&jdir);
    }

    #[test]
    fn import_tree_single_journal_and_one_undo_reverts_folders_and_items() {
        use crate::files::import_tree_with_lib;

        let lib = temp_lib("tree_single_j");
        let jdir = lib.parent().unwrap().join(format!("trove_tree_j_{}", std::process::id()));
        let src_tree = lib.parent().unwrap().join(format!("trove_tree_src_{}", std::process::id()));
        let _ = fs::remove_dir_all(&jdir);
        let _ = fs::remove_dir_all(&src_tree);

        fs::create_dir_all(src_tree.join("SubA/Deep")).unwrap();
        fs::create_dir_all(src_tree.join("SubB")).unwrap();
        fs::write(src_tree.join("root.svg"), r##"<svg viewBox="0 0 10 10"></svg>"##).unwrap();
        fs::write(src_tree.join("SubA/Deep/deep.svg"), r##"<svg viewBox="0 0 20 20"></svg>"##).unwrap();
        fs::write(src_tree.join("SubB/b.svg"), r##"<svg viewBox="0 0 30 30"></svg>"##).unwrap();

        let loaded = Library::open(&lib, None).unwrap();
        let res = import_tree_with_lib(
            &lib,
            Some(&loaded),
            &src_tree,
            None,
            Some(&["tree-tag".into()]),
            Some(&jdir),
            true,
            false,
            false,
        )
        .unwrap();
        assert_eq!(res["imported"].as_u64(), Some(3));
        assert!(res["journal"].as_str().is_some());

        // Exactly ONE journal file was produced for the entire tree import.
        let j_count = fs::read_dir(&jdir).unwrap().flatten().count();
        assert_eq!(j_count, 1, "expected exactly 1 journal for tree import");

        let after = Library::open(&lib, None).unwrap();
        assert_eq!(after.records.len(), 4);
        assert_eq!(after.flat_folders.len(), 4); // src_tree, SubA, Deep, SubB

        // Single undo reverts ALL folders AND ALL imported items!
        undo(&lib, None, Some(&jdir), true).unwrap();
        let reverted = Library::open(&lib, None).unwrap();
        assert_eq!(reverted.records.len(), 1);
        assert_eq!(reverted.flat_folders.len(), 0);

        let _ = fs::remove_dir_all(&lib);
        let _ = fs::remove_dir_all(&jdir);
        let _ = fs::remove_dir_all(&src_tree);
    }

    #[test]
    fn managed_v1_full_actions_undo_redo_lifecycle() {
        use crate::savedfilter::{
            list_saved_filters, savedfilter_create, savedfilter_delete, savedfilter_update,
        };
        use crate::taggroup::{taggroup_create, taggroup_delete, taggroup_list, taggroup_update};

        let base = std::env::temp_dir().join(format!("trove_write_managed_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();
        let lib = base.join("Studio.trovelib");
        let src = base.join("src");
        fs::create_dir_all(src.join("Nested")).unwrap();

        let mut bmp_data = Vec::new();
        let px_bytes = 16 * 3 * 16;
        bmp_data.extend_from_slice(b"BM");
        bmp_data.extend_from_slice(&((54 + px_bytes) as u32).to_le_bytes());
        bmp_data.extend_from_slice(&0u32.to_le_bytes());
        bmp_data.extend_from_slice(&54u32.to_le_bytes());
        bmp_data.extend_from_slice(&40u32.to_le_bytes());
        bmp_data.extend_from_slice(&16i32.to_le_bytes());
        bmp_data.extend_from_slice(&16i32.to_le_bytes());
        bmp_data.extend_from_slice(&1u16.to_le_bytes());
        bmp_data.extend_from_slice(&24u16.to_le_bytes());
        bmp_data.extend_from_slice(&0u32.to_le_bytes());
        bmp_data.extend_from_slice(&(px_bytes as u32).to_le_bytes());
        bmp_data.extend_from_slice(&[0u8; 16]);
        for _ in 0..(16 * 16) {
            bmp_data.extend_from_slice(&[35, 30, 220]);
        }
        let img1 = src.join("hero.bmp");
        let img2 = src.join("hero_copy.bmp");
        let img3 = src.join("Nested").join("detail.bmp");
        fs::write(&img1, &bmp_data).unwrap();
        fs::write(&img2, &bmp_data).unwrap();
        fs::write(&img3, &bmp_data).unwrap();

        let _store = trove_store::Store::create_managed(&lib, "Studio").unwrap();
        ensure_writable(&lib, false).unwrap();

        // 1. Folder CRUD + Move + Sort + OrderBy + Preview
        let mut loaded = Library::open(&lib, None).unwrap();
        assert_eq!(loaded.mode, trove_core::LibraryMode::ManagedV1);

        let f1_preview = run_action_with_lib(
            "folder.create",
            &lib,
            Some(&loaded),
            Some(json!({"name": "Portfolio"}).as_object().unwrap()),
            true,
        )
        .unwrap();
        assert_eq!(f1_preview["dry_run"], json!(true));

        let f1 = run_action_with_lib(
            "folder.create",
            &lib,
            Some(&loaded),
            Some(json!({"name": "Portfolio"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let f1_id = f1["result"]["id"].as_str().unwrap().to_string();
        let f2 = run_action_with_lib(
            "folder.create",
            &lib,
            Some(&loaded),
            Some(json!({"name": "Archive"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let f2_id = f2["result"]["id"].as_str().unwrap().to_string();
        loaded.sync_from_store_delta(&[], true, None).unwrap();
        assert_eq!(loaded.flat_folders.len(), 2);

        run_action_with_lib(
            "folder.rename",
            &lib,
            Some(&loaded),
            Some(json!({"fid": f1_id, "name": "Works"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "folder.set_order_by",
            &lib,
            Some(&loaded),
            Some(json!({"fid": f1_id, "order_by": "NAME", "sort_increase": false}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "folder.sort",
            &lib,
            Some(&loaded),
            Some(json!({"order": [f2_id, f1_id]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "folder.move",
            &lib,
            Some(&loaded),
            Some(json!({"fid": f2_id, "parent_id": f1_id}).as_object().unwrap()),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&[], true, None).unwrap();
        assert_eq!(
            loaded.folder_nodes.get(&f1_id).and_then(|v| v["name"].as_str()),
            Some("Works")
        );

        // 2. Import files + palette/dims + media/<shard2>/ placement
        let imp = run_action_with_lib(
            "import.files",
            &lib,
            Some(&loaded),
            Some(
                json!({
                    "paths": [img1.to_string_lossy(), img2.to_string_lossy()],
                    "folder_id": f1_id,
                    "tags": ["alpha", "beta"]
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(imp["imported"].as_u64(), Some(2));
        let ids: Vec<String> = imp["ids"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        loaded.sync_from_store_delta(&ids, false, None).unwrap();
        assert_eq!(loaded.records.len(), 2);
        let rec0 = &loaded.records[loaded.id_to_idx[&ids[0]]];
        assert_eq!(rec0.width, Some(16.0));
        assert_eq!(rec0.height, Some(16.0));
        assert!(!rec0.palettes.is_empty());
        assert!(rec0.original.as_ref().unwrap().is_file());
        assert!(rec0.original.as_ref().unwrap().starts_with(loaded.path.join("media")));

        // 3. Item batch update + Undo + Redo
        let spec = json!({"star": 5, "addTags": ["featured"], "annotation": "hero shot"});
        let (rep, res) = store_ops::update_items_from_spec_managed(
            &lib,
            Some(&loaded),
            &ids,
            spec.as_object().unwrap(),
            None,
            false,
        )
        .unwrap();
        assert_eq!(res["updated"].as_u64(), Some(2));
        loaded.sync_from_store_delta(&ids, false, rep.map(|r| r.history)).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&ids[0]]].star, Some(5));
        assert!(loaded.records[loaded.id_to_idx[&ids[0]]].tags.contains(&"featured".to_string()));

        let (u_res, _) = store_ops::undo_managed(&lib, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&u_res.touched_asset_ids, false, Some(u_res.history.clone())).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&ids[0]]].star, None);
        assert!(loaded.history_state.can_redo);

        let (r_res, _) = store_ops::redo_managed(&lib, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&r_res.touched_asset_ids, false, Some(r_res.history.clone())).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&ids[0]]].star, Some(5));

        // 4. Rename item + physical media path + Undo + Redo
        let ren = run_action_with_lib(
            "rename.item",
            &lib,
            Some(&loaded),
            Some(json!({"iid": ids[0], "new_name": "hero_renamed"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(ren["new"].as_str(), Some("hero_renamed"));
        loaded.sync_from_store_delta(&[ids[0].clone()], false, None).unwrap();
        let renamed_orig = loaded.records[loaded.id_to_idx[&ids[0]]].original.clone().unwrap();
        assert!(renamed_orig.is_file());
        assert!(renamed_orig.to_string_lossy().contains("hero_renamed"));

        let (u_ren, _) = store_ops::undo_managed(&lib, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&u_ren.touched_asset_ids, false, Some(u_ren.history)).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&ids[0]]].name, "hero");
        assert!(loaded.records[loaded.id_to_idx[&ids[0]]].original.as_ref().unwrap().is_file());

        let (r_ren, _) = store_ops::redo_managed(&lib, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&r_ren.touched_asset_ids, false, Some(r_ren.history)).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&ids[0]]].name, "hero_renamed");
        assert!(loaded.records[loaded.id_to_idx[&ids[0]]].original.as_ref().unwrap().is_file());

        // 5. Tag rename/merge/delete, TagGroup, SmartFolder, SavedFilter
        run_action_with_lib(
            "tag.rename",
            &lib,
            Some(&loaded),
            Some(json!({"old": "alpha", "new": "alpha2"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "tag.merge",
            &lib,
            Some(&loaded),
            Some(json!({"src": "beta", "dst": "alpha2"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&ids, true, None).unwrap();
        assert!(loaded.records[loaded.id_to_idx[&ids[0]]].tags.contains(&"alpha2".to_string()));
        assert!(!loaded.records[loaded.id_to_idx[&ids[0]]].tags.contains(&"beta".to_string()));

        let tg = taggroup_create(&lib, "Colors", Some(&json!(["alpha2"])), Some("#ff0000"), None, None, false, false).unwrap();
        let tgid = tg["result"]["id"].as_str().unwrap().to_string();
        assert_eq!(taggroup_list(&lib).len(), 1);
        taggroup_update(&lib, &tgid, &json!({"name": "Palette"}), None, false, false).unwrap();
        taggroup_delete(&lib, &tgid, None, false, false).unwrap();
        assert_eq!(taggroup_list(&lib).len(), 0);

        let sf = run_action_with_lib(
            "smartfolder.create",
            &lib,
            Some(&loaded),
            Some(json!({"name": "FiveStars", "conditions": [{"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": "5"}]}]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let sfid = sf["result"]["id"].as_str().unwrap().to_string();
        run_action_with_lib(
            "smartfolder.update",
            &lib,
            Some(&loaded),
            Some(json!({"sfid": sfid, "patch": {"name": "TopRated"}}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "smartfolder.delete",
            &lib,
            Some(&loaded),
            Some(json!({"sfid": sfid}).as_object().unwrap()),
            false,
        )
        .unwrap();

        let sv = savedfilter_create(&lib, "MyFilter", &json!({"q": "hero"}), None, false).unwrap();
        let svid = sv["result"]["id"].as_str().unwrap().to_string();
        assert_eq!(list_saved_filters(&lib).len(), 1);
        savedfilter_update(&lib, &svid, &json!({"name": "HeroOnly"}), None, false).unwrap();
        savedfilter_delete(&lib, &svid, None, false).unwrap();
        assert_eq!(list_saved_filters(&lib).len(), 0);

        // 6. Dup merge + Trash list + Trash empty + Undo restores from quarantine
        let merged = run_action_with_lib(
            "dup.merge",
            &lib,
            Some(&loaded),
            Some(json!({"keep": ids[0], "ids": [ids[1]]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert!(merged["updated"].as_u64().unwrap() >= 1);
        loaded.sync_from_store_delta(&ids, false, None).unwrap();
        let trash = run_action_with_lib("trash.list", &lib, Some(&loaded), None, false).unwrap();
        assert_eq!(trash["count"].as_u64(), Some(1));

        let emptied = run_action_with_lib(
            "trash.empty",
            &lib,
            Some(&loaded),
            Some(json!({"ids": [ids[1]]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(emptied["removed"].as_u64(), Some(1));
        loaded.sync_from_store_delta(&[ids[1].clone()], false, None).unwrap();
        assert_eq!(loaded.records.len(), 1);

        // Undo trash.empty restores quarantined file + DB row!
        let (u_tr, _) = store_ops::undo_managed(&lib, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&u_tr.touched_asset_ids, false, Some(u_tr.history)).unwrap();
        assert_eq!(loaded.records.len(), 2);
        assert!(loaded.records[loaded.id_to_idx[&ids[1]]].original.as_ref().unwrap().is_file());

        // 7. Import tree + Single Undo
        let tr = run_action_with_lib(
            "import.tree",
            &lib,
            Some(&loaded),
            Some(json!({"root": src.to_string_lossy()}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(tr["imported"].as_u64(), Some(3));
        let tr_ids: Vec<String> = tr["ids"].as_array().unwrap().iter().map(|v| v.as_str().unwrap().to_string()).collect();
        loaded.sync_from_store_delta(&tr_ids, true, None).unwrap();
        assert_eq!(loaded.records.len(), 5);

        let (u_tree, _) = store_ops::undo_managed(&lib, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&u_tree.touched_asset_ids, true, Some(u_tree.history)).unwrap();
        assert_eq!(loaded.records.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn m3_inplace_redlines_alias_rename_fs_folder_guard_trash_privacy_relink_and_snapshot() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_write_m3_inplace_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("WorkAssets");
        let state = base.join("state");
        fs::create_dir_all(root.join("photos")).unwrap();
        fs::create_dir_all(&state).unwrap();

        let cat_path = root.join("photos/cat.bmp");
        let dog_path = root.join("photos/dog.bmp");
        fs::write(&cat_path, b"BM_CAT_CONTENT_123456").unwrap();
        fs::write(&dog_path, b"BM_DOG_CONTENT_654321").unwrap();

        let mut loaded = Library::open_inplace(
            &root,
            &state,
            &trove_store::InPlaceOpenOptions::default(),
        )
        .unwrap();
        assert_eq!(loaded.mode, trove_core::LibraryMode::InPlace);
        assert_eq!(loaded.records.len(), 2);

        // Guard skips Eagle and places lock in state_dir/locks/<library_id>.lock (zero pollution in root!)
        ensure_writable_for_lib(&root, Some(&loaded), false).unwrap();
        {
            let _lk = acquire_write_lock_for_lib(&root, Some(&loaded)).unwrap();
            let lock_file = state
                .join("locks")
                .join(format!("{}.lock", loaded.library_id.as_deref().unwrap()));
            assert!(lock_file.is_file());
        }
        assert!(!root.join("locks").exists());

        let photos_fid = loaded
            .flat_folders
            .iter()
            .find(|f| f.name == "photos")
            .unwrap()
            .id
            .clone();
        let cat_id = loaded
            .records
            .iter()
            .find(|r| r.name == "cat")
            .unwrap()
            .id
            .clone();
        let dog_id = loaded
            .records
            .iter()
            .find(|r| r.name == "dog")
            .unwrap()
            .id
            .clone();

        // 1. Red line: rename.item default in In-Place updates display title ONLY (zero disk rename!)
        let r_alias = run_action_with_lib(
            "rename.item",
            &root,
            Some(&loaded),
            Some(json!({"iid": cat_id, "new_name": "CuteCat"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(r_alias["diskRenamed"], json!(false));
        assert!(cat_path.is_file(), "disk file must remain untouched on default rename");
        assert!(!root.join("photos/CuteCat.bmp").exists());
        loaded.sync_from_store_delta(&[cat_id.clone()], false, None).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&cat_id]].name, "CuteCat");

        // 2. Explicit rename_disk=true atomically renames disk file + updates rel_path + Undo reverts!
        let r_disk = run_action_with_lib(
            "rename.item",
            &root,
            Some(&loaded),
            Some(
                json!({"iid": cat_id, "new_name": "KittenDisk", "rename_disk": true})
                    .as_object()
                    .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_disk["diskRenamed"], json!(true));
        let kitten_path = root.join("photos/KittenDisk.bmp");
        assert!(!cat_path.exists());
        assert!(kitten_path.is_file());
        loaded.sync_from_store_delta(&[cat_id.clone()], false, None).unwrap();
        assert_eq!(
            loaded.records[loaded.id_to_idx[&cat_id]]
                .original
                .as_deref()
                .and_then(|p| fs::canonicalize(p).ok()),
            fs::canonicalize(&kitten_path).ok()
        );

        let (u_ren, _) = store_ops::undo_managed(&root, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&u_ren.touched_asset_ids, false, Some(u_ren.history)).unwrap();
        assert!(cat_path.is_file());
        assert!(!kitten_path.exists());

        // 3. Red line: folder.rename / folder.delete / folder.move REFUSED on source == 'fs'
        for (act, p) in [
            ("folder.rename", json!({"fid": photos_fid, "name": "RenamedFS"})),
            ("folder.delete", json!({"fid": photos_fid, "recursive": true})),
            ("folder.move", json!({"fid": photos_fid, "parent_id": null})),
        ] {
            let err_dry = run_action_with_lib(act, &root, Some(&loaded), p.as_object(), true);
            assert!(err_dry.is_err(), "{act} dry_run must refuse fs folder");
            let err_run = run_action_with_lib(act, &root, Some(&loaded), p.as_object(), false);
            assert!(err_run.is_err(), "{act} execute must refuse fs folder");
        }

        // Virtual folder create + rename + delete SUCCEEDS
        let vf = run_action_with_lib(
            "folder.create",
            &root,
            Some(&loaded),
            Some(json!({"name": "VirtualMood"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let vf_id = vf["result"]["id"].as_str().unwrap().to_string();
        loaded.sync_from_store_delta(&[], true, None).unwrap();
        run_action_with_lib(
            "folder.rename",
            &root,
            Some(&loaded),
            Some(json!({"fid": vf_id, "name": "VirtualMood2"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "folder.delete",
            &root,
            Some(&loaded),
            Some(json!({"fid": vf_id}).as_object().unwrap()),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&[], true, None).unwrap();

        // 4. folder.set_privacy persists and propagates fail-closed flags
        run_action_with_lib(
            "folder.set_privacy",
            &root,
            Some(&loaded),
            Some(
                json!({
                    "fid": photos_fid,
                    "ai_indexing_allowed": false,
                    "mcp_visible": false,
                    "cloud_ai_allowed": false
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&[], true, None).unwrap();
        assert!(!loaded.is_folder_mcp_visible(&photos_fid));
        assert!(loaded.records[loaded.id_to_idx[&cat_id]].no_mcp());
        assert!(loaded.records[loaded.id_to_idx[&cat_id]].no_ai_index());

        // 5. Red line: trash.move hides in catalog without deleting disk file; trash.restore & undo work;
        //    trash.empty REFUSED in In-Place!
        let tm = run_action_with_lib(
            "trash.move",
            &root,
            Some(&loaded),
            Some(json!({"ids": [cat_id]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(tm["hiddenOnly"], json!(true));
        assert!(cat_path.is_file(), "trash.move in In-Place must NEVER delete disk file");
        loaded.sync_from_store_delta(&[cat_id.clone()], false, None).unwrap();
        assert!(loaded.records[loaded.id_to_idx[&cat_id]].is_deleted);

        let te_err = run_action_with_lib(
            "trash.empty",
            &root,
            Some(&loaded),
            Some(json!({}).as_object().unwrap()),
            false,
        );
        assert!(te_err.is_err(), "trash.empty must be refused in In-Place");

        // Undo restores hidden item
        let (u_tm, _) = store_ops::undo_managed(&root, Some(&loaded), false).unwrap();
        loaded.sync_from_store_delta(&u_tm.touched_asset_ids, false, Some(u_tm.history)).unwrap();
        assert!(!loaded.records[loaded.id_to_idx[&cat_id]].is_deleted);

        // trash.move + explicit trash.restore
        run_action_with_lib(
            "trash.move",
            &root,
            Some(&loaded),
            Some(json!({"ids": [cat_id]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        run_action_with_lib(
            "trash.restore",
            &root,
            Some(&loaded),
            Some(json!({"ids": [cat_id]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&[cat_id.clone()], false, None).unwrap();
        assert!(!loaded.records[loaded.id_to_idx[&cat_id]].is_deleted);

        // 6. missing.relink + snapshot.create
        let moved_dog = root.join("photos/dog_relocated.bmp");
        fs::rename(&dog_path, &moved_dog).unwrap();
        // Force missing state via store SQL then test missing.relink
        {
            let st = loaded.store.as_ref().unwrap().lock().unwrap();
            st.conn()
                .execute("UPDATE assets SET is_missing = 1 WHERE id = ?1", [&dog_id])
                .unwrap();
        }
        let relink = run_action_with_lib(
            "missing.relink",
            &root,
            Some(&loaded),
            Some(
                json!({"iid": dog_id, "path": moved_dog.to_string_lossy()})
                    .as_object()
                    .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(relink["updated"], json!(1));
        loaded.sync_from_store_delta(&[dog_id.clone()], false, None).unwrap();
        assert_eq!(
            loaded.records[loaded.id_to_idx[&dog_id]]
                .original
                .as_deref()
                .and_then(|p| fs::canonicalize(p).ok()),
            fs::canonicalize(&moved_dog).ok()
        );

        let snap_inside = root.join("bad_snap.sqlite");
        assert!(
            run_action_with_lib(
                "snapshot.create",
                &root,
                Some(&loaded),
                Some(json!({"path": snap_inside.to_string_lossy()}).as_object().unwrap()),
                false,
            )
            .is_err(),
            "snapshot inside library root must be refused"
        );
        let snap_outside = base.join("backup_snap.sqlite");
        let snap = run_action_with_lib(
            "snapshot.create",
            &root,
            Some(&loaded),
            Some(json!({"path": snap_outside.to_string_lossy()}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert!(snap_outside.is_file());
        assert!(snap["bytes"].as_u64().unwrap_or(0) > 0);

        // 7. trash.remove_catalog deletes DB row WITHOUT touching physical file on disk
        run_action_with_lib(
            "trash.remove_catalog",
            &root,
            Some(&loaded),
            Some(json!({"ids": [dog_id]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&[dog_id.clone()], false, None).unwrap();
        assert!(!loaded.id_to_idx.contains_key(&dog_id));
        assert!(moved_dog.is_file(), "trash.remove_catalog must NEVER delete physical file");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v080_fs_folder_guard_item_update_redo_rename_template_and_maintenance_actions() {
        let base = std::env::temp_dir().join(format!("trove_v080_write_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let root = base.join("photos");
        let sub = root.join("SubDir");
        let state = base.join("state");
        fs::create_dir_all(&sub).unwrap();
        fs::create_dir_all(&state).unwrap();

        // Write two minimal 1x1 PNG files (one in root, one in SubDir)
        let png: [u8; 69] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
            0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
        ];
        fs::write(root.join("alpha.png"), png).unwrap();
        fs::write(sub.join("beta.png"), png).unwrap();

        let opts = trove_store::InPlaceOpenOptions {
            initial_scan: Some(true),
            xmp_mode: Some("readwrite".into()),
            ..Default::default()
        };
        let mut loaded = Library::open_inplace(&root, &state, &opts).unwrap();
        let alpha_id = loaded.records.iter().find(|r| r.name == "alpha").unwrap().id.clone();
        let beta_id = loaded.records.iter().find(|r| r.name == "beta").unwrap().id.clone();
        let fs_sub_id = loaded
            .flat_folders
            .iter()
            .find(|f| f.source == "fs" && f.name == "SubDir")
            .unwrap()
            .id
            .clone();

        // 1. Reject adding virtual folder mapping to source="fs" physical directory!
        let err = run_action_with_lib(
            "item.update",
            &root,
            Some(&loaded),
            Some(json!({"iid": alpha_id, "addFolders": [fs_sub_id]}).as_object().unwrap()),
            false,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("fs_folder_readonly"),
            "expected structured fs_folder_readonly error, got: {err}"
        );

        // 2. Virtual folder creation + item.batch_update + undo + redo
        let vf = run_action_with_lib(
            "folder.create",
            &root,
            Some(&loaded),
            Some(json!({"name": "Picked"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let vfid = vf["result"]["id"].as_str().unwrap().to_string();
        loaded.sync_from_store_delta(&[], true, None).unwrap();

        let upd = run_action_with_lib(
            "item.batch_update",
            &root,
            Some(&loaded),
            Some(
                json!({"ids": [alpha_id, beta_id], "star": 4, "triage": 1, "addFolders": [vfid], "addTags": ["v080"]})
                    .as_object()
                    .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(upd["updated"], 2);
        loaded.sync_from_store_delta(&[alpha_id.clone(), beta_id.clone()], false, None).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&alpha_id]].star, Some(4));

        // Undo then Redo!
        run_action_with_lib("undo", &root, Some(&loaded), None, false).unwrap();
        loaded.sync_from_store_delta(&[alpha_id.clone(), beta_id.clone()], false, None).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&alpha_id]].star, None);

        run_action_with_lib("redo", &root, Some(&loaded), None, false).unwrap();
        loaded.sync_from_store_delta(&[alpha_id.clone(), beta_id.clone()], false, None).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&alpha_id]].star, Some(4));

        // 3. rename.batch template with {w}, {h}, {folder}, {name}, {seq} + case="upper"
        let ren_prev = run_action_with_lib(
            "rename.batch",
            &root,
            Some(&loaded),
            Some(
                json!({
                    "ids": [alpha_id, beta_id],
                    "template": "{folder}_{name}_{w}x{h}_{seq}",
                    "case": "upper",
                    "seq_start": 10,
                    "seq_pad": 3
                })
                .as_object()
                .unwrap(),
            ),
            true,
        )
        .unwrap();
        assert_eq!(ren_prev["valid"], 2);
        let new0 = ren_prev["items"][0]["new"].as_str().unwrap();
        assert!(new0.contains("ALPHA_1X1_010"), "unexpected templated name: {new0}");

        let native = json!({
            "ids": [beta_id, alpha_id], "base_names": ["beta_{n}", "_alpha_"],
            "template": "{name}_{n}_{seq}", "prefix": "{w}x{h}_", "suffix": "_{ext}",
            "seq_start": 7, "seq_pad": 2
        });
        let rows = run_action_with_lib("rename.batch", &root, Some(&loaded),
            native.as_object(), true).unwrap();
        assert_eq!(rows["items"][0]["id"], beta_id);
        assert_eq!(rows["items"][0]["new"], "1x1_beta_{n}_png_07_07");
        assert_eq!(rows["items"][1]["new"], "1x1__alpha__png_08_08");
        for (base, code) in [("", "empty"), ("..", "dots"), ("test.", "trailing_dot"),
                             ("a/b", "invalid_chars"), ("a\0b", "invalid_chars"), ("CON", "reserved")] {
            let req = json!({"ids":[alpha_id], "base_names":[base], "template":"{name}"});
            let preview = run_action_with_lib("rename.batch", &root, Some(&loaded), req.as_object(), true).unwrap();
            assert_eq!(preview["items"][0]["reasonCode"], code);
            assert_eq!(preview["valid"], 0);
        }
        let invalid = json!({"ids":[alpha_id], "base_names":[], "template":"{name}"});
        assert!(run_action_with_lib("rename.batch", &root, Some(&loaded), invalid.as_object(), true).is_err());

        // 4. library.health_check, library.compact, xmp.sync, conflict.inspect
        let hc = run_action_with_lib("library.health_check", &root, Some(&loaded), None, false).unwrap();
        assert_eq!(hc["ok"], true);
        assert_eq!(hc["assetCount"], 2);

        let cmp = run_action_with_lib("library.compact", &root, Some(&loaded), None, false).unwrap();
        assert!(cmp["afterBytes"].as_u64().unwrap_or(0) > 0);

        let xmp = run_action_with_lib(
            "xmp.sync",
            &root,
            Some(&loaded),
            Some(json!({"direction": "export", "ids": [alpha_id]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(xmp["exported"], 1);
        assert!(root.join("alpha.png.xmp").is_file() || root.join("alpha.xmp").is_file());

        let ci = run_action_with_lib("conflict.inspect", &root, Some(&loaded), None, false).unwrap();
        assert_eq!(ci["hasConflict"], false);

        // 5. snapshot.create (auto path) -> snapshot.list -> mutate -> snapshot.restore
        let sc = run_action_with_lib("snapshot.create", &root, Some(&loaded), None, false).unwrap();
        let snap_path = sc["path"].as_str().unwrap().to_string();
        assert!(PathBuf::from(&snap_path).is_file());
        let sl = run_action_with_lib("snapshot.list", &root, Some(&loaded), None, false).unwrap();
        assert!(sl["count"].as_u64().unwrap_or(0) >= 1);

        // Mutate star to 1, then restore snapshot back to star 4!
        run_action_with_lib(
            "item.update",
            &root,
            Some(&loaded),
            Some(json!({"iid": alpha_id, "star": 1}).as_object().unwrap()),
            false,
        )
        .unwrap();
        loaded.sync_from_store_delta(&[alpha_id.clone()], false, None).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&alpha_id]].star, Some(1));

        let sr = run_action_with_lib(
            "snapshot.restore",
            &root,
            Some(&loaded),
            Some(json!({"path": snap_path}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(sr["assetCount"], 2);
        assert!(PathBuf::from(sr["backupPath"].as_str().unwrap()).is_file());
        loaded.sync_from_store_delta(&[alpha_id.clone()], false, None).unwrap();
        assert_eq!(loaded.records[loaded.id_to_idx[&alpha_id]].star, Some(4));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn mcp_guard_blocks_fs_escape_actions_vault_folder_mutation_and_trashed_tags() {
        let base = temp_lib("mcp_guard_p0_p1");
        let lib_dir = base.join("Guard.trovelib");
        let src_a = base.join("a.png");
        let src_b = base.join("b.png");
        let out_dir = base.join("out");
        fs::create_dir_all(&out_dir).unwrap();
        fs::write(&src_a, b"\x89PNG\r\n\x1a\n1234").unwrap();
        fs::write(&src_b, b"\x89PNG\r\n\x1a\n5678").unwrap();

        let _st = trove_store::Store::create_managed(&lib_dir, "Guard").unwrap();

        // Create public + private vault folders
        let f_pub = run_action(
            "folder.create",
            &lib_dir,
            Some(json!({"name": "Public"}).as_object().unwrap()),
            false,
        )
        .unwrap()["result"]["id"]
            .as_str()
            .unwrap()
            .to_string();
        let f_vault = run_action(
            "folder.create",
            &lib_dir,
            Some(json!({"name": "Vault"}).as_object().unwrap()),
            false,
        )
        .unwrap()["result"]["id"]
            .as_str()
            .unwrap()
            .to_string();

        // Import public asset and vault asset (with trashed vault tag)
        let id_pub = run_action(
            "import.files",
            &lib_dir,
            Some(
                json!({"paths": [src_a.to_string_lossy()], "folder_id": &f_pub, "tags": ["shared_tag"]})
                    .as_object()
                    .unwrap(),
            ),
            false,
        )
        .unwrap()["ids"][0]
            .as_str()
            .unwrap()
            .to_string();
        let id_secret = run_action(
            "import.files",
            &lib_dir,
            Some(
                json!({"paths": [src_b.to_string_lossy()], "folder_id": &f_vault, "tags": ["vault_only_trashed", "shared_tag"]})
                    .as_object()
                    .unwrap(),
            ),
            false,
        )
        .unwrap()["ids"][0]
            .as_str()
            .unwrap()
            .to_string();

        // Move secret item to trash and mark f_vault as Private Vault
        run_action(
            "trash.move",
            &lib_dir,
            Some(json!({"ids": [&id_secret]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        {
            let mut st = trove_store::Store::open_managed(&lib_dir).unwrap();
            st.workflow_mutate_json(
                "vault_folders.set",
                &json!({"folderIds": [&f_vault]}).to_string(),
            )
            .unwrap();
        }
        let loaded = Library::open_auto(&lib_dir, None, None).unwrap();

        // 1. Newly blocked actions MUST be refused under mcp_context=true (both dry_run & real)
        for (act, params) in [
            ("import.files", json!({"paths": [src_a.to_string_lossy()]})),
            ("import.tree", json!({"root": base.to_string_lossy()})),
            ("export.transform", json!({"ids": [&id_pub], "out_dir": out_dir.to_string_lossy(), "force": true})),
            ("snapshot.list", json!({})),
            ("xmp.sync", json!({"direction": "export"})),
            ("conflict.inspect", json!({})),
        ] {
            for dry in [true, false] {
                let err = run_action_with_lib_ex(
                    act,
                    &lib_dir,
                    Some(&loaded),
                    params.as_object(),
                    dry,
                    true,
                )
                .unwrap_err();
                assert!(
                    matches!(err, WriteError::Refused(_)),
                    "expected Refused for {act} (dry={dry}), got {err:?}"
                );
            }
        }

        // 2. item.update & item.batch_update MUST reject vault folders in folders / folders_add / folders_remove
        for key in ["folders", "folders_add", "folders_remove"] {
            let mut p = serde_json::Map::new();
            p.insert("iid".into(), json!(&id_pub));
            p.insert(key.into(), json!([&f_vault]));
            let err = run_action_with_lib_ex("item.update", &lib_dir, Some(&loaded), Some(&p), false, true)
                .unwrap_err();
            assert!(
                matches!(err, WriteError::BadRequest(_)),
                "item.update {key} with vault folder must fail with BadRequest, got {err:?}"
            );

            let mut bp = serde_json::Map::new();
            bp.insert("ids".into(), json!([&id_pub]));
            bp.insert(key.into(), json!([&f_vault]));
            let berr = run_action_with_lib_ex("item.batch_update", &lib_dir, Some(&loaded), Some(&bp), false, true)
                .unwrap_err();
            assert!(
                matches!(berr, WriteError::BadRequest(_)),
                "item.batch_update {key} with vault folder must fail with BadRequest, got {berr:?}"
            );
        }

        // 3. tag.{rename,merge,delete} MUST check trashed (`is_deleted == 1`) Vault records!
        let err_only = run_action_with_lib_ex(
            "tag.rename",
            &lib_dir,
            Some(&loaded),
            json!({"old": "vault_only_trashed", "new": "leaked"}).as_object(),
            false,
            true,
        )
        .unwrap_err();
        assert!(
            matches!(err_only, WriteError::BadRequest(_)),
            "tag only on trashed vault item must return BadRequest (zero oracle), got {err_only:?}"
        );

        let err_shared = run_action_with_lib_ex(
            "tag.delete",
            &lib_dir,
            Some(&loaded),
            json!({"name": "shared_tag"}).as_object(),
            false,
            true,
        )
        .unwrap_err();
        assert!(
            matches!(err_shared, WriteError::Refused(_)),
            "tag shared with trashed vault item must be Refused, got {err_shared:?}"
        );

        let err_merge = run_action_with_lib_ex(
            "tag.merge",
            &lib_dir,
            Some(&loaded),
            json!({"sources": ["shared_tag"], "dst": "merged"}).as_object(),
            false,
            true,
        )
        .unwrap_err();
        assert!(
            matches!(err_merge, WriteError::Refused(_)),
            "tag.merge with trashed vault item must be Refused, got {err_merge:?}"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn legacy_library_trash_empty_in_mcp_context_preserves_hidden_vault_items() {
        let base = temp_lib("legacy_trash_mcp");
        let lib_dir = base.join("Legacy.library");
        fs::create_dir_all(lib_dir.join("images")).unwrap();
        fs::write(
            lib_dir.join("metadata.json"),
            json!({
                "folders": [{"id": "F_VAULT", "name": "Secret", "children": []}],
                "smartFolders": [],
                "quickAccess": [],
                "tagsGroups": [],
                "modificationTime": 1700000000000i64,
                "applicationVersion": "3.0.0"
            })
            .to_string(),
        )
        .unwrap();
        for (id, folder) in [("PUBTRASH00001", ""), ("SECTRASH00001", "F_VAULT")] {
            let dir = lib_dir.join("images").join(format!("{id}.info"));
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("pic.png"), b"\x89PNG\r\n\x1a\n").unwrap();
            let folders: Vec<&str> = if folder.is_empty() { vec![] } else { vec![folder] };
            fs::write(
                dir.join("metadata.json"),
                json!({
                    "id": id,
                    "name": "pic",
                    "ext": "png",
                    "size": 8,
                    "btime": 1700000000000i64,
                    "mtime": 1700000000000i64,
                    "folders": folders,
                    "tags": [],
                    "isDeleted": true
                })
                .to_string(),
            )
            .unwrap();
        }

        let mut loaded = Library::open_auto(&lib_dir, None, None).unwrap();
        loaded.vault_folder_ids.insert("F_VAULT".into());
        loaded.effective_vault_folder_ids.insert("F_VAULT".into());

        let res = run_action_with_lib_ex(
            "trash.empty",
            &lib_dir,
            Some(&loaded),
            json!({"force": true}).as_object(),
            false,
            true,
        )
        .unwrap();
        assert_eq!(res["removed"], json!(1));
        assert!(
            !lib_dir.join("images/PUBTRASH00001.info").exists(),
            "visible trashed item should be emptied"
        );
        assert!(
            lib_dir.join("images/SECTRASH00001.info").exists(),
            "vault trashed item MUST NOT be emptied in MCP context"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn import_files_managed_move_src_records_fs_move_and_restores_on_undo() {
        let base = temp_lib("import_move_undo");
        let lib_dir = base.join("MoveUndo.trovelib");
        let src_file = base.join("original_asset.png");
        let payload = b"\x89PNG\r\n\x1a\nhello_move_undo";
        fs::write(&src_file, payload).unwrap();
        let _st = trove_store::Store::create_managed(&lib_dir, "MoveUndo").unwrap();

        let imp = run_action(
            "import.files",
            &lib_dir,
            Some(
                json!({
                    "paths": [src_file.to_string_lossy()],
                    "move": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(imp["imported"], json!(1));
        assert!(!src_file.exists(), "source file should be moved out of original path");

        // Undo MUST restore the original source file to its pre-import location!
        let _undo_res = run_action("undo", &lib_dir, None, false).unwrap();
        assert!(src_file.exists(), "Undo of move_src import MUST restore original source file");
        assert_eq!(fs::read(&src_file).unwrap(), payload);

        // Redo MUST move it back into the managed library!
        let _redo_res = run_action("redo", &lib_dir, None, false).unwrap();
        assert!(!src_file.exists(), "Redo of move_src import should re-move source file");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn export_compound_member_rejects_path_traversal() {
        let base = temp_lib("export_member_traversal");
        let lib_dir = base.join("Comp.trovelib");
        let out_dir = base.join("out");
        fs::create_dir_all(&out_dir).unwrap();
        let secret_outside = base.join("host_secret.txt");
        fs::write(&secret_outside, b"TOP_SECRET_HOST_DATA").unwrap();
        let img = base.join("primary.png");
        fs::write(&img, b"\x89PNG\r\n\x1a\n1234").unwrap();

        let _st = trove_store::Store::create_managed(&lib_dir, "Comp").unwrap();
        let imp = run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [img.to_string_lossy()]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let aid = imp["ids"][0].as_str().unwrap().to_string();

        // Mark asset compound and inject a malicious `../../host_secret.txt` companion member
        {
            let st = trove_store::Store::open_managed(&lib_dir).unwrap();
            st.conn()
                .execute(
                    "UPDATE assets SET representation = 1 WHERE id = ?1",
                    [&aid],
                )
                .unwrap();
            st.conn()
                .execute(
                    "INSERT INTO asset_members (id, parent_asset_id, role, is_primary, sort_order, root_id, rel_path, ext, size_bytes, is_missing)
                     VALUES ('MEM_EVIL', ?1, 'companion', 0, 1, 'managed', '../../host_secret.txt', 'txt', 20, 0)",
                    [&aid],
                )
                .unwrap();
        }

        let loaded = Library::open_auto(&lib_dir, None, None).unwrap();
        let rep = run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            json!({
                "ids": [&aid],
                "out_dir": out_dir.to_string_lossy(),
                "format": "original",
                "force": true
            })
            .as_object(),
            false,
        )
        .unwrap();
        let errs = rep["errors"].as_array().expect("errors array");
        assert!(
            errs.iter().any(|e| {
                e["memberId"] == "MEM_EVIL"
                    && e["error"].as_str().unwrap_or("").contains("越界")
            }),
            "expected path traversal error for MEM_EVIL, got {rep}"
        );
        assert!(
            !out_dir.join("host_secret.txt").exists(),
            "out-of-bounds member MUST NOT be exported"
        );

        let _ = fs::remove_dir_all(&base);
    }
}
