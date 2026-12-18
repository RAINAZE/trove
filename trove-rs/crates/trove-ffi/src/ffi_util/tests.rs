use super::*;

fn take_json(raw: *mut c_char) -> Value {
    assert!(!raw.is_null());
    let body = serde_json::from_str(cstr_opt(raw).unwrap()).unwrap();
    crate::trove_string_free(raw);
    body
}

#[test]
fn delta_undo_reports_committed_refresh_error_without_replaying_undo() {
    let path = std::env::temp_dir().join(format!(
        "trove-delta-{}-{}.trovelib",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mut store = trove_store::Store::create_managed(&path, "Delta").unwrap();
    for id in ["F1", "F2"] {
        let folder = serde_json::from_value(json!({"id": id, "name": id})).unwrap();
        store.create_folders_batch(&[folder], "folder").unwrap();
    }
    drop(store);
    let lib = Library::open(&path, None).unwrap();
    let rev = lib.rev;
    lib.store.as_ref().unwrap().lock().unwrap().conn()
        .execute_batch("CREATE TEMP TABLE tag_synonyms (bad INTEGER)").unwrap();
    let ptr = wrap_opened_lib(lib, None);
    let response = take_json(crate::trove_undo_json(ptr, std::ptr::null()));
    assert_eq!(response["status"], "error", "{response}");
    assert_eq!(response["committed"], true);
    assert_eq!(response["refreshFailed"], true);
    let tls = take_json(crate::trove_last_error_json());
    assert_eq!(tls["code"], "committed_refresh_failed");
    assert_eq!(tls["message"], response["message"]);
    {
        let handle = unsafe { &*ptr };
        let mut lib = handle.write_lib();
        assert_eq!(lib.rev, rev);
        assert_eq!(lib.flat_folders.len(), 2);
        lib.store.as_ref().unwrap().lock().unwrap().conn()
            .execute_batch("DROP TABLE temp.tag_synonyms").unwrap();
        lib.sync_from_store_delta(&[], true, None).unwrap();
        assert_eq!(lib.flat_folders.len(), 1);
        assert!(lib.history_state.can_undo && lib.history_state.can_redo);
    }
    crate::trove_lib_free(ptr);
    std::fs::remove_dir_all(path).unwrap();
}

#[test]
fn delta_inplace_reports_committed_refresh_failure_and_keeps_previous_view() {
    let base = std::env::temp_dir().join(format!(
        "trove-inplace-delta-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let root = base.join("source");
    std::fs::create_dir_all(&root).unwrap();
    let lib = Library::open_inplace(&root, &base.join("state"), &Default::default()).unwrap();
    let rev = lib.rev;
    lib.store.as_ref().unwrap().lock().unwrap().conn()
        .execute_batch("CREATE TEMP TABLE asset_quality (bad INTEGER)").unwrap();
    let path = root.join("sample.png");
    std::fs::write(&path, b"\x89PNG\r\n\x1a\nTEST").unwrap();
    let ptr = wrap_opened_lib(lib, None);
    let response = take_json(crate::trove_lib_reconcile_paths_json(ptr, std::ptr::null(), true));
    assert_eq!(response["code"], "committed_refresh_failed", "{response}");
    assert_eq!(response["committed"], true);
    assert_eq!(response["refreshFailed"], true);
    {
        let lib = unsafe { &*ptr }.read_lib();
        assert_eq!(lib.rev, rev);
        assert!(lib.records.is_empty());
        let store = lib.store.as_ref().unwrap().lock().unwrap();
        assert_eq!(store.asset_count().unwrap(), 1);
    }
    crate::trove_lib_free(ptr);
    assert!(path.exists());
    std::fs::remove_dir_all(base).unwrap();
}
