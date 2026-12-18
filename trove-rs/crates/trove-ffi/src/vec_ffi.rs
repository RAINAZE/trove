//! Pure-Rust mmap Vector Engine C-ABI exports (5 functions, 0 new slots in v1.0.0:
//! `trove_vec_open`, `trove_vec_free`, `trove_vec_upsert_batch`, `trove_vec_search_scoped_rrf`,
//! and `#77 trove_vec_transfer_binary`).

use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::os::raw::c_char;
use std::path::Path;
use std::sync::RwLock;
use trove_core::color_ot::{
    oklab_emd_w2_sq, oklab_partial_ot_w2_sq, palette_from_rgb_weights, parse_color_weight,
    sliced_w2_signature, wasserstein_barycenter, ColorWeight, OkLabMass, COLOR_OT_DIM,
};
use trove_core::vec_cluster::ClusterGraphConfig;
use trove_core::vec_dpp::{DppConfig, DppMode};
use trove_core::vec_index::{
    VecFusionMode, VecIndex, VecRecipeMode, VecRecipeOptions, VecRecipeTerm, VecSearchOptions,
    VecSearchV2Options, MAX_GET_VECTORS_BATCH,
};

const MAX_CLUSTER_UIDS: usize = 4096;
const MAX_CLUSTER_GRAPH_UIDS: usize = 100_000;
const MAX_VEC_SEARCH_TOP_K: usize = 20_000;
const MAX_VEC_SEARCH_COARSE_K: usize = 100_000;

use crate::{cstr_opt, ffi_guard, ffi_guard_else, into_c_string, json_err_str, set_last_error};

pub struct TroveVecIndex {
    inner: RwLock<VecIndex>,
}

/// Open or create an append-only mmap `VecIndex` directory for vectors of dimension `dim`.
#[no_mangle]
pub extern "C" fn trove_vec_open(index_dir_utf8: *const c_char, dim: u32) -> *mut TroveVecIndex {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(dir_s) = cstr_opt(index_dir_utf8) else {
            set_last_error("invalid_arg", "trove_vec_open: missing index_dir", None);
            return std::ptr::null_mut();
        };
        if dim == 0 || dim > 4096 {
            set_last_error(
                "invalid_arg",
                &format!("trove_vec_open: invalid dim {dim} (expected 1..=4096)"),
                None,
            );
            return std::ptr::null_mut();
        }
        match VecIndex::open(Path::new(dir_s), dim as usize) {
            Ok(idx) => Box::into_raw(Box::new(TroveVecIndex {
                inner: RwLock::new(idx),
            })),
            Err(e) => {
                set_last_error("vec_open_failed", &e, Some(dir_s));
                std::ptr::null_mut()
            }
        }
    })
}

/// Free a `TroveVecIndex` handle and unmap its backing buffers.
#[no_mangle]
pub extern "C" fn trove_vec_free(idx: *mut TroveVecIndex) {
    ffi_guard((), || {
        if !idx.is_null() {
            unsafe {
                drop(Box::from_raw(idx));
            }
        }
    });
}

/// Upsert a batch of `count` f32 vectors (`dim` floats each) keyed by `item_uids[0..count]`.
/// Special control modes:
/// - `vectors_f32 == NULL && item_uids != NULL && count > 0`: tombstone/delete `item_uids[0..count]`.
/// - `item_uids == NULL && vectors_f32 == NULL && count == 0`: compact tombstones & flush WAL to base mmap.
#[no_mangle]
pub extern "C" fn trove_vec_upsert_batch(
    idx: *mut TroveVecIndex,
    item_uids: *const u64,
    vectors_f32: *const f32,
    count: usize,
    dim: u32,
) -> i32 {
    ffi_guard(-1, || {
        if idx.is_null() {
            set_last_error("invalid_arg", "trove_vec_upsert_batch: null handle", None);
            return -1;
        }
        let handle = unsafe { &*idx };
        let mut guard = handle.inner.write().unwrap_or_else(|e| e.into_inner());

        // Control mode 1: explicit compaction
        if item_uids.is_null() && vectors_f32.is_null() && count == 0 {
            return match guard.compact() {
                Ok(()) => guard.stats().alive_count.min(i32::MAX as usize) as i32,
                Err(e) => {
                    set_last_error("vec_compact_failed", &e, None);
                    -1
                }
            };
        }

        if item_uids.is_null() {
            set_last_error("invalid_arg", "trove_vec_upsert_batch: null item_uids", None);
            return -1;
        }
        if count == 0 {
            return 0;
        }
        let uids = unsafe { std::slice::from_raw_parts(item_uids, count) };

        // Control mode 2: batch tombstone deletion
        if vectors_f32.is_null() {
            return guard.remove_batch(uids).min(i32::MAX as usize) as i32;
        }

        let d = dim as usize;
        if d == 0 || d != guard.dim() {
            set_last_error(
                "dim_mismatch",
                &format!(
                    "trove_vec_upsert_batch: dim mismatch (got {d}, index dim {})",
                    guard.dim()
                ),
                None,
            );
            return -1;
        }
        let Some(total_floats) = count.checked_mul(d) else {
            set_last_error("overflow", "trove_vec_upsert_batch: count * dim overflow", None);
            return -1;
        };
        let flat = unsafe { std::slice::from_raw_parts(vectors_f32, total_floats) };
        match guard.upsert_batch(uids, flat) {
            Ok(n) => n.min(i32::MAX as usize) as i32,
            Err(e) => {
                set_last_error("vec_upsert_failed", &e, None);
                -1
            }
        }
    })
}

fn default_recipe_weight() -> f32 {
    1.0
}

#[derive(Debug, Deserialize)]
struct RecipeTermReq {
    #[serde(rename = "itemUid", alias = "item_uid", alias = "uid")]
    item_uid: u64,
    #[serde(default = "default_recipe_weight")]
    weight: f32,
}

#[derive(Debug, Deserialize)]
struct ColorWeightReq {
    #[serde(default)]
    rgb: Option<[u8; 3]>,
    #[serde(default)]
    hex: Option<String>,
    #[serde(default = "default_recipe_weight", alias = "ratio")]
    weight: f32,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum DiversifyReq {
    ModeStr(String),
    Obj {
        #[serde(default, alias = "kind")]
        mode: Option<String>,
        #[serde(default)]
        k: Option<usize>,
        #[serde(default)]
        beta: Option<f32>,
        #[serde(default, rename = "sigmaSq", alias = "sigma_sq")]
        sigma_sq: Option<f32>,
        #[serde(default, rename = "antithesisRatio", alias = "antithesis_ratio")]
        antithesis_ratio: Option<f32>,
    },
}

#[derive(Debug, Default, Deserialize)]
struct VecSearchReq {
    #[serde(default)]
    mode: Option<String>,
    #[serde(default, rename = "itemUid", alias = "item_uid", alias = "uid")]
    item_uid: Option<u64>,
    #[serde(default, rename = "itemUids", alias = "item_uids", alias = "uids")]
    item_uids: Option<Vec<u64>>,
    #[serde(default)]
    terms: Option<Vec<RecipeTermReq>>,
    #[serde(default, rename = "textWeight", alias = "text_weight")]
    text_weight: Option<f32>,
    #[serde(default, rename = "excludeTermUids", alias = "exclude_term_uids")]
    exclude_term_uids: Option<bool>,
    #[serde(default, rename = "recipeMode", alias = "recipe_mode")]
    recipe_mode: Option<String>,
    #[serde(default, rename = "erasureGamma", alias = "erasure_gamma")]
    erasure_gamma: Option<f32>,
    #[serde(default, rename = "repelEta", alias = "repel_eta")]
    repel_eta: Option<f32>,
    #[serde(default, rename = "multiModeThreshold", alias = "multi_mode_threshold")]
    multi_mode_threshold: Option<f32>,
    #[serde(default, rename = "maxModes", alias = "max_modes")]
    max_modes: Option<usize>,
    #[serde(default, alias = "minCosine", alias = "min_cosine")]
    threshold: Option<f32>,
    #[serde(default, rename = "maxGroups", alias = "max_groups")]
    max_groups: Option<usize>,
    #[serde(default, rename = "maxClusters", alias = "max_clusters")]
    max_clusters: Option<usize>,
    #[serde(default, rename = "knnK", alias = "knn_k")]
    knn_k: Option<usize>,
    #[serde(default)]
    resolution: Option<f64>,
    #[serde(default, rename = "minClusterSize", alias = "min_cluster_size")]
    min_cluster_size: Option<usize>,
    #[serde(default, rename = "useSnn", alias = "use_snn")]
    use_snn: Option<bool>,
    #[serde(default, rename = "topK", alias = "top_k", alias = "limit")]
    top_k: Option<usize>,
    #[serde(default, rename = "coarseK", alias = "coarseCandidates", alias = "coarse_candidates")]
    coarse_k: Option<usize>,
    #[serde(default)]
    nprobe: Option<usize>,
    #[serde(default, rename = "minScore", alias = "min_score")]
    min_score: Option<f32>,
    #[serde(default, rename = "allowedUids", alias = "scopeUids", alias = "allowed_uids")]
    allowed_uids: Option<Vec<u64>>,
    #[serde(default, rename = "excludeUids", alias = "exclude_uids")]
    exclude_uids: Option<Vec<u64>>,
    /// Ordered lexical UIDs (rank 0 = best) for Hybrid RRF fusion.
    #[serde(default, rename = "lexicalUids", alias = "ftsRankedUids", alias = "lexical_uids")]
    lexical_uids: Option<Vec<u64>>,
    /// Raw BM25F scores `[[uid, score], ...]` for calibrated fusion.
    #[serde(default, rename = "lexicalScores", alias = "lexical_scores")]
    lexical_scores: Option<Vec<(u64, f32)>>,
    #[serde(default, rename = "fusionMode", alias = "fusion_mode")]
    fusion_mode: Option<String>,
    #[serde(default, rename = "rrfK", alias = "rrf_k")]
    rrf_k: Option<f32>,
    #[serde(default, rename = "vecWeight", alias = "vec_weight")]
    vec_weight: Option<f32>,
    #[serde(default, rename = "lexWeight", alias = "ftsWeight", alias = "lex_weight")]
    lex_weight: Option<f32>,
    /// Unified DPP selector (`"diversify"|"warburg"|"mcp_hull"` or structured config object).
    #[serde(default, rename = "dppMode", alias = "dpp_mode", alias = "diversify")]
    diversify: Option<DiversifyReq>,
    #[serde(default, rename = "dppBeta", alias = "dpp_beta")]
    dpp_beta: Option<f32>,
    #[serde(default, rename = "dppSigmaSq", alias = "dpp_sigma_sq")]
    dpp_sigma_sq: Option<f32>,
    #[serde(default, rename = "antithesisRatio", alias = "antithesis_ratio")]
    antithesis_ratio: Option<f32>,
    // Vault centroid exclusion control (`mode == "set_centroid_excluded"`)
    #[serde(default)]
    action: Option<String>,
    #[serde(default)]
    compact: Option<bool>,
    // Color OT modes (`oklab_ot_embed`, `oklab_ot_search`, `oklab_ot_barycenter`)
    #[serde(default)]
    palette: Option<Vec<ColorWeightReq>>,
    #[serde(default)]
    palettes: Option<Vec<Vec<ColorWeightReq>>>,
    #[serde(default, rename = "candidatePalettes", alias = "candidate_palettes")]
    candidate_palettes: Option<HashMap<String, Vec<ColorWeightReq>>>,
    #[serde(default)]
    weights: Option<Vec<f32>>,
    #[serde(default)]
    partial: Option<bool>,
    #[serde(default)]
    k: Option<usize>,
    #[serde(default, rename = "searchTopK", alias = "search_top_k")]
    search_top_k: Option<usize>,
}

fn resolve_dpp_config(req: &VecSearchReq, default_k: usize) -> Option<DppConfig> {
    let div = req.diversify.as_ref()?;
    match div {
        DiversifyReq::ModeStr(s) => {
            let mode = DppMode::from_str_opt(Some(s))?;
            let k = if mode == DppMode::McpConvexHull {
                req.k.unwrap_or(default_k.min(16))
            } else {
                req.k.unwrap_or(default_k)
            };
            Some(DppConfig {
                mode,
                k: k.max(1),
                beta: req.dpp_beta.unwrap_or(2.0),
                sigma_sq: req.dpp_sigma_sq.unwrap_or(0.5),
                antithesis_ratio: req.antithesis_ratio.unwrap_or(0.30),
            })
        }
        DiversifyReq::Obj {
            mode,
            k,
            beta,
            sigma_sq,
            antithesis_ratio,
        } => {
            let m = DppMode::from_str_opt(mode.as_deref()).unwrap_or(DppMode::SearchDiversify);
            let eff_k = k.or(req.k).unwrap_or_else(|| {
                if m == DppMode::McpConvexHull {
                    default_k.min(16)
                } else {
                    default_k
                }
            });
            Some(DppConfig {
                mode: m,
                k: eff_k.max(1),
                beta: beta.or(req.dpp_beta).unwrap_or(2.0),
                sigma_sq: sigma_sq.or(req.dpp_sigma_sq).unwrap_or(0.5),
                antithesis_ratio: antithesis_ratio
                    .or(req.antithesis_ratio)
                    .unwrap_or(0.30),
            })
        }
    }
}

fn parse_palette_req(raw: &[ColorWeightReq], normalize: bool) -> Vec<OkLabMass> {
    let cw: Vec<ColorWeight> = raw
        .iter()
        .filter_map(|c| parse_color_weight(c.rgb, c.hex.as_deref(), c.weight))
        .collect();
    palette_from_rgb_weights(&cw, normalize)
}

fn resolve_fusion_mode(raw: Option<&str>) -> VecFusionMode {
    match raw.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("calibrated") | Some("zscore") => VecFusionMode::Calibrated,
        _ => VecFusionMode::Rrf,
    }
}

/// Scoped two-stage `VecIndex v2` search (FWHT + 4-bit RaBitQ FastScan + IVF-1024 + NEON INT8 fine)
/// with Hybrid RRF/Calibrated fusion, Fast Cholesky DPP, and zero-slot JSON dispatch modes:
/// - `mode == "get_vector"` / `"get_vectors_batch"`
/// - `mode == "recipe_search"` (`recipeMode: "linear" | "orthogonal"` with QR erasure & multi-mode)
/// - `mode == "cluster_uids"` / `"cluster_graph"` (pure-Rust SNN + Leiden)
/// - `mode == "near_duplicates"`
/// - `mode == "set_centroid_excluded"` (Private Vault centroid zero-leakage control)
/// - `mode == "oklab_ot_embed"` / `"oklab_ot_search"` / `"oklab_ot_barycenter"`
/// - `mode == "stats"` or `query_vec_f32 == NULL`
#[no_mangle]
pub extern "C" fn trove_vec_search_scoped_rrf(
    idx: *const TroveVecIndex,
    query_vec_f32: *const f32,
    dim: u32,
    req_json_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_vec_search_scoped_rrf"),
        || {
            if idx.is_null() {
                return json_err_str("null vec index handle");
            }
            let req: VecSearchReq = match cstr_opt(req_json_utf8) {
                Some(s) => match serde_json::from_str::<VecSearchReq>(s) {
                    Ok(r) => r,
                    Err(e) => return json_err_str(&format!("invalid vec search json: {e}")),
                },
                None => VecSearchReq::default(),
            };
            let handle = unsafe { &*idx };
            let mode_lower = req.mode.as_deref().map(|m| m.trim().to_ascii_lowercase());

            // Write-control mode: Private Vault centroid exclusion (`set_centroid_excluded`)
            if matches!(
                mode_lower.as_deref(),
                Some("set_centroid_excluded") | Some("setcentroidexcluded") | Some("vault_exclude")
            ) {
                let uids = req.item_uids.unwrap_or_default();
                let mut wguard = handle.inner.write().unwrap_or_else(|e| e.into_inner());
                let act = req
                    .action
                    .as_deref()
                    .map(|s| s.trim().to_ascii_lowercase())
                    .unwrap_or_else(|| "replace".to_string());
                let res = match act.as_str() {
                    "add" | "mark" => wguard.mark_centroid_excluded(&uids).map(|_| ()),
                    "remove" | "clear" => wguard.clear_centroid_excluded(&uids).map(|_| ()),
                    _ => wguard.set_centroid_excluded(uids),
                };
                if let Err(e) = res {
                    return json_err_str(&e);
                }
                if req.compact.unwrap_or(false) {
                    if let Err(e) = wguard.compact() {
                        return json_err_str(&e);
                    }
                }
                let st = wguard.stats();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "centroidExcludedCount": st.centroid_excluded_count,
                            "ivfBuckets": st.ivf_buckets,
                            "ivfBucketedSlots": st.ivf_bucketed_slots,
                        }
                    })
                    .to_string(),
                );
            }

            // Pure-math Color OT mode: compute 128d Sliced-W2 signature(s) without locking index
            if matches!(
                mode_lower.as_deref(),
                Some("oklab_ot_embed") | Some("oklabotembed") | Some("color_ot_embed")
            ) {
                if let Some(batch) = req.palettes {
                    let vecs: Vec<Value> = batch
                        .iter()
                        .map(|p| {
                            let m = parse_palette_req(p, true);
                            match sliced_w2_signature(&m) {
                                Some(sig) => json!(sig.as_slice()),
                                None => Value::Null,
                            }
                        })
                        .collect();
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "dim": COLOR_OT_DIM,
                                "vectors": vecs,
                                "count": vecs.len(),
                            }
                        })
                        .to_string(),
                    );
                }
                let Some(pal) = req.palette else {
                    return json_err_str("oklab_ot_embed requires 'palette' or 'palettes'");
                };
                let masses = parse_palette_req(&pal, true);
                let Some(sig) = sliced_w2_signature(&masses) else {
                    return json_err_str("oklab_ot_embed: empty or invalid palette");
                };
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "dim": COLOR_OT_DIM,
                            "vector": sig.as_slice(),
                        }
                    })
                    .to_string(),
                );
            }

            let guard = handle.inner.read().unwrap_or_else(|e| e.into_inner());

            // Color OT search on a 128d Sliced-W2 VecIndex (+ optional exact EMD / Partial OT rerank)
            if matches!(
                mode_lower.as_deref(),
                Some("oklab_ot_search") | Some("oklabotsearch") | Some("color_ot_search")
            ) {
                if guard.dim() != COLOR_OT_DIM {
                    return json_err_str(&format!(
                        "oklab_ot_search requires a {COLOR_OT_DIM}d VecIndex (got {}d)",
                        guard.dim()
                    ));
                }
                let Some(pal_req) = req.palette else {
                    return json_err_str("oklab_ot_search requires 'palette'");
                };
                let partial = req.partial.unwrap_or(false);
                let query_masses = parse_palette_req(&pal_req, !partial);
                let Some(q_sig) = sliced_w2_signature(&query_masses) else {
                    return json_err_str("oklab_ot_search: invalid query palette");
                };
                let top_k = req.top_k.unwrap_or(50).clamp(1, MAX_VEC_SEARCH_TOP_K);
                let coarse_k = req.coarse_k.unwrap_or(256).clamp(64, MAX_VEC_SEARCH_COARSE_K);
                let scope_set: Option<HashSet<u64>> =
                    req.allowed_uids.map(|v| v.into_iter().collect());
                let exclude_set: Option<HashSet<u64>> =
                    req.exclude_uids.map(|v| v.into_iter().collect());
                let v2_opts = VecSearchV2Options {
                    base: VecSearchOptions {
                        top_k: if req.candidate_palettes.is_some() {
                            coarse_k.max(top_k).min(1024)
                        } else {
                            top_k
                        },
                        coarse_k,
                        scope_uids: scope_set.as_ref(),
                        fts_ranked: None,
                        rrf_k: 60.0,
                        vec_weight: 1.0,
                        fts_weight: 0.0,
                    },
                    exclude_uids: exclude_set.as_ref(),
                    nprobe: req.nprobe,
                    lexical_scores: None,
                    fusion_mode: VecFusionMode::Rrf,
                    dpp: None,
                };
                let hits = match guard.search_v2(&q_sig, &v2_opts) {
                    Ok(h) => h,
                    Err(e) => return json_err_str(&e),
                };

                let mut hits_json: Vec<Value> = if let Some(cand_map) = req.candidate_palettes {
                    let mut reranked: Vec<(u64, f32, Option<f32>, Option<usize>)> = hits
                        .into_iter()
                        .map(|h| {
                            let ot_d = cand_map
                                .get(&h.item_uid.to_string())
                                .map(|cp| {
                                    let cm = parse_palette_req(cp, true);
                                    if partial {
                                        oklab_partial_ot_w2_sq(&query_masses, &cm)
                                    } else {
                                        oklab_emd_w2_sq(&query_masses, &cm)
                                    }
                                })
                                .unwrap_or_else(|| (1.0 - h.cosine.unwrap_or(0.0)).max(0.0));
                            (h.item_uid, ot_d, h.cosine, h.vec_rank)
                        })
                        .collect();
                    reranked.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
                    reranked.truncate(top_k);
                    reranked
                        .into_iter()
                        .map(|(uid, ot_d, cos, vr)| {
                            json!({
                                "uid": uid,
                                "itemUid": uid,
                                "otDistSq": ot_d,
                                "score": (-ot_d).exp(),
                                "cosine": cos,
                                "vecRank": vr,
                            })
                        })
                        .collect()
                } else {
                    hits.into_iter()
                        .take(top_k)
                        .map(|h| {
                            json!({
                                "uid": h.item_uid,
                                "itemUid": h.item_uid,
                                "score": h.score,
                                "cosine": h.cosine,
                                "vecRank": h.vec_rank,
                            })
                        })
                        .collect()
                };
                let count = hits_json.len();
                let _ = &mut hits_json;
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "hits": hits_json,
                            "count": count,
                            "partial": partial,
                            "querySignature": q_sig.as_slice(),
                        }
                    })
                    .to_string(),
                );
            }

            // Color OT Moodboard Wasserstein Barycenter (+ optional 128d VecIndex search)
            if matches!(
                mode_lower.as_deref(),
                Some("oklab_ot_barycenter") | Some("oklabotbarycenter") | Some("color_ot_barycenter")
            ) {
                let Some(pal_list) = req.palettes else {
                    return json_err_str("oklab_ot_barycenter requires 'palettes'");
                };
                let parsed: Vec<Vec<OkLabMass>> = pal_list
                    .iter()
                    .map(|p| parse_palette_req(p, true))
                    .collect();
                let k = req.k.unwrap_or(6).clamp(1, 12);
                let swatches = wasserstein_barycenter(&parsed, req.weights.as_deref(), k);
                let bary_masses: Vec<OkLabMass> = swatches
                    .iter()
                    .map(|s| OkLabMass {
                        lab: s.oklab,
                        weight: s.ratio,
                    })
                    .collect();
                let sig = sliced_w2_signature(&bary_masses);

                let mut hits_val = Value::Null;
                if let (Some(st_k), Some(q_sig)) = (req.search_top_k.filter(|&v| v > 0), sig) {
                    if guard.dim() == COLOR_OT_DIM {
                        let scope_set: Option<HashSet<u64>> =
                            req.allowed_uids.map(|v| v.into_iter().collect());
                        let exclude_set: Option<HashSet<u64>> =
                            req.exclude_uids.map(|v| v.into_iter().collect());
                        let v2_opts = VecSearchV2Options {
                            base: VecSearchOptions {
                                top_k: st_k.clamp(1, MAX_VEC_SEARCH_TOP_K),
                                coarse_k: req.coarse_k.unwrap_or(256).clamp(64, MAX_VEC_SEARCH_COARSE_K),
                                scope_uids: scope_set.as_ref(),
                                fts_ranked: None,
                                rrf_k: 60.0,
                                vec_weight: 1.0,
                                fts_weight: 0.0,
                            },
                            exclude_uids: exclude_set.as_ref(),
                            nprobe: req.nprobe,
                            lexical_scores: None,
                            fusion_mode: VecFusionMode::Rrf,
                            dpp: None,
                        };
                        if let Ok(hits) = guard.search_v2(&q_sig, &v2_opts) {
                            let arr: Vec<Value> = hits
                                .into_iter()
                                .map(|h| {
                                    json!({
                                        "uid": h.item_uid,
                                        "itemUid": h.item_uid,
                                        "score": h.score,
                                        "cosine": h.cosine,
                                        "vecRank": h.vec_rank,
                                    })
                                })
                                .collect();
                            hits_val = Value::Array(arr);
                        }
                    }
                }
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "swatches": swatches,
                            "signature128": sig.map(|s| s.to_vec()),
                            "hits": hits_val,
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 1: single-item dequantized vector lookup (`query_vec_f32` may be NULL)
            if matches!(mode_lower.as_deref(), Some("get_vector") | Some("getvector")) {
                let Some(uid) = req.item_uid else {
                    return json_err_str("get_vector mode requires itemUid");
                };
                return match guard.get_vector(uid) {
                    Some(vec) => into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "found": true,
                                "itemUid": uid,
                                "dim": vec.len(),
                                "vector": vec,
                            }
                        })
                        .to_string(),
                    ),
                    None => into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "found": false,
                                "itemUid": uid,
                            }
                        })
                        .to_string(),
                    ),
                };
            }

            // Mode 2: visual near-duplicate clustering
            if matches!(
                mode_lower.as_deref(),
                Some("near_duplicates") | Some("nearduplicates")
            ) {
                let threshold = req.threshold.unwrap_or(0.93).clamp(0.0, 1.0);
                let max_groups = req.max_groups.unwrap_or(200).clamp(1, 5000);
                let allowed_set: Option<HashSet<u64>> =
                    req.allowed_uids.map(|v| v.into_iter().collect());
                let raw_groups =
                    guard.find_near_duplicates(threshold, max_groups, allowed_set.as_ref());
                let groups_json: Vec<Value> = raw_groups
                    .into_iter()
                    .filter(|g| g.len() >= 2)
                    .map(|g| {
                        let uids: Vec<u64> = g.iter().map(|&(u, _)| u).collect();
                        let sum: f32 = g.iter().map(|&(_, s)| s).sum();
                        let avg_score = sum / (g.len() as f32);
                        let min_score = g.iter().map(|&(_, s)| s).fold(1.0f32, f32::min);
                        json!({
                            "uids": uids,
                            "avgScore": avg_score,
                            "minScore": min_score,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "groups": groups_json,
                            "count": groups_json.len(),
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2b: batch dequantized vector lookup
            if matches!(
                mode_lower.as_deref(),
                Some("get_vectors_batch") | Some("getvectorsbatch")
            ) {
                let Some(uids) = req.item_uids else {
                    return json_err_str("get_vectors_batch mode requires itemUids");
                };
                if uids.len() > MAX_GET_VECTORS_BATCH {
                    return json_err_str(&format!(
                        "get_vectors_batch: itemUids length {} exceeds max {}",
                        uids.len(),
                        MAX_GET_VECTORS_BATCH
                    ));
                }
                let batch = guard.get_vectors_batch(&uids);
                let mut vectors_map = Map::with_capacity(batch.len());
                for (uid, vec) in batch {
                    vectors_map.insert(uid.to_string(), json!(vec));
                }
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "dim": guard.dim() as u32,
                            "vectors": Value::Object(vectors_map),
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2c: positive/negative visual recipe search (`linear` or `orthogonal` QR + multi-mode)
            if matches!(
                mode_lower.as_deref(),
                Some("recipe_search") | Some("recipesearch")
            ) {
                let text_slice: Option<&[f32]> = if query_vec_f32.is_null() {
                    None
                } else {
                    let d = dim as usize;
                    if d == 0 || d != guard.dim() {
                        return json_err_str(&format!(
                            "query vector dim mismatch (got {d}, index dim {})",
                            guard.dim()
                        ));
                    }
                    Some(unsafe { std::slice::from_raw_parts(query_vec_f32, d) })
                };

                let terms: Vec<VecRecipeTerm> = req
                    .terms
                    .as_deref()
                    .unwrap_or(&[])
                    .iter()
                    .map(|t| VecRecipeTerm {
                        item_uid: t.item_uid,
                        weight: t.weight,
                    })
                    .collect();
                let text_weight = req.text_weight.unwrap_or(1.0);
                let exclude_term_uids = req.exclude_term_uids.unwrap_or(true);
                let top_k = req.top_k.unwrap_or(50).clamp(1, MAX_VEC_SEARCH_TOP_K);
                let dpp = resolve_dpp_config(&req, top_k);
                let recipe_opts = VecRecipeOptions {
                    mode: VecRecipeMode::from_str_opt(req.recipe_mode.as_deref()),
                    erasure_gamma: req.erasure_gamma.unwrap_or(0.95),
                    repel_eta: req.repel_eta.unwrap_or(0.15),
                    multi_mode_threshold: req.multi_mode_threshold.unwrap_or(0.55),
                    max_modes: req.max_modes.unwrap_or(3),
                };
                let scope_set: Option<HashSet<u64>> =
                    req.allowed_uids.map(|v| v.into_iter().collect());
                let exclude_set: Option<HashSet<u64>> =
                    req.exclude_uids.map(|v| v.into_iter().collect());
                let fts_ranked: Option<Vec<(u64, usize)>> = req.lexical_uids.map(|v| {
                    v.into_iter()
                        .enumerate()
                        .map(|(rank, uid)| (uid, rank + 1))
                        .collect()
                });
                let v2_opts = VecSearchV2Options {
                    base: VecSearchOptions {
                        top_k,
                        coarse_k: req.coarse_k.unwrap_or(1024).clamp(64, MAX_VEC_SEARCH_COARSE_K),
                        scope_uids: scope_set.as_ref(),
                        fts_ranked: fts_ranked.as_deref(),
                        rrf_k: req.rrf_k.unwrap_or(60.0).max(1.0),
                        vec_weight: req.vec_weight.unwrap_or(1.0).max(0.0),
                        fts_weight: req.lex_weight.unwrap_or(1.0).max(0.0),
                    },
                    exclude_uids: exclude_set.as_ref(),
                    nprobe: req.nprobe,
                    lexical_scores: req.lexical_scores.as_deref(),
                    fusion_mode: resolve_fusion_mode(req.fusion_mode.as_deref()),
                    dpp,
                };
                let min_score = req
                    .min_score
                    .filter(|v| v.is_finite())
                    .unwrap_or(f32::NEG_INFINITY);

                let res = match guard.recipe_search_v2(
                    &terms,
                    text_slice,
                    text_weight,
                    exclude_term_uids,
                    &recipe_opts,
                    &v2_opts,
                ) {
                    Ok(r) => r,
                    Err(e) => return json_err_str(&e),
                };
                let hits_json: Vec<Value> = res
                    .hits
                    .into_iter()
                    .filter(|h| h.score >= min_score)
                    .map(|h| {
                        let mut m = json!({
                            "uid": h.item_uid,
                            "itemUid": h.item_uid,
                            "score": h.score,
                            "cosine": h.cosine,
                            "vecRank": h.vec_rank,
                            "ftsRank": h.fts_rank,
                        });
                        if let Some(role) = h.dpp_role {
                            m["dppRole"] = Value::String(role);
                        }
                        m
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "hits": hits_json,
                            "count": hits_json.len(),
                            "missingUids": res.missing_uids,
                            "modeCount": res.mode_count,
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2d: legacy greedy cohesion clustering (`cluster_uids`)
            if matches!(
                mode_lower.as_deref(),
                Some("cluster_uids") | Some("clusteruids")
            ) {
                let Some(uids) = req.item_uids else {
                    return json_err_str("cluster_uids mode requires itemUids");
                };
                if uids.len() > MAX_CLUSTER_UIDS {
                    return json_err_str(&format!(
                        "cluster_uids: itemUids length {} exceeds max {}",
                        uids.len(),
                        MAX_CLUSTER_UIDS
                    ));
                }
                let threshold = req.threshold.unwrap_or(0.72);
                let max_clusters = req.max_clusters.unwrap_or(12).min(512);
                let res = guard.cluster_uids(&uids, threshold, max_clusters);
                let clusters_json: Vec<Value> = res
                    .clusters
                    .into_iter()
                    .map(|c| {
                        json!({
                            "uids": c.uids,
                            "centroidUid": c.centroid_uid,
                            "avgScore": c.avg_score,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "clusters": clusters_json,
                            "unclusteredUids": res.unclustered_uids,
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2e (v1.0.0): pure-Rust SNN + Leiden graph clustering (`cluster_graph`)
            if matches!(
                mode_lower.as_deref(),
                Some("cluster_graph") | Some("clustergraph") | Some("leiden")
            ) {
                let uids = req.item_uids.unwrap_or_default();
                if uids.len() > MAX_CLUSTER_GRAPH_UIDS {
                    return json_err_str(&format!(
                        "cluster_graph: itemUids length {} exceeds max {}",
                        uids.len(),
                        MAX_CLUSTER_GRAPH_UIDS
                    ));
                }
                let cfg = ClusterGraphConfig {
                    knn_k: req.knn_k.unwrap_or(16).clamp(2, 64),
                    min_cosine: req.threshold.unwrap_or(0.55),
                    resolution: req.resolution.unwrap_or(1.0),
                    max_clusters: req.max_clusters.unwrap_or(512).min(4096),
                    min_cluster_size: req.min_cluster_size.unwrap_or(2).max(2),
                    use_snn: req.use_snn.unwrap_or(true),
                };
                let res = guard.cluster_graph(&uids, &cfg);
                let clusters_json: Vec<Value> = res
                    .clusters
                    .into_iter()
                    .map(|c| {
                        json!({
                            "uids": c.uids,
                            "centroidUid": c.centroid_uid,
                            "avgScore": c.avg_score,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "clusters": clusters_json,
                            "unclusteredUids": res.unclustered_uids,
                            "members": res.members,
                            "count": clusters_json.len(),
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 3: Stats mode (either null query vector or explicit mode="stats")
            if query_vec_f32.is_null() || mode_lower.as_deref() == Some("stats") {
                let st = guard.stats();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "dim": st.dim,
                            "totalSlots": st.total_slots,
                            "aliveCount": st.alive_count,
                            "tombstones": st.tombstones,
                            "walPending": st.wal_pending,
                            "binaryBytes": st.binary_bytes,
                            "mmapBytes": st.mmap_bytes,
                            "formatVersion": st.format_version,
                            "ivfBuckets": st.ivf_buckets,
                            "ivfBucketedSlots": st.ivf_bucketed_slots,
                            "rabitqBytes": st.rabitq_bytes,
                            "centroidExcludedCount": st.centroid_excluded_count,
                        }
                    })
                    .to_string(),
                );
            }

            let d = dim as usize;
            if d == 0 || d != guard.dim() {
                return json_err_str(&format!(
                    "query vector dim mismatch (got {d}, index dim {})",
                    guard.dim()
                ));
            }
            let query_slice = unsafe { std::slice::from_raw_parts(query_vec_f32, d) };
            let top_k = req.top_k.unwrap_or(50).clamp(1, MAX_VEC_SEARCH_TOP_K);
            let dpp = resolve_dpp_config(&req, top_k);
            let scope_set: Option<HashSet<u64>> = req.allowed_uids.map(|v| v.into_iter().collect());
            let exclude_set: Option<HashSet<u64>> =
                req.exclude_uids.map(|v| v.into_iter().collect());
            let fts_ranked: Option<Vec<(u64, usize)>> = req.lexical_uids.map(|v| {
                v.into_iter()
                    .enumerate()
                    .map(|(rank, uid)| (uid, rank + 1))
                    .collect()
            });

            let v2_opts = VecSearchV2Options {
                base: VecSearchOptions {
                    top_k,
                    coarse_k: req.coarse_k.unwrap_or(1024).clamp(64, MAX_VEC_SEARCH_COARSE_K),
                    scope_uids: scope_set.as_ref(),
                    fts_ranked: fts_ranked.as_deref(),
                    rrf_k: req.rrf_k.unwrap_or(60.0).max(1.0),
                    vec_weight: req.vec_weight.unwrap_or(1.0).max(0.0),
                    fts_weight: req.lex_weight.unwrap_or(1.0).max(0.0),
                },
                exclude_uids: exclude_set.as_ref(),
                nprobe: req.nprobe,
                lexical_scores: req.lexical_scores.as_deref(),
                fusion_mode: resolve_fusion_mode(req.fusion_mode.as_deref()),
                dpp,
            };

            let min_score = req.min_score.unwrap_or(f32::NEG_INFINITY);
            let hits = match guard.search_v2(query_slice, &v2_opts) {
                Ok(h) => h,
                Err(e) => return json_err_str(&e),
            };

            let hits_json: Vec<Value> = hits
                .into_iter()
                .filter(|h| h.score >= min_score)
                .map(|h| {
                    let mut m = json!({
                        "uid": h.item_uid,
                        "itemUid": h.item_uid,
                        "score": h.score,
                        "cosine": h.cosine,
                        "vecRank": h.vec_rank,
                        "ftsRank": h.fts_rank,
                    });
                    if let Some(role) = h.dpp_role {
                        m["dppRole"] = Value::String(role);
                    }
                    m
                })
                .collect();
            into_c_string(
                json!({
                    "status": "success",
                    "data": {
                        "hits": hits_json,
                        "count": hits_json.len(),
                    }
                })
                .to_string(),
            )
        },
    )
}

pub const TROVE_VEC_BIN_GET_F32_BATCH: u32 = 1;
pub const TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP: u32 = 2;
/// Zero-JSON pure-Rust SNN + Leiden `cluster_graph` returning member assignments in `out_hits_ptr`.
pub const TROVE_VEC_BIN_CLUSTER_GRAPH: u32 = 3;
/// Zero-JSON scoped bitmap search + Fast Incremental Cholesky DPP (`lex_weight`: 0=diversify, 1=warburg, 2=mcp_hull).
pub const TROVE_VEC_BIN_SEARCH_DPP: u32 = 4;
/// Zero-JSON Private Vault centroid exclusion update (`top_k`: 0=clear, 1=add, 2=replace; `coarse_k==1`: compact).
pub const TROVE_VEC_BIN_SET_CENTROID_EXCLUDED: u32 = 5;
pub const TROVE_VEC_BIN_FUSE_RANKED: u32 = 6;

const MAX_BINARY_BATCH_UIDS: usize = 16_384;
const MAX_BINARY_BITMAP_BITS: usize = 4_000_000;

/// Compact 24-byte C-ABI search hit returned by `trove_vec_transfer_binary`.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct TroveVecBinaryHit {
    pub item_uid: u64,
    pub score: f32,
    pub cosine: f32,
    /// `0` if absent, otherwise 1-based rank (or 1-based `cluster_id` for `TROVE_VEC_BIN_CLUSTER_GRAPH`).
    pub vec_rank: u32,
    /// `0` if absent, otherwise 1-based rank (or `rank_in_cluster` where `1` = medoid for `CLUSTER_GRAPH`,
    /// or DPP role tag `1..=4` for `SEARCH_DPP` when no FTS rank is present).
    pub fts_rank: u32,
}

/// Zero-JSON binary transfer descriptor for `trove_vec_transfer_binary` (#77).
#[repr(C)]
pub struct TroveVecBinaryReq {
    pub op: u32,
    pub dim: u32,
    // Mode 1: TROVE_VEC_BIN_GET_F32_BATCH / Mode 3: CLUSTER_GRAPH / Mode 5: SET_CENTROID_EXCLUDED
    pub uids_ptr: *const u64,
    pub uids_len: usize,
    pub out_f32_ptr: *mut f32,
    pub out_found_mask: *mut u8,
    // Mode 2 & 4: TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP / TROVE_VEC_BIN_SEARCH_DPP
    pub query_vec_f32: *const f32,
    pub lib: *const crate::TroveLib,
    pub scope_bitmap_ptr: *const u8,
    pub scope_bitmap_bits: usize,
    pub scope_uids_ptr: *const u64,
    pub scope_uids_len: usize,
    pub lexical_uids_ptr: *const u64,
    pub lexical_uids_len: usize,
    pub top_k: u32,
    pub coarse_k: u32,
    pub min_score: f32,
    pub rrf_k: f32,
    pub vec_weight: f32,
    pub lex_weight: f32,
    pub out_hits_ptr: *mut TroveVecBinaryHit,
    pub out_hits_cap: usize,
}

fn resolve_binary_scope_set(r: &TroveVecBinaryReq) -> Option<HashSet<u64>> {
    if !r.scope_bitmap_ptr.is_null() && r.scope_bitmap_bits > 0 {
        let bits = r.scope_bitmap_bits.min(MAX_BINARY_BITMAP_BITS);
        let n_bytes = bits.div_ceil(8);
        let bitmap = unsafe { std::slice::from_raw_parts(r.scope_bitmap_ptr, n_bytes) };
        let mut set = HashSet::new();
        if !r.lib.is_null() {
            let lib_handle = unsafe { &*r.lib };
            let lib_guard = lib_handle.read_lib();
            let limit = bits.min(lib_guard.records.len());
            for (byte_idx, &b) in bitmap.iter().enumerate() {
                if b == 0 {
                    continue;
                }
                let base_bit = byte_idx << 3;
                if base_bit >= limit {
                    break;
                }
                let mut m = b;
                while m != 0 {
                    let tz = m.trailing_zeros() as usize;
                    let idx_i = base_bit + tz;
                    if idx_i < limit {
                        let uid = lib_guard.records[idx_i].item_uid;
                        if uid != 0 {
                            set.insert(uid);
                        }
                    }
                    m &= m - 1;
                }
            }
        } else if !r.scope_uids_ptr.is_null() && r.scope_uids_len > 0 {
            let uids = unsafe { std::slice::from_raw_parts(r.scope_uids_ptr, r.scope_uids_len) };
            let limit = bits.min(uids.len());
            for (byte_idx, &b) in bitmap.iter().enumerate() {
                if b == 0 {
                    continue;
                }
                let base_bit = byte_idx << 3;
                if base_bit >= limit {
                    break;
                }
                let mut m = b;
                while m != 0 {
                    let tz = m.trailing_zeros() as usize;
                    let idx_i = base_bit + tz;
                    if idx_i < limit {
                        set.insert(uids[idx_i]);
                    }
                    m &= m - 1;
                }
            }
        } else {
            for (byte_idx, &b) in bitmap.iter().enumerate() {
                if b == 0 {
                    continue;
                }
                let base_bit = byte_idx << 3;
                let mut m = b;
                while m != 0 {
                    let tz = m.trailing_zeros() as usize;
                    let bit_i = base_bit + tz;
                    if bit_i < bits {
                        set.insert(bit_i as u64);
                    }
                    m &= m - 1;
                }
            }
        }
        Some(set)
    } else if !r.scope_uids_ptr.is_null() && r.scope_uids_len > 0 {
        let uids = unsafe { std::slice::from_raw_parts(r.scope_uids_ptr, r.scope_uids_len) };
        Some(uids.iter().copied().collect())
    } else {
        None
    }
}

/// Pure fusion does not require a vector index (e.g. in-memory semantic results).
fn fuse_binary(r: &TroveVecBinaryReq) -> i32 {
    if r.uids_len > MAX_VEC_SEARCH_TOP_K || r.lexical_uids_len > MAX_VEC_SEARCH_TOP_K
        || r.uids_len != r.dim as usize
        || (r.uids_len > 0 && (r.uids_ptr.is_null() || r.query_vec_f32.is_null()))
        || (r.lexical_uids_len > 0 && r.lexical_uids_ptr.is_null())
        || (r.out_hits_cap > 0 && r.out_hits_ptr.is_null())
    {
        set_last_error("invalid_arg", "FUSE_RANKED: invalid rank or cosine buffers", None);
        return -1;
    }
    // The caller owns the input buffers for the duration of this call. Empty
    // inputs may be null and cannot be passed to slice::from_raw_parts.
    let (uids, cosines) = if r.uids_len == 0 {
        (&[][..], &[][..])
    } else {
        unsafe {
            (std::slice::from_raw_parts(r.uids_ptr, r.uids_len),
             std::slice::from_raw_parts(r.query_vec_f32, r.uids_len))
        }
    };
    let lexical = if r.lexical_uids_len == 0 {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(r.lexical_uids_ptr, r.lexical_uids_len) }
    };
    let hits = trove_core::vec_fusion::fuse_ranked(lexical, uids, cosines, r.out_hits_cap);
    for (i, hit) in hits.iter().enumerate() {
        let row = TroveVecBinaryHit {
            item_uid: hit.uid, score: hit.score, cosine: hit.cosine,
            vec_rank: hit.semantic_rank, fts_rank: hit.lexical_rank,
        };
        unsafe { r.out_hits_ptr.add(i).write(row) };
    }
    hits.len() as i32
}

/// Zero-JSON binary channel for high-throughput `VecIndex v2` operations (#77):
/// - `op == 1 (TROVE_VEC_BIN_GET_F32_BATCH)`: batch dequantized f32 lookup
/// - `op == 2 (TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP)`: compact 62.5 KiB scoped bitmap RaBitQ/IVF search
/// - `op == 3 (TROVE_VEC_BIN_CLUSTER_GRAPH)`: pure-Rust SNN + Leiden clustering -> `TroveVecBinaryHit`
/// - `op == 4 (TROVE_VEC_BIN_SEARCH_DPP)`: binary scoped search + Fast Cholesky DPP (3 modes)
/// - `op == 5 (TROVE_VEC_BIN_SET_CENTROID_EXCLUDED)`: Private Vault centroid exclusion update
/// - op 6: calibrated fusion of pre-ranked keyword and semantic candidates
#[no_mangle]
pub extern "C" fn trove_vec_transfer_binary(
    idx: *const TroveVecIndex,
    req: *const TroveVecBinaryReq,
) -> i32 {
    ffi_guard(-1, || {
        let Some(r) = (unsafe { req.as_ref() }) else {
            set_last_error("invalid_arg", "trove_vec_transfer_binary: null req", None);
            return -1;
        };
        if r.op == TROVE_VEC_BIN_FUSE_RANKED {
            return fuse_binary(r);
        }
        let Some(handle) = (unsafe { idx.as_ref() }) else {
            set_last_error("invalid_arg", "trove_vec_transfer_binary: null idx", None);
            return -1;
        };

        // Write op 5: Private Vault centroid exclusion control
        if r.op == TROVE_VEC_BIN_SET_CENTROID_EXCLUDED {
            let uids: &[u64] = if !r.uids_ptr.is_null() && r.uids_len > 0 {
                if r.uids_len > MAX_CLUSTER_GRAPH_UIDS {
                    set_last_error("invalid_arg", "SET_CENTROID_EXCLUDED: uids_len too large", None);
                    return -1;
                }
                unsafe { std::slice::from_raw_parts(r.uids_ptr, r.uids_len) }
            } else {
                &[]
            };
            let mut wguard = handle.inner.write().unwrap_or_else(|e| e.into_inner());
            let res = match r.top_k {
                0 => wguard.clear_centroid_excluded(uids).map(|_| ()),
                1 => wguard.mark_centroid_excluded(uids).map(|_| ()),
                _ => wguard.set_centroid_excluded(uids.iter().copied()),
            };
            if let Err(e) = res {
                set_last_error("vault_exclude_failed", &e, None);
                return -1;
            }
            if r.coarse_k == 1 {
                if let Err(e) = wguard.compact() {
                    set_last_error("vec_compact_failed", &e, None);
                    return -1;
                }
            }
            return wguard.centroid_excluded_count().min(i32::MAX as usize) as i32;
        }

        let guard = handle.inner.read().unwrap_or_else(|e| e.into_inner());
        let d = guard.dim();
        if r.dim != 0 && r.dim as usize != d {
            set_last_error(
                "dim_mismatch",
                &format!(
                    "trove_vec_transfer_binary: dim mismatch (got {}, index dim {d})",
                    r.dim
                ),
                None,
            );
            return -1;
        }

        match r.op {
            TROVE_VEC_BIN_GET_F32_BATCH => {
                if r.uids_len == 0 {
                    return 0;
                }
                if r.uids_len > MAX_BINARY_BATCH_UIDS {
                    set_last_error(
                        "invalid_arg",
                        &format!(
                            "trove_vec_transfer_binary: uids_len {} exceeds max {}",
                            r.uids_len, MAX_BINARY_BATCH_UIDS
                        ),
                        None,
                    );
                    return -1;
                }
                if r.uids_ptr.is_null() || r.out_f32_ptr.is_null() {
                    set_last_error(
                        "invalid_arg",
                        "trove_vec_transfer_binary: GET_F32_BATCH requires uids_ptr and out_f32_ptr",
                        None,
                    );
                    return -1;
                }
                let Some(total_floats) = r.uids_len.checked_mul(d) else {
                    set_last_error(
                        "overflow",
                        "trove_vec_transfer_binary: uids_len * dim overflow",
                        None,
                    );
                    return -1;
                };
                let uids = unsafe { std::slice::from_raw_parts(r.uids_ptr, r.uids_len) };
                let out_f32 = unsafe { std::slice::from_raw_parts_mut(r.out_f32_ptr, total_floats) };
                let mut found_count = 0usize;
                for (i, &uid) in uids.iter().enumerate() {
                    let dst = &mut out_f32[i * d..(i + 1) * d];
                    if let Some(vec) = guard.get_vector_f32(uid) {
                        if vec.len() == d {
                            dst.copy_from_slice(&vec);
                            found_count += 1;
                            if !r.out_found_mask.is_null() {
                                unsafe {
                                    *r.out_found_mask.add(i) = 1;
                                }
                            }
                            continue;
                        }
                    }
                    dst.fill(0.0);
                    if !r.out_found_mask.is_null() {
                        unsafe {
                            *r.out_found_mask.add(i) = 0;
                        }
                    }
                }
                found_count.min(i32::MAX as usize) as i32
            }

            TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP | TROVE_VEC_BIN_SEARCH_DPP => {
                if r.query_vec_f32.is_null() {
                    set_last_error(
                        "invalid_arg",
                        "trove_vec_transfer_binary: SEARCH requires query_vec_f32",
                        None,
                    );
                    return -1;
                }
                if r.out_hits_cap == 0 || r.out_hits_ptr.is_null() {
                    return 0;
                }
                let query_slice = unsafe { std::slice::from_raw_parts(r.query_vec_f32, d) };
                let scope_set = resolve_binary_scope_set(r);
                let fts_ranked: Option<Vec<(u64, usize)>> =
                    if !r.lexical_uids_ptr.is_null() && r.lexical_uids_len > 0 {
                        let lu = unsafe {
                            std::slice::from_raw_parts(r.lexical_uids_ptr, r.lexical_uids_len)
                        };
                        Some(
                            lu.iter()
                                .enumerate()
                                .map(|(rank, &uid)| (uid, rank + 1))
                                .collect(),
                        )
                    } else {
                        None
                    };

                let top_k = if r.top_k == 0 {
                    if r.op == TROVE_VEC_BIN_SEARCH_DPP && (r.lex_weight - 2.0).abs() < 0.25 {
                        16
                    } else {
                        50
                    }
                } else {
                    (r.top_k as usize).clamp(1, MAX_VEC_SEARCH_TOP_K)
                };
                let coarse_k = if r.coarse_k == 0 {
                    1024
                } else {
                    (r.coarse_k as usize).clamp(64, MAX_VEC_SEARCH_COARSE_K)
                };
                let rrf_k = if r.rrf_k.is_finite() && r.rrf_k > 0.0 {
                    r.rrf_k.max(1.0)
                } else {
                    60.0
                };
                let vec_weight = if r.vec_weight.is_finite() && r.vec_weight >= 0.0 {
                    r.vec_weight
                } else {
                    1.0
                };
                let fts_weight = if r.lex_weight.is_finite() && r.lex_weight >= 0.0 {
                    r.lex_weight
                } else {
                    1.0
                };
                let min_score = if r.min_score.is_finite() {
                    r.min_score
                } else {
                    f32::NEG_INFINITY
                };

                let dpp = if r.op == TROVE_VEC_BIN_SEARCH_DPP {
                    let mode_code = if r.lex_weight.is_finite() {
                        r.lex_weight.round() as i32
                    } else {
                        0
                    };
                    let mode = match mode_code {
                        1 => DppMode::WarburgResonance,
                        2 => DppMode::McpConvexHull,
                        _ => DppMode::SearchDiversify,
                    };
                    let beta = if r.vec_weight.is_finite() && r.vec_weight > 0.0 {
                        r.vec_weight
                    } else {
                        2.0
                    };
                    Some(DppConfig {
                        mode,
                        k: top_k,
                        beta,
                        sigma_sq: 0.5,
                        antithesis_ratio: 0.30,
                    })
                } else {
                    None
                };

                let v2_opts = VecSearchV2Options {
                    base: VecSearchOptions {
                        top_k,
                        coarse_k,
                        scope_uids: scope_set.as_ref(),
                        fts_ranked: fts_ranked.as_deref(),
                        rrf_k,
                        vec_weight: if r.op == TROVE_VEC_BIN_SEARCH_DPP { 1.0 } else { vec_weight },
                        fts_weight: if r.op == TROVE_VEC_BIN_SEARCH_DPP { 1.0 } else { fts_weight },
                    },
                    exclude_uids: None,
                    nprobe: None,
                    lexical_scores: None,
                    fusion_mode: VecFusionMode::Rrf,
                    dpp,
                };
                let hits = match guard.search_v2(query_slice, &v2_opts) {
                    Ok(h) => h,
                    Err(e) => {
                        set_last_error("vec_search_failed", &e, None);
                        return -1;
                    }
                };

                let out_hits =
                    unsafe { std::slice::from_raw_parts_mut(r.out_hits_ptr, r.out_hits_cap) };
                let mut written = 0usize;
                for h in hits {
                    if h.score < min_score {
                        continue;
                    }
                    if written >= out_hits.len() {
                        break;
                    }
                    let fts_or_role = match h.fts_rank {
                        Some(fr) => fr.min(u32::MAX as usize) as u32,
                        None => match h.dpp_role.as_deref() {
                            Some("diversified") => 1,
                            Some("neighbor") => 2,
                            Some("antithesis") => 3,
                            Some("convex_hull") => 4,
                            _ => 0,
                        },
                    };
                    out_hits[written] = TroveVecBinaryHit {
                        item_uid: h.item_uid,
                        score: h.score,
                        cosine: h.cosine.unwrap_or(0.0),
                        vec_rank: h.vec_rank.unwrap_or(0).min(u32::MAX as usize) as u32,
                        fts_rank: fts_or_role,
                    };
                    written += 1;
                }
                written.min(i32::MAX as usize) as i32
            }

            TROVE_VEC_BIN_CLUSTER_GRAPH => {
                if r.out_hits_cap == 0 || r.out_hits_ptr.is_null() {
                    return 0;
                }
                let target_uids: Vec<u64> = if !r.uids_ptr.is_null() && r.uids_len > 0 {
                    if r.uids_len > MAX_CLUSTER_GRAPH_UIDS {
                        set_last_error(
                            "invalid_arg",
                            &format!(
                                "CLUSTER_GRAPH: uids_len {} exceeds max {}",
                                r.uids_len, MAX_CLUSTER_GRAPH_UIDS
                            ),
                            None,
                        );
                        return -1;
                    }
                    unsafe { std::slice::from_raw_parts(r.uids_ptr, r.uids_len) }.to_vec()
                } else if let Some(scope_set) = resolve_binary_scope_set(r) {
                    scope_set.into_iter().collect()
                } else {
                    Vec::new()
                };

                let cfg = ClusterGraphConfig {
                    knn_k: if r.top_k == 0 {
                        16
                    } else {
                        (r.top_k as usize).clamp(2, 64)
                    },
                    min_cosine: if r.min_score.is_finite() && r.min_score > 0.0 {
                        r.min_score.clamp(0.0, 0.999)
                    } else {
                        0.55
                    },
                    resolution: if r.vec_weight.is_finite() && r.vec_weight > 0.0 {
                        r.vec_weight as f64
                    } else {
                        1.0
                    },
                    max_clusters: if r.coarse_k == 0 {
                        512
                    } else {
                        (r.coarse_k as usize).clamp(1, 4096)
                    },
                    min_cluster_size: 2,
                    use_snn: !(r.lex_weight.is_finite() && r.lex_weight < 0.0),
                };

                let res = guard.cluster_graph(&target_uids, &cfg);
                let out_hits =
                    unsafe { std::slice::from_raw_parts_mut(r.out_hits_ptr, r.out_hits_cap) };
                let mut written = 0usize;
                for m in res.members {
                    if written >= out_hits.len() {
                        break;
                    }
                    out_hits[written] = TroveVecBinaryHit {
                        item_uid: m.item_uid,
                        score: m.member_score,
                        cosine: m.cluster_avg_score,
                        vec_rank: m.cluster_id,
                        fts_rank: m.rank_in_cluster,
                    };
                    written += 1;
                }
                written.min(i32::MAX as usize) as i32
            }

            other => {
                set_last_error(
                    "invalid_arg",
                    &format!("trove_vec_transfer_binary: unknown op {other}"),
                    None,
                );
                -1
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn take_json(ptr: *mut c_char) -> Value {
        assert!(!ptr.is_null());
        let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        crate::trove_string_free(ptr);
        serde_json::from_str(&s).expect("valid JSON response")
    }

    fn make_unit_vec(dim: usize, seed: u64) -> Vec<f32> {
        let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1);
        let mut v = Vec::with_capacity(dim);
        for _ in 0..dim {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            let f = ((s.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
            v.push(f * 2.0 - 1.0);
        }
        let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
        v.into_iter().map(|x| x / norm).collect()
    }

    #[test]
    fn ffi_vec_get_vector_and_near_duplicates_zero_new_c_abi() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_ffi_vec_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = 128u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        let v1 = make_unit_vec(dim as usize, 7);
        let v1_dup: Vec<f32> = v1
            .iter()
            .zip(make_unit_vec(dim as usize, 8).iter())
            .map(|(&a, &b)| a + 0.05 * b)
            .collect();
        let v2 = make_unit_vec(dim as usize, 99);

        let uids: [u64; 3] = [101, 102, 201];
        let mut flat = Vec::new();
        flat.extend_from_slice(&v1);
        flat.extend_from_slice(&v1_dup);
        flat.extend_from_slice(&v2);
        assert_eq!(
            trove_vec_upsert_batch(handle, uids.as_ptr(), flat.as_ptr(), uids.len(), dim),
            3
        );
        assert_eq!(
            trove_vec_upsert_batch(handle, std::ptr::null(), std::ptr::null(), 0, dim),
            3
        );

        let req_get = CString::new(r#"{"mode":"get_vector","itemUid":101}"#).unwrap();
        let resp_get = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_get.as_ptr(),
        ));
        assert_eq!(resp_get["status"], "success");
        assert_eq!(resp_get["data"]["found"], true);
        assert_eq!(resp_get["data"]["vector"].as_array().unwrap().len(), dim as usize);

        let req_miss = CString::new(r#"{"mode":"get_vector","itemUid":99999}"#).unwrap();
        let resp_miss = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_miss.as_ptr(),
        ));
        assert_eq!(resp_miss["status"], "success");
        assert_eq!(resp_miss["data"]["found"], false);

        let req_dups =
            CString::new(r#"{"mode":"near_duplicates","threshold":0.93,"maxGroups":10}"#).unwrap();
        let resp_dups = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_dups.as_ptr(),
        ));
        assert_eq!(resp_dups["status"], "success");
        let groups = resp_dups["data"]["groups"].as_array().unwrap();
        assert_eq!(groups.len(), 1);
        let mut g_uids: Vec<u64> = groups[0]["uids"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_u64().unwrap())
            .collect();
        g_uids.sort();
        assert_eq!(g_uids, vec![101, 102]);
        assert!(groups[0]["avgScore"].as_f64().unwrap() >= 0.95);

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_ffi_vec_get_vectors_batch_recipe_search_and_cluster_uids() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_ffi_vec_modes_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = 64u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        let basis = |axis: usize| -> Vec<f32> {
            let mut v = vec![0.0f32; dim as usize];
            v[axis] = 1.0;
            v
        };
        let e0 = basis(0);
        let e1 = basis(1);
        let e2 = basis(2);
        let e0_plus_e1: Vec<f32> = e0.iter().zip(e1.iter()).map(|(a, b)| a + b).collect();
        let e0_minus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a - b).collect();
        let e0_plus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a + b).collect();
        let c_a1 = make_unit_vec(dim as usize, 100);
        let c_a2: Vec<f32> = c_a1
            .iter()
            .zip(make_unit_vec(dim as usize, 101).iter())
            .map(|(a, b)| a + 0.1 * b)
            .collect();
        let c_a3: Vec<f32> = c_a1
            .iter()
            .zip(make_unit_vec(dim as usize, 102).iter())
            .map(|(a, b)| a + 0.12 * b)
            .collect();
        let c_b1 = make_unit_vec(dim as usize, 200);
        let c_b2: Vec<f32> = c_b1
            .iter()
            .zip(make_unit_vec(dim as usize, 201).iter())
            .map(|(a, b)| a + 0.1 * b)
            .collect();
        let outlier = make_unit_vec(dim as usize, 300);
        let zero_vec = vec![0.0f32; dim as usize];

        let uids: [u64; 13] = [1, 2, 3, 10, 11, 12, 101, 102, 103, 201, 202, 301, 401];
        let flat = [
            e0.as_slice(),
            e1.as_slice(),
            e2.as_slice(),
            e0_plus_e1.as_slice(),
            e0_minus_e2.as_slice(),
            e0_plus_e2.as_slice(),
            c_a1.as_slice(),
            c_a2.as_slice(),
            c_a3.as_slice(),
            c_b1.as_slice(),
            c_b2.as_slice(),
            outlier.as_slice(),
            zero_vec.as_slice(),
        ]
        .concat();
        assert_eq!(
            trove_vec_upsert_batch(handle, uids.as_ptr(), flat.as_ptr(), uids.len(), dim),
            uids.len() as i32
        );
        assert_eq!(
            trove_vec_upsert_batch(handle, std::ptr::null(), std::ptr::null(), 0, dim),
            uids.len() as i32
        );

        let req_batch =
            CString::new(r#"{"mode":"get_vectors_batch","itemUids":[1,401,9999,1]}"#).unwrap();
        let resp_batch = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_batch.as_ptr(),
        ));
        assert_eq!(resp_batch["status"], "success");
        let vecs = resp_batch["data"]["vectors"].as_object().unwrap();
        assert_eq!(vecs.len(), 2);

        let req_neg = CString::new(
            r#"{"mode":"recipe_search","terms":[{"itemUid":1,"weight":1.0},{"itemUid":3,"weight":-1.0},{"itemUid":8888,"weight":0.5}],"excludeTermUids":true,"topK":5,"allowedUids":[1,2,3,10,11,12]}"#,
        )
        .unwrap();
        let resp_neg = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_neg.as_ptr(),
        ));
        assert_eq!(resp_neg["status"], "success");
        assert_eq!(resp_neg["data"]["missingUids"], json!([8888]));
        assert_eq!(resp_neg["data"]["hits"][0]["itemUid"], 11);

        let req_cl_a = CString::new(
            r#"{"mode":"cluster_uids","itemUids":[101,102,103,201,202,301,401,9999],"threshold":0.72,"maxClusters":12}"#,
        )
        .unwrap();
        let resp_cl_a = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_cl_a.as_ptr(),
        ));
        assert_eq!(resp_cl_a["status"], "success");
        assert_eq!(resp_cl_a["data"]["clusters"].as_array().unwrap().len(), 2);

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v100_ffi_zero_slot_cluster_graph_dpp_vault_and_color_ot() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir =
            std::env::temp_dir().join(format!("trove_v100_ffi_vec_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = COLOR_OT_DIM as u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        // 1. Color OT embed + 128d VecIndex upsert + Partial OT search + Barycenter
        let req_embed = CString::new(
            r##"{"mode":"oklab_ot_embed","palettes":[
                [{"hex":"#0A2540","weight":0.4},{"hex":"#D49B38","weight":0.2},{"hex":"#FAFAFA","weight":0.4}],
                [{"hex":"#0A2540","weight":0.4},{"hex":"#D49B38","weight":0.2},{"hex":"#101010","weight":0.4}],
                [{"hex":"#D92027","weight":0.8},{"hex":"#FAFAFA","weight":0.2}]
            ]}"##,
        )
        .unwrap();
        let resp_emb = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_embed.as_ptr(),
        ));
        assert_eq!(resp_emb["status"], "success");
        let emb_vecs = resp_emb["data"]["vectors"].as_array().unwrap();
        assert_eq!(emb_vecs.len(), 3);

        let mut flat = Vec::new();
        for v in emb_vecs {
            for x in v.as_array().unwrap() {
                flat.push(x.as_f64().unwrap() as f32);
            }
        }
        let uids = [10u64, 20, 30];
        assert_eq!(
            trove_vec_upsert_batch(handle, uids.as_ptr(), flat.as_ptr(), uids.len(), dim),
            3
        );
        assert_eq!(
            trove_vec_upsert_batch(handle, std::ptr::null(), std::ptr::null(), 0, dim),
            3
        );

        let req_ot_search = CString::new(
            r##"{"mode":"oklab_ot_search","partial":true,"palette":[{"hex":"#0A2540","weight":0.4},{"hex":"#D49B38","weight":0.2}],"candidatePalettes":{"10":[{"hex":"#0A2540","weight":0.4},{"hex":"#D49B38","weight":0.2},{"hex":"#FAFAFA","weight":0.4}],"20":[{"hex":"#0A2540","weight":0.4},{"hex":"#D49B38","weight":0.2},{"hex":"#101010","weight":0.4}],"30":[{"hex":"#D92027","weight":0.8},{"hex":"#FAFAFA","weight":0.2}]},"topK":3}"##,
        )
        .unwrap();
        let resp_ot = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_ot_search.as_ptr(),
        ));
        assert_eq!(resp_ot["status"], "success");
        let ot_hits = resp_ot["data"]["hits"].as_array().unwrap();
        assert_eq!(ot_hits.len(), 3);
        let top2: HashSet<u64> = ot_hits[..2]
            .iter()
            .map(|h| h["itemUid"].as_u64().unwrap())
            .collect();
        assert_eq!(top2, HashSet::from([10, 20]));
        assert!(ot_hits[0]["otDistSq"].as_f64().unwrap() < 1e-4);

        let req_bary = CString::new(
            r##"{"mode":"oklab_ot_barycenter","k":3,"searchTopK":2,"palettes":[
                [{"hex":"#0A2540","weight":0.6},{"hex":"#D49B38","weight":0.4}],
                [{"hex":"#143354","weight":0.6},{"hex":"#E0AA45","weight":0.4}]
            ]}"##,
        )
        .unwrap();
        let resp_bary = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_bary.as_ptr(),
        ));
        assert_eq!(resp_bary["status"], "success");
        assert!(!resp_bary["data"]["swatches"].as_array().unwrap().is_empty());
        assert_eq!(resp_bary["data"]["hits"].as_array().unwrap().len(), 2);

        // 2. Binary #77 op == 3 (TROVE_VEC_BIN_CLUSTER_GRAPH), op == 4 (SEARCH_DPP), op == 5 (VAULT EXCLUDED)
        let base_a = make_unit_vec(dim as usize, 1001);
        let base_b = make_unit_vec(dim as usize, 2001);
        let mut c_uids = Vec::new();
        let mut c_flat = Vec::new();
        for i in 0..4u64 {
            c_uids.push(100 + i);
            let v: Vec<f32> = base_a
                .iter()
                .zip(make_unit_vec(dim as usize, 3000 + i).iter())
                .map(|(x, n)| x + 0.08 * n)
                .collect();
            c_flat.extend_from_slice(&v);
        }
        for i in 0..4u64 {
            c_uids.push(200 + i);
            let v: Vec<f32> = base_b
                .iter()
                .zip(make_unit_vec(dim as usize, 4000 + i).iter())
                .map(|(x, n)| x + 0.08 * n)
                .collect();
            c_flat.extend_from_slice(&v);
        }
        assert_eq!(
            trove_vec_upsert_batch(handle, c_uids.as_ptr(), c_flat.as_ptr(), c_uids.len(), dim),
            8
        );

        let mut out_hits = vec![TroveVecBinaryHit::default(); 16];
        let req_cg = TroveVecBinaryReq {
            op: TROVE_VEC_BIN_CLUSTER_GRAPH,
            dim,
            uids_ptr: c_uids.as_ptr(),
            uids_len: c_uids.len(),
            out_f32_ptr: std::ptr::null_mut(),
            out_found_mask: std::ptr::null_mut(),
            query_vec_f32: std::ptr::null(),
            lib: std::ptr::null(),
            scope_bitmap_ptr: std::ptr::null(),
            scope_bitmap_bits: 0,
            scope_uids_ptr: std::ptr::null(),
            scope_uids_len: 0,
            lexical_uids_ptr: std::ptr::null(),
            lexical_uids_len: 0,
            top_k: 8,
            coarse_k: 16,
            min_score: 0.65,
            rrf_k: 0.0,
            vec_weight: 1.0,
            lex_weight: 1.0,
            out_hits_ptr: out_hits.as_mut_ptr(),
            out_hits_cap: out_hits.len(),
        };
        let n_written = trove_vec_transfer_binary(handle, &req_cg);
        assert_eq!(n_written, 8);
        let cids: HashSet<u32> = out_hits[..8].iter().map(|h| h.vec_rank).collect();
        assert_eq!(cids, HashSet::from([1, 2]), "binary Leiden must output 2 clean cluster IDs");
        let medoid_count = out_hits[..8].iter().filter(|h| h.fts_rank == 1).count();
        assert_eq!(medoid_count, 2, "each cluster must report exactly 1 medoid (fts_rank == 1)");

        // Binary op == 4 (SEARCH_DPP: Warburg mode = 1.0)
        let mut dpp_out = vec![TroveVecBinaryHit::default(); 6];
        let req_dpp = TroveVecBinaryReq {
            op: TROVE_VEC_BIN_SEARCH_DPP,
            dim,
            uids_ptr: std::ptr::null(),
            uids_len: 0,
            out_f32_ptr: std::ptr::null_mut(),
            out_found_mask: std::ptr::null_mut(),
            query_vec_f32: base_a.as_ptr(),
            lib: std::ptr::null(),
            scope_bitmap_ptr: std::ptr::null(),
            scope_bitmap_bits: 0,
            scope_uids_ptr: std::ptr::null(),
            scope_uids_len: 0,
            lexical_uids_ptr: std::ptr::null(),
            lexical_uids_len: 0,
            top_k: 6,
            coarse_k: 64,
            min_score: f32::NEG_INFINITY,
            rrf_k: 60.0,
            vec_weight: 1.5,
            lex_weight: 1.0, // Warburg resonance mode
            out_hits_ptr: dpp_out.as_mut_ptr(),
            out_hits_cap: dpp_out.len(),
        };
        let dpp_n = trove_vec_transfer_binary(handle, &req_dpp);
        assert_eq!(dpp_n, 6);
        assert!(dpp_out[..6].iter().any(|h| h.fts_rank == 2), "Warburg must emit neighbor role (2)");
        assert!(dpp_out[..6].iter().any(|h| h.fts_rank == 3), "Warburg must emit antithesis role (3)");

        // Binary op == 5 (SET_CENTROID_EXCLUDED)
        let vault_u = [200u64, 201];
        let req_vx = TroveVecBinaryReq {
            op: TROVE_VEC_BIN_SET_CENTROID_EXCLUDED,
            dim,
            uids_ptr: vault_u.as_ptr(),
            uids_len: vault_u.len(),
            out_f32_ptr: std::ptr::null_mut(),
            out_found_mask: std::ptr::null_mut(),
            query_vec_f32: std::ptr::null(),
            lib: std::ptr::null(),
            scope_bitmap_ptr: std::ptr::null(),
            scope_bitmap_bits: 0,
            scope_uids_ptr: std::ptr::null(),
            scope_uids_len: 0,
            lexical_uids_ptr: std::ptr::null(),
            lexical_uids_len: 0,
            top_k: 2, // replace
            coarse_k: 1, // compact
            min_score: 0.0,
            rrf_k: 0.0,
            vec_weight: 0.0,
            lex_weight: 0.0,
            out_hits_ptr: std::ptr::null_mut(),
            out_hits_cap: 0,
        };
        assert_eq!(trove_vec_transfer_binary(handle, &req_vx), 2);

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_ffi_vec_concurrent_readers_and_writers_safety() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_ffi_vec_conc_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = 64u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        let init_uids: Vec<u64> = (1..=64u64).collect();
        let mut init_flat = Vec::with_capacity(64 * dim as usize);
        for &u in &init_uids {
            init_flat.extend_from_slice(&make_unit_vec(dim as usize, u));
        }
        assert_eq!(
            trove_vec_upsert_batch(handle, init_uids.as_ptr(), init_flat.as_ptr(), init_uids.len(), dim),
            64
        );

        let handle_addr = handle as usize;
        std::thread::scope(|s| {
            for tid in 0..4u64 {
                s.spawn(move || {
                    let h = handle_addr as *const TroveVecIndex;
                    let req_batch =
                        CString::new(r#"{"mode":"get_vectors_batch","itemUids":[1,2,3,10,20,999]}"#)
                            .unwrap();
                    let req_recipe = CString::new(
                        r#"{"mode":"recipe_search","recipeMode":"orthogonal","terms":[{"itemUid":1,"weight":1.0},{"itemUid":2,"weight":-0.3}],"topK":8}"#,
                    )
                    .unwrap();
                    let req_cluster = CString::new(
                        r#"{"mode":"cluster_graph","itemUids":[1,2,3,4,5,6,7,8,9,10],"threshold":0.55,"maxClusters":4}"#,
                    )
                    .unwrap();
                    let qvec = make_unit_vec(dim as usize, 500 + tid);
                    for iter in 0..40usize {
                        let resp = match iter % 3 {
                            0 => take_json(trove_vec_search_scoped_rrf(
                                h,
                                std::ptr::null(),
                                dim,
                                req_batch.as_ptr(),
                            )),
                            1 => take_json(trove_vec_search_scoped_rrf(
                                h,
                                qvec.as_ptr(),
                                dim,
                                req_recipe.as_ptr(),
                            )),
                            _ => take_json(trove_vec_search_scoped_rrf(
                                h,
                                std::ptr::null(),
                                dim,
                                req_cluster.as_ptr(),
                            )),
                        };
                        assert_eq!(resp["status"], "success");
                    }
                });
            }

            s.spawn(move || {
                let h = handle_addr as *mut TroveVecIndex;
                for round in 0..20u64 {
                    let uid = 65 + (round % 16);
                    let v = make_unit_vec(dim as usize, 1000 + round);
                    assert_eq!(trove_vec_upsert_batch(h, &uid, v.as_ptr(), 1, dim), 1);
                    if round % 5 == 2 {
                        let del_uid = 65 + ((round - 1) % 16);
                        let _ = trove_vec_upsert_batch(h, &del_uid, std::ptr::null(), 1, dim);
                    }
                    if round % 7 == 0 {
                        let alive =
                            trove_vec_upsert_batch(h, std::ptr::null(), std::ptr::null(), 0, dim);
                        assert!(alive >= 64);
                    }
                }
            });
        });

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_vec_search_allows_large_top_k_above_5000_json_and_binary() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_ffi_vec_large_topk_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let dim = 16u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        let n = 5_600usize;
        let mut uids = Vec::with_capacity(n);
        let mut flat = Vec::with_capacity(n * dim as usize);
        for i in 0..n {
            uids.push((i + 1) as u64);
            flat.extend_from_slice(&make_unit_vec(dim as usize, 100 + i as u64));
        }
        assert_eq!(
            trove_vec_upsert_batch(handle, uids.as_ptr(), flat.as_ptr(), uids.len(), dim),
            n as i32
        );
        assert_eq!(
            trove_vec_upsert_batch(handle, std::ptr::null(), std::ptr::null(), 0, dim),
            n as i32
        );

        let q = make_unit_vec(dim as usize, 100);

        // 1. JSON path (`trove_vec_search_scoped_rrf`) with topK = 5400 (> 5000 old clamp)
        let req_json = CString::new(r#"{"topK":5400,"coarseK":11000}"#).unwrap();
        let resp = take_json(trove_vec_search_scoped_rrf(
            handle,
            q.as_ptr(),
            dim,
            req_json.as_ptr(),
        ));
        assert_eq!(resp["status"], "success", "{resp}");
        assert_eq!(
            resp["data"]["count"].as_u64(),
            Some(5400),
            "JSON search must return 5400 hits without 240/5000 truncation"
        );

        // 2. Binary path (`#77 trove_vec_transfer_binary`) with top_k = 5500 (> 5000 old clamp)
        let mut out_hits = vec![TroveVecBinaryHit::default(); 5500];
        let req_bin = TroveVecBinaryReq {
            op: TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP,
            dim,
            uids_ptr: std::ptr::null(),
            uids_len: 0,
            out_f32_ptr: std::ptr::null_mut(),
            out_found_mask: std::ptr::null_mut(),
            query_vec_f32: q.as_ptr(),
            lib: std::ptr::null(),
            scope_bitmap_ptr: std::ptr::null(),
            scope_bitmap_bits: 0,
            scope_uids_ptr: std::ptr::null(),
            scope_uids_len: 0,
            lexical_uids_ptr: std::ptr::null(),
            lexical_uids_len: 0,
            top_k: 5500,
            coarse_k: 11_000,
            min_score: f32::NEG_INFINITY,
            rrf_k: 60.0,
            vec_weight: 1.0,
            lex_weight: 0.0,
            out_hits_ptr: out_hits.as_mut_ptr(),
            out_hits_cap: out_hits.len(),
        };
        let n_bin = trove_vec_transfer_binary(handle, &req_bin);
        assert_eq!(
            n_bin, 5500,
            "binary search must return 5500 hits without 240/5000 truncation"
        );
        assert_eq!(out_hits[0].item_uid, 1);

        // Pre-ranked fusion can run before a VecIndex is available.
        let cosines = vec![0.8; n];
        let lexical = [3, 2, 2];
        let mut fusion = TroveVecBinaryReq {
            op: TROVE_VEC_BIN_FUSE_RANKED,
            dim: n as u32,
            uids_ptr: uids.as_ptr(),
            uids_len: n,
            query_vec_f32: cosines.as_ptr(),
            lexical_uids_ptr: lexical.as_ptr(),
            lexical_uids_len: lexical.len(),
            ..req_bin
        };
        assert_eq!(trove_vec_transfer_binary(std::ptr::null(), &fusion), 5500);
        assert_eq!((out_hits[0].item_uid, out_hits[0].vec_rank, out_hits[0].fts_rank), (3, 3, 1));
        fusion.dim -= 1;
        assert_eq!(trove_vec_transfer_binary(std::ptr::null(), &fusion), -1);

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }
}
