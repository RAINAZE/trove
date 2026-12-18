//! P1 Network-Aware In-Place reconciliation, identity, offline shadowing, and dir-mtime polling tests.

use rusqlite::params;
use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use trove_store::inplace::{
    find_inplace_registry_entry_with_identity, inplace_net_dir_mtimes_path,
    scan_changed_dirs_mtime, NET_RECONCILE_CONCURRENCY_META_KEY,
};
use trove_store::{
    basic_file_probe, merge_or_build_xmp_xml, InPlaceOpenOptions, InPlaceRegistryDoc,
    InPlaceRegistryEntry, Store, XmpMode, XmpSidecarData, NET_PROFILE_META_KEY,
};

fn temp_dir(tag: &str) -> PathBuf {
    static SEQ: AtomicUsize = AtomicUsize::new(0);
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "trove_p1_net_inplace_{tag}_{}_{n}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn make_png_bytes(w: u32, h: u32, salt: &[u8]) -> Vec<u8> {
    let mut b = Vec::with_capacity(64 + salt.len());
    b.extend_from_slice(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]);
    b.extend_from_slice(&13u32.to_be_bytes());
    b.extend_from_slice(b"IHDR");
    b.extend_from_slice(&w.to_be_bytes());
    b.extend_from_slice(&h.to_be_bytes());
    b.extend_from_slice(&[8, 6, 0, 0, 0]);
    b.extend_from_slice(&[0u8; 4]);
    b.extend_from_slice(salt);
    b
}

fn collect_all_rel_entries(root: &Path) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    let mut stack = vec![(root.to_path_buf(), String::new())];
    while let Some((dir, rel)) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else { continue };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let r = if rel.is_empty() {
                name
            } else {
                format!("{rel}/{name}")
            };
            out.insert(r.clone());
            if e.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                stack.push((e.path(), r));
            }
        }
    }
    out
}

#[cfg(unix)]
fn set_mtime_secs(path: &Path, secs: i64) {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let c_path = CString::new(path.as_os_str().as_bytes()).unwrap();
    let tv = [
        libc::timeval {
            tv_sec: secs as libc::time_t,
            tv_usec: 0,
        },
        libc::timeval {
            tv_sec: secs as libc::time_t,
            tv_usec: 0,
        },
    ];
    let rc = unsafe { libc::utimes(c_path.as_ptr(), tv.as_ptr()) };
    assert_eq!(rc, 0, "utimes failed for {}", path.display());
}

fn set_meta(store: &Store, key: &str, value: &str) {
    store
        .conn()
        .execute(
            "INSERT INTO library_meta (key, value) VALUES (?1, ?2) \
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )
        .unwrap();
}

#[test]
fn net_profile_remount_changed_fs_dev_yields_zero_prefix_hash_and_zero_reprobes() {
    let base = temp_dir("remount");
    let root = base.join("nas_share");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&state).unwrap();

    for i in 0..8usize {
        let salt = format!("file_payload_{i:02}_{}", "x".repeat(i * 17 + 12));
        fs::write(
            root.join(format!("img_{i:02}.png")),
            make_png_bytes(64 + i as u32, 48, salt.as_bytes()),
        )
        .unwrap();
    }

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state, &InPlaceOpenOptions::default()).unwrap();
    let r0 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r0.added, 8);
    assert_eq!(r0.probed_files, 8);

    // Enable network profile test seam + bounded concurrency override.
    set_meta(&store, NET_PROFILE_META_KEY, "on");
    set_meta(&store, NET_RECONCILE_CONCURRENCY_META_KEY, "4");

    // Simulate SMB remount: every file's fs_dev AND synthetic fs_ino change,
    // plus SMB 1.5s timestamp rounding drift (<= 2s tolerance).
    store
        .conn()
        .execute(
            "UPDATE assets SET fs_dev = COALESCE(fs_dev, 1) + 77777, \
                               fs_ino = COALESCE(fs_ino, 1) + 55555, \
                               file_mtime_ns = file_mtime_ns - 1500000000",
            [],
        )
        .unwrap();

    let probe_calls = Arc::new(AtomicUsize::new(0));
    let probe_calls_c = Arc::clone(&probe_calls);
    let r1 = store
        .reconcile_paths_with_probe(&[], true, move |p, ext, is_pkg| {
            probe_calls_c.fetch_add(1, Ordering::Relaxed);
            basic_file_probe(p, ext, is_pkg)
        })
        .unwrap();

    assert!(!r1.offline);
    assert_eq!(r1.scanned, 8);
    assert_eq!(r1.unchanged, 8, "all files must be stat-only unchanged: {r1:?}");
    assert_eq!(r1.updated, 0);
    assert_eq!(r1.added, 0);
    assert_eq!(r1.missing, 0);
    assert_eq!(
        r1.prefix_hash_reads, 0,
        "remount with unchanged files must perform 0 prefix-hash reads: {r1:?}"
    );
    assert_eq!(
        r1.probed_files, 0,
        "remount with unchanged files must perform 0 re-probes: {r1:?}"
    );
    assert_eq!(probe_calls.load(Ordering::Relaxed), 0);
    assert!(r1.touched_ids.is_empty());

    // Now actually modify 1 file's size -> ONLY that 1 file should be re-probed & updated.
    fs::write(
        root.join("img_03.png"),
        make_png_bytes(128, 96, b"modified_much_longer_payload_bytes_for_img_03"),
    )
    .unwrap();
    let probe_calls2 = Arc::new(AtomicUsize::new(0));
    let probe_calls2_c = Arc::clone(&probe_calls2);
    let r2 = store
        .reconcile_paths_with_probe(&[], true, move |p, ext, is_pkg| {
            probe_calls2_c.fetch_add(1, Ordering::Relaxed);
            basic_file_probe(p, ext, is_pkg)
        })
        .unwrap();

    assert_eq!(r2.unchanged, 7);
    assert_eq!(r2.updated, 1);
    assert_eq!(r2.probed_files, 1);
    assert_eq!(probe_calls2.load(Ordering::Relaxed), 1);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn net_profile_l2_relink_hashes_only_size_matching_candidates() {
    let base = temp_dir("l2_relink");
    let root = base.join("nas_share");
    let state = base.join("state");
    fs::create_dir_all(root.join("relocated")).unwrap();
    fs::create_dir_all(&state).unwrap();

    // 6 initial files with distinct sizes (indexed locally so content_prefix_sha1 is stored).
    for i in 0..6usize {
        let salt = vec![b'a' + i as u8; 100 + i * 37];
        fs::write(
            root.join(format!("orig_{i}.png")),
            make_png_bytes(80, 60, &salt),
        )
        .unwrap();
    }

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state, &InPlaceOpenOptions::default()).unwrap();
    let r0 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r0.added, 6);

    let orig2_id: String = store
        .conn()
        .query_row(
            "SELECT id FROM assets WHERE rel_path = 'orig_2.png'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    store
        .conn()
        .execute(
            "UPDATE assets SET star = 5, annotation = 'keep-me-across-nas-move' WHERE id = ?1",
            params![orig2_id],
        )
        .unwrap();

    // Switch to network profile + simulate SMB remount changing fs_dev & fs_ino for all rows.
    set_meta(&store, NET_PROFILE_META_KEY, "on");
    set_meta(&store, NET_RECONCILE_CONCURRENCY_META_KEY, "6");
    store
        .conn()
        .execute(
            "UPDATE assets SET fs_dev = COALESCE(fs_dev, 1) + 99999, \
                               fs_ino = COALESCE(fs_ino, 1) + 88888",
            [],
        )
        .unwrap();

    // Relocate orig_2.png -> relocated/moved_2.png (breaks L1 because fs_dev/fs_ino changed!).
    let orig2_bytes = fs::read(root.join("orig_2.png")).unwrap();
    fs::remove_file(root.join("orig_2.png")).unwrap();
    fs::write(root.join("relocated/moved_2.png"), &orig2_bytes).unwrap();

    // Add 4 brand-new files with distinct sizes NOT matching orig_2.png (so Step 6 runs in parallel
    // inside the bounded local rayon pool, yet skips hashing all 4 non-matching files!).
    for j in 0..4usize {
        let salt = vec![b'M' + j as u8; 900 + j * 113];
        fs::write(
            root.join(format!("brand_new_{j}.png")),
            make_png_bytes(100, 100, &salt),
        )
        .unwrap();
    }

    let probe_calls = Arc::new(AtomicUsize::new(0));
    let probe_calls_c = Arc::clone(&probe_calls);
    let r1 = store
        .reconcile_paths_with_probe(&[], true, move |p, ext, is_pkg| {
            probe_calls_c.fetch_add(1, Ordering::Relaxed);
            basic_file_probe(p, ext, is_pkg)
        })
        .unwrap();

    assert_eq!(r1.unchanged, 5, "5 untouched files must stay unchanged: {r1:?}");
    assert_eq!(r1.moved, 1, "orig_2.png must be moved via L2 relink: {r1:?}");
    assert_eq!(r1.relinked, 1, "orig_2.png must be L2-relinked: {r1:?}");
    assert_eq!(r1.added, 4, "4 brand new files added: {r1:?}");
    assert_eq!(r1.missing, 0);
    assert_eq!(
        r1.prefix_hash_reads, 1,
        "only the 1 file matching missing candidate's size should be 8 KiB hashed: {r1:?}"
    );
    assert_eq!(
        r1.probed_files, 4,
        "only the 4 truly new files should be probed (0 for unchanged & L2 relink): {r1:?}"
    );
    assert_eq!(probe_calls.load(Ordering::Relaxed), 4);

    // Verify metadata and ID survived L2 relink intact.
    let (rel_after, star_after, ann_after, missing_after): (String, i64, String, i64) = store
        .conn()
        .query_row(
            "SELECT rel_path, star, annotation, is_missing FROM assets WHERE id = ?1",
            params![orig2_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(rel_after, "relocated/moved_2.png");
    assert_eq!(star_after, 5);
    assert_eq!(ann_after, "keep-me-across-nas-move");
    assert_eq!(missing_after, 0);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn net_profile_xmp_walk_cache_avoids_per_file_stat_rtts() {
    let base = temp_dir("xmp_walk_cache");
    let root = base.join("nas_xmp");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&state).unwrap();

    // 20 PNGs (>= 16 so parallel unchanged_for_xmp branch executes inside local net pool), 2 with XMP sidecars.
    for i in 0..20usize {
        let img = root.join(format!("shot_{i:02}.png"));
        fs::write(&img, make_png_bytes(32, 32, format!("shot_{i}").as_bytes())).unwrap();
    }
    let xmp0 = root.join("shot_00.xmp");
    let xmp1 = root.join("shot_01.png.xmp");
    fs::write(
        &xmp0,
        merge_or_build_xmp_xml(
            None,
            &XmpSidecarData {
                rating: Some(3),
                subjects: vec!["landscape".to_string()],
                has_subjects_block: true,
                ..Default::default()
            },
        ),
    )
    .unwrap();
    fs::write(
        &xmp1,
        merge_or_build_xmp_xml(
            None,
            &XmpSidecarData {
                rating: Some(4),
                subjects: vec!["portrait".to_string()],
                has_subjects_block: true,
                ..Default::default()
            },
        ),
    )
    .unwrap();

    // Backdate XMP mtimes past the 2s racy-mtime window so unchanged sidecars skip re-parsing cleanly.
    #[cfg(unix)]
    {
        set_mtime_secs(&xmp0, 1_700_000_000);
        set_mtime_secs(&xmp1, 1_700_000_000);
    }

    let mut store = Store::open_inplace_in_state_dir(
        &root,
        &state,
        &InPlaceOpenOptions {
            xmp_mode: Some("read".to_string()),
            ..Default::default()
        },
    )
    .unwrap();
    store.set_xmp_mode(XmpMode::Read).unwrap();
    set_meta(&store, NET_PROFILE_META_KEY, "on");

    let r0 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r0.added, 20);
    assert_eq!(
        r0.xmp_stat_calls, 0,
        "network full scan must resolve XMP sidecars from walk cache with 0 stat RTTs: {r0:?}"
    );

    let star0: i64 = store
        .conn()
        .query_row("SELECT star FROM assets WHERE rel_path = 'shot_00.png'", [], |r| r.get(0))
        .unwrap();
    let star1: i64 = store
        .conn()
        .query_row("SELECT star FROM assets WHERE rel_path = 'shot_01.png'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(star0, 3);
    assert_eq!(star1, 4);

    // Remount (fs_dev changed) + full scan with XMP read enabled: 0 stat RTTs, 0 probes, 0 updates!
    store
        .conn()
        .execute("UPDATE assets SET fs_dev = COALESCE(fs_dev, 1) + 42424", [])
        .unwrap();
    let r1 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r1.unchanged, 20);
    assert_eq!(r1.updated, 0);
    assert_eq!(r1.prefix_hash_reads, 0);
    assert_eq!(r1.probed_files, 0);
    assert_eq!(
        r1.xmp_stat_calls, 0,
        "unchanged XMP scan on network volume must incur 0 per-file stat RTTs: {r1:?}"
    );

    // Edit shot_00.xmp with newer mtime -> picked up from walk cache with 0 per-file stat RTTs!
    fs::write(
        &xmp0,
        merge_or_build_xmp_xml(
            None,
            &XmpSidecarData {
                rating: Some(5),
                subjects: vec!["landscape".to_string(), "hero".to_string()],
                has_subjects_block: true,
                ..Default::default()
            },
        ),
    )
    .unwrap();
    #[cfg(unix)]
    set_mtime_secs(&xmp0, 1_700_000_120);

    let r2 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r2.xmp_stat_calls, 0);
    assert_eq!(r2.updated, 1);
    let star0_after: i64 = store
        .conn()
        .query_row("SELECT star FROM assets WHERE rel_path = 'shot_00.png'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(star0_after, 5);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn offline_mountpoint_shadowing_guard_protects_netvol_from_non_empty_local_dir() {
    let base = temp_dir("shadow_guard");
    let root = base.join("Volumes_NAS");
    let state = base.join("state");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&state).unwrap();

    for i in 0..3usize {
        fs::write(
            root.join(format!("nas_asset_{i}.png")),
            make_png_bytes(40, 40, format!("nas_{i}").as_bytes()),
        )
        .unwrap();
    }

    let mut store =
        Store::open_inplace_in_state_dir(&root, &state, &InPlaceOpenOptions::default()).unwrap();
    let r0 = store.reconcile_paths(&[], true).unwrap();
    assert_eq!(r0.added, 3);

    // Mark the stored root identity as a `netvol:*` network volume.
    store
        .conn()
        .execute(
            "UPDATE in_place_roots SET volume_uuid = 'netvol:smbfs:0123456789abcdef'",
            [],
        )
        .unwrap();

    // Simulate SMB unmount leaving behind a NON-EMPTY local shadow directory at the mount path!
    for i in 0..3usize {
        fs::remove_file(root.join(format!("nas_asset_{i}.png"))).unwrap();
    }
    fs::write(root.join("local_shadow_decoy.png"), make_png_bytes(16, 16, b"decoy")).unwrap();

    // Polling must refuse and treat as offline without writing net_dir_mtimes.json.
    let poll = store.scan_network_changes().unwrap();
    assert!(poll.offline, "shadowed netvol mountpoint must poll as offline: {poll:?}");
    let cache_path = inplace_net_dir_mtimes_path(&state, store.library_id());
    assert!(
        !cache_path.exists(),
        "offline shadow guard must not write net_dir_mtimes.json"
    );

    // Reconcile must immediately treat as offline and NEVER mark any asset missing or ingest decoy!
    let r1 = store.reconcile_paths(&[], true).unwrap();
    assert!(r1.offline, "shadowed netvol mountpoint must reconcile as offline: {r1:?}");
    assert!(store.is_offline());
    assert_eq!(r1.missing, 0);
    assert_eq!(r1.added, 0);

    let (total_active, missing_cnt, decoy_cnt): (i64, i64, i64) = store
        .conn()
        .query_row(
            "SELECT COUNT(*), SUM(CASE WHEN is_missing != 0 THEN 1 ELSE 0 END), \
                    SUM(CASE WHEN rel_path = 'local_shadow_decoy.png' THEN 1 ELSE 0 END) \
             FROM assets WHERE is_deleted = 0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(total_active, 3, "all 3 NAS assets must remain intact");
    assert_eq!(missing_cnt, 0, "0 NAS assets may be marked missing when shadowed");
    assert_eq!(decoy_cnt, 0, "local decoy file must never be ingested");

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn registry_reconnect_via_netvol_identity_and_mount_subpath_priority_1b() {
    let doc = InPlaceRegistryDoc {
        version: 1,
        roots: vec![
            InPlaceRegistryEntry {
                library_id: "lib_photos".to_string(),
                name: Some("NAS Photos".to_string()),
                abs_path: "/Volumes/NAS/Design/Photos".to_string(),
                norm_path: "/Volumes/NAS/Design/Photos".to_string(),
                volume_uuid: Some("netvol:smbfs:deadbeef01234567".to_string()),
                mount_subpath: Some("Design/Photos".to_string()),
                root_dev: Some(100),
                root_ino: Some(1001),
                ignore_globs: Vec::new(),
                xmp_mode: Some("off".to_string()),
                created_at_ms: 1,
                updated_at_ms: 1,
            },
            InPlaceRegistryEntry {
                library_id: "lib_videos".to_string(),
                name: Some("NAS Videos".to_string()),
                abs_path: "/Volumes/NAS/Design/Videos".to_string(),
                norm_path: "/Volumes/NAS/Design/Videos".to_string(),
                volume_uuid: Some("netvol:smbfs:deadbeef01234567".to_string()),
                mount_subpath: Some("Design/Videos".to_string()),
                root_dev: Some(100),
                root_ino: Some(2002),
                ignore_globs: Vec::new(),
                xmp_mode: Some("off".to_string()),
                created_at_ms: 1,
                updated_at_ms: 1,
            },
        ],
    };

    // Remount shifted mountpoint `/Volumes/NAS` -> `/Volumes/NAS-1`, changed `root_dev` (100 -> 300),
    // AND reassigned synthetic `root_ino` (even colliding with Videos' old inode 2002!).
    // Priority 1b must still reconnect cleanly to `lib_photos` via (netvol identity, mount_subpath)!
    let remounted_path = Path::new("/Volumes/NAS-1/Design/Photos");
    let matched = find_inplace_registry_entry_with_identity(
        &doc,
        remounted_path,
        Some("netvol:smbfs:deadbeef01234567"),
        Some("Design/Photos"),
        Some(300),
        Some(2002),
    )
    .expect("must reconnect via Priority 1b (netvol, mount_subpath)");
    assert_eq!(matched.library_id, "lib_photos");

    // Different mount_subpath on the same netvol must NOT falsely match lib_photos or lib_videos.
    let unrelated = find_inplace_registry_entry_with_identity(
        &doc,
        Path::new("/Volumes/NAS-1/Design/Archive"),
        Some("netvol:smbfs:deadbeef01234567"),
        Some("Design/Archive"),
        Some(300),
        Some(1001),
    );
    assert!(
        unrelated.is_none(),
        "synthetic inode reuse on a different mount_subpath must not mis-match"
    );

    // Backward-compatible deserialization of legacy registry JSON lacking `mount_subpath`.
    let legacy_json = r#"{
        "version": 1,
        "roots": [{
            "library_id": "lib_legacy",
            "abs_path": "/tmp/legacy",
            "norm_path": "/tmp/legacy",
            "volume_uuid": "11111111-2222-3333-4444-555555555555",
            "root_dev": 1,
            "root_ino": 2
        }]
    }"#;
    let parsed: InPlaceRegistryDoc = serde_json::from_str(legacy_json).unwrap();
    assert_eq!(parsed.roots.len(), 1);
    assert_eq!(parsed.roots[0].mount_subpath, None);
}

#[test]
fn scan_changed_dirs_mtime_and_store_scan_network_changes_zero_pollution() {
    let base = temp_dir("dir_mtime_poll");
    let root = base.join("nas_root");
    let state = base.join("state");
    fs::create_dir_all(root.join("alpha")).unwrap();
    fs::create_dir_all(root.join("beta/deep")).unwrap();
    fs::create_dir_all(root.join(".git")).unwrap();
    fs::write(root.join("top.png"), make_png_bytes(20, 20, b"top")).unwrap();
    fs::write(root.join("alpha/a.png"), make_png_bytes(20, 20, b"a")).unwrap();
    fs::write(root.join("beta/deep/d.png"), make_png_bytes(20, 20, b"d")).unwrap();

    // Freeze initial directory mtimes to a known baseline so subsequent changes are deterministic.
    #[cfg(unix)]
    {
        set_mtime_secs(&root.join("beta/deep"), 1_700_000_000);
        set_mtime_secs(&root.join("beta"), 1_700_000_000);
        set_mtime_secs(&root.join("alpha"), 1_700_000_000);
        set_mtime_secs(&root, 1_700_000_000);
    }

    let before_root_entries = collect_all_rel_entries(&root);

    // 1. Direct free-function test (`scan_changed_dirs_mtime`).
    let first = scan_changed_dirs_mtime(&root, &state, "lib_direct", &[]).unwrap();
    assert!(!first.offline);
    assert!(first.full_scan, "first poll without snapshot must request full_scan");
    assert!(first.changed_paths.is_empty());
    assert_eq!(first.scanned_dirs, 4, "root + alpha + beta + beta/deep (.git ignored)");
    assert!(inplace_net_dir_mtimes_path(&state, "lib_direct").is_file());
    assert_eq!(
        collect_all_rel_entries(&root),
        before_root_entries,
        "100% zero pollution inside user root"
    );

    // 2nd poll with no changes -> empty diff, full_scan = false.
    let second = scan_changed_dirs_mtime(&root, &state, "lib_direct", &[]).unwrap();
    assert!(!second.offline);
    assert!(!second.full_scan);
    assert!(second.changed_paths.is_empty());
    assert_eq!(second.scanned_dirs, 4);

    // 2. End-to-end Store::scan_network_changes -> Store::reconcile_paths loop.
    let mut store =
        Store::open_inplace_in_state_dir(&root, &state, &InPlaceOpenOptions::default()).unwrap();
    set_meta(&store, NET_PROFILE_META_KEY, "on");

    let s1 = store.scan_network_changes().unwrap();
    assert!(s1.full_scan);
    assert!(!s1.offline);
    assert_eq!(s1.scanned_dirs, 4);
    let rep1 = store.reconcile_paths(&s1.changed_paths, s1.full_scan).unwrap();
    assert_eq!(rep1.added, 3);

    // Modify ONLY `beta/deep` by adding a new file + advancing its mtime.
    fs::write(root.join("beta/deep/new_in_deep.png"), make_png_bytes(30, 30, b"newdeep")).unwrap();
    #[cfg(unix)]
    set_mtime_secs(&root.join("beta/deep"), 1_700_000_100);

    let s2 = store.scan_network_changes().unwrap();
    assert!(!s2.full_scan);
    assert!(!s2.offline);
    assert_eq!(s2.changed_paths.len(), 1, "only beta/deep changed: {s2:?}");
    assert!(
        s2.changed_paths[0].ends_with("beta/deep"),
        "expected absolute path ending in beta/deep, got {:?}",
        s2.changed_paths
    );

    let rep2 = store.reconcile_paths(&s2.changed_paths, s2.full_scan).unwrap();
    assert_eq!(rep2.added, 1);
    assert_eq!(rep2.missing, 0);

    // Delete top-level `top.png` and advance root dir mtime -> incremental poll catches top-level delete!
    fs::remove_file(root.join("top.png")).unwrap();
    #[cfg(unix)]
    set_mtime_secs(&root, 1_700_000_200);

    let s3 = store.scan_network_changes().unwrap();
    assert!(!s3.full_scan);
    assert_eq!(s3.changed_paths.len(), 1, "only root dir changed: {s3:?}");
    let rep3 = store.reconcile_paths(&s3.changed_paths, s3.full_scan).unwrap();
    assert_eq!(rep3.missing, 1, "top-level delete must be caught by incremental net poll: {rep3:?}");

    // Verify zero Trove private files were written inside `root`.
    for rel in collect_all_rel_entries(&root) {
        assert!(!rel.contains("net_dir_mtimes") && !rel.contains("catalog.sqlite"), "polluted: {rel}");
    }

    // Unreadable / offline root must return offline=true and preserve net_dir_mtimes.json.
    let cache_before = fs::read(inplace_net_dir_mtimes_path(&state, "lib_direct")).unwrap();
    let missing_root = base.join("does_not_exist");
    let offline_rep = scan_changed_dirs_mtime(&missing_root, &state, "lib_direct", &[]).unwrap();
    assert!(offline_rep.offline);
    assert!(!offline_rep.full_scan);
    assert_eq!(
        fs::read(inplace_net_dir_mtimes_path(&state, "lib_direct")).unwrap(),
        cache_before,
        "offline poll must not overwrite cached net_dir_mtimes.json"
    );

    let _ = fs::remove_dir_all(&base);
}
