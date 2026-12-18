//! Query execution, faceted aggregation, and zero-slot neuro-symbolic / Color OT C-ABI exports.
//!
//! Zero-slot special `sort` sentinels on `trove_query_run_v2` (payload retrieved via `trove_query_facets_json`
//! and released automatically in `trove_query_free`):
//! - "__compile_conditions__": compile filter values without opening a library.
//! - "__smart_folder__": persist filter values and structured search chips.
//! - "__filter_probes__": scoped palette counts or actionable zero-result suggestions.
//! - `"__count_only__"`: zero-allocation dry-count fast path (`0.011 ms`).
//! - `"__conditions_schema__"`: cached SSoT Draft-2020-12 JSON Schema + bilingual catalog.
//! - `"__mus_relax__"`: static contradiction detector + `<1 ms` deletion-based MUS counterfactual relaxation.
//! - `"__oklab_ot__"`: library-wide Sliced-W2 + Exact OKLab EMD / Partial OT recipe search & barycenter.

use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};
use trove_core::color_ot::{
    parse_color_weight, sliced_w2_signature, ColorWeight, OkLabMass,
};
use trove_core::trove_conditions::{
    conditions_schema_bundle_json, diagnose_and_relax, filters, EvalItem,
};
use trove_core::{query_v2_filtered, ItemRecord, Library, QueryParams};
use trove_types::{
    color_bucket_idx, color_bucket_label, format_idx_lower, shape_idx, ASSET_DOMAIN_COUNT,
    ASSET_REPRESENTATION_COUNT, COLOR_BUCKETS, FORMAT_ORDER, FORMAT_ORDER_LEN, SHAPE_VALUES,
};

use crate::{cstr_opt, ffi_guard, into_c_string, top_counts, QueryPositions, TroveLib, TroveQuery};

/// Zero-overhead atomic guard so normal queries never acquire `SPECIAL_QUERY_JSON` mutex.
static SPECIAL_QUERY_COUNT: AtomicUsize = AtomicUsize::new(0);
static SPECIAL_QUERY_JSON: OnceLock<Mutex<HashMap<usize, String>>> = OnceLock::new();

fn register_special_query_json(ptr: *mut TroveQuery, payload: String) {
    let map = SPECIAL_QUERY_JSON.get_or_init(|| Mutex::new(HashMap::new()));
    let mut g = map.lock().unwrap_or_else(|e| e.into_inner());
    if g.insert(ptr as usize, payload).is_none() {
        SPECIAL_QUERY_COUNT.fetch_add(1, Ordering::AcqRel);
    }
}

fn get_special_query_json(ptr: *const TroveQuery) -> Option<String> {
    if SPECIAL_QUERY_COUNT.load(Ordering::Acquire) == 0 {
        return None;
    }
    let map = SPECIAL_QUERY_JSON.get()?;
    let g = map.lock().unwrap_or_else(|e| e.into_inner());
    g.get(&(ptr as usize)).cloned()
}

fn unregister_special_query_json(ptr: *mut TroveQuery) {
    if SPECIAL_QUERY_COUNT.load(Ordering::Acquire) == 0 {
        return;
    }
    if let Some(map) = SPECIAL_QUERY_JSON.get() {
        let mut g = map.lock().unwrap_or_else(|e| e.into_inner());
        if g.remove(&(ptr as usize)).is_some() {
            SPECIAL_QUERY_COUNT.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

/// Extract numeric attribute value in base units from an `ItemRecord` for exact MUS quantile relaxation.
fn extract_record_numeric(lib: &Library, rec: &ItemRecord, prop: &str) -> Option<f64> {
    let _ = lib;
    match prop {
        "width" => rec.width,
        "height" => rec.height,
        "fileSize" => rec.size.map(|s| s as f64),
        "duration" => rec.item_duration(),
        "bpm" => rec.item_audio_bpm(),
        "iso" => rec.item_exif_iso(),
        "aperture" => rec.item_exif_aperture(),
        "focalLength" => rec.item_exif_focal_length(),
        "shutter" => rec.item_exif_shutter(),
        "steps" => rec.item_ai_steps(),
        "cfgScale" => rec.item_ai_cfg(),
        "memberCount" => Some(rec.item_member_count() as f64),
        "audioLufs" => rec.item_audio_lufs(),
        "meshTriangles" => rec.item_mesh_triangles(),
        "pageCount" => rec.item_page_count(),
        "fps" => rec.item_video_fps(),
        "videoBitrate" => rec.item_video_bitrate_kbps(),
        "videoBookmarks" => Some(rec.item_video_bookmark_count() as f64),
        "playCount" => Some(rec.item_play_count() as f64),
        "aestheticScore" => rec.item_qual_aesthetic(),
        "sharpScore" => rec.item_qual_sharp(),
        "blurScore" => rec.item_qual_blur(),
        "revisionCount" => Some(rec.item_revision_count() as f64),
        "toneKey" => lib.get_tone_sig_by_idx(rec.order_pos).map(|s| s.key_pct()),
        "toneContrast" => lib.get_tone_sig_by_idx(rec.order_pos).map(|s| s.contrast_pct()),
        "colorChroma" => lib.get_tone_sig_by_idx(rec.order_pos).map(|s| s.chroma_pct()),
        "colorTemp" => lib.get_tone_sig_by_idx(rec.order_pos).map(|s| s.warmth_score()),
        _ => None,
    }
}

fn parse_palette_array(val: &Value) -> Vec<ColorWeight> {
    let Some(arr) = val.as_array() else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            let obj = item.as_object()?;
            let rgb = obj.get("rgb").and_then(|v| v.as_array()).and_then(|a| {
                if a.len() >= 3 {
                    Some([
                        a[0].as_u64()?.min(255) as u8,
                        a[1].as_u64()?.min(255) as u8,
                        a[2].as_u64()?.min(255) as u8,
                    ])
                } else {
                    None
                }
            });
            let hex = obj.get("hex").and_then(|v| v.as_str());
            let w = obj
                .get("weight")
                .or_else(|| obj.get("ratio"))
                .and_then(|v| v.as_f64())
                .unwrap_or(1.0) as f32;
            parse_color_weight(rgb, hex, w)
        })
        .collect()
}

#[derive(Debug, Deserialize)]
struct IdFilterEnvelope {
    #[serde(default)]
    include: Option<Vec<String>>,
    #[serde(default)]
    exclude: Option<Vec<String>>,
}

/// Parses `id_whitelist_json_utf8` supporting both legacy JSON array `["id1", ...]`
/// and zero-slot envelope `{"include": [...], "exclude": [...]}` for O(|excluded|) blacklists.
fn parse_id_filter_json(raw: &str) -> (Option<Vec<String>>, Option<HashSet<String>>) {
    let trimmed = raw.trim();
    if trimmed.starts_with('{') {
        if let Ok(env) = serde_json::from_str::<IdFilterEnvelope>(trimmed) {
            let bl = env
                .exclude
                .and_then(|v| (!v.is_empty()).then(|| v.into_iter().collect::<HashSet<String>>()));
            return (env.include, bl);
        }
        return (None, None);
    }
    let wl = serde_json::from_str::<Vec<String>>(trimmed).ok();
    (wl, None)
}

fn special_result(payload: String, total: usize) -> *mut TroveQuery {
    let ptr = Box::into_raw(Box::new(TroveQuery {
        indices: Vec::new(),
        max_idx: 0,
        total,
        total_bytes: 0,
        pos_map: OnceLock::new(),
    }));
    register_special_query_json(ptr, payload);
    ptr
}

#[no_mangle]
pub extern "C" fn trove_query_run_v2(
    lib: *const TroveLib,
    q_utf8: *const c_char,
    folder_utf8: *const c_char,
    tag_utf8: *const c_char,
    ext_utf8: *const c_char,
    sort_utf8: *const c_char,
    id_whitelist_json_utf8: *const c_char,
    conditions_json_utf8: *const c_char,
    include_deleted: bool,
    deleted_only: bool,
    unfiled: bool,
    untagged: bool,
    missing: bool,
    rand_seed: u64,
) -> *mut TroveQuery {
    ffi_guard(std::ptr::null_mut(), || {
        let sort_str = cstr_opt(sort_utf8).unwrap_or("btime_desc");

        if sort_str == "__conditions_schema__" {
            return special_result(
                conditions_schema_bundle_json().to_string(),
                trove_core::trove_conditions::PROPERTY_ORDER.len(),
            );
        }
        let conds: Option<Value> = cstr_opt(conditions_json_utf8)
            .and_then(|s| serde_json::from_str::<Value>(s).ok());
        if sort_str == "__smart_folder__" {
            let Some(fields) = conds else { return std::ptr::null_mut() };
            return special_result(filters::smart_folder(&fields).to_string(), 1);
        }
        if sort_str == "__compile_conditions__" {
            let Some(fields) = conds else { return std::ptr::null_mut() };
            let groups = filters::filter_groups(&fields);
            let n = groups.len();
            return special_result(Value::Array(groups).to_string(), n);
        }
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let (whitelist_vec, blacklist): (Option<Vec<String>>, Option<HashSet<String>>) =
            cstr_opt(id_whitelist_json_utf8)
                .map(parse_id_filter_json)
                .unwrap_or((None, None));
        let rank_map = whitelist_vec
            .as_ref()
            .filter(|_| sort_str.starts_with("relevance"))
            .map(|ids| {
                let mut ranks = HashMap::with_capacity(ids.len());
                for (rank, id) in ids.iter().enumerate() {
                    ranks.entry(id.clone()).or_insert(rank);
                }
                ranks
            });
        let whitelist: Option<HashSet<String>> = whitelist_vec.map(|ids| ids.into_iter().collect());

        let mut folder = cstr_opt(folder_utf8);
        let mut tag = cstr_opt(tag_utf8);
        let mut is_unfiled = unfiled;
        let mut is_untagged = untagged;
        let mut is_missing = missing;

        if folder == Some("__unfiled__") {
            folder = None;
            is_unfiled = true;
        } else if folder == Some("__missing__") {
            folder = None;
            is_missing = true;
        }
        if tag == Some("__untagged__") {
            tag = None;
            is_untagged = true;
        }

        if sort_str == "__tone_optics__" {
            let req_obj = conds.as_ref().and_then(|v| v.as_object());
            let op_name = req_obj
                .and_then(|o| o.get("op"))
                .and_then(|v| v.as_str())
                .unwrap_or("density");
            if op_name == "backfill" {
                let max_items = req_obj
                    .and_then(|o| o.get("maxItems"))
                    .and_then(|v| v.as_u64())
                    .unwrap_or(192)
                    .clamp(1, 2048) as usize;
                let (upgraded, pixel_exact, remaining) = {
                    let mut lw = handle.write_lib();
                    lw.backfill_tone_index_batch(max_items)
                };
                let payload = json!({
                    "status": "success",
                    "op": "backfill",
                    "upgraded": upgraded,
                    "pixelExact": pixel_exact,
                    "remaining": remaining,
                })
                .to_string();
                let ptr = Box::into_raw(Box::new(TroveQuery {
                    indices: Vec::new(),
                    max_idx: 0,
                    total: upgraded,
                    total_bytes: 0,
                    pos_map: OnceLock::new(),
                }));
                register_special_query_json(ptr, payload);
                return ptr;
            }
        }

        let l = handle.read_lib();

        if sort_str == "__filter_probes__" {
            let Some(request) = conds else { return std::ptr::null_mut() };
            let scope_q = cstr_opt(q_utf8).unwrap_or_default();
            let ext = cstr_opt(ext_utf8);
            let mut excluded = blacklist.clone().unwrap_or_default();
            if let Some(ids) = request["semanticIds"].as_array() {
                excluded.extend(ids.iter().filter_map(Value::as_str).map(str::to_owned));
            }
            let hits = filters::probe_filters(&request, |search, fields, drop_semantic| {
                let combined;
                let q = match (scope_q.is_empty(), search.is_empty()) {
                    (true, true) => None,
                    (true, false) => Some(search),
                    (false, true) => Some(scope_q),
                    (false, false) => {
                        combined = format!("({search}) ({scope_q})");
                        Some(combined.as_str())
                    }
                };
                let mut groups = filters::filter_groups(fields);
                if let Some(inherited) = request["scopeGroups"].as_array() {
                    groups.extend_from_slice(inherited);
                }
                let conditions = (!groups.is_empty()).then_some(Value::Array(groups));
                let params = QueryParams {
                    folder, tag, ext, q, sort: "btime_desc", include_deleted, deleted_only,
                    untagged: is_untagged, unfiled: is_unfiled, missing: is_missing,
                    conditions: conditions.as_ref(), need_bytes: false, count_only: true,
                    ..Default::default()
                };
                let mask = if drop_semantic { blacklist.as_ref() } else { (!excluded.is_empty()).then_some(&excluded) };
                query_v2_filtered(&l, &params, whitelist.as_ref(), mask, None, rand_seed).1
            });
            return special_result(json!({"hits": hits}).to_string(), hits.len());
        }

        // Zero-slot Sentinel 2: Static Contradiction + `<1 ms` MUS Counterfactual Relaxation Engine
        if sort_str == "__mus_relax__" {
            let Some(ref root_conds) = conds else {
                let payload = json!({
                    "totalMatched": 0,
                    "isZeroHit": true,
                    "ruleCount": 0,
                    "staticConflicts": [],
                    "musRuleIndices": [],
                    "suggestions": [],
                    "elapsedUs": 0,
                })
                .to_string();
                let ptr = Box::into_raw(Box::new(TroveQuery {
                    indices: Vec::new(),
                    max_idx: 0,
                    total: 0,
                    total_bytes: 0,
                    pos_map: OnceLock::new(),
                }));
                register_special_query_json(ptr, payload);
                return ptr;
            };

            let ext_opt = cstr_opt(ext_utf8);
            let q_opt = cstr_opt(q_utf8);

            let count_probe = |c: &Value| -> usize {
                let effective = if c.is_null() || c.as_array().is_some_and(Vec::is_empty) {
                    None
                } else {
                    Some(c)
                };
                let qp = QueryParams {
                    folder,
                    tag,
                    ext: ext_opt,
                    q: q_opt,
                    sort: "btime_desc",
                    offset: 0,
                    limit: None,
                    include_deleted,
                    deleted_only,
                    untagged: is_untagged,
                    unfiled: is_unfiled,
                    missing: is_missing,
                    conditions: effective,
                    need_bytes: false,
                    count_only: true,
                    ..Default::default()
                };
                let (_, total, _) = query_v2_filtered(
                    &l,
                    &qp,
                    whitelist.as_ref(),
                    blacklist.as_ref(),
                    None,
                    rand_seed,
                );
                total
            };

            let sample_numeric = |prop: &str, c: &Value| -> Vec<f64> {
                let effective = if c.is_null() || c.as_array().is_some_and(Vec::is_empty) {
                    None
                } else {
                    Some(c)
                };
                let qp = QueryParams {
                    folder,
                    tag,
                    ext: ext_opt,
                    q: q_opt,
                    sort: "btime_desc",
                    offset: 0,
                    limit: Some(4096),
                    include_deleted,
                    deleted_only,
                    untagged: is_untagged,
                    unfiled: is_unfiled,
                    missing: is_missing,
                    conditions: effective,
                    need_bytes: false,
                    count_only: false,
                    ..Default::default()
                };
                let (rows, _, _) = query_v2_filtered(
                    &l,
                    &qp,
                    whitelist.as_ref(),
                    blacklist.as_ref(),
                    None,
                    rand_seed,
                );
                let mut vals = Vec::with_capacity(rows.len());
                for r in rows {
                    if let Some(v) = extract_record_numeric(&l, r, prop) {
                        if v.is_finite() {
                            vals.push(v);
                        }
                    }
                }
                vals
            };

            let base_count = count_probe(root_conds);
            let diag = diagnose_and_relax(
                root_conds,
                base_count,
                count_probe,
                Some(sample_numeric),
                8,
            );
            let total_sugs = diag.suggestions.len();
            let payload = serde_json::to_string(&diag).unwrap_or_else(|_| "{}".to_string());
            return special_result(payload, total_sugs);
        }

        // Zero-slot Sentinel 3: Library-Wide Sliced-W2 + Exact OKLab EMD / Partial OT / Barycenter
        if sort_str == "__oklab_ot__" {
            let req_obj = conds
                .as_ref()
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let op = req_obj
                .get("op")
                .or_else(|| req_obj.get("mode"))
                .and_then(|v| v.as_str())
                .unwrap_or("recipe")
                .trim()
                .to_ascii_lowercase();
            let limit = req_obj
                .get("limit")
                .or_else(|| req_obj.get("topK"))
                .and_then(|v| v.as_u64())
                .unwrap_or(48)
                .clamp(1, 2000) as usize;

            // Honor scope filters (folder/tag/ext/q/whitelist/blacklist) when any filter is active!
            let has_scope_filter = folder.is_some()
                || tag.is_some()
                || cstr_opt(ext_utf8).is_some()
                || cstr_opt(q_utf8).is_some()
                || whitelist.is_some()
                || blacklist.is_some()
                || is_unfiled
                || is_untagged
                || is_missing
                || deleted_only;
            let allowed_indices: Option<HashSet<usize>> = if has_scope_filter {
                let qp_scope = QueryParams {
                    folder,
                    tag,
                    ext: cstr_opt(ext_utf8),
                    q: cstr_opt(q_utf8),
                    sort: "btime_desc",
                    offset: 0,
                    limit: None,
                    include_deleted,
                    deleted_only,
                    untagged: is_untagged,
                    unfiled: is_unfiled,
                    missing: is_missing,
                    conditions: None,
                    need_bytes: false,
                    count_only: false,
                    ..Default::default()
                };
                let (rows, _, _) = query_v2_filtered(
                    &l,
                    &qp_scope,
                    whitelist.as_ref(),
                    blacklist.as_ref(),
                    None,
                    rand_seed,
                );
                Some(rows.into_iter().map(|r| r.order_pos).collect())
            } else {
                None
            };

            let mut out_indices = Vec::new();
            let mut max_idx = 0usize;
            let payload_val: Value = match op.as_str() {
                "similar" => {
                    let target_idx = req_obj
                        .get("itemId")
                        .and_then(|v| v.as_str())
                        .and_then(|id| l.id_to_idx.get(id).copied())
                        .or_else(|| {
                            req_obj
                                .get("itemIdx")
                                .and_then(|v| v.as_u64())
                                .map(|i| i as usize)
                        });
                    let hits = match target_idx {
                        Some(ti) => l.oklab_ot_similar(ti, limit, allowed_indices.as_ref()),
                        None => Vec::new(),
                    };
                    let hits_json: Vec<Value> = hits
                        .iter()
                        .map(|&(idx, d)| {
                            if idx > max_idx {
                                max_idx = idx;
                            }
                            out_indices.push(idx);
                            let rec = &l.records[idx];
                            json!({
                                "itemIdx": idx,
                                "itemId": rec.id,
                                "itemUid": rec.item_uid,
                                "otDistSq": d,
                                "score": (-d).exp(),
                            })
                        })
                        .collect();
                    json!({
                        "status": "success",
                        "op": "similar",
                        "hits": hits_json,
                        "count": hits_json.len(),
                    })
                }
                "barycenter" => {
                    let mut idxs: Vec<usize> = Vec::new();
                    if let Some(arr) = req_obj.get("itemIds").and_then(|v| v.as_array()) {
                        for v in arr {
                            if let Some(id) = v.as_str() {
                                if let Some(&i) = l.id_to_idx.get(id) {
                                    idxs.push(i);
                                }
                            }
                        }
                    } else if let Some(arr) = req_obj.get("itemIndices").and_then(|v| v.as_array())
                    {
                        for v in arr {
                            if let Some(i) = v.as_u64() {
                                idxs.push(i as usize);
                            }
                        }
                    }
                    let weights: Option<Vec<f32>> = req_obj
                        .get("weights")
                        .and_then(|v| v.as_array())
                        .map(|arr| {
                            arr.iter()
                                .map(|x| x.as_f64().unwrap_or(1.0) as f32)
                                .collect()
                        });
                    let k = req_obj
                        .get("k")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(6)
                        .clamp(1, 12) as usize;
                    let swatches = l.oklab_ot_barycenter(&idxs, weights.as_deref(), k);
                    let bary_masses: Vec<OkLabMass> = swatches
                        .iter()
                        .map(|s| OkLabMass {
                            lab: s.oklab,
                            weight: s.ratio,
                        })
                        .collect();
                    let sig128 = sliced_w2_signature(&bary_masses);
                    let search_lim = req_obj
                        .get("searchLimit")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0)
                        .min(2000) as usize;
                    let hits_json: Vec<Value> = if search_lim > 0 && !swatches.is_empty() {
                        let cw: Vec<ColorWeight> = swatches
                            .iter()
                            .map(|s| ColorWeight {
                                rgb: s.rgb,
                                weight: s.ratio,
                            })
                            .collect();
                        let hits =
                            l.oklab_ot_recipe_search(&cw, search_lim, false, allowed_indices.as_ref());
                        hits.iter()
                            .map(|&(idx, d)| {
                                if idx > max_idx {
                                    max_idx = idx;
                                }
                                out_indices.push(idx);
                                let rec = &l.records[idx];
                                json!({
                                    "itemIdx": idx,
                                    "itemId": rec.id,
                                    "itemUid": rec.item_uid,
                                    "otDistSq": d,
                                    "score": (-d).exp(),
                                })
                            })
                            .collect()
                    } else {
                        Vec::new()
                    };
                    json!({
                        "status": "success",
                        "op": "barycenter",
                        "swatches": swatches,
                        "signature128": sig128.map(|s| s.to_vec()),
                        "hits": hits_json,
                        "count": hits_json.len(),
                    })
                }
                _ => {
                    let recipe = req_obj
                        .get("palette")
                        .map(parse_palette_array)
                        .unwrap_or_default();
                    let partial = req_obj
                        .get("partial")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let hits =
                        l.oklab_ot_recipe_search(&recipe, limit, partial, allowed_indices.as_ref());
                    let hits_json: Vec<Value> = hits
                        .iter()
                        .map(|&(idx, d)| {
                            if idx > max_idx {
                                max_idx = idx;
                            }
                            out_indices.push(idx);
                            let rec = &l.records[idx];
                            json!({
                                "itemIdx": idx,
                                "itemId": rec.id,
                                "itemUid": rec.item_uid,
                                "otDistSq": d,
                                "score": (-d).exp(),
                            })
                        })
                        .collect();
                    json!({
                        "status": "success",
                        "op": "recipe",
                        "partial": partial,
                        "hits": hits_json,
                        "count": hits_json.len(),
                    })
                }
            };

            let total = out_indices.len();
            let ptr = Box::into_raw(Box::new(TroveQuery {
                indices: out_indices,
                max_idx,
                total,
                total_bytes: 0,
                pos_map: OnceLock::new(),
            }));
            register_special_query_json(ptr, payload_val.to_string());
            return ptr;
        }

        // Zero-slot Sentinel 4: Photographic Tone & Continuous OKLCH Optics Engine
        // Supports:
        // - `op == "density"`: live scoped 12x12 Tone Heatmap + 12x4 OKLCH Vectorscope + 3x3 counts
        // - `op == "inspect"`: full 16-bin histogram & split-tone diagnosis for `itemId` / `itemIdx`
        // - `op == "similar_tone"`: 1D-EMD histogram similarity search (optionally decoupled from color)
        if sort_str == "__tone_optics__" {
            let empty_map = serde_json::Map::new();
            let req_obj = conds
                .as_ref()
                .and_then(|v| v.as_object())
                .unwrap_or(&empty_map);
            let op = req_obj
                .get("op")
                .and_then(|v| v.as_str())
                .unwrap_or("density")
                .to_ascii_lowercase();

            let resolve_scope_indices = |base_conds: Option<&Value>| -> Vec<usize> {
                let has_scope_filter = folder.is_some()
                    || tag.is_some()
                    || cstr_opt(ext_utf8).is_some()
                    || cstr_opt(q_utf8).is_some()
                    || whitelist.is_some()
                    || blacklist.is_some()
                    || base_conds.is_some()
                    || is_unfiled
                    || is_untagged
                    || is_missing
                    || deleted_only;
                if has_scope_filter {
                    let qp_scope = QueryParams {
                        folder,
                        tag,
                        ext: cstr_opt(ext_utf8),
                        q: cstr_opt(q_utf8),
                        sort: "btime_desc",
                        offset: 0,
                        limit: None,
                        include_deleted,
                        deleted_only,
                        untagged: is_untagged,
                        unfiled: is_unfiled,
                        missing: is_missing,
                        conditions: base_conds,
                        need_bytes: false,
                        count_only: false,
                        ..Default::default()
                    };
                    let (rows, _, _) = query_v2_filtered(
                        &l,
                        &qp_scope,
                        whitelist.as_ref(),
                        blacklist.as_ref(),
                        None,
                        rand_seed,
                    );
                    rows.into_iter().map(|r| r.order_pos).collect()
                } else {
                    l.records
                        .iter()
                        .enumerate()
                        .filter(|(_, r)| include_deleted || !r.is_deleted)
                        .map(|(i, _)| i)
                        .collect()
                }
            };

            let mut out_indices = Vec::new();
            let mut max_idx = 0usize;
            let payload_val: Value = match op.as_str() {
                "inspect" => {
                    let target_idx = req_obj
                        .get("itemId")
                        .and_then(|v| v.as_str())
                        .and_then(|id| l.id_to_idx.get(id).copied())
                        .or_else(|| {
                            req_obj
                                .get("itemIdx")
                                .and_then(|v| v.as_u64())
                                .map(|i| i as usize)
                        });
                    match target_idx.and_then(|ti| l.get_tone_sig_by_idx(ti).map(|s| (ti, s))) {
                        Some((ti, sig)) => {
                            let rec = &l.records[ti];
                            json!({
                                "status": "success",
                                "op": "inspect",
                                "itemIdx": ti,
                                "itemId": rec.id,
                                "optics": sig.to_inspect_json(),
                            })
                        }
                        None => json!({
                            "status": "success",
                            "op": "inspect",
                            "optics": Value::Null,
                        }),
                    }
                }
                "similar_tone" => {
                    let target_idx = req_obj
                        .get("itemId")
                        .and_then(|v| v.as_str())
                        .and_then(|id| l.id_to_idx.get(id).copied())
                        .or_else(|| {
                            req_obj
                                .get("itemIdx")
                                .and_then(|v| v.as_u64())
                                .map(|i| i as usize)
                        });
                    let limit = req_obj
                        .get("limit")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(200)
                        .clamp(1, 5000) as usize;
                    let lock_color = req_obj
                        .get("lockColor")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let max_dist = req_obj
                        .get("maxDistance")
                        .and_then(|v| v.as_f64())
                        .unwrap_or(0.32) as f32;
                    let base_conds = req_obj.get("baseConditions");
                    let scope_idxs = resolve_scope_indices(base_conds);
                    let hits = match target_idx.and_then(|ti| l.get_tone_sig_by_idx(ti).map(|s| (ti, s))) {
                        Some((ti, target_sig)) => l.search_similar_tone(
                            &target_sig,
                            &scope_idxs,
                            Some(ti),
                            limit,
                            lock_color,
                            max_dist,
                        ),
                        None => Vec::new(),
                    };
                    let hits_json: Vec<Value> = hits
                        .iter()
                        .map(|&(idx, dist)| {
                            if idx > max_idx {
                                max_idx = idx;
                            }
                            out_indices.push(idx);
                            let rec = &l.records[idx];
                            let sig = l.tone_sigs[idx];
                            json!({
                                "itemIdx": idx,
                                "itemId": rec.id,
                                "distance": (dist * 1000.0).round() / 1000.0,
                                "score": ((1.0 - dist).clamp(0.0, 1.0) * 1000.0).round() / 1000.0,
                                "toneClass": sig.tone_class_key(),
                                "key": (sig.key_pct() * 10.0).round() / 10.0,
                                "contrast": (sig.contrast_pct() * 10.0).round() / 10.0,
                            })
                        })
                        .collect();
                    json!({
                        "status": "success",
                        "op": "similar_tone",
                        "lockColor": lock_color,
                        "hits": hits_json,
                        "count": hits_json.len(),
                    })
                }
                _ => {
                    let base_conds = req_obj.get("baseConditions");
                    let scope_idxs = resolve_scope_indices(base_conds);
                    let density = trove_core::tone_optics::ToneOpticsDensity::compute(
                        &l.tone_sigs,
                        &scope_idxs,
                    );
                    let selected_optics = req_obj
                        .get("selectedItemId")
                        .and_then(|v| v.as_str())
                        .and_then(|id| l.id_to_idx.get(id).copied())
                        .or_else(|| {
                            req_obj
                                .get("selectedItemIdx")
                                .and_then(|v| v.as_u64())
                                .map(|i| i as usize)
                        })
                        .and_then(|idx| l.get_tone_sig_by_idx(idx))
                        .map(|s| s.to_inspect_json());
                    json!({
                        "status": "success",
                        "op": "density",
                        "density": density.to_json(),
                        "selectedOptics": selected_optics,
                    })
                }
            };

            let total = out_indices.len();
            let ptr = Box::into_raw(Box::new(TroveQuery {
                indices: out_indices,
                max_idx,
                total,
                total_bytes: 0,
                pos_map: OnceLock::new(),
            }));
            register_special_query_json(ptr, payload_val.to_string());
            return ptr;
        }

        let count_only = sort_str == "__count_only__";
        let effective_sort = if count_only { "btime_desc" } else { sort_str };
        let qp = QueryParams {
            folder,
            tag,
            ext: cstr_opt(ext_utf8),
            q: cstr_opt(q_utf8),
            sort: effective_sort,
            offset: 0,
            limit: None,
            include_deleted,
            deleted_only,
            untagged: is_untagged,
            unfiled: is_unfiled,
            missing: is_missing,
            conditions: conds.as_ref(),
            need_bytes: !count_only,
            count_only,
            ..Default::default()
        };
        let (indices, total, total_bytes) = trove_core::query::query_v2_indices(
            &l,
            &qp,
            whitelist.as_ref(),
            blacklist.as_ref(),
            rank_map.as_ref(),
            rand_seed,
        );
        let max_idx = indices.iter().copied().max().unwrap_or(0);
        Box::into_raw(Box::new(TroveQuery {
            indices,
            max_idx,
            total,
            total_bytes,
            pos_map: OnceLock::new(),
        }))
    })
}

#[no_mangle]
pub extern "C" fn trove_query_free(q: *mut TroveQuery) {
    ffi_guard((), || {
        if !q.is_null() {
            unregister_special_query_json(q);
            unsafe {
                drop(Box::from_raw(q));
            }
        }
    });
}

#[no_mangle]
pub extern "C" fn trove_query_total(q: *const TroveQuery) -> usize {
    ffi_guard(0, || {
        if q.is_null() {
            0
        } else {
            unsafe { (*q).total }
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_query_total_bytes(q: *const TroveQuery) -> u64 {
    ffi_guard(0, || {
        if q.is_null() {
            0
        } else {
            unsafe { (*q).total_bytes }
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_query_item_idx(q: *const TroveQuery, pos: usize) -> u32 {
    ffi_guard(u32::MAX, || {
        if q.is_null() {
            return u32::MAX;
        }
        let qry = unsafe { &*q };
        qry.indices.get(pos).map(|&idx| idx as u32).unwrap_or(u32::MAX)
    })
}

#[no_mangle]
pub extern "C" fn trove_query_pos_for_item(q: *const TroveQuery, item_idx: u32) -> u32 {
    ffi_guard(u32::MAX, || {
        if q.is_null() {
            return u32::MAX;
        }
        let qry = unsafe { &*q };
        if item_idx as usize > qry.max_idx {
            return u32::MAX;
        }
        let map = qry.pos_map.get_or_init(|| {
            // Direct indexing costs at most two u32s per hit at this density.
            if qry.max_idx < 2 * qry.indices.len() {
                let mut positions = vec![u32::MAX; qry.max_idx + 1];
                for (pos, &idx) in qry.indices.iter().enumerate() {
                    positions[idx] = pos as u32;
                }
                QueryPositions::Dense(positions.into_boxed_slice())
            } else {
                let positions = qry.indices.iter().enumerate()
                    .map(|(pos, &idx)| (idx as u32, pos as u32))
                    .collect();
                QueryPositions::Sparse(positions)
            }
        });
        match map {
            QueryPositions::Dense(positions) => positions[item_idx as usize],
            QueryPositions::Sparse(positions) => positions.get(&item_idx).copied().unwrap_or(u32::MAX),
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_query_facets_json(lib: *const TroveLib, q: *const TroveQuery) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if q.is_null() {
            return std::ptr::null_mut();
        }
        // Zero-slot special payload shortcut (`__conditions_schema__`, `__mus_relax__`, `__oklab_ot__`)
        if let Some(special) = get_special_query_json(q) {
            return into_c_string(special);
        }
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let l = handle.read_lib();

        let mut star_counts = [0usize; 6];
        let mut fmt_counts = [0usize; FORMAT_ORDER_LEN];
        let mut domain_counts_arr = [0usize; ASSET_DOMAIN_COUNT];
        let mut repr_counts_arr = [0usize; ASSET_REPRESENTATION_COUNT];
        let mut shape_counts_arr = [0usize; 6];
        let mut color_counts_arr = [0usize; 12];
        let mut tag_totals: HashMap<&str, usize> = HashMap::new();
        let mut people_totals: HashMap<&str, usize> = HashMap::new();
        let mut res_uhd = 0usize;
        let mut res_hd = 0usize;
        let mut res_small = 0usize;

        for &idx in &qry.indices {
            let Some(rec) = l.records.get(idx) else {
                continue;
            };
            let st = rec.star.unwrap_or(0).clamp(0, 5) as usize;
            star_counts[st] += 1;

            fmt_counts[format_idx_lower(&rec.ext_lower)] += 1;
            let (dom, repr, _, _, _) = rec.effective_taxonomy();
            domain_counts_arr[(dom as usize).min(ASSET_DOMAIN_COUNT - 1)] += 1;
            repr_counts_arr[(repr as usize).min(ASSET_REPRESENTATION_COUNT - 1)] += 1;

            if let (Some(w), Some(h)) = (rec.width, rec.height) {
                if w > 0.0 && h > 0.0 {
                    shape_counts_arr[shape_idx(w, h)] += 1;
                    if w >= 3840.0 || h >= 2160.0 {
                        res_uhd += 1;
                    }
                    if w >= 1920.0 || h >= 1080.0 {
                        res_hd += 1;
                    }
                    if w < 1280.0 && h < 1280.0 {
                        res_small += 1;
                    }
                }
            }

            let ci = color_bucket_idx(
                rec.first_palette_color.or_else(|| rec.palettes.first().map(|p| p.0)),
            );
            if ci < 11 {
                color_counts_arr[ci] += 1;
            }

            for t in &rec.tags {
                *tag_totals.entry(t.as_str()).or_insert(0) += 1;
            }
            for p in &rec.people {
                let trimmed = p.trim();
                if !trimmed.is_empty() {
                    *people_totals.entry(trimmed).or_insert(0) += 1;
                }
            }
        }

        let format_counts: Vec<Value> = FORMAT_ORDER
            .iter()
            .enumerate()
            .filter_map(|(i, &(key, label))| {
                let count = fmt_counts[i];
                if count > 0 {
                    Some(json!({"key": key, "label": label, "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let shape_counts: Vec<Value> = SHAPE_VALUES
            .iter()
            .enumerate()
            .filter_map(|(i, &key)| {
                let count = shape_counts_arr[i];
                if count > 0 {
                    Some(json!({"key": key, "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let color_counts: Vec<Value> = COLOR_BUCKETS[..11]
            .iter()
            .enumerate()
            .filter_map(|(i, &key)| {
                let count = color_counts_arr[i];
                if count > 0 {
                    Some(json!({"key": key, "label": color_bucket_label(key), "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let top_tags = top_counts(tag_totals, 36, "name");
        let people_counts = top_counts(people_totals, 64, "name");

        let (domain_counts, representation_counts) =
            Library::domain_rep_counts_json(&domain_counts_arr, &repr_counts_arr);

        let payload = json!({
            "total": qry.total,
            "totalBytes": qry.total_bytes,
            "starCounts": star_counts,
            "formatCounts": format_counts,
            "domainCounts": domain_counts,
            "representationCounts": representation_counts,
            "shapeCounts": shape_counts,
            "colorCounts": color_counts,
            "peopleCounts": people_counts,
            "topTags": top_tags,
            "resolutionCounts": {
                "uhd": res_uhd,
                "hd": res_hd,
                "small": res_small,
            }
        });
        into_c_string(payload.to_string())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};

    fn take_json(ptr: *mut c_char) -> Value {
        assert!(!ptr.is_null());
        let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        crate::trove_string_free(ptr);
        serde_json::from_str(&s).expect("valid JSON")
    }

    #[test]
    fn reverse_lookup_preserves_positions_and_gaps_at_any_density() {
        for indices in [vec![], vec![4, 0, 2, 3], vec![1_000_000, 4, 0], vec![4, 0, 4]] {
            let q = TroveQuery::from_raw_indices(indices);
            for idx in [0, 1, 2, 3, 4, 5, 1_000_000, u32::MAX] {
                let expected = q.indices.iter().rposition(|&n| n == idx as usize);
                assert_eq!(trove_query_pos_for_item(&q, idx), expected.map_or(u32::MAX, |n| n as u32));
                if let Some(pos) = expected {
                    assert_eq!(trove_query_item_idx(&q, pos), idx);
                }
            }
        }
    }

    #[test]
    fn top_counts_matches_full_order_including_ties_at_cutoff() {
        let rows = [("z", 3), ("赤", 3), ("a", 3), ("b", 6), ("c", 1)];
        let expected = [
            json!({"name": "b", "count": 6}),
            json!({"name": "a", "count": 3}),
            json!({"name": "z", "count": 3}),
            json!({"name": "赤", "count": 3}),
            json!({"name": "c", "count": 1}),
        ];
        for limit in 0..=rows.len() + 1 {
            assert_eq!(top_counts(rows, limit, "name"), expected[..limit.min(rows.len())]);
        }
        assert_eq!(top_counts(rows, 1, "ext"), vec![json!({"ext": "b", "count": 6})]);
    }

    #[test]
    fn query_run_v2_count_only_fast_path_zero_indices() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_ffi_count_only_{}_{nanos}.trovelib",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let mut store = trove_store::Store::create_managed(&dir, "CountOnly").unwrap();
        let upserts: Vec<trove_store::AssetUpsert> = (0..5)
            .map(|i| trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: format!("C{i}"),
                    root_id: "managed".into(),
                    rel_path: trove_store::managed_media_rel_path(
                        &format!("C{i}"),
                        &format!("item_{i}"),
                        "png",
                    ),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: format!("item_{i}"),
                    ext: "png".into(),
                    mime: None,
                    width: Some(800.0),
                    height: Some(600.0),
                    size_bytes: 2048,
                    duration_sec: None,
                    btime_ms: 1000 + i as i64,
                    mtime_ms: 1000 + i as i64,
                    file_mtime_ns: 0,
                    star: if i < 3 { 5 } else { 2 },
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
                folder_ids: vec![],
                tags: if i < 3 { vec!["hero".into()] } else { vec!["other".into()] },
                shadow_tags: vec![],
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: vec![],
            })
            .collect();
        store.upsert_assets_batch(&upserts, "seed").unwrap();
        drop(store);

        let c_path = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let lib = crate::trove_lib_open(c_path.as_ptr(), std::ptr::null());
        assert!(!lib.is_null());

        let c_tag = CString::new("hero").unwrap();
        let c_sort = CString::new("__count_only__").unwrap();
        let q = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            c_tag.as_ptr(),
            std::ptr::null(),
            c_sort.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q.is_null());
        assert_eq!(trove_query_total(q), 3);
        assert_eq!(trove_query_total_bytes(q), 0);
        assert_eq!(trove_query_item_idx(q, 0), u32::MAX);
        assert_eq!(trove_query_pos_for_item(q, 0), u32::MAX);

        trove_query_free(q);
        crate::trove_lib_free(lib);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn v100_query_ffi_zero_slot_conditions_schema_mus_relax_and_oklab_ot() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_ffi_v100_neuro_ot_{}_{nanos}.trovelib",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let mut store = trove_store::Store::create_managed(&dir, "NeuroOT").unwrap();

        let pal_blue_white = r#"[{"color":[10,37,64],"ratio":0.4},{"color":[212,155,56],"ratio":0.2},{"color":[250,250,250],"ratio":0.4}]"#;
        let pal_blue_black = r#"[{"color":[10,37,64],"ratio":0.4},{"color":[212,155,56],"ratio":0.2},{"color":[15,15,15],"ratio":0.4}]"#;
        let pal_red = r#"[{"color":[215,25,35],"ratio":0.8},{"color":[250,250,250],"ratio":0.2}]"#;

        let upserts: Vec<trove_store::AssetUpsert> = (0..40)
            .map(|i| {
                let pal = if i < 2 {
                    pal_blue_white
                } else if i < 4 {
                    pal_blue_black
                } else {
                    pal_red
                };
                trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: format!("M{i}"),
                        root_id: "managed".into(),
                        rel_path: trove_store::managed_media_rel_path(
                            &format!("M{i}"),
                            &format!("shot_{i}"),
                            "png",
                        ),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: format!("shot_{i}"),
                        ext: "png".into(),
                        mime: None,
                        width: Some(1920.0 + (i as f64) * 50.0), // max 3870 < 4000
                        height: Some(1080.0),
                        size_bytes: 4096,
                        duration_sec: None,
                        btime_ms: 1000 + i as i64,
                        mtime_ms: 1000 + i as i64,
                        file_mtime_ns: 0,
                        star: if i < 30 { 5 } else { 3 },
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: String::new(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: Some(pal.to_string()),
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec![],
                    tags: vec!["editorial".into()],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }
            })
            .collect();
        store.upsert_assets_batch(&upserts, "seed").unwrap();
        drop(store);

        let c_path = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let lib = crate::trove_lib_open(c_path.as_ptr(), std::ptr::null());
        assert!(!lib.is_null());

        // 1. `__conditions_schema__` works even with NULL lib and returns all properties
        let c_schema = CString::new("__conditions_schema__").unwrap();
        let q_sch = trove_query_run_v2(
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_schema.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q_sch.is_null());
        let expected = trove_core::trove_conditions::PROPERTY_ORDER.len();
        assert_eq!(trove_query_total(q_sch) as usize, expected);
        let sch_json = take_json(trove_query_facets_json(std::ptr::null(), q_sch));
        assert_eq!(sch_json["propertyCount"], expected);
        assert_eq!(sch_json["catalog"].as_array().unwrap().len(), expected);
        assert_eq!(
            sch_json["schema"]["$schema"],
            "https://json-schema.org/draft/2020-12/schema"
        );
        trove_query_free(q_sch);

        // 2. `__mus_relax__`: width >= 4500 + star == 5 hits 0; MUS suggests relaxing width and recovers items!
        let c_mus = CString::new("__mus_relax__").unwrap();
        let c_conds = CString::new(
            r#"{"match":"AND","rules":[{"property":"rating","method":"equal","value":"5"},{"property":"width","method":">=","value":[4500,0]}]}"#,
        )
        .unwrap();
        let q_mus = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_mus.as_ptr(),
            std::ptr::null(),
            c_conds.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q_mus.is_null());
        let mus_json = take_json(trove_query_facets_json(lib, q_mus));
        assert_eq!(mus_json["isZeroHit"], true);
        let sugs = mus_json["suggestions"].as_array().unwrap();
        assert!(!sugs.is_empty());
        assert_eq!(sugs[0]["kind"], "relax_threshold");
        assert_eq!(sugs[0]["property"], "width");
        let expected_rec = sugs[0]["recoveredCount"].as_u64().unwrap() as usize;
        assert!(expected_rec > 0);
        // Verify applying `relaxedConditions` via normal `trove_query_run_v2` returns exact `expected_rec`!
        let rel_c = CString::new(sugs[0]["relaxedConditions"].to_string()).unwrap();
        let c_cnt = CString::new("__count_only__").unwrap();
        let q_verify = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_cnt.as_ptr(),
            std::ptr::null(),
            rel_c.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert_eq!(trove_query_total(q_verify), expected_rec);
        trove_query_free(q_verify);
        trove_query_free(q_mus);

        // A semantic relaxation must keep both the scope whitelist and non-semantic exclusions.
        let op = CString::new("__filter_probes__").unwrap();
        let request = CString::new(json!({
            "filters": {"minRating":5},
            "semanticIds":["M0"],
            "scopeGroups":[{"match":"AND","rules":[{"property":"width","method":"<","value":[3500,0]}]}]
        }).to_string()).unwrap();
        let mask = CString::new(json!({"include":["M0","M1","M30","M39"],"exclude":["M1"]}).to_string()).unwrap();
        let probes = trove_query_run_v2(
            lib, std::ptr::null(), std::ptr::null(), std::ptr::null(), std::ptr::null(),
            op.as_ptr(), mask.as_ptr(), request.as_ptr(), false, false, false, false, false, 0,
        );
        let result = take_json(trove_query_facets_json(lib, probes));
        assert_eq!(result["hits"], json!([["drop.rating",1], ["drop.sem_excl",1]]));
        trove_query_free(probes);

        // 3. `__oklab_ot__`: Partial OT recipe (40% Prussian Blue + 20% Amber Gold) ranks M0..M3 at top!
        let c_ot = CString::new("__oklab_ot__").unwrap();
        let c_ot_req = CString::new(
            r##"{"op":"recipe","partial":true,"limit":4,"palette":[{"hex":"#0A2540","weight":0.4},{"hex":"#D49B38","weight":0.2}]}"##,
        )
        .unwrap();
        let q_ot = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_ot.as_ptr(),
            std::ptr::null(),
            c_ot_req.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert_eq!(trove_query_total(q_ot), 4);
        let ot_json = take_json(trove_query_facets_json(lib, q_ot));
        assert_eq!(ot_json["status"], "success");
        let ot_ids: HashSet<String> = ot_json["hits"]
            .as_array()
            .unwrap()
            .iter()
            .map(|h| h["itemId"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(
            ot_ids,
            HashSet::from(["M0".into(), "M1".into(), "M2".into(), "M3".into()])
        );
        trove_query_free(q_ot);

        // 4. Zero-slot ID blacklist envelope (`{"exclude": [...]}` and `{"include": [...], "exclude": [...]}`)
        let c_btime = CString::new("btime_desc").unwrap();
        let c_excl_only = CString::new(r#"{"exclude":["M0","M1"]}"#).unwrap();
        let q_excl = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_btime.as_ptr(),
            c_excl_only.as_ptr(),
            std::ptr::null(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert_eq!(trove_query_total(q_excl), 38);
        trove_query_free(q_excl);

        let c_both = CString::new(r#"{"include":["M0","M1","M2"],"exclude":["M1"]}"#).unwrap();
        let q_both = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_btime.as_ptr(),
            c_both.as_ptr(),
            std::ptr::null(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert_eq!(trove_query_total(q_both), 2);
        trove_query_free(q_both);

        // 5. Negated color condition (`boolean: "FALSE"`) excludes Prussian-Blue items M0..M3 (40 - 4 = 36)
        let c_not_blue = CString::new(
            r##"[{"match":"OR","boolean":"FALSE","rules":[{"property":"color","method":"similar","value":"#0A2540"}]}]"##,
        )
        .unwrap();
        let q_not_blue = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_btime.as_ptr(),
            std::ptr::null(),
            c_not_blue.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert_eq!(trove_query_total(q_not_blue), 36);
        trove_query_free(q_not_blue);

        // 6. Zero-slot `__tone_optics__` sentinel: density cloud + inspect + 1D-EMD similar_tone + circular Hue wrap-around
        let c_tone_sent = CString::new("__tone_optics__").unwrap();
        let c_dens_req = CString::new(r#"{"op":"density","selectedItemId":"M0"}"#).unwrap();
        let q_dens = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_tone_sent.as_ptr(),
            std::ptr::null(),
            c_dens_req.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q_dens.is_null());
        let dens_json = take_json(trove_query_facets_json(lib, q_dens));
        assert_eq!(dens_json["op"], "density");
        assert_eq!(dens_json["density"]["toneGrid9"].as_array().unwrap().len(), 9);
        assert_eq!(dens_json["density"]["toneHeatmap12x12"].as_array().unwrap().len(), 144);
        assert_eq!(dens_json["density"]["vectorscope12x4"].as_array().unwrap().len(), 48);
        assert_eq!(dens_json["density"]["totalCount"], 40);
        assert!(dens_json["selectedOptics"]["valid"].as_bool().unwrap_or(false));
        trove_query_free(q_dens);

        let c_sim_tone = CString::new(r#"{"op":"similar_tone","itemId":"M0","limit":10,"lockColor":false}"#).unwrap();
        let q_sim_tone = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_tone_sent.as_ptr(),
            std::ptr::null(),
            c_sim_tone.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q_sim_tone.is_null());
        let sim_json = take_json(trove_query_facets_json(lib, q_sim_tone));
        assert_eq!(sim_json["op"], "similar_tone");
        assert!(sim_json["count"].as_u64().unwrap_or(0) >= 1);
        trove_query_free(q_sim_tone);

        // Continuous toneKey + circular OKLCH colorHue condition query
        let c_tone_cond = CString::new(
            r#"[{"match":"AND","rules":[{"property":"toneKey","method":"between","value":[0,100]},{"property":"colorHue","method":"between","value":[340,30]}]}]"#,
        )
        .unwrap();
        let q_tone_cond = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            c_btime.as_ptr(),
            std::ptr::null(),
            c_tone_cond.as_ptr(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q_tone_cond.is_null());
        trove_query_free(q_tone_cond);

        crate::trove_lib_free(lib);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
