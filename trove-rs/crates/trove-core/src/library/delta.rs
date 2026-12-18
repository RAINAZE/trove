//! O(K) incremental delta synchronization (`sync_from_store_delta`, `apply_delta_batch`),
//! O(1) swap-remove, batch record application, rename, and item drop operations.

use rayon::prelude::*;
use std::collections::HashSet;
use std::fs;
use std::path::Path;
use std::sync::OnceLock;
use trove_store::read::{
    extract_c2pa_summary_from_meta_json, AssetAiEnrichmentRow, AssetQualityRow, C2paSummary,
    RevLinkSummary, WatchStat,
};
use trove_store::{HistoryState, Store, StoreError, StoreResult};

use super::reindex::PostingReuse;
use super::{detect_library_mode, Library, LibraryDeltaBatch, LibraryMode};
use crate::asset::image_dims_stdlib;
use crate::cache::stat_mtime_ns;
use crate::record::{
    load_item_record, resolve_child, AiMetaSummary, DomainMetaSummary, ExifSummary, ItemRecord,
};

impl Library {
    // Default order uses only creation time, visibility and the record's position.
    // Keep it across title, rating, tag and folder edits.
    fn replace_record(&mut self, pos: usize, record: ItemRecord) {
        let old = &self.records[pos];
        if old.is_deleted != record.is_deleted || old.btime != record.btime {
            self.default_order_cache.take();
        }
        self.records[pos] = record;
    }

    pub fn apply_meta(&mut self, iid: &str, reindex_after: bool) -> bool {
        if self.mode != LibraryMode::EagleLegacy {
            return self.sync_from_store_delta(&[iid.to_string()], false, None)
                .is_ok_and(|applied| applied > 0);
        }
        let dir = self.path.join("images").join(format!("{iid}.info"));
        let Ok(mut new_rec) = load_item_record(&dir, iid, None) else {
            return false;
        };
        let (pos, existed, need_folder_rebuild) = if let Some(&idx) = self.id_to_idx.get(iid) {
            new_rec.order_pos = idx;
            new_rec.people = self.records[idx].people.clone();
            let folders_changed = self.records[idx].folders != new_rec.folders
                || self.records[idx].is_deleted != new_rec.is_deleted;
            if reindex_after {
                self.index_delta(idx, -1);
            }
            self.replace_record(idx, new_rec);
            (idx, true, folders_changed)
        } else {
            let idx = self.records.len();
            new_rec.order_pos = idx;
            self.id_to_idx.insert(iid.to_string(), idx);
            self.records.push(new_rec);
            self.default_order_cache.take();
            (idx, false, true)
        };
        self.sync_pos_aux(pos);
        if reindex_after {
            self.index_delta(pos, 1);
            if !existed || need_folder_rebuild {
                self.rebuild_folder_caches();
            }
        }
        let uid = self.records[pos].item_uid;
        self.rev += 1;
        self.record_rev_delta(vec![(uid, pos as u32)], false);
        true
    }

    /// O(1) swap-remove of a single record at `idx`, keeping all inverted index sets,
    /// `id_to_idx`, `color_keys`, and all 10 compact side tables exact without full `reindex()`.
    pub(super) fn swap_remove_record(&mut self, idx: usize) {
        if idx >= self.records.len() {
            return;
        }
        self.default_order_cache.take();
        self.index_delta(idx, -1);
        let removed_id = self.records[idx].id.clone();
        let removed_uid = self.records[idx].item_uid;
        self.id_to_idx.remove(&removed_id);
        self.payload_text_by_id.remove_uid(removed_uid);
        self.watch_stats_by_id.remove_uid(removed_uid);
        let last = self.records.len() - 1;
        self.ocr_by_idx.swap_remove_idx(idx, last);
        self.video_bookmark_text_by_idx.swap_remove_idx(idx, last);
        self.quality_by_idx.swap_remove_idx(idx, last);
        self.ai_enrichment_by_idx.swap_remove_idx(idx, last);
        self.shadow_tags_by_idx.swap_remove_idx(idx, last);
        self.rev_links_by_idx.swap_remove_idx(idx, last);
        self.c2pa_by_idx.swap_remove_idx(idx, last);
        self.nfo_text_by_idx.swap_remove_idx(idx, last);
        if idx != last {
            self.index_delta(last, -1);
            self.records.swap_remove(idx);
            self.records[idx].order_pos = idx;
            if idx < self.color_keys.len() {
                self.color_keys.swap_remove(idx);
            }
            if idx < self.tone_sigs.len() {
                self.tone_sigs.swap_remove(idx);
            }
            let moved_id = self.records[idx].id.clone();
            self.id_to_idx.insert(moved_id, idx);
            self.index_delta(idx, 1);
        } else {
            self.records.pop();
            if self.color_keys.len() > self.records.len() {
                self.color_keys.pop();
            }
            if self.tone_sigs.len() > self.records.len() {
                self.tone_sigs.pop();
            }
        }
    }

    /// Unbounded exact O(K) incremental delta sync supporting inserts, updates, permanent
    /// deletions, metadata refresh (folders/tags/smartFolders/tagGroups/savedFilters/privacy),
    /// and Undo/Redo history updates — rebuilding folder caches at most once, ZERO cold reloads.
    pub fn apply_delta_batch(&mut self, delta: LibraryDeltaBatch) -> usize {
        if delta.meta_changed {
            if self.mode == LibraryMode::EagleLegacy {
                self.load_meta_fields();
            } else {
                self.refresh_store_meta_fields();
            }
        }
        self.apply_prepared_delta(delta, true)
    }

    fn apply_prepared_delta(&mut self, delta: LibraryDeltaBatch, preserve_people: bool) -> usize {
        if let Some(hist) = delta.history {
            self.history_state = hist;
        }

        let mut applied = 0usize;
        let mut need_folder_rebuild = delta.meta_changed;
        let mut changed_pairs: Vec<(u64, u32)> =
            Vec::with_capacity(delta.upserted.len() + delta.deleted_ids.len() * 2);

        let upsert_id_set: HashSet<String> = if delta.deleted_ids.is_empty() {
            HashSet::new()
        } else {
            delta.upserted.iter().map(|r| r.id.clone()).collect()
        };

        for del_id in &delta.deleted_ids {
            if upsert_id_set.contains(del_id) {
                continue;
            }
            if let Some(&idx) = self.id_to_idx.get(del_id) {
                changed_pairs.push((self.records[idx].item_uid, u32::MAX));
                if !self.records[idx].folders.is_empty() {
                    need_folder_rebuild = true;
                }
                self.swap_remove_record(idx);
                if idx < self.records.len() {
                    changed_pairs.push((self.records[idx].item_uid, idx as u32));
                }
                applied += 1;
            }
        }

        if !delta.upserted.is_empty() {
            self.color_keys.reserve(delta.upserted.len());
        }

        for mut new_rec in delta.upserted {
            let uid = new_rec.item_uid;
            new_rec.privacy_flags = Self::calc_privacy_flags(
                new_rec.base_privacy_flags,
                &new_rec.folders,
                &self.folder_privacy,
            );
            let (pos, reuse) = if let Some(&idx) = self.id_to_idx.get(&new_rec.id) {
                new_rec.order_pos = idx;
                if preserve_people && new_rec.people.is_empty() && !self.records[idx].people.is_empty() {
                    new_rec.people = self.records[idx].people.clone();
                }
                let reuse = PostingReuse::between(&self.records[idx], &new_rec);
                need_folder_rebuild |= !reuse.folders;
                self.index_delta_ex(idx, -1, reuse);
                self.replace_record(idx, new_rec);
                (idx, reuse)
            } else {
                let idx = self.records.len();
                new_rec.order_pos = idx;
                if !new_rec.folders.is_empty() {
                    need_folder_rebuild = true;
                }
                self.id_to_idx.insert(new_rec.id.clone(), idx);
                self.records.push(new_rec);
                self.default_order_cache.take();
                (idx, PostingReuse::default())
            };
            changed_pairs.push((uid, pos as u32));
            self.sync_pos_aux(pos);
            self.index_delta_ex(pos, 1, reuse);
            applied += 1;
        }

        if applied > 0 || delta.meta_changed {
            if need_folder_rebuild {
                self.rebuild_folder_caches();
            }
            self.rev += 1;
            self.record_rev_delta(changed_pairs, delta.meta_changed);
        }
        applied
    }

    /// Incrementally synchronize touched assets and/or library metadata directly from the
    /// open `trove-store` connection in O(K) with ZERO cold reload and ZERO `>32` cap.
    pub fn sync_from_store_delta(
        &mut self,
        touched_asset_ids: &[String],
        meta_changed: bool,
        history: Option<HistoryState>,
    ) -> StoreResult<usize> {
        if self.mode == LibraryMode::EagleLegacy {
            let recs = if touched_asset_ids.is_empty() {
                Vec::new()
            } else {
                Self::load_records_from_disk(&self.path, touched_asset_ids)
            };
            return Ok(self.apply_delta_batch(LibraryDeltaBatch {
                upserted: recs,
                deleted_ids: Vec::new(),
                meta_changed,
                history,
            }));
        }

        // Read every table before publishing any change, including history and metadata.
        let mut batch = {
            let store = self.store.as_ref().ok_or_else(|| {
                StoreError::NotFound("open library store".into())
            })?;
            let guard = store.lock().unwrap_or_else(|e| e.into_inner());
            guard.load_library_delta(
                touched_asset_ids,
                meta_changed,
                history.as_ref(),
                self.has_cold_text_content,
            )?
        };
        self.sync_safe_mode = batch.sync_safe;
        self.xmp_mode = batch.xmp_mode;
        self.has_cold_text_content = batch.has_text_content;
        if let Some(meta) = batch.meta {
            self.tag_synonyms = meta.synonyms;
            self.tag_parents = meta.parents;
            self.vault_folder_ids = meta.vault_folders.into_iter().collect();
            let snap = meta.snapshot;
            self.apply_store_meta_fields(
                &snap.folders,
                &snap.tags,
                &snap.tag_groups,
                &snap.smart_folders,
                &snap.saved_filters,
                snap.history,
            );
        }

        let media_root = self.path.join("media");
        let cat_path = self.catalog_path.as_deref();
        let ip_roots = if self.in_place_roots.is_empty() {
            None
        } else {
            Some(&self.in_place_roots)
        };
        struct PendingSideDelta {
            id: String,
            ocr_text: Option<String>,
            nfo_text: Option<String>,
            c2pa: Option<C2paSummary>,
            quality: Option<AssetQualityRow>,
            ai_enrichment: Option<AssetAiEnrichmentRow>,
            shadow_tags: Option<Vec<String>>,
            rev_links: Option<RevLinkSummary>,
            watch_stat: Option<WatchStat>,
            bookmark_text: Option<String>,
            payload_text: Option<String>,
        }

        let mut upserted = Vec::with_capacity(batch.present.len());
        let mut pending_sides = Vec::with_capacity(batch.present.len());
        for d in batch.present {
            let exif = d.exif.as_ref().and_then(ExifSummary::from_store_row);
            let ai_meta = d.ai_meta.as_ref().and_then(AiMetaSummary::from_store_summary);
            let mut rec = ItemRecord::from_store_row_ex(
                0,
                &self.path,
                &media_root,
                cat_path,
                ip_roots,
                &d.asset,
                d.folder_ids,
                d.tags,
                d.people,
                exif,
                ai_meta,
            );
            rec.apply_v2_ext(&d.v2_ext);
            if let Some(ref v3_row) = d.v3_ext {
                rec.apply_v3_ext(v3_row);
            }
            let (nfo_text, c2pa) = if let Some(ref dm_row) = d.domain_meta {
                rec.domain_meta = DomainMetaSummary::from_store_row(dm_row);
                let nfo = crate::nfo_probe::extract_nfo_search_text_from_meta_json(
                    dm_row.meta_json.as_deref(),
                );
                let c2 = extract_c2pa_summary_from_meta_json(dm_row.meta_json.as_deref())
                    .or_else(|| {
                        ((rec.effective_traits() & trove_types::trait_bits::HAS_C2PA) != 0).then(
                            || C2paSummary {
                                digital_source_type: "unknown".to_string(),
                                issuer: None,
                            },
                        )
                    });
                (nfo, c2)
            } else {
                let c2 = ((rec.effective_traits() & trove_types::trait_bits::HAS_C2PA) != 0).then(
                    || C2paSummary {
                        digital_source_type: "unknown".to_string(),
                        issuer: None,
                    },
                );
                (None, c2)
            };
            if d.traits_ext != 0 {
                rec.set_traits_ext(trove_types::AssetTraitsExt::new(d.traits_ext));
            }
            let bookmark_text = if let Some(value) = d.video_bookmarks {
                let (bm_count, bm_text) = Self::extract_video_bookmark_summary(&value);
                if bm_count > 0 {
                    let dm = rec
                        .domain_meta
                        .get_or_insert_with(|| Box::new(DomainMetaSummary::default()));
                    dm.video_bookmark_count = bm_count;
                }
                (!bm_text.is_empty()).then_some(bm_text)
            } else {
                None
            };
            pending_sides.push(PendingSideDelta {
                id: d.asset.id.clone(),
                ocr_text: d.ocr_text,
                nfo_text,
                c2pa,
                quality: batch.quality.remove(&d.asset.id),
                ai_enrichment: batch.enrichment.remove(&d.asset.id),
                shadow_tags: batch.shadow_tags.remove(&d.asset.id),
                rev_links: batch.rev_links.remove(&d.asset.id),
                watch_stat: d.watch_stat,
                bookmark_text,
                payload_text: d.short_payload_text,
            });
            upserted.push(rec);
        }
        for mid in &batch.missing {
            self.payload_text_by_id.remove_id(mid);
            self.watch_stats_by_id.remove_id(mid);
        }

        let applied = self.apply_prepared_delta(LibraryDeltaBatch {
            upserted,
            deleted_ids: batch.missing,
            meta_changed,
            history: Some(batch.history),
        }, false);

        // Apply compact `u32`-indexed & `u64`-UID-indexed side-table updates once final indices exist.
        for sd in pending_sides {
            let Some(&idx) = self.id_to_idx.get(&sd.id) else {
                continue;
            };
            let uid = self.records[idx].item_uid;
            if let Some(txt) = sd.ocr_text {
                self.ocr_by_idx.insert_idx(idx, txt);
            } else {
                self.ocr_by_idx.remove_idx(idx);
            }
            if let Some(ntxt) = sd.nfo_text {
                self.nfo_text_by_idx.insert_idx(idx, ntxt);
            } else {
                self.nfo_text_by_idx.remove_idx(idx);
            }
            if let Some(c2) = sd.c2pa {
                self.c2pa_by_idx.insert_idx(idx, c2);
            } else {
                self.c2pa_by_idx.remove_idx(idx);
            }
            if let Some(q) = sd.quality {
                self.quality_by_idx.insert_idx(idx, q);
            } else {
                self.quality_by_idx.remove_idx(idx);
            }
            if let Some(ae) = sd.ai_enrichment {
                self.ai_enrichment_by_idx.insert_idx(idx, ae);
            } else {
                self.ai_enrichment_by_idx.remove_idx(idx);
            }
            if let Some(stags) = sd.shadow_tags {
                self.shadow_tags_by_idx.insert_idx(idx, stags);
            } else {
                self.shadow_tags_by_idx.remove_idx(idx);
            }
            if let Some(rl) = sd.rev_links {
                self.rev_links_by_idx.insert_idx(idx, rl);
            } else {
                self.rev_links_by_idx.remove_idx(idx);
            }
            if let Some(ws) = sd.watch_stat {
                self.watch_stats_by_id.insert_uid(uid, ws);
            } else {
                self.watch_stats_by_id.remove_uid(uid);
            }
            if let Some(btxt) = sd.bookmark_text {
                self.video_bookmark_text_by_idx.insert_idx(idx, btxt);
            } else {
                self.video_bookmark_text_by_idx.remove_idx(idx);
            }
            if let Some(ptxt) = sd.payload_text {
                self.payload_text_by_id.insert_uid(uid, ptxt);
            } else {
                self.payload_text_by_id.remove_uid(uid);
            }
        }
        Ok(applied)
    }

    /// Incrementally merge a batch of pre-loaded `ItemRecord`s in O(N), rebuilding
    /// folder caches at most once for the entire batch, preserving unchanged default order,
    /// and advancing `rev` by 1.
    pub fn apply_records_batch(&mut self, records: Vec<ItemRecord>, meta_changed: bool) -> usize {
        self.apply_delta_batch(LibraryDeltaBatch {
            upserted: records,
            deleted_ids: Vec::new(),
            meta_changed,
            history: None,
        })
    }

    /// Load a batch of item records from disk (in parallel when large) without holding any lock.
    /// Automatically dispatches to `trove-store` for `.trovelib` packages.
    pub fn load_records_from_disk(lib_path: &Path, ids: &[String]) -> Vec<ItemRecord> {
        if ids.is_empty() {
            return Vec::new();
        }
        if detect_library_mode(lib_path) == Some(LibraryMode::ManagedV1) {
            let Ok(store) = Store::open_managed(lib_path) else {
                return Vec::new();
            };
            let Ok((deltas, _)) = store.load_asset_deltas_by_ids(ids) else {
                return Vec::new();
            };
            let abs = fs::canonicalize(lib_path).unwrap_or_else(|_| lib_path.to_path_buf());
            let media_root = abs.join("media");
            let cat_path = store.db_path().to_path_buf();
            return deltas
                .into_iter()
                .map(|d| {
                    let exif = d.exif.as_ref().and_then(ExifSummary::from_store_row);
                    let ai_meta = d
                        .ai_meta
                        .as_ref()
                        .and_then(AiMetaSummary::from_store_summary);
                    ItemRecord::from_store_row_ex(
                        0,
                        &abs,
                        &media_root,
                        Some(&cat_path),
                        None,
                        &d.asset,
                        d.folder_ids,
                        d.tags,
                        d.people,
                        exif,
                        ai_meta,
                    )
                })
                .collect();
        }
        let images = lib_path.join("images");
        if ids.len() >= 16 {
            ids.par_iter()
                .filter_map(|iid| {
                    let dir = images.join(format!("{iid}.info"));
                    load_item_record(&dir, iid, None).ok()
                })
                .collect()
        } else {
            ids.iter()
                .filter_map(|iid| {
                    let dir = images.join(format!("{iid}.info"));
                    load_item_record(&dir, iid, None).ok()
                })
                .collect()
        }
    }

    pub fn apply_rename(&mut self, iid: &str, new_name: &str) -> bool {
        let Some(&idx) = self.id_to_idx.get(iid) else {
            return false;
        };
        if new_name.is_empty() {
            return false;
        }
        self.index_delta(idx, -1);
        {
            let m = &mut self.records[idx];
            let dir_buf = m
                .dir_path()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| m.dir.clone());
            m.set_name_and_lower(new_name.to_string());
            m.thumb = resolve_child(&dir_buf, &format!("{new_name}_thumbnail.png"), None);
            m.original = if m.ext.is_empty() {
                None
            } else {
                resolve_child(&dir_buf, &format!("{new_name}.{}", m.ext), None).or_else(|| {
                    resolve_child(&dir_buf, &format!("{new_name}.{}", m.ext_lower.as_str()), None)
                })
            };
            m.thumb_max_dim = if let Some(ref tp) = m.thumb {
                let (tw, th) = image_dims_stdlib(tp);
                tw.max(th).min(u16::MAX as u32) as u16
            } else {
                0
            };
            m.thumb_mtime_ns = if let Some(media_path) = m.thumb.as_ref().or(m.original.as_ref()) {
                fs::metadata(media_path)
                    .map(|md| stat_mtime_ns(&md).clamp(0, i64::MAX as i128) as i64)
                    .unwrap_or(0)
            } else {
                0
            };
            m.brief_json_cache = OnceLock::new();
        }
        let uid = self.records[idx].item_uid;
        self.index_delta(idx, 1);
        self.rev += 1;
        self.record_rev_delta(vec![(uid, idx as u32)], false);
        true
    }

    pub fn drop_items(&mut self, ids: &[String]) -> usize {
        let drop_set: HashSet<&str> = ids.iter().map(String::as_str).collect();
        let before = self.records.len();
        let mut old_to_new: Vec<Option<u32>> = Vec::with_capacity(before);
        let mut next_idx: u32 = 0;
        for r in &self.records {
            if drop_set.contains(r.id.as_str()) {
                old_to_new.push(None);
                self.payload_text_by_id.remove_uid(r.item_uid);
                self.watch_stats_by_id.remove_uid(r.item_uid);
            } else {
                old_to_new.push(Some(next_idx));
                next_idx = next_idx.saturating_add(1);
            }
        }
        self.records.retain(|r| !drop_set.contains(r.id.as_str()));
        let n = before - self.records.len();
        if n > 0 {
            self.ocr_by_idx.remap_indices(&old_to_new);
            self.video_bookmark_text_by_idx.remap_indices(&old_to_new);
            self.quality_by_idx.remap_indices(&old_to_new);
            self.ai_enrichment_by_idx.remap_indices(&old_to_new);
            self.shadow_tags_by_idx.remap_indices(&old_to_new);
            self.rev_links_by_idx.remap_indices(&old_to_new);
            self.c2pa_by_idx.remap_indices(&old_to_new);
            self.nfo_text_by_idx.remap_indices(&old_to_new);
            self.reindex();
        }
        n
    }
}

#[cfg(test)]
mod tests;
