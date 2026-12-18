//! Unified 3-tier read-only semantic search engine for `trove-mcp`:
//! - Tier 1 (Direct Vector / Similar-Item / Hybrid RRF): mounts existing `STATE_DIR/semantic/`
//!   (pure-Rust `VecIndex` or Swift `index.json + embs.bin`) strictly read-only, pre-filtering
//!   `NO_MCP` and out-of-scope items BEFORE ranking (zero existence oracle / zero leak).
//! - Tier 2 (Live Native GUI Semantic Bridge): for natural-language text queries (`query` / `q`),
//!   connects strictly over loopback to the running `Trove.app` (`--gui-url` or
//!   `STATE_DIR/ingest-runtime.json`) and enforces a SECOND mandatory Rust-side `mcp_context = true`
//!   + scope (`folder`/`tag`/`ext`/`min_score`) privacy barrier before returning hits.
//! - Tier 3 (Graceful Offline Fallback): when GUI is not running and no `negative_query` is set,
//!   automatically falls back to FTS5 / OCR / AI Prompt lexical search while clearly reporting
//!   `available: false`, `code: "gui_not_running"`, and actionable setup hints.

use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::platform::{legacy_library_key, same_path, stable_library_key_in};
use trove_core::vec_dpp::{DppConfig, DppMode};
use trove_core::vec_index::{VecIndex, VecSearchOptions, VecSearchV2Options};
use trove_core::{valid_id, Library, QueryParams};

use crate::semantic_client::{
    call_loopback_semantic_search, parse_loopback_gui_url, read_discovery, SemanticBridgeOutcome,
};

const DEFAULT_SEMANTIC_LIMIT: usize = 30;
const MAX_SEMANTIC_LIMIT: usize = 200;

/// Optional loopback GUI bridge settings passed from `Session`.
#[derive(Debug, Clone, Copy, Default)]
pub struct SemanticBridgeConfig<'a> {
    pub gui_url: Option<&'a str>,
    pub gui_token: Option<&'a str>,
}

#[derive(Debug, Deserialize)]
struct SwiftSemanticIndexMeta {
    #[serde(default)]
    dim: usize,
    #[serde(default)]
    ids: Vec<String>,
}

struct SwiftSemanticMatrix {
    dim: usize,
    ids: Vec<String>,
    id_to_row: HashMap<String, usize>,
    matrix: Vec<f32>,
}

impl SwiftSemanticMatrix {
    fn load(dir: &Path) -> Option<Self> {
        let idx_path = dir.join("index.json");
        let bin_path = dir.join("embs.bin");
        if !idx_path.is_file() || !bin_path.is_file() {
            return None;
        }
        let meta_raw = fs::read_to_string(&idx_path).ok()?;
        let meta: SwiftSemanticIndexMeta = serde_json::from_str(&meta_raw).ok()?;
        if meta.dim == 0 || meta.dim > 16_384 || meta.ids.is_empty() {
            return None;
        }
        let bin_bytes = fs::read(&bin_path).ok()?;
        let expected_floats = meta.ids.len().checked_mul(meta.dim)?;
        if bin_bytes.len() < expected_floats.checked_mul(4)? {
            return None;
        }
        let mut matrix = Vec::with_capacity(expected_floats);
        for chunk in bin_bytes[..expected_floats * 4].chunks_exact(4) {
            matrix.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
        let mut id_to_row = HashMap::with_capacity(meta.ids.len());
        for (row, id) in meta.ids.iter().enumerate() {
            id_to_row.insert(id.clone(), row);
        }
        Some(Self {
            dim: meta.dim,
            ids: meta.ids,
            id_to_row,
            matrix,
        })
    }

    fn get_vector(&self, id: &str) -> Option<Vec<f32>> {
        let &row = self.id_to_row.get(id)?;
        let start = row * self.dim;
        Some(self.matrix[start..start + self.dim].to_vec())
    }

    fn search_scoped(
        &self,
        query: &[f32],
        allowed_ids: &HashSet<&str>,
        top_k: usize,
    ) -> Result<Vec<(String, f32)>, String> {
        if query.len() != self.dim {
            return Err(format!(
                "查询向量维度不匹配：输入 {}，索引维度 {}",
                query.len(),
                self.dim
            ));
        }
        let q_norm = normalize_f32(query);
        let mut scored: Vec<(String, f32)> = Vec::new();
        for (row, id) in self.ids.iter().enumerate() {
            if !allowed_ids.contains(id.as_str()) {
                continue;
            }
            let slice = &self.matrix[row * self.dim..(row + 1) * self.dim];
            let dot = cosine_with_normalized(&q_norm, slice);
            scored.push((id.clone(), dot));
        }
        scored.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        scored.truncate(top_k);
        Ok(scored)
    }
}

fn normalize_f32(v: &[f32]) -> Vec<f32> {
    let mut sq = 0.0f32;
    for &x in v {
        if x.is_finite() {
            sq += x * x;
        }
    }
    let inv = if sq > 1e-12 { 1.0 / sq.sqrt() } else { 0.0 };
    v.iter()
        .map(|&x| if x.is_finite() { x * inv } else { 0.0 })
        .collect()
}

fn cosine_with_normalized(q_norm: &[f32], raw: &[f32]) -> f32 {
    let mut dot = 0.0f32;
    let mut sq = 0.0f32;
    for (&a, &b) in q_norm.iter().zip(raw.iter()) {
        if b.is_finite() {
            dot += a * b;
            sq += b * b;
        }
    }
    if sq > 1e-12 {
        dot / sq.sqrt()
    } else {
        0.0
    }
}

enum MountedSemanticIndex {
    RustVec(VecIndex, PathBuf),
    SwiftMatrix(SwiftSemanticMatrix, PathBuf),
}

// Swift atomically publishes an immutable generation name only after its
// vector files and metadata have been committed. Never follow arbitrary paths.
fn current_image_index(root: PathBuf) -> PathBuf {
    if let Ok(name) = fs::read_to_string(root.join("active-index")) {
        let valid = name.strip_prefix("index-").is_some_and(|uuid| {
            uuid.len() == 36 && uuid.bytes().enumerate().all(|(i, b)| {
                if matches!(i, 8 | 13 | 18 | 23) { b == b'-' } else { b.is_ascii_hexdigit() }
            })
        });
        if valid {
            return root.join(name);
        }
    }
    root
}

pub(crate) fn candidate_semantic_dirs(lib: &Library, state_dir: &Path) -> Vec<PathBuf> {
    let mut keys: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut push = |k: String| {
        if !k.is_empty() && seen.insert(k.clone()) {
            keys.push(k);
        }
    };
    if let Some(ref lid) = lib.library_id {
        push(lid.clone());
    }
    push(stable_library_key_in(state_dir, &lib.path));
    push(legacy_library_key(&lib.path, 40));

    let root = state_dir.join("semantic");
    let active = fs::read_to_string(root.join("active-model")).unwrap_or_default();
    // New model spaces never fall through to the legacy SigLIP index.
    if matches!(active.trim(), "wemm-embedding-4b-q4" | "wemm-embedding-2b-q4") {
        return keys
            .into_iter()
            .map(|k| current_image_index(root.join(k).join(active.trim())))
            .collect();
    }
    let mut dirs = Vec::new();
    for k in keys {
        dirs.push(current_image_index(root.join(&k)));
        dirs.push(state_dir.join("semantic").join(&k).join("vec"));
        dirs.push(state_dir.join("vec").join(&k));
    }
    dirs
}

pub(crate) fn try_open_vec_index_readonly(dir: &Path) -> Option<VecIndex> {
    let hdr_path = dir.join("header.bin");
    if !hdr_path.is_file() {
        return None;
    }
    let hdr = fs::read(&hdr_path).ok()?;
    if hdr.len() < 32 || &hdr[0..8] != b"TRV_VEC1" {
        return None;
    }
    let dim = u32::from_le_bytes([hdr[12], hdr[13], hdr[14], hdr[15]]) as usize;
    if dim == 0 || dim > 16_384 {
        return None;
    }
    VecIndex::open(dir, dim).ok()
}

fn mount_semantic_index_readonly(lib: &Library, state_dir: &Path) -> Option<MountedSemanticIndex> {
    for dir in candidate_semantic_dirs(lib, state_dir) {
        if !dir.is_dir() {
            continue;
        }
        if let Some(idx) = try_open_vec_index_readonly(&dir) {
            if idx.stats().alive_count > 0 {
                return Some(MountedSemanticIndex::RustVec(idx, dir));
            }
        }
        if let Some(mat) = SwiftSemanticMatrix::load(&dir) {
            return Some(MountedSemanticIndex::SwiftMatrix(mat, dir));
        }
    }
    None
}

/// Resolve an optional folder filter (ID or MCP-visible display name) safely without leaking
/// hidden folders. Returns `Ok(None)` when omitted, `Ok(Some(fid))` when matched, or `Err(())`
/// when the filter matches no MCP-visible folder (caller returns empty result).
fn resolve_folder_id_mcp(lib: &Library, raw: Option<&str>) -> Result<Option<String>, ()> {
    let Some(r) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    if lib.folder_nodes.contains_key(r) {
        if !lib.is_folder_mcp_visible(r) {
            return Err(());
        }
        return Ok(Some(r.to_string()));
    }
    let low = r.to_lowercase();
    if let Some(f) = lib
        .mcp_visible_flat_folders()
        .into_iter()
        .find(|f| f.name.to_lowercase() == low)
    {
        Ok(Some(f.id))
    } else {
        Err(())
    }
}

fn format_scored_brief(
    rec: &trove_core::ItemRecord,
    score: f64,
    cosine: Option<f32>,
    vec_rank: Option<usize>,
    fts_rank: Option<usize>,
    dpp_role: Option<&str>,
) -> Value {
    let mut brief = rec.brief_value();
    if let Some(o) = brief.as_object_mut() {
        o.insert("score".into(), json!(score));
        if let Some(c) = cosine {
            o.insert("cosine".into(), json!(c));
        }
        if let Some(vr) = vec_rank {
            o.insert("vecRank".into(), json!(vr));
        }
        if let Some(fr) = fts_rank {
            o.insert("ftsRank".into(), json!(fr));
        }
        if let Some(role) = dpp_role {
            o.insert("dppRole".into(), json!(role));
        }
    }
    brief
}

fn vector_ok_response(
    mode: &str,
    engine: &str,
    dim: usize,
    dir: &Path,
    items: Vec<Value>,
) -> Value {
    json!({
        "available": true,
        "mode": mode,
        "engine": engine,
        "vectorIndexAvailable": true,
        "indexDim": dim,
        "indexDir": dir.file_name().and_then(|s| s.to_str()).unwrap_or(""),
        "total": items.len(),
        "returned": items.len(),
        "items": items,
    })
}

pub fn run_semantic_search(
    lib: &Library,
    state_dir: &Path,
    bridge: &SemanticBridgeConfig<'_>,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let q = args
        .get("q")
        .or_else(|| args.get("query"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let neg_query = args
        .get("negative_query")
        .or_else(|| args.get("negativeQuery"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let raw_folder = args.get("folder").and_then(|v| v.as_str());
    let tag = args.get("tag").and_then(|v| v.as_str());
    let ext = args.get("ext").and_then(|v| v.as_str());
    let limit = args
        .get("limit")
        .and_then(|v| v.as_i64())
        .map(|v| (v.max(1) as usize).min(MAX_SEMANTIC_LIMIT))
        .unwrap_or(DEFAULT_SEMANTIC_LIMIT);
    let min_score = args
        .get("min_score")
        .or_else(|| args.get("minScore"))
        .and_then(|v| v.as_f64())
        .map(|v| v as f32)
        .unwrap_or(f32::NEG_INFINITY);
    let rrf_k = args
        .get("rrf_k")
        .or_else(|| args.get("rrfK"))
        .and_then(|v| v.as_f64())
        .map(|v| (v as f32).max(1.0))
        .unwrap_or(60.0);
    let vec_weight = args
        .get("vec_weight")
        .or_else(|| args.get("vecWeight"))
        .and_then(|v| v.as_f64())
        .map(|v| (v as f32).max(0.0))
        .unwrap_or(1.0);
    let fts_weight = args
        .get("fts_weight")
        .or_else(|| args.get("ftsWeight"))
        .and_then(|v| v.as_f64())
        .map(|v| (v as f32).max(0.0))
        .unwrap_or(1.0);
    let dpp_mode_raw = args
        .get("dpp_mode")
        .or_else(|| args.get("dppMode"))
        .and_then(|v| v.as_str());
    let dpp_mode = DppMode::from_str_opt(dpp_mode_raw);
    let dpp_beta = args
        .get("dpp_beta")
        .or_else(|| args.get("dppBeta"))
        .and_then(|v| v.as_f64())
        .map(|v| (v as f32).clamp(0.0, 20.0))
        .unwrap_or(2.0);
    let dpp_sigma_sq = args
        .get("dpp_sigma_sq")
        .or_else(|| args.get("dppSigmaSq"))
        .and_then(|v| v.as_f64())
        .map(|v| (v as f32).clamp(0.05, 4.0))
        .unwrap_or(0.5);

    let similar_to_id = args
        .get("similar_to_id")
        .or_else(|| args.get("similarToId"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if let Some(sim_id) = similar_to_id {
        if !valid_id(sim_id) {
            return Err(format!("非法 ID：{sim_id:?}"));
        }
        let Some(&idx) = lib.id_to_idx.get(sim_id) else {
            return Err(format!("条目不存在：{sim_id}"));
        };
        // Zero existence oracle for NO_MCP / private vault items.
        if lib.is_rec_mcp_hidden(&lib.records[idx]) {
            return Err(format!("条目不存在：{sim_id}"));
        }
    }

    let raw_vector: Option<Vec<f32>> = match args.get("vector") {
        Some(Value::Array(arr)) if !arr.is_empty() => {
            let mut out = Vec::with_capacity(arr.len());
            for v in arr {
                let Some(f) = v.as_f64() else {
                    return Err("vector 必须是纯数字数组".into());
                };
                if !f.is_finite() {
                    return Err("vector 包含非法非有限浮点数".into());
                }
                out.push(f as f32);
            }
            Some(out)
        }
        Some(Value::Null) | None => None,
        _ => return Err("vector 必须是数字数组".into()),
    };

    if q.is_none() && raw_vector.is_none() && similar_to_id.is_none() {
        return Err("semantic_search 至少需要提供 query/q、vector 或 similar_to_id 之一".into());
    }

    let resolved_folder = match resolve_folder_id_mcp(lib, raw_folder) {
        Ok(f) => f,
        Err(()) => {
            return Ok(json!({
                "available": true,
                "mode": "empty_scope",
                "query": q,
                "negativeQuery": neg_query,
                "total": 0,
                "returned": 0,
                "items": [],
            }));
        }
    };
    let folder = resolved_folder.as_deref();

    // Build MCP-visible scope (pre-filtered by folder/tag/ext, strictly excluding NO_MCP & deleted).
    let (scope_rows, _) = lib.query(&QueryParams {
        folder,
        tag,
        ext,
        q: None,
        sort: "btime_desc",
        offset: 0,
        limit: None,
        include_deleted: false,
        mcp_context: true,
        ..Default::default()
    });
    let mut allowed_uids: HashSet<u64> = HashSet::with_capacity(scope_rows.len());
    let mut allowed_ids: HashSet<&str> = HashSet::with_capacity(scope_rows.len());
    let mut uid_to_idx: HashMap<u64, usize> = HashMap::with_capacity(scope_rows.len());
    for rec in &scope_rows {
        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
            continue;
        }
        if let Some(sim_id) = similar_to_id {
            if rec.id == sim_id {
                continue;
            }
        }
        allowed_uids.insert(rec.item_uid);
        allowed_ids.insert(rec.id.as_str());
        if let Some(&idx) = lib.id_to_idx.get(&rec.id) {
            uid_to_idx.insert(rec.item_uid, idx);
        }
    }

    // Lexical / FTS5 / OCR query (also strictly mcp_context: true).
    let lexical_rows = if let Some(q_str) = q {
        let (rows, _) = lib.query(&QueryParams {
            folder,
            tag,
            ext,
            q: Some(q_str),
            sort: "btime_desc",
            offset: 0,
            limit: Some((limit * 4).max(200).min(1000)),
            include_deleted: false,
            mcp_context: true,
            ..Default::default()
        });
        rows
    } else {
        Vec::new()
    };

    let mounted = mount_semantic_index_readonly(lib, state_dir);

    // Resolve effective query vector: explicit `vector` or vector of `similar_to_id` from index.
    let query_vec: Option<Vec<f32>> = if let Some(v) = raw_vector {
        Some(v)
    } else if let Some(sim_id) = similar_to_id {
        let sim_uid = lib.records[lib.id_to_idx[sim_id]].item_uid;
        match mounted.as_ref() {
            Some(MountedSemanticIndex::RustVec(idx, _)) => idx.get_vector_f32(sim_uid),
            Some(MountedSemanticIndex::SwiftMatrix(mat, _)) => mat.get_vector(sim_id),
            None => None,
        }
    } else {
        None
    };

    if similar_to_id.is_some() && query_vec.is_none() && q.is_none() {
        return Err(
            "语义向量索引未建立或该条目尚未完成语义编码；可改用 color_similar、duplicates(similar) 或提供文本 q 走 FTS5/OCR 检索"
                .into(),
        );
    }

    // Tier 1: Direct Vector or Hybrid RRF search against mounted read-only index.
    if let (Some(qvec), Some(index)) = (query_vec.as_deref(), mounted.as_ref()) {
        match index {
            MountedSemanticIndex::RustVec(vidx, dir) => {
                let fts_ranked: Vec<(u64, usize)> = lexical_rows
                    .iter()
                    .enumerate()
                    .filter(|(_, r)| !lib.is_rec_mcp_hidden(r) && allowed_uids.contains(&r.item_uid))
                    .map(|(rank, r)| (r.item_uid, rank + 1))
                    .collect();
                let opts = VecSearchOptions {
                    top_k: limit,
                    coarse_k: (limit * 8).clamp(128, 4096),
                    scope_uids: Some(&allowed_uids),
                    fts_ranked: if fts_ranked.is_empty() {
                        None
                    } else {
                        Some(&fts_ranked)
                    },
                    rrf_k,
                    vec_weight,
                    fts_weight,
                };
                let hits = if let Some(mode) = dpp_mode {
                    let v2_opts = VecSearchV2Options {
                        base: opts,
                        dpp: Some(DppConfig {
                            mode,
                            k: limit,
                            beta: dpp_beta,
                            sigma_sq: dpp_sigma_sq,
                            ..Default::default()
                        }),
                        ..Default::default()
                    };
                    vidx.search_v2(qvec, &v2_opts)?
                } else {
                    vidx.search_scoped_rrf(qvec, &opts)?
                };
                let mut items = Vec::with_capacity(hits.len());
                for h in hits {
                    if h.score < min_score {
                        continue;
                    }
                    let Some(&idx) = uid_to_idx.get(&h.item_uid) else {
                        continue;
                    };
                    let rec = &lib.records[idx];
                    if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                        continue;
                    }
                    items.push(format_scored_brief(
                        rec,
                        h.score as f64,
                        h.cosine,
                        h.vec_rank,
                        h.fts_rank,
                        h.dpp_role.as_deref(),
                    ));
                }
                let mode = if dpp_mode.is_some() {
                    if !fts_ranked.is_empty() {
                        "hybrid_rrf_dpp"
                    } else {
                        "vector_dpp"
                    }
                } else if !fts_ranked.is_empty() {
                    "hybrid_rrf"
                } else {
                    "vector"
                };
                return Ok(vector_ok_response(mode, "trove_vec", vidx.dim(), dir, items));
            }
            MountedSemanticIndex::SwiftMatrix(mat, dir) => {
                let vec_hits = mat.search_scoped(qvec, &allowed_ids, (limit * 4).max(100))?;
                let mut items = Vec::new();
                if lexical_rows.is_empty() {
                    for (rank, (id, cos)) in vec_hits.into_iter().take(limit).enumerate() {
                        if cos < min_score {
                            continue;
                        }
                        let Some(&idx) = lib.id_to_idx.get(&id) else {
                            continue;
                        };
                        let rec = &lib.records[idx];
                        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                            continue;
                        }
                        items.push(format_scored_brief(
                            rec,
                            cos as f64,
                            Some(cos),
                            Some(rank),
                            None,
                            None,
                        ));
                    }
                    return Ok(vector_ok_response("vector", "swift_embs", mat.dim, dir, items));
                } else {
                    // Hybrid RRF fusion between Swift semantic embeddings and FTS5/OCR lexical hits.
                    let mut fused: HashMap<String, (f32, Option<f32>, Option<usize>, Option<usize>)> =
                        HashMap::new();
                    for (rank, (id, cos)) in vec_hits.into_iter().enumerate() {
                        let add = vec_weight / (rrf_k + (rank as f32) + 1.0);
                        fused.insert(id, (add, Some(cos), Some(rank), None));
                    }
                    for (rank, rec) in lexical_rows.iter().enumerate() {
                        if lib.is_rec_mcp_hidden(rec) || !allowed_ids.contains(rec.id.as_str()) {
                            continue;
                        }
                        let add = fts_weight / (rrf_k + (rank as f32) + 1.0);
                        fused
                            .entry(rec.id.clone())
                            .and_modify(|e| {
                                e.0 += add;
                                e.3 = Some(rank + 1);
                            })
                            .or_insert((add, None, None, Some(rank + 1)));
                    }
                    let mut ranked: Vec<_> = fused.into_iter().collect();
                    ranked.sort_by(|a, b| b.1 .0.total_cmp(&a.1 .0).then_with(|| a.0.cmp(&b.0)));
                    for (id, (score, cos, vr, fr)) in ranked.into_iter().take(limit) {
                        if score < min_score {
                            continue;
                        }
                        let Some(&idx) = lib.id_to_idx.get(&id) else {
                            continue;
                        };
                        let rec = &lib.records[idx];
                        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                            continue;
                        }
                        items.push(format_scored_brief(rec, score as f64, cos, vr, fr, None));
                    }
                    return Ok(vector_ok_response(
                        "hybrid_rrf",
                        "swift_embs",
                        mat.dim,
                        dir,
                        items,
                    ));
                }
            }
        }
    }

    // Tier 2: Live Native GUI Loopback Semantic Bridge (when text `q`/`query` is provided).
    if let Some(q_str) = q {
        let explicit_gui = bridge.gui_url.is_some();
        let bridge_target: Option<(String, u16, Option<String>)> = if let Some(url) = bridge.gui_url
        {
            let (h, p) = parse_loopback_gui_url(url)?;
            Some((h, p, bridge.gui_token.map(str::to_string)))
        } else if let Some(disc) = read_discovery(state_dir) {
            if let Some(ref gui_lib) = disc.library_path {
                if !gui_lib.trim().is_empty() && !same_path(Path::new(gui_lib), &lib.path) {
                    return Ok(json!({
                        "available": false,
                        "code": "library_mismatch",
                        "mode": "unavailable",
                        "query": q_str,
                        "negativeQuery": neg_query,
                        "items": [],
                        "total": 0,
                        "returned": 0,
                        "message": format!(
                            "运行中的 Trove.app 当前打开的资源库（{gui_lib}）与本 MCP 会话（{}）不一致。",
                            lib.path.display()
                        ),
                        "hint": "请在 Trove.app 中切换到同一资源库，或将 MCP 启动参数 --lib 指向同一路径。",
                    }));
                }
            }
            let eff_token = bridge.gui_token.map(str::to_string).or(disc.token);
            Some((disc.host, disc.port, eff_token))
        } else {
            None
        };

        if let Some((host, port, token)) = bridge_target {
            let fetch_lim = (limit.saturating_mul(2)).clamp(limit, 400);
            match call_loopback_semantic_search(
                &host,
                port,
                token.as_deref(),
                q_str,
                neg_query.as_deref(),
                fetch_lim,
            ) {
                SemanticBridgeOutcome::Ok(success) => {
                    // SECOND MANDATORY ZERO-LEAK PRIVACY BARRIER in Rust MCP:
                    // Restrict strictly to `allowed_ids` (computed with `mcp_context = true` + scope).
                    let mut seen = HashSet::new();
                    let mut out_items = Vec::with_capacity(limit.min(success.items.len()));
                    for hit in &success.items {
                        if out_items.len() >= limit {
                            break;
                        }
                        if (hit.score as f32) < min_score {
                            continue;
                        }
                        if !seen.insert(hit.id.as_str()) {
                            continue;
                        }
                        if !allowed_ids.contains(hit.id.as_str()) {
                            continue;
                        }
                        let Some(&idx) = lib.id_to_idx.get(&hit.id) else {
                            continue;
                        };
                        let rec = &lib.records[idx];
                        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                            continue;
                        }
                        out_items.push(format_scored_brief(
                            rec,
                            hit.score,
                            None,
                            None,
                            None,
                            None,
                        ));
                    }
                    return Ok(json!({
                        "available": true,
                        "mode": "gui_bridge",
                        "engine": if success.model.as_deref().is_some_and(|id| id.starts_with("wemm-")) {
                            "wemm_bridge"
                        } else {
                            "siglip2_bridge"
                        },
                        "vectorIndexAvailable": mounted.is_some(),
                        "query": q_str,
                        "negativeQuery": neg_query,
                        "model": success.model,
                        "indexedCount": success.indexed_count,
                        "total": out_items.len(),
                        "returned": out_items.len(),
                        "items": out_items,
                    }));
                }
                SemanticBridgeOutcome::Unavailable {
                    code,
                    message,
                    hint,
                } => {
                    // Preserve explicit GUI / model / auth errors without masking them.
                    if explicit_gui || code != "gui_not_running" || neg_query.is_some() {
                        return Ok(json!({
                            "available": false,
                            "code": code,
                            "mode": "unavailable",
                            "vectorIndexAvailable": mounted.is_some(),
                            "query": q_str,
                            "negativeQuery": neg_query,
                            "total": 0,
                            "returned": 0,
                            "items": [],
                            "message": message,
                            "hint": hint,
                        }));
                    }
                }
            }
        }

        // Tier 3: Graceful offline fallback (no running GUI).
        // If `negative_query` is requested, do not fabricate lexical results that ignore it.
        if neg_query.is_some() {
            return Ok(json!({
                "available": false,
                "code": "gui_not_running",
                "mode": "unavailable",
                "vectorIndexAvailable": mounted.is_some(),
                "query": q_str,
                "negativeQuery": neg_query,
                "total": 0,
                "returned": 0,
                "items": [],
                "message": "语义搜索需要运行中的 Trove.app 本地语义引擎（未找到 STATE_DIR/ingest-runtime.json）。",
                "hint": "请启动 Trove.app 并打开当前资源库，在「设置 → 智能中心」安装本地语义模型并完成索引；或使用无需 GUI 的 ocr_search / color_similar / search_items。",
            }));
        }

        let items: Vec<Value> = lexical_rows
            .into_iter()
            .filter(|r| !lib.is_rec_mcp_hidden(r) && !r.is_deleted && allowed_ids.contains(r.id.as_str()))
            .take(limit)
            .enumerate()
            .map(|(rank, rec)| {
                format_scored_brief(
                    rec,
                    (1.0 / (rrf_k + (rank as f32) + 1.0)) as f64,
                    None,
                    None,
                    Some(rank + 1),
                    None,
                )
            })
            .collect();
        return Ok(json!({
            "available": false,
            "code": "gui_not_running",
            "mode": "fts_ocr_fallback",
            "engine": "fts_ocr_fallback",
            "vectorIndexAvailable": mounted.is_some(),
            "query": q_str,
            "negativeQuery": Value::Null,
            "message": "语义搜索未检测到运行中的 Trove.app 本地语义引擎（STATE_DIR/ingest-runtime.json 缺失），已自动回退到 FTS5/OCR/Prompt 混合检索。",
            "hint": "请启动 Trove.app 并打开当前资源库，在「设置 → 智能中心」安装本地语义模型并完成索引；也可使用 ocr_search / color_similar / search_items。",
            "note": if mounted.is_some() {
                "纯文本查询已走 FTS5/OCR/Prompt/标签混合检索（如需向量精排可启动 Trove.app 语义桥接，或传 vector / similar_to_id）"
            } else {
                "当前库尚未挂载本地语义向量索引，已自动回退到 FTS5/OCR/AI Prompt/标签混合检索"
            },
            "total": items.len(),
            "returned": items.len(),
            "items": items,
        }));
    }

    Err("未找到可用的本地语义向量索引（STATE_DIR/semantic/）".into())
}

#[cfg(test)]
mod generation_tests {
    use super::current_image_index;
    use std::fs;

    #[test]
    fn only_follow_a_published_generation_name() {
        let root = std::env::temp_dir().join(format!("trove-mcp-generation-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let pointer = root.join("active-index");
        assert_eq!(current_image_index(root.clone()), root);
        fs::write(&pointer, "index-../../outside").unwrap();
        assert_eq!(current_image_index(root.clone()), root);
        let name = "index-12345678-abcd-4321-8910-000000000000";
        fs::write(&pointer, name).unwrap();
        assert_eq!(current_image_index(root.clone()), root.join(name));
        fs::remove_dir_all(root).unwrap();
    }
}
