//! Duplicate file scanner (size grouping + 8KB prefix hash + Rayon full SHA-1)
//! matching `src/eagle_files_dup.py`.

mod advice;

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use crate::asset::{sha1_file, sha1_prefix};
use crate::library::Library;
use crate::phash::{
    compute_library_phashes, format_hash_hex, group_similar_hashes, hamming, MAX_GROUPS,
    MAX_THRESHOLD,
};
use crate::record::ItemRecord;

const PREFIX_BYTES: usize = 8192;

fn format_quality_tier(ext_lower: &str) -> u8 {
    match ext_lower {
        // RAW formats (highest fidelity)
        "dng" | "cr2" | "cr3" | "nef" | "arw" | "raf" | "orf" | "rw2" | "pef" | "srw"
        | "iiq" | "3fr" | "gpr" | "x3f" | "raw" => 5,
        // Lossless raster & master design files
        "png" | "tif" | "tiff" | "bmp" | "exr" | "hdr" | "psd" | "psb" | "svg" | "ai" | "eps" => 4,
        // Modern high-efficiency formats
        "jxl" | "avif" | "heic" | "heif" | "webp" => 3,
        // Standard lossy
        "jpg" | "jpeg" | "gif" => 2,
        _ => 1,
    }
}

fn triage_keep_rank(triage: u8) -> u8 {
    match triage {
        1 => 2, // Pick
        0 => 1, // Unflagged
        _ => 0, // Reject
    }
}

/// Smart-keep preference comparator (descending quality -> best candidate sorted FIRST):
/// non-deleted -> pixel area -> RAW/lossless tier -> star -> triage -> file size -> tags/folders -> earliest btime -> id.
fn cmp_smart_keep(a: &ItemRecord, b: &ItemRecord) -> std::cmp::Ordering {
    let px_a = a.px.max(0.0) as u64;
    let px_b = b.px.max(0.0) as u64;
    let tier_a = format_quality_tier(a.ext_lower.as_str());
    let tier_b = format_quality_tier(b.ext_lower.as_str());
    let star_a = a.star.unwrap_or(0);
    let star_b = b.star.unwrap_or(0);
    let tri_a = triage_keep_rank(a.triage);
    let tri_b = triage_keep_rank(b.triage);
    let sz_a = a.size.unwrap_or(0).max(0) as u64;
    let sz_b = b.size.unwrap_or(0).max(0) as u64;
    let rich_a = a.tags.len() + a.folders.len();
    let rich_b = b.tags.len() + b.folders.len();

    a.is_deleted
        .cmp(&b.is_deleted)
        .then_with(|| px_b.cmp(&px_a))
        .then_with(|| tier_b.cmp(&tier_a))
        .then_with(|| star_b.cmp(&star_a))
        .then_with(|| tri_b.cmp(&tri_a))
        .then_with(|| sz_b.cmp(&sz_a))
        .then_with(|| rich_b.cmp(&rich_a))
        .then_with(|| a.btime.unwrap_or(i64::MAX).cmp(&b.btime.unwrap_or(i64::MAX)))
        .then_with(|| a.id.cmp(&b.id))
}

fn load_ignored_pairs(lib: &Library) -> HashSet<(String, String)> {
    lib.store
        .as_ref()
        .and_then(|mtx| {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            guard.load_dup_ignore_pairs().ok()
        })
        .unwrap_or_default()
}

#[inline]
fn is_pair_ignored(ignored: &HashSet<(String, String)>, a: &str, b: &str) -> bool {
    if ignored.is_empty() {
        return false;
    }
    let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
    ignored.contains(&(lo.to_string(), hi.to_string()))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DupItemEntry {
    pub id: String,
    pub name: String,
    pub ext: String,
    pub path: String,
    #[serde(default)]
    pub size: u64,
    pub star: i64,
    pub tags: Vec<String>,
    pub folders: Vec<String>,
    pub btime: i64,
    #[serde(rename = "isDeleted")]
    pub is_deleted: bool,
    pub width: i64,
    pub height: i64,
}

impl DupItemEntry {
    fn from_record(m: &ItemRecord, path: String, size: u64) -> Self {
        Self {
            id: m.id.clone(),
            name: m.name.clone(),
            ext: m.ext.to_string(),
            path,
            size,
            star: m.star.unwrap_or(0),
            tags: m.tags.clone(),
            folders: m.folders.clone(),
            btime: m.btime.unwrap_or(0),
            is_deleted: m.is_deleted,
            width: m.width.unwrap_or(0.0) as i64,
            height: m.height.unwrap_or(0.0) as i64,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DupGroup {
    pub sha1: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    pub size: u64,
    pub count: usize,
    pub wasted: u64,
    pub items: Vec<DupItemEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DupReport {
    pub groups: Vec<DupGroup>,
    pub dup_items: usize,
    pub wasted: u64,
    pub scanned: usize,
    pub hashed: usize,
    #[serde(default)]
    pub cas_indexed: usize,
    #[serde(default)]
    pub cloud_cas_matched: usize,
    pub skipped_big: Vec<ValueSizeSkip>,
    #[serde(default)]
    pub skipped_cloud_evicted: usize,
    pub min_size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ValueSizeSkip {
    pub size: u64,
    pub count: usize,
}

fn load_store_cas_hashes(
    lib: &Library,
    min_size: u64,
) -> HashMap<String, trove_store::AssetCasHash> {
    lib.store
        .as_ref()
        .and_then(|mtx| {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            guard.load_asset_cas_hashes(min_size).ok()
        })
        .unwrap_or_default()
}

pub fn find_duplicates(lib: &Library, min_size: u64, max_items: Option<usize>) -> DupReport {
    find_duplicates_ex(lib, min_size, max_items, false)
}

/// Duplicate scanner supporting `mcp_context` (when `true`, excludes all `NO_MCP` assets with zero leakage).
///
/// CAS acceleration:
/// - Prefers SQLite-indexed `content_sha256` (32 B) / `content_prefix_sha1` (20 B) for O(1) dedup
///   with zero disk reads — including cloud-evicted (`SF_DATALESS` / `.icloud`) assets that already
///   have stored CAS hashes, never triggering cloud downloads.
/// - Legacy local records lacking stored hashes seamlessly fall back to 64 KiB streaming SHA-256
///   (when sharing a size bucket with CAS-indexed assets) or 8 KiB prefix + SHA-1.
pub fn find_duplicates_ex(
    lib: &Library,
    min_size: u64,
    max_items: Option<usize>,
    mcp_context: bool,
) -> DupReport {
    let cas_map = load_store_cas_hashes(lib, min_size);
    let mut by_size: HashMap<u64, Vec<(&crate::library::ItemRecord, bool)>> = HashMap::new();
    let mut scanned = 0usize;
    let mut skipped_cloud_evicted = 0usize;

    for m in &lib.records {
        if mcp_context && lib.is_rec_mcp_hidden(m) {
            continue;
        }
        let sz = m.size.unwrap_or(0).max(0) as u64;
        if sz < min_size {
            continue;
        }
        let cas = cas_map.get(&m.id);
        let has_indexed_sha256 = cas
            .and_then(|c| c.sha256.as_ref())
            .is_some_and(|h| h.len() == 32);
        let has_exact_small_prefix = sz <= PREFIX_BYTES as u64
            && cas
                .and_then(|c| c.prefix_sha1.as_ref())
                .is_some_and(|h| h.len() == 20);
        let has_indexed_exact = has_indexed_sha256 || has_exact_small_prefix;
        let is_evicted = m
            .original
            .as_ref()
            .map(|p| crate::platform::is_cloud_evicted_path(p))
            .unwrap_or(false);

        if m.original.is_none() && !has_indexed_exact {
            continue;
        }
        if is_evicted && !has_indexed_exact {
            skipped_cloud_evicted += 1;
            continue;
        }
        scanned += 1;
        by_size.entry(sz).or_default().push((m, is_evicted));
    }

    let mut candidate_sizes: Vec<(u64, Vec<(&crate::library::ItemRecord, bool)>)> = by_size
        .into_iter()
        .filter(|(_, rows)| rows.len() >= 2)
        .collect();
    candidate_sizes.sort_by(|a, b| b.0.cmp(&a.0));

    let mut skipped_big = Vec::new();
    let mut cas_indexed = 0usize;
    let mut cloud_cas_matched = 0usize;
    // Key: (size_bytes, digest_hex, is_sha256)
    let mut by_digest: HashMap<(u64, String, bool), Vec<DupItemEntry>> = HashMap::new();
    let mut to_disk_sha256: Vec<(u64, &crate::library::ItemRecord)> = Vec::new();
    let mut legacy_buckets: Vec<(u64, Vec<(&crate::library::ItemRecord, bool)>)> = Vec::new();

    for (sz, rows) in candidate_sizes {
        if let Some(lim) = max_items {
            if rows.len() > lim {
                skipped_big.push(ValueSizeSkip {
                    size: sz,
                    count: rows.len(),
                });
                continue;
            }
        }
        let any_indexed_sha256 = rows.iter().any(|(m, _)| {
            cas_map
                .get(&m.id)
                .and_then(|c| c.sha256.as_ref())
                .is_some_and(|h| h.len() == 32)
        });
        if any_indexed_sha256 {
            // Unified SHA-256 CAS path: O(1) for every item with stored `content_sha256`
            // (including cloud-evicted files), plus prefix-pruned 64 KiB streaming SHA-256 fallback
            // for any local unhashed records sharing the same size.
            let mut indexed_rows: Vec<(&crate::library::ItemRecord, bool, String, Option<String>)> =
                Vec::new();
            let mut unhashed_local: Vec<&crate::library::ItemRecord> = Vec::new();
            let mut all_indexed_have_prefix = true;

            for (m, is_evicted) in rows {
                let cas = cas_map.get(&m.id);
                if let Some(sha_bytes) = cas.and_then(|c| c.sha256.as_ref()).filter(|b| b.len() == 32)
                {
                    let sha_hex = trove_store::hex_lower(sha_bytes);
                    let pref_hex = cas
                        .and_then(|c| c.prefix_sha1.as_ref())
                        .filter(|b| b.len() == 20)
                        .map(|b| trove_store::hex_lower(b));
                    if pref_hex.is_none() {
                        all_indexed_have_prefix = false;
                    }
                    indexed_rows.push((m, is_evicted, sha_hex, pref_hex));
                } else if !is_evicted {
                    unhashed_local.push(m);
                } else {
                    skipped_cloud_evicted += 1;
                }
            }

            for (m, is_evicted, sha_hex, _) in &indexed_rows {
                cas_indexed += 1;
                if *is_evicted {
                    cloud_cas_matched += 1;
                }
                let path_str = m
                    .original
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                by_digest
                    .entry((sz, sha_hex.clone(), true))
                    .or_default()
                    .push(DupItemEntry::from_record(m, path_str, sz));
            }

            if !unhashed_local.is_empty() {
                if all_indexed_have_prefix {
                    // Use 8 KiB prefix SHA-1 to prune unhashed local files that cannot match any peer.
                    let mut prefix_counts: HashMap<String, usize> = HashMap::new();
                    for (_, _, _, pref_opt) in &indexed_rows {
                        if let Some(p) = pref_opt {
                            *prefix_counts.entry(p.clone()).or_default() += 1;
                        }
                    }
                    let unhashed_prefs: Vec<(&crate::library::ItemRecord, Option<String>)> =
                        unhashed_local
                            .par_iter()
                            .map(|&m| {
                                let stored = cas_map
                                    .get(&m.id)
                                    .and_then(|c| c.prefix_sha1.as_ref())
                                    .filter(|b| b.len() == 20)
                                    .map(|b| trove_store::hex_lower(b));
                                let p = stored.or_else(|| {
                                    m.original
                                        .as_ref()
                                        .filter(|pp| !crate::platform::is_cloud_evicted_path(pp))
                                        .and_then(|pp| sha1_prefix(pp, PREFIX_BYTES).ok())
                                });
                                (m, p)
                            })
                            .collect();
                    for (_, pref_opt) in &unhashed_prefs {
                        if let Some(p) = pref_opt {
                            *prefix_counts.entry(p.clone()).or_default() += 1;
                        }
                    }
                    for (m, pref_opt) in unhashed_prefs {
                        if let Some(p) = pref_opt {
                            if prefix_counts.get(&p).copied().unwrap_or(0) >= 2 {
                                to_disk_sha256.push((sz, m));
                            }
                        }
                    }
                } else {
                    for m in unhashed_local {
                        to_disk_sha256.push((sz, m));
                    }
                }
            }
        } else {
            legacy_buckets.push((sz, rows));
        }
    }

    // Parallel 64 KiB streaming SHA-256 for unhashed local fallback candidates in CAS buckets.
    let mut hashed = to_disk_sha256.len();
    let disk_sha256_res: Vec<(u64, usize, Option<(String, PathBuf)>)> = to_disk_sha256
        .par_iter()
        .enumerate()
        .map(|(idx, (sz, m))| {
            let p = m
                .original
                .as_ref()
                .filter(|pp| !crate::platform::is_cloud_evicted_path(pp));
            let h = p.and_then(|pp| {
                trove_store::sha256_file_streaming(pp)
                    .ok()
                    .map(|d| (trove_store::hex_lower(&d), pp.clone()))
            });
            (*sz, idx, h)
        })
        .collect();
    for (sz, idx, res) in disk_sha256_res {
        if let Some((sha256_hex, path)) = res {
            let m = to_disk_sha256[idx].1;
            by_digest.entry((sz, sha256_hex, true)).or_default().push(
                DupItemEntry::from_record(m, path.to_string_lossy().into_owned(), sz),
            );
        }
    }

    // Legacy SHA-1 path for size buckets with no stored `content_sha256`:
    // reuses stored `content_prefix_sha1` whenever present before reading disk.
    // Only equal-size files can match. Keep temporary hashes local to a size
    // bucket and release singleton prefixes before combining worker results.
    let collisions: Vec<_> = legacy_buckets
        .into_par_iter()
        .flat_map_iter(|(sz, rows)| {
            let prefixes: Vec<_> = rows
                .into_par_iter()
                .filter_map(|(m, evicted)| {
                    let stored = cas_map
                        .get(&m.id)
                        .and_then(|c| c.prefix_sha1.as_ref())
                        .filter(|b| b.len() == 20)
                        .map(|b| trove_store::hex_lower(b));
                    let hash = stored.or_else(|| {
                        if evicted {
                            return None;
                        }
                        m.original.as_ref()
                            .filter(|p| !crate::platform::is_cloud_evicted_path(p))
                            .and_then(|p| sha1_prefix(p, PREFIX_BYTES).ok())
                    })?;
                    Some((hash, m, evicted))
                })
                .collect();
            let mut by_prefix: HashMap<String, Vec<(&ItemRecord, bool)>> = HashMap::new();
            for (hash, item, evicted) in prefixes {
                by_prefix.entry(hash).or_default().push((item, evicted));
            }
            by_prefix.into_iter().filter_map(move |(hash, rows)| {
                (rows.len() >= 2).then_some((sz, hash, rows))
            })
        })
        .collect();

    let mut full_targets: Vec<(u64, &crate::library::ItemRecord)> = Vec::new();
    for (sz, prefix_hex, rows) in collisions {
        if sz <= PREFIX_BYTES as u64 {
            // Entire file fits inside the 8 KiB prefix: prefix SHA-1 IS the full-file SHA-1!
            for (m, is_evicted) in rows {
                if is_evicted {
                    cloud_cas_matched += 1;
                }
                let path_str = m
                    .original
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                by_digest
                    .entry((sz, prefix_hex.clone(), false))
                    .or_default()
                    .push(DupItemEntry::from_record(m, path_str, sz));
            }
        } else {
            for (m, is_evicted) in rows {
                if !is_evicted {
                    full_targets.push((sz, m));
                } else {
                    skipped_cloud_evicted += 1;
                }
            }
        }
    }

    hashed += full_targets.len();
    let full_hashed: Vec<(u64, usize, Option<(String, PathBuf)>)> = full_targets
        .par_iter()
        .enumerate()
        .map(|(idx, (sz, m))| {
            let p = m
                .original
                .as_ref()
                .filter(|pp| !crate::platform::is_cloud_evicted_path(pp));
            let h = p.and_then(|pp| sha1_file(pp).ok().map(|s| (s, pp.clone())));
            (*sz, idx, h)
        })
        .collect();

    for (sz, idx, res) in full_hashed {
        if let Some((sha1, path)) = res {
            let m = full_targets[idx].1;
            by_digest.entry((sz, sha1, false)).or_default().push(
                DupItemEntry::from_record(m, path.to_string_lossy().into_owned(), sz),
            );
        }
    }

    let ignored_pairs = load_ignored_pairs(lib);
    let mut groups = Vec::new();
    let mut dup_items = 0usize;
    let mut total_wasted = 0u64;
    for ((sz, digest, is_sha256), mut entries) in by_digest {
        if entries.len() < 2 {
            continue;
        }
        entries.sort_by(|a, b| {
            let ra = lib.id_to_idx.get(&a.id).and_then(|&i| lib.records.get(i));
            let rb = lib.id_to_idx.get(&b.id).and_then(|&i| lib.records.get(i));
            match (ra, rb) {
                (Some(ma), Some(mb)) => cmp_smart_keep(ma, mb),
                _ => a.btime.cmp(&b.btime).then_with(|| a.id.cmp(&b.id)),
            }
        });
        if !ignored_pairs.is_empty() {
            let keep_id = entries[0].id.clone();
            entries.retain(|e| e.id == keep_id || !is_pair_ignored(&ignored_pairs, &keep_id, &e.id));
            if entries.len() < 2 {
                continue;
            }
        }
        let cnt = entries.len();
        let wasted = sz * (cnt as u64 - 1);
        dup_items += cnt;
        total_wasted += wasted;
        groups.push(DupGroup {
            sha256: if is_sha256 { Some(digest.clone()) } else { None },
            sha1: digest,
            size: sz,
            count: cnt,
            wasted,
            items: entries,
        });
    }
    groups.sort_by(|a, b| b.wasted.cmp(&a.wasted).then_with(|| a.sha1.cmp(&b.sha1)));
    DupReport {
        groups,
        dup_items,
        wasted: total_wasted,
        scanned,
        hashed,
        cas_indexed,
        cloud_cas_matched,
        skipped_big,
        skipped_cloud_evicted,
        min_size,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SimilarDupGroup {
    pub hash: String,
    pub size: u64,
    pub count: usize,
    pub wasted: u64,
    pub dist: u32,
    pub keep: String,
    pub ids: Vec<String>,
    pub names: Vec<String>,
    pub paths: Vec<String>,
    pub sizes: Vec<u64>,
    pub items: Vec<DupItemEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SimilarDupReport {
    pub mode: String,
    pub groups: Vec<SimilarDupGroup>,
    pub dup_items: usize,
    pub wasted: u64,
    pub scanned: usize,
    pub hashed: usize,
    pub cached: usize,
    pub skipped: usize,
    #[serde(default)]
    pub skipped_cloud_evicted: usize,
    pub threshold: u32,
    pub min_size: u64,
    pub capped: bool,
}

/// Visual near-duplicate scanner backed by 64-bit dHash + LSH bucketing + Union-Find.
/// When `mcp_context == true`, strictly excludes all `NO_MCP` assets with zero leakage.
pub fn find_similar_duplicates(
    lib: &Library,
    threshold: u32,
    mcp_context: bool,
) -> SimilarDupReport {
    find_similar_duplicates_ex(lib, threshold, 0, None, mcp_context)
}

/// Extended near-duplicate scanner supporting `min_size` filtering and explicit `state_dir` cache override.
pub fn find_similar_duplicates_ex(
    lib: &Library,
    threshold: u32,
    min_size: u64,
    state_dir_override: Option<&Path>,
    mcp_context: bool,
) -> SimilarDupReport {
    let eff_threshold = threshold.min(MAX_THRESHOLD);
    let computed = compute_library_phashes(lib, min_size, state_dir_override, mcp_context);
    let raw_groups = group_similar_hashes(&computed.hashes, eff_threshold);
    let ignored_pairs = load_ignored_pairs(lib);

    let mut groups: Vec<SimilarDupGroup> = Vec::with_capacity(raw_groups.len());
    for mut idxs in raw_groups {
        idxs.sort_by(|&a, &b| cmp_smart_keep(&lib.records[a], &lib.records[b]));
        if !ignored_pairs.is_empty() {
            let keep_id = lib.records[idxs[0]].id.clone();
            idxs.retain(|&idx| {
                let id = &lib.records[idx].id;
                id == &keep_id || !is_pair_ignored(&ignored_pairs, &keep_id, id)
            });
            if idxs.len() < 2 {
                continue;
            }
        }
        let keep_idx = idxs[0];
        let keep_hash = computed.hash_by_idx.get(&keep_idx).copied().unwrap_or(0);
        let mut max_dist = 0u32;
        let mut ids = Vec::with_capacity(idxs.len());
        let mut names = Vec::with_capacity(idxs.len());
        let mut paths = Vec::with_capacity(idxs.len());
        let mut sizes = Vec::with_capacity(idxs.len());
        let mut items = Vec::with_capacity(idxs.len());

        for &idx in &idxs {
            let m = &lib.records[idx];
            if let Some(&h) = computed.hash_by_idx.get(&idx) {
                max_dist = max_dist.max(hamming(keep_hash, h));
            }
            let sz = m.size.unwrap_or(0).max(0) as u64;
            let p_str = m
                .original
                .as_ref()
                .or_else(|| computed.src_by_idx.get(&idx))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            ids.push(m.id.clone());
            names.push(m.name.clone());
            paths.push(p_str.clone());
            sizes.push(sz);
            items.push(DupItemEntry::from_record(m, p_str, sz));
        }
        let base_sz = sizes.first().copied().unwrap_or(0);
        let sum_sz: u64 = sizes.iter().copied().sum();
        let wasted = sum_sz.saturating_sub(base_sz);
        let keep = ids[0].clone();
        groups.push(SimilarDupGroup {
            hash: format_hash_hex(keep_hash),
            size: base_sz,
            count: idxs.len(),
            wasted,
            dist: max_dist,
            keep,
            ids,
            names,
            paths,
            sizes,
            items,
        });
    }

    groups.sort_by(|a, b| b.wasted.cmp(&a.wasted).then_with(|| a.keep.cmp(&b.keep)));
    let capped = groups.len() > MAX_GROUPS;
    if capped {
        groups.truncate(MAX_GROUPS);
    }
    let dup_items: usize = groups.iter().map(|g| g.count.saturating_sub(1)).sum();
    let total_wasted: u64 = groups.iter().map(|g| g.wasted).sum();

    SimilarDupReport {
        mode: "similar".to_string(),
        groups,
        dup_items,
        wasted: total_wasted,
        scanned: computed.hashes.len(),
        hashed: computed.hashed,
        cached: computed.cached,
        skipped: computed.skipped,
        skipped_cloud_evicted: computed.skipped_cloud_evicted,
        threshold: eff_threshold,
        min_size,
        capped,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{build_wave_bmp, make_asset_row, make_folder, make_upsert, unique_temp_path};
    use std::fs;

    #[test]
    fn similar_duplicates_cache_reuse_and_mcp_zero_leak() {
        let base = unique_temp_path("trove_dup_sim", "");
        let lib_dir = base.join("SimStudio.trovelib");
        let state_dir = base.join("state");
        fs::create_dir_all(&state_dir).unwrap();

        let mut store = trove_store::Store::create_managed(&lib_dir, "SimStudio").unwrap();
        let mk_folder = |id: &str, name: &str, mcp: bool| trove_store::FolderCreate {
            ai_indexing_allowed: mcp,
            mcp_visible: mcp,
            ..make_folder(id, name)
        };
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", "Public", true),
                    mk_folder("F_PRIV", "Secret", false),
                ],
                "seed folders",
            )
            .unwrap();

        let mk_asset = |id: &str, name: &str, bytes: &[u8], fid: &str, btime: i64| {
            let rel = trove_store::managed_media_rel_path(id, name, "bmp");
            let dst = lib_dir.join("media").join(&rel);
            fs::create_dir_all(dst.parent().unwrap()).unwrap();
            fs::write(&dst, bytes).unwrap();
            trove_store::AssetUpsert {
                folder_ids: vec![fid.into()],
                ..make_upsert(trove_store::AssetRow {
                    rel_path: rel,
                    mime: Some("image/bmp".into()),
                    width: Some(64.0),
                    height: Some(64.0),
                    size_bytes: bytes.len() as i64,
                    btime_ms: btime,
                    mtime_ms: btime,
                    ..make_asset_row(id, name, "bmp")
                })
            }
        };

        let img_orig = build_wave_bmp(64, 64, 0, false);
        let img_near = build_wave_bmp(48, 48, 6, false);
        let img_secret_near = build_wave_bmp(56, 56, 4, false);
        let img_other = build_wave_bmp(64, 64, 0, true);

        store
            .upsert_assets_batch(
                &[
                    mk_asset("A_ORIG", "orig", &img_orig, "F_PUB", 1000),
                    mk_asset("A_NEAR", "near", &img_near, "F_PUB", 2000),
                    mk_asset("A_SECRET", "secret_near", &img_secret_near, "F_PRIV", 1500),
                    mk_asset("A_DIFF", "diff", &img_other, "F_PUB", 3000),
                ],
                "seed assets",
            )
            .unwrap();
        drop(store);

        let lib = Library::open(&lib_dir, None).unwrap();

        // 1. Full (non-MCP) scan: A_ORIG, A_SECRET, A_NEAR form 1 group of 3; cache written to state_dir/phash/<id>.json
        let r1 = find_similar_duplicates_ex(&lib, 3, 0, Some(&state_dir), false);
        assert_eq!(r1.scanned, 4);
        assert_eq!(r1.hashed, 4);
        assert_eq!(r1.cached, 0);
        assert_eq!(r1.groups.len(), 1);
        assert_eq!(r1.groups[0].count, 3);
        assert_eq!(r1.groups[0].keep, "A_ORIG");
        assert!(crate::phash::phash_cache_path(&state_dir, &lib).is_file());

        // 2. Second scan reuses cache (hashed == 0, cached == 4)
        let r2 = find_similar_duplicates_ex(&lib, 3, 0, Some(&state_dir), false);
        assert_eq!(r2.hashed, 0);
        assert_eq!(r2.cached, 4);
        assert_eq!(r2.groups.len(), 1);

        // 3. MCP context strictly excludes A_SECRET (zero leak in counts or groups!)
        let r_mcp = find_similar_duplicates_ex(&lib, 3, 0, Some(&state_dir), true);
        assert_eq!(r_mcp.scanned, 3);
        assert_eq!(r_mcp.cached, 3);
        assert_eq!(r_mcp.hashed, 0);
        assert_eq!(r_mcp.groups.len(), 1);
        assert_eq!(r_mcp.groups[0].count, 2);
        assert!(!r_mcp.groups[0].ids.iter().any(|id| id == "A_SECRET"));
        let ser = serde_json::to_string(&r_mcp).unwrap();
        assert!(!ser.contains("A_SECRET") && !ser.contains("secret_near"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_cas_o1_dedup_cloud_evicted_and_legacy_fallback() {
        use std::time::{SystemTime, UNIX_EPOCH};
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_w2_cas_dup_{}_{nanos}",
            std::process::id()
        ));
        let lib_dir = base.join("CasDup.trovelib");
        fs::create_dir_all(&base).unwrap();

        let mut store = trove_store::Store::create_managed(&lib_dir, "CasDup").unwrap();
        let payload = b"shared-high-res-asset-payload-0123456789abcdefghijklmnopqrstuvwxyz";
        let sha256_vec = trove_store::sha256_bytes(payload).to_vec();
        let sha256_hex = trove_store::hex_lower(&sha256_vec);
        let prefix_sha1 = {
            use sha1::{Digest, Sha1};
            let mut h = Sha1::new();
            h.update(payload);
            h.finalize().to_vec()
        };

        // 1. Two local CAS-indexed assets (must match in O(1) with hashed == 0!)
        let rel_cas1 = trove_store::managed_media_rel_path("CAS1", "hero_a", "bin");
        let rel_cas2 = trove_store::managed_media_rel_path("CAS2", "hero_b", "bin");
        for rel in [&rel_cas1, &rel_cas2] {
            let p = lib_dir.join("media").join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, payload).unwrap();
        }
        // 2. One cloud-evicted `.icloud` placeholder WITH indexed CAS hash (stub bytes differ!)
        let rel_cloud_cas = "cc/.CAS_CLOUD__hero_cloud.bin.icloud".to_string();
        let p_cloud_cas = lib_dir.join("media").join(&rel_cloud_cas);
        fs::create_dir_all(p_cloud_cas.parent().unwrap()).unwrap();
        fs::write(&p_cloud_cas, b"bplist00-evicted-stub-never-open-me").unwrap();

        // 3. One cloud-evicted `.icloud` placeholder WITHOUT CAS hash (must be skipped safely)
        let rel_cloud_unhashed = "dd/.CLOUD_NOHASH__skip.bin.icloud".to_string();
        let p_cloud_unhashed = lib_dir.join("media").join(&rel_cloud_unhashed);
        fs::create_dir_all(p_cloud_unhashed.parent().unwrap()).unwrap();
        fs::write(&p_cloud_unhashed, b"bplist00-unhashed-stub").unwrap();

        store
            .upsert_assets_batch(
                &[
                    make_upsert(trove_store::AssetRow {
                        rel_path: rel_cas1,
                        size_bytes: payload.len() as i64,
                        btime_ms: 1000,
                        mtime_ms: 1000,
                        content_prefix_sha1: Some(prefix_sha1.clone()),
                        content_sha256: Some(sha256_vec.clone()),
                        ..make_asset_row("CAS1", "hero_a", "bin")
                    }),
                    make_upsert(trove_store::AssetRow {
                        rel_path: rel_cas2,
                        size_bytes: payload.len() as i64,
                        btime_ms: 2000,
                        mtime_ms: 2000,
                        content_prefix_sha1: Some(prefix_sha1.clone()),
                        content_sha256: Some(sha256_vec.clone()),
                        ..make_asset_row("CAS2", "hero_b", "bin")
                    }),
                    make_upsert(trove_store::AssetRow {
                        rel_path: rel_cloud_cas,
                        size_bytes: payload.len() as i64,
                        btime_ms: 3000,
                        mtime_ms: 3000,
                        content_prefix_sha1: Some(prefix_sha1.clone()),
                        content_sha256: Some(sha256_vec.clone()),
                        ..make_asset_row("CAS_CLOUD", "hero_cloud", "bin")
                    }),
                    make_upsert(trove_store::AssetRow {
                        rel_path: rel_cloud_unhashed,
                        size_bytes: payload.len() as i64,
                        btime_ms: 4000,
                        mtime_ms: 4000,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        ..make_asset_row("CLOUD_NOHASH", "skip", "bin")
                    }),
                ],
                "seed cas dup",
            )
            .unwrap();
        drop(store);

        // Pass A: pure O(1) CAS dedup (including cloud-evicted CAS_CLOUD!), 0 disk hashes!
        let lib = Library::open(&lib_dir, None).unwrap();
        let rep_o1 = find_duplicates_ex(&lib, 1, None, false);
        assert_eq!(rep_o1.hashed, 0, "pure CAS bucket must do ZERO disk hashing: {rep_o1:?}");
        assert_eq!(rep_o1.cas_indexed, 3);
        assert_eq!(rep_o1.cloud_cas_matched, 1, "cloud-evicted CAS item must match O(1)");
        assert_eq!(rep_o1.skipped_cloud_evicted, 1, "unhashed cloud placeholder must skip safely");
        assert_eq!(rep_o1.groups.len(), 1);
        assert_eq!(rep_o1.groups[0].count, 3);
        assert_eq!(rep_o1.groups[0].sha256.as_deref(), Some(sha256_hex.as_str()));
        let g1_ids: Vec<&str> = rep_o1.groups[0].items.iter().map(|it| it.id.as_str()).collect();
        assert!(g1_ids.contains(&"CAS1") && g1_ids.contains(&"CAS2") && g1_ids.contains(&"CAS_CLOUD"), "{g1_ids:?}");

        // Pass B: add a legacy unhashed local duplicate into the same size bucket -> mixed fallback matches all 4!
        let mut store2 = trove_store::Store::open_managed(&lib_dir).unwrap();
        let rel_legacy = trove_store::managed_media_rel_path("LEG1", "hero_legacy", "bin");
        let p_legacy = lib_dir.join("media").join(&rel_legacy);
        fs::create_dir_all(p_legacy.parent().unwrap()).unwrap();
        fs::write(&p_legacy, payload).unwrap();
        store2
            .upsert_assets_batch(
                &[make_upsert(trove_store::AssetRow {
                    rel_path: rel_legacy,
                    size_bytes: payload.len() as i64,
                    btime_ms: 5000,
                    mtime_ms: 5000,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    ..make_asset_row("LEG1", "hero_legacy", "bin")
                })],
                "seed legacy local",
            )
            .unwrap();
        drop(store2);

        let lib2 = Library::open(&lib_dir, None).unwrap();
        let rep_mix = find_duplicates_ex(&lib2, 1, None, false);
        assert_eq!(rep_mix.hashed, 1, "only legacy unhashed local asset should touch disk");
        assert_eq!(rep_mix.groups.len(), 1);
        assert_eq!(rep_mix.groups[0].count, 4);
        let g2_ids: Vec<&str> = rep_mix.groups[0].items.iter().map(|it| it.id.as_str()).collect();
        assert!(g2_ids.contains(&"LEG1") && g2_ids.contains(&"CAS_CLOUD"), "{g2_ids:?}");

        let _ = fs::remove_dir_all(&base);
    }
}
