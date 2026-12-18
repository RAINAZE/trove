use super::*;

/// Fast dry-count query skipping all sorting and row materialization (for Smart Folder previews).
pub fn query_count_only(lib: &Library, params: &QueryParams<'_>) -> usize {
    let mut p = params.clone();
    p.count_only = true;
    p.need_bytes = false;
    query_core(lib, &p, None, None, None, 0).1
}

/// Extended query supporting optional ID whitelist, OCR full-text fallback, OKLCH `color_asc`/`color_desc`, and seeded `random`.
pub fn query_v2<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    rand_seed: u64,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    query_v2_ranked(lib, params, id_whitelist, None, rand_seed)
}

/// Extended query supporting optional ID whitelist, explicit relevance ranking (`SortField::Relevance`),
/// OCR full-text fallback, OKLCH `color_asc`/`color_desc`, and seeded `random`.
pub fn query_v2_ranked<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    id_rank: Option<&HashMap<String, usize>>,
    rand_seed: u64,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    query_v2_filtered(lib, params, id_whitelist, None, id_rank, rand_seed)
}

/// Extended query supporting both optional ID whitelist and O(|excluded|) ID blacklist
/// (used by library-wide semantic exclusion and negative shadow-tag/triage overlays without
/// materializing full-library whitelists at 500k scale).
pub fn query_v2_filtered<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    id_blacklist: Option<&HashSet<String>>,
    id_rank: Option<&HashMap<String, usize>>,
    rand_seed: u64,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    let (page, total, bytes) = query_core(lib, params, id_whitelist, id_blacklist, id_rank, rand_seed);
    let rows = match page {
        QueryPage::Indices(Cow::Borrowed(slice)) => slice.iter().map(|&i| &lib.records[i]).collect(),
        QueryPage::Indices(Cow::Owned(ids)) => ids.into_iter().map(|i| &lib.records[i]).collect(),
        QueryPage::Records(rows) => rows,
    };
    (rows, total, bytes)
}

/// Native layouts consume positions. Keep the default index page in that form
/// instead of touching every record to reconstruct the very same positions.
pub fn query_v2_indices(
    lib: &Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    id_blacklist: Option<&HashSet<String>>,
    id_rank: Option<&HashMap<String, usize>>,
    rand_seed: u64,
) -> (Vec<usize>, usize, u64) {
    let (page, total, bytes) = query_core(lib, params, id_whitelist, id_blacklist, id_rank, rand_seed);
    let indices = match page {
        QueryPage::Indices(ids) => ids.into_owned(),
        QueryPage::Records(rows) => rows.into_iter().map(|r| r.order_pos).collect(),
    };
    (indices, total, bytes)
}

pub fn query_ex<'a>(lib: &'a Library, params: &QueryParams<'_>) -> (Vec<&'a ItemRecord>, usize, u64) {
    query_v2_filtered(lib, params, None, None, None, 0x9E37_79B9_7F4A_7C15)
}

enum QueryPage<'a> {
    Indices(Cow<'a, [usize]>),
    Records(Vec<&'a ItemRecord>),
}

#[inline(never)]
fn query_core<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    id_blacklist: Option<&HashSet<String>>,
    id_rank: Option<&HashMap<String, usize>>,
    rand_seed: u64,
) -> (QueryPage<'a>, usize, u64) {
    let use_ocr = !lib.ocr_by_idx.is_empty();
    let rand_seed = if rand_seed == 0 { 0x5EED_0700 } else { rand_seed };
    if let Some(wl) = id_whitelist {
        if wl.is_empty() {
            return (QueryPage::Records(Vec::new()), 0, 0);
        }
    }
    let blacklist_idx: Option<HashSet<usize>> = id_blacklist.and_then(|bl| {
        if bl.is_empty() {
            return None;
        }
        let mut s = HashSet::with_capacity(bl.len());
        for id in bl {
            if let Some(&idx) = lib.id_to_idx.get(id) {
                s.insert(idx);
            }
        }
        (!s.is_empty()).then_some(s)
    });
    let mut include_deleted = params.include_deleted;
    if params.deleted_only {
        include_deleted = true;
    }
    let (field, asc) = parse_sort(if params.sort.is_empty() { "btime_desc" } else { params.sort });

    let folder_empty = params.folder.is_none_or(|s| s.is_empty());
    let tag_empty = params.tag.is_none_or(|s| s.is_empty());
    let ext_empty = params.ext.is_none_or(|s| s.is_empty());
    let q_empty = params.q.is_none_or(|s| s.is_empty());
    let has_conditions = params
        .conditions
        .is_some_and(|c| !c.is_null() && (!c.is_array() || !c.as_array().unwrap().is_empty()));

    // Fast path: default btime_desc view (or count_only on unfiltered alive items) without allocating N refs.
    if !params.mcp_context
        && folder_empty
        && tag_empty
        && ext_empty
        && q_empty
        && !params.untagged
        && !params.unfiled
        && !params.missing
        && !has_conditions
        && !include_deleted
        && !params.deleted_only
        && params.ids.is_none()
        && id_whitelist.is_none()
        && blacklist_idx.is_none()
        && (params.count_only || (field == SortField::Btime && !asc))
    {
        let bytes = if params.need_bytes { lib.alive_bytes } else { 0 };
        if params.count_only {
            return (QueryPage::Records(Vec::new()), lib.alive_count, bytes);
        }
        let alive = lib.default_alive_indices();
        let total = alive.len();
        let start = params.offset.min(total);
        let end = start.saturating_add(params.limit.unwrap_or(total)).min(total);
        return (QueryPage::Indices(Cow::Borrowed(&alive[start..end])), total, bytes);
    }

    let folder_ids = params
        .folder
        .filter(|s| !s.is_empty())
        .map(|fid| {
            if params.mcp_context {
                if !lib.is_folder_mcp_visible(fid) {
                    return HashSet::new();
                }
                lib.descendants(fid)
                    .into_iter()
                    .filter(|id| lib.is_folder_mcp_visible(id))
                    .collect()
            } else {
                lib.descendants(fid)
            }
        });
    if let Some(ref fids) = folder_ids {
        if fids.is_empty() {
            return (QueryPage::Records(Vec::new()), 0, 0);
        }
    }

    let mcp_folder_names: Option<HashMap<String, String>> = if params.mcp_context {
        Some(
            lib.folder_names
                .iter()
                .filter(|(fid, _)| lib.is_folder_mcp_visible(fid))
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
        )
    } else {
        None
    };
    let effective_folder_names = mcp_folder_names.as_ref().unwrap_or(&lib.folder_names);

    let cond_pred: Option<CompiledConditions> = if has_conditions {
        params.conditions.map(|c| {
            compile_conditions(
                c,
                &EvalContext {
                    folder_names: effective_folder_names,
                    tag_synonyms: Some(&lib.tag_synonyms),
                    tag_parents: Some(&lib.tag_parents),
                },
            )
        })
    } else {
        None
    };

    let query_expr = params
        .q
        .filter(|s| !s.is_empty())
        .and_then(|qs| QueryParser::parse(qs, lib, params.mcp_context));

    let mut req_terms: Vec<&str> = Vec::new();
    let mut req_filters: Vec<&TokenFilter> = Vec::new();
    if let Some(ref expr) = query_expr {
        expr.collect_required_terms(&mut req_terms);
        expr.collect_required_filters(&mut req_filters);
    }

    let id_filter: Option<HashSet<&str>> = params.ids.map(|s| s.iter().map(String::as_str).collect());
    if id_filter.as_ref().is_some_and(|s| s.is_empty()) {
        return (QueryPage::Records(Vec::new()), 0, 0);
    }

    let tag_expanded: Option<Vec<String>> = params
        .tag
        .filter(|s| !s.is_empty())
        .map(|s| {
            expand_tag_ontology_term(
                &s.to_lowercase(),
                Some(&lib.tag_synonyms),
                Some(&lib.tag_parents),
            )
            .into_iter()
            .collect()
        });
    let ext_low = params.ext.filter(|s| !s.is_empty()).map(str::to_lowercase);
    let missing_set = if params.missing { Some(&lib.missing_ids) } else { None };

    // Choose smallest candidate set from inverted indexes, whitelists, or on-demand FTS5.
    // HARD RED-TEAM INVARIANT:
    // 1) FTS5 `fts_assets` ALREADY indexes `ocr_text`, so `ocr_by_id` loaded from Store NEVER
    //    short-circuits FTS5! We only bypass FTS5 when `lib.ocr_overlay_dirty` is true
    //    (unpersisted in-memory OCR injection via `set_ocr_map()`).
    // 2) FTS5 trigram NEVER runs on `< 3`-char terms (e.g. 1–2 char CJK "设计");
    //    `fts_search_ids` returns `Ok(None)` when no term qualifies, and even when FTS5 narrows
    //    candidates on `>= 3`-char terms, ALL expressions (including `< 3`-char terms & OR/NOT)
    //    are verified in Rust memory below!
    enum CandSource<'a> {
        SliceU32(&'a [u32]),
        AllRange(usize),
        IdSet(Vec<usize>),
    }

    let mut skip_deleted = false;
    let mut skip_tag = false;
    let mut skip_folder = false;
    let mut skip_id = false;
    let mut skip_whitelist = false;
    let mut skip_missing = false;
    let mut skip_ext = false;
    let mut skip_untagged = false;
    let mut skip_unfiled = false;

    let mut best_kind: Option<&str> = None;
    let mut best_len = usize::MAX;
    let mut best_vec: Option<Vec<usize>> = None;
    let mut best_slice: Option<&'a [u32]> = None;

    if params.deleted_only {
        best_kind = Some("deleted");
        best_len = lib.deleted_set_idx.len();
    }
    if let Some(ref iset) = id_filter {
        if iset.len() < best_len {
            best_kind = Some("id");
            best_len = iset.len();
        }
    }
    if let Some(wl) = id_whitelist {
        if wl.len() < best_len {
            best_kind = Some("whitelist");
            best_len = wl.len();
        }
    }
    if let Some(mset) = missing_set {
        if mset.len() < best_len {
            best_kind = Some("missing");
            best_len = mset.len();
        }
    }
    if !include_deleted {
        if let Some(ref expanded) = tag_expanded {
            if expanded.len() == 1 {
                let l = lib.tag_items.get(&expanded[0]).map(|s| s.len()).unwrap_or(0);
                if l < best_len {
                    best_kind = Some("tag");
                    best_len = l;
                }
            } else {
                let mut merged = Vec::new();
                for t in expanded {
                    if let Some(v) = lib.tag_items.get(t) {
                        merged.extend(v.iter().map(|&i| i as usize));
                    }
                }
                merged.sort_unstable();
                merged.dedup();
                if merged.len() < best_len {
                    best_kind = Some("tag_merged");
                    best_len = merged.len();
                    best_vec = Some(merged);
                }
            }
        }
        if let Some(ref el) = ext_low {
            let l = lib.ext_items.get(el).map(|s| s.len()).unwrap_or(0);
            if l < best_len {
                best_kind = Some("ext");
                best_len = l;
            }
        }
        if params.untagged && lib.untagged_set.len() < best_len {
            best_kind = Some("untagged");
            best_len = lib.untagged_set.len();
        }
        if params.unfiled && lib.unfiled_set.len() < best_len {
            best_kind = Some("unfiled");
            best_len = lib.unfiled_set.len();
        }
        if let Some(ref fids) = folder_ids {
            if fids.len() == 1 {
                let fid = fids.iter().next().unwrap();
                let l = lib.folder_items.get(fid).map(|s| s.len()).unwrap_or(0);
                if l < best_len {
                    best_kind = Some("folder");
                    best_len = l;
                }
            } else {
                let mut merged: Vec<usize> = Vec::new();
                for fid in fids {
                    if let Some(v) = lib.folder_items.get(fid) {
                        merged.extend(v.iter().map(|&i| i as usize));
                    }
                }
                merged.sort_unstable();
                merged.dedup();
                if merged.len() < best_len {
                    best_kind = Some("folder_merged");
                    best_len = merged.len();
                    best_vec = Some(merged);
                }
            }
        }
        for tf in &req_filters {
            match tf {
                TokenFilter::Tag { expanded, neg: false, .. } => {
                    if expanded.len() == 1 {
                        let s = lib.tag_items.get(&expanded[0]).map(Vec::as_slice);
                        let l = s.map(|x| x.len()).unwrap_or(0);
                        if l < best_len {
                            best_kind = Some("q_slice");
                            best_len = l;
                            best_slice = s;
                            best_vec = None;
                        }
                    } else {
                        let mut merged = Vec::new();
                        for t in expanded {
                            if let Some(v) = lib.tag_items.get(t) {
                                merged.extend(v.iter().map(|&i| i as usize));
                            }
                        }
                        merged.sort_unstable();
                        merged.dedup();
                        if merged.len() < best_len {
                            best_kind = Some("q_tag");
                            best_len = merged.len();
                            best_vec = Some(merged);
                            best_slice = None;
                        }
                    }
                }
                TokenFilter::Ext { val, neg: false } => {
                    let s = lib.ext_items.get(val.as_str()).map(Vec::as_slice);
                    let l = s.map(|x| x.len()).unwrap_or(0);
                    if l < best_len {
                        best_kind = Some("q_slice");
                        best_len = l;
                        best_slice = s;
                        best_vec = None;
                    }
                }
                TokenFilter::U8Eq { field: U8Field::Domain, val, neg: false } => {
                    let di = (*val as usize).min(8);
                    let s = lib.domain_items[di].as_slice();
                    if s.len() < best_len {
                        best_kind = Some("q_slice");
                        best_len = s.len();
                        best_slice = Some(s);
                        best_vec = None;
                    }
                }
                _ => {}
            }
        }
    }

    // Consult SQLite FTS5 only after O(1) in-memory inverted indexes: if a narrow inverted index
    // (e.g. `tag:xxx` or a small folder) already bounded candidates to <= 2048 records, direct
    // Rust memory verification is 100x faster than materializing global FTS5 IDs from SQLite.
    if !req_terms.is_empty() && !lib.ocr_overlay_dirty && best_len > 2048 {
        if let Some(ref mtx) = lib.store {
            let fts_hits: Option<Vec<usize>> = {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if guard.has_fts_index() {
                    match guard.fts_search_ids(&req_terms) {
                        Ok(Some(ids)) => {
                            let mut idxs: Vec<usize> = ids
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(id).copied())
                                .collect();
                            // Also include videos whose in-memory bookmark notes or NFO metadata match
                            // any required term so FTS5 pre-filtering never hides them!
                            if !lib.video_bookmark_text_by_idx.is_empty() {
                                for (&idx, btxt) in lib.video_bookmark_text_by_idx.iter() {
                                    if req_terms.iter().any(|t| contains_ignore_case(btxt, t)) {
                                        idxs.push(idx as usize);
                                    }
                                }
                            }
                            if !lib.nfo_text_by_idx.is_empty() {
                                for (&idx, ntxt) in lib.nfo_text_by_idx.iter() {
                                    if req_terms.iter().any(|t| contains_ignore_case(ntxt, t)) {
                                        idxs.push(idx as usize);
                                    }
                                }
                            }
                            idxs.sort_unstable();
                            idxs.dedup();
                            Some(idxs)
                        }
                        _ => None,
                    }
                } else {
                    None
                }
            };
            if let Some(v) = fts_hits {
                if v.len() < best_len {
                    best_kind = Some("fts");
                    best_len = v.len();
                    best_vec = Some(v);
                }
            }
        }
    }

    let source = if let Some(kind) = best_kind {
        if best_len == 0 {
            return (QueryPage::Records(Vec::new()), 0, 0);
        }
        // O(1) zero-allocation fast path for pure single-index `count_only` queries
        // (e.g. Smart Folder/sidebar badge counts like `tag="hero"`, `folder=fid`, `ext="png"`).
        if params.count_only
            && !params.need_bytes
            && !params.mcp_context
            && query_expr.is_none()
            && cond_pred.is_none()
            && blacklist_idx.is_none()
        {
            const F_DEL: u16 = 1 << 0;
            const F_INC_DEL: u16 = 1 << 1;
            const F_ID: u16 = 1 << 2;
            const F_WL: u16 = 1 << 3;
            const F_MISS: u16 = 1 << 4;
            const F_FOLDER: u16 = 1 << 5;
            const F_TAG: u16 = 1 << 6;
            const F_UNTAGGED: u16 = 1 << 7;
            const F_UNFILED: u16 = 1 << 8;
            const F_EXT: u16 = 1 << 9;
            let active_mask: u16 = (u16::from(params.deleted_only) * F_DEL)
                | (u16::from(include_deleted && !params.deleted_only) * F_INC_DEL)
                | (u16::from(id_filter.is_some()) * F_ID)
                | (u16::from(id_whitelist.is_some()) * F_WL)
                | (u16::from(missing_set.is_some()) * F_MISS)
                | (u16::from(folder_ids.is_some()) * F_FOLDER)
                | (u16::from(tag_expanded.is_some()) * F_TAG)
                | (u16::from(params.untagged) * F_UNTAGGED)
                | (u16::from(params.unfiled) * F_UNFILED)
                | (u16::from(ext_low.is_some()) * F_EXT);
            let want_mask = match kind {
                "deleted" => F_DEL,
                "tag" | "tag_merged" => F_TAG,
                "ext" => F_EXT,
                "folder" | "folder_merged" => F_FOLDER,
                "untagged" => F_UNTAGGED,
                "unfiled" => F_UNFILED,
                _ => 0,
            };
            if want_mask != 0 && active_mask == want_mask {
                return (QueryPage::Records(Vec::new()), best_len, 0);
            }
        }
        if matches!(kind, "deleted" | "whitelist" | "fts" | "folder" | "tag" | "ext" | "q_slice")
            || best_len * 2 < lib.records.len()
        {
            match kind {
                "tag" => {
                    skip_deleted = true;
                    skip_tag = true;
                    let t0 = &tag_expanded.as_ref().unwrap()[0];
                    CandSource::SliceU32(lib.tag_items.get(t0).map(Vec::as_slice).unwrap_or(&[]))
                }
                "ext" => {
                    skip_deleted = true;
                    skip_ext = true;
                    CandSource::SliceU32(
                        lib.ext_items
                            .get(ext_low.as_ref().unwrap())
                            .map(Vec::as_slice)
                            .unwrap_or(&[]),
                    )
                }
                "folder" => {
                    skip_deleted = true;
                    skip_folder = true;
                    let fid = folder_ids.as_ref().unwrap().iter().next().unwrap();
                    CandSource::SliceU32(
                        lib.folder_items.get(fid).map(Vec::as_slice).unwrap_or(&[]),
                    )
                }
                "q_slice" => {
                    skip_deleted = true;
                    CandSource::SliceU32(best_slice.unwrap_or(&[]))
                }
                _ => {
                    let mut v: Vec<usize> = match kind {
                        "deleted" => {
                            skip_deleted = true;
                            lib.deleted_set_idx.iter().copied().collect()
                        }
                        "id" => {
                            skip_id = true;
                            id_filter
                                .as_ref()
                                .unwrap()
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(*id).copied())
                                .collect()
                        }
                        "whitelist" => {
                            skip_whitelist = true;
                            id_whitelist
                                .unwrap()
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(id).copied())
                                .collect()
                        }
                        "missing" => {
                            skip_missing = true;
                            missing_set
                                .unwrap()
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(id).copied())
                                .collect()
                        }
                        "tag_merged" => {
                            skip_deleted = true;
                            skip_tag = true;
                            best_vec.take().unwrap_or_default()
                        }
                        "untagged" => {
                            skip_deleted = true;
                            skip_untagged = true;
                            lib.untagged_set.iter().copied().collect()
                        }
                        "unfiled" => {
                            skip_deleted = true;
                            skip_unfiled = true;
                            lib.unfiled_set.iter().copied().collect()
                        }
                        "folder_merged" => {
                            skip_deleted = true;
                            skip_folder = true;
                            best_vec.take().unwrap_or_default()
                        }
                        "fts" => {
                            // FTS table includes deleted rows too; do NOT set skip_deleted!
                            best_vec.take().unwrap_or_default()
                        }
                        _ => {
                            skip_deleted = true;
                            best_vec.take().unwrap_or_default()
                        }
                    };
                    if v.len() > 1
                        && !matches!(kind, "tag_merged" | "folder_merged" | "q_tag" | "fts")
                    {
                        v.sort_unstable();
                    }
                    CandSource::IdSet(v)
                }
            }
        } else {
            CandSource::AllRange(lib.records.len())
        }
    } else {
        CandSource::AllRange(lib.records.len())
    };

    let cand_len = match &source {
        CandSource::SliceU32(s) => s.len(),
        CandSource::AllRange(n) => *n,
        CandSource::IdSet(v) => v.len(),
    };

    // Every candidate source visits records in increasing position order. A chronological
    // library can reuse that order (or its reverse) without a bitmap or a second scan.
    let default_order = if params.count_only || include_deleted || field != SortField::Btime || asc {
        None
    } else if best_kind.is_none() {
        Some(lib.default_order())
    } else {
        lib.cached_default_order().filter(|order| {
            // Sorting sparse postings costs less than scanning the entire mixed order.
            !matches!(order.record_order, RecordOrder::Mixed) || cand_len >= order.indices.len().div_ceil(32)
        })
    };
    let mut hits = if default_order.is_some_and(|o| matches!(o.record_order, RecordOrder::Mixed)) {
        vec![0u64; lib.records.len().div_ceil(64)]
    } else {
        Vec::new()
    };
    let mut rows: Vec<&'a ItemRecord> = if params.count_only || !hits.is_empty() {
        Vec::new()
    } else {
        Vec::with_capacity(cand_len.min(4096))
    };
    let mut matched_count = 0usize;
    let mut total_bytes = 0u64;

    let now_ms = chrono::Utc::now().timestamp_millis();
    let cold_text_hits: Option<HashMap<String, HashSet<String>>> = if lib.has_cold_text_content {
        if let (Some(ref expr), Some(ref mtx)) = (&query_expr, &lib.store) {
            let mut all_terms: Vec<&str> = Vec::new();
            expr.collect_all_terms(&mut all_terms);
            if all_terms.is_empty() {
                None
            } else {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                let mut map: HashMap<String, HashSet<String>> = HashMap::new();
                for t in all_terms {
                    if !map.contains_key(t) {
                        // Use indexed FTS5 `body_text` lookup for >=3-char eligible terms on large
                        // libraries, falling back to substring scan ONLY for <3-char or non-FTS DBs.
                        let hit_ids = match guard.fts_search_body_text_ids(t) {
                            Ok(Some(ids)) => Ok(ids),
                            _ => guard.search_text_content_substring(t),
                        };
                        if let Ok(ids) = hit_ids {
                            map.insert(t.to_string(), ids.into_iter().collect());
                        }
                    }
                }
                Some(map)
            }
        } else {
            None
        }
    } else {
        None
    };

    let eval_ctx = QueryEvalCtx {
        lib,
        folder_names: effective_folder_names,
        use_ocr,
        now_ms,
        cold_text_hits: cold_text_hits.as_ref(),
    };

    let tag_matcher = tag_expanded.map(TagMatcher::from_expanded);
    let cond_needs_sparse = cond_pred
        .as_ref()
        .is_some_and(CompiledConditions::uses_sparse_maps);

    let mut eval_idx = |idx: usize| {
        let m = &lib.records[idx];
        if params.mcp_context && lib.is_rec_mcp_hidden(m) {
            return;
        }
        if !skip_deleted {
            if m.is_deleted && !include_deleted {
                return;
            }
            if params.deleted_only && !m.is_deleted {
                return;
            }
        }
        if !skip_id {
            if let Some(ref iset) = id_filter {
                if !iset.contains(m.id.as_str()) {
                    return;
                }
            }
        }
        if !skip_whitelist {
            if let Some(wl) = id_whitelist {
                if !wl.contains(&m.id) {
                    return;
                }
            }
        }
        if let Some(ref bl) = blacklist_idx {
            if bl.contains(&idx) {
                return;
            }
        }
        if !skip_missing {
            if let Some(mset) = missing_set {
                if !mset.contains(&m.id) {
                    return;
                }
            }
        }
        if !skip_folder {
            if let Some(ref fids) = folder_ids {
                if m.folders.is_empty() || !m.folders.iter().any(|fid| fids.contains(fid)) {
                    return;
                }
            }
        }
        if !skip_tag {
            if let Some(ref tm) = tag_matcher {
                if !tm.matches(&m.tags) {
                    return;
                }
            }
        }
        if !skip_untagged && params.untagged && !m.tags.is_empty() {
            return;
        }
        if !skip_unfiled && params.unfiled && !m.folders.is_empty() {
            return;
        }
        if !skip_ext {
            if let Some(ref el) = ext_low {
                if m.ext_lower.as_str() != el.as_str() {
                    return;
                }
            }
        }
        if let Some(ref expr) = query_expr {
            if !expr.matches(m, &eval_ctx) {
                return;
            }
        }
        if let Some(ref cp) = cond_pred {
            let matched = if cond_needs_sparse {
                let wrapped = ItemWithSparse { rec: m, lib };
                cp.matches_ref(&wrapped)
            } else {
                cp.matches_ref(m)
            };
            if !matched {
                return;
            }
        }
        matched_count += 1;
        if !hits.is_empty() {
            hits[idx / 64] |= 1 << (idx % 64);
        } else if !params.count_only {
            rows.push(m);
        }
        if params.need_bytes {
            total_bytes = total_bytes.saturating_add(m.size.unwrap_or(0).max(0) as u64);
        }
    };

    match &source {
        CandSource::SliceU32(s) => {
            for &idx in *s {
                eval_idx(idx as usize);
            }
        }
        CandSource::AllRange(n) => {
            for idx in 0..*n {
                eval_idx(idx);
            }
        }
        CandSource::IdSet(v) => {
            for &idx in v {
                eval_idx(idx);
            }
        }
    }

    if params.count_only {
        return (QueryPage::Records(Vec::new()), matched_count, total_bytes);
    }

    let total = matched_count;
    if params.offset >= total {
        return (QueryPage::Records(Vec::new()), total, total_bytes);
    }
    let need = match params.limit {
        None => total,
        Some(0) => return (QueryPage::Records(Vec::new()), total, total_bytes),
        Some(lim) => params.offset.saturating_add(lim).min(total),
    };
    if let Some(order) = default_order {
        if hits.is_empty() {
            if matches!(order.record_order, RecordOrder::Reverse) {
                rows.reverse();
            }
            return (QueryPage::Records(page_slice(rows, params.offset, need)), total, total_bytes);
        }
        let len = need - params.offset;
        let mut page = Vec::with_capacity(len);
        page.extend(
            order.indices.iter().copied()
                .filter(|&i| hits[i / 64] & (1 << (i % 64)) != 0)
                .skip(params.offset)
                .take(len),
        );
        return (QueryPage::Indices(Cow::Owned(page)), total, total_bytes);
    }

    fn page_slice(rows: Vec<&ItemRecord>, offset: usize, end: usize) -> Vec<&ItemRecord> {
        if offset == 0 && end == rows.len() { rows } else { rows[offset..end].to_vec() }
    }

    #[inline]
    fn sort_and_page<'a, F>(
        mut rows: Vec<&'a ItemRecord>,
        offset: usize,
        need: usize,
        unstable: bool,
        mut cmp: F,
    ) -> Vec<&'a ItemRecord>
    where
        F: FnMut(&&'a ItemRecord, &&'a ItemRecord) -> std::cmp::Ordering,
    {
        let total = rows.len();
        if need < total && need.saturating_mul(4) < total {
            rows.select_nth_unstable_by(need - 1, &mut cmp);
            if unstable {
                rows[..need].sort_unstable_by(cmp);
            } else {
                rows[..need].sort_by(cmp);
            }
        } else if unstable {
            rows.sort_unstable_by(cmp);
        } else {
            rows.sort_by(cmp);
        }
        page_slice(rows, offset, need)
    }

    let page = if field == SortField::Random {
        let eff_seed = parse_random_seed(params.sort).unwrap_or(rand_seed);
        sort_and_page(rows, params.offset, need, true, |a, b| {
            let ka = splitmix64(eff_seed ^ (a.order_pos as u64));
            let kb = splitmix64(eff_seed ^ (b.order_pos as u64));
            ka.cmp(&kb).then_with(|| a.order_pos.cmp(&b.order_pos))
        })
    } else if matches!(
        field,
        SortField::Color | SortField::PlayCount | SortField::LastViewed
    ) {
        sort_and_page(rows, params.offset, need, false, |a, b| {
            cmp_items_lib(lib, a, b, field, asc)
        })
    } else if field == SortField::Bm25 {
        let mut pos_terms: Vec<&str> = Vec::new();
        if let Some(ref expr) = query_expr {
            expr.collect_positive_terms(&mut pos_terms);
        }
        let fallback_tokens: Vec<String> = if pos_terms.is_empty() {
            params
                .q
                .map(split_query)
                .unwrap_or_default()
                .into_iter()
                .filter(|t| !t.is_empty() && !t.starts_with('-') && !FILTER_RE.is_match(t))
                .collect()
        } else {
            Vec::new()
        };
        let eff_terms: Vec<&str> = if !pos_terms.is_empty() {
            pos_terms
        } else {
            fallback_tokens.iter().map(String::as_str).collect()
        };
        if eff_terms.is_empty() {
            sort_and_page(rows, params.offset, need, false, |a, b| {
                cmp_items(a, b, SortField::Btime, false).then_with(|| a.order_pos.cmp(&b.order_pos))
            })
        } else {
            let full_phrase: Option<String> = if eff_terms.len() == 1 {
                Some(eff_terms[0].to_string())
            } else {
                Some(eff_terms.join(" "))
            };
            let scores = score_bm25f_candidates(
                lib,
                &rows,
                &eff_terms,
                full_phrase.as_deref(),
                effective_folder_names,
                use_ocr,
            );
            let mut scored: Vec<(&'a ItemRecord, f64)> =
                rows.into_iter().zip(scores).collect();
            let cmp_scored = |a: &(&'a ItemRecord, f64), b: &(&'a ItemRecord, f64)| {
                let ord = if asc {
                    a.1.total_cmp(&b.1)
                } else {
                    b.1.total_cmp(&a.1)
                };
                ord.then_with(|| cmp_items(a.0, b.0, SortField::Btime, false))
                    .then_with(|| a.0.order_pos.cmp(&b.0.order_pos))
            };
            let total_s = scored.len();
            if need < total_s && need.saturating_mul(4) < total_s {
                scored.select_nth_unstable_by(need - 1, cmp_scored);
                scored[..need].sort_by(cmp_scored);
            } else {
                scored.sort_by(cmp_scored);
            }
            scored[params.offset..need].iter().map(|(r, _)| *r).collect()
        }
    } else if field == SortField::Relevance {
        if let Some(ranks) = id_rank {
            sort_and_page(rows, params.offset, need, false, |a, b| {
                let ra = ranks.get(&a.id).copied().unwrap_or(usize::MAX);
                let rb = ranks.get(&b.id).copied().unwrap_or(usize::MAX);
                let ord = if asc { rb.cmp(&ra) } else { ra.cmp(&rb) };
                ord.then_with(|| a.order_pos.cmp(&b.order_pos))
            })
        } else {
            sort_and_page(rows, params.offset, need, false, |a, b| {
                cmp_items(a, b, SortField::Btime, false).then_with(|| a.order_pos.cmp(&b.order_pos))
            })
        }
    } else {
        sort_and_page(rows, params.offset, need, false, |a, b| {
            cmp_items(a, b, field, asc).then_with(|| a.order_pos.cmp(&b.order_pos))
        })
    };
    (QueryPage::Records(page), total, total_bytes)
}
