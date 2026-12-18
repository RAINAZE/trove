//! MCP 3.0 (`2025-06-18`) capability parity, real cancellation, async `progressToken`,
//! SSE notification hub (`resources/subscribe`), `outputSchema`, and v1.0 tools:
//! - `recipe_search` (orthogonal QR null-space + multi-mode MaxSim + DPP)
//! - `cluster_graph` (SNN + deterministic weighted Leiden clustering)
//! - `asset_refs` (`asset_refs` + `appearances`, NO_MCP isolated)
//! - `asset_lineage_graph` (1..3 hop bidirectional lineage across links/refs/revisions)
//! - `trails_query` (branching `visual_trails` & `trail_steps`, NO_MCP isolated)
//! - `export_bagit` (RFC 8493 archival escape-hatch into whitelisted `roots`, Vault excluded)
//! - `proposal_{create,list,get,cancel}` & `lease_{acquire,renew,release,list}`
//! - `job_{status,cancel}` (real cancellable async background tasks with `notifications/progress`)
//! - DPP 16-tile convex-hull representative selector for `item_contact_sheet`
//! - C2PA 4-state + revisions + quality + aiEnrichment + canonicalUri enrichment for `item_get`.

use rusqlite::OptionalExtension;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use trove_core::vec_cluster::ClusterGraphConfig;
use trove_core::vec_dpp::{select_dpp_mode, DppConfig, DppMode};
use trove_core::vec_index::{
    VecIndex, VecRecipeMode, VecRecipeOptions, VecRecipeTerm, VecSearchOptions, VecSearchV2Options,
};
use trove_core::{ItemRecord, Library, QueryParams};
use trove_migrate::{export_library_to_bagit, BagItExportOptions, FileCopyMode};

use crate::privacy::check_visible_item;
use crate::roots::{resolve_export_dir_in_roots, validate_path_in_roots};
use crate::sandbox::{
    build_item_update_proposal_op, build_workflow_proposal_op, resolve_sandbox_library_id,
    AgentSandbox, ProposalOp,
};
use crate::Session;

pub const MAX_SSE_STREAMS: usize = 16;
const SSE_CHANNEL_BOUND: usize = 64;
const MAX_TRACKED_JOBS: usize = 64;

// ============================================================================
// Real Cancellation Registry & SSE Notification Hub (`resources/subscribe` + `progressToken`)
// ============================================================================

/// Process/server-wide real cancellation flags keyed by JSON-RPC `requestId` or `jobId`.
#[derive(Default, Debug)]
pub struct CancellationRegistry {
    flags: Mutex<HashMap<String, Arc<AtomicBool>>>,
}

impl CancellationRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register(&self, key: &str) -> Arc<AtomicBool> {
        let flag = Arc::new(AtomicBool::new(false));
        let mut g = self.flags.lock().unwrap_or_else(|e| e.into_inner());
        g.insert(key.to_string(), Arc::clone(&flag));
        flag
    }

    /// Mark `key` cancelled. Returns `true` if a live task/request was registered under `key`.
    pub fn cancel(&self, key: &str) -> bool {
        let g = self.flags.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(flag) = g.get(key) {
            flag.store(true, Ordering::Release);
            true
        } else {
            false
        }
    }

    pub fn is_cancelled(&self, key: &str) -> bool {
        let g = self.flags.lock().unwrap_or_else(|e| e.into_inner());
        g.get(key)
            .is_some_and(|f| f.load(Ordering::Acquire))
    }

    pub fn remove(&self, key: &str) {
        let mut g = self.flags.lock().unwrap_or_else(|e| e.into_inner());
        g.remove(key);
    }
}

struct SseSubscriber {
    session_id: Option<String>,
    tx: mpsc::SyncSender<Value>,
}

/// Thread-safe SSE push hub for `GET /mcp` Streamable HTTP clients (`notifications/progress` and
/// `notifications/resources/updated`). Bounded at `MAX_SSE_STREAMS` (16) concurrent live streams.
#[derive(Default)]
pub struct SseNotificationHub {
    subscribers: Mutex<Vec<SseSubscriber>>,
    session_subscriptions: Mutex<HashMap<String, HashSet<String>>>,
}

impl std::fmt::Debug for SseNotificationHub {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let n = self.subscribers.lock().map(|g| g.len()).unwrap_or(0);
        f.debug_struct("SseNotificationHub")
            .field("active_sse_streams", &n)
            .finish()
    }
}

impl SseNotificationHub {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn active_stream_count(&self) -> usize {
        self.subscribers
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .len()
    }

    pub fn register_stream(
        &self,
        session_id: Option<String>,
    ) -> Result<mpsc::Receiver<Value>, String> {
        let mut g = self.subscribers.lock().unwrap_or_else(|e| e.into_inner());
        if g.len() >= MAX_SSE_STREAMS {
            return Err(format!(
                "SSE 活跃流已达上限（{MAX_SSE_STREAMS}），请关闭闲置连接后重试"
            ));
        }
        let (tx, rx) = mpsc::sync_channel(SSE_CHANNEL_BOUND);
        g.push(SseSubscriber { session_id, tx });
        Ok(rx)
    }

    pub fn subscribe_resource(&self, session_id: &str, uri: &str) {
        let mut g = self
            .session_subscriptions
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        g.entry(session_id.to_string())
            .or_default()
            .insert(uri.to_string());
    }

    pub fn unsubscribe_resource(&self, session_id: &str, uri: &str) -> bool {
        let mut g = self
            .session_subscriptions
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        g.get_mut(session_id).is_some_and(|set| set.remove(uri))
    }

    pub fn remove_session(&self, session_id: &str) {
        self.session_subscriptions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(session_id);
        self.subscribers
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|s| s.session_id.as_deref() != Some(session_id));
    }

    /// Push a JSON-RPC notification to a specific session's SSE streams (or broadcast if `None`).
    pub fn push_notification(&self, session_id: Option<&str>, notification: Value) {
        let mut g = self.subscribers.lock().unwrap_or_else(|e| e.into_inner());
        g.retain(|sub| {
            let matches = match (session_id, sub.session_id.as_deref()) {
                (Some(want), Some(have)) => want == have,
                (None, _) => true,
                (Some(_), None) => true,
            };
            if !matches {
                return true;
            }
            match sub.tx.try_send(notification.clone()) {
                Ok(()) => true,
                Err(mpsc::TrySendError::Full(_)) => true,
                Err(mpsc::TrySendError::Disconnected(_)) => false,
            }
        });
    }

    /// Emit `notifications/resources/updated` to every session subscribed to `uri`.
    pub fn emit_resource_updated(&self, uri: &str) {
        let target_sessions: HashSet<String> = {
            let subs = self
                .session_subscriptions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            subs.iter()
                .filter_map(|(sid, uris)| uris.contains(uri).then(|| sid.clone()))
                .collect()
        };
        if target_sessions.is_empty() {
            return;
        }
        let msg = json!({
            "jsonrpc": "2.0",
            "method": "notifications/resources/updated",
            "params": { "uri": uri }
        });
        let mut g = self.subscribers.lock().unwrap_or_else(|e| e.into_inner());
        g.retain(|sub| {
            let should_send = sub
                .session_id
                .as_deref()
                .is_some_and(|sid| target_sessions.contains(sid));
            if !should_send {
                return true;
            }
            match sub.tx.try_send(msg.clone()) {
                Ok(()) | Err(mpsc::TrySendError::Full(_)) => true,
                Err(mpsc::TrySendError::Disconnected(_)) => false,
            }
        });
    }

    /// Emit `notifications/progress` with `progressToken` to a session.
    pub fn emit_progress(
        &self,
        session_id: Option<&str>,
        progress_token: &Value,
        progress: f64,
        total: Option<f64>,
        message: Option<&str>,
    ) -> Value {
        let mut p = Map::new();
        p.insert("progressToken".into(), progress_token.clone());
        p.insert("progress".into(), json!(progress));
        if let Some(t) = total {
            p.insert("total".into(), json!(t));
        }
        if let Some(m) = message {
            p.insert("message".into(), json!(m));
        }
        let notif = json!({
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": Value::Object(p),
        });
        self.push_notification(session_id, notif.clone());
        notif
    }
}

/// Snapshot of an asynchronous MCP 3.0 background job.
#[derive(Debug, Clone)]
pub struct AsyncJobState {
    pub job_id: String,
    pub tool: String,
    pub status: String, // "running" | "completed" | "cancelled" | "failed"
    pub progress: f64,
    pub total: f64,
    pub message: String,
    pub progress_token: Option<Value>,
    pub result: Option<Value>,
    pub error: Option<String>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

impl AsyncJobState {
    pub fn to_json(&self) -> Value {
        json!({
            "jobId": self.job_id,
            "tool": self.tool,
            "status": self.status,
            "progress": self.progress,
            "total": self.total,
            "message": self.message,
            "progressToken": self.progress_token,
            "result": self.result,
            "error": self.error,
            "createdAtMs": self.created_at_ms,
            "updatedAtMs": self.updated_at_ms,
        })
    }
}

#[derive(Default, Debug)]
pub struct AsyncJobRegistry {
    order: Mutex<VecDeque<String>>,
    jobs: Mutex<HashMap<String, AsyncJobState>>,
}

impl AsyncJobRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn insert(&self, job: AsyncJobState) {
        let mut ord = self.order.lock().unwrap_or_else(|e| e.into_inner());
        let mut map = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        while ord.len() >= MAX_TRACKED_JOBS {
            if let Some(old) = ord.pop_front() {
                map.remove(&old);
            }
        }
        ord.push_back(job.job_id.clone());
        map.insert(job.job_id.clone(), job);
    }

    pub fn update<F: FnOnce(&mut AsyncJobState)>(&self, job_id: &str, f: F) {
        let mut map = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(j) = map.get_mut(job_id) {
            f(j);
            j.updated_at_ms = crate::now_ms();
        }
    }

    pub fn get(&self, job_id: &str) -> Option<AsyncJobState> {
        self.jobs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(job_id)
            .cloned()
    }

    pub fn list(&self) -> Vec<AsyncJobState> {
        let ord = self.order.lock().unwrap_or_else(|e| e.into_inner());
        let map = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        ord.iter()
            .rev()
            .filter_map(|id| map.get(id).cloned())
            .collect()
    }
}

// ============================================================================
// Shared Helpers (Canonical URI, Read-Only VecIndex Mount, Scope Resolution)
// ============================================================================

pub fn canonical_asset_uri(
    lib: &Library,
    state_dir: &Path,
    asset_id: &str,
    sha256_hex: Option<&str>,
) -> String {
    let lib_id = resolve_sandbox_library_id(lib, state_dir);
    let mut uri = format!("trove://a/{lib_id}/{asset_id}");
    if let Some(h) = sha256_hex.map(str::trim).filter(|s| s.len() >= 16) {
        uri.push_str(&format!("?sha256={}", &h[..16]));
    }
    uri
}

pub(crate) fn load_asset_sha256_hex(lib: &Library, asset_id: &str) -> Option<String> {
    let mtx = lib.store.as_ref()?;
    let guard = mtx.lock().ok()?;
    let blob: Option<Vec<u8>> = guard
        .conn()
        .query_row(
            "SELECT content_sha256 FROM assets WHERE id = ?1",
            rusqlite::params![asset_id],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten()?;
    let bytes = blob?;
    if bytes.is_empty() {
        return None;
    }
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    Some(out)
}

pub(crate) fn try_open_rust_vec_index_readonly(lib: &Library, state_dir: &Path) -> Option<(VecIndex, PathBuf)> {
    for dir in crate::semantic::candidate_semantic_dirs(lib, state_dir) {
        if let Some(idx) = crate::semantic::try_open_vec_index_readonly(&dir) {
            if idx.stats().alive_count > 0 {
                return Some((idx, dir));
            }
        }
    }
    None
}

fn resolve_folder_filter_mcp(lib: &Library, raw: Option<&str>) -> Result<Option<String>, ()> {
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

// ============================================================================
// 1. `item_get` v1.0 Enrichment (C2PA 4-state, revisions, quality, aiEnrichment, refs, canonicalUri)
// ============================================================================

pub(crate) fn enrich_item_get_v10(
    lib: &Library,
    state_dir: &Path,
    rec: &ItemRecord,
    obj: &mut Map<String, Value>,
) {
    let lib_id = resolve_sandbox_library_id(lib, state_dir);
    let sha_hex = load_asset_sha256_hex(lib, &rec.id);
    let canonical = canonical_asset_uri(lib, state_dir, &rec.id, sha_hex.as_deref());
    obj.insert("libraryId".into(), json!(lib_id));
    obj.insert("contentSha256".into(), json!(sha_hex));
    obj.insert("canonicalUri".into(), json!(canonical));

    let Some(ref mtx) = lib.store else {
        return;
    };
    let Ok(guard) = mtx.lock() else {
        return;
    };

    // 1. C2PA 4-state trust status & hard binding
    if let Ok(c2pa) = guard.load_c2pa_for_asset(&rec.id) {
        obj.insert("c2pa".into(), c2pa);
    }

    // 2. APFS CoW revision chain summary
    if let Ok(rev_list) = guard.list_revisions(&rec.id) {
        if let Ok(val) = serde_json::to_value(&rev_list) {
            obj.insert("revisions".into(), val);
        }
    }

    // 3. Asset quality metrics (aesthetic / sharpness / blur / eyes_closed / is_utility)
    if let Ok(Some(q_val)) = guard
        .conn()
        .query_row(
            "SELECT aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms
             FROM asset_quality WHERE asset_id = ?1",
            rusqlite::params![&rec.id],
            |r| {
                Ok(json!({
                    "aestheticScore": r.get::<_, Option<f64>>(0)?,
                    "isUtility": r.get::<_, i64>(1)? != 0,
                    "blurScore": r.get::<_, Option<f64>>(2)?,
                    "eyesClosed": r.get::<_, i64>(3)? != 0,
                    "sharpScore": r.get::<_, Option<f64>>(4)?,
                    "updatedAtMs": r.get::<_, i64>(5)?,
                }))
            },
        )
        .optional()
    {
        obj.insert("quality".into(), q_val);
    }

    // 4. VLM AI enrichment (caption / style / lighting / mood / modelId)
    if let Ok(Some(en_val)) = guard
        .conn()
        .query_row(
            "SELECT caption, style, lighting, mood, model_id, updated_at_ms
             FROM asset_ai_enrichment WHERE asset_id = ?1",
            rusqlite::params![&rec.id],
            |r| {
                Ok(json!({
                    "caption": r.get::<_, String>(0)?,
                    "style": r.get::<_, String>(1)?,
                    "lighting": r.get::<_, String>(2)?,
                    "mood": r.get::<_, String>(3)?,
                    "modelId": r.get::<_, Option<String>>(4)?,
                    "updatedAtMs": r.get::<_, i64>(5)?,
                }))
            },
        )
        .optional()
    {
        obj.insert("aiEnrichment".into(), en_val);
    }

    // 5. External refs & appearances (strictly NO_MCP filtered)
    if let Ok(refs) = guard.load_asset_refs(&rec.id) {
        if !refs.is_empty() {
            if let Ok(v) = serde_json::to_value(&refs) {
                obj.insert("refs".into(), v);
            }
        }
    }
    if let Ok(app) = guard.load_asset_appearances(&rec.id) {
        if let Ok(v) = serde_json::to_value(&app) {
            obj.insert("appearances".into(), v);
        }
    }
}

// ============================================================================
// 2. DPP 16-Tile Convex Hull Selector for `item_contact_sheet`
// ============================================================================

/// Select up to `k` (`<= 16`) visually diverse convex-hull representative indices from `recs`
/// using `VecIndex` + Fast Incremental Cholesky DPP (`DppMode::McpConvexHull`), with deterministic
/// evenly-strided fallback when vectors are unavailable.
pub(crate) fn select_dpp_convex_hull_indices(
    lib: &Library,
    state_dir: &Path,
    recs: &[&ItemRecord],
    k: usize,
) -> (Vec<usize>, &'static str) {
    let target_k = k.clamp(1, 16).min(recs.len());
    if recs.len() <= target_k {
        return ((0..recs.len()).collect(), "ordered");
    }

    if let Some((vidx, _)) = try_open_rust_vec_index_readonly(lib, state_dir) {
        let mut owned_vecs: Vec<(usize, Vec<f32>, f32)> = Vec::with_capacity(recs.len());
        for (i, rec) in recs.iter().enumerate() {
            if let Some(v) = vidx.get_vector_f32(rec.item_uid) {
                let star_bonus = (rec.star.unwrap_or(0) as f32) * 0.1;
                let pick_bonus = if rec.triage == 1 { 0.3 } else { 0.0 };
                let score = 1.0 + star_bonus + pick_bonus - (i as f32) * 1e-4;
                owned_vecs.push((i, v, score));
            }
        }
        if owned_vecs.len() >= target_k {
            let slices: Vec<&[f32]> = owned_vecs.iter().map(|(_, v, _)| v.as_slice()).collect();
            let scores: Vec<f32> = owned_vecs.iter().map(|(_, _, s)| *s).collect();
            let cfg = DppConfig {
                mode: DppMode::McpConvexHull,
                k: target_k,
                beta: 1.5,
                sigma_sq: 0.5,
                antithesis_ratio: 0.3,
            };
            let picked = select_dpp_mode(&slices, &scores, &cfg);
            if !picked.is_empty() {
                let out: Vec<usize> = picked
                    .into_iter()
                    .map(|p| owned_vecs[p.index].0)
                    .collect();
                return (out, "dpp_convex_hull");
            }
        }
    }

    // Deterministic evenly-strided fallback when vector index isn't mounted
    let mut out = Vec::with_capacity(target_k);
    let step = recs.len() as f64 / target_k as f64;
    for i in 0..target_k {
        let idx = ((i as f64) * step).floor() as usize;
        let clamped = idx.min(recs.len() - 1);
        if !out.contains(&clamped) {
            out.push(clamped);
        }
    }
    (out, "strided_fallback")
}

// ============================================================================
// 3. `recipe_search` (Positive/Negative Weighted Visual Recipe + Orthogonal QR + DPP)
// ============================================================================

pub(crate) fn tool_recipe_search(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;

    let limit = args
        .get("limit")
        .and_then(Value::as_i64)
        .map(|n| (n.max(1) as usize).min(200))
        .unwrap_or(30);
    let exclude_seeds = args
        .get("exclude_seeds")
        .or_else(|| args.get("excludeSeeds"))
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let recipe_mode = VecRecipeMode::from_str_opt(
        args.get("recipe_mode")
            .or_else(|| args.get("recipeMode"))
            .and_then(Value::as_str),
    );
    let dpp_mode = DppMode::from_str_opt(
        args.get("dpp_mode")
            .or_else(|| args.get("dppMode"))
            .and_then(Value::as_str),
    );

    let mut terms: Vec<VecRecipeTerm> = Vec::new();
    let mut push_term = |id: &str, w: f32| -> Result<(), String> {
        let (_, rec) = check_visible_item(lib, id)?;
        terms.push(VecRecipeTerm {
            item_uid: rec.item_uid,
            weight: w,
        });
        Ok(())
    };

    if let Some(arr) = args.get("terms").and_then(Value::as_array) {
        for t in arr {
            let Some(id) = t.get("id").and_then(Value::as_str) else {
                continue;
            };
            let w = t.get("weight").and_then(Value::as_f64).unwrap_or(1.0) as f32;
            push_term(id, w)?;
        }
    }
    for key in ["positive_ids", "positiveIds"] {
        if let Some(arr) = args.get(key).and_then(Value::as_array) {
            for v in arr {
                if let Some(id) = v.as_str() {
                    push_term(id, 1.0)?;
                }
            }
        }
    }
    for key in ["negative_ids", "negativeIds"] {
        if let Some(arr) = args.get(key).and_then(Value::as_array) {
            for v in arr {
                if let Some(id) = v.as_str() {
                    push_term(id, -1.0)?;
                }
            }
        }
    }

    if terms.is_empty() {
        return Err("recipe_search 至少需要提供 positive_ids / negative_ids 或 terms".into());
    }

    let raw_folder = args.get("folder").and_then(Value::as_str);
    let folder = match resolve_folder_filter_mcp(lib, raw_folder) {
        Ok(f) => f,
        Err(()) => {
            return Ok(json!({
                "mode": "recipe",
                "recipeMode": if recipe_mode == VecRecipeMode::Orthogonal { "orthogonal" } else { "linear" },
                "modeCount": 0,
                "total": 0,
                "returned": 0,
                "items": [],
            }));
        }
    };
    let tag = args.get("tag").and_then(Value::as_str);
    let ext = args.get("ext").and_then(Value::as_str);

    let (scope_rows, _) = lib.query(&QueryParams {
        folder: folder.as_deref(),
        tag,
        ext,
        include_deleted: false,
        mcp_context: true,
        ..Default::default()
    });
    let mut allowed_uids = HashSet::with_capacity(scope_rows.len());
    let mut uid_to_idx = HashMap::with_capacity(scope_rows.len());
    for rec in &scope_rows {
        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
            continue;
        }
        allowed_uids.insert(rec.item_uid);
        if let Some(&idx) = lib.id_to_idx.get(&rec.id) {
            uid_to_idx.insert(rec.item_uid, idx);
        }
    }

    let Some((vidx, _)) = try_open_rust_vec_index_readonly(lib, &state_dir) else {
        return Err("recipe_search 需要已构建的本地 VecIndex 语义向量索引（STATE_DIR/semantic/）".into());
    };

    let v2_opts = VecSearchV2Options {
        base: VecSearchOptions {
            top_k: limit,
            coarse_k: (limit * 8).clamp(128, 4096),
            scope_uids: Some(&allowed_uids),
            fts_ranked: None,
            rrf_k: 60.0,
            vec_weight: 1.0,
            fts_weight: 0.0,
        },
        dpp: dpp_mode.map(|m| DppConfig {
            mode: m,
            k: limit,
            ..Default::default()
        }),
        ..Default::default()
    };
    let ropts = VecRecipeOptions {
        mode: recipe_mode,
        ..Default::default()
    };
    let res = vidx.recipe_search_v2(&terms, None, 0.0, exclude_seeds, &ropts, &v2_opts)?;
    let mut items = Vec::with_capacity(res.hits.len());
    for h in res.hits {
        let Some(&idx) = uid_to_idx.get(&h.item_uid) else {
            continue;
        };
        let rec = &lib.records[idx];
        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
            continue;
        }
        let mut brief = rec.brief_value();
        if let Some(o) = brief.as_object_mut() {
            o.insert("score".into(), json!(h.score));
            if let Some(c) = h.cosine {
                o.insert("cosine".into(), json!(c));
            }
            if let Some(ref role) = h.dpp_role {
                o.insert("dppRole".into(), json!(role));
            }
        }
        items.push(brief);
    }

    Ok(json!({
        "mode": "recipe",
        "recipeMode": if recipe_mode == VecRecipeMode::Orthogonal { "orthogonal" } else { "linear" },
        "dppMode": dpp_mode.map(|m| format!("{m:?}").to_ascii_lowercase()),
        "modeCount": res.mode_count,
        "missingSeedCount": res.missing_uids.len(),
        "total": items.len(),
        "returned": items.len(),
        "items": items,
    }))
}

// ============================================================================
// 4. `cluster_graph` (SNN + Deterministic Weighted Leiden Clustering)
// ============================================================================

pub(crate) fn tool_cluster_graph(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;

    let raw_folder = args.get("folder").and_then(Value::as_str);
    let folder = match resolve_folder_filter_mcp(lib, raw_folder) {
        Ok(f) => f,
        Err(()) => {
            return Ok(json!({
                "clusterCount": 0,
                "unclusteredCount": 0,
                "clusters": [],
                "unclusteredIds": [],
            }));
        }
    };
    let tag = args.get("tag").and_then(Value::as_str);
    let ext = args.get("ext").and_then(Value::as_str);

    let mut uids = Vec::new();
    let mut uid_to_id: HashMap<u64, String> = HashMap::new();
    if let Some(arr) = args.get("ids").and_then(Value::as_array) {
        for v in arr {
            if let Some(id) = v.as_str() {
                let (_, rec) = check_visible_item(lib, id)?;
                uids.push(rec.item_uid);
                uid_to_id.insert(rec.item_uid, rec.id.clone());
            }
        }
    } else {
        let (rows, _) = lib.query(&QueryParams {
            folder: folder.as_deref(),
            tag,
            ext,
            include_deleted: false,
            mcp_context: true,
            ..Default::default()
        });
        for rec in rows {
            if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                continue;
            }
            uids.push(rec.item_uid);
            uid_to_id.insert(rec.item_uid, rec.id.clone());
        }
    }

    let Some((vidx, _)) = try_open_rust_vec_index_readonly(lib, &state_dir) else {
        return Err("cluster_graph 需要已构建的本地 VecIndex 语义向量索引（STATE_DIR/semantic/）".into());
    };

    let cfg = ClusterGraphConfig {
        knn_k: args
            .get("knn_k")
            .or_else(|| args.get("knnK"))
            .and_then(Value::as_u64)
            .map(|v| (v as usize).clamp(2, 64))
            .unwrap_or(16),
        min_cosine: args
            .get("min_cosine")
            .or_else(|| args.get("minCosine"))
            .and_then(Value::as_f64)
            .map(|v| (v as f32).clamp(0.0, 0.99))
            .unwrap_or(0.55),
        resolution: args
            .get("resolution")
            .and_then(Value::as_f64)
            .map(|v| v.clamp(0.1, 10.0))
            .unwrap_or(1.0),
        max_clusters: args
            .get("max_clusters")
            .or_else(|| args.get("maxClusters"))
            .and_then(Value::as_u64)
            .map(|v| (v as usize).clamp(1, 512))
            .unwrap_or(64),
        min_cluster_size: args
            .get("min_cluster_size")
            .or_else(|| args.get("minClusterSize"))
            .and_then(Value::as_u64)
            .map(|v| (v as usize).clamp(2, 100))
            .unwrap_or(2),
        use_snn: args
            .get("use_snn")
            .or_else(|| args.get("useSnn"))
            .and_then(Value::as_bool)
            .unwrap_or(true),
    };

    let res = vidx.cluster_graph(&uids, &cfg);
    let clusters_json: Vec<Value> = res
        .clusters
        .iter()
        .enumerate()
        .map(|(i, cl)| {
            let member_ids: Vec<String> = cl
                .uids
                .iter()
                .filter_map(|u| uid_to_id.get(u).cloned())
                .collect();
            let centroid_id = uid_to_id.get(&cl.centroid_uid).cloned();
            json!({
                "clusterId": i + 1,
                "size": member_ids.len(),
                "centroidId": centroid_id,
                "avgScore": cl.avg_score,
                "itemIds": member_ids,
            })
        })
        .collect();
    let unclustered_ids: Vec<String> = res
        .unclustered_uids
        .iter()
        .filter_map(|u| uid_to_id.get(u).cloned())
        .collect();

    Ok(json!({
        "clusterCount": clusters_json.len(),
        "unclusteredCount": unclustered_ids.len(),
        "clusters": clusters_json,
        "unclusteredIds": unclustered_ids,
    }))
}

// ============================================================================
// 5. `asset_refs`, `asset_lineage_graph`, `trails_query` (Schema v4 Graph Parity)
// ============================================================================

pub(crate) fn tool_asset_refs(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let id_opt = args
        .get("id")
        .or_else(|| args.get("asset_id"))
        .or_else(|| args.get("assetId"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let uri_opt = args
        .get("target_uri")
        .or_else(|| args.get("targetUri"))
        .or_else(|| args.get("uri"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let Some(ref mtx) = lib.store else {
        return Err("asset_refs 仅支持原生 .trovelib / 原位库".into());
    };

    if let Some(iid) = id_opt {
        let (_, rec) = check_visible_item(lib, iid)?;
        let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let refs = guard.load_asset_refs(&rec.id).map_err(|e| e.to_string())?;
        let app = guard
            .load_asset_appearances(&rec.id)
            .map_err(|e| e.to_string())?;
        let sha_hex = load_asset_sha256_hex(lib, &rec.id);
        let canonical = canonical_asset_uri(lib, &state_dir, &rec.id, sha_hex.as_deref());
        return Ok(json!({
            "id": rec.id,
            "name": rec.name,
            "canonicalUri": canonical,
            "refCount": refs.len(),
            "refs": refs,
            "appearances": app,
        }));
    }

    if let Some(uri) = uri_opt {
        let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let raw_refs = guard
            .load_asset_refs_by_uri(uri)
            .map_err(|e| e.to_string())?;
        // Filter strictly to MCP-visible assets!
        let safe_refs: Vec<_> = raw_refs
            .into_iter()
            .filter(|r| {
                lib.id_to_idx
                    .get(&r.asset_id)
                    .is_some_and(|&i| !lib.is_rec_mcp_hidden(&lib.records[i]))
            })
            .collect();
        return Ok(json!({
            "targetUri": uri,
            "refCount": safe_refs.len(),
            "refs": safe_refs,
        }));
    }

    Err("asset_refs 需要提供 id 或 target_uri".into())
}

pub(crate) fn tool_asset_lineage_graph(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let seed_id = args
        .get("id")
        .or_else(|| args.get("asset_id"))
        .or_else(|| args.get("assetId"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let max_depth = args
        .get("depth")
        .and_then(Value::as_u64)
        .map(|d| (d as usize).clamp(1, 3))
        .unwrap_or(2);

    let (_, seed_rec) = check_visible_item(lib, seed_id)?;
    let is_vis = |id: &str| {
        lib.id_to_idx
            .get(id)
            .is_some_and(|&i| !lib.is_rec_mcp_hidden(&lib.records[i]))
    };

    let mut visited: HashSet<String> = HashSet::new();
    let mut queue: VecDeque<(String, usize)> = VecDeque::new();
    let mut nodes: Vec<Value> = Vec::new();
    let mut edges: Vec<Value> = Vec::new();
    let mut edge_seen: HashSet<(String, String, String)> = HashSet::new();

    visited.insert(seed_rec.id.clone());
    queue.push_back((seed_rec.id.clone(), 0));

    let store_mtx = lib.store.as_ref();
    while let Some((cur_id, depth)) = queue.pop_front() {
        let Some(&idx) = lib.id_to_idx.get(&cur_id) else {
            continue;
        };
        let rec = &lib.records[idx];
        if lib.is_rec_mcp_hidden(rec) {
            continue;
        }
        let sha_hex = load_asset_sha256_hex(lib, &rec.id);
        let canonical = canonical_asset_uri(lib, &state_dir, &rec.id, sha_hex.as_deref());

        let mut rev_count = 0usize;
        let mut ext_refs: Vec<Value> = Vec::new();
        if let Some(mtx) = store_mtx {
            if let Ok(guard) = mtx.lock() {
                if let Ok(revs) = guard.list_revisions(&rec.id) {
                    rev_count = revs.revisions.len();
                }
                if let Ok(refs) = guard.load_asset_refs(&rec.id) {
                    for r in refs {
                        ext_refs.push(json!({
                            "id": r.id,
                            "refKind": r.ref_kind,
                            "targetUri": r.target_uri,
                            "title": r.title,
                        }));
                    }
                }
                if depth < max_depth {
                    if let Ok(links) = guard.load_asset_links(&rec.id) {
                        for lk in links {
                            if !is_vis(&lk.src_asset_id) || !is_vis(&lk.dst_asset_id) {
                                continue;
                            }
                            let key = (
                                lk.src_asset_id.clone(),
                                lk.dst_asset_id.clone(),
                                lk.link_kind.clone(),
                            );
                            if edge_seen.insert(key) {
                                edges.push(json!({
                                    "from": lk.src_asset_id,
                                    "to": lk.dst_asset_id,
                                    "kind": lk.link_kind,
                                    "createdAtMs": lk.created_at_ms,
                                }));
                            }
                            let neighbor = if lk.src_asset_id == cur_id {
                                lk.dst_asset_id
                            } else {
                                lk.src_asset_id
                            };
                            if visited.len() < 128 && visited.insert(neighbor.clone()) {
                                queue.push_back((neighbor, depth + 1));
                            }
                        }
                    }
                }
            }
        }
        nodes.push(json!({
            "id": rec.id,
            "name": rec.name,
            "ext": rec.ext.as_str(),
            "depth": depth,
            "canonicalUri": canonical,
            "revisionCount": rev_count,
            "externalRefs": ext_refs,
        }));
    }

    Ok(json!({
        "seedId": seed_rec.id,
        "depth": max_depth,
        "nodeCount": nodes.len(),
        "edgeCount": edges.len(),
        "nodes": nodes,
        "edges": edges,
    }))
}

pub(crate) fn tool_trails_query(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let lib = sess.lib_mut()?;
    let Some(ref mtx) = lib.store else {
        return Err("trails_query 仅支持原生 .trovelib / 原位库".into());
    };
    let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
    let trail_id_opt = args
        .get("trail_id")
        .or_else(|| args.get("trailId"))
        .or_else(|| args.get("id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if let Some(tid) = trail_id_opt {
        let mut detail = guard
            .load_visual_trail_detail(tid)
            .map_err(|e| e.to_string())?;
        // Strip any steps/tree nodes referencing NO_MCP / Private Vault assets!
        let step_visible = |asset_id: Option<&str>| -> bool {
            match asset_id {
                Some(aid) if !aid.is_empty() => lib
                    .id_to_idx
                    .get(aid)
                    .is_some_and(|&i| !lib.is_rec_mcp_hidden(&lib.records[i])),
                _ => true,
            }
        };
        detail
            .steps
            .retain(|st| step_visible(st.asset_id.as_deref()));
        fn prune_tree(
            nodes: &mut Vec<trove_store::TrailStepTreeNode>,
            step_visible: &dyn Fn(Option<&str>) -> bool,
        ) {
            nodes.retain_mut(|n| {
                if !step_visible(n.step.asset_id.as_deref()) {
                    return false;
                }
                prune_tree(&mut n.children, step_visible);
                true
            });
        }
        prune_tree(&mut detail.tree, &step_visible);
        return serde_json::to_value(detail).map_err(|e| e.to_string());
    }

    let summaries = guard
        .load_visual_trail_summaries()
        .map_err(|e| e.to_string())?;
    Ok(json!({
        "count": summaries.len(),
        "trails": summaries,
    }))
}

// ============================================================================
// 6. `export_bagit` (RFC 8493 Archival Escape-Hatch into Whitelisted Roots)
// ============================================================================

pub(crate) fn tool_export_bagit(
    sess: &mut Session,
    args: &Map<String, Value>,
    cancel_flag: Option<&Arc<AtomicBool>>,
    progress_token: Option<&Value>,
) -> Result<Value, String> {
    crate::tools_write::ensure_write_enabled(sess)?;
    if cancel_flag.is_some_and(|f| f.load(Ordering::Acquire)) {
        return Err("export_bagit 已取消（cancelled）".into());
    }
    let dry_run = args.get("dry_run").and_then(Value::as_bool).unwrap_or(true);
    let out_dir_opt = args
        .get("out_dir")
        .or_else(|| args.get("outDir"))
        .and_then(Value::as_str);
    let root_opt = args.get("root").and_then(Value::as_str);
    let sub_dir_opt = args
        .get("sub_dir")
        .or_else(|| args.get("subDir"))
        .and_then(Value::as_str);
    let file_mode = args
        .get("file_mode")
        .or_else(|| args.get("fileMode"))
        .and_then(Value::as_str)
        .and_then(FileCopyMode::parse)
        .unwrap_or(FileCopyMode::CloneFile);
    let include_revisions = args
        .get("include_revisions")
        .or_else(|| args.get("includeRevisions"))
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let source_org = args
        .get("source_organization")
        .or_else(|| args.get("sourceOrganization"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let allowed_roots = sess.effective_allowed_roots();
    let state_dir = sess.effective_state_dir();
    let lib_path = sess.path.clone();

    let (resolved_out_dir, matched_root) = resolve_export_dir_in_roots(
        out_dir_opt,
        root_opt,
        sub_dir_opt,
        &allowed_roots,
        &lib_path,
        &state_dir,
    )?;

    if let Some(pt) = progress_token {
        sess.emit_progress(pt, 0.1, Some(1.0), Some("Validating BagIt export destination"));
    }

    if !dry_run {
        if let Some(parent) = resolved_out_dir.parent() {
            if !parent.exists() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("无法创建目标 BagIt 父目录：{e}"))?;
            }
            let _ = validate_path_in_roots(parent, &allowed_roots, &lib_path, &state_dir)?;
        }
        let _ = validate_path_in_roots(&resolved_out_dir, &allowed_roots, &lib_path, &state_dir)?;
    }

    if cancel_flag.is_some_and(|f| f.load(Ordering::Acquire)) {
        return Err("export_bagit 已取消（cancelled）".into());
    }

    // Security invariant: MCP NEVER exports Private Vault assets (`include_vault: false` hard-coded).
    let opts = BagItExportOptions {
        file_mode,
        include_vault: false,
        include_deleted: false,
        include_revisions,
        source_organization: source_org,
        dry_run,
    };
    let report = export_library_to_bagit(&lib_path, &resolved_out_dir, opts, Some(&state_dir))
        .map_err(|e| format!("export_bagit 失败：{e}"))?;

    if let Some(pt) = progress_token {
        sess.emit_progress(pt, 1.0, Some(1.0), Some("BagIt export complete"));
    }

    let mut val = serde_json::to_value(&report).map_err(|e| e.to_string())?;
    if let Some(obj) = val.as_object_mut() {
        obj.insert("action".into(), json!("export_bagit"));
        obj.insert("dry_run".into(), json!(dry_run));
        obj.insert("matchedRoot".into(), json!(matched_root.to_string_lossy()));
        obj.insert("vaultExcluded".into(), json!(true));
    }
    Ok(val)
}

// ============================================================================
// 7. Agent Proposal Queue & 120s Human-Priority Lease Tools
// ============================================================================

pub(crate) fn tool_proposal_create(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let agent_label = args
        .get("agent_label")
        .or_else(|| args.get("agentLabel"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| sess.agent_label.clone());
    let summary = args.get("summary").and_then(Value::as_str).unwrap_or("");
    let rationale = args.get("rationale").and_then(Value::as_str).unwrap_or("");
    let raw_ops = args
        .get("ops")
        .and_then(Value::as_array)
        .ok_or_else(|| "proposal_create 需要非空 ops 数组".to_string())?;
    if raw_ops.is_empty() {
        return Err("proposal_create：ops 不能为空".into());
    }

    let (lib_id, base_rev, ops) = {
        let base_rev = sess.current_rev()?;
        let lib = sess.lib_mut()?;
        let lib_id = resolve_sandbox_library_id(lib, &state_dir);
        let mut built: Vec<ProposalOp> = Vec::with_capacity(raw_ops.len());
        for (idx, raw) in raw_ops.iter().enumerate() {
            let Some(obj) = raw.as_object() else {
                return Err(format!("ops[{idx}] 必须是 JSON 对象"));
            };
            let kind = obj
                .get("kind")
                .or_else(|| obj.get("op"))
                .and_then(Value::as_str)
                .unwrap_or("item_update");
            let params_obj = obj
                .get("params")
                .and_then(Value::as_object)
                .unwrap_or(obj);
            let op = match kind {
                "item_update" | "item_batch_update" | "item.update" | "item.batch_update" => {
                    build_item_update_proposal_op(lib, idx, params_obj)?
                }
                other => build_workflow_proposal_op(lib, idx, other, params_obj)?,
            };
            built.push(op);
        }
        (lib_id, base_rev, built)
    };

    if let Some(ref cap) = sess.capability {
        let total_items: usize = ops.iter().map(|o| o.asset_ids.len()).sum();
        let max_tx = cap.effective_max_items_per_tx();
        if total_items > max_tx {
            return Err(format!(
                "OCap 限制：单次提案涉及 {total_items} 条资产，超过 maxItemsPerTx={max_tx}"
            ));
        }
    }

    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let cap_jti = sess
        .capability
        .as_ref()
        .map(|c| c.jti.as_str())
        .unwrap_or("");
    let prop = sandbox.create_proposal(
        &agent_label,
        &sess.session_id,
        cap_jti,
        summary,
        rationale,
        base_rev,
        ops,
    )?;

    sess.notify_resource_updated("trove://proposals");
    Ok(json!({
        "proposed": true,
        "writeMode": sess.write_mode.as_str(),
        "proposalId": prop.id,
        "status": prop.status,
        "affectedCount": prop.affected_asset_ids.len(),
        "proposal": prop,
    }))
}

pub(crate) fn tool_proposal_list(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let status = args.get("status").and_then(Value::as_str);
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .map(|n| (n as usize).clamp(1, 200))
        .unwrap_or(50);
    let proposals = sandbox.list_proposals(status, limit)?;
    let pending = sandbox.pending_count()?;
    Ok(json!({
        "libraryId": lib_id,
        "pendingCount": pending,
        "returned": proposals.len(),
        "proposals": proposals,
    }))
}

pub(crate) fn tool_proposal_get(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let pid = args
        .get("proposal_id")
        .or_else(|| args.get("proposalId"))
        .or_else(|| args.get("id"))
        .and_then(Value::as_str)
        .ok_or_else(|| "proposal_get 缺少 proposal_id".to_string())?;
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let prop = sandbox
        .get_proposal(pid)?
        .ok_or_else(|| format!("提案不存在：{pid}"))?;
    Ok(serde_json::to_value(prop).map_err(|e| e.to_string())?)
}

pub(crate) fn tool_proposal_cancel(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let pid = args
        .get("proposal_id")
        .or_else(|| args.get("proposalId"))
        .or_else(|| args.get("id"))
        .and_then(Value::as_str)
        .ok_or_else(|| "proposal_cancel 缺少 proposal_id".to_string())?;
    let reason = args.get("reason").and_then(Value::as_str);
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let prop = sandbox.cancel_proposal(pid, reason)?;
    sess.notify_resource_updated("trove://proposals");
    Ok(json!({
        "cancelled": true,
        "proposalId": prop.id,
        "status": prop.status,
    }))
}

pub(crate) fn tool_lease_acquire(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let resource_key = args
        .get("resource_key")
        .or_else(|| args.get("resourceKey"))
        .and_then(Value::as_str)
        .ok_or_else(|| "lease_acquire 缺少 resource_key（如 folder:<id> 或 moodboard:<id>）".to_string())?;
    let reason = args.get("reason").and_then(Value::as_str).unwrap_or("");
    let ttl_ms = args
        .get("ttl_seconds")
        .or_else(|| args.get("ttlSeconds"))
        .and_then(Value::as_i64)
        .map(|s| s.saturating_mul(1000));
    let state_dir = sess.effective_state_dir();
    let holder = if sess.session_id.is_empty() {
        "stdio".to_string()
    } else {
        sess.session_id.clone()
    };
    let agent_label = sess.agent_label.clone();
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let lease = sandbox.acquire_lease(resource_key, &holder, &agent_label, reason, ttl_ms)?;
    Ok(json!({
        "acquired": true,
        "lease": lease,
    }))
}

pub(crate) fn tool_lease_renew(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let resource_key = args
        .get("resource_key")
        .or_else(|| args.get("resourceKey"))
        .and_then(Value::as_str)
        .ok_or_else(|| "lease_renew 缺少 resource_key".to_string())?;
    let ttl_ms = args
        .get("ttl_seconds")
        .or_else(|| args.get("ttlSeconds"))
        .and_then(Value::as_i64)
        .map(|s| s.saturating_mul(1000));
    let state_dir = sess.effective_state_dir();
    let holder = if sess.session_id.is_empty() {
        "stdio".to_string()
    } else {
        sess.session_id.clone()
    };
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let lease = sandbox.renew_lease(resource_key, &holder, ttl_ms)?;
    Ok(json!({
        "renewed": true,
        "lease": lease,
    }))
}

pub(crate) fn tool_lease_release(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let resource_key = args
        .get("resource_key")
        .or_else(|| args.get("resourceKey"))
        .and_then(Value::as_str)
        .ok_or_else(|| "lease_release 缺少 resource_key".to_string())?;
    let state_dir = sess.effective_state_dir();
    let holder = if sess.session_id.is_empty() {
        "stdio".to_string()
    } else {
        sess.session_id.clone()
    };
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let released = sandbox.release_lease(resource_key, &holder)?;
    Ok(json!({
        "released": released,
        "resourceKey": resource_key,
    }))
}

pub(crate) fn tool_lease_list(sess: &mut Session) -> Result<Value, String> {
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let lib_id = resolve_sandbox_library_id(lib, &state_dir);
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let leases = sandbox.list_active_leases()?;
    Ok(json!({
        "libraryId": lib_id,
        "count": leases.len(),
        "leases": leases,
    }))
}

pub(crate) fn tool_job_status(
    sess: &Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    if let Some(jid) = args
        .get("job_id")
        .or_else(|| args.get("jobId"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let job = sess
            .jobs
            .get(jid)
            .ok_or_else(|| format!("异步任务不存在：{jid}"))?;
        return Ok(job.to_json());
    }
    let list: Vec<Value> = sess.jobs.list().into_iter().map(|j| j.to_json()).collect();
    Ok(json!({ "count": list.len(), "jobs": list }))
}

pub(crate) fn tool_job_cancel(
    sess: &Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let jid = args
        .get("job_id")
        .or_else(|| args.get("jobId"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "job_cancel 缺少 job_id".to_string())?;
    let cancelled = sess.cancel_registry.cancel(jid);
    if cancelled {
        sess.jobs.update(jid, |j| {
            if j.status == "running" {
                j.status = "cancelled".to_string();
                j.message = "cancelled by client".to_string();
            }
        });
    }
    Ok(json!({
        "jobId": jid,
        "cancelled": cancelled,
    }))
}

// ============================================================================
// 8. MCP 3.0 `outputSchema` Catalog
// ============================================================================

/// Compact JSON Schema (`outputSchema`, MCP `2025-06-18`) for core, curate & v1.0 tools.
pub(crate) fn output_schema_for_tool(name: &str) -> Option<Value> {
    let schema = match name {
        "library_info" => json!({
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "path": {"type": "string"},
                "itemCount": {"type": "integer"},
                "aliveCount": {"type": "integer"},
                "rev": {"type": "integer"}
            },
            "required": ["name", "aliveCount", "rev"]
        }),
        "search_items" | "semantic_search" | "recipe_search" => json!({
            "type": "object",
            "properties": {
                "total": {"type": "integer"},
                "returned": {"type": "integer"},
                "items": {"type": "array"}
            },
            "required": ["total", "returned", "items"]
        }),
        "item_get" => json!({
            "type": "object",
            "properties": {
                "id": {"type": "string"},
                "name": {"type": "string"},
                "canonicalUri": {"type": "string"},
                "c2pa": {"type": "object"},
                "revisions": {"type": "object"}
            },
            "required": ["id", "name"]
        }),
        "item_contact_sheet" => json!({
            "type": "object",
            "properties": {
                "count": {"type": "integer"},
                "columns": {"type": "integer"},
                "rows": {"type": "integer"},
                "selectionMode": {"type": "string"},
                "mapping": {"type": "array"}
            },
            "required": ["count", "mapping"]
        }),
        "cluster_graph" => json!({
            "type": "object",
            "properties": {
                "clusterCount": {"type": "integer"},
                "unclusteredCount": {"type": "integer"},
                "clusters": {"type": "array"}
            },
            "required": ["clusterCount", "clusters"]
        }),
        "asset_refs" => json!({
            "type": "object",
            "properties": {
                "refCount": {"type": "integer"},
                "refs": {"type": "array"}
            },
            "required": ["refCount", "refs"]
        }),
        "asset_lineage_graph" => json!({
            "type": "object",
            "properties": {
                "seedId": {"type": "string"},
                "nodeCount": {"type": "integer"},
                "edgeCount": {"type": "integer"},
                "nodes": {"type": "array"},
                "edges": {"type": "array"}
            },
            "required": ["seedId", "nodes", "edges"]
        }),
        "trails_query" => json!({
            "type": "object",
            "properties": {
                "trails": {"type": "array"},
                "steps": {"type": "array"}
            }
        }),
        "proposal_create" | "proposal_list" | "proposal_cancel" => json!({
            "type": "object",
            "properties": {
                "proposalId": {"type": "string"},
                "status": {"type": "string"},
                "pendingCount": {"type": "integer"},
                "proposals": {"type": "array"}
            }
        }),
        "lease_acquire" | "lease_renew" | "lease_release" | "lease_list" => json!({
            "type": "object",
            "properties": {
                "acquired": {"type": "boolean"},
                "renewed": {"type": "boolean"},
                "released": {"type": "boolean"},
                "leases": {"type": "array"}
            }
        }),
        "export_to_root" | "export_bagit" => json!({
            "type": "object",
            "properties": {
                "action": {"type": "string"},
                "dry_run": {"type": "boolean"},
                "matchedRoot": {"type": "string"}
            },
            "required": ["action", "dry_run"]
        }),
        "list_folders" | "list_tags" | "list_libraries" | "stats" | "library_health_check" => json!({
            "type": "object"
        }),
        _ => return None,
    };
    Some(schema)
}
