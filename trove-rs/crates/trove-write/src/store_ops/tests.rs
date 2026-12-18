use super::*;
use std::fs;
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn inplace_conflict_inspect_and_resolve_never_scan_or_mutate_user_root() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let base = std::env::temp_dir().join(format!(
        "trove_inplace_conflict_ops_{}_{nanos}",
        std::process::id()
    ));
    let root = base.join("MountedPhotos");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    fs::write(root.join("a.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();

    let opts = trove_store::InPlaceOpenOptions::default();
    let mut st = trove_store::Store::open_inplace_in_state_dir(&root, &state, &opts).unwrap();
    st.reconcile_paths(&[], true).unwrap();
    let db_parent = st.db_path().parent().unwrap().to_path_buf();
    drop(st);

    // 1. User files with conflict-like names inside `root` MUST NOT lock In-Place read-only!
    let user_sync_file = root.join("a.sync-conflict-20261201.jpg");
    let user_conflicted_copy = root.join("design (Mac's conflicted copy).psd");
    fs::write(&user_sync_file, b"user-bytes-1").unwrap();
    fs::write(&user_conflicted_copy, b"user-bytes-2").unwrap();

    let lib_clean = Library::open_inplace(&root, &state, &opts).unwrap();
    assert!(!lib_clean.has_sync_conflict, "In-Place must ignore conflict-like files in user root");
    assert!(lib_clean.is_writable_state());
    let inspected_clean = conflict_inspect_managed_ex(&root, Some(&lib_clean), &[]).unwrap();
    assert_eq!(inspected_clean["hasConflict"], json!(false));
    drop(lib_clean);

    // 2. An actual conflict DB inside `STATE_DIR/inplace/<id>/` IS detected and resolved
    //    without EVER touching or moving user files inside `root`!
    fs::copy(db_parent.join("catalog.sqlite"), db_parent.join("catalog 2.sqlite")).unwrap();

    let lib = Library::open_inplace(&root, &state, &opts).unwrap();
    assert!(lib.has_sync_conflict);

    let inspected = conflict_inspect_managed_ex(&root, Some(&lib), &[]).unwrap();
    assert_eq!(inspected["hasConflict"], json!(true));
    let files: Vec<String> = inspected["conflictFiles"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str().map(str::to_string))
        .collect();
    assert_eq!(files, vec!["catalog 2.sqlite"]);

    // Resolving via live Library handle suspends Store, resolves ONLY catalog dir, and resumes cleanly!
    let resolved =
        conflict_resolve_managed_ex(&root, Some(&lib), "keep_primary", None, &[]).unwrap();
    assert!(resolved["remainingConflicts"].as_array().unwrap().is_empty());
    assert!(!db_parent.join("catalog 2.sqlite").exists());
    // Iron Law: user files in In-Place `root` MUST remain 100% untouched on disk!
    assert_eq!(fs::read(&user_sync_file).unwrap(), b"user-bytes-1");
    assert_eq!(fs::read(&user_conflicted_copy).unwrap(), b"user-bytes-2");
    // Live store resumed cleanly & is writable again!
    if let Some(ref mtx) = lib.store {
        let guard = mtx.lock().unwrap();
        assert!(!guard.is_suspended());
        assert!(guard.is_writable());
    }

    let _ = fs::remove_dir_all(&base);
}
