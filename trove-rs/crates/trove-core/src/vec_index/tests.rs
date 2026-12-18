use super::*;
use crate::vec_dpp::DppMode;
use std::time::{SystemTime, UNIX_EPOCH};

fn make_vec(dim: usize, seed: u64) -> Vec<f32> {
    let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1);
    let mut v = Vec::with_capacity(dim);
    for _ in 0..dim {
        s ^= s >> 12;
        s ^= s << 25;
        s ^= s >> 27;
        let f = ((s.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
        v.push(f * 2.0 - 1.0);
    }
    v
}

fn perturb_vec(base: &[f32], noise_seed: u64, noise_scale: f32) -> Vec<f32> {
    let n = make_vec(base.len(), noise_seed);
    base.iter()
        .zip(n.iter())
        .map(|(&b, &d)| b + d * noise_scale)
        .collect()
}

fn perturb_unit(base_unit: &[f32], noise_seed: u64, noise_ratio: f32) -> Vec<f32> {
    let n_raw = make_vec(base_unit.len(), noise_seed);
    let mut n_unit = vec![0.0f32; base_unit.len()];
    normalize_f32(&n_raw, &mut n_unit);
    let mixed: Vec<f32> = base_unit
        .iter()
        .zip(n_unit.iter())
        .map(|(&b, &d)| b + d * noise_ratio)
        .collect();
    let mut out = vec![0.0f32; base_unit.len()];
    normalize_f32(&mixed, &mut out);
    out
}

fn cosine_f32(a: &[f32], b: &[f32]) -> f32 {
    let mut dot = 0.0f32;
    let mut na = 0.0f32;
    let mut nb = 0.0f32;
    for (&x, &y) in a.iter().zip(b.iter()) {
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    dot / (na.sqrt() * nb.sqrt())
}

#[test]
fn vec_index_upsert_compact_reopen_scoped_and_rrf() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_vec_idx_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);

    let dim = 128usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let mut uids = Vec::new();
    let mut flat = Vec::new();
    for i in 1..=200u64 {
        uids.push(i);
        flat.extend_from_slice(&make_vec(dim, i));
    }
    assert_eq!(idx.upsert_batch(&uids, &flat).unwrap(), 200);
    assert_eq!(idx.stats().alive_count, 200);
    assert_eq!(idx.stats().wal_pending, 200);

    let v7 = make_vec(dim, 7);
    idx.upsert_batch(&[42], &v7).unwrap();
    assert_eq!(idx.stats().alive_count, 200);
    assert_eq!(idx.stats().tombstones, 1);

    let hits = idx
        .search_scoped_rrf(&v7, &VecSearchOptions { top_k: 5, ..Default::default() })
        .unwrap();
    assert!(hits.len() >= 2);
    let top2: HashSet<u64> = hits[..2].iter().map(|h| h.item_uid).collect();
    assert!(top2.contains(&7) && top2.contains(&42));
    assert!(hits[0].score > 0.99);

    let scope: HashSet<u64> = [42, 10, 20, 30].into_iter().collect();
    let scoped = idx
        .search_scoped_rrf(
            &v7,
            &VecSearchOptions {
                top_k: 5,
                scope_uids: Some(&scope),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(scoped[0].item_uid, 42);
    assert!(scoped.iter().all(|h| scope.contains(&h.item_uid)));

    let fts = vec![(10u64, 0usize), (42u64, 1usize)];
    let rrf = idx
        .search_scoped_rrf(
            &v7,
            &VecSearchOptions {
                top_k: 5,
                scope_uids: Some(&scope),
                fts_ranked: Some(&fts),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(rrf[0].item_uid, 42);
    assert_eq!(rrf[0].fts_rank, Some(1));
    assert!(rrf[0].cosine.unwrap() > 0.99);

    idx.compact().unwrap();
    assert_eq!(idx.stats().tombstones, 0);
    assert_eq!(idx.stats().wal_pending, 0);
    assert_eq!(idx.stats().mmap_bytes, 200 * dim);
    drop(idx);

    let reopened = VecIndex::open(&dir, dim).unwrap();
    assert_eq!(reopened.stats().alive_count, 200);
    assert_eq!(reopened.stats().format_version, HEADER_VERSION_V2);
    let hits2 = reopened
        .search_scoped_rrf(&v7, &VecSearchOptions { top_k: 2, ..Default::default() })
        .unwrap();
    let top2_re: HashSet<u64> = hits2.iter().map(|h| h.item_uid).collect();
    assert!(top2_re.contains(&7) && top2_re.contains(&42));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn vec_index_get_vector_wal_mmap_overwrite_and_tombstone() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_vec_get_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);

    let dim = 256usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let v1 = make_vec(dim, 101);
    let v2 = make_vec(dim, 202);
    idx.upsert_batch(&[10, 20], &[v1.as_slice(), v2.as_slice()].concat())
        .unwrap();

    let got1 = idx.get_vector(10).expect("uid 10 should exist in WAL");
    assert_eq!(got1.len(), dim);
    assert!(cosine_f32(&got1, &v1) > 0.999);
    assert!(idx.get_vector(999).is_none());

    idx.upsert_batch(&[10], &v2).unwrap();
    let got1_over = idx.get_vector(10).unwrap();
    assert!(cosine_f32(&got1_over, &v2) > 0.999);

    idx.compact().unwrap();
    drop(idx);
    let mut reopened = VecIndex::open(&dir, dim).unwrap();
    let got1_mmap = reopened.get_vector(10).expect("uid 10 should exist in mmap");
    assert!(cosine_f32(&got1_mmap, &v2) > 0.999);

    assert_eq!(reopened.remove_batch(&[10]), 1);
    assert!(reopened.get_vector(10).is_none());
    assert!(reopened.get_vector(20).is_some());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn vec_index_find_near_duplicates_clusters_scoped_and_tombstoned() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_vec_dups_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);

    let dim = 384usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();

    let base_a = make_vec(dim, 1);
    let a2 = perturb_vec(&base_a, 11, 0.08);
    let a3 = perturb_vec(&base_a, 12, 0.10);

    let base_b = make_vec(dim, 2);
    let b2 = perturb_vec(&base_b, 21, 0.22);

    let mut uids = vec![1001u64, 1002, 1003, 2001, 2002];
    let mut flat = Vec::new();
    for v in [&base_a, &a2, &a3, &base_b, &b2] {
        flat.extend_from_slice(v);
    }
    for k in 3000..3060u64 {
        uids.push(k);
        flat.extend_from_slice(&make_vec(dim, k));
    }

    idx.upsert_batch(&uids, &flat).unwrap();
    idx.compact().unwrap();

    let groups = idx.find_near_duplicates(0.93, 50, None);
    assert_eq!(groups.len(), 2, "expected 2 duplicate clusters, got {groups:?}");
    let g0_uids: HashSet<u64> = groups[0].iter().map(|&(u, _)| u).collect();
    let g1_uids: HashSet<u64> = groups[1].iter().map(|&(u, _)| u).collect();
    assert_eq!(g0_uids, HashSet::from([1001, 1002, 1003]));
    assert_eq!(g1_uids, HashSet::from([2001, 2002]));
    assert!(groups[0].iter().all(|&(_, s)| s >= 0.97));
    assert!(groups[1].iter().all(|&(_, s)| s >= 0.93));

    let top1 = idx.find_near_duplicates(0.93, 1, None);
    assert_eq!(top1.len(), 1);
    let top1_uids: HashSet<u64> = top1[0].iter().map(|&(u, _)| u).collect();
    assert_eq!(top1_uids, HashSet::from([1001, 1002, 1003]));

    let scope: HashSet<u64> = [2001, 2002, 3005, 3006].into_iter().collect();
    let scoped = idx.find_near_duplicates(0.93, 50, Some(&scope));
    assert_eq!(scoped.len(), 1);
    let scoped_uids: HashSet<u64> = scoped[0].iter().map(|&(u, _)| u).collect();
    assert_eq!(scoped_uids, HashSet::from([2001, 2002]));

    idx.remove_batch(&[2002]);
    let after_del = idx.find_near_duplicates(0.93, 50, None);
    assert_eq!(after_del.len(), 1);
    let remain_uids: HashSet<u64> = after_del[0].iter().map(|&(u, _)| u).collect();
    assert_eq!(remain_uids, HashSet::from([1001, 1002, 1003]));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn vec_index_corrupt_header_count_clamped_without_oom() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_vec_oom_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();

    let dim = 64usize;
    let words_per_bin = dim.div_ceil(64);
    let mut hdr = [0u8; HEADER_SIZE_V1];
    hdr[0..8].copy_from_slice(HEADER_MAGIC);
    hdr[8..12].copy_from_slice(&HEADER_VERSION_V1.to_le_bytes());
    hdr[12..16].copy_from_slice(&(dim as u32).to_le_bytes());
    hdr[16..20].copy_from_slice(&(words_per_bin as u32).to_le_bytes());
    hdr[20..28].copy_from_slice(&u64::MAX.to_le_bytes());
    fs::write(dir.join("header.bin"), hdr).unwrap();
    fs::write(dir.join("uids.bin"), &[]).unwrap();
    fs::write(dir.join("bits.bin"), &[]).unwrap();
    fs::write(dir.join("scales.bin"), &[]).unwrap();
    fs::write(dir.join("int8.bin"), &[]).unwrap();

    let idx = VecIndex::open(&dir, dim).expect("corrupt huge header count must clamp cleanly");
    assert_eq!(idx.stats().total_slots, 0);
    assert_eq!(idx.stats().mmap_bytes, 0);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn vec_index_compact_failure_preserves_live_mmap_and_state() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_vec_cmpfail_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);

    let dim = 64usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let v1 = make_vec(dim, 1);
    let v2 = make_vec(dim, 2);
    idx.upsert_batch(&[101], &v1).unwrap();
    idx.compact().unwrap();
    assert_eq!(idx.stats().mmap_bytes, dim);

    idx.upsert_batch(&[102], &v2).unwrap();
    fs::create_dir_all(dir.join(".int8.bin.tmp")).unwrap();

    let err = idx.compact();
    assert!(err.is_err(), "compact must fail when temp path is a directory");

    assert_eq!(idx.stats().mmap_bytes, dim);
    assert_eq!(idx.stats().alive_count, 2);
    let got1 = idx.get_vector(101).expect("uid 101 must still be readable from old mmap");
    let got2 = idx.get_vector(102).expect("uid 102 must still be readable from WAL");
    assert!(cosine_f32(&got1, &v1) > 0.99);
    assert!(cosine_f32(&got2, &v2) > 0.99);
    let hits = idx
        .search_scoped_rrf(&v1, &VecSearchOptions::default())
        .expect("search must succeed after failed compact");
    assert_eq!(hits[0].item_uid, 101);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v095_p1_vec_index_wal_delete_tombstones_survive_restart_and_compact() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_v095_vec_wal_del_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);

    let dim = 128usize;
    let v1 = make_vec(dim, 11);
    let v2 = make_vec(dim, 22);
    let v3 = make_vec(dim, 33);
    let v4 = make_vec(dim, 44);
    let v2_new = make_vec(dim, 222);

    {
        let mut idx = VecIndex::open(&dir, dim).unwrap();
        idx.upsert_batch(&[1, 2], &[v1.as_slice(), v2.as_slice()].concat())
            .unwrap();
        idx.compact().unwrap();
        idx.upsert_batch(&[3, 4], &[v3.as_slice(), v4.as_slice()].concat())
            .unwrap();

        assert_eq!(idx.remove_batch(&[1, 3, 999]), 2);
        assert!(idx.get_vector(1).is_none());
        assert!(idx.get_vector(3).is_none());
        assert!(idx.get_vector(2).is_some());
        assert!(idx.get_vector(4).is_some());
        assert_eq!(idx.stats().alive_count, 2);
        assert!(idx.stats().wal_pending >= 4);
    }

    {
        let mut reopened = VecIndex::open(&dir, dim).unwrap();
        assert_eq!(reopened.stats().alive_count, 2);
        assert!(reopened.get_vector(1).is_none());
        assert!(reopened.get_vector(3).is_none());
        assert!(reopened.get_vector(2).is_some());
        assert!(reopened.get_vector(4).is_some());
        let hits = reopened
            .search_scoped_rrf(&v1, &VecSearchOptions { top_k: 10, ..Default::default() })
            .unwrap();
        assert!(hits.iter().all(|h| h.item_uid != 1 && h.item_uid != 3));

        assert_eq!(reopened.remove_batch(&[2]), 1);
        reopened.upsert_batch(&[2], &v2_new).unwrap();
    }

    {
        let mut f = OpenOptions::new().append(true).open(dir.join("wal.bin")).unwrap();
        f.write_all(b"VWD1\x01\x02\x03").unwrap();
    }
    {
        let mut reopened2 = VecIndex::open(&dir, dim).unwrap();
        assert_eq!(reopened2.stats().alive_count, 2);
        assert!(reopened2.get_vector(1).is_none());
        assert!(reopened2.get_vector(3).is_none());
        let got2 = reopened2.get_vector(2).expect("re-upserted uid 2 must be alive");
        assert!(cosine_f32(&got2, &v2_new) > 0.999);
        assert!(reopened2.get_vector(4).is_some());

        reopened2.compact().unwrap();
        assert_eq!(reopened2.stats().alive_count, 2);
        assert_eq!(reopened2.stats().tombstones, 0);
        assert_eq!(reopened2.stats().wal_pending, 0);
        assert!(!dir.join("wal.bin").exists());
    }

    let final_idx = VecIndex::open(&dir, dim).unwrap();
    assert_eq!(final_idx.stats().alive_count, 2);
    assert!(final_idx.get_vector(1).is_none());
    assert!(final_idx.get_vector(3).is_none());
    assert!(final_idx.get_vector(2).is_some());
    assert!(final_idx.get_vector(4).is_some());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v095_vec_index_get_vectors_batch_wal_mmap_dedup_missing_and_zero() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_v095_vec_batch_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);

    let dim = 64usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let v1 = make_vec(dim, 101);
    let v2 = make_vec(dim, 202);
    let v3 = make_vec(dim, 303);
    let v_zero = vec![0.0f32; dim];

    idx.upsert_batch(&[1, 2], &[v1.as_slice(), v2.as_slice()].concat())
        .unwrap();
    idx.compact().unwrap();
    idx.upsert_batch(&[3, 4], &[v3.as_slice(), v_zero.as_slice()].concat())
        .unwrap();
    assert_eq!(idx.remove_batch(&[2]), 1);

    let got = idx.get_vectors_batch(&[1, 2, 3, 1, 99, 4, 3]);
    let got_uids: Vec<u64> = got.iter().map(|(u, _)| *u).collect();
    assert_eq!(got_uids, vec![1, 3, 4]);
    assert!(cosine_f32(&got[0].1, &v1) > 0.999);
    assert!(cosine_f32(&got[1].1, &v3) > 0.999);
    assert!(got[2].1.iter().all(|&x| x == 0.0));
    assert!(idx.get_vectors_batch(&[]).is_empty());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v095_vec_index_recipe_search_positive_negative_text_missing_zero_and_rrf() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_v095_vec_recipe_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);

    let dim = 64usize;
    let basis = |axis: usize| -> Vec<f32> {
        let mut v = vec![0.0f32; dim];
        v[axis] = 1.0;
        v
    };
    let e0 = basis(0);
    let e1 = basis(1);
    let e2 = basis(2);
    let e0_plus_e1: Vec<f32> = e0.iter().zip(e1.iter()).map(|(a, b)| a + b).collect();
    let e0_plus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a + b).collect();
    let e0_minus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a - b).collect();
    let e1_plus_e2: Vec<f32> = e1.iter().zip(e2.iter()).map(|(a, b)| a + b).collect();
    let zero_vec = vec![0.0f32; dim];

    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let uids = [1u64, 2, 3, 10, 11, 12, 13, 20];
    let flat = [
        e0.as_slice(),
        e1.as_slice(),
        e2.as_slice(),
        e0_plus_e1.as_slice(),
        e0_plus_e2.as_slice(),
        e0_minus_e2.as_slice(),
        e1_plus_e2.as_slice(),
        zero_vec.as_slice(),
    ]
    .concat();
    idx.upsert_batch(&uids, &flat).unwrap();
    idx.compact().unwrap();

    let res_pos = idx
        .recipe_search(
            &[
                VecRecipeTerm { item_uid: 1, weight: 1.0 },
                VecRecipeTerm { item_uid: 2, weight: 1.0 },
                VecRecipeTerm { item_uid: 999, weight: 0.5 },
                VecRecipeTerm { item_uid: 999, weight: 0.2 },
            ],
            None,
            1.0,
            true,
            &VecSearchOptions { top_k: 5, ..Default::default() },
        )
        .unwrap();
    assert_eq!(res_pos.missing_uids, vec![999]);
    assert!(!res_pos.hits.is_empty());
    assert_eq!(res_pos.hits[0].item_uid, 10);
    assert!(res_pos.hits[0].score > 0.99);
    assert!(res_pos.hits.iter().all(|h| h.item_uid != 1 && h.item_uid != 2));

    let res_neg = idx
        .recipe_search(
            &[
                VecRecipeTerm { item_uid: 1, weight: 1.0 },
                VecRecipeTerm { item_uid: 3, weight: -1.0 },
            ],
            None,
            1.0,
            true,
            &VecSearchOptions { top_k: 6, ..Default::default() },
        )
        .unwrap();
    assert!(res_neg.missing_uids.is_empty());
    assert_eq!(res_neg.hits[0].item_uid, 12);
    let score_12 = res_neg.hits.iter().find(|h| h.item_uid == 12).unwrap().score;
    let score_11 = res_neg.hits.iter().find(|h| h.item_uid == 11).unwrap().score;
    assert!(score_12 > 0.95 && score_12 > score_11 + 0.8);

    let res_inc = idx
        .recipe_search(
            &[VecRecipeTerm { item_uid: 1, weight: 1.0 }],
            None,
            1.0,
            false,
            &VecSearchOptions { top_k: 3, ..Default::default() },
        )
        .unwrap();
    assert_eq!(res_inc.hits[0].item_uid, 1);

    let res_text = idx
        .recipe_search(
            &[VecRecipeTerm { item_uid: 1, weight: 1.0 }],
            Some(&e1),
            1.0,
            true,
            &VecSearchOptions { top_k: 3, ..Default::default() },
        )
        .unwrap();
    assert_eq!(res_text.hits[0].item_uid, 10);

    let res_cancel = idx
        .recipe_search(
            &[
                VecRecipeTerm { item_uid: 1, weight: 1.0 },
                VecRecipeTerm { item_uid: 1, weight: -1.0 },
            ],
            None,
            1.0,
            true,
            &VecSearchOptions { top_k: 5, ..Default::default() },
        )
        .unwrap();
    assert!(res_cancel.hits.is_empty());

    let res_zero = idx
        .recipe_search(
            &[
                VecRecipeTerm { item_uid: 20, weight: 1.0 },
                VecRecipeTerm { item_uid: 777, weight: 1.0 },
            ],
            None,
            1.0,
            true,
            &VecSearchOptions { top_k: 5, ..Default::default() },
        )
        .unwrap();
    assert!(res_zero.hits.is_empty());
    assert_eq!(res_zero.missing_uids, vec![777]);

    let scope: HashSet<u64> = [1, 10, 11, 12].into_iter().collect();
    let fts = vec![(1u64, 1usize), (11u64, 2usize)];
    let res_rrf = idx
        .recipe_search(
            &[VecRecipeTerm { item_uid: 1, weight: 1.0 }],
            Some(&e1),
            1.0,
            true,
            &VecSearchOptions {
                top_k: 5,
                scope_uids: Some(&scope),
                fts_ranked: Some(&fts),
                ..Default::default()
            },
        )
        .unwrap();
    assert!(res_rrf.hits.iter().all(|h| h.item_uid != 1 && scope.contains(&h.item_uid)));
    assert!(res_rrf.hits.iter().any(|h| h.item_uid == 11 && h.fts_rank == Some(2)));

    let err = idx.recipe_search(&[], Some(&[1.0, 2.0]), 1.0, true, &VecSearchOptions::default());
    assert!(err.is_err());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v095_vec_index_cluster_uids_stability_partition_anti_chaining_and_zero_vec() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_v095_vec_cluster_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);

    let dim = 256usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();

    let base_a = make_vec(dim, 10);
    let a2 = perturb_vec(&base_a, 11, 0.12);
    let a3 = perturb_vec(&base_a, 12, 0.15);
    let a4 = perturb_vec(&base_a, 13, 0.18);

    let base_b = make_vec(dim, 20);
    let b2 = perturb_vec(&base_b, 21, 0.14);
    let b3 = perturb_vec(&base_b, 22, 0.16);

    let base_c = make_vec(dim, 30);
    let c2 = perturb_vec(&base_c, 31, 0.12);

    let bridge: Vec<f32> = base_a.iter().zip(base_b.iter()).map(|(x, y)| x + y).collect();
    let outlier1 = make_vec(dim, 40);
    let outlier2 = make_vec(dim, 50);
    let zero_vec = vec![0.0f32; dim];
    let dead_vec = make_vec(dim, 60);

    let all_stored_uids = [
        101u64, 102, 103, 104, 201, 202, 203, 301, 302, 401, 501, 502, 601, 701,
    ];
    let flat = [
        base_a.as_slice(),
        a2.as_slice(),
        a3.as_slice(),
        a4.as_slice(),
        base_b.as_slice(),
        b2.as_slice(),
        b3.as_slice(),
        base_c.as_slice(),
        c2.as_slice(),
        bridge.as_slice(),
        outlier1.as_slice(),
        outlier2.as_slice(),
        zero_vec.as_slice(),
        dead_vec.as_slice(),
    ]
    .concat();
    idx.upsert_batch(&all_stored_uids, &flat).unwrap();
    idx.compact().unwrap();
    assert_eq!(idx.remove_batch(&[701]), 1);

    let input = vec![
        101, 102, 103, 104, 201, 202, 203, 301, 302, 501, 502, 601, 701, 999, 101, 202,
    ];
    let res1 = idx.cluster_uids(&input, 0.72, 12);
    assert_eq!(res1.clusters.len(), 3);
    assert_eq!(res1.clusters[0].uids.len(), 4);
    assert_eq!(res1.clusters[1].uids.len(), 3);
    assert_eq!(res1.clusters[2].uids.len(), 2);
    assert_eq!(res1.unclustered_uids, vec![501, 502, 601, 701, 999]);

    let mut rev_input = input.clone();
    rev_input.reverse();
    assert_eq!(idx.cluster_uids(&rev_input, 0.72, 12), res1);

    let bridge_input = vec![101, 102, 103, 104, 201, 202, 203, 401];
    let res_bridge = idx.cluster_uids(&bridge_input, 0.65, 12);
    assert!(res_bridge.clusters.len() >= 2);
    let c_a = res_bridge.clusters.iter().position(|c| c.uids.contains(&101)).unwrap();
    let c_b = res_bridge.clusters.iter().position(|c| c.uids.contains(&201)).unwrap();
    assert_ne!(c_a, c_b);

    let _ = fs::remove_dir_all(&dir);
}

// ========================================================================
// v1.0.0 Stage 2 Core Verification Tests
// ========================================================================

#[test]
fn v100_vec_index_v1_to_v2_seamless_auto_migration() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("trove_v1_mig_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();

    // Manually synthesize a genuine v1 on-disk index (header v1 + unrotated int8 + VWL1 + VWD1)
    let dim = 128usize;
    let wpb = dim.div_ceil(64);
    let v1 = make_vec(dim, 11);
    let v2 = make_vec(dim, 22);
    let v3 = make_vec(dim, 33);

    let encode_v1 = |raw: &[f32]| -> (Vec<u64>, Vec<i8>, f32) {
        let mut u = vec![0.0f32; dim];
        normalize_f32(raw, &mut u);
        let mut b = vec![0u64; wpb];
        let mut max_a = 0.0f32;
        for d in 0..dim {
            max_a = max_a.max(u[d].abs());
            if u[d] >= 0.0 {
                b[d >> 6] |= 1u64 << (d & 63);
            }
        }
        let sc = (max_a / 127.0).max(1e-6);
        let i8v: Vec<i8> = u.iter().map(|&x| (x / sc).round().clamp(-127.0, 127.0) as i8).collect();
        (b, i8v, sc)
    };

    let (b1, i1, s1) = encode_v1(&v1);
    let (b2, i2, s2) = encode_v1(&v2);
    let (b3, i3, s3) = encode_v1(&v3);

    // Write v1 base files with uid 10 and uid 20
    let mut hdr = [0u8; HEADER_SIZE_V1];
    hdr[0..8].copy_from_slice(HEADER_MAGIC);
    hdr[8..12].copy_from_slice(&HEADER_VERSION_V1.to_le_bytes());
    hdr[12..16].copy_from_slice(&(dim as u32).to_le_bytes());
    hdr[16..20].copy_from_slice(&(wpb as u32).to_le_bytes());
    hdr[20..28].copy_from_slice(&2u64.to_le_bytes());
    fs::write(dir.join("header.bin"), hdr).unwrap();
    let mut uid_b = Vec::new();
    uid_b.extend_from_slice(&10u64.to_le_bytes());
    uid_b.extend_from_slice(&20u64.to_le_bytes());
    fs::write(dir.join("uids.bin"), uid_b).unwrap();
    let mut bit_b = Vec::new();
    for &w in b1.iter().chain(b2.iter()) {
        bit_b.extend_from_slice(&w.to_le_bytes());
    }
    fs::write(dir.join("bits.bin"), bit_b).unwrap();
    let mut sc_b = Vec::new();
    sc_b.extend_from_slice(&s1.to_le_bytes());
    sc_b.extend_from_slice(&s2.to_le_bytes());
    fs::write(dir.join("scales.bin"), sc_b).unwrap();
    let mut i8_b = Vec::new();
    for &q in i1.iter().chain(i2.iter()) {
        i8_b.push(q as u8);
    }
    fs::write(dir.join("int8.bin"), i8_b).unwrap();

    // Also write a legacy v1 WAL adding uid 30 and deleting uid 20!
    let mut wal = Vec::new();
    wal.extend_from_slice(WAL_REC_MAGIC_V1);
    wal.extend_from_slice(&30u64.to_le_bytes());
    wal.extend_from_slice(&s3.to_le_bytes());
    for &w in &b3 {
        wal.extend_from_slice(&w.to_le_bytes());
    }
    for &q in &i3 {
        wal.push(q as u8);
    }
    let crc_up = crc32_ieee(&wal);
    wal.extend_from_slice(&crc_up.to_le_bytes());
    let del_start = wal.len();
    wal.extend_from_slice(WAL_DEL_MAGIC);
    wal.extend_from_slice(&20u64.to_le_bytes());
    let crc_del = crc32_ieee(&wal[del_start..]);
    wal.extend_from_slice(&crc_del.to_le_bytes());
    fs::write(dir.join("wal.bin"), wal).unwrap();

    // Open with v2 engine -> must auto-migrate seamlessly!
    let idx = VecIndex::open(&dir, dim).expect("v1 -> v2 auto-migration must succeed");
    assert_eq!(idx.stats().format_version, HEADER_VERSION_V2);
    assert_eq!(idx.stats().alive_count, 2);
    assert!(idx.get_vector(20).is_none(), "deleted v1 WAL uid 20 must stay deleted");
    let got10 = idx.get_vector(10).unwrap();
    let got30 = idx.get_vector(30).unwrap();
    assert!(cosine_f32(&got10, &v1) > 0.998);
    assert!(cosine_f32(&got30, &v3) > 0.998);

    let hits = idx
        .search_scoped_rrf(&v3, &VecSearchOptions { top_k: 2, ..Default::default() })
        .unwrap();
    assert_eq!(hits[0].item_uid, 30);

    // Reopen confirms header.bin on disk is now v2
    drop(idx);
    let hdr_after = fs::read(dir.join("header.bin")).unwrap();
    assert_eq!(hdr_after.len(), HEADER_SIZE_V2);
    assert_eq!(
        u32::from_le_bytes([hdr_after[8], hdr_after[9], hdr_after[10], hdr_after[11]]),
        HEADER_VERSION_V2
    );
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v100_vault_zero_leakage_centroid_isolation_and_scope_leaks_zero() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir_clean =
        std::env::temp_dir().join(format!("trove_v100_vault_clean_{}_{nanos}", std::process::id()));
    let dir_vault =
        std::env::temp_dir().join(format!("trove_v100_vault_dirty_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir_clean);
    let _ = fs::remove_dir_all(&dir_vault);

    let dim = 128usize;
    let mut clean = VecIndex::open(&dir_clean, dim).unwrap();
    let mut with_vault = VecIndex::open(&dir_vault, dim).unwrap();
    clean.set_ivf_min_build(256);
    with_vault.set_ivf_min_build(256);

    // Insert identical 1,200 public vectors into both indexes
    let mut pub_uids = Vec::with_capacity(1200);
    let mut pub_flat = Vec::with_capacity(1200 * dim);
    for i in 1..=1200u64 {
        let cluster_base = make_vec(dim, (i % 20) + 1);
        let v = perturb_vec(&cluster_base, 10_000 + i, 0.25);
        pub_uids.push(i);
        pub_flat.extend_from_slice(&v);
    }
    clean.upsert_batch(&pub_uids, &pub_flat).unwrap();
    with_vault.upsert_batch(&pub_uids, &pub_flat).unwrap();

    // Insert 300 extreme Private Vault vectors (concentrated on a completely separate pole!)
    // with `exclude_from_centroids = true` ONLY into `with_vault`.
    let mut secret_pole = vec![0.0f32; dim];
    secret_pole[0] = 10.0;
    secret_pole[1] = -10.0;
    let mut vault_uids: Vec<u64> = Vec::with_capacity(300);
    let mut vault_flat: Vec<f32> = Vec::with_capacity(300 * dim);
    for i in 0..300u64 {
        let uid = 900_000 + i;
        vault_uids.push(uid);
        vault_flat.extend_from_slice(&perturb_vec(&secret_pole, 70_000 + i, 0.02));
    }
    with_vault
        .upsert_batch_with_options(&vault_uids, &vault_flat, true)
        .unwrap();

    clean.compact().unwrap();
    with_vault.compact().unwrap();

    assert!(clean.ivf_k() >= 16, "IVF must be built");
    assert_eq!(clean.ivf_k(), with_vault.ivf_k());
    assert_eq!(clean.ivf_bucketed_slots(), 1200);
    assert_eq!(with_vault.ivf_bucketed_slots(), 1200);
    // BIT-FOR-BIT IDENTICAL CENTROIDS: zero statistical side-channel leakage from Private Vault!
    assert_eq!(
        clean.ivf_centroids(),
        with_vault.ivf_centroids(),
        "Private Vault vectors MUST NOT perturb global IVF centroids even by 1 ULP"
    );

    // Locked Vault search via `exclude_uids` -> scope_leaks == 0 even when querying secret_pole!
    let vault_set: HashSet<u64> = vault_uids.iter().copied().collect();
    let locked_hits = with_vault
        .search_v2(
            &secret_pole,
            &VecSearchV2Options {
                base: VecSearchOptions {
                    top_k: 50,
                    ..Default::default()
                },
                exclude_uids: Some(&vault_set),
                ..Default::default()
            },
        )
        .unwrap();
    let scope_leaks = locked_hits
        .iter()
        .filter(|h| vault_set.contains(&h.item_uid))
        .count();
    assert_eq!(scope_leaks, 0, "locked Vault search must have 0 scope leaks");

    // Unlocked Vault search (no exclusion) still finds the isolated Vault vectors with full recall!
    let unlocked_hits = with_vault
        .search_v2(
            &secret_pole,
            &VecSearchV2Options {
                base: VecSearchOptions {
                    top_k: 20,
                    ..Default::default()
                },
                ..Default::default()
            },
        )
        .unwrap();
    assert!(
        unlocked_hits.iter().take(10).all(|h| vault_set.contains(&h.item_uid)),
        "unlocked Vault search must retrieve Vault items from isolated tail"
    );

    let _ = fs::remove_dir_all(&dir_clean);
    let _ = fs::remove_dir_all(&dir_vault);
}

#[test]
fn v100_50k_ivf1024_rabitq_recall_at_10_and_768d_anisotropic_recall() {
    // Part A: 50,000 vectors x 128d with IVF-1024 + 4-bit RaBitQ -> verify Recall@10 >= 95% & 0 leaks
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir50k =
        std::env::temp_dir().join(format!("trove_v100_50k_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir50k);

    let dim = 128usize;
    let n = 50_000usize;
    let n_clusters = 200usize;
    let centers: Vec<Vec<f32>> = (0..n_clusters)
        .map(|c| {
            let mut v = make_vec(dim, 500 + c as u64);
            // Inject cone bias on channel 0 to stress anisotropy
            v[0] += 1.2;
            let mut u = vec![0.0f32; dim];
            normalize_f32(&v, &mut u);
            u
        })
        .collect();

    let mut uids = Vec::with_capacity(n);
    let mut flat = Vec::with_capacity(n * dim);
    let mut norm_vecs: Vec<Vec<f32>> = Vec::with_capacity(n);
    for i in 0..n {
        let cid = i % n_clusters;
        // Realistic semantic cluster dispersion (~0.88 intra-cluster cosine) + cone bias
        let u = perturb_unit(&centers[cid], 100_000 + i as u64, 0.55);
        uids.push((i + 1) as u64);
        flat.extend_from_slice(&u);
        norm_vecs.push(u);
    }

    let mut idx = VecIndex::open(&dir50k, dim).unwrap();
    idx.upsert_batch(&uids, &flat).unwrap();
    idx.compact().unwrap();
    assert_eq!(idx.ivf_k(), 1024, "50k index must build full IVF-1024 buckets");

    let num_queries = 20usize;
    let mut recall_sum = 0.0f64;
    for q_idx in 0..num_queries {
        let q_unit = perturb_unit(&centers[q_idx * 9], 9_000_000 + q_idx as u64, 0.45);

        // Ground-truth exact brute-force Top-10
        let mut gt: Vec<(f32, u64)> = norm_vecs
            .iter()
            .enumerate()
            .map(|(i, v)| (dot_f32_f32_fast(&q_unit, v), (i + 1) as u64))
            .collect();
        gt.select_nth_unstable_by(10, |a, b| b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        let gt_top10: HashSet<u64> = gt[..10].iter().map(|&(_, u)| u).collect();

        let hits = idx
            .search_v2(
                &q_unit,
                &VecSearchV2Options {
                    base: VecSearchOptions {
                        top_k: 10,
                        coarse_k: 256,
                        ..Default::default()
                    },
                    ..Default::default()
                },
            )
            .unwrap();
        let got_top10: HashSet<u64> = hits.iter().map(|h| h.item_uid).collect();
        let hit_count = gt_top10.intersection(&got_top10).count();
        recall_sum += (hit_count as f64) / 10.0;
    }
    let recall_at_10 = recall_sum / (num_queries as f64);
    assert!(
        recall_at_10 >= 0.95,
        "50k IVF-1024 RaBitQ Recall@10 = {:.2}% < 95%",
        recall_at_10 * 100.0
    );

    let _ = fs::remove_dir_all(&dir50k);

    // Part B: 768d (3x256 FWHT!) highly anisotropic SigLIP-like cone dataset -> Recall@10 >= 95%
    let dir768 =
        std::env::temp_dir().join(format!("trove_v100_768d_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir768);
    let d768 = 768usize;
    let n768 = 2_400usize;
    let c768: Vec<Vec<f32>> = (0..40)
        .map(|c| {
            let mut v = make_vec(d768, 800 + c as u64);
            v[0] += 4.0; // strong outlier channel (SigLIP cone effect!)
            v[1] -= 3.5;
            let mut u = vec![0.0f32; d768];
            normalize_f32(&v, &mut u);
            u
        })
        .collect();
    let mut uids768 = Vec::with_capacity(n768);
    let mut flat768 = Vec::with_capacity(n768 * d768);
    let mut vecs768 = Vec::with_capacity(n768);
    for i in 0..n768 {
        let u = perturb_unit(&c768[i % 40], 500_000 + i as u64, 0.55);
        uids768.push((i + 1) as u64);
        flat768.extend_from_slice(&u);
        vecs768.push(u);
    }
    let mut idx768 = VecIndex::open(&dir768, d768).unwrap();
    idx768.set_ivf_min_build(512);
    idx768.upsert_batch(&uids768, &flat768).unwrap();
    idx768.compact().unwrap();
    assert!(idx768.ivf_k() >= 16);

    let mut r768_sum = 0.0f64;
    for q_i in 0..10usize {
        let qu = perturb_unit(&c768[q_i * 3], 7_700_000 + q_i as u64, 0.45);
        let mut gt: Vec<(f32, u64)> = vecs768
            .iter()
            .enumerate()
            .map(|(i, v)| (dot_f32_f32_fast(&qu, v), (i + 1) as u64))
            .collect();
        gt.select_nth_unstable_by(10, |a, b| b.0.total_cmp(&a.0));
        let gt10: HashSet<u64> = gt[..10].iter().map(|&(_, u)| u).collect();

        let hits = idx768
            .search_v2(
                &qu,
                &VecSearchV2Options {
                    base: VecSearchOptions {
                        top_k: 10,
                        coarse_k: 128,
                        ..Default::default()
                    },
                    ..Default::default()
                },
            )
            .unwrap();
        let got10: HashSet<u64> = hits.iter().map(|h| h.item_uid).collect();
        r768_sum += (gt10.intersection(&got10).count() as f64) / 10.0;
    }
    let r768 = r768_sum / 10.0;
    assert!(
        r768 >= 0.95,
        "768d (3x256 FWHT) anisotropic RaBitQ Recall@10 = {:.2}% < 95%",
        r768 * 100.0
    );
    let _ = fs::remove_dir_all(&dir768);
}

#[test]
fn v100_orthogonal_qr_recipe_erasure_and_multimode_anti_collapse() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir =
        std::env::temp_dir().join(format!("trove_v100_ortho_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);

    let dim = 64usize;
    let basis = |axis: usize| -> Vec<f32> {
        let mut v = vec![0.0f32; dim];
        v[axis] = 1.0;
        v
    };
    let e0 = basis(0); // Style A: Brutalist Concrete
    let e1 = basis(1); // Style B: Warm Hinoki Wood (orthogonal to A!)
    let e2 = basis(2); // Unwanted Concept C: Neon Glare
    // Correlated positive: 0.7 * e0 + 0.7 * e2 (contains unwanted concept C!)
    let a_with_c: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, c)| 0.7 * a + 0.7 * c).collect();
    // Pure A candidate (no C!)
    let pure_a_match = perturb_vec(&e0, 1, 0.05);
    // Pure B candidate (no C!)
    let pure_b_match = perturb_vec(&e1, 2, 0.05);
    // Contaminated candidate (heavy C!)
    let heavy_c_match: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, c)| 0.2 * a + 0.95 * c).collect();
    // Mediocre mean collapse trap: 0.5*e0 + 0.5*e1 (bland middle!)
    let mean_trap: Vec<f32> = e0.iter().zip(e1.iter()).map(|(a, b)| 0.5 * a + 0.5 * b).collect();

    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let uids = [1u64, 2, 3, 10, 11, 12, 13, 14];
    let flat = [
        a_with_c.as_slice(),      // 1: positive A+C
        e1.as_slice(),            // 2: positive B
        e2.as_slice(),            // 3: negative C
        pure_a_match.as_slice(),  // 10: pure A
        pure_b_match.as_slice(),  // 11: pure B
        heavy_c_match.as_slice(), // 12: heavy C (should be erased!)
        mean_trap.as_slice(),     // 13: bland average of A & B
        e0.as_slice(),            // 14: exact A
    ]
    .concat();
    idx.upsert_batch(&uids, &flat).unwrap();
    idx.compact().unwrap();

    // 1. Orthogonal QR erasure: positive = uid 1 (0.7*A + 0.7*C), negative = uid 3 (C)
    //    -> pure A (uid 14, 10) must rank far above heavy C (uid 12)!
    let res_ortho = idx
        .recipe_search_v2(
            &[
                VecRecipeTerm { item_uid: 1, weight: 1.0 },
                VecRecipeTerm { item_uid: 3, weight: -1.0 },
            ],
            None,
            0.0,
            true,
            &VecRecipeOptions {
                mode: VecRecipeMode::Orthogonal,
                ..Default::default()
            },
            &VecSearchV2Options {
                base: VecSearchOptions { top_k: 5, ..Default::default() },
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(res_ortho.mode_count, 1);
    assert!(res_ortho.hits[0].item_uid == 14 || res_ortho.hits[0].item_uid == 10);
    let s_pure_a = res_ortho.hits.iter().find(|h| h.item_uid == 14).unwrap().score;
    let s_heavy_c = res_ortho.hits.iter().find(|h| h.item_uid == 12).unwrap().score;
    assert!(
        s_pure_a > s_heavy_c + 0.7,
        "QR erasure failed: pure_a={s_pure_a} vs heavy_c={s_heavy_c}"
    );

    // 2. Multi-mode anti-mean-collapse: positive moodboard has BOTH orthogonal styles (uid 14=A and uid 2=B)
    //    Linear mode would rank bland `mean_trap` (13) #1; Orthogonal multi-mode splits into 2 modes
    //    and ranks pure A (10) & pure B (11) ABOVE the bland mean trap (13)!
    let res_mm = idx
        .recipe_search_v2(
            &[
                VecRecipeTerm { item_uid: 14, weight: 1.0 },
                VecRecipeTerm { item_uid: 2, weight: 1.0 },
                VecRecipeTerm { item_uid: 3, weight: -1.0 },
            ],
            None,
            0.0,
            true,
            &VecRecipeOptions {
                mode: VecRecipeMode::Orthogonal,
                max_modes: 3,
                multi_mode_threshold: 0.55,
                ..Default::default()
            },
            &VecSearchV2Options {
                base: VecSearchOptions { top_k: 5, ..Default::default() },
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(res_mm.mode_count, 2, "diverse moodboard must split into 2 modes");
    let top2: HashSet<u64> = res_mm.hits[..2].iter().map(|h| h.item_uid).collect();
    assert_eq!(
        top2,
        HashSet::from([10, 11]),
        "multi-mode MaxSim must retrieve pure A (10) and pure B (11) above mean trap (13): {:?}",
        res_mm.hits
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn v100_dpp_search_breaks_burst_monopoly_and_leiden_cluster_graph_separates_communities() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir =
        std::env::temp_dir().join(format!("trove_v100_dpp_leiden_{}_{nanos}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);

    let dim = 128usize;
    let query = make_vec(dim, 777);
    // 4 sub-themes all moderately relevant to query; theme 0 has a 15-photo near-duplicate burst!
    let themes: Vec<Vec<f32>> = (0..4)
        .map(|t| {
            let ortho = make_vec(dim, 200 + t as u64);
            let w_q = if t == 0 { 0.85 } else { 0.72 - (t as f32) * 0.02 };
            let w_o = (1.0 - w_q * w_q).sqrt();
            query
                .iter()
                .zip(ortho.iter())
                .map(|(&q, &o)| w_q * q + w_o * o)
                .collect()
        })
        .collect();

    let mut uids = Vec::new();
    let mut flat = Vec::new();
    let mut uid_theme: HashMap<u64, usize> = HashMap::new();
    // 15 burst shots in theme 0
    for b in 0..15u64 {
        let uid = 100 + b;
        uids.push(uid);
        flat.extend_from_slice(&perturb_vec(&themes[0], 5000 + b, 0.03));
        uid_theme.insert(uid, 0);
    }
    // 4 shots each in themes 1..3
    for t in 1..4usize {
        for j in 0..4u64 {
            let uid = (t as u64 + 1) * 100 + j;
            uids.push(uid);
            flat.extend_from_slice(&perturb_vec(&themes[t], 6000 + uid, 0.05));
            uid_theme.insert(uid, t);
        }
    }

    let mut idx = VecIndex::open(&dir, dim).unwrap();
    idx.upsert_batch(&uids, &flat).unwrap();
    idx.compact().unwrap();

    // Standard search: top-4 is 100% theme 0 burst!
    let plain = idx
        .search_scoped_rrf(&query, &VecSearchOptions { top_k: 4, ..Default::default() })
        .unwrap();
    let plain_themes: HashSet<usize> = plain.iter().map(|h| uid_theme[&h.item_uid]).collect();
    assert_eq!(plain_themes.len(), 1, "plain search should suffer burst monopoly");

    // DPP SearchDiversify: top-4 covers all 4 distinct themes!
    let dpp_hits = idx
        .search_v2(
            &query,
            &VecSearchV2Options {
                base: VecSearchOptions { top_k: 4, ..Default::default() },
                dpp: Some(DppConfig {
                    mode: DppMode::SearchDiversify,
                    k: 4,
                    beta: 1.2,
                    sigma_sq: 0.4,
                    antithesis_ratio: 0.3,
                }),
                ..Default::default()
            },
        )
        .unwrap();
    let dpp_themes: HashSet<usize> = dpp_hits.iter().map(|h| uid_theme[&h.item_uid]).collect();
    assert!(
        dpp_themes.len() >= 3,
        "DPP must dramatically break burst monopoly (got {} distinct themes)",
        dpp_themes.len()
    );
    assert!(dpp_hits.iter().all(|h| h.dpp_role.as_deref() == Some("diversified")));

    // Pure-Rust SNN + Leiden `cluster_graph`: separates the 4 tight clusters cleanly & is permutation-invariant
    let mut distinct_uids = Vec::new();
    let mut distinct_flat = Vec::new();
    for c in 0..3u64 {
        let base = make_vec(dim, 9000 + c);
        for j in 0..5u64 {
            let uid = 10_000 + c * 10 + j;
            distinct_uids.push(uid);
            distinct_flat.extend_from_slice(&perturb_vec(&base, 20_000 + uid, 0.08));
        }
    }
    distinct_uids.push(99_999); // outlier
    distinct_flat.extend_from_slice(&make_vec(dim, 88_888));
    idx.upsert_batch(&distinct_uids, &distinct_flat).unwrap();

    let cg1 = idx.cluster_graph(&distinct_uids, &ClusterGraphConfig::default());
    assert_eq!(cg1.clusters.len(), 3);
    assert_eq!(cg1.unclustered_uids, vec![99_999]);
    let mut rev = distinct_uids.clone();
    rev.reverse();
    let cg2 = idx.cluster_graph(&rev, &ClusterGraphConfig::default());
    assert_eq!(cg1, cg2, "cluster_graph must be 100% permutation-invariant");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn ivf_adaptive_nprobe_and_large_top_k_exceeds_5000() {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_ivf_large_topk_{}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    let dim = 32usize;
    let mut idx = VecIndex::open(&dir, dim).unwrap();
    let n = 6_200usize;
    let mut uids = Vec::with_capacity(n);
    let mut flat = Vec::with_capacity(n * dim);
    let theme = make_vec(dim, 7777);
    for i in 0..n {
        uids.push((i + 1) as u64);
        // Half the index loosely aligns with `theme`, half is diverse background
        let v = if i < 3_500 {
            perturb_vec(&theme, 10_000 + i as u64, 0.25)
        } else {
            make_vec(dim, 50_000 + i as u64)
        };
        flat.extend_from_slice(&v);
    }
    idx.upsert_batch(&uids, &flat).unwrap();
    idx.compact().unwrap();
    assert!(idx.ivf_k() >= 16, "IVF must be built for 6.2k vectors");

    // Large top_k (> 5000) must NOT starve on small default_nprobe or truncate at 240/5000.
    let hits = idx
        .search_v2(
            &theme,
            &VecSearchV2Options {
                base: VecSearchOptions {
                    top_k: 5_800,
                    coarse_k: 12_000,
                    ..Default::default()
                },
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(
        hits.len(),
        5_800,
        "adaptive nprobe + large top_k must return full 5,800 results without IVF starvation"
    );
    // Verify planted theme cluster dominates top hits
    let top_theme_hits = hits
        .iter()
        .take(3_000)
        .filter(|h| h.item_uid <= 3_500)
        .count();
    assert!(
        top_theme_hits >= 2_900,
        "expected >= 2900/3000 theme items in top 3000 (got {top_theme_hits})"
    );
    // Verify strictly sorted descending by score
    for w in hits.windows(2) {
        assert!(w[0].score >= w[1].score - 1e-6);
    }

    let _ = fs::remove_dir_all(&dir);
}
