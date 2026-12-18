use super::*;
use crate::test_support::{make_asset_row, make_upsert, unique_temp_path};
use trove_store::AssetPatch;

#[test]
fn delta_failure_keeps_records_indexes_history_and_revision_until_reread() {
    let path = unique_temp_path("delta_failure", ".trovelib");
    let mut store = Store::create_managed(&path, "Delta").unwrap();
    let mut row = make_asset_row("A1", "test", "jpg");
    row.star = 3;
    store.upsert_assets_batch(&[make_upsert(row)], "import").unwrap();
    drop(store);
    let mut lib = Library::open(&path, None).unwrap();
    let old_rev = lib.rev;
    let old_history = lib.history_state.clone();
    let report = {
        let mut st = lib.store.as_ref().unwrap().lock().unwrap();
        st.update_assets_batch(&[AssetPatch {
            asset_id: "A1".into(),
            star: Some(5),
            tags: Some(vec!["featured".into()]),
            ..Default::default()
        }], "rate").unwrap()
    };
    let ids = &report.touched_asset_ids;
    // Reject a nested transaction, then inject a failure late in the snapshot,
    // after the main rows and library metadata were already read successfully.
    for (inject, repair) in [
        ("BEGIN DEFERRED", "ROLLBACK"),
        ("CREATE TEMP TABLE asset_quality (bad INTEGER)", "DROP TABLE temp.asset_quality"),
        ("CREATE TEMP TABLE tag_synonyms (bad INTEGER)", "DROP TABLE temp.tag_synonyms"),
    ] {
        lib.store.as_ref().unwrap().lock().unwrap().conn().execute_batch(inject).unwrap();
        assert!(lib.sync_from_store_delta(ids, true, Some(report.history.clone())).is_err());
        assert_eq!(lib.records[0].star, Some(3));
        assert!(!lib.tag_counts.contains_key("featured"));
        assert_eq!(lib.history_state, old_history);
        assert_eq!(lib.rev, old_rev);
        let st = lib.store.as_ref().unwrap().lock().unwrap();
        st.conn().execute_batch(repair).unwrap();
        assert_eq!(st.history_state().unwrap(), report.history);
    }

    assert_eq!(lib.sync_from_store_delta(ids, true, None).unwrap(), 1);
    assert_eq!(lib.records[0].star, Some(5));
    assert_eq!(lib.tag_counts.get("featured"), Some(&1));
    assert_eq!(lib.history_state, report.history);
    assert_eq!(lib.rev, old_rev + 1);
    drop(lib);
    fs::remove_dir_all(path).unwrap();
}

#[test]
fn delta_batches_workflow_and_v2_fields_across_chunks_and_clears_removed_rows() {
    let path = unique_temp_path("delta_chunks", ".trovelib");
    let store = Store::create_managed(&path, "Chunks").unwrap();
    drop(store);
    let mut lib = Library::open(&path, None).unwrap();
    let mut ids: Vec<_> = (0..501).map(|n| format!("A{n}")).collect();
    let records: Vec<_> = ids.iter().map(|id| make_upsert(make_asset_row(id, id, "mov"))).collect();
    {
        let mut st = lib.store.as_ref().unwrap().lock().unwrap();
        st.upsert_assets_batch(&records, "import").unwrap();
        st.conn().execute_batch(r#"
            UPDATE assets SET rotation_deg = 90, frame_count = 12 WHERE id IN ('A0', 'A500');
            INSERT INTO workflow_kv VALUES
                ('watch_stats', 'A0', '{"pc":3}', 1),
                ('watch_stats', 'A500', '{"pc":4}', 1),
                ('video_bookmarks', 'A500', '[{"label":"scene"}]', 1);
        "#).unwrap();
    }
    ids.push("A0".to_string());
    ids.push("absent".to_string());
    assert_eq!(lib.sync_from_store_delta(&ids, false, None).unwrap(), 501);
    for (id, count) in [("A0", 3), ("A500", 4)] {
        let rec = &lib.records[lib.id_to_idx[id]];
        assert_eq!(rec.rotation_q, 1);
        assert_eq!(rec.frame_count, 12);
        assert_eq!(lib.get_watch_stat(id).unwrap().pc, count);
    }
    assert_eq!(lib.get_video_bookmark_text("A500"), Some("scene"));

    lib.store.as_ref().unwrap().lock().unwrap().conn()
        .execute_batch("DELETE FROM workflow_kv WHERE key='A500'").unwrap();
    assert_eq!(lib.sync_from_store_delta(&["A500".into()], false, None).unwrap(), 1);
    assert!(lib.get_watch_stat("A500").is_none());
    assert!(lib.get_video_bookmark_text("A500").is_none());
    assert_eq!(lib.get_watch_stat("A0").unwrap().pc, 3);
    drop(lib);
    fs::remove_dir_all(path).unwrap();
}
