//! Inverted index construction & O(1) delta updates, folder tree / privacy flag caches,
//! MCP-visible projection helpers, and default alive sort cache.

use rayon::prelude::*;
use serde_json::{json, Value};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;
use trove_store::read::FolderPrivacyFlags;

use super::{posting_insert, posting_remove, to_lower_cow, DefaultOrder, FlatFolder, Library, RecordOrder, SummaryStats};
use crate::query::{cmp_items, SortField};
use crate::record::{
    valid_id, ItemRecord, PRIVACY_NO_AI_INDEX, PRIVACY_NO_CLOUD_AI, PRIVACY_NO_MCP,
};

/// Replacing a record at a stable position does not move it in unchanged posting lists.
/// A visibility change must always remove or restore every membership.
#[derive(Default, Clone, Copy)]
pub(super) struct PostingReuse {
    pub folders: bool,
    domain: bool,
    ext: bool,
    tags: bool,
    common_tag_prefix: usize,
}

impl PostingReuse {
    pub fn between(old: &ItemRecord, new: &ItemRecord) -> Self {
        if old.is_deleted != new.is_deleted {
            return Self::default();
        }
        let prefix = old.tags.iter().zip(&new.tags).take_while(|(a, b)| a == b).count();
        Self {
            folders: old.folders == new.folders,
            domain: old.effective_domain() == new.effective_domain(),
            ext: old.ext == new.ext && old.ext_lower == new.ext_lower,
            tags: prefix == old.tags.len() && prefix == new.tags.len(),
            common_tag_prefix: prefix,
        }
    }
}

impl Library {
    pub(super) fn index_delta(&mut self, pos: usize, sign: i8) {
        self.index_delta_ex(pos, sign, PostingReuse::default());
    }

    pub(super) fn index_delta_ex(&mut self, pos: usize, sign: i8, reuse: PostingReuse) {
        let m = &self.records[pos];
        let add = sign > 0;
        let has_orig = m.original.is_some();
        let is_missing = m.is_missing();

        if has_orig {
            if add {
                self.with_original += 1;
            } else {
                self.with_original = self.with_original.saturating_sub(1);
            }
        } else if is_missing {
            if add {
                self.missing_ids.insert(m.id.clone());
            } else {
                self.missing_ids.remove(&m.id);
            }
        }
        if m.thumb.is_none() {
            if add {
                self.no_thumb_file += 1;
                if m.no_thumbnail {
                    self.no_thumb_flagged += 1;
                } else {
                    self.no_thumb_unmarked += 1;
                }
            } else {
                self.no_thumb_file = self.no_thumb_file.saturating_sub(1);
                if m.no_thumbnail {
                    self.no_thumb_flagged = self.no_thumb_flagged.saturating_sub(1);
                } else {
                    self.no_thumb_unmarked = self.no_thumb_unmarked.saturating_sub(1);
                }
            }
        }
        if m.has_hashkey_leak {
            if add {
                self.hashkey_leak += 1;
            } else {
                self.hashkey_leak = self.hashkey_leak.saturating_sub(1);
            }
        }
        if m.is_deleted {
            if add {
                self.deleted_set_idx.insert(pos);
            } else {
                self.deleted_set_idx.remove(&pos);
            }
            return;
        }

        let sz = m.size.unwrap_or(0).max(0) as u64;
        let dom_idx = (m.effective_domain() as usize).min(8);
        let rep_idx = (m.effective_representation() as usize).min(3);
        let pos_u32_v3 = pos as u32;
        if add {
            self.alive_count += 1;
            self.alive_bytes = self.alive_bytes.saturating_add(sz);
            if is_missing {
                self.missing_alive_count += 1;
            }
            let sb = m.star.unwrap_or(0).clamp(0, 5) as usize;
            self.star_counts[sb] += 1;
            if !reuse.domain {
                posting_insert(&mut self.domain_items[dom_idx], pos_u32_v3);
            }
            self.repr_counts[rep_idx] += 1;
        } else {
            self.alive_count = self.alive_count.saturating_sub(1);
            self.alive_bytes = self.alive_bytes.saturating_sub(sz);
            if is_missing {
                self.missing_alive_count = self.missing_alive_count.saturating_sub(1);
            }
            let sb = m.star.unwrap_or(0).clamp(0, 5) as usize;
            self.star_counts[sb] = self.star_counts[sb].saturating_sub(1);
            if !reuse.domain {
                posting_remove(&mut self.domain_items[dom_idx], pos_u32_v3);
            }
            self.repr_counts[rep_idx] = self.repr_counts[rep_idx].saturating_sub(1);
        }

        if !reuse.folders {
            let pos_u32 = pos as u32;
            if m.folders.is_empty() {
                if add {
                    self.unfiled_set.insert(pos);
                } else {
                    self.unfiled_set.remove(&pos);
                }
            } else if m.folders.len() == 1 {
                let fid = &m.folders[0];
                if valid_id(fid) {
                    if add {
                        if let Some(v) = self.folder_items.get_mut(fid) {
                            posting_insert(v, pos_u32);
                        } else {
                            self.folder_items.insert(fid.clone(), vec![pos_u32]);
                        }
                    } else if let Some(v) = self.folder_items.get_mut(fid) {
                        posting_remove(v, pos_u32);
                    }
                }
            } else {
                let mut seen_f = HashSet::with_capacity(m.folders.len());
                for fid in &m.folders {
                    if valid_id(fid) && seen_f.insert(fid.as_str()) {
                        if add {
                            if let Some(v) = self.folder_items.get_mut(fid) {
                                posting_insert(v, pos_u32);
                            } else {
                                self.folder_items.insert(fid.clone(), vec![pos_u32]);
                            }
                        } else if let Some(v) = self.folder_items.get_mut(fid) {
                            posting_remove(v, pos_u32);
                        }
                    }
                }
            }
        }

        if !reuse.tags {
            let pos_u32 = pos as u32;
            if m.tags.is_empty() {
                if add {
                    self.untagged_set.insert(pos);
                } else {
                    self.untagged_set.remove(&pos);
                }
            } else {
                let use_linear = m.tags.len() <= 4;
                let mut seen_t: HashSet<Cow<'_, str>> = if use_linear {
                    HashSet::new()
                } else {
                    HashSet::with_capacity(m.tags.len())
                };
                for (idx_t, t) in m.tags.iter().enumerate() {
                    let tl = to_lower_cow(t);
                    if use_linear {
                        if m.tags[..idx_t]
                            .iter()
                            .any(|prev| to_lower_cow(prev).as_ref() == tl.as_ref())
                        {
                            continue;
                        }
                    } else if !seen_t.insert(tl.clone()) {
                        continue;
                    }
                    // Include the prefix in duplicate detection even when its postings stay put.
                    if idx_t < reuse.common_tag_prefix {
                        continue;
                    }
                    let tl_str = tl.as_ref();
                    if add {
                        if let Some(c) = self.tag_counts.get_mut(t) {
                            *c += 1;
                        } else {
                            self.tag_counts.insert(t.clone(), 1);
                        }
                        if !self.tag_names.contains_key(tl_str) {
                            self.tag_names.insert(tl_str.to_string(), t.clone());
                        }
                        if let Some(v) = self.tag_items.get_mut(tl_str) {
                            posting_insert(v, pos_u32);
                        } else {
                            self.tag_items.insert(tl_str.to_string(), vec![pos_u32]);
                        }
                    } else {
                        if let Some(c) = self.tag_counts.get_mut(t) {
                            if *c <= 1 {
                                self.tag_counts.remove(t);
                            } else {
                                *c -= 1;
                            }
                        }
                        let empty_s = if let Some(v) = self.tag_items.get_mut(tl_str) {
                            posting_remove(v, pos_u32);
                            v.is_empty()
                        } else {
                            false
                        };
                        if empty_s {
                            self.tag_items.remove(tl_str);
                            self.tag_names.remove(tl_str);
                        }
                    }
                }
            }
        }

        if !reuse.ext {
            let ek = if m.ext.is_empty() { "?" } else { m.ext.as_str() };
            let el = m.ext_lower.as_str();
            let pos_u32 = pos as u32;
            if add {
                if let Some(c) = self.exts.get_mut(ek) {
                    *c += 1;
                } else {
                    self.exts.insert(ek.to_string(), 1);
                }
                if !el.is_empty() {
                    if let Some(v) = self.ext_items.get_mut(el) {
                        if v.last().copied().is_none_or(|last| last < pos_u32) {
                            v.push(pos_u32);
                        } else if let Err(ins) = v.binary_search(&pos_u32) {
                            v.insert(ins, pos_u32);
                        }
                    } else {
                        self.ext_items.insert(el.to_string(), vec![pos_u32]);
                    }
                }
            } else {
                if let Some(c) = self.exts.get_mut(ek) {
                    if *c <= 1 {
                        self.exts.remove(ek);
                    } else {
                        *c -= 1;
                    }
                }
                if !el.is_empty() {
                    let empty_e = if let Some(v) = self.ext_items.get_mut(el) {
                        if let Ok(i) = v.binary_search(&pos_u32) {
                            v.remove(i);
                        }
                        v.is_empty()
                    } else {
                        false
                    };
                    if empty_e {
                        self.ext_items.remove(el);
                    }
                }
            }
        }
    }

    #[inline]
    pub(super) fn compute_color_key(m: &ItemRecord) -> u32 {
        match m.first_palette_color.or_else(|| m.palettes.first().map(|p| p.0)) {
            Some(rgb) => trove_types::color_sort_key(rgb),
            None => u32::MAX,
        }
    }

    pub(super) fn sync_pos_aux(&mut self, pos: usize) {
        let n = self.records.len();
        if self.color_keys.len() < n {
            self.color_keys.resize(n, u32::MAX);
        }
        if self.tone_sigs.len() < n {
            self.tone_sigs
                .resize(n, crate::tone_optics::ToneColorSig::default());
        }
        let m = &self.records[pos];
        self.color_keys[pos] = Self::compute_color_key(m);
        if !self.tone_sigs[pos].is_pixel_exact() {
            self.tone_sigs[pos] = crate::tone_optics::approx_tone_sig_from_palettes(
                &m.palettes,
                m.first_palette_color,
            );
        }
    }

    pub fn reindex(&mut self) {
        self.reindex_inner(false);
    }

    pub(super) fn reindex_inner(&mut self, reuse_id_to_idx: bool) {
        self.all_indices.clear();
        self.all_indices.shrink_to_fit();
        if !reuse_id_to_idx {
            self.id_to_idx.clear();
        }
        self.folder_items.clear();
        self.tag_counts.clear();
        self.tag_names.clear();
        self.tag_items.clear();
        self.exts.clear();
        self.ext_items.clear();
        for dv in &mut self.domain_items {
            dv.clear();
        }
        self.repr_counts = [0; 4];
        self.deleted_set_idx.clear();
        self.untagged_set.clear();
        self.unfiled_set.clear();
        self.missing_ids.clear();

        let n = self.records.len();
        if !reuse_id_to_idx {
            self.id_to_idx.reserve(n);
        }
        self.color_keys.resize(n, u32::MAX);
        self.tone_sigs
            .resize(n, crate::tone_optics::ToneColorSig::default());

        self.alive_count = 0;
        self.alive_bytes = 0;
        self.missing_alive_count = 0;
        self.star_counts = [0; 6];
        self.no_thumb_file = 0;
        self.no_thumb_flagged = 0;
        self.no_thumb_unmarked = 0;
        self.hashkey_leak = 0;
        self.with_original = 0;

        if n < 2000 {
            for pos in 0..n {
                self.records[pos].order_pos = pos;
                if !reuse_id_to_idx {
                    let id = self.records[pos].id.clone();
                    self.id_to_idx.insert(id, pos);
                }
                self.sync_pos_aux(pos);
                self.index_delta(pos, 1);
            }
        } else {
            // Unified 2-pass bulk reindex for 2k–500k libraries:
            // `>= 10k` shards disjoint `&[ItemRecord]` chunks across Rayon workers and concatenates
            // sorted per-shard `Vec<u32>` posting lists; `2k..10k` uses one shard moved straight into `self`.
            if !reuse_id_to_idx {
                for (pos, rec) in self.records.iter().enumerate() {
                    self.id_to_idx.insert(rec.id.clone(), pos);
                }
            }
            for (pos, rec) in self.records.iter_mut().enumerate() {
                rec.order_pos = pos;
            }

            #[derive(Default)]
            struct ReindexShard {
                color_keys: Vec<u32>,
                tone_sigs: Vec<crate::tone_optics::ToneColorSig>,
                alive_count: usize,
                alive_bytes: u64,
                missing_alive_count: usize,
                star_counts: [usize; 6],
                no_thumb_file: usize,
                no_thumb_flagged: usize,
                no_thumb_unmarked: usize,
                hashkey_leak: usize,
                with_original: usize,
                missing_ids: Vec<String>,
                deleted: Vec<usize>,
                unfiled: Vec<usize>,
                untagged: Vec<usize>,
                folder_vecs: HashMap<String, Vec<u32>>,
                tag_counts: HashMap<String, usize>,
                tag_names: HashMap<String, String>,
                tag_vecs: HashMap<String, Vec<u32>>,
                exts: HashMap<String, usize>,
                ext_vecs: HashMap<String, Vec<u32>>,
                domain_vecs: [Vec<u32>; 9],
                repr_counts: [usize; 4],
            }

            impl ReindexShard {
                fn with_len(len: usize) -> Self {
                    Self {
                        color_keys: Vec::with_capacity(len),
                        tone_sigs: Vec::with_capacity(len),
                        folder_vecs: HashMap::with_capacity(32),
                        tag_counts: HashMap::with_capacity(64),
                        tag_names: HashMap::with_capacity(64),
                        tag_vecs: HashMap::with_capacity(64),
                        exts: HashMap::with_capacity(16),
                        ext_vecs: HashMap::with_capacity(16),
                        ..Default::default()
                    }
                }

                #[inline]
                fn push_pos(
                    map: &mut HashMap<String, Vec<u32>>,
                    key: &str,
                    init_cap: usize,
                    pos_u32: u32,
                ) {
                    if let Some(v) = map.get_mut(key) {
                        v.push(pos_u32);
                    } else {
                        let mut v = Vec::with_capacity(init_cap);
                        v.push(pos_u32);
                        map.insert(key.to_string(), v);
                    }
                }

                #[inline]
                fn push_record(&mut self, pos: usize, m: &ItemRecord) {
                    let pos_u32 = pos as u32;
                    self.color_keys.push(Library::compute_color_key(m));
                    self.tone_sigs
                        .push(crate::tone_optics::approx_tone_sig_from_palettes(
                            &m.palettes,
                            m.first_palette_color,
                        ));
                    let has_orig = m.original.is_some();
                    let is_missing = m.is_missing();
                    if has_orig {
                        self.with_original += 1;
                    } else if is_missing {
                        self.missing_ids.push(m.id.clone());
                    }
                    if m.thumb.is_none() {
                        self.no_thumb_file += 1;
                        if m.no_thumbnail {
                            self.no_thumb_flagged += 1;
                        } else {
                            self.no_thumb_unmarked += 1;
                        }
                    }
                    if m.has_hashkey_leak {
                        self.hashkey_leak += 1;
                    }
                    if m.is_deleted {
                        self.deleted.push(pos);
                        return;
                    }
                    self.alive_count += 1;
                    self.alive_bytes =
                        self.alive_bytes.saturating_add(m.size.unwrap_or(0).max(0) as u64);
                    if is_missing {
                        self.missing_alive_count += 1;
                    }
                    self.star_counts[m.star.unwrap_or(0).clamp(0, 5) as usize] += 1;
                    self.domain_vecs[(m.effective_domain() as usize).min(8)].push(pos_u32);
                    self.repr_counts[(m.effective_representation() as usize).min(3)] += 1;

                    if m.folders.is_empty() {
                        self.unfiled.push(pos);
                    } else if m.folders.len() == 1 {
                        let fid = &m.folders[0];
                        if valid_id(fid) {
                            Self::push_pos(&mut self.folder_vecs, fid.as_str(), 64, pos_u32);
                        }
                    } else {
                        let mut seen_f = HashSet::with_capacity(m.folders.len());
                        for fid in &m.folders {
                            if valid_id(fid) && seen_f.insert(fid.as_str()) {
                                Self::push_pos(&mut self.folder_vecs, fid.as_str(), 64, pos_u32);
                            }
                        }
                    }

                    if m.tags.is_empty() {
                        self.untagged.push(pos);
                    } else {
                        let use_linear = m.tags.len() <= 4;
                        let mut seen_t: HashSet<Cow<'_, str>> = if use_linear {
                            HashSet::new()
                        } else {
                            HashSet::with_capacity(m.tags.len())
                        };
                        for (idx_t, t) in m.tags.iter().enumerate() {
                            let tl = to_lower_cow(t);
                            if use_linear {
                                if m.tags[..idx_t]
                                    .iter()
                                    .any(|prev| to_lower_cow(prev).as_ref() == tl.as_ref())
                                {
                                    continue;
                                }
                            } else if !seen_t.insert(tl.clone()) {
                                continue;
                            }
                            if let Some(c) = self.tag_counts.get_mut(t.as_str()) {
                                *c += 1;
                            } else {
                                self.tag_counts.insert(t.clone(), 1);
                            }
                            if let Some(v) = self.tag_vecs.get_mut(tl.as_ref()) {
                                v.push(pos_u32);
                            } else {
                                let tl_owned = tl.into_owned();
                                self.tag_names.insert(tl_owned.clone(), t.clone());
                                let mut v = Vec::with_capacity(64);
                                v.push(pos_u32);
                                self.tag_vecs.insert(tl_owned, v);
                            }
                        }
                    }

                    let ek = if m.ext.is_empty() { "?" } else { m.ext.as_str() };
                    if let Some(c) = self.exts.get_mut(ek) {
                        *c += 1;
                    } else {
                        self.exts.insert(ek.to_string(), 1);
                    }
                    let el = m.ext_lower.as_str();
                    if !el.is_empty() {
                        Self::push_pos(&mut self.ext_vecs, el, 256, pos_u32);
                    }
                }
            }

            let shards: Vec<ReindexShard> = if n >= 10_000 {
                let n_workers = rayon::current_num_threads().clamp(2, 6);
                let chunk_sz = ((n + n_workers - 1) / n_workers).max(2048);
                self.records
                    .par_chunks(chunk_sz)
                    .enumerate()
                    .map(|(chunk_i, slice)| {
                        let base = chunk_i * chunk_sz;
                        let mut sh = ReindexShard::with_len(slice.len());
                        for (local_i, m) in slice.iter().enumerate() {
                            sh.push_record(base + local_i, m);
                        }
                        sh
                    })
                    .collect()
            } else {
                let mut sh = ReindexShard::with_len(n);
                for (pos, m) in self.records.iter().enumerate() {
                    sh.push_record(pos, m);
                }
                vec![sh]
            };

            if shards.len() == 1 {
                let sh = shards.into_iter().next().unwrap();
                self.color_keys = sh.color_keys;
                self.tone_sigs = sh.tone_sigs;
                self.alive_count = sh.alive_count;
                self.alive_bytes = sh.alive_bytes;
                self.missing_alive_count = sh.missing_alive_count;
                self.star_counts = sh.star_counts;
                self.no_thumb_file = sh.no_thumb_file;
                self.no_thumb_flagged = sh.no_thumb_flagged;
                self.no_thumb_unmarked = sh.no_thumb_unmarked;
                self.hashkey_leak = sh.hashkey_leak;
                self.with_original = sh.with_original;
                self.missing_ids.extend(sh.missing_ids);
                self.deleted_set_idx.extend(sh.deleted);
                self.unfiled_set.extend(sh.unfiled);
                self.untagged_set.extend(sh.untagged);
                self.tag_counts = sh.tag_counts;
                self.tag_names = sh.tag_names;
                self.exts = sh.exts;
                self.domain_items = sh.domain_vecs;
                self.repr_counts = sh.repr_counts;
                for (dst, src) in [
                    (&mut self.ext_items, sh.ext_vecs),
                    (&mut self.folder_items, sh.folder_vecs),
                    (&mut self.tag_items, sh.tag_vecs),
                ] {
                    dst.reserve(src.len());
                    for (k, mut v) in src {
                        v.shrink_to_fit();
                        dst.insert(k, v);
                    }
                }
            } else {
                self.color_keys.clear();
                self.color_keys.reserve_exact(n);
                self.tone_sigs.clear();
                self.tone_sigs.reserve_exact(n);

                let mut merged_folders: HashMap<String, Vec<Vec<u32>>> = HashMap::new();
                let mut merged_tags: HashMap<String, Vec<Vec<u32>>> = HashMap::new();
                let mut merged_exts: HashMap<String, Vec<Vec<u32>>> = HashMap::new();

                for sh in shards {
                    self.color_keys.extend(sh.color_keys);
                    self.tone_sigs.extend(sh.tone_sigs);
                    self.alive_count += sh.alive_count;
                    self.alive_bytes = self.alive_bytes.saturating_add(sh.alive_bytes);
                    self.missing_alive_count += sh.missing_alive_count;
                    for i in 0..6 {
                        self.star_counts[i] += sh.star_counts[i];
                    }
                    self.no_thumb_file += sh.no_thumb_file;
                    self.no_thumb_flagged += sh.no_thumb_flagged;
                    self.no_thumb_unmarked += sh.no_thumb_unmarked;
                    self.hashkey_leak += sh.hashkey_leak;
                    self.with_original += sh.with_original;
                    self.missing_ids.extend(sh.missing_ids);
                    self.deleted_set_idx.extend(sh.deleted);
                    self.unfiled_set.extend(sh.unfiled);
                    self.untagged_set.extend(sh.untagged);

                    for (k, v) in sh.folder_vecs {
                        merged_folders.entry(k).or_default().push(v);
                    }
                    for (k, c) in sh.tag_counts {
                        *self.tag_counts.entry(k).or_insert(0) += c;
                    }
                    for (k, nm) in sh.tag_names {
                        self.tag_names.entry(k).or_insert(nm);
                    }
                    for (k, v) in sh.tag_vecs {
                        merged_tags.entry(k).or_default().push(v);
                    }
                    for (k, c) in sh.exts {
                        *self.exts.entry(k).or_insert(0) += c;
                    }
                    for (k, v) in sh.ext_vecs {
                        merged_exts.entry(k).or_default().push(v);
                    }
                    for i in 0..9 {
                        self.domain_items[i].extend_from_slice(&sh.domain_vecs[i]);
                    }
                    for i in 0..4 {
                        self.repr_counts[i] += sh.repr_counts[i];
                    }
                }

                // Shards are in strictly ascending `base` order -> concatenation yields sorted exact-capacity Vec<u32>.
                fn concat_parts(parts: Vec<Vec<u32>>) -> Vec<u32> {
                    if parts.len() == 1 {
                        let mut v = parts.into_iter().next().unwrap();
                        v.shrink_to_fit();
                        return v;
                    }
                    let total_len: usize = parts.iter().map(Vec::len).sum();
                    let mut v = Vec::with_capacity(total_len);
                    for p in parts {
                        v.extend_from_slice(&p);
                    }
                    v
                }

                for (dst, merged) in [
                    (&mut self.ext_items, merged_exts),
                    (&mut self.folder_items, merged_folders),
                    (&mut self.tag_items, merged_tags),
                ] {
                    dst.reserve(merged.len());
                    for (k, parts) in merged {
                        dst.insert(k, concat_parts(parts));
                    }
                }
            }

            self.deleted_set_idx.shrink_to_fit();
            self.unfiled_set.shrink_to_fit();
            self.untagged_set.shrink_to_fit();
        }

        self.id_to_idx.shrink_to_fit();
        self.records.shrink_to_fit();
        self.color_keys.shrink_to_fit();
        self.tone_sigs.shrink_to_fit();
        self.tone_index_loaded = false;
        self.load_tone_index_overlay();

        self.default_order_cache = OnceLock::new();
        self.rebuild_folder_caches();
        self.rev += 1;
        self.record_rev_delta(Vec::new(), true);
    }

    /// Compute an item's effective fail-closed privacy bitmask from its own base bitmask and
    /// all containing folders' effective privacy flags (`ai_indexing_allowed`, `mcp_visible`, `cloud_ai_allowed`).
    pub fn calc_privacy_flags(
        base: u8,
        folders: &[String],
        folder_privacy: &HashMap<String, FolderPrivacyFlags>,
    ) -> u8 {
        let mut flags = base;
        for fid in folders {
            if let Some(pf) = folder_privacy.get(fid) {
                if !pf.ai_indexing_allowed {
                    flags |= PRIVACY_NO_AI_INDEX;
                }
                if !pf.mcp_visible {
                    flags |= PRIVACY_NO_MCP;
                }
                if !pf.cloud_ai_allowed {
                    flags |= PRIVACY_NO_CLOUD_AI;
                }
            }
        }
        flags
    }

    pub fn rebuild_folder_caches(&mut self) {
        let mut nodes_map = HashMap::new();
        let mut names_map = HashMap::new();
        let mut name_to_id = HashMap::new();
        let mut flat_list = Vec::new();
        let mut privacy_map: HashMap<String, FolderPrivacyFlags> = HashMap::new();
        let folder_items = &self.folder_items;

        #[allow(clippy::too_many_arguments)]
        fn walk(
            nodes: &[Value],
            depth: usize,
            anc_ai: bool,
            anc_mcp: bool,
            anc_cloud: bool,
            nodes_map: &mut HashMap<String, Value>,
            names_map: &mut HashMap<String, String>,
            name_to_id: &mut HashMap<String, String>,
            flat_list: &mut Vec<FlatFolder>,
            privacy_map: &mut HashMap<String, FolderPrivacyFlags>,
            folder_items: &HashMap<String, Vec<u32>>,
        ) -> HashSet<usize> {
            let mut union_ids = HashSet::new();
            for n in nodes {
                let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let name = n.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let source = n
                    .get("source")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("virtual")
                    .to_string();
                let fs_rel_dir = n
                    .get("fsRelDir")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let own_ai = n
                    .get("aiIndexingAllowed")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let own_mcp = n
                    .get("mcpVisible")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let own_cloud = n
                    .get("cloudAiAllowed")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                // Fail-closed downward inheritance: any ancestor restriction overrides descendants.
                let eff_ai = anc_ai && own_ai;
                let eff_mcp = anc_mcp && own_mcp;
                let eff_cloud = anc_cloud && own_cloud;

                if !fid.is_empty() {
                    nodes_map.insert(fid.clone(), n.clone());
                    names_map.insert(fid.clone(), name.clone());
                    privacy_map.insert(
                        fid.clone(),
                        FolderPrivacyFlags {
                            ai_indexing_allowed: eff_ai,
                            mcp_visible: eff_mcp,
                            cloud_ai_allowed: eff_cloud,
                        },
                    );
                    let low = name.to_lowercase();
                    if !low.is_empty() {
                        name_to_id.entry(low).or_insert_with(|| fid.clone());
                    }
                }
                let own_slice = folder_items.get(&fid).map(Vec::as_slice);
                let own_len = own_slice.map(|s| s.len()).unwrap_or(0);
                let slot = flat_list.len();
                flat_list.push(FlatFolder {
                    id: fid.clone(),
                    name,
                    depth,
                    count: own_len,
                    own: own_len,
                    source,
                    fs_rel_dir,
                });
                let children = n
                    .get("children")
                    .and_then(|v| v.as_array())
                    .filter(|ch| !ch.is_empty());
                if let Some(ch) = children {
                    let mut sub_ids: HashSet<usize> = own_slice
                        .map(|s| s.iter().map(|&i| i as usize).collect())
                        .unwrap_or_default();
                    let cids = walk(
                        ch,
                        depth + 1,
                        eff_ai,
                        eff_mcp,
                        eff_cloud,
                        nodes_map,
                        names_map,
                        name_to_id,
                        flat_list,
                        privacy_map,
                        folder_items,
                    );
                    sub_ids.extend(cids);
                    flat_list[slot].count = sub_ids.len();
                    if depth > 0 {
                        union_ids.extend(sub_ids);
                    }
                } else if depth > 0 {
                    if let Some(os) = own_slice {
                        union_ids.extend(os.iter().map(|&i| i as usize));
                    }
                }
            }
            union_ids
        }

        walk(
            &self.folders,
            0,
            true,
            true,
            true,
            &mut nodes_map,
            &mut names_map,
            &mut name_to_id,
            &mut flat_list,
            &mut privacy_map,
            folder_items,
        );
        self.folder_nodes = nodes_map;
        self.folder_names = names_map;
        self.folder_name_to_id = name_to_id;
        self.flat_folders = flat_list;
        self.folder_privacy = privacy_map;
        if self.vault_folder_ids.is_empty() {
            self.effective_vault_folder_ids.clear();
        } else {
            let mut expanded = HashSet::with_capacity(self.vault_folder_ids.len());
            for fid in &self.vault_folder_ids {
                expanded.extend(self.descendants(fid));
            }
            self.effective_vault_folder_ids = expanded;
        }

        // Propagate fail-closed folder privacy onto every asset across multi-folder membership.
        // Fast path: when no folder restricts AI/MCP/Cloud visibility, skip all per-item HashMap lookups!
        let any_restricted = self
            .folder_privacy
            .values()
            .any(|p| !p.ai_indexing_allowed || !p.mcp_visible || !p.cloud_ai_allowed);
        if !any_restricted {
            for rec in &mut self.records {
                if rec.privacy_flags != rec.base_privacy_flags {
                    rec.privacy_flags = rec.base_privacy_flags;
                    rec.brief_json_cache = OnceLock::new();
                }
            }
        } else {
            for rec in &mut self.records {
                let next = Self::calc_privacy_flags(
                    rec.base_privacy_flags,
                    &rec.folders,
                    &self.folder_privacy,
                );
                if rec.privacy_flags != next {
                    rec.privacy_flags = next;
                    rec.brief_json_cache = OnceLock::new();
                }
            }
        }
    }

    #[inline]
    pub fn is_folder_in_vault(&self, fid: &str) -> bool {
        !self.effective_vault_folder_ids.is_empty()
            && self.effective_vault_folder_ids.contains(fid)
    }

    #[inline]
    pub fn is_item_in_vault(&self, rec: &ItemRecord) -> bool {
        !self.effective_vault_folder_ids.is_empty()
            && rec
                .folders
                .iter()
                .any(|fid| self.effective_vault_folder_ids.contains(fid))
    }

    #[inline]
    pub fn is_rec_mcp_hidden(&self, rec: &ItemRecord) -> bool {
        rec.no_mcp() || self.is_item_in_vault(rec)
    }

    #[inline]
    pub fn is_folder_mcp_visible(&self, fid: &str) -> bool {
        !self.is_folder_in_vault(fid)
            && self
                .folder_privacy
                .get(fid)
                .map(|p| p.mcp_visible)
                .unwrap_or(true)
    }

    #[inline]
    pub fn is_folder_ai_allowed(&self, fid: &str) -> bool {
        self.folder_privacy
            .get(fid)
            .map(|p| p.ai_indexing_allowed)
            .unwrap_or(true)
    }

    #[inline]
    pub fn is_item_mcp_visible(&self, idx: usize) -> bool {
        self.records
            .get(idx)
            .is_some_and(|r| !self.is_rec_mcp_hidden(r))
    }

    /// Return a cloned folder tree strictly pruned of any `mcp_visible = 0` or private vault folder and its subtree.
    pub fn mcp_visible_folders_tree(&self) -> Vec<Value> {
        fn prune(
            nodes: &[Value],
            privacy: &HashMap<String, FolderPrivacyFlags>,
            vault_ids: &HashSet<String>,
        ) -> Vec<Value> {
            let mut out = Vec::new();
            for n in nodes {
                let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("");
                if !fid.is_empty()
                    && (vault_ids.contains(fid)
                        || privacy.get(fid).is_some_and(|p| !p.mcp_visible))
                {
                    continue;
                }
                let mut cloned = n.clone();
                if let Some(obj) = cloned.as_object_mut() {
                    if let Some(ch) = obj.get("children").and_then(|v| v.as_array()) {
                        let next_ch = prune(ch, privacy, vault_ids);
                        obj.insert("children".into(), Value::Array(next_ch));
                    }
                }
                out.push(cloned);
            }
            out
        }
        prune(
            &self.folders,
            &self.folder_privacy,
            &self.effective_vault_folder_ids,
        )
    }

    /// Compute flat folder list strictly excluding `mcp_visible = 0` folders and counting only
    /// MCP-visible alive items (zero information leakage even via ancestor counts).
    pub fn mcp_visible_flat_folders(&self) -> Vec<FlatFolder> {
        let tree = self.mcp_visible_folders_tree();
        let mut flat = Vec::new();

        fn walk_mcp(
            nodes: &[Value],
            depth: usize,
            lib: &Library,
            flat: &mut Vec<FlatFolder>,
        ) -> HashSet<usize> {
            let mut union_ids = HashSet::new();
            for n in nodes {
                let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let name = n.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let source = n
                    .get("source")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("virtual")
                    .to_string();
                let fs_rel_dir = n
                    .get("fsRelDir")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let own_ids: HashSet<usize> = lib
                    .folder_items
                    .get(&fid)
                    .map(|s| {
                        s.iter()
                            .map(|&i| i as usize)
                            .filter(|&i| lib.records.get(i).is_some_and(|r| !lib.is_rec_mcp_hidden(r)))
                            .collect()
                    })
                    .unwrap_or_default();
                let slot = flat.len();
                flat.push(FlatFolder {
                    id: fid,
                    name,
                    depth,
                    count: 0,
                    own: own_ids.len(),
                    source,
                    fs_rel_dir,
                });
                let mut sub = own_ids;
                if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
                    if !ch.is_empty() {
                        sub.extend(walk_mcp(ch, depth + 1, lib, flat));
                    }
                }
                flat[slot].count = sub.len();
                union_ids.extend(sub);
            }
            union_ids
        }

        walk_mcp(&tree, 0, self, &mut flat);
        flat
    }

    /// Compute `(visible_tags_json, visible_tag_counts)` strictly over MCP-visible alive items.
    pub fn mcp_tags_summary(&self) -> (Vec<Value>, HashMap<String, usize>) {
        let mut counts_by_low: HashMap<String, (String, usize)> = HashMap::new();
        for m in &self.records {
            if m.is_deleted || self.is_rec_mcp_hidden(m) {
                continue;
            }
            let mut seen: HashSet<Cow<'_, str>> = HashSet::new();
            for t in &m.tags {
                let tl = to_lower_cow(t);
                if seen.insert(tl.clone()) {
                    let e = counts_by_low
                        .entry(tl.into_owned())
                        .or_insert_with(|| (t.clone(), 0));
                    e.1 += 1;
                }
            }
        }
        let mut raw_counts = HashMap::with_capacity(counts_by_low.len());
        let mut out: Vec<(String, usize)> = Vec::with_capacity(counts_by_low.len());
        for (_, (name, cnt)) in counts_by_low {
            raw_counts.insert(name.clone(), cnt);
            out.push((name, cnt));
        }
        out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        let rows = out
            .into_iter()
            .map(|(n, c)| json!({"name": n, "count": c}))
            .collect();
        (rows, raw_counts)
    }

    /// Compute extension distribution strictly over MCP-visible alive items.
    pub fn mcp_exts_counts(&self) -> HashMap<String, usize> {
        let mut out: HashMap<String, usize> = HashMap::new();
        for m in &self.records {
            if m.is_deleted || self.is_rec_mcp_hidden(m) {
                continue;
            }
            let ek = if m.ext.is_empty() { "?" } else { m.ext.as_str() };
            *out.entry(ek.to_string()).or_insert(0) += 1;
        }
        out
    }

    /// Format non-zero domain and representation count buckets into canonical JSON rows
    /// (`{"code", "key", "label", "count"}`), skipping `AssetDomain::Unknown`.
    pub fn domain_rep_counts_json(
        dom_counts: &[usize],
        rep_counts: &[usize],
    ) -> (Vec<Value>, Vec<Value>) {
        use trove_types::{
            AssetDomain, AssetRepresentation, ASSET_DOMAIN_ORDER, ASSET_REPRESENTATION_COUNT,
        };
        let domains = ASSET_DOMAIN_ORDER
            .iter()
            .copied()
            .filter(|&d| d != AssetDomain::Unknown)
            .filter_map(|d| {
                let c = dom_counts.get(d as usize).copied().unwrap_or(0);
                (c > 0).then(|| json!({"code": d as u8, "key": d.key(), "label": d.label_zh(), "count": c}))
            })
            .collect();
        let reps = (0..ASSET_REPRESENTATION_COUNT)
            .filter_map(|i| {
                let c = rep_counts.get(i).copied().unwrap_or(0);
                if c > 0 {
                    let r = AssetRepresentation::from_u8(i as u8);
                    Some(json!({"code": r as u8, "key": r.key(), "label": r.label_zh(), "count": c}))
                } else {
                    None
                }
            })
            .collect();
        (domains, reps)
    }

    /// Compute non-zero alive `(domain_counts, representation_counts)` JSON summaries,
    /// optionally filtering out MCP-hidden items.
    pub fn domain_rep_counts(&self, mcp_context: bool) -> (Vec<Value>, Vec<Value>) {
        use trove_types::{ASSET_DOMAIN_COUNT, ASSET_REPRESENTATION_COUNT};
        let mut dom = [0usize; ASSET_DOMAIN_COUNT];
        let mut rep = [0usize; ASSET_REPRESENTATION_COUNT];
        for m in &self.records {
            if m.is_deleted || (mcp_context && self.is_rec_mcp_hidden(m)) {
                continue;
            }
            let (d, r) = trove_types::unpack_domain_repr(m.domain_repr);
            if (d as usize) < dom.len() {
                dom[d as usize] += 1;
            }
            if (r as usize) < rep.len() {
                rep[r as usize] += 1;
            }
        }
        Self::domain_rep_counts_json(&dom, &rep)
    }

    /// Compute `(total_visible_items, alive_visible_items, missing_alive_visible_items)`.
    pub fn mcp_item_counts(&self) -> (usize, usize, usize) {
        let mut total = 0usize;
        let mut alive = 0usize;
        let mut missing_alive = 0usize;
        for m in &self.records {
            if self.is_rec_mcp_hidden(m) {
                continue;
            }
            total += 1;
            if !m.is_deleted {
                alive += 1;
                if m.is_missing() {
                    missing_alive += 1;
                }
            }
        }
        (total, alive, missing_alive)
    }

    /// Compute `SummaryStats` strictly excluding `PRIVACY_NO_MCP` items & hidden/vault folders.
    pub fn mcp_summary_stats(&self) -> SummaryStats {
        let mut items = 0usize;
        let mut deleted = 0usize;
        let mut no_thumb_file = 0usize;
        let mut no_thumb_flagged = 0usize;
        let mut no_thumb_unmarked = 0usize;
        let mut hashkey_leak = 0usize;
        let mut with_original = 0usize;
        for m in &self.records {
            if self.is_rec_mcp_hidden(m) {
                continue;
            }
            items += 1;
            if m.is_deleted {
                deleted += 1;
            }
            if m.original.is_some() {
                with_original += 1;
            }
            if m.thumb.is_none() {
                no_thumb_file += 1;
                if m.no_thumbnail {
                    no_thumb_flagged += 1;
                } else {
                    no_thumb_unmarked += 1;
                }
            }
            if m.has_hashkey_leak {
                hashkey_leak += 1;
            }
        }
        let (_, tag_counts) = self.mcp_tags_summary();
        let folders = self.mcp_visible_flat_folders().len();
        SummaryStats {
            path: self.path.to_string_lossy().into_owned(),
            name: self.name.clone(),
            items,
            deleted,
            no_thumb_file,
            no_thumb_flagged,
            no_thumb_unmarked,
            hashkey_leak,
            with_original,
            distinct_tags: tag_counts.len(),
            folders,
            corrupt: self.corrupt.iter().take(5).cloned().collect(),
        }
    }

    pub fn descendants(&self, fid: &str) -> HashSet<String> {
        let mut ids = HashSet::new();
        ids.insert(fid.to_string());
        let mut stack = vec![fid.to_string()];
        while let Some(cur) = stack.pop() {
            let Some(node) = self.folder_nodes.get(&cur) else {
                continue;
            };
            if let Some(ch) = node.get("children").and_then(|v| v.as_array()) {
                for c in ch {
                    if let Some(cid) = c.get("id").and_then(|v| v.as_str()) {
                        if ids.insert(cid.to_string()) {
                            stack.push(cid.to_string());
                        }
                    }
                }
            }
        }
        ids
    }

    pub fn folder_scope(&self, raw: &str) -> HashSet<String> {
        let r = raw.trim();
        if r.is_empty() {
            return HashSet::new();
        }
        if self.folder_nodes.contains_key(r) {
            return self.descendants(r);
        }
        if let Some(fid) = self.folder_name_to_id.get(&r.to_lowercase()) {
            return self.descendants(fid);
        }
        HashSet::new()
    }

    pub(crate) fn cached_default_order(&self) -> Option<&DefaultOrder> {
        self.default_order_cache.get()
    }

    pub fn default_alive_indices(&self) -> &[usize] {
        &self.default_order().indices
    }

    pub(crate) fn default_order(&self) -> &DefaultOrder {
        self.default_order_cache.get_or_init(|| {
            let mut alive: Vec<usize> = (0..self.records.len())
                .filter(|&i| !self.records[i].is_deleted)
                .collect();
            alive.sort_by(|&a, &b| {
                cmp_items(&self.records[a], &self.records[b], SortField::Btime, false)
                    .then_with(|| a.cmp(&b))
            });
            let record_order = if alive.is_sorted() {
                RecordOrder::Forward
            } else if alive.is_sorted_by(|a, b| a > b) {
                RecordOrder::Reverse
            } else {
                RecordOrder::Mixed
            };
            DefaultOrder { indices: alive, record_order }
        })
    }
}
