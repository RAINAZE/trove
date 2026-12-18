//! Trove v1.0.0 Stage 4: Multi-Process / Multi-Thread Lock Contention & Mid-Write Crash Recovery Stress Suite.
//!
//! Covers:
//! 1. Multi-thread `flock` + SQLite `BUSY` (`IMMEDIATE` tx contention) write stress (0 lost writes, 0 corruption)
//! 2. True 3-process OS `flock` contention (App + CLI + MCP simulation) & `SIGKILL` mid-lock recovery
//! 3. Mid-write torn / truncated SQLite WAL (`catalog.sqlite-wal`) crash recovery
//! 4. `undo_log` `fs_state = 'pending'` rollback (0/2, 1/2, 2/2 FS moves completed + fail-closed escape guard)
//! 5. Truncated & CRC-corrupted `VecIndex v2` WAL (`VWL2` / `VWD1`) self-healing across subsequent appends & restarts

use std::collections::HashSet;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};
use trove_core::vec_index::VecIndex;
use trove_store::{AssetRow, AssetUpsert, FolderCreate, Store, UndoOp};
use trove_write::guard::acquire_write_lock_in;
use trove_write::store_ops::{folder_create_managed, tag_set_managed, undo_managed};
use trove_write::WriteError;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn new(tag: &str) -> Self {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_s4_crash_{tag}_{}_{}",
            std::process::id(),
            seq
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp stress dir");
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn seed_managed_lib_with_two_assets(lib_dir: &Path) -> (PathBuf, PathBuf) {
    let mut store = Store::create_managed(lib_dir, "StressLib").expect("create managed");
    let rel1 = "01/STRESS_A1__orig1.png";
    let rel2 = "02/STRESS_A2__orig2.png";
    let abs1 = lib_dir.join("media").join(rel1);
    let abs2 = lib_dir.join("media").join(rel2);
    fs::create_dir_all(abs1.parent().unwrap()).unwrap();
    fs::create_dir_all(abs2.parent().unwrap()).unwrap();
    fs::write(&abs1, b"ASSET_ONE_ORIG_BYTES").unwrap();
    fs::write(&abs2, b"ASSET_TWO_ORIG_BYTES").unwrap();

    let mk_row = |id: &str, rel: &str, name: &str| AssetUpsert {
        asset: AssetRow {
            id: id.to_string(),
            root_id: "managed".to_string(),
            rel_path: rel.to_string(),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.to_string(),
            ext: "png".to_string(),
            mime: Some("image/png".to_string()),
            width: Some(100.0),
            height: Some(100.0),
            size_bytes: 20,
            duration_sec: None,
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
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
        folder_ids: Vec::new(),
        tags: vec!["init".to_string()],
        shadow_tags: Vec::new(),
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: Vec::new(),
    };
    store
        .upsert_assets_batch(
            &[
                mk_row("STRESS_A1", rel1, "orig1"),
                mk_row("STRESS_A2", rel2, "orig2"),
            ],
            "seed two assets",
        )
        .expect("seed assets");
    (abs1, abs2)
}

#[test]
fn multithread_flock_and_sqlite_busy_contention_stress() {
    let tmp = TempDirGuard::new("mt_busy");
    let lib_dir = tmp.path().join("mt_stress.trovelib");
    seed_managed_lib_with_two_assets(&lib_dir);

    let stop_busy = Arc::new(AtomicBool::new(false));
    let busy_lib = lib_dir.clone();
    let stop_flag = Arc::clone(&stop_busy);

    // Background SQLite BUSY disturber: repeatedly acquires IMMEDIATE write lock for 25ms
    // WITHOUT holding the Rust flock, forcing genuine SQLite `SQLITE_BUSY` retries via `busy_timeout=5000`!
    let busy_thread = thread::spawn(move || {
        let store = Store::open_managed(&busy_lib).expect("open busy disturber store");
        let mut ticks = 0u64;
        while !stop_flag.load(Ordering::Relaxed) && ticks < 20 {
            if store.conn().execute_batch("BEGIN IMMEDIATE;").is_ok() {
                let _ = store.conn().execute(
                    "INSERT INTO library_meta (key, value) VALUES ('busy_tick', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    [&ticks.to_string()],
                );
                thread::sleep(Duration::from_millis(20));
                let _ = store.conn().execute_batch("COMMIT;");
            }
            ticks += 1;
            thread::sleep(Duration::from_millis(10));
        }
    });

    // 8 concurrent writer threads competing on folders + tags on the same `.trovelib`
    let mut handles = Vec::new();
    for tid in 0..8usize {
        let lib = lib_dir.clone();
        handles.push(thread::spawn(move || {
            for step in 0..4usize {
                let fname = format!("MT_T{tid}_S{step}");
                let res = folder_create_managed(&lib, None, &fname, None, true);
                assert!(
                    res.is_ok(),
                    "thread {tid} step {step} folder_create_managed failed under contention: {res:?}"
                );
                let tag_res = tag_set_managed(
                    &lib,
                    None,
                    if tid % 2 == 0 { "STRESS_A1" } else { "STRESS_A2" },
                    &[format!("t{tid}"), format!("s{step}")],
                    true,
                );
                assert!(
                    tag_res.is_ok(),
                    "thread {tid} step {step} tag_set_managed failed under contention: {tag_res:?}"
                );
            }
        }));
    }

    for h in handles {
        h.join().expect("writer thread panicked");
    }
    stop_busy.store(true, Ordering::Relaxed);
    busy_thread.join().expect("busy disturber panicked");

    // Verify 0 lost folder creates and 100% SQLite integrity
    let store = Store::open_managed(&lib_dir).expect("reopen after contention");
    let mut stmt = store
        .conn()
        .prepare("SELECT name FROM folders WHERE name LIKE 'MT_T%'")
        .unwrap();
    let names: HashSet<String> = stmt
        .query_map([], |r| r.get::<_, String>(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(names.len(), 32, "expected all 32 concurrent folders, got {}", names.len());
    for tid in 0..8 {
        for step in 0..4 {
            assert!(names.contains(&format!("MT_T{tid}_S{step}")));
        }
    }
    let hc = store.health_check().unwrap();
    assert!(hc.quick_check_ok, "SQLite integrity failed after contention");
}

/// Self-re-exec child worker for genuine OS cross-process `flock` contention & `SIGKILL` tests.
/// No-op when invoked normally by `cargo test`.
#[test]
fn multiprocess_flock_child_worker() {
    let Ok(mode) = std::env::var("TROVE_S4_CHILD_MODE") else {
        return;
    };
    let lib_dir = PathBuf::from(std::env::var("TROVE_S4_LIB").expect("TROVE_S4_LIB"));
    let state_dir = PathBuf::from(std::env::var("TROVE_S4_STATE").expect("TROVE_S4_STATE"));

    if mode == "writer" {
        let wid = std::env::var("TROVE_S4_WORKER_ID").unwrap_or_else(|_| "child".into());
        for i in 0..15usize {
            let _lock = acquire_write_lock_in(&state_dir, &lib_dir, Duration::from_secs(15))
                .expect("child acquire flock");
            let mut store = Store::open_managed(&lib_dir).expect("child open store");
            let fid = format!("MP_{wid}_{i:02}");
            store
                .create_folders_batch(
                    &[FolderCreate {
                        id: fid.clone(),
                        parent_id: None,
                        name: fid,
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: i as i64,
                        order_by: "GLOBAL".into(),
                        sort_increase: true,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: false,
                        blueprint_json: None,
                        extra_json: None,
                    }],
                    "mp write",
                )
                .expect("child write folder");
        }
    } else if mode == "holder_sigkill" {
        let ready_file = PathBuf::from(std::env::var("TROVE_S4_READY").expect("TROVE_S4_READY"));
        let _lock = acquire_write_lock_in(&state_dir, &lib_dir, Duration::from_secs(10))
            .expect("holder acquire flock");
        fs::write(&ready_file, b"LOCKED").expect("write ready marker");
        // Hold exclusive OS flock until parent delivers SIGKILL (safety cap 30s)
        thread::sleep(Duration::from_secs(30));
    }
}

#[test]
fn multiprocess_flock_three_way_contention_and_sigkill_recovery() {
    let tmp = TempDirGuard::new("mp_flock");
    let lib_dir = tmp.path().join("mp_stress.trovelib");
    let state_dir = tmp.path().join("state");
    fs::create_dir_all(&state_dir).unwrap();
    seed_managed_lib_with_two_assets(&lib_dir);

    let exe = std::env::current_exe().expect("current test exe");

    // --- Part A: 3 concurrent OS processes (Main + CLI + MCP) writing 15 folders each = 45 total ---
    let mut children = Vec::new();
    for wid in ["CLI", "MCP"] {
        let child = Command::new(&exe)
            .args(["--exact", "multiprocess_flock_child_worker", "--nocapture"])
            .env("TROVE_S4_CHILD_MODE", "writer")
            .env("TROVE_S4_LIB", &lib_dir)
            .env("TROVE_S4_STATE", &state_dir)
            .env("TROVE_S4_WORKER_ID", wid)
            .spawn()
            .expect("spawn child writer");
        children.push((wid, child));
    }

    // Main process writes its own 15 folders concurrently
    for i in 0..15usize {
        let _lock = acquire_write_lock_in(&state_dir, &lib_dir, Duration::from_secs(15))
            .expect("main acquire flock");
        let mut store = Store::open_managed(&lib_dir).expect("main open store");
        let fid = format!("MP_APP_{i:02}");
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: fid.clone(),
                    parent_id: None,
                    name: fid,
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: i as i64,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                }],
                "app mp write",
            )
            .expect("app write folder");
    }

    for (wid, mut child) in children {
        let status = child.wait().expect("wait child writer");
        assert!(status.success(), "child {wid} failed with status {status}");
    }

    let store = Store::open_managed(&lib_dir).expect("reopen after 3-process contention");
    let mp_count: i64 = store
        .conn()
        .query_row("SELECT COUNT(*) FROM folders WHERE id LIKE 'MP_%'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(mp_count, 45, "all 45 cross-process writes must survive without loss");
    assert!(store.health_check().unwrap().quick_check_ok);
    drop(store);

    // --- Part B: SIGKILL while child holds OS flock -> instant kernel release, 0 wedged lock ---
    let ready_file = tmp.path().join("holder.ready");
    let mut holder = Command::new(&exe)
        .args(["--exact", "multiprocess_flock_child_worker", "--nocapture"])
        .env("TROVE_S4_CHILD_MODE", "holder_sigkill")
        .env("TROVE_S4_LIB", &lib_dir)
        .env("TROVE_S4_STATE", &state_dir)
        .env("TROVE_S4_READY", &ready_file)
        .spawn()
        .expect("spawn lock holder");

    let deadline = Instant::now() + Duration::from_secs(10);
    while !ready_file.exists() {
        assert!(Instant::now() < deadline, "holder child failed to acquire flock in time");
        thread::sleep(Duration::from_millis(10));
    }

    // While child holds OS flock, parent MUST be refused on short timeout!
    let blocked = acquire_write_lock_in(&state_dir, &lib_dir, Duration::from_millis(150));
    assert!(
        matches!(blocked, Err(WriteError::Refused(_))),
        "expected cross-process flock Refused while child holds lock, got err={:?}",
        blocked.err()
    );

    // Deliver hard SIGKILL to child holding the lock
    holder.kill().expect("SIGKILL lock holder");
    let _ = holder.wait();

    // Immediately after SIGKILL, parent acquires flock cleanly and commits a post-crash write!
    let _recovered_lock = acquire_write_lock_in(&state_dir, &lib_dir, Duration::from_secs(2))
        .expect("flock must be immediately acquirable after holder SIGKILL");
    let mut post_store = Store::open_managed(&lib_dir).expect("reopen post-SIGKILL");
    post_store
        .create_folders_batch(
            &[FolderCreate {
                id: "POST_SIGKILL_OK".into(),
                parent_id: None,
                name: "PostSigkillOk".into(),
                description: String::new(),
                icon: String::new(),
                icon_color: String::new(),
                source: "virtual".into(),
                fs_rel_dir: None,
                sort_order: 99,
                order_by: "GLOBAL".into(),
                sort_increase: true,
                ai_indexing_allowed: true,
                mcp_visible: true,
                cloud_ai_allowed: false,
                blueprint_json: None,
                extra_json: None,
            }],
            "post sigkill",
        )
        .expect("post-SIGKILL write must succeed");
}

#[test]
fn truncated_and_torn_sqlite_wal_crash_recovery() {
    let tmp = TempDirGuard::new("torn_sqlite_wal");
    let lib_dir = tmp.path().join("torn_wal.trovelib");
    seed_managed_lib_with_two_assets(&lib_dir);

    let wal_path = lib_dir.join("catalog.sqlite-wal");

    // 1. Commit F_BASE and checkpoint into main catalog.sqlite, then disable autocheckpoint
    //    and commit F_WAL_COMMITTED strictly into catalog.sqlite-wal.
    {
        let mut store = Store::open_managed(&lib_dir).unwrap();
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "F_BASE".into(),
                    parent_id: None,
                    name: "BaseCheckpointed".into(),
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
                }],
                "base",
            )
            .unwrap();
        store.checkpoint(true).unwrap();

        // Keep an open reader so closing the writer does not auto-checkpoint WAL on close!
        let _reader = Store::open_managed(&lib_dir).unwrap();
        store.set_wal_autocheckpoint(0).unwrap();
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "F_WAL_COMMITTED".into(),
                    parent_id: None,
                    name: "CommittedInWal".into(),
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
                }],
                "wal tx",
            )
            .unwrap();
        assert!(wal_path.is_file() && fs::metadata(&wal_path).unwrap().len() > 32);

        // Snapshot WAL bytes BEFORE closing `_reader`, then simulate power loss by restoring
        // the uncheckpointed WAL + appending a torn half-written frame (24B header + 111B garbage)!
        let wal_bytes = fs::read(&wal_path).unwrap();
        let db_bytes = fs::read(lib_dir.join("catalog.sqlite")).unwrap();
        drop(store);
        drop(_reader);

        // Restore pre-close main DB + uncheckpointed WAL + torn frame tail
        fs::write(lib_dir.join("catalog.sqlite"), db_bytes).unwrap();
        let mut torn_wal = wal_bytes.clone();
        torn_wal.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]); // partial torn frame
        torn_wal.extend_from_slice(&vec![0x5A; 131]);
        fs::write(&wal_path, torn_wal).unwrap();
        let _ = fs::remove_file(lib_dir.join("catalog.sqlite-shm"));
    }

    // 2. Reopen after torn WAL tail: SQLite MUST recover cleanly preserving BOTH F_BASE & F_WAL_COMMITTED!
    {
        let mut store = Store::open_managed(&lib_dir).expect("recover from torn SQLite WAL");
        let base_ok: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM folders WHERE id = 'F_BASE'", [], |r| r.get(0))
            .unwrap();
        let wal_ok: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM folders WHERE id = 'F_WAL_COMMITTED'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(base_ok, 1, "checkpointed F_BASE must survive torn WAL");
        assert_eq!(wal_ok, 1, "committed F_WAL_COMMITTED frame before torn tail must survive");
        assert!(store.health_check().unwrap().quick_check_ok);

        // Verify post-recovery writes & checkpoint succeed cleanly
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "F_POST_WAL_RECOVERY".into(),
                    parent_id: None,
                    name: "PostRecovery".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 3,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                }],
                "post recovery",
            )
            .unwrap();
        store.checkpoint(true).unwrap();
    }

    // 3. Also test truncated mid-frame WAL (truncated right inside a fresh WAL write) -> DB stays healthy!
    {
        let mut store = Store::open_managed(&lib_dir).unwrap();
        let _reader = Store::open_managed(&lib_dir).unwrap();
        store.set_wal_autocheckpoint(0).unwrap();
        store
            .create_folders_batch(
                &[FolderCreate {
                    id: "F_TORN_TRUNCATED".into(),
                    parent_id: None,
                    name: "TruncatedMidFrame".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 4,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                }],
                "to be truncated",
            )
            .unwrap();
        let mut wal_bytes = fs::read(&wal_path).unwrap();
        let db_bytes = fs::read(lib_dir.join("catalog.sqlite")).unwrap();
        drop(store);
        drop(_reader);

        // Cut WAL in half mid-frame
        let half = (wal_bytes.len() / 2).max(40);
        wal_bytes.truncate(half);
        fs::write(lib_dir.join("catalog.sqlite"), db_bytes).unwrap();
        fs::write(&wal_path, wal_bytes).unwrap();
        let _ = fs::remove_file(lib_dir.join("catalog.sqlite-shm"));
    }

    let recovered = Store::open_managed(&lib_dir).expect("recover from truncated SQLite WAL");
    assert!(recovered.health_check().unwrap().quick_check_ok);
    let post_cnt: i64 = recovered
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM folders WHERE id IN ('F_BASE','F_WAL_COMMITTED','F_POST_WAL_RECOVERY')",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(post_cnt, 3, "all previously checkpointed folders must remain 100% intact");
}

#[test]
fn undo_log_fs_state_pending_crash_rollback_zero_partial_and_full_moves() {
    let tmp = TempDirGuard::new("pending_undo");

    // Test all 3 crash timings for a 2-file move with `undo_log.fs_state = 'pending'`:
    //   0 = crashed before either file moved on disk
    //   1 = crashed after file 1 moved, before file 2 moved
    //   2 = crashed after both files moved, before `fs_state` flipped to 'committed'
    for moved_count in [0usize, 1, 2] {
        let lib_dir = tmp.path().join(format!("pending_case_{moved_count}.trovelib"));
        let (orig1, orig2) = seed_managed_lib_with_two_assets(&lib_dir);
        let new1 = lib_dir.join("media/01/STRESS_A1__renamed1.png");
        let new2 = lib_dir.join("media/02/STRESS_A2__renamed2.png");

        if moved_count >= 1 {
            fs::rename(&orig1, &new1).unwrap();
        }
        if moved_count >= 2 {
            fs::rename(&orig2, &new2).unwrap();
        }

        // Inject DB state + `undo_log` entry with `fs_state = 'pending'` matching a mid-move crash
        {
            let store = Store::open_managed(&lib_dir).unwrap();
            store
                .conn()
                .execute(
                    "UPDATE assets SET name = 'renamed1', rel_path = '01/STRESS_A1__renamed1.png' WHERE id = 'STRESS_A1'",
                    [],
                )
                .unwrap();
            store
                .conn()
                .execute(
                    "UPDATE assets SET name = 'renamed2', rel_path = '02/STRESS_A2__renamed2.png' WHERE id = 'STRESS_A2'",
                    [],
                )
                .unwrap();

            let undo_ops = vec![
                UndoOp::UpdateAssetFields {
                    asset_id: "STRESS_A1".into(),
                    name: Some("orig1".into()),
                    rel_path: Some("01/STRESS_A1__orig1.png".into()),
                    star: None,
                    triage: None,
                    is_deleted: None,
                    deleted_at_ms: None,
                    is_missing: None,
                    url: None,
                    annotation: None,
                    ai_privacy: None,
                    mtime_ms: None,
                    folder_ids: None,
                    tags: None,
                    shadow_tags: None,
                },
                UndoOp::UpdateAssetFields {
                    asset_id: "STRESS_A2".into(),
                    name: Some("orig2".into()),
                    rel_path: Some("02/STRESS_A2__orig2.png".into()),
                    star: None,
                    triage: None,
                    is_deleted: None,
                    deleted_at_ms: None,
                    is_missing: None,
                    url: None,
                    annotation: None,
                    ai_privacy: None,
                    mtime_ms: None,
                    folder_ids: None,
                    tags: None,
                    shadow_tags: None,
                },
                UndoOp::FsMove {
                    from_path: new1.to_string_lossy().into_owned(),
                    to_path: orig1.to_string_lossy().into_owned(),
                },
                UndoOp::FsMove {
                    from_path: new2.to_string_lossy().into_owned(),
                    to_path: orig2.to_string_lossy().into_owned(),
                },
            ];
            let undo_json = serde_json::to_string(&undo_ops).unwrap();
            store
                .conn()
                .execute(
                    "INSERT INTO undo_log (op, label, created_at_ms, undo_ops_json, redo_ops_json, fs_state)
                     VALUES ('asset.rename_batch', 'Pending Crash Rename', 1700000010000, ?1, '[]', 'pending')",
                    [&undo_json],
                )
                .unwrap();
            let seq = store.conn().last_insert_rowid();
            store
                .conn()
                .execute(
                    "INSERT INTO library_meta (key, value) VALUES ('undo_cursor', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    [&seq.to_string()],
                )
                .unwrap();
        }

        // Roll back via `trove_write::store_ops::undo_managed`!
        let (res, _) = undo_managed(&lib_dir, None, true)
            .unwrap_or_else(|e| panic!("pending undo failed for moved_count={moved_count}: {e}"));
        assert!(res.performed);

        // Verify BOTH files are restored to original paths with exact bytes, NO dangling renamed files!
        assert_eq!(fs::read(&orig1).unwrap(), b"ASSET_ONE_ORIG_BYTES");
        assert_eq!(fs::read(&orig2).unwrap(), b"ASSET_TWO_ORIG_BYTES");
        assert!(!new1.exists());
        assert!(!new2.exists());

        // Verify DB rows restored & `fs_state` flipped to `'committed'`
        let store = Store::open_managed(&lib_dir).unwrap();
        let name1: String = store
            .conn()
            .query_row("SELECT name FROM assets WHERE id = 'STRESS_A1'", [], |r| r.get(0))
            .unwrap();
        let name2: String = store
            .conn()
            .query_row("SELECT name FROM assets WHERE id = 'STRESS_A2'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(name1, "orig1");
        assert_eq!(name2, "orig2");
        let pending_left: i64 = store
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM undo_log WHERE fs_state = 'pending'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(pending_left, 0, "rolled-back pending entry must transition to committed");
    }

    // Security invariant: `fs_state = 'pending'` MUST STILL reject any FsMove escaping library roots!
    let escape_lib = tmp.path().join("pending_escape.trovelib");
    seed_managed_lib_with_two_assets(&escape_lib);
    let outside_src = tmp.path().join("outside_secret.txt");
    let outside_dst = tmp.path().join("outside_stolen.txt");
    fs::write(&outside_src, b"DO_NOT_TOUCH").unwrap();
    {
        let store = Store::open_managed(&escape_lib).unwrap();
        let bad_json = serde_json::to_string(&vec![UndoOp::FsMove {
            from_path: outside_src.to_string_lossy().into_owned(),
            to_path: outside_dst.to_string_lossy().into_owned(),
        }])
        .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO undo_log (op, label, created_at_ms, undo_ops_json, redo_ops_json, fs_state)
                 VALUES ('evil_pending', 'Evil Pending', 1700000010000, ?1, '[]', 'pending')",
                [&bad_json],
            )
            .unwrap();
        let seq = store.conn().last_insert_rowid();
        store
            .conn()
            .execute(
                "UPDATE library_meta SET value = ?1 WHERE key = 'undo_cursor'",
                [&seq.to_string()],
            )
            .unwrap();
    }
    assert!(
        undo_managed(&escape_lib, None, true).is_err(),
        "pending undo_log FsMove escaping library roots must fail closed"
    );
    assert!(outside_src.exists());
    assert!(!outside_dst.exists());
}

#[test]
fn truncated_and_corrupted_vec_index_wal_self_healing_across_restarts() {
    let tmp = TempDirGuard::new("vec_wal_heal");
    let dim = 32usize;

    let make_vec = |seed: u64| -> Vec<f32> {
        let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1);
        (0..dim)
            .map(|_| {
                s ^= s >> 12;
                s ^= s << 25;
                s ^= s >> 27;
                ((s.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32 / ((1u32 << 24) as f32))
                    * 2.0
                    - 1.0
            })
            .collect()
    };

    for (scenario, corrupt_tail) in [
        ("truncated_vwl2", b"VWL2\x77\x00\x00\x00\x01\x02\x03".as_slice()),
        ("truncated_vwd1", b"VWD1\x05\x00\x00".as_slice()),
        ("corrupt_crc_vwl2", &vec![b'V'; 96][..]),
    ] {
        let dir = tmp.path().join(format!("vec_{scenario}"));
        {
            let mut idx = VecIndex::open(&dir, dim).unwrap();
            // Base compacted segment: UIDs 1..=12
            let base_uids: Vec<u64> = (1..=12).collect();
            let mut base_vecs = Vec::with_capacity(12 * dim);
            for &u in &base_uids {
                base_vecs.extend(make_vec(u));
            }
            idx.upsert_batch(&base_uids, &base_vecs).unwrap();
            idx.compact().unwrap();

            // WAL segment: upsert UIDs 13..=18, then delete UID 3
            let wal_uids: Vec<u64> = (13..=18).collect();
            let mut wal_vecs = Vec::with_capacity(6 * dim);
            for &u in &wal_uids {
                wal_vecs.extend(make_vec(u));
            }
            idx.upsert_batch(&wal_uids, &wal_vecs).unwrap();
            assert_eq!(idx.remove_batch(&[3]), 1);
        }

        // Inject mid-write crash corruption at the tail of `wal.bin`
        let wal_path = dir.join("wal.bin");
        let clean_wal_len = fs::metadata(&wal_path).unwrap().len();
        {
            let mut f = OpenOptions::new().append(true).open(&wal_path).unwrap();
            f.write_all(corrupt_tail).unwrap();
            f.sync_data().unwrap();
        }
        assert!(fs::metadata(&wal_path).unwrap().len() > clean_wal_len);

        // First reopen: self-heals torn/corrupt tail AND preserves all 17 live vectors (1..=18 minus 3)
        {
            let mut idx = VecIndex::open(&dir, dim)
                .unwrap_or_else(|e| panic!("VecIndex::open failed for {scenario}: {e}"));
            assert_eq!(idx.stats().alive_count, 17, "scenario {scenario} alive count");
            assert!(idx.get_vector_f32(3).is_none(), "deleted uid 3 must stay deleted");
            assert!(idx.get_vector_f32(18).is_some(), "valid WAL uid 18 must survive");
            assert_eq!(
                fs::metadata(&wal_path).unwrap().len(),
                clean_wal_len,
                "scenario {scenario}: wal.bin must be truncated back to last valid record"
            );

            // Append 4 more vectors post-recovery WITHOUT compacting
            let post_uids = [19u64, 20, 21, 22];
            let mut post_vecs = Vec::with_capacity(4 * dim);
            for &u in &post_uids {
                post_vecs.extend(make_vec(u));
            }
            idx.upsert_batch(&post_uids, &post_vecs).unwrap();
        }

        // Second reopen: ALL 21 vectors (1..=22 minus 3) MUST survive (not shadowed by old corrupt tail!)
        {
            let idx = VecIndex::open(&dir, dim).unwrap();
            assert_eq!(
                idx.stats().alive_count,
                21,
                "scenario {scenario}: post-recovery vectors must survive next restart"
            );
            for u in [1u64, 12, 13, 18, 19, 20, 21, 22] {
                assert!(
                    idx.get_vector_f32(u).is_some(),
                    "scenario {scenario}: uid {u} missing after second reopen"
                );
            }
            assert!(idx.get_vector_f32(3).is_none());
        }
    }
}
