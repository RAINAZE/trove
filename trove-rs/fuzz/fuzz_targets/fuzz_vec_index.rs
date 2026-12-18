#![no_main]

use libfuzzer_sys::fuzz_target;
use std::collections::HashSet;
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};
use trove_core::vec_index::{VecIndex, VecSearchOptions, VecSearchV2Options};

static COUNTER: AtomicU64 = AtomicU64::new(0);

fuzz_target!(|data: &[u8]| {
    if data.len() < 8 {
        return;
    }
    let dims = [4usize, 8, 16, 64];
    let dim = dims[(data[0] as usize) % dims.len()];
    let mode = data[1] % 4;
    let payload = &data[2..];

    let id = COUNTER.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "trove_fuzz_vec_{}_{}",
        std::process::id(),
        id
    ));
    let _ = fs::remove_dir_all(&dir);
    if fs::create_dir_all(&dir).is_err() {
        return;
    }

    match mode {
        0 => {
            let _ = fs::write(dir.join("header.bin"), payload);
        }
        1 => {
            if let Ok(mut idx) = VecIndex::open(&dir, dim) {
                let v = vec![0.5f32; dim];
                let _ = idx.upsert_batch(&[1], &v);
            }
            let _ = fs::write(dir.join("wal.bin"), payload);
        }
        2 => {
            let _ = fs::write(dir.join("ivf.bin"), payload);
            let _ = fs::write(dir.join("vault_excl.bin"), payload);
        }
        _ => {
            let mid = payload.len() / 2;
            let _ = fs::write(dir.join("header.bin"), &payload[..mid]);
            let _ = fs::write(dir.join("wal.bin"), &payload[mid..]);
        }
    }

    if let Ok(mut idx) = VecIndex::open(&dir, dim) {
        let mut q = vec![0.0f32; dim];
        for (i, slot) in q.iter_mut().enumerate() {
            let b = payload.get(i).copied().unwrap_or(1);
            *slot = (b as f32 / 127.5) - 1.0;
        }
        let mut excl = HashSet::new();
        excl.insert(999_999u64);
        let opts = VecSearchV2Options {
            base: VecSearchOptions {
                top_k: 8,
                coarse_k: 32,
                ..Default::default()
            },
            exclude_uids: Some(&excl),
            ..Default::default()
        };
        if let Ok(hits) = idx.search_v2(&q, &opts) {
            assert!(hits.iter().all(|h| !excl.contains(&h.item_uid)));
        }
        let _ = idx.stats();
        let _ = idx.compact();
    }

    let _ = fs::remove_dir_all(&dir);
});
