//! Zero-copy SQLite streaming loader (`from_open_store`), Eagle `.library` disk/cache loaders,
//! metadata normalization helpers, and `.rcache` persistence.

use rayon::prelude::*;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::BufReader;
use std::path::PathBuf;
use std::sync::Mutex;
use trove_store::read::{
    extract_c2pa_summary_from_meta_json, propagate_folder_privacy, C2paSummary, FolderRow,
    ParallelChunkReader, SavedFilterRow, SmartFolderRow, StoreMetaSnapshot, TagGroupRow, TagRow,
};
use trove_store::{is_cloud_synced_path, HistoryState, Store, XmpMode};

use super::{normalize_tag_groups, CompactUidMap, IdxSideTable, Library, LibraryMode};
use crate::cache::{
    build_sig, try_load_cache, write_cache_atomic, IndexCachePayload, INDEX_CACHE_VERSION,
};
use crate::record::{
    load_item_record, AiMetaSummary, DomainMetaSummary, ExifSummary, ItemRecord,
};

pub(super) fn folder_rows_to_tree(rows: &[FolderRow]) -> Vec<Value> {
    let valid_ids: HashSet<&str> = rows.iter().map(|r| r.id.as_str()).collect();
    let mut children_map: HashMap<Option<&str>, Vec<&FolderRow>> = HashMap::new();
    for r in rows {
        let pid = r
            .parent_id
            .as_deref()
            .filter(|p| !p.is_empty() && valid_ids.contains(p) && *p != r.id.as_str());
        children_map.entry(pid).or_default().push(r);
    }
    for list in children_map.values_mut() {
        list.sort_by(|a, b| {
            a.sort_order
                .cmp(&b.sort_order)
                .then_with(|| a.name.cmp(&b.name))
                .then_with(|| a.id.cmp(&b.id))
        });
    }

    fn build_node(
        row: &FolderRow,
        children_map: &HashMap<Option<&str>, Vec<&FolderRow>>,
        visiting: &mut HashSet<String>,
    ) -> Value {
        let mut kids = Vec::new();
        if visiting.insert(row.id.clone()) {
            if let Some(ch) = children_map.get(&Some(row.id.as_str())) {
                kids.reserve(ch.len());
                for c in ch {
                    if !visiting.contains(&c.id) {
                        kids.push(build_node(c, children_map, visiting));
                    }
                }
            }
            visiting.remove(&row.id);
        }
        let mut obj = Map::new();
        obj.insert("id".into(), json!(row.id));
        obj.insert("name".into(), json!(row.name));
        obj.insert("description".into(), json!(row.description));
        if !row.icon.is_empty() {
            obj.insert("icon".into(), json!(row.icon));
        }
        if !row.icon_color.is_empty() {
            obj.insert("iconColor".into(), json!(row.icon_color));
        }
        obj.insert("source".into(), json!(row.source));
        if let Some(ref rel) = row.fs_rel_dir {
            obj.insert("fsRelDir".into(), json!(rel));
        }
        obj.insert("orderBy".into(), json!(row.order_by));
        obj.insert("sortIncrease".into(), json!(row.sort_increase));
        obj.insert("modificationTime".into(), json!(row.updated_at_ms));
        obj.insert("aiIndexingAllowed".into(), json!(row.ai_indexing_allowed));
        obj.insert("mcpVisible".into(), json!(row.mcp_visible));
        obj.insert("cloudAiAllowed".into(), json!(row.cloud_ai_allowed));
        obj.insert("children".into(), Value::Array(kids));
        Value::Object(obj)
    }

    let mut out = Vec::new();
    let mut visiting = HashSet::new();
    if let Some(roots) = children_map.get(&None) {
        out.reserve(roots.len());
        for r in roots {
            out.push(build_node(r, &children_map, &mut visiting));
        }
    }
    out
}

pub(super) fn smart_folder_rows_to_values(rows: &[SmartFolderRow]) -> Vec<Value> {
    rows.iter()
        .map(|sf| {
            let conds: Value =
                serde_json::from_str(&sf.conditions_json).unwrap_or_else(|_| json!([]));
            json!({
                "id": sf.id,
                "name": sf.name,
                "icon": sf.icon,
                "iconColor": sf.icon_color,
                "description": sf.description,
                "conditions": conds,
                "modificationTime": sf.updated_at_ms,
                "children": [],
            })
        })
        .collect()
}

pub(super) fn tag_group_rows_to_values(rows: &[TagGroupRow], tags: &[TagRow]) -> Vec<Value> {
    let lower_to_name: HashMap<&str, &str> = tags
        .iter()
        .map(|t| (t.name_lower.as_str(), t.name.as_str()))
        .collect();
    rows.iter()
        .map(|g| {
            let tag_names: Vec<Value> = g
                .members_lower
                .iter()
                .map(|low| {
                    let display = lower_to_name.get(low.as_str()).copied().unwrap_or(low.as_str());
                    Value::String(display.to_string())
                })
                .collect();
            let mut obj = Map::new();
            obj.insert("id".into(), json!(g.id));
            obj.insert("name".into(), json!(g.name));
            obj.insert("tags".into(), Value::Array(tag_names));
            if let Some(ref c) = g.color {
                if !c.is_empty() {
                    obj.insert("color".into(), json!(c));
                }
            }
            if let Some(ref d) = g.description {
                if !d.is_empty() {
                    obj.insert("description".into(), json!(d));
                }
            }
            Value::Object(obj)
        })
        .collect()
}

pub(super) fn saved_filter_rows_to_values(rows: &[SavedFilterRow]) -> Vec<Value> {
    rows.iter()
        .map(|f| {
            let rule: Value = serde_json::from_str(&f.rule_json).unwrap_or_else(|_| json!({}));
            json!({
                "id": f.id,
                "name": f.name,
                "rule": rule,
                "legacy": false,
            })
        })
        .collect()
}

impl Library {
    /// Build a complete hot in-memory `Library` projection from an opened `trove-store::Store`
    /// using zero-copy streaming SQLite queries (no intermediate `StoreProjection` / `AssetRow` Vec).
    pub(crate) fn from_open_store(
        abs: PathBuf,
        mode: LibraryMode,
        state_dir: Option<PathBuf>,
        is_offline_readonly: bool,
        store: Store,
    ) -> Result<Self, String> {
        let meta_map = store
            .load_library_meta_map()
            .map_err(|e| format!("load library_meta failed: {e}"))?;
        let snap = store
            .load_meta_snapshot()
            .map_err(|e| format!("load meta snapshot failed: {e}"))?;
        let ip_root_rows = store
            .in_place_roots()
            .map_err(|e| format!("load in_place_roots failed: {e}"))?;
        let asset_total = store
            .asset_count()
            .map_err(|e| format!("count assets failed: {e}"))?;

        let mut lib = Self::empty_shell(abs.clone(), mode, None);
        lib.library_id = Some(store.library_id().to_string());
        lib.state_dir = state_dir;
        lib.catalog_path = Some(store.db_path().to_path_buf());
        lib.is_offline_readonly = is_offline_readonly;
        lib.sync_safe_mode = store.is_sync_safe_mode();
        lib.conflict_files = store.sync_conflict_files().to_vec();
        lib.has_sync_conflict = store.has_sync_conflict();
        lib.is_cloud_synced_path = is_cloud_synced_path(&abs);
        lib.xmp_mode = store.xmp_mode();
        lib.name = store.name().to_string();
        lib.app_version = Some(env!("CARGO_PKG_VERSION").to_string());
        lib.modification_time = meta_map
            .get("updated_at_ms")
            .and_then(|s| s.parse::<i64>().ok())
            .map(|ts| json!(ts));

        let mut ip_roots_str: HashMap<String, String> = HashMap::with_capacity(ip_root_rows.len());
        for r in &ip_root_rows {
            lib.in_place_roots
                .insert(r.root_id.clone(), PathBuf::from(&r.abs_path));
            ip_roots_str.insert(r.root_id.clone(), r.abs_path.clone());
        }

        lib.apply_store_meta_fields(
            &snap.folders,
            &snap.tags,
            &snap.tag_groups,
            &snap.smart_folders,
            &snap.saved_filters,
            snap.history,
        );

        let abs_str = abs.to_string_lossy().into_owned();
        let media_root_str = abs.join("media").to_string_lossy().into_owned();
        let ip_roots_str_opt = if ip_roots_str.is_empty() {
            None
        } else {
            Some(&ip_roots_str)
        };

        let profile = std::env::var_os("TROVE_BENCH_PROFILE").is_some();
        let t_start = std::time::Instant::now();

        #[inline]
        fn resolve_idx(
            aid: &str,
            records: &[ItemRecord],
            id_to_idx: &HashMap<String, usize>,
            hint: &mut usize,
        ) -> Option<usize> {
            let h = *hint;
            if h < records.len() && records[h].id == aid {
                *hint = h + 1;
                return Some(h);
            }
            if h + 1 < records.len() && records[h + 1].id == aid {
                *hint = h + 2;
                return Some(h + 1);
            }
            id_to_idx.get(aid).copied().map(|i| {
                *hint = i + 1;
                i
            })
        }

        #[allow(clippy::too_many_arguments)]
        fn stream_folders_and_tags(
            st: &trove_store::Store,
            tags: &[trove_store::TagRow],
            records: &mut [ItemRecord],
            id_to_idx: &HashMap<String, usize>,
            profile: bool,
            t_folders_ms: &mut f64,
            t_tags_ms: &mut f64,
        ) -> trove_store::StoreResult<()> {
            let tf = std::time::Instant::now();
            let mut f_hint = 0usize;
            st.stream_asset_folders_grouped(|aid, fids| {
                if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut f_hint) {
                    let mut v = Vec::with_capacity(fids.len());
                    v.extend(fids.drain(..));
                    records[idx].folders = v;
                }
            })?;
            if profile {
                *t_folders_ms = tf.elapsed().as_secs_f64() * 1000.0;
            }
            let tt = std::time::Instant::now();
            let mut t_hint = 0usize;
            st.stream_asset_tags_grouped(tags, |aid, tnames| {
                if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut t_hint) {
                    let mut v = Vec::with_capacity(tnames.len());
                    for &t in tnames {
                        v.push(t.to_string());
                    }
                    records[idx].tags = v;
                }
            })?;
            if profile {
                *t_tags_ms = tt.elapsed().as_secs_f64() * 1000.0;
            }
            Ok(())
        }

        #[allow(clippy::too_many_arguments)]
        fn stream_aux_tables(
            st: &trove_store::Store,
            (has_people, has_exif, has_ai, has_ocr): (bool, bool, bool, bool),
            records: &mut [ItemRecord],
            id_to_idx: &HashMap<String, usize>,
            ocr_by_idx: &mut IdxSideTable<String>,
            profile: bool,
            t_aux_ms: &mut f64,
        ) -> trove_store::StoreResult<()> {
            let taux = std::time::Instant::now();
            if has_people {
                let mut p_hint = 0usize;
                st.stream_asset_people_grouped(|aid, pnames| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut p_hint) {
                        let mut v = Vec::with_capacity(pnames.len());
                        v.extend_from_slice(pnames);
                        records[idx].people = v;
                    }
                })?;
            }
            if has_exif {
                let mut e_hint = 0usize;
                st.stream_asset_exif(|aid, row| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut e_hint) {
                        records[idx].exif = ExifSummary::from_store_row(&row);
                    }
                })?;
            }
            if has_ai {
                let mut ai_hint = 0usize;
                st.stream_asset_ai_meta(|aid, row| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut ai_hint) {
                        records[idx].ai_meta = AiMetaSummary::from_store_summary(&row);
                    }
                })?;
            }
            if has_ocr {
                let mut o_hint = 0usize;
                st.stream_asset_ocr(|aid, txt| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut o_hint) {
                        ocr_by_idx.insert_idx(idx, txt.to_string());
                    }
                })?;
            }
            if profile {
                *t_aux_ms = taux.elapsed().as_secs_f64() * 1000.0;
            }
            Ok(())
        }

        #[inline]
        fn resolve_local_sorted(aid: &str, slice: &[ItemRecord], hint: &mut usize) -> Option<usize> {
            let h = *hint;
            if h < slice.len() && slice[h].id == aid {
                *hint = h + 1;
                return Some(h);
            }
            if h + 1 < slice.len() && slice[h + 1].id == aid {
                *hint = h + 2;
                return Some(h + 1);
            }
            match slice.binary_search_by(|r| r.id.as_str().cmp(aid)) {
                Ok(i) => {
                    *hint = i + 1;
                    Some(i)
                }
                Err(_) => None,
            }
        }

        let mut t_assets_ms = 0.0;
        let mut t_folders_ms = 0.0;
        let mut t_tags_ms = 0.0;
        let mut t_aux_ms = 0.0;
        let mut t_idmap_ms = 0.0;

        let db_path = store.db_path().to_path_buf();
        let par_chunks = if asset_total >= 10_000 && db_path.is_file() {
            let n_workers = rayon::current_num_threads().clamp(2, 6);
            store
                .asset_rowid_chunks(n_workers)
                .ok()
                .filter(|c| c.len() >= 2 && c.iter().map(|x| x.2).sum::<usize>() == asset_total)
        } else {
            None
        };

        let (records, id_to_idx) = if let Some(chunks) = par_chunks {
            // Safe zero-extra-RSS parallel cold load across up to 6 read-only SQLite workers.
            let ta = std::time::Instant::now();
            let mut records: Vec<ItemRecord> =
                (0..asset_total).map(|_| ItemRecord::placeholder()).collect();

            let mut slice_meta: Vec<(i64, i64, usize, &mut [ItemRecord])> =
                Vec::with_capacity(chunks.len());
            {
                let mut rest = records.as_mut_slice();
                let mut base_pos = 0usize;
                for (lo, hi, cnt) in chunks {
                    let (head, tail) = rest.split_at_mut(cnt);
                    slice_meta.push((lo, hi, base_pos, head));
                    base_pos += cnt;
                    rest = tail;
                }
            }

            let phase_a_res: Result<Vec<(bool, String, String)>, String> = slice_meta
                .par_iter_mut()
                .map(|(lo, hi, base_pos, slice)| {
                    let reader = ParallelChunkReader::open(&db_path)
                        .map_err(|e| format!("open parallel reader failed: {e}"))?;
                    let mut local_i = 0usize;
                    let mut local_sorted = true;
                    reader
                        .stream_assets_rowid_range(*lo, *hi, |row| {
                            if local_i < slice.len() {
                                if local_i > 0 && slice[local_i - 1].id.as_str() >= row.id {
                                    local_sorted = false;
                                }
                                slice[local_i] = ItemRecord::from_store_row_ref(
                                    *base_pos + local_i,
                                    &abs_str,
                                    &media_root_str,
                                    Some(&db_path),
                                    ip_roots_str_opt,
                                    &row,
                                );
                                local_i += 1;
                            }
                        })
                        .map_err(|e| format!("parallel stream assets failed: {e}"))?;
                    if local_i != slice.len() {
                        return Err(format!(
                            "parallel asset chunk count mismatch: expected {}, got {}",
                            slice.len(),
                            local_i
                        ));
                    }
                    let first_id = slice.first().map(|r| r.id.clone()).unwrap_or_default();
                    let last_id = slice.last().map(|r| r.id.clone()).unwrap_or_default();
                    Ok((local_sorted, first_id, last_id))
                })
                .collect();
            let chunk_bounds = phase_a_res?;
            if profile {
                t_assets_ms = ta.elapsed().as_secs_f64() * 1000.0;
            }

            let all_sorted_disjoint = chunk_bounds.iter().all(|(ok, _, _)| *ok)
                && chunk_bounds
                    .windows(2)
                    .all(|w| w[0].2.as_str() < w[1].1.as_str());

            let (has_people, has_exif, has_ai, has_ocr) = store
                .has_nonempty_aux_tables()
                .unwrap_or((true, true, true, true));

            if all_sorted_disjoint {
                // Parallel Phase B: disjoint ID ranges allow 6-way parallel folder + tag loading!
                let tf = std::time::Instant::now();
                let tags_ref = &snap.tags;
                let phase_b_res: Result<(), String> = slice_meta
                    .par_iter_mut()
                    .zip(chunk_bounds.par_iter())
                    .try_for_each(|((_, _, _, slice), (_, lo_id, hi_id))| {
                        let reader = ParallelChunkReader::open(&db_path)
                            .map_err(|e| format!("open parallel reader B failed: {e}"))?;
                        let mut f_hint = 0usize;
                        reader
                            .stream_asset_folders_id_range(lo_id, hi_id, |aid, fids| {
                                if let Some(li) = resolve_local_sorted(aid, slice, &mut f_hint) {
                                    let mut v = Vec::with_capacity(fids.len());
                                    v.extend(fids.drain(..));
                                    slice[li].folders = v;
                                }
                            })
                            .map_err(|e| format!("parallel stream folders failed: {e}"))?;
                        let mut t_hint = 0usize;
                        reader
                            .stream_asset_tags_id_range(lo_id, hi_id, tags_ref, |aid, tnames| {
                                if let Some(li) = resolve_local_sorted(aid, slice, &mut t_hint) {
                                    let mut v = Vec::with_capacity(tnames.len());
                                    for &t in tnames {
                                        v.push(t.to_string());
                                    }
                                    slice[li].tags = v;
                                }
                            })
                            .map_err(|e| format!("parallel stream tags failed: {e}"))?;
                        Ok(())
                    });
                phase_b_res?;
                if profile {
                    t_folders_ms = tf.elapsed().as_secs_f64() * 1000.0;
                }
            }
            drop(slice_meta);

            let tid = std::time::Instant::now();
            let mut id_to_idx = HashMap::with_capacity(records.len());
            for (i, rec) in records.iter().enumerate() {
                id_to_idx.insert(rec.id.clone(), i);
            }
            if profile {
                t_idmap_ms = tid.elapsed().as_secs_f64() * 1000.0;
            }
            if !all_sorted_disjoint {
                store
                    .with_streaming_read_snapshot(|st| {
                        stream_folders_and_tags(
                            st,
                            &snap.tags,
                            &mut records,
                            &id_to_idx,
                            profile,
                            &mut t_folders_ms,
                            &mut t_tags_ms,
                        )
                    })
                    .map_err(|e| format!("stream folders/tags fallback failed: {e}"))?;
            }

            if has_people || has_exif || has_ai || has_ocr {
                store
                    .with_streaming_read_snapshot(|st| {
                        stream_aux_tables(
                            st,
                            (has_people, has_exif, has_ai, has_ocr),
                            &mut records,
                            &id_to_idx,
                            &mut lib.ocr_by_idx,
                            profile,
                            &mut t_aux_ms,
                        )
                    })
                    .map_err(|e| format!("stream aux tables failed: {e}"))?;
            } else {
                store.shrink_memory();
            }

            (records, id_to_idx)
        } else {
            let mut records: Vec<ItemRecord> = Vec::with_capacity(asset_total);
            let mut id_to_idx: HashMap<String, usize> = HashMap::with_capacity(asset_total);
            store
                .with_streaming_read_snapshot(|st| {
                    let ta = std::time::Instant::now();
                    st.stream_assets(|row| {
                        let idx = records.len();
                        let rec = ItemRecord::from_store_row_ref(
                            idx,
                            &abs_str,
                            &media_root_str,
                            Some(&db_path),
                            ip_roots_str_opt,
                            &row,
                        );
                        id_to_idx.insert(rec.id.clone(), idx);
                        records.push(rec);
                    })?;
                    if profile {
                        t_assets_ms = ta.elapsed().as_secs_f64() * 1000.0;
                    }

                    stream_folders_and_tags(
                        st,
                        &snap.tags,
                        &mut records,
                        &id_to_idx,
                        profile,
                        &mut t_folders_ms,
                        &mut t_tags_ms,
                    )?;
                    let aux_flags = st
                        .has_nonempty_aux_tables()
                        .unwrap_or((true, true, true, true));
                    stream_aux_tables(
                        st,
                        aux_flags,
                        &mut records,
                        &id_to_idx,
                        &mut lib.ocr_by_idx,
                        profile,
                        &mut t_aux_ms,
                    )
                })
                .map_err(|e| format!("stream store projection failed: {e}"))?;
            (records, id_to_idx)
        };

        let t_reidx = std::time::Instant::now();
        let mut records = records;
        if let Ok(v2_map) = store.load_sparse_asset_v2_ext() {
            for (aid, ext_row) in &v2_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].apply_v2_ext(ext_row);
                }
            }
        }
        let mut c2pa_trait_idxs: Vec<usize> = Vec::new();
        if let Ok(v3_map) = store.load_sparse_asset_v3_ext() {
            for (aid, v3_row) in &v3_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].apply_v3_ext(v3_row);
                    if (v3_row.traits & trove_types::trait_bits::HAS_C2PA) != 0 {
                        c2pa_trait_idxs.push(idx);
                    }
                }
            }
        }
        if let Ok(dm_map) = store.load_all_asset_domain_meta() {
            for (aid, dm_row) in &dm_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].domain_meta = DomainMetaSummary::from_store_row(dm_row);
                    if let Some(nfo_txt) = crate::nfo_probe::extract_nfo_search_text_from_meta_json(
                        dm_row.meta_json.as_deref(),
                    ) {
                        lib.nfo_text_by_idx.insert_idx(idx, nfo_txt);
                    }
                    if let Some(c2pa) = extract_c2pa_summary_from_meta_json(dm_row.meta_json.as_deref()) {
                        lib.c2pa_by_idx.insert_idx(idx, c2pa);
                    }
                }
            }
        }
        if let Ok(traits_ext_map) = store.load_sparse_asset_traits_ext() {
            for (aid, ext_bits) in &traits_ext_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].set_traits_ext(trove_types::AssetTraitsExt::new(*ext_bits));
                }
            }
        }
        for idx in c2pa_trait_idxs {
            lib.c2pa_by_idx.entry_idx(idx).or_insert_with(|| C2paSummary {
                digital_source_type: "unknown".to_string(),
                issuer: None,
            });
        }
        if let Ok(q_map) = store.load_all_asset_quality() {
            if !q_map.is_empty() {
                lib.quality_by_idx = IdxSideTable::with_capacity(q_map.len());
                for (aid, row) in q_map {
                    if let Some(&idx) = id_to_idx.get(&aid) {
                        lib.quality_by_idx.insert_idx(idx, row);
                    }
                }
            }
        }
        if let Ok(ai_enr_map) = store.load_all_asset_ai_enrichment() {
            if !ai_enr_map.is_empty() {
                lib.ai_enrichment_by_idx = IdxSideTable::with_capacity(ai_enr_map.len());
                for (aid, row) in ai_enr_map {
                    if let Some(&idx) = id_to_idx.get(&aid) {
                        lib.ai_enrichment_by_idx.insert_idx(idx, row);
                    }
                }
            }
        }
        if let Ok(st_map) = store.load_all_shadow_tags() {
            if !st_map.is_empty() {
                lib.shadow_tags_by_idx = IdxSideTable::with_capacity(st_map.len());
                for (aid, tags) in st_map {
                    if let Some(&idx) = id_to_idx.get(&aid) {
                        lib.shadow_tags_by_idx.insert_idx(idx, tags);
                    }
                }
            }
        }
        if let Ok(rl_map) = store.load_all_rev_link_summaries() {
            if !rl_map.is_empty() {
                lib.rev_links_by_idx = IdxSideTable::with_capacity(rl_map.len());
                for (aid, rl) in rl_map {
                    if let Some(&idx) = id_to_idx.get(&aid) {
                        lib.rev_links_by_idx.insert_idx(idx, rl);
                    }
                }
            }
        }
        if let Ok(vb_map) = store.load_all_video_bookmarks() {
            for (aid, val) in &vb_map {
                let (cnt, text) = Self::extract_video_bookmark_summary(val);
                if let Some(&idx) = id_to_idx.get(aid) {
                    if cnt > 0 {
                        let dm = records[idx]
                            .domain_meta
                            .get_or_insert_with(|| Box::new(DomainMetaSummary::default()));
                        dm.video_bookmark_count = cnt;
                    }
                    if !text.is_empty() {
                        lib.video_bookmark_text_by_idx.insert_idx(idx, text);
                    }
                }
            }
        }
        if let Ok(ws_map) = store.load_all_watch_stats() {
            if !ws_map.is_empty() {
                lib.watch_stats_by_id = CompactUidMap::with_capacity(ws_map.len());
                for (aid, ws) in ws_map {
                    if let Some(&idx) = id_to_idx.get(&aid) {
                        lib.watch_stats_by_id.insert_uid(records[idx].item_uid, ws);
                    }
                }
            }
        }
        if let Ok(vf_list) = store.load_vault_folders() {
            lib.vault_folder_ids = vf_list.into_iter().collect();
        }
        if let Ok(short_payloads) = store.load_short_payload_texts(8192) {
            if !short_payloads.is_empty() {
                lib.payload_text_by_id = CompactUidMap::with_capacity(short_payloads.len());
                for (aid, ptxt) in short_payloads {
                    if let Some(&idx) = id_to_idx.get(&aid) {
                        lib.payload_text_by_id.insert_uid(records[idx].item_uid, ptxt);
                    }
                }
            }
        }
        lib.has_cold_text_content = store.has_any_text_content().unwrap_or(false);
        if let Ok((syns, parents)) = store.load_tag_ontology() {
            lib.tag_synonyms = syns;
            lib.tag_parents = parents;
        }
        lib.records = records;
        lib.id_to_idx = id_to_idx;
        lib.ocr_overlay_dirty = false;
        lib.store = Some(Mutex::new(store));
        lib.reindex_inner(true);
        if profile {
            let reidx_ms = t_reidx.elapsed().as_secs_f64() * 1000.0;
            let total_ms = t_start.elapsed().as_secs_f64() * 1000.0;
            eprintln!(
                "[profile] n={} assets={:.1}ms folders_tags={:.1}ms tags_fb={:.1}ms idmap={:.1}ms aux={:.1}ms reindex={:.1}ms total={:.1}ms",
                lib.records.len(), t_assets_ms, t_folders_ms, t_tags_ms, t_idmap_ms, t_aux_ms, reidx_ms, total_ms
            );
        }
        Ok(lib)
    }

    pub(super) fn apply_store_meta_fields(
        &mut self,
        folders: &[FolderRow],
        tags: &[TagRow],
        tag_groups: &[TagGroupRow],
        smart_folders: &[SmartFolderRow],
        saved_filters: &[SavedFilterRow],
        history: HistoryState,
    ) {
        self.folders = folder_rows_to_tree(folders);
        self.folder_privacy = propagate_folder_privacy(folders);
        self.smart_folders = smart_folder_rows_to_values(smart_folders);
        self.tag_groups = tag_group_rows_to_values(tag_groups, tags);
        self.tag_history = tags
            .iter()
            .filter(|t| t.in_history)
            .map(|t| t.name.clone())
            .collect();
        self.saved_filters = saved_filter_rows_to_values(saved_filters);
        self.history_state = history;
    }

    pub(super) fn refresh_store_meta_fields(&mut self) {
        let meta_pack: Option<(
            StoreMetaSnapshot,
            bool,
            XmpMode,
            HashMap<String, String>,
            HashMap<String, Vec<String>>,
            Vec<String>,
        )> = self.store.as_ref().and_then(|mtx| {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            guard.load_meta_snapshot().ok().map(|s| {
                let (syns, parents) = guard.load_tag_ontology().unwrap_or_default();
                let vf = guard.load_vault_folders().unwrap_or_default();
                (
                    s,
                    guard.is_sync_safe_mode(),
                    guard.xmp_mode(),
                    syns,
                    parents,
                    vf,
                )
            })
        });
        if let Some((s, sync_safe, xmp_mode, syns, parents, vf)) = meta_pack {
            self.sync_safe_mode = sync_safe;
            self.xmp_mode = xmp_mode;
            self.tag_synonyms = syns;
            self.tag_parents = parents;
            self.vault_folder_ids = vf.into_iter().collect();
            self.apply_store_meta_fields(
                &s.folders,
                &s.tags,
                &s.tag_groups,
                &s.smart_folders,
                &s.saved_filters,
                s.history,
            );
        }
    }

    pub(super) fn load_meta_fields(&mut self) {
        let mp = self.path.join("metadata.json");
        let meta: Value = File::open(&mp)
            .ok()
            .and_then(|f| serde_json::from_reader(BufReader::new(f)).ok())
            .unwrap_or(Value::Object(Default::default()));
        if let Some(obj) = meta.as_object() {
            if let Some(n) = obj.get("name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                self.name = n.to_string();
            }
            self.app_version = obj.get("applicationVersion").and_then(|v| v.as_str()).map(str::to_string);
            self.modification_time = obj.get("modificationTime").cloned();
            self.folders = obj
                .get("folders")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter(|x| x.is_object()).cloned().collect())
                .unwrap_or_default();
            self.smart_folders = obj
                .get("smartFolders")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter(|x| x.is_object()).cloned().collect())
                .unwrap_or_default();
            self.tag_groups = normalize_tag_groups(obj.get("tagsGroups"));
            let mut notes = Vec::new();
            if self.app_version.is_none() {
                notes.push("库根 metadata.json 没有 applicationVersion，这个库可能不是 Eagle 写的".into());
            } else if let Some(ref ver) = self.app_version {
                let maj = ver.split('.').next().unwrap_or("");
                if maj != "4" && maj != "5" {
                    notes.push(format!("库是 Eagle {ver} 写的；本版本按 Eagle 4/5 的目录结构读写，不认识的字段会原样保留"));
                }
            }
            self.compat_notes = notes;
        }
        let tp = self.path.join("tags.json");
        self.tag_history = File::open(&tp)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, Value>(BufReader::new(f)).ok())
            .and_then(|v| v.get("historyTags")?.as_array().cloned())
            .map(|a| a.into_iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
            .unwrap_or_default();
    }

    pub fn load_meta(&mut self) {
        if self.mode == LibraryMode::EagleLegacy {
            self.load_meta_fields();
        } else {
            self.refresh_store_meta_fields();
        }
        self.rebuild_folder_caches();
        self.rev += 1;
        self.record_rev_delta(Vec::new(), true);
    }

    pub fn load_items(&mut self) {
        let images = self.path.join("images");
        if !images.is_dir() {
            return;
        }
        let Ok(rd) = fs::read_dir(&images) else {
            return;
        };
        let mut dirs: Vec<(String, PathBuf)> = rd
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_str()?.to_string();
                if name.ends_with(".info") && e.file_type().is_ok_and(|t| t.is_dir()) {
                    Some((name, e.path()))
                } else {
                    None
                }
            })
            .collect();
        dirs.sort_by(|a, b| a.0.cmp(&b.0));

        let sig = self
            .index_cache_dir
            .as_ref()
            .and_then(|_| build_sig(&self.path, &dirs));

        if let (Some(cdir), Some(s)) = (self.index_cache_dir.as_ref(), sig.as_ref()) {
            if let Some(payload) = try_load_cache(cdir, &self.path, s) {
                self.records = payload
                    .items
                    .into_iter()
                    .enumerate()
                    .map(|(i, c)| ItemRecord::from_cached(i, c))
                    .collect();
                self.corrupt.extend(payload.corrupt);
                self.cache_hit = true;
                return;
            }
        }

        let raw: Vec<(usize, String, Result<ItemRecord, String>)> = dirs
            .par_iter()
            .enumerate()
            .map(|(i, (dname, dpath))| {
                let files: Option<HashSet<String>> = fs::read_dir(dpath).ok().map(|it| {
                    it.flatten()
                        .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
                        .filter_map(|e| e.file_name().to_str().map(str::to_string))
                        .collect()
                });
                let fallback = dname.strip_suffix(".info").unwrap_or(dname);
                let res = load_item_record(dpath, fallback, files.as_ref());
                (i, dname.clone(), res)
            })
            .collect();

        let corrupt_base = self.corrupt.len();
        let mut records = Vec::with_capacity(raw.len());
        let mut seen = HashSet::with_capacity(raw.len());
        for (_, dname, res) in raw {
            match res {
                Ok(mut rec) => {
                    if !seen.insert(rec.id.clone()) {
                        self.corrupt.push(format!("{dname}: id {} 与已有条目重复", rec.id));
                        continue;
                    }
                    rec.order_pos = records.len();
                    records.push(rec);
                }
                Err(e) => {
                    self.corrupt.push(format!("{dname}/metadata.json: {e}"));
                }
            }
        }
        self.records = records;
        self.cache_sig = sig;
        self.cache_corrupt = self.corrupt[corrupt_base..].to_vec();
    }

    pub fn write_index_cache(&mut self) -> bool {
        if self.mode != LibraryMode::EagleLegacy {
            return false;
        }
        let Some(ref cdir) = self.index_cache_dir else {
            return false;
        };
        let Some(ref sig) = self.cache_sig else {
            return false;
        };
        if self.cache_written {
            return false;
        }
        let payload = IndexCachePayload {
            version: INDEX_CACHE_VERSION,
            lib: self.path.to_string_lossy().into_owned(),
            sig: sig.clone(),
            corrupt: self.cache_corrupt.clone(),
            items: self.records.iter().map(ItemRecord::to_cached).collect(),
        };
        let ok = write_cache_atomic(cdir, &self.path, &payload);
        if ok {
            self.cache_written = true;
        }
        ok
    }
}
