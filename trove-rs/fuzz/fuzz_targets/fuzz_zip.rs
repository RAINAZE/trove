#![no_main]

use libfuzzer_sys::fuzz_target;
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};
use trove_core::zip_probe::{normalize_safe_zip_path, ZipArchiveIndex};
use trove_migrate::{
    inspect_eaglepack, inspect_trovepack, is_eaglepack_file, is_trovepack_file,
};

static COUNTER: AtomicU64 = AtomicU64::new(0);

fuzz_target!(|data: &[u8]| {
    // 1. Path traversal / NUL / drive-prefix normalization fuzzing.
    if let Ok(s) = std::str::from_utf8(data) {
        if let Ok((norm, _)) = normalize_safe_zip_path(s) {
            assert!(!norm.starts_with('/'));
            assert!(!norm.contains('\0'));
            assert!(!norm.split('/').any(|seg| seg == ".."));
        }
    }

    // 2. Pure in-memory ZIP / ZIP64 central directory + bounded entry probe (`trove-core::zip_probe`).
    if let Ok(archive) = ZipArchiveIndex::from_bytes(data) {
        let _ = archive.build_archive_probe_meta(64);
        if let Some(first) = archive.entries().first() {
            let _ = archive.read_meta_entry_from_bytes(data, &first.name, 16 * 1024);
        }
    }

    // 3. File-backed `.eaglepack` / `.trovepack` ZIP64 + zip-slip + symlink parser (`trove-migrate::zip_io`).
    let id = COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = std::env::temp_dir().join(format!(
        "trove_fuzz_zip_{}_{}.zip",
        std::process::id(),
        id
    ));
    if fs::write(&tmp, data).is_ok() {
        let _ = is_eaglepack_file(&tmp);
        let _ = is_trovepack_file(&tmp);
        let _ = inspect_eaglepack(&tmp);
        let _ = inspect_trovepack(&tmp);
        let _ = fs::remove_file(&tmp);
    }
});
