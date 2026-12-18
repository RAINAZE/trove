//! Lightweight embedded loopback HTTP ingestion server for `TroveNative.app`.
//!
//! Security & anti-starvation invariants:
//! - Binds strictly to `127.0.0.1` (preferred port e.g. 8770, fallback span e.g. 8771..=8779;
//!   port `0` binds an ephemeral loopback port for isolated tests).
//! - Fixed 8-thread worker pool + `POST /api/collect` concurrency semaphore (`max = 2`, `429`
//!   when saturated) so read endpoints remain `<2ms`.
//! - Every response forces `Connection: close` and emits ZERO CORS headers.
//! - Per-connection `read_timeout(5s)`, request header cap `<= 16 KiB` (`431`), body cap
//!   `<= 4 MiB` (`<= 6 MiB` `/api/collect/asset`, `<= 24 MiB` HTTP / `16 MiB` raw `/api/collect/upload`)
//!   (`413`), rejects `Transfer-Encoding: chunked`, enforces HTTP/1.1 `Host` loopback whitelist (`403`),
//!   enforces `Origin` / `Sec-Fetch-Site` (`403`), optional constant-time `X-Trove-Token` (`401`).
//! - Exposes ONLY 9 endpoints: `GET /api/{health,library,folders,tags}` and
//!   `POST /api/{collect,collect/check,collect/upload,collect/asset,ai/semantic-search}`
//!   (never `/api/stats`, `/api/shutdown`, or `/file/*`).
//! - Writes a lightweight `STATE_DIR/ingest-runtime.json` discovery file (`0600`) while running
//!   and removes it cleanly on stop / drop so `TroveNative --mcp` can auto-discover the live GUI.
//! - Outer `catch_unwind` isolates every worker and accept iteration.

use base64::Engine as _;
use rand::rngs::OsRng;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::borrow::Cow;
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex, RwLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use trove_core::net_guard::{
    ct_eq, loopback_host_allowed, origin_sec_fetch_allowed, percent_decode, OriginPolicy,
};

use crate::collect::CollectRequest;
use crate::uds_bus::UdsPairingControl;

pub const HTTP_WORKER_THREADS: usize = 8;
pub const MAX_CONCURRENT_COLLECT: usize = 2;
pub const MAX_CONCURRENT_SEMANTIC: usize = 4;
pub const PIN_PAIRING_TTL_SECS: u64 = 120;
pub const MAX_PIN_PAIRING_ATTEMPTS: u32 = 5;
pub const MAX_HEADER_BYTES: usize = 16 * 1024;
pub const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_UPLOAD_RAW_BYTES: usize = 16 * 1024 * 1024;
/// Maximum UTF-8 byte length for collected text/code/prompt snippets (`512 KiB`).
pub const MAX_COLLECT_SNIPPET_BYTES: usize = 512 * 1024;
/// Maximum decoded cover/preview screenshot size (`4 MiB`, matching browser extension Retina cap).
pub const MAX_COLLECT_COVER_BYTES: usize = 4 * 1024 * 1024;
/// HTTP JSON body cap for `POST /api/collect/asset` (`6 MiB` = 4 MiB raw preview in Base64 ~5.33 MiB + up to 512 KiB snippet & metadata).
pub const MAX_COLLECT_ASSET_HTTP_BODY_BYTES: usize = 6 * 1024 * 1024;
/// Base64 JSON wrapper for up to 16 MiB raw media (`16 * 4 / 3 ≈ 21.3 MiB` + metadata overhead).
pub const MAX_UPLOAD_HTTP_BODY_BYTES: usize = 24 * 1024 * 1024;
pub const READ_TIMEOUT_SECS: u64 = 5;
pub const WRITE_TIMEOUT_SECS: u64 = 10;
pub const INGEST_RUNTIME_FILENAME: &str = "ingest-runtime.json";
const CHANNEL_BOUND: usize = 64;

/// Request payload for `POST /api/ai/semantic-search`.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SemanticSearchRequest {
    pub query: String,
    #[serde(default, alias = "negative_query")]
    pub negative_query: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
}

/// Request payload for `POST /api/v1/similar` (browser reverse visual / dedup lookup).
#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SimilarSearchRequest {
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub query: Option<String>,
    #[serde(default)]
    pub sha256: Option<String>,
    #[serde(default, alias = "item_id")]
    pub item_id: Option<String>,
    #[serde(default, alias = "image_base64", alias = "dataUrl", alias = "data_url")]
    pub image_base64: Option<String>,
    #[serde(default)]
    pub colors: Vec<String>,
    #[serde(default, alias = "top_k")]
    pub top_k: Option<usize>,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub threshold: Option<u32>,
}

impl SimilarSearchRequest {
    pub fn effective_limit(&self) -> usize {
        self.top_k.or(self.limit).unwrap_or(12).clamp(1, 50)
    }

    pub fn effective_query(&self) -> Option<&str> {
        self.query
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                self.title
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
    }

    pub fn has_any_signal(&self) -> bool {
        self.url.as_deref().is_some_and(|s| !s.trim().is_empty())
            || self.sha256.as_deref().is_some_and(|s| !s.trim().is_empty())
            || self.item_id.as_deref().is_some_and(|s| !s.trim().is_empty())
            || self
                .image_base64
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
            || self.effective_query().is_some()
            || !self.colors.is_empty()
    }
}

/// Active 6-digit one-time pairing PIN metadata (ONLY exposed to local GUI / C-ABI / UDS, never HTTP).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PairingPinInfo {
    pub pin: String,
    pub expires_at_ms: i64,
    pub ttl_seconds: u64,
}

/// Non-sensitive pairing status safe to expose over HTTP `GET /api/pair/status`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PairingPinStatus {
    pub active: bool,
    pub expires_at_ms: Option<i64>,
    pub attempts_remaining: u32,
}

#[derive(Debug, Clone)]
struct ActivePairingPin {
    pin: String,
    expires_at: Instant,
    expires_at_ms: i64,
    failed_attempts: u32,
}

fn generate_6_digit_pin() -> String {
    let mut buf = [0u8; 4];
    OsRng.fill_bytes(&mut buf);
    let val = u32::from_le_bytes(buf) % 1_000_000;
    format!("{val:06}")
}

fn generate_random_hex_token() -> String {
    let mut buf = [0u8; 24];
    OsRng.fill_bytes(&mut buf);
    let mut out = String::with_capacity(48);
    for b in buf {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// Lightweight discovery record written to `STATE_DIR/ingest-runtime.json` while the loopback
/// HTTP server is alive so `TroveNative --mcp` can locate the running GUI port and optional token.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IngestRuntimeDiscovery {
    pub pid: u32,
    pub host: String,
    pub port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub socket_path: Option<String>,
    pub library_path: Option<String>,
    pub auth_required: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    pub updated_at_ms: i64,
}

pub fn runtime_discovery_path(state_dir: &Path) -> PathBuf {
    state_dir.join(INGEST_RUNTIME_FILENAME)
}

fn now_epoch_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Atomically write `STATE_DIR/ingest-runtime.json` with restrictive `0600` POSIX permissions.
pub fn write_runtime_discovery(
    state_dir: &Path,
    info: &IngestRuntimeDiscovery,
) -> Result<PathBuf, String> {
    fs::create_dir_all(state_dir).map_err(|e| format!("create state_dir failed: {e}"))?;
    let dst = runtime_discovery_path(state_dir);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = state_dir.join(format!(
        ".{INGEST_RUNTIME_FILENAME}.tmp.{}.{nanos}",
        std::process::id()
    ));
    let bytes = serde_json::to_vec_pretty(info).map_err(|e| format!("serialize discovery: {e}"))?;
    fs::write(&tmp, &bytes).map_err(|e| format!("write discovery tmp: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    if let Err(e) = fs::rename(&tmp, &dst) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("rename discovery file: {e}"));
    }
    Ok(dst)
}

/// Read `STATE_DIR/ingest-runtime.json` if present and valid.
pub fn read_runtime_discovery(state_dir: &Path) -> Option<IngestRuntimeDiscovery> {
    let raw = fs::read(runtime_discovery_path(state_dir)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// Remove `STATE_DIR/ingest-runtime.json` only if it still belongs to `(expected_pid, expected_port)`.
pub fn remove_runtime_discovery(state_dir: &Path, expected_pid: u32, expected_port: u16) {
    let path = runtime_discovery_path(state_dir);
    if let Ok(raw) = fs::read(&path) {
        if let Ok(cur) = serde_json::from_slice::<IngestRuntimeDiscovery>(&raw) {
            if cur.pid == expected_pid && cur.port == expected_port {
                let _ = fs::remove_file(&path);
            }
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct CollectCheckRequest {
    #[serde(default)]
    pub urls: Vec<String>,
    #[serde(default)]
    pub sha256s: Vec<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Debug, Clone)]
pub struct CollectUploadRequest {
    pub bytes: Vec<u8>,
    pub filename: String,
    pub detected_ext: String,
    pub mime_type: String,
    pub title: Option<String>,
    pub page_url: Option<String>,
    pub annotation: Option<String>,
    pub folder_id: Option<String>,
    pub folder_ids: Vec<String>,
    pub tags: Vec<String>,
    /// `true` ONLY when `kind == "web_archive"` & `mimeType == "text/html"` passed HTML sanitization.
    pub is_web_archive: bool,
    /// Optional validated cover screenshot `(bytes, ext)` (`png`/`jpg`/`webp`/`gif`).
    pub cover_bytes: Option<(Vec<u8>, String)>,
    /// Extracted plain body text (`web_text`) for sanitized web archives.
    pub extracted_web_text: Option<String>,
}

/// Structured virtual/lightweight asset payload for `POST /api/collect/asset`
/// (bookmark, snippet/note/code/prompt, or palette).
#[derive(Debug, Clone)]
pub struct CollectAssetRequest {
    /// Canonical virtual payload kind (`web_bookmark`, `markdown_note`, `code_snippet`, `prompt_template`, `palette`).
    pub payload_kind: String,
    pub title: String,
    pub url: Option<String>,
    pub body_text: String,
    pub body_json: Option<String>,
    pub colors: Vec<String>,
    pub code_lang: Option<String>,
    pub annotation: Option<String>,
    pub folder_id: Option<String>,
    pub folder_ids: Vec<String>,
    pub tags: Vec<String>,
    /// Optional validated cover screenshot `(bytes, ext)` (`png`/`jpg`/`webp`/`gif`).
    pub cover_bytes: Option<(Vec<u8>, String)>,
}

/// Backend callbacks supplied by `TroveIngestRuntime` (or tests).
pub trait IngestHttpBackend: Send + Sync + 'static {
    /// Snapshot of currently bound library info (for `/api/health` and `/api/library`).
    fn library_snapshot(&self) -> Option<Value>;
    /// Snapshot of folders `{ "flat": [...], "tree": [...] }`.
    fn folders_snapshot(&self) -> Option<Value>;
    /// Execute a `POST /api/collect` request. Returns `Ok(data_value)` or `Err((status_code, code, message))`.
    fn handle_collect(&self, req: CollectRequest) -> Result<Value, (u16, &'static str, String)>;
    /// Snapshot of tags for autocomplete: `{ "tags": [{"name": "...", "count": 12}], "total": N }`.
    fn tags_snapshot(&self, _query: Option<&str>, _limit: usize) -> Option<Value> {
        Some(json!({"tags": [], "total": 0}))
    }
    /// Execute `POST /api/collect/check` pre-deduplication check by source URL and/or SHA-256.
    fn handle_collect_check(
        &self,
        _req: CollectCheckRequest,
    ) -> Result<Value, (u16, &'static str, String)> {
        Ok(json!({
            "matches": [],
            "existingUrls": [],
            "existingSha256s": [],
        }))
    }
    /// Execute `POST /api/collect/upload` direct validated media bytes import (screenshots / blob fallback / sanitized web_archive).
    fn handle_collect_upload(
        &self,
        _req: CollectUploadRequest,
    ) -> Result<Value, (u16, &'static str, String)> {
        Err((501, "not_implemented", "当前后端未启用二进制采集上传".into()))
    }
    /// Execute `POST /api/collect/asset` virtual asset collection (bookmark / snippet / prompt / palette).
    fn handle_collect_asset(
        &self,
        _req: CollectAssetRequest,
    ) -> Result<Value, (u16, &'static str, String)> {
        Err((501, "not_implemented", "当前后端未启用轻量虚拟资产采集".into()))
    }
    /// Execute a `POST /api/ai/semantic-search` request (delegated to local ANE engine and
    /// strictly filtered with `mcp_context = true`).
    fn handle_semantic_search(
        &self,
        _req: SemanticSearchRequest,
    ) -> Result<Value, (u16, String, String)> {
        Err((
            503,
            "semantic_bridge_unavailable".into(),
            "语义搜索桥接未就绪（请确认 TroveNative 正在运行且已启用语义引擎）".into(),
        ))
    }
    /// Execute a `POST /api/v1/similar` reverse lookup request (strictly `NO_MCP` / Private Vault filtered).
    /// Default implementation combines URL/SHA-256 pre-dedup check with semantic bridge fallback.
    fn handle_similar_search(
        &self,
        req: SimilarSearchRequest,
    ) -> Result<Value, (u16, String, String)> {
        let limit = req.effective_limit();
        let mut matches: Vec<Value> = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut modes_used: Vec<&'static str> = Vec::new();
        let mut has_exact = false;

        if req.url.is_some() || req.sha256.is_some() {
            let chk = CollectCheckRequest {
                urls: req
                    .url
                    .iter()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect(),
                sha256s: req
                    .sha256
                    .iter()
                    .map(|s| s.trim().to_ascii_lowercase())
                    .filter(|s| !s.is_empty())
                    .collect(),
                url: None,
                sha256: None,
            };
            if let Ok(chk_val) = self.handle_collect_check(chk) {
                if let Some(arr) = chk_val.get("matches").and_then(Value::as_array) {
                    for m in arr {
                        let Some(id) = m
                            .get("itemId")
                            .or_else(|| m.get("id"))
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                        else {
                            continue;
                        };
                        if !seen.insert(id.to_string()) {
                            continue;
                        }
                        let kind = if m.get("sha256").is_some() {
                            "exact_sha256"
                        } else {
                            "exact_url"
                        };
                        if !modes_used.contains(&kind) {
                            modes_used.push(kind);
                        }
                        has_exact = true;
                        matches.push(json!({
                            "id": id,
                            "name": m.get("name").and_then(Value::as_str).unwrap_or(""),
                            "ext": m.get("ext").and_then(Value::as_str).unwrap_or(""),
                            "score": 1.0,
                            "matchKind": kind,
                            "url": m.get("url").cloned().unwrap_or(Value::Null),
                            "sha256": m.get("sha256").cloned().unwrap_or(Value::Null),
                        }));
                        if matches.len() >= limit {
                            break;
                        }
                    }
                }
            }
        }

        if matches.len() < limit {
            if let Some(q) = req.effective_query() {
                let sreq = SemanticSearchRequest {
                    query: q.to_string(),
                    negative_query: None,
                    limit: Some(limit),
                };
                if let Ok(sem_val) = self.handle_semantic_search(sreq) {
                    if let Some(arr) = sem_val.get("items").and_then(Value::as_array) {
                        if !arr.is_empty() && !modes_used.contains(&"semantic") {
                            modes_used.push("semantic");
                        }
                        for it in arr {
                            if matches.len() >= limit {
                                break;
                            }
                            let Some(id) = it.get("id").and_then(Value::as_str) else {
                                continue;
                            };
                            if !seen.insert(id.to_string()) {
                                continue;
                            }
                            let mut obj = it.clone();
                            if let Some(map) = obj.as_object_mut() {
                                map.entry("matchKind".to_string())
                                    .or_insert_with(|| json!("semantic"));
                            }
                            matches.push(obj);
                        }
                    }
                }
            }
        }

        Ok(json!({
            "matches": matches,
            "items": matches,
            "returned": matches.len(),
            "hasExactMatch": has_exact,
            "modesUsed": modes_used,
        }))
    }
    /// Optional notification invoked when a 6-digit pairing PIN is issued (e.g. from `/api/pair/request`)
    /// so the native GUI can surface the 6-digit code to the human user.
    fn on_pairing_pin_issued(&self, _info: &PairingPinInfo, _client: Option<&str>) {}
}

#[derive(Debug, Clone)]
pub struct LoopbackHttpInfo {
    pub running: bool,
    pub host: String,
    pub port: u16,
    pub preferred_port: u16,
    pub fallback_used: bool,
    pub token_enabled: bool,
    pub active_collects: usize,
}

struct ServerShared {
    bound_port: u16,
    preferred_port: u16,
    fallback_used: bool,
    stop: AtomicBool,
    token: RwLock<Option<String>>,
    socket_path: RwLock<Option<String>>,
    pairing_pin: Mutex<Option<ActivePairingPin>>,
    active_collects: AtomicUsize,
    active_semantic: AtomicUsize,
    state_dir: Option<PathBuf>,
    backend: Arc<dyn IngestHttpBackend>,
}

impl ServerShared {
    fn issue_pairing_pin_with_ttl(&self, ttl: Duration, client: Option<&str>) -> PairingPinInfo {
        let pin = generate_6_digit_pin();
        let ttl_secs = ttl.as_secs().max(1);
        let now_ms = now_epoch_ms();
        let expires_at_ms = now_ms.saturating_add(ttl.as_millis() as i64);
        let expires_at = Instant::now() + ttl;
        {
            let mut g = self.pairing_pin.lock().unwrap_or_else(|e| e.into_inner());
            *g = Some(ActivePairingPin {
                pin: pin.clone(),
                expires_at,
                expires_at_ms,
                failed_attempts: 0,
            });
        }
        let info = PairingPinInfo {
            pin,
            expires_at_ms,
            ttl_seconds: ttl_secs,
        };
        self.backend.on_pairing_pin_issued(&info, client);
        info
    }

    fn pairing_pin_info_active(&self) -> Option<PairingPinInfo> {
        let mut g = self.pairing_pin.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        if let Some(ref active) = *g {
            if now < active.expires_at && active.failed_attempts < MAX_PIN_PAIRING_ATTEMPTS {
                let rem = active
                    .expires_at
                    .saturating_duration_since(now)
                    .as_secs()
                    .max(1);
                return Some(PairingPinInfo {
                    pin: active.pin.clone(),
                    expires_at_ms: active.expires_at_ms,
                    ttl_seconds: rem,
                });
            }
        }
        *g = None;
        None
    }

    fn pairing_pin_status(&self) -> PairingPinStatus {
        let mut g = self.pairing_pin.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        if let Some(ref active) = *g {
            if now < active.expires_at && active.failed_attempts < MAX_PIN_PAIRING_ATTEMPTS {
                return PairingPinStatus {
                    active: true,
                    expires_at_ms: Some(active.expires_at_ms),
                    attempts_remaining: MAX_PIN_PAIRING_ATTEMPTS
                        .saturating_sub(active.failed_attempts),
                };
            }
        }
        *g = None;
        PairingPinStatus {
            active: false,
            expires_at_ms: None,
            attempts_remaining: 0,
        }
    }

    fn revoke_pairing_pin(&self) {
        let mut g = self.pairing_pin.lock().unwrap_or_else(|e| e.into_inner());
        *g = None;
    }

    /// Constant-time one-time 6-digit PIN exchange for the loopback auth token.
    /// Invalidates the PIN after successful exchange or after `MAX_PIN_PAIRING_ATTEMPTS` failures.
    fn exchange_pairing_pin(&self, candidate_pin: &str) -> Result<String, (u16, &'static str, String)> {
        let got = candidate_pin.trim();
        if got.len() != 6 || !got.bytes().all(|b| b.is_ascii_digit()) {
            return Err((400, "invalid_pin_format", "配对码必须为 6 位数字".into()));
        }
        let matched = {
            let mut g = self.pairing_pin.lock().unwrap_or_else(|e| e.into_inner());
            let now = Instant::now();
            let Some(active) = g.as_mut() else {
                return Err((
                    401,
                    "pin_expired_or_missing",
                    "配对码不存在或已过期，请在 Trove 中重新生成 6 位配对码".into(),
                ));
            };
            if now >= active.expires_at {
                *g = None;
                return Err((
                    401,
                    "pin_expired_or_missing",
                    "配对码已过期（120 秒有效），请重新生成".into(),
                ));
            }
            if ct_eq(active.pin.as_bytes(), got.as_bytes()) {
                // One-time consumption: clear immediately upon success!
                *g = None;
                true
            } else {
                active.failed_attempts = active.failed_attempts.saturating_add(1);
                let remaining = MAX_PIN_PAIRING_ATTEMPTS.saturating_sub(active.failed_attempts);
                if remaining == 0 {
                    *g = None;
                    return Err((
                        429,
                        "pin_locked",
                        "配对码连续输错次数过多，已自动失效，请重新生成".into(),
                    ));
                }
                return Err((
                    401,
                    "invalid_pin",
                    format!("配对码不正确（剩余 {remaining} 次尝试机会）"),
                ));
            }
        };
        debug_assert!(matched);

        // Return existing token, or mint a high-entropy token if none was configured yet.
        let tok = {
            let mut tg = self.token.write().unwrap_or_else(|e| e.into_inner());
            if let Some(existing) = tg.clone() {
                existing
            } else {
                let fresh = generate_random_hex_token();
                *tg = Some(fresh.clone());
                fresh
            }
        };
        self.sync_runtime_discovery();
        Ok(tok)
    }

    fn sync_runtime_discovery(&self) {
        let Some(ref sdir) = self.state_dir else {
            return;
        };
        if self.stop.load(Ordering::Acquire) {
            return;
        }
        let tok = self.token.read().unwrap_or_else(|e| e.into_inner()).clone();
        let sock = self
            .socket_path
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let lib_path = self
            .backend
            .library_snapshot()
            .and_then(|v| v.get("path").and_then(|p| p.as_str()).map(str::to_string))
            .filter(|s| !s.is_empty());
        let info = IngestRuntimeDiscovery {
            pid: std::process::id(),
            host: "127.0.0.1".into(),
            port: self.bound_port,
            socket_path: sock,
            library_path: lib_path,
            auth_required: tok.is_some(),
            token: tok,
            updated_at_ms: now_epoch_ms(),
        };
        let _ = write_runtime_discovery(sdir, &info);
    }

    fn cleanup_runtime_discovery(&self) {
        if let Some(ref sdir) = self.state_dir {
            remove_runtime_discovery(sdir, std::process::id(), self.bound_port);
        }
    }
}

struct SharedPairingControl(Arc<ServerShared>);

impl UdsPairingControl for SharedPairingControl {
    fn issue_pin(&self) -> PairingPinInfo {
        self.0
            .issue_pairing_pin_with_ttl(Duration::from_secs(PIN_PAIRING_TTL_SECS), Some("uds"))
    }

    fn revoke_pin(&self) {
        self.0.revoke_pairing_pin();
    }
}

pub struct LoopbackHttpServer {
    shared: Arc<ServerShared>,
    accept_thread: Option<JoinHandle<()>>,
    worker_threads: Vec<JoinHandle<()>>,
}

impl LoopbackHttpServer {
    /// Bind on `127.0.0.1` trying `preferred_port` ..= `preferred_port + fallback_span`
    /// (or ephemeral port when `preferred_port == 0`), then spawn the accept thread and 8 workers.
    pub fn start(
        preferred_port: u16,
        fallback_span: u16,
        auth_token: Option<String>,
        backend: Arc<dyn IngestHttpBackend>,
    ) -> Result<Self, String> {
        Self::start_with_state_dir(preferred_port, fallback_span, auth_token, None, backend)
    }

    /// Same as [`Self::start`], plus maintains `STATE_DIR/ingest-runtime.json` while running and
    /// removes it automatically on [`Self::stop`] / `Drop`.
    pub fn start_with_state_dir(
        preferred_port: u16,
        fallback_span: u16,
        auth_token: Option<String>,
        state_dir: Option<PathBuf>,
        backend: Arc<dyn IngestHttpBackend>,
    ) -> Result<Self, String> {
        let (listener, bound_port, fallback_used) = if preferred_port == 0 {
            let l = TcpListener::bind(("127.0.0.1", 0))
                .map_err(|e| format!("无法绑定 127.0.0.1 随机端口：{e}"))?;
            let p = l
                .local_addr()
                .map_err(|e| format!("获取监听端口失败：{e}"))?
                .port();
            (l, p, false)
        } else {
            let max_port = preferred_port.saturating_add(fallback_span);
            let mut bound: Option<(TcpListener, u16)> = None;
            let mut last_err = String::new();
            for p in preferred_port..=max_port {
                match TcpListener::bind(("127.0.0.1", p)) {
                    Ok(l) => {
                        bound = Some((l, p));
                        break;
                    }
                    Err(e) => {
                        last_err = e.to_string();
                    }
                }
            }
            let (l, p) = bound.ok_or_else(|| {
                format!(
                    "无法绑定 127.0.0.1:{preferred_port}..={max_port}：{last_err}"
                )
            })?;
            (l, p, p != preferred_port)
        };

        let _ = listener.set_nonblocking(false);

        let clean_token = auth_token
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let shared = Arc::new(ServerShared {
            bound_port,
            preferred_port,
            fallback_used,
            stop: AtomicBool::new(false),
            token: RwLock::new(clean_token),
            socket_path: RwLock::new(None),
            pairing_pin: Mutex::new(None),
            active_collects: AtomicUsize::new(0),
            active_semantic: AtomicUsize::new(0),
            state_dir,
            backend,
        });

        let (tx, rx) = mpsc::sync_channel::<TcpStream>(CHANNEL_BOUND);
        let shared_rx = Arc::new(Mutex::new(rx));

        let mut worker_threads = Vec::with_capacity(HTTP_WORKER_THREADS);
        for idx in 0..HTTP_WORKER_THREADS {
            let rx_c = shared_rx.clone();
            let sh_c = shared.clone();
            let h = thread::Builder::new()
                .name(format!("trove-http-w{idx}"))
                .spawn(move || loop {
                    let stream = {
                        let guard = rx_c.lock().unwrap_or_else(|e| e.into_inner());
                        match guard.recv() {
                            Ok(s) => s,
                            Err(_) => break,
                        }
                    };
                    let _ = catch_unwind(AssertUnwindSafe(|| {
                        handle_connection(stream, &sh_c);
                    }));
                })
                .map_err(|e| format!("启动 HTTP 工作线程失败：{e}"))?;
            worker_threads.push(h);
        }

        let sh_acc = shared.clone();
        let accept_thread = thread::Builder::new()
            .name("trove-http-accept".into())
            .spawn(move || {
                let _ = catch_unwind(AssertUnwindSafe(move || {
                    for conn in listener.incoming() {
                        if sh_acc.stop.load(Ordering::Acquire) {
                            break;
                        }
                        let Ok(stream) = conn else {
                            if sh_acc.stop.load(Ordering::Acquire) {
                                break;
                            }
                            continue;
                        };
                        if sh_acc.stop.load(Ordering::Acquire) {
                            drop(stream);
                            break;
                        }
                        if let Err(mpsc::TrySendError::Full(mut s)) = tx.try_send(stream) {
                            let _ = write_json_response(
                                &mut s,
                                503,
                                "Service Unavailable",
                                &json!({
                                    "status": "error",
                                    "code": "busy",
                                    "message": "服务连接队列已满，请稍后重试"
                                }),
                            );
                        }
                    }
                    // Dropping `tx` wakes and terminates all worker threads cleanly.
                    drop(tx);
                }));
            })
            .map_err(|e| format!("启动 HTTP 监听线程失败：{e}"))?;

        shared.sync_runtime_discovery();

        Ok(Self {
            shared,
            accept_thread: Some(accept_thread),
            worker_threads,
        })
    }

    pub fn set_token(&self, token: Option<String>) {
        let clean = token.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
        {
            let mut g = self.shared.token.write().unwrap_or_else(|e| e.into_inner());
            *g = clean;
        }
        self.shared.sync_runtime_discovery();
    }

    /// Record the co-located `trove-bus.sock` path into `STATE_DIR/ingest-runtime.json`.
    pub fn set_socket_path(&self, socket_path: Option<String>) {
        let clean = socket_path
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        {
            let mut g = self
                .shared
                .socket_path
                .write()
                .unwrap_or_else(|e| e.into_inner());
            *g = clean;
        }
        self.shared.sync_runtime_discovery();
    }

    /// Issue a fresh 6-digit one-time pairing PIN (120s TTL, in-memory only).
    pub fn issue_pairing_pin(&self) -> PairingPinInfo {
        self.shared
            .issue_pairing_pin_with_ttl(Duration::from_secs(PIN_PAIRING_TTL_SECS), Some("gui"))
    }

    /// Issue a 6-digit one-time pairing PIN with custom TTL (primarily for deterministic tests).
    pub fn issue_pairing_pin_with_ttl(&self, ttl: Duration) -> PairingPinInfo {
        self.shared.issue_pairing_pin_with_ttl(ttl, Some("gui"))
    }

    /// Return currently active 6-digit PIN info for local in-process GUI display (never call from HTTP).
    pub fn active_pairing_pin(&self) -> Option<PairingPinInfo> {
        self.shared.pairing_pin_info_active()
    }

    /// Return non-sensitive pairing status.
    pub fn pairing_pin_status(&self) -> PairingPinStatus {
        self.shared.pairing_pin_status()
    }

    /// Immediately invalidate any active pairing PIN.
    pub fn revoke_pairing_pin(&self) {
        self.shared.revoke_pairing_pin();
    }

    /// Handle passed into `UdsBusServer` so local same-UID processes can trigger PIN issuance.
    pub fn pairing_control_handle(&self) -> Arc<dyn UdsPairingControl> {
        Arc::new(SharedPairingControl(Arc::clone(&self.shared)))
    }

    /// Refresh `STATE_DIR/ingest-runtime.json` (e.g. after binding or switching a library).
    pub fn refresh_discovery(&self) {
        self.shared.sync_runtime_discovery();
    }

    pub fn port(&self) -> u16 {
        self.shared.bound_port
    }

    pub fn info(&self) -> LoopbackHttpInfo {
        let tok_en = self
            .shared
            .token
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .is_some();
        LoopbackHttpInfo {
            running: !self.shared.stop.load(Ordering::Acquire),
            host: "127.0.0.1".into(),
            port: self.shared.bound_port,
            preferred_port: self.shared.preferred_port,
            fallback_used: self.shared.fallback_used,
            token_enabled: tok_en,
            active_collects: self.shared.active_collects.load(Ordering::Relaxed),
        }
    }

    pub fn stop(&mut self) {
        if self.shared.stop.swap(true, Ordering::AcqRel) {
            return;
        }
        self.shared.cleanup_runtime_discovery();
        // Wake blocking `accept()` immediately via a loopback connect.
        let addr: SocketAddr = ([127, 0, 0, 1], self.shared.bound_port).into();
        let _ = TcpStream::connect_timeout(&addr, Duration::from_millis(200));

        if let Some(h) = self.accept_thread.take() {
            let _ = h.join();
        }
        for h in self.worker_threads.drain(..) {
            let _ = h.join();
        }
    }
}

impl Drop for LoopbackHttpServer {
    fn drop(&mut self) {
        self.stop();
    }
}

struct SlotGuard<'a> {
    counter: &'a AtomicUsize,
}

impl<'a> SlotGuard<'a> {
    fn try_acquire(counter: &'a AtomicUsize, limit: usize) -> Option<Self> {
        let mut cur = counter.load(Ordering::Acquire);
        loop {
            if cur >= limit {
                return None;
            }
            match counter.compare_exchange(
                cur,
                cur + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return Some(Self { counter }),
                Err(next) => cur = next,
            }
        }
    }
}

impl Drop for SlotGuard<'_> {
    fn drop(&mut self) {
        self.counter.fetch_sub(1, Ordering::AcqRel);
    }
}

fn status_reason(code: u16) -> &'static str {
    match code {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        411 => "Length Required",
        413 => "Payload Too Large",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Error",
    }
}

/// Write a JSON HTTP/1.1 response with `Connection: close` and ZERO CORS headers.
fn write_json_response(
    stream: &mut TcpStream,
    code: u16,
    reason: &str,
    payload: &Value,
) -> std::io::Result<()> {
    let body = serde_json::to_vec(payload).unwrap_or_else(|_| b"{}".to_vec());
    let head = format!(
        "HTTP/1.1 {code} {reason}\r\n\
         Content-Type: application/json; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Connection: close\r\n\
         \r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(&body)?;
    stream.flush()
}

fn send_ok(stream: &mut TcpStream, data: Value) {
    let _ = write_json_response(stream, 200, "OK", &json!({"status": "success", "data": data}));
}

fn send_err(stream: &mut TcpStream, code: u16, err_code: &str, msg: &str) {
    let _ = write_json_response(stream, code, status_reason(code), &trove_write::response::error_payload(err_code, msg));
}

fn send_snapshot(stream: &mut TcpStream, snap: Option<Value>) {
    match snap {
        Some(data) => send_ok(stream, data),
        None => send_err(stream, 503, "no_library", "Trove 尚未打开资源库"),
    }
}

fn send_result<E: AsRef<str>>(stream: &mut TcpStream, res: Result<Value, (u16, E, String)>) {
    match res {
        Ok(data) => send_ok(stream, data),
        Err((code, err_code, msg)) => send_err(stream, code, err_code.as_ref(), &msg),
    }
}

fn require_auth(stream: &mut TcpStream, authenticated: bool) -> bool {
    if !authenticated {
        send_err(stream, 401, "auth_required", "需要有效的 X-Trove-Token 配对码");
        return false;
    }
    true
}

fn acquire_collect_slot<'a>(
    stream: &mut TcpStream,
    counter: &'a AtomicUsize,
) -> Option<SlotGuard<'a>> {
    let slot = SlotGuard::try_acquire(counter, MAX_CONCURRENT_COLLECT);
    if slot.is_none() {
        send_err(
            stream,
            429,
            "too_many_requests",
            "并发采集任务已达上限（2），请稍候重试",
        );
    }
    slot
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn handle_connection(mut stream: TcpStream, shared: &ServerShared) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(READ_TIMEOUT_SECS)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(WRITE_TIMEOUT_SECS)));

    // 1. Read request headers up to MAX_HEADER_BYTES (16 KiB)
    let mut buf: Vec<u8> = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() > MAX_HEADER_BYTES {
            send_err(&mut stream, 431, "headers_too_large", "请求头超过 16 KiB 上限");
            return;
        }
        match stream.read(&mut tmp) {
            Ok(0) => return,
            Ok(n) => {
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = find_header_end(&buf) {
                    if pos > MAX_HEADER_BYTES {
                        send_err(&mut stream, 431, "headers_too_large", "请求头超过 16 KiB 上限");
                        return;
                    }
                    break pos;
                }
                if buf.len() > MAX_HEADER_BYTES {
                    send_err(&mut stream, 431, "headers_too_large", "请求头超过 16 KiB 上限");
                    return;
                }
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                send_err(&mut stream, 408, "timeout", "读取请求超时");
                return;
            }
            Err(_) => return,
        }
    };

    let head_str = match std::str::from_utf8(&buf[..header_end]) {
        Ok(s) => s,
        Err(_) => {
            send_err(&mut stream, 400, "bad_request", "请求头非合法 UTF-8");
            return;
        }
    };

    let mut lines = head_str.split("\r\n");
    let Some(req_line) = lines.next() else {
        send_err(&mut stream, 400, "bad_request", "空请求行");
        return;
    };
    let mut parts = req_line.split_whitespace();
    let (Some(method), Some(raw_target), Some(version)) =
        (parts.next(), parts.next(), parts.next())
    else {
        send_err(&mut stream, 400, "bad_request", "请求行格式非法");
        return;
    };
    if version != "HTTP/1.1" && version != "HTTP/1.0" {
        send_err(&mut stream, 400, "bad_request", "不支持的 HTTP 协议版本");
        return;
    }

    let mut headers: HashMap<String, String> = HashMap::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((k, v)) = line.split_once(':') else {
            send_err(&mut stream, 400, "bad_request", "请求头格式非法");
            return;
        };
        let key = k.trim().to_ascii_lowercase();
        let val = v.trim().to_string();
        if key == "host" && headers.contains_key("host") {
            send_err(&mut stream, 400, "bad_request", "重复的 Host 请求头");
            return;
        }
        headers.insert(key, val);
    }

    // 2. Reject Transfer-Encoding (chunked smuggling / unbounded body prevention)
    if headers.contains_key("transfer-encoding") {
        send_err(
            &mut stream,
            400,
            "unsupported_transfer_encoding",
            "不支持 Transfer-Encoding: chunked，请提供明确的 Content-Length",
        );
        return;
    }

    // 3. Enforce strict Host whitelist (403)
    if !loopback_host_allowed(
        headers.get("host").map(String::as_str),
        Some(shared.bound_port),
        None,
    ) {
        send_err(
            &mut stream,
            403,
            "forbidden",
            "只服务本机地址：Host 必须是 127.0.0.1 / localhost / [::1]",
        );
        return;
    }

    // 4. Enforce Origin & Sec-Fetch-Site guard (403; MV3 extension origins short-circuit)
    if !origin_sec_fetch_allowed(
        headers.get("origin").map(String::as_str),
        headers.get("sec-fetch-site").map(String::as_str),
        shared.bound_port,
        OriginPolicy::LOOPBACK_WITH_EXTENSIONS,
    ) {
        send_err(
            &mut stream,
            403,
            "forbidden",
            "拒绝跨站请求：来源必须是本机页面或浏览器扩展",
        );
        return;
    }

    // 5. Parse Content-Length (<= 4 MiB standard; <= 6 MiB on /api/collect/asset for 4 MiB Retina preview; <= 24 MiB on /api/collect/upload)
    let path = raw_target.split('?').next().unwrap_or(raw_target);
    let max_body_for_route = if method == "POST" && path == "/api/collect/upload" {
        MAX_UPLOAD_HTTP_BODY_BYTES
    } else if method == "POST" && path == "/api/collect/asset" {
        MAX_COLLECT_ASSET_HTTP_BODY_BYTES
    } else {
        MAX_BODY_BYTES
    };
    let content_len: usize = match headers.get("content-length") {
        None => 0,
        Some(raw) => match raw.trim().parse::<usize>() {
            Ok(n) if n <= max_body_for_route => n,
            Ok(_) => {
                send_err(
                    &mut stream,
                    413,
                    "payload_too_large",
                    if max_body_for_route == MAX_UPLOAD_HTTP_BODY_BYTES {
                        "上传请求体超过 16 MiB 原始媒体上限"
                    } else if max_body_for_route == MAX_COLLECT_ASSET_HTTP_BODY_BYTES {
                        "轻量资产请求体超过 6 MiB 上限"
                    } else {
                        "请求体超过 4 MiB 上限"
                    },
                );
                return;
            }
            Err(_) => {
                send_err(&mut stream, 400, "bad_request", "Content-Length 非法");
                return;
            }
        },
    };

    let body_start = header_end + 4;
    let mut body = Vec::with_capacity(content_len);
    if body_start < buf.len() {
        let already = &buf[body_start..];
        let take = already.len().min(content_len);
        body.extend_from_slice(&already[..take]);
    }
    while body.len() < content_len {
        let remain = content_len - body.len();
        let want = remain.min(tmp.len());
        match stream.read(&mut tmp[..want]) {
            Ok(0) => {
                send_err(&mut stream, 400, "bad_request", "请求体提前截断");
                return;
            }
            Ok(n) => body.extend_from_slice(&tmp[..n]),
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                send_err(&mut stream, 408, "timeout", "读取请求体超时");
                return;
            }
            Err(_) => return,
        }
    }

    // 6. Optional X-Trove-Token check
    let required_token = shared
        .token
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    let provided_token = headers
        .get("x-trove-token")
        .map(String::as_str)
        .map(str::trim);
    let token_required = required_token.is_some();
    let authenticated = match (&required_token, provided_token) {
        (None, _) => true,
        (Some(req_tok), Some(got)) => ct_eq(req_tok.as_bytes(), got.as_bytes()),
        (Some(_), None) => false,
    };

    // 7. Strict endpoint allowlist dispatch
    let query_str = raw_target.split_once('?').map(|(_, q)| q).unwrap_or("");
    match (method, path) {
        ("GET", "/api/health") => {
            let lib_info = if authenticated {
                shared.backend.library_snapshot()
            } else {
                None
            };
            let lib_name = lib_info
                .as_ref()
                .and_then(|v| v.get("name"))
                .and_then(|v| v.as_str())
                .map(str::to_string);
            let sock_path = if authenticated {
                shared
                    .socket_path
                    .read()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone()
            } else {
                None
            };
            send_ok(
                &mut stream,
                json!({
                    "ok": true,
                    "engine": "trove-native",
                    "version": env!("CARGO_PKG_VERSION"),
                    "capabilities": [
                        "tags",
                        "collect_check",
                        "collect_upload",
                        "collect_asset",
                        "semantic_search",
                        "similar_v1",
                        "pin_pairing",
                        "uds_bus",
                        "collect_bookmark",
                        "collect_snippet",
                        "collect_palette",
                        "collect_archive"
                    ],
                    "host": "127.0.0.1",
                    "port": shared.bound_port,
                    "socketPath": sock_path,
                    "fallbackUsed": shared.fallback_used,
                    "tokenRequired": token_required,
                    "authenticated": authenticated,
                    "libraryName": lib_name,
                    "library": lib_info,
                }),
            );
        }
        ("POST", "/api/pair/request") | ("POST", "/api/v1/pair/request") => {
            let client_label = if body.is_empty() {
                None
            } else {
                serde_json::from_slice::<Value>(&body)
                    .ok()
                    .and_then(|v| {
                        v.get("client")
                            .or_else(|| v.get("clientName"))
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(|s| s.chars().take(64).collect::<String>())
                    })
            };
            // Issue 6-digit PIN in memory (120s TTL) and notify GUI; NEVER echo the PIN over HTTP!
            let info = shared.issue_pairing_pin_with_ttl(
                Duration::from_secs(PIN_PAIRING_TTL_SECS),
                client_label.as_deref(),
            );
            send_ok(
                &mut stream,
                json!({
                    "requested": true,
                    "expiresAtMs": info.expires_at_ms,
                    "ttlSeconds": info.ttl_seconds,
                    "hint": "请在 Trove 设置中查看 6 位配对码并输入完成配对",
                }),
            );
        }
        ("GET", "/api/pair/status") | ("GET", "/api/v1/pair/status") => {
            let st = shared.pairing_pin_status();
            send_ok(
                &mut stream,
                json!({
                    "active": st.active,
                    "expiresAtMs": st.expires_at_ms,
                    "attemptsRemaining": st.attempts_remaining,
                    "tokenRequired": token_required,
                    "authenticated": authenticated,
                }),
            );
        }
        ("POST", "/api/pair/exchange") | ("POST", "/api/v1/pair/exchange") => {
            let parsed: Value = match serde_json::from_slice(&body) {
                Ok(v) => v,
                Err(e) => {
                    send_err(&mut stream, 400, "bad_request", &format!("JSON 解析失败：{e}"));
                    return;
                }
            };
            let pin_opt = parsed
                .get("pin")
                .or_else(|| parsed.get("code"))
                .and_then(Value::as_str);
            let Some(pin_raw) = pin_opt else {
                send_err(&mut stream, 400, "bad_request", "缺少 6 位配对码字段 pin");
                return;
            };
            match shared.exchange_pairing_pin(pin_raw) {
                Ok(tok) => {
                    let lib_name = shared
                        .backend
                        .library_snapshot()
                        .and_then(|v| v.get("name").and_then(Value::as_str).map(str::to_string));
                    send_ok(
                        &mut stream,
                        json!({
                            "paired": true,
                            "token": tok,
                            "tokenHeader": "X-Trove-Token",
                            "host": "127.0.0.1",
                            "port": shared.bound_port,
                            "libraryName": lib_name,
                        }),
                    );
                }
                Err((code, err_code, msg)) => send_err(&mut stream, code, err_code, &msg),
            }
        }
        ("GET", "/api/library") => {
            if require_auth(&mut stream, authenticated) {
                send_snapshot(&mut stream, shared.backend.library_snapshot());
            }
        }
        ("GET", "/api/folders") => {
            if require_auth(&mut stream, authenticated) {
                send_snapshot(&mut stream, shared.backend.folders_snapshot());
            }
        }
        ("GET", "/api/tags") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let qparams = parse_query_params(query_str);
            let q = qparams.get("q").map(|s| s.trim()).filter(|s| !s.is_empty());
            let limit = qparams
                .get("limit")
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(100)
                .clamp(1, 500);
            send_snapshot(&mut stream, shared.backend.tags_snapshot(q, limit));
        }
        ("POST", "/api/collect") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let Some(_slot) = acquire_collect_slot(&mut stream, &shared.active_collects) else {
                return;
            };
            let req: CollectRequest = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(e) => {
                    send_err(&mut stream, 400, "bad_request", &format!("JSON 解析失败：{e}"));
                    return;
                }
            };
            send_result(&mut stream, shared.backend.handle_collect(req));
        }
        ("POST", "/api/collect/check") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let mut req: CollectCheckRequest = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(e) => {
                    send_err(&mut stream, 400, "bad_request", &format!("JSON 解析失败：{e}"));
                    return;
                }
            };
            if let Some(u) = req.url.take().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) {
                if !req.urls.contains(&u) {
                    req.urls.push(u);
                }
            }
            if let Some(h) = req
                .sha256
                .take()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
            {
                if !req.sha256s.iter().any(|x| x.eq_ignore_ascii_case(&h)) {
                    req.sha256s.push(h);
                }
            }
            send_result(&mut stream, shared.backend.handle_collect_check(req));
        }
        ("POST", "/api/collect/upload") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let Some(_slot) = acquire_collect_slot(&mut stream, &shared.active_collects) else {
                return;
            };
            match parse_collect_upload_request(&headers, &body) {
                Ok(upload_req) => send_result(&mut stream, shared.backend.handle_collect_upload(upload_req)),
                Err((code, err_code, msg)) => send_err(&mut stream, code, err_code, &msg),
            }
        }
        ("POST", "/api/collect/asset") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let Some(_slot) = acquire_collect_slot(&mut stream, &shared.active_collects) else {
                return;
            };
            match parse_collect_asset_request(&body) {
                Ok(asset_req) => send_result(&mut stream, shared.backend.handle_collect_asset(asset_req)),
                Err((code, err_code, msg)) => send_err(&mut stream, code, err_code, &msg),
            }
        }
        ("POST", "/api/ai/semantic-search") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let Some(_slot) =
                SlotGuard::try_acquire(&shared.active_semantic, MAX_CONCURRENT_SEMANTIC)
            else {
                send_err(
                    &mut stream,
                    429,
                    "too_many_requests",
                    "并发语义搜索请求已达上限（4），请稍候重试",
                );
                return;
            };
            let req: SemanticSearchRequest = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(e) => {
                    send_err(&mut stream, 400, "bad_request", &format!("JSON 解析失败：{e}"));
                    return;
                }
            };
            if req.query.trim().is_empty() {
                send_err(&mut stream, 400, "bad_request", "query 不能为空");
                return;
            }
            send_result(&mut stream, shared.backend.handle_semantic_search(req));
        }
        ("POST", "/api/v1/similar") => {
            if !require_auth(&mut stream, authenticated) {
                return;
            }
            let Some(_slot) =
                SlotGuard::try_acquire(&shared.active_semantic, MAX_CONCURRENT_SEMANTIC)
            else {
                send_err(
                    &mut stream,
                    429,
                    "too_many_requests",
                    "并发相似查重请求已达上限（4），请稍候重试",
                );
                return;
            };
            let req: SimilarSearchRequest = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(e) => {
                    send_err(&mut stream, 400, "bad_request", &format!("JSON 解析失败：{e}"));
                    return;
                }
            };
            if !req.has_any_signal() {
                send_err(
                    &mut stream,
                    400,
                    "bad_request",
                    "similar 查重至少需要提供 url / sha256 / query / title / itemId / imageBase64 / colors 之一",
                );
                return;
            }
            send_result(&mut stream, shared.backend.handle_similar_search(req));
        }
        (
            _,
            "/api/health"
            | "/api/library"
            | "/api/folders"
            | "/api/tags"
            | "/api/collect"
            | "/api/collect/check"
            | "/api/collect/upload"
            | "/api/collect/asset"
            | "/api/ai/semantic-search"
            | "/api/v1/similar"
            | "/api/pair/request"
            | "/api/pair/status"
            | "/api/pair/exchange"
            | "/api/v1/pair/request"
            | "/api/v1/pair/status"
            | "/api/v1/pair/exchange",
        ) => {
            send_err(&mut stream, 405, "method_not_allowed", "不支持的 HTTP 方法");
        }
        _ => {
            send_err(&mut stream, 404, "not_found", "未公开该接口");
        }
    }
}

fn parse_query_params(qs: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for pair in qs.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        out.insert(percent_decode(k), percent_decode(v));
    }
    out
}

/// Reject obvious executable / Mach-O / ELF / PE / shebang script headers immediately.
#[inline]
fn is_executable_magic(bytes: &[u8]) -> bool {
    bytes.starts_with(b"MZ")
        || bytes.starts_with(b"\x7fELF")
        || bytes.starts_with(b"\xfe\xed\xfa\xce")
        || bytes.starts_with(b"\xce\xfa\xed\xfe")
        || bytes.starts_with(b"\xfe\xed\xfa\xcf")
        || bytes.starts_with(b"\xcf\xfa\xed\xfe")
        || bytes.starts_with(b"\xca\xfe\xba\xbe")
        || bytes.starts_with(b"#!")
}

/// Detect and validate media file magic bytes for `POST /api/collect/upload`.
/// Explicitly rejects executables, shell scripts, HTML/JS payloads, and spoofed binaries!
pub fn detect_valid_upload_magic(bytes: &[u8]) -> Option<(&'static str, &'static str)> {
    if bytes.len() < 4 || is_executable_magic(bytes) {
        return None;
    }
    // PNG
    if bytes.len() >= 8 && bytes.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
        return Some(("png", "image/png"));
    }
    // JPEG
    if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        return Some(("jpg", "image/jpeg"));
    }
    // GIF
    if bytes.len() >= 6 && (bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a")) {
        return Some(("gif", "image/gif"));
    }
    // WebP
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return Some(("webp", "image/webp"));
    }
    // BMP
    if bytes.starts_with(b"BM") && bytes.len() >= 26 {
        return Some(("bmp", "image/bmp"));
    }
    // TIFF / DNG
    if (bytes.starts_with(b"II*\0") || bytes.starts_with(b"MM\0*")) && bytes.len() >= 8 {
        return Some(("tiff", "image/tiff"));
    }
    // PDF
    if bytes.starts_with(b"%PDF-") {
        return Some(("pdf", "application/pdf"));
    }
    // PSD / PSB
    if bytes.starts_with(b"8BPS") {
        return Some(("psd", "image/vnd.adobe.photoshop"));
    }
    // ISOBMFF (HEIC / AVIF / MP4 / MOV)
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        let brand = &bytes[8..12];
        return match brand {
            b"heic" | b"heix" | b"hevc" | b"mif1" | b"msf1" => Some(("heic", "image/heic")),
            b"avif" | b"avis" => Some(("avif", "image/avif")),
            b"qt  " => Some(("mov", "video/quicktime")),
            _ => Some(("mp4", "video/mp4")),
        };
    }
    // WebM / Matroska (EBML)
    if bytes.starts_with(&[0x1A, 0x45, 0xDF, 0xA3]) {
        return Some(("webm", "video/webm"));
    }
    // JPEG XL
    if bytes.starts_with(&[0xFF, 0x0A])
        || (bytes.len() >= 12
            && bytes.starts_with(&[
                0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A,
            ]))
    {
        return Some(("jxl", "image/jxl"));
    }
    // Full-document safe SVG check (scan ALL bytes, never just first 4 KiB;
    // reject <script>, <foreignObject>, on* event handlers, and dangerous URIs).
    if let Ok(full_str) = std::str::from_utf8(bytes) {
        let trimmed = full_str.trim_start_matches('\u{feff}').trim_start();
        let head_len = trimmed.len().min(512);
        let mut head_end = head_len;
        while head_end > 0 && !trimmed.is_char_boundary(head_end) {
            head_end -= 1;
        }
        let head_low = trimmed[..head_end].to_ascii_lowercase();
        let looks_svg = head_low.starts_with("<svg")
            || (head_low.starts_with("<?xml")
                && find_ascii_ci(trimmed.as_bytes(), b"<svg").is_some());
        if looks_svg && !svg_has_active_content(trimmed) {
            return Some(("svg", "image/svg+xml"));
        }
    }
    None
}

/// Zero-allocation case-insensitive ASCII byte search (`needle_low` must be lowercase ASCII).
#[inline]
fn find_ascii_ci(haystack: &[u8], needle_low: &[u8]) -> Option<usize> {
    let n = needle_low.len();
    if n == 0 || haystack.len() < n {
        return None;
    }
    let first = needle_low[0];
    let limit = haystack.len() - n;
    for i in 0..=limit {
        if haystack[i].to_ascii_lowercase() == first
            && haystack[i + 1..i + n].eq_ignore_ascii_case(&needle_low[1..])
        {
            return Some(i);
        }
    }
    None
}

/// Decode Base64 with a decoded-byte cap, avoiding a multi-MiB whitespace-stripping copy when clean.
fn decode_base64_capped(
    payload: &str,
    max_bytes: usize,
    too_large_msg: &str,
    decode_err_prefix: &str,
) -> Result<Vec<u8>, (u16, &'static str, String)> {
    let raw_bytes = payload.as_bytes();
    let cleaned: Cow<'_, [u8]> = if raw_bytes.iter().any(u8::is_ascii_whitespace) {
        Cow::Owned(
            raw_bytes
                .iter()
                .copied()
                .filter(|b| !b.is_ascii_whitespace())
                .collect(),
        )
    } else {
        Cow::Borrowed(raw_bytes)
    };
    if (cleaned.len() / 4) * 3 > max_bytes + 4 {
        return Err((413, "payload_too_large", too_large_msg.to_string()));
    }
    base64::engine::general_purpose::STANDARD
        .decode(cleaned.as_ref())
        .map_err(|e| (400, "bad_request", format!("{decode_err_prefix}：{e}")))
}

fn markup_tag_matches(lower_tail: &str, name: &str) -> bool {
    if !lower_tail.starts_with(name) {
        return false;
    }
    match lower_tail.as_bytes().get(name.len()) {
        None => true,
        Some(&b) => b.is_ascii_whitespace() || b == b'>' || b == b'/',
    }
}

/// Decode HTML numeric (`&#106;`, `&#x6a;`, optional semicolon) and common named entities
/// (`&colon;`, `&tab;`, `&newline;`, `&amp;`, etc.) so obfuscated URI schemes like
/// `java&#x09;script:` or `&#106;avascript:` are normalized before scheme checking.
fn decode_html_entities_once(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(len);
    let mut i = 0usize;
    while i < len {
        if bytes[i] == b'&' {
            if i + 2 < len && bytes[i + 1] == b'#' {
                let mut j = i + 2;
                let (is_hex, digits_start) = if bytes[j] == b'x' || bytes[j] == b'X' {
                    j += 1;
                    (true, j)
                } else {
                    (false, j)
                };
                while j < len && (j - digits_start) < 8 {
                    let b = bytes[j];
                    let ok = if is_hex {
                        b.is_ascii_hexdigit()
                    } else {
                        b.is_ascii_digit()
                    };
                    if !ok {
                        break;
                    }
                    j += 1;
                }
                if j > digits_start {
                    let digits = &input[digits_start..j];
                    let radix = if is_hex { 16 } else { 10 };
                    if let Ok(code) = u32::from_str_radix(digits, radix) {
                        if let Some(ch) = char::from_u32(code) {
                            out.push(ch);
                            if j < len && bytes[j] == b';' {
                                j += 1;
                            }
                            i = j;
                            continue;
                        }
                    }
                }
            } else {
                // Common named entities used in URI obfuscation
                let tail = &input[i + 1..];
                let mut end = 0usize;
                while end < tail.len().min(16) && tail.as_bytes()[end].is_ascii_alphabetic() {
                    end += 1;
                }
                if end > 0 {
                    let name = &tail[..end];
                    let has_semi = tail.as_bytes().get(end) == Some(&b';');
                    let decoded = match name.to_ascii_lowercase().as_str() {
                        "colon" => Some(':'),
                        "tab" => Some('\t'),
                        "newline" => Some('\n'),
                        "amp" => Some('&'),
                        "quot" => Some('"'),
                        "apos" => Some('\''),
                        "lt" => Some('<'),
                        "gt" => Some('>'),
                        "sol" => Some('/'),
                        _ => None,
                    };
                    if let Some(ch) = decoded {
                        out.push(ch);
                        i += 1 + end + usize::from(has_semi);
                        continue;
                    }
                }
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Returns `true` if `raw_val` encodes a dangerous URI scheme (`javascript:`, `vbscript:`,
/// `data:text/html`, `data:application/xhtml+xml`, `data:image/svg+xml`) even after HTML
/// entity decoding and stripping embedded ASCII whitespace/control characters.
fn has_dangerous_uri(raw_val: &str) -> bool {
    let trimmed = raw_val
        .trim()
        .trim_matches(|c| c == '"' || c == '\'');
    // Decode up to 2 passes to catch double-encoded entities (e.g. `&amp;#x6a;avascript:`).
    let pass1 = decode_html_entities_once(trimmed);
    let pass2 = decode_html_entities_once(&pass1);
    let compact: String = pass2
        .chars()
        .filter(|c| !c.is_ascii_control() && !c.is_ascii_whitespace())
        .map(|c| c.to_ascii_lowercase())
        .collect();
    compact.contains("javascript:")
        || compact.contains("vbscript:")
        || compact.contains("data:text/html")
        || compact.contains("data:application/xhtml+xml")
        || compact.contains("data:image/svg+xml")
}

/// Rewrite an opening HTML/SVG tag (`<name ...>`), stripping any `on[a-z]+` event handlers
/// (including `/` attribute delimiters such as `<img/onload=...>`) and any attributes whose
/// value resolves to a dangerous URI (`javascript:`, `vbscript:`, `data:text/html`, etc.).
/// Returns `(sanitized_tag, removed_any)`.
fn strip_inline_js_attrs_inner(tag: &str) -> (String, bool) {
    let bytes = tag.as_bytes();
    let mut out = String::with_capacity(tag.len());
    let mut removed = false;
    let mut i = 0usize;
    // Copy `<tagname`
    while i < bytes.len()
        && !bytes[i].is_ascii_whitespace()
        && bytes[i] != b'>'
        && bytes[i] != b'/'
    {
        i += 1;
    }
    out.push_str(&tag[..i]);

    while i < bytes.len() {
        if bytes[i] == b'>' || (bytes[i] == b'/' && bytes.get(i + 1) == Some(&b'>')) {
            out.push_str(&tag[i..]);
            break;
        }
        // HTML5 treats both ASCII whitespace and `/` (when not closing `/>`) as attribute separators.
        let is_attr_sep = |pos: usize| -> bool {
            bytes[pos].is_ascii_whitespace()
                || (bytes[pos] == b'/' && bytes.get(pos + 1) != Some(&b'>'))
        };
        if is_attr_sep(i) {
            let sep_start = i;
            while i < bytes.len() && is_attr_sep(i) {
                i += 1;
            }
            if i >= bytes.len()
                || bytes[i] == b'>'
                || (bytes[i] == b'/' && bytes.get(i + 1) == Some(&b'>'))
            {
                out.push_str(&tag[sep_start..i]);
                continue;
            }
            let attr_start = i;
            while i < bytes.len()
                && !bytes[i].is_ascii_whitespace()
                && bytes[i] != b'='
                && bytes[i] != b'>'
                && bytes[i] != b'/'
            {
                i += 1;
            }
            if i == attr_start {
                let ch = tag[i..].chars().next().unwrap();
                out.push(ch);
                i += ch.len_utf8();
                continue;
            }
            let attr_name = &tag[attr_start..i];
            let mut val_end = i;
            let mut val_slice: Option<&str> = None;
            let mut eq_pos = i;
            while eq_pos < bytes.len() && bytes[eq_pos].is_ascii_whitespace() {
                eq_pos += 1;
            }
            if eq_pos < bytes.len() && bytes[eq_pos] == b'=' {
                let mut v = eq_pos + 1;
                while v < bytes.len() && bytes[v].is_ascii_whitespace() {
                    v += 1;
                }
                let v_start = v;
                if v < bytes.len() && (bytes[v] == b'"' || bytes[v] == b'\'') {
                    let q = bytes[v];
                    v += 1;
                    while v < bytes.len() && bytes[v] != q {
                        v += 1;
                    }
                    if v < bytes.len() {
                        v += 1;
                    }
                    val_end = v;
                    val_slice = Some(&tag[v_start..val_end]);
                } else {
                    while v < bytes.len()
                        && !bytes[v].is_ascii_whitespace()
                        && bytes[v] != b'>'
                        && !(bytes[v] == b'/' && bytes.get(v + 1) == Some(&b'>'))
                    {
                        v += 1;
                    }
                    val_end = v;
                    val_slice = Some(&tag[v_start..val_end]);
                }
            }
            let attr_low = attr_name.to_ascii_lowercase();
            // Strip namespace prefix if present (e.g. `ev:onclick`, `xlink:href`)
            let local_attr = attr_low.rsplit(':').next().unwrap_or(attr_low.as_str());
            let is_event = local_attr.len() >= 3
                && local_attr.starts_with("on")
                && local_attr[2..].bytes().all(|b| b.is_ascii_alphabetic());
            let raw_attr_slice = &tag[attr_start..val_end];
            let is_dangerous = val_slice.is_some_and(has_dangerous_uri)
                || has_dangerous_uri(raw_attr_slice);
            if is_event || is_dangerous {
                removed = true;
            } else {
                // Normalize `/` attribute separator to a single space if it had no whitespace
                if !tag[sep_start..attr_start]
                    .bytes()
                    .any(|b| b.is_ascii_whitespace())
                {
                    out.push(' ');
                } else {
                    out.push_str(&tag[sep_start..attr_start]);
                }
                out.push_str(raw_attr_slice);
            }
            i = val_end;
        } else {
            let ch = tag[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    (out, removed)
}

fn sanitize_markup_inner(raw: &str, strip_foreign_object: bool) -> (String, bool) {
    let bytes = raw.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(len);
    let mut removed_any = false;
    let mut i = 0usize;

    while i < len {
        if bytes[i] == b'<' {
            // Find closing `>` respecting quoted attributes
            let mut gt = i + 1;
            let mut quote: u8 = 0;
            while gt < len {
                let b = bytes[gt];
                if quote != 0 {
                    if b == quote {
                        quote = 0;
                    }
                } else if b == b'"' || b == b'\'' {
                    quote = b;
                } else if b == b'>' {
                    break;
                }
                gt += 1;
            }
            let tag_end = (gt + 1).min(len);
            let tag_slice = &raw[i..tag_end];
            let inner = tag_slice.trim_start_matches('<').trim_start();
            let inner_low = inner.to_ascii_lowercase();
            // Strip optional XML namespace prefix on tag name (e.g. `svg:script`, `svg:foreignObject`)
            let tag_name_end = inner_low
                .find(|c: char| c.is_ascii_whitespace() || c == '>' || c == '/')
                .unwrap_or(inner_low.len());
            let local_tail = match inner_low[..tag_name_end].rfind(':') {
                Some(colon) => &inner_low[colon + 1..],
                None => &inner_low,
            };

            // Paired dangerous blocks: <script>, <iframe>, <object>, and <foreignObject>
            let paired_block: Option<&[u8]> = if markup_tag_matches(local_tail, "script") {
                Some(b"script")
            } else if markup_tag_matches(local_tail, "iframe") {
                Some(b"iframe")
            } else if markup_tag_matches(local_tail, "object") {
                Some(b"object")
            } else if strip_foreign_object && markup_tag_matches(local_tail, "foreignobject") {
                Some(b"foreignobject")
            } else {
                None
            };
            if let Some(block_name) = paired_block {
                removed_any = true;
                // Self-closing tag (e.g. `<script/>` or `<foreignObject/>`)
                let is_self_closing = tag_slice.trim_end().ends_with("/>");
                if is_self_closing {
                    i = tag_end;
                    continue;
                }
                // Find matching `</...block_name>` (handles optional namespace prefix like `</svg:script>`)
                let mut search_pos = tag_end;
                let mut closed_to = None;
                while let Some(rel) = find_ascii_ci(&bytes[search_pos..], b"</") {
                    let close_start = search_pos + rel + 2;
                    let Some(gt_rel) = raw[close_start..].find('>') else {
                        break;
                    };
                    let close_inner = raw[close_start..close_start + gt_rel]
                        .trim()
                        .to_ascii_lowercase();
                    let close_local = close_inner.rsplit(':').next().unwrap_or(close_inner.as_str());
                    if close_local.as_bytes() == block_name {
                        closed_to = Some(close_start + gt_rel + 1);
                        break;
                    }
                    search_pos = close_start + gt_rel + 1;
                }
                i = closed_to.unwrap_or(len);
                continue;
            }

            // Dangerous void tags: <embed>, <base>, or <meta http-equiv="refresh">
            if markup_tag_matches(local_tail, "embed") || markup_tag_matches(local_tail, "base") {
                removed_any = true;
                i = tag_end;
                continue;
            }
            if markup_tag_matches(local_tail, "meta")
                && inner_low.contains("http-equiv")
                && inner_low.contains("refresh")
            {
                removed_any = true;
                i = tag_end;
                continue;
            }

            if !inner.starts_with('/') && !inner.starts_with('!') && !inner.starts_with('?') {
                let (cleaned_tag, tag_removed) = strip_inline_js_attrs_inner(tag_slice);
                if tag_removed {
                    removed_any = true;
                }
                out.push_str(&cleaned_tag);
            } else {
                out.push_str(tag_slice);
            }
            i = tag_end;
        } else {
            let next_lt = raw[i..].find('<').map(|p| i + p).unwrap_or(len);
            out.push_str(&raw[i..next_lt]);
            i = next_lt;
        }
    }
    (out, removed_any)
}

/// Returns `true` if a full SVG document contains any active/dangerous content
/// (`<script>`, `<foreignObject>`, `<iframe>`, `<object>`, `<embed>`, `<base>`,
/// `on*` event handlers including `/`-delimited attributes, or `javascript:`/`vbscript:`/`data:text/html` URIs).
fn svg_has_active_content(raw: &str) -> bool {
    let (_, removed) = sanitize_markup_inner(raw, true);
    removed
}

/// Sanitize a full SVG document (never truncated to 4 KiB): strips `<script>`,
/// `<foreignObject>`, `<iframe>`, `<object>`, `<embed>`, `<base>`, `on*` event handlers,
/// and dangerous `javascript:`/`vbscript:`/`data:text/html` URIs (including entity-encoded forms).
pub fn sanitize_svg(raw: &str) -> String {
    sanitize_markup_inner(raw, true).0
}

/// Sanitize an offline HTML web archive before persisting it to disk:
/// - Strips `<script>...</script>`, `<iframe>...</iframe>`, `<object>...</object>`, `<foreignObject>...</foreignObject>` blocks completely
/// - Strips `<embed ...>`, `<base ...>`, and `<meta ... http-equiv="refresh" ...>` tags
/// - Strips inline `on[a-z]+=` JS event handler attributes (including `/` delimiters like `<img/onload=...>`)
/// - Neutralizes `javascript:`, `vbscript:`, and `data:text/html` URIs (including HTML entity-encoded variants)
pub fn sanitize_web_archive_html(raw: &str) -> String {
    sanitize_markup_inner(raw, true).0
}

/// Decode and magic-validate an optional cover/preview screenshot (`png`/`jpg`/`webp`/`gif`, <= 4 MiB).
pub fn decode_validated_cover_image(
    raw_b64: &str,
) -> Result<(Vec<u8>, String), (u16, &'static str, String)> {
    let trimmed = raw_b64.trim();
    if trimmed.is_empty() {
        return Err((400, "bad_request", "封面数据为空".into()));
    }
    let payload = if let Some(rest) = trimmed.strip_prefix("data:") {
        let Some((_, data)) = rest.split_once(',') else {
            return Err((400, "bad_request", "封面 dataUrl 缺少逗号分隔符".into()));
        };
        data.trim()
    } else {
        trimmed
    };
    let decoded = decode_base64_capped(
        payload,
        MAX_COLLECT_COVER_BYTES,
        "封面截图超过 4 MiB 上限",
        "封面 Base64 解码失败",
    )?;
    if decoded.is_empty() || decoded.len() > MAX_COLLECT_COVER_BYTES {
        return Err((413, "payload_too_large", "封面截图超过 4 MiB 上限".into()));
    }
    match detect_valid_upload_magic(&decoded) {
        Some((ext @ ("png" | "jpg" | "webp" | "gif"), _)) => Ok((decoded, ext.to_string())),
        _ => Err((
            400,
            "invalid_media_magic",
            "封面截图魔数非法（仅允许 PNG/JPEG/WebP/GIF）".into(),
        )),
    }
}

/// Normalize and validate `1..=32` `#RGB` / `#RRGGBB` hex colors into uppercase `#RRGGBB`.
pub fn normalize_hex_palette_colors(raw: &[String]) -> Result<Vec<String>, (u16, &'static str, String)> {
    let mut out = Vec::new();
    for item in raw {
        let s = item.trim();
        let Some(hex) = s.strip_prefix('#') else {
            return Err((400, "bad_request", format!("色板颜色格式非法：{item:?}")));
        };
        let norm = match hex.len() {
            3 if hex.bytes().all(|b| b.is_ascii_hexdigit()) => {
                let b = hex.as_bytes();
                format!(
                    "#{}{}{}{}{}{}",
                    b[0] as char, b[0] as char, b[1] as char, b[1] as char, b[2] as char, b[2] as char
                )
                .to_ascii_uppercase()
            }
            6 if hex.bytes().all(|b| b.is_ascii_hexdigit()) => {
                format!("#{}", hex.to_ascii_uppercase())
            }
            _ => {
                return Err((
                    400,
                    "bad_request",
                    format!("色板颜色必须为 #RGB 或 #RRGGBB：{item:?}"),
                ));
            }
        };
        if !out.contains(&norm) {
            out.push(norm);
        }
        if out.len() > 32 {
            return Err((400, "bad_request", "色板颜色数量不能超过 32 个".into()));
        }
    }
    if out.is_empty() {
        return Err((400, "bad_request", "色板至少需要 1 个有效 #RRGGBB 颜色".into()));
    }
    Ok(out)
}

fn first_nonempty_str(map: &serde_json::Map<String, Value>, keys: &[&str]) -> Option<String> {
    for &k in keys {
        if let Some(s) = map.get(k).and_then(Value::as_str) {
            if !s.trim().is_empty() {
                return Some(s.to_string());
            }
        }
    }
    // Fallback to any present string (even empty) if all keys were empty strings
    for &k in keys {
        if let Some(s) = map.get(k).and_then(Value::as_str) {
            return Some(s.to_string());
        }
    }
    None
}

fn first_nonnull_value(map: &serde_json::Map<String, Value>, keys: &[&str]) -> Option<Value> {
    for &k in keys {
        if let Some(v) = map.get(k) {
            if !v.is_null() {
                return Some(v.clone());
            }
        }
    }
    None
}

fn first_string_vec(map: &serde_json::Map<String, Value>, keys: &[&str]) -> Vec<String> {
    for &k in keys {
        if let Some(arr) = map.get(k).and_then(Value::as_array) {
            return arr
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect();
        }
    }
    Vec::new()
}

pub fn parse_collect_asset_request(
    body: &[u8],
) -> Result<CollectAssetRequest, (u16, &'static str, String)> {
    if body.is_empty() {
        return Err((400, "bad_request", "请求体不能为空".into()));
    }
    let root_val: Value = serde_json::from_slice(body)
        .map_err(|e| (400, "bad_request", format!("JSON 解析失败：{e}")))?;
    let Some(obj) = root_val.as_object() else {
        return Err((400, "bad_request", "请求体必须是 JSON 对象".into()));
    };

    let raw_kind = first_nonempty_str(obj, &["kind", "payloadKind", "payload_kind"])
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    if raw_kind.is_empty() {
        return Err((400, "bad_request", "缺少 kind / payload_kind 字段".into()));
    }

    let cover_raw = first_nonempty_str(
        obj,
        &[
            "coverBase64",
            "cover_base64",
            "previewDataBase64",
            "preview_data_base64",
        ],
    );
    let cover_bytes = match cover_raw.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => Some(decode_validated_cover_image(raw)?),
        None => None,
    };

    let code_lang = first_nonempty_str(obj, &["codeLang", "code_lang", "lang"])
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.to_ascii_lowercase());
    let url = first_nonempty_str(obj, &["url", "pageUrl", "page_url"])
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let mut body_text = first_nonempty_str(obj, &["bodyText", "body_text", "text", "content"])
        .unwrap_or_default();
    let parsed_body_json = first_nonnull_value(obj, &["bodyJson", "body_json"]);
    let parsed_colors = first_string_vec(obj, &["colors"]);
    let parsed_title = first_nonempty_str(obj, &["title", "name"]);
    let parsed_annotation = first_nonempty_str(obj, &["annotation"]);
    let parsed_folder_id = first_nonempty_str(obj, &["folderId", "folder_id"])
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let parsed_folder_ids = first_string_vec(obj, &["folderIds", "folder_ids"]);
    let parsed_tags = first_string_vec(obj, &["tags"]);

    let (payload_kind, colors, body_json_str) = match raw_kind.as_str() {
        "bookmark" | "web_bookmark" => {
            let Some(ref u) = url else {
                return Err((400, "bad_request", "书签采集必须提供有效 http/https URL".into()));
            };
            let ul = u.to_ascii_lowercase();
            if !(ul.starts_with("http://") || ul.starts_with("https://")) {
                return Err((400, "bad_request", "书签 URL 仅支持 http:// 或 https://".into()));
            }
            if body_text.is_empty() {
                body_text = u.clone();
            }
            let bj = parsed_body_json.and_then(|v| match v {
                Value::Null => None,
                Value::String(s) => Some(s),
                other => serde_json::to_string(&other).ok(),
            });
            ("web_bookmark".to_string(), Vec::new(), bj)
        }
        "snippet" | "markdown_note" | "code_snippet" | "prompt_template" => {
            if body_text.trim().is_empty() {
                return Err((400, "bad_request", "片段采集正文 bodyText 不能为空".into()));
            }
            if body_text.len() > MAX_COLLECT_SNIPPET_BYTES {
                return Err((
                    413,
                    "payload_too_large",
                    "文本片段超过 512 KiB 上限".into(),
                ));
            }
            let is_prompt =
                raw_kind == "prompt_template" || !trove_core::extract_prompt_vars(&body_text).is_empty();
            let is_code = raw_kind == "code_snippet"
                || code_lang
                    .as_deref()
                    .is_some_and(|l| !matches!(l, "markdown" | "md" | "text" | "txt" | "plain"));
            let canon_kind = if is_code {
                "code_snippet"
            } else if is_prompt {
                "prompt_template"
            } else {
                "markdown_note"
            };
            let bj = parsed_body_json.and_then(|v| match v {
                Value::Null => None,
                Value::String(s) => Some(s),
                other => serde_json::to_string(&other).ok(),
            });
            (canon_kind.to_string(), Vec::new(), bj)
        }
        "palette" => {
            let mut raw_colors = parsed_colors;
            let decoded_bj: Option<Value> = parsed_body_json.and_then(|bj| match bj {
                Value::Null => None,
                Value::String(s) => serde_json::from_str::<Value>(&s).ok(),
                other => Some(other),
            });
            if raw_colors.is_empty() {
                if let Some(arr) = decoded_bj
                    .as_ref()
                    .and_then(|v| v.get("colors"))
                    .and_then(Value::as_array)
                {
                    for item in arr {
                        if let Some(s) = item.as_str() {
                            raw_colors.push(s.to_string());
                        }
                    }
                }
            }
            let norm_colors = normalize_hex_palette_colors(&raw_colors)?;
            if body_text.is_empty() {
                body_text = norm_colors.join(" ");
            }
            // Merge/preserve client-supplied metadata (`cssVariables`, `sourceUrl`, `extractedAt`, etc.)
            // alongside normalized `colors` instead of discarding `body_json`.
            let mut merged = match decoded_bj {
                Some(Value::Object(map)) => map,
                _ => serde_json::Map::new(),
            };
            merged.insert("colors".to_string(), json!(norm_colors));
            if !merged.contains_key("sourceUrl") {
                if let Some(ref u) = url {
                    merged.insert("sourceUrl".to_string(), json!(u));
                }
            }
            let bj = Some(Value::Object(merged).to_string());
            ("palette".to_string(), norm_colors, bj)
        }
        other => {
            return Err((
                400,
                "bad_request",
                format!("不支持的轻量采集类型：{other}（仅支持 bookmark/snippet/palette）"),
            ));
        }
    };

    let title = parsed_title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| url.clone())
        .unwrap_or_else(|| match payload_kind.as_str() {
            "web_bookmark" => "Web Bookmark".to_string(),
            "palette" => "Color Palette".to_string(),
            "prompt_template" => "Prompt Template".to_string(),
            "code_snippet" => "Code Snippet".to_string(),
            _ => "Note Snippet".to_string(),
        });

    Ok(CollectAssetRequest {
        payload_kind,
        title,
        url,
        body_text,
        body_json: body_json_str,
        colors,
        code_lang,
        annotation: parsed_annotation,
        folder_id: parsed_folder_id,
        folder_ids: parsed_folder_ids,
        tags: parsed_tags,
        cover_bytes,
    })
}

#[derive(Deserialize)]
struct CollectUploadJsonBody {
    #[serde(default)]
    kind: Option<String>,
    #[serde(default, rename = "dataBase64", alias = "data_base64", alias = "base64")]
    data_base64: Option<String>,
    #[serde(default, rename = "dataUrl", alias = "data_url")]
    data_url: Option<String>,
    #[serde(default)]
    filename: Option<String>,
    #[serde(default, rename = "mimeType", alias = "mime_type")]
    mime_type: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default, rename = "pageUrl", alias = "page_url", alias = "url")]
    page_url: Option<String>,
    #[serde(default)]
    annotation: Option<String>,
    #[serde(default, rename = "folderId", alias = "folder_id")]
    folder_id: Option<String>,
    #[serde(default, rename = "folderIds", alias = "folder_ids")]
    folder_ids: Vec<String>,
    #[serde(default)]
    tags: Vec<String>,
    #[serde(
        default,
        rename = "coverBase64",
        alias = "cover_base64",
        alias = "previewDataBase64",
        alias = "preview_data_base64"
    )]
    cover_base64: Option<String>,
}

pub fn parse_collect_upload_request(
    headers: &HashMap<String, String>,
    body: &[u8],
) -> Result<CollectUploadRequest, (u16, &'static str, String)> {
    if body.is_empty() {
        return Err((400, "empty_upload", "上传内容不能为空".into()));
    }
    let ct = headers
        .get("content-type")
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    let is_json = ct.contains("application/json") || (ct.is_empty() && body.first() == Some(&b'{'));

    let (
        raw_bytes,
        kind_hint,
        filename,
        mime_hint,
        title,
        page_url,
        annotation,
        folder_id,
        folder_ids,
        tags,
        cover_raw,
    ) = if is_json {
        let parsed: CollectUploadJsonBody = serde_json::from_slice(body)
            .map_err(|e| (400, "bad_request", format!("上传 JSON 解析失败：{e}")))?;
        let (b64_payload, url_mime) = if let Some(ref du) = parsed.data_url {
            let s = du.trim();
            let Some(rest) = s.strip_prefix("data:") else {
                return Err((400, "bad_request", "非法 dataUrl 格式".into()));
            };
            let Some((meta, data)) = rest.split_once(',') else {
                return Err((400, "bad_request", "dataUrl 缺少逗号分隔符".into()));
            };
            let m = meta.split(';').next().unwrap_or("").trim().to_string();
            (data.trim(), if m.is_empty() { None } else { Some(m) })
        } else if let Some(ref b64) = parsed.data_base64 {
            (b64.trim(), None)
        } else {
            return Err((400, "bad_request", "缺少 dataBase64 或 dataUrl 字段".into()));
        };
        let decoded = decode_base64_capped(
            b64_payload,
            MAX_UPLOAD_RAW_BYTES,
            "上传文件超过 16 MiB 上限",
            "Base64 解码失败",
        )?;
        (
            decoded,
            parsed.kind.unwrap_or_default(),
            parsed.filename.unwrap_or_default(),
            parsed.mime_type.or(url_mime).unwrap_or_default(),
            parsed.title,
            parsed.page_url,
            parsed.annotation,
            parsed.folder_id,
            parsed.folder_ids,
            parsed.tags,
            parsed.cover_base64,
        )
    } else {
        let fname = headers
            .get("x-trove-filename")
            .map(|s| percent_decode(s))
            .unwrap_or_default();
        let kind_hdr = headers
            .get("x-trove-kind")
            .map(|s| percent_decode(s))
            .unwrap_or_default();
        let title = headers.get("x-trove-title").map(|s| percent_decode(s));
        let page_url = headers.get("x-trove-page-url").map(|s| percent_decode(s));
        let folder_id = headers
            .get("x-trove-folder-id")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let tags: Vec<String> = headers
            .get("x-trove-tags")
            .map(|s| {
                percent_decode(s)
                    .split(',')
                    .map(|t| t.trim().to_string())
                    .filter(|t| !t.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        (
            body.to_vec(),
            kind_hdr,
            fname,
            ct.split(';').next().unwrap_or("").trim().to_string(),
            title,
            page_url,
            None,
            folder_id,
            Vec::new(),
            tags,
            None,
        )
    };

    if raw_bytes.is_empty() {
        return Err((400, "empty_upload", "解码后文件为空".into()));
    }
    if raw_bytes.len() > MAX_UPLOAD_RAW_BYTES {
        return Err((413, "payload_too_large", "上传文件超过 16 MiB 上限".into()));
    }

    let cover_bytes = match cover_raw.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => Some(decode_validated_cover_image(raw)?),
        None => None,
    };

    // Exclusive sanitized HTML offline web-archive pathway:
    // ONLY allowed when `kind == "web_archive"` AND `mimeType` is `text/html` (or `application/xhtml+xml`).
    let kind_low = kind_hint.trim().to_ascii_lowercase();
    let mime_low = mime_hint.trim().to_ascii_lowercase();
    if kind_low == "web_archive"
        && (mime_low.starts_with("text/html") || mime_low.starts_with("application/xhtml+xml"))
    {
        // Reject disguised binary executables immediately
        if is_executable_magic(&raw_bytes) {
            return Err((
                400,
                "invalid_media_magic",
                "拒绝上传：web_archive 载荷疑似二进制可执行文件".into(),
            ));
        }
        let html_str = std::str::from_utf8(&raw_bytes)
            .map_err(|_| (400, "bad_request", "web_archive HTML 必须是合法 UTF-8".into()))?;
        let sanitized = sanitize_web_archive_html(html_str);
        let plain_text =
            trove_core::meta_probe_p34::strip_xml_dtd_and_extract_text(&sanitized, 256 * 1024);
        let final_filename = if filename.trim().is_empty() {
            "archive.html".to_string()
        } else {
            filename.trim().to_string()
        };
        return Ok(CollectUploadRequest {
            bytes: sanitized.into_bytes(),
            filename: final_filename,
            detected_ext: "html".to_string(),
            mime_type: "text/html".to_string(),
            title,
            page_url,
            annotation,
            folder_id,
            folder_ids,
            tags,
            is_web_archive: true,
            cover_bytes,
            extracted_web_text: if plain_text.is_empty() {
                None
            } else {
                Some(plain_text)
            },
        });
    }

    let Some((detected_ext, detected_mime)) = detect_valid_upload_magic(&raw_bytes) else {
        return Err((
            400,
            "invalid_media_magic",
            "拒绝上传：文件魔数未通过安全媒体格式校验（禁止可执行文件/脚本/未知二进制）".into(),
        ));
    };
    let raw_bytes = if detected_ext == "svg" {
        match std::str::from_utf8(&raw_bytes) {
            Ok(s) => sanitize_svg(s).into_bytes(),
            Err(_) => {
                return Err((
                    400,
                    "invalid_media_magic",
                    "拒绝上传：SVG 必须是合法 UTF-8".into(),
                ));
            }
        }
    } else {
        raw_bytes
    };

    let final_filename = if filename.trim().is_empty() {
        format!("capture.{detected_ext}")
    } else {
        filename.trim().to_string()
    };
    let final_mime = if mime_hint.trim().is_empty() {
        detected_mime.to_string()
    } else {
        mime_hint
    };

    Ok(CollectUploadRequest {
        bytes: raw_bytes,
        filename: final_filename,
        detected_ext: detected_ext.to_string(),
        mime_type: final_mime,
        title,
        page_url,
        annotation,
        folder_id,
        folder_ids,
        tags,
        is_web_archive: false,
        cover_bytes,
        extracted_web_text: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[derive(Default)]
    struct DummyBackend {
        collect_started: Option<mpsc::Sender<mpsc::Sender<()>>>,
    }

    impl IngestHttpBackend for DummyBackend {
        fn library_snapshot(&self) -> Option<Value> {
            Some(json!({"name": "DemoLib", "aliveCount": 42, "engine": "trove-native"}))
        }
        fn folders_snapshot(&self) -> Option<Value> {
            Some(json!({"flat": [{"id": "F1", "name": "Inbox", "depth": 0}], "tree": []}))
        }
        fn handle_collect(&self, req: CollectRequest) -> Result<Value, (u16, &'static str, String)> {
            if let Some(started) = &self.collect_started {
                let (resume, wait) = mpsc::channel();
                started.send(resume).unwrap();
                wait.recv().unwrap();
            }
            Ok(json!({"imported": req.items.len(), "ids": ["IT1"], "skipped": [], "notes": []}))
        }
        fn handle_semantic_search(
            &self,
            req: SemanticSearchRequest,
        ) -> Result<Value, (u16, String, String)> {
            Ok(json!({
                "query": req.query,
                "negativeQuery": req.negative_query,
                "items": [{"id": "IT1", "score": 0.91, "name": "sunset", "ext": "jpg"}],
                "returned": 1,
            }))
        }
    }

    fn raw_http(port: u16, req: &str) -> String {
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        s.write_all(req.as_bytes()).unwrap();
        let mut out = String::new();
        let _ = s.read_to_string(&mut out);
        out
    }

    #[test]
    fn loopback_security_guards_and_zero_cors_and_allowlist() {
        let srv = LoopbackHttpServer::start(
            0,
            0,
            Some("secret-token-123".into()),
            Arc::new(DummyBackend::default()),
        )
        .unwrap();
        let p = srv.port();

        // 1. Valid health (no CORS headers, Connection: close)
        let r = raw_http(p, &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"));
        assert!(r.starts_with("HTTP/1.1 200 OK"), "{r}");
        assert!(r.contains("Connection: close"), "{r}");
        assert!(!r.to_ascii_lowercase().contains("access-control-allow"), "{r}");
        assert!(r.contains("\"engine\":\"trove-native\""), "{r}");
        assert!(r.contains("\"tokenRequired\":true"), "{r}");
        assert!(r.contains("\"authenticated\":false"), "{r}");

        // 2. Spoofed Host -> 403
        let r = raw_http(p, "GET /api/health HTTP/1.1\r\nHost: evil.com\r\n\r\n");
        assert!(r.starts_with("HTTP/1.1 403"), "{r}");

        // 3. Missing Host -> 403
        let r = raw_http(p, "GET /api/health HTTP/1.1\r\n\r\n");
        assert!(r.starts_with("HTTP/1.1 403"), "{r}");

        // 4. Spoofed Origin -> 403
        let r = raw_http(
            p,
            &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: https://evil.com\r\n\r\n"),
        );
        assert!(r.starts_with("HTTP/1.1 403"), "{r}");

        // 5. Sec-Fetch-Site: cross-site -> 403
        let r = raw_http(
            p,
            &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nSec-Fetch-Site: cross-site\r\n\r\n"),
        );
        assert!(r.starts_with("HTTP/1.1 403"), "{r}");

        // 6. Chrome extension Origin allowed, missing token -> 401 on /api/library
        let r = raw_http(
            p,
            &format!(
                "GET /api/library HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdef\r\n\r\n"
            ),
        );
        assert!(r.starts_with("HTTP/1.1 401"), "{r}");

        // 7. With valid token -> 200 on /api/library
        let r = raw_http(
            p,
            &format!(
                "GET /api/library HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdef\r\nX-Trove-Token: secret-token-123\r\n\r\n"
            ),
        );
        assert!(r.starts_with("HTTP/1.1 200"), "{r}");
        assert!(r.contains("DemoLib"), "{r}");

        // 8. Disallowed routes (/api/stats, /api/shutdown) -> 404
        for bad_route in ["GET /api/stats", "POST /api/shutdown"] {
            let r = raw_http(
                p,
                &format!("{bad_route} HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nX-Trove-Token: secret-token-123\r\n\r\n"),
            );
            assert!(r.starts_with("HTTP/1.1 404"), "{bad_route} -> {r}");
        }

        // 9. Transfer-Encoding: chunked rejected -> 400
        let r = raw_http(
            p,
            &format!(
                "POST /api/collect HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nTransfer-Encoding: chunked\r\nX-Trove-Token: secret-token-123\r\n\r\n0\r\n\r\n"
            ),
        );
        assert!(r.starts_with("HTTP/1.1 400"), "{r}");

        // 10. Oversized header (> 16 KiB) -> 431
        let big_hdr = "X-Pad: ".to_string() + &"a".repeat(17 * 1024);
        let r = raw_http(
            p,
            &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n{big_hdr}\r\n\r\n"),
        );
        assert!(r.starts_with("HTTP/1.1 431"), "{r}");

        drop(srv);
    }

    #[test]
    fn collect_limit_keeps_health_available_during_two_imports() {
        let (started, pending) = mpsc::channel();
        let srv = LoopbackHttpServer::start(
            0,
            0,
            None,
            Arc::new(DummyBackend {
                collect_started: Some(started),
            }),
        )
        .unwrap();
        let p = srv.port();
        let body = r#"{"items":[{"url":"https://example.com/1.png"}]}"#;
        let post_req = format!(
            "POST /api/collect HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );

        let r1_req = post_req.clone();
        let r2_req = post_req.clone();
        let h1 = thread::spawn(move || raw_http(p, &r1_req));
        let h2 = thread::spawn(move || raw_http(p, &r2_req));
        let first = pending.recv_timeout(Duration::from_secs(5)).unwrap();
        let second = pending.recv_timeout(Duration::from_secs(5)).unwrap();

        // Both imports are still running when the third request and the health check arrive.
        let r3 = raw_http(p, &post_req);
        assert!(r3.starts_with("HTTP/1.1 429"), "expected 429, got: {r3}");

        let rh = raw_http(p, &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"));
        assert!(rh.starts_with("HTTP/1.1 200"), "{rh}");
        first.send(()).unwrap();
        second.send(()).unwrap();

        assert!(h1.join().unwrap().starts_with("HTTP/1.1 200"));
        assert!(h2.join().unwrap().starts_with("HTTP/1.1 200"));
        drop(srv);
    }

    struct V2Backend;
    impl IngestHttpBackend for V2Backend {
        fn library_snapshot(&self) -> Option<Value> {
            Some(json!({"name": "V2Lib", "aliveCount": 5}))
        }
        fn folders_snapshot(&self) -> Option<Value> {
            Some(json!({"flat": [], "tree": []}))
        }
        fn handle_collect(&self, _req: CollectRequest) -> Result<Value, (u16, &'static str, String)> {
            Ok(json!({"imported": 0}))
        }
        fn tags_snapshot(&self, query: Option<&str>, limit: usize) -> Option<Value> {
            let all = vec![("anime", 12), ("animal", 5), ("portrait", 30)];
            let q = query.unwrap_or("").to_lowercase();
            let filtered: Vec<Value> = all
                .into_iter()
                .filter(|(n, _)| q.is_empty() || n.contains(&q))
                .take(limit)
                .map(|(n, c)| json!({"name": n, "count": c}))
                .collect();
            Some(json!({"tags": filtered, "total": filtered.len()}))
        }
        fn handle_collect_check(
            &self,
            req: CollectCheckRequest,
        ) -> Result<Value, (u16, &'static str, String)> {
            let hit = req.urls.iter().any(|u| u.contains("dup.png"));
            Ok(json!({
                "matches": if hit { vec![json!({"url": "https://ex.com/dup.png", "exists": true, "itemId": "IT99", "name": "dup"})] } else { vec![] },
                "existingUrls": if hit { vec!["https://ex.com/dup.png"] } else { vec![] },
                "existingSha256s": [],
            }))
        }
        fn handle_collect_upload(
            &self,
            req: CollectUploadRequest,
        ) -> Result<Value, (u16, &'static str, String)> {
            Ok(json!({
                "imported": ["UP001"],
                "itemId": "UP001",
                "duplicate": false,
                "count": 1,
                "ext": req.detected_ext,
                "bytes": req.bytes.len(),
            }))
        }
    }

    #[test]
    fn v080_http_loopback_v2_tags_check_upload_and_magic_guard() {
        let srv = LoopbackHttpServer::start(0, 0, None, Arc::new(V2Backend)).unwrap();
        let p = srv.port();

        // 1. Health advertises v0.8.0 capabilities
        let rh = raw_http(p, &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"));
        assert!(rh.starts_with("HTTP/1.1 200 OK"), "{rh}");
        assert!(rh.contains("\"collect_upload\""), "{rh}");
        assert!(rh.contains("\"collect_check\""), "{rh}");

        // 2. GET /api/tags?q=ani&limit=1
        let rt = raw_http(
            p,
            &format!("GET /api/tags?q=ani&limit=1 HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"),
        );
        assert!(rt.starts_with("HTTP/1.1 200 OK"), "{rt}");
        assert!(rt.contains("\"anime\""), "{rt}");
        assert!(!rt.contains("\"portrait\""), "{rt}");

        // 3. POST /api/collect/check
        let ck_body = r#"{"urls":["https://ex.com/dup.png"]}"#;
        let rc = raw_http(
            p,
            &format!(
                "POST /api/collect/check HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{ck_body}",
                ck_body.len()
            ),
        );
        assert!(rc.starts_with("HTTP/1.1 200 OK"), "{rc}");
        assert!(rc.contains("\"IT99\""), "{rc}");

        // 4. POST /api/collect/upload valid PNG via dataBase64 -> 200
        let png_b64 = base64::engine::general_purpose::STANDARD
            .encode(&[0x89u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]);
        let up_ok = json!({"dataBase64": png_b64, "filename": "clip.png", "tags": ["shot"]}).to_string();
        let ru = raw_http(
            p,
            &format!(
                "POST /api/collect/upload HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{up_ok}",
                up_ok.len()
            ),
        );
        assert!(ru.starts_with("HTTP/1.1 200 OK"), "{ru}");
        assert!(ru.contains("\"UP001\""), "{ru}");

        // 5. POST /api/collect/upload rejects spoofed PE/ELF/script executable -> 400 invalid_media_magic
        let exe_b64 = base64::engine::general_purpose::STANDARD.encode(b"MZ\x90\x00evil.exe");
        let up_bad = json!({"dataBase64": exe_b64, "filename": "fake.png"}).to_string();
        let rbad = raw_http(
            p,
            &format!(
                "POST /api/collect/upload HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{up_bad}",
                up_bad.len()
            ),
        );
        assert!(rbad.starts_with("HTTP/1.1 400"), "{rbad}");
        assert!(rbad.contains("invalid_media_magic"), "{rbad}");

        // 6. Reject SVG containing <script>
        let svg_xss = base64::engine::general_purpose::STANDARD
            .encode(b"<svg xmlns='http://www.w3.org/2000/svg'><script>alert(1)</script></svg>");
        let up_xss = json!({"dataBase64": svg_xss, "filename": "xss.svg"}).to_string();
        let rxss = raw_http(
            p,
            &format!(
                "POST /api/collect/upload HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{up_xss}",
                up_xss.len()
            ),
        );
        assert!(rxss.starts_with("HTTP/1.1 400"), "{rxss}");

        drop(srv);
    }

    #[test]
    fn semantic_search_endpoint_guards_and_discovery_file_lifecycle() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let state_dir = std::env::temp_dir().join(format!(
            "trove_ingest_disc_{}_{nanos}",
            std::process::id()
        ));
        let srv = LoopbackHttpServer::start_with_state_dir(
            0,
            0,
            Some("tok-xyz".into()),
            Some(state_dir.clone()),
            Arc::new(DummyBackend::default()),
        )
        .unwrap();
        let p = srv.port();

        // 1. Discovery file written with pid, port, authRequired, token
        let disc = read_runtime_discovery(&state_dir).expect("ingest-runtime.json must exist");
        assert_eq!(disc.pid, std::process::id());
        assert_eq!(disc.port, p);
        assert!(disc.auth_required);
        assert_eq!(disc.token.as_deref(), Some("tok-xyz"));

        // 2. Health advertises semantic_search alongside v0.8.0 capabilities
        let rh = raw_http(
            p,
            &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"),
        );
        assert!(rh.starts_with("HTTP/1.1 200 OK"), "{rh}");
        assert!(rh.contains("\"semantic_search\""), "{rh}");
        assert!(rh.contains("\"collect_upload\""), "{rh}");

        // 3. Unauthenticated semantic search -> 401
        let body = r#"{"query":"golden sunset","limit":10}"#;
        let r = raw_http(
            p,
            &format!(
                "POST /api/ai/semantic-search HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            ),
        );
        assert!(r.starts_with("HTTP/1.1 401"), "{r}");

        // 4. Cross-site Sec-Fetch-Site -> 403
        let r = raw_http(
            p,
            &format!(
                "POST /api/ai/semantic-search HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nSec-Fetch-Site: cross-site\r\nX-Trove-Token: tok-xyz\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            ),
        );
        assert!(r.starts_with("HTTP/1.1 403"), "{r}");

        // 5. GET on /api/ai/semantic-search -> 405
        let r = raw_http(
            p,
            &format!(
                "GET /api/ai/semantic-search HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nX-Trove-Token: tok-xyz\r\n\r\n"
            ),
        );
        assert!(r.starts_with("HTTP/1.1 405"), "{r}");

        // 6. Empty query -> 400
        let empty_body = r#"{"query":"   "}"#;
        let r = raw_http(
            p,
            &format!(
                "POST /api/ai/semantic-search HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nX-Trove-Token: tok-xyz\r\nContent-Length: {}\r\n\r\n{empty_body}",
                empty_body.len()
            ),
        );
        assert!(r.starts_with("HTTP/1.1 400"), "{r}");

        // 7. Valid POST -> 200 + zero CORS
        let r = raw_http(
            p,
            &format!(
                "POST /api/ai/semantic-search HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nX-Trove-Token: tok-xyz\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            ),
        );
        assert!(r.starts_with("HTTP/1.1 200 OK"), "{r}");
        assert!(!r.to_ascii_lowercase().contains("access-control-allow"), "{r}");
        assert!(r.contains("\"IT1\""), "{r}");
        assert!(r.contains("\"sunset\""), "{r}");

        // 8. Clearing token updates discovery file
        srv.set_token(None);
        let disc2 = read_runtime_discovery(&state_dir).unwrap();
        assert!(!disc2.auth_required);
        assert!(disc2.token.is_none());

        // 9. Drop cleans up ingest-runtime.json automatically
        drop(srv);
        assert!(!runtime_discovery_path(&state_dir).exists());
        let _ = fs::remove_dir_all(&state_dir);
    }

    #[test]
    fn phase4_loopback_collect_v3_asset_and_sanitized_web_archive() {
        struct V3Backend {
            last_asset: Mutex<Option<CollectAssetRequest>>,
            last_upload: Mutex<Option<CollectUploadRequest>>,
        }
        impl IngestHttpBackend for V3Backend {
            fn library_snapshot(&self) -> Option<Value> {
                Some(json!({"name": "P4Lib", "aliveCount": 3}))
            }
            fn folders_snapshot(&self) -> Option<Value> {
                Some(json!({"flat": [], "tree": []}))
            }
            fn handle_collect(&self, _req: CollectRequest) -> Result<Value, (u16, &'static str, String)> {
                Ok(json!({"imported": 0}))
            }
            fn handle_collect_asset(
                &self,
                req: CollectAssetRequest,
            ) -> Result<Value, (u16, &'static str, String)> {
                let kind = req.payload_kind.clone();
                let colors = req.colors.clone();
                let has_cover = req.cover_bytes.is_some();
                *self.last_asset.lock().unwrap() = Some(req);
                Ok(json!({"id": "V_NEW", "payloadKind": kind, "colors": colors, "hasCover": has_cover}))
            }
            fn handle_collect_upload(
                &self,
                req: CollectUploadRequest,
            ) -> Result<Value, (u16, &'static str, String)> {
                let is_wa = req.is_web_archive;
                let html = String::from_utf8_lossy(&req.bytes).into_owned();
                let web_txt = req.extracted_web_text.clone();
                *self.last_upload.lock().unwrap() = Some(req);
                Ok(json!({"imported": 1, "isWebArchive": is_wa, "html": html, "webText": web_txt}))
            }
        }

        let backend = Arc::new(V3Backend {
            last_asset: Mutex::new(None),
            last_upload: Mutex::new(None),
        });
        let srv = LoopbackHttpServer::start(0, 0, None, backend.clone()).unwrap();
        let p = srv.port();

        // 1. GET /api/health advertises all 4 v3 capabilities
        let rh = raw_http(p, &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"));
        assert!(rh.starts_with("HTTP/1.1 200 OK"), "{rh}");
        for cap in ["collect_bookmark", "collect_snippet", "collect_palette", "collect_archive"] {
            assert!(rh.contains(cap), "health must advertise {cap}: {rh}");
        }

        // 2. POST /api/collect/asset — bookmark with PNG previewDataBase64 (extension alias)
        let png_b64 = base64::engine::general_purpose::STANDARD
            .encode(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01");
        let bm_body = json!({
            "kind": "web_bookmark",
            "title": "Rust Book",
            "url": "https://doc.rust-lang.org/book/",
            "previewDataBase64": format!("data:image/png;base64,{png_b64}"),
        })
        .to_string();
        let r_bm = raw_http(
            p,
            &format!(
                "POST /api/collect/asset HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{bm_body}",
                bm_body.len()
            ),
        );
        assert!(r_bm.starts_with("HTTP/1.1 200 OK"), "{r_bm}");
        assert!(r_bm.contains("\"payloadKind\":\"web_bookmark\""), "{r_bm}");
        assert!(r_bm.contains("\"hasCover\":true"), "{r_bm}");

        // 3. POST /api/collect/asset — snippet auto-detects {{var}} prompt vs code_snippet
        let sn_body = json!({
            "kind": "snippet",
            "title": "Portrait Prompt",
            "body_text": "Studio shot of {{subject}} at dusk"
        })
        .to_string();
        let r_sn = raw_http(
            p,
            &format!(
                "POST /api/collect/asset HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{sn_body}",
                sn_body.len()
            ),
        );
        assert!(r_sn.starts_with("HTTP/1.1 200 OK"), "{r_sn}");
        assert!(r_sn.contains("\"payloadKind\":\"prompt_template\""), "{r_sn}");

        // 4. POST /api/collect/asset — palette normalizes #RGB & #RRGGBB
        let pal_body = json!({
            "kind": "palette",
            "title": "Brand",
            "colors": ["#f50", "#1D4ED8"]
        })
        .to_string();
        let r_pal = raw_http(
            p,
            &format!(
                "POST /api/collect/asset HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{pal_body}",
                pal_body.len()
            ),
        );
        assert!(r_pal.starts_with("HTTP/1.1 200 OK"), "{r_pal}");
        assert!(r_pal.contains("#FF5500") && r_pal.contains("#1D4ED8"), "{r_pal}");

        // 5. POST /api/collect/upload — regular HTML upload MUST fail with 400!
        let evil_html = r#"<!doctype html><html><head><meta http-equiv="refresh" content="0;url=https://evil.test"><script>alert('XSS_9911')</script></head><body><a href="javascript:alert(1)" onclick="steal()">Clean Article Text 5519</a></body></html>"#;
        let evil_b64 = base64::engine::general_purpose::STANDARD.encode(evil_html.as_bytes());
        let reg_html_body = json!({
            "title": "Sneaky",
            "mimeType": "text/html",
            "dataBase64": evil_b64
        })
        .to_string();
        let r_reg = raw_http(
            p,
            &format!(
                "POST /api/collect/upload HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{reg_html_body}",
                reg_html_body.len()
            ),
        );
        assert!(r_reg.starts_with("HTTP/1.1 400"), "non-archive HTML must be rejected: {r_reg}");

        // 6. POST /api/collect/upload with explicit kind="web_archive" + mimeType="text/html" -> 200 & sanitized!
        let wa_body = json!({
            "kind": "web_archive",
            "title": "Saved Guide",
            "mimeType": "text/html",
            "dataBase64": evil_b64,
            "coverBase64": png_b64
        })
        .to_string();
        let r_wa = raw_http(
            p,
            &format!(
                "POST /api/collect/upload HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{wa_body}",
                wa_body.len()
            ),
        );
        assert!(r_wa.starts_with("HTTP/1.1 200 OK"), "{r_wa}");
        let up = backend.last_upload.lock().unwrap().clone().unwrap();
        assert!(up.is_web_archive);
        assert!(up.cover_bytes.is_some());
        let clean_html = String::from_utf8(up.bytes).unwrap();
        let low = clean_html.to_ascii_lowercase();
        assert!(!low.contains("<script") && !low.contains("xss_9911"), "{clean_html}");
        assert!(!low.contains("http-equiv=\"refresh\""), "{clean_html}");
        assert!(!low.contains("onclick=") && !low.contains("javascript:"), "{clean_html}");
        assert!(clean_html.contains("Clean Article Text 5519"), "{clean_html}");
        assert!(up.extracted_web_text.as_deref().unwrap_or("").contains("Clean Article Text 5519"));
    }

    #[test]
    fn loopback_ingest_contracts_ext_origin_capabilities_annotation_retina_cover_and_palette_meta() {
        struct ContractBackend {
            last_collect: Mutex<Option<CollectRequest>>,
            last_asset: Mutex<Option<CollectAssetRequest>>,
        }
        impl IngestHttpBackend for ContractBackend {
            fn library_snapshot(&self) -> Option<Value> {
                Some(json!({"name": "ContractLib", "aliveCount": 7}))
            }
            fn folders_snapshot(&self) -> Option<Value> {
                Some(json!({"flat": [], "tree": []}))
            }
            fn handle_collect(&self, req: CollectRequest) -> Result<Value, (u16, &'static str, String)> {
                *self.last_collect.lock().unwrap() = Some(req);
                Ok(json!({"imported": 1, "ids": ["C1"]}))
            }
            fn handle_collect_asset(
                &self,
                req: CollectAssetRequest,
            ) -> Result<Value, (u16, &'static str, String)> {
                let kind = req.payload_kind.clone();
                let cover_len = req.cover_bytes.as_ref().map(|(b, _)| b.len()).unwrap_or(0);
                *self.last_asset.lock().unwrap() = Some(req);
                Ok(json!({"id": "A1", "payloadKind": kind, "coverLen": cover_len}))
            }
        }

        let backend = Arc::new(ContractBackend {
            last_collect: Mutex::new(None),
            last_asset: Mutex::new(None),
        });
        let srv = LoopbackHttpServer::start(0, 0, None, backend.clone()).unwrap();
        let p = srv.port();

        // 1. /api/health advertises `collect_asset` AND accepts `chrome-extension://` even with `Sec-Fetch-Site: cross-site`
        let rh = raw_http(
            p,
            &format!(
                "GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nSec-Fetch-Site: cross-site\r\n\r\n"
            ),
        );
        assert!(rh.starts_with("HTTP/1.1 200 OK"), "chrome-extension + cross-site must succeed: {rh}");
        assert!(rh.contains("\"collect_asset\""), "health must advertise collect_asset: {rh}");

        // 2. Non-extension cross-site request is STILL strictly rejected (403)
        let r_evil = raw_http(
            p,
            &format!(
                "GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: https://evil.example\r\nSec-Fetch-Site: cross-site\r\n\r\n"
            ),
        );
        assert!(r_evil.starts_with("HTTP/1.1 403"), "{r_evil}");
        let r_nosrc_cs = raw_http(
            p,
            &format!(
                "GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nSec-Fetch-Site: cross-site\r\n\r\n"
            ),
        );
        assert!(r_nosrc_cs.starts_with("HTTP/1.1 403"), "{r_nosrc_cs}");

        // 3. POST /api/collect preserves `annotation` from site plugins (Midjourney/Twitter/IG/Weibo)
        let col_body = json!({
            "items": [{
                "url": "https://cdn.midjourney.com/job/0_0.png",
                "title": "Prompt Shot",
                "pageUrl": "https://www.midjourney.com/jobs/1",
                "annotation": "volumetric fog over neon kyoto --ar 16:9",
                "tags": ["mj"]
            }]
        })
        .to_string();
        let r_col = raw_http(
            p,
            &format!(
                "POST /api/collect HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{col_body}",
                col_body.len()
            ),
        );
        assert!(r_col.starts_with("HTTP/1.1 200 OK"), "{r_col}");
        let got_col = backend.last_collect.lock().unwrap().clone().unwrap();
        assert_eq!(
            got_col.items[0].annotation.as_deref(),
            Some("volumetric fog over neon kyoto --ar 16:9")
        );

        // 4. POST /api/collect/asset palette preserves `cssVariables`, `sourceUrl`, `extractedAt` alongside normalized `colors`
        //    (and handles extension dual camelCase+snake_case keys without duplicate-field errors!)
        let pal_obj = json!({
            "colors": ["#f50", "#1d4ed8"],
            "cssVariables": { "--brand-primary": "#f50", "--surface": "#ffffff" },
            "sourceUrl": "https://design.example/tokens",
            "extractedAt": "2026-12-03T06:00:00.000Z"
        });
        let pal_body = json!({
            "kind": "palette",
            "payload_kind": "palette",
            "title": "Site Palette",
            "name": "Site Palette",
            "url": "https://design.example/tokens",
            "pageUrl": "https://design.example/tokens",
            "bodyJson": pal_obj,
            "body_json": pal_obj,
        })
        .to_string();
        let r_pal = raw_http(
            p,
            &format!(
                "POST /api/collect/asset HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{pal_body}",
                pal_body.len()
            ),
        );
        assert!(r_pal.starts_with("HTTP/1.1 200 OK"), "{r_pal}");
        let got_pal = backend.last_asset.lock().unwrap().clone().unwrap();
        assert_eq!(got_pal.colors, vec!["#FF5500", "#1D4ED8"]);
        let bj: Value = serde_json::from_str(got_pal.body_json.as_deref().unwrap()).unwrap();
        assert_eq!(bj["colors"], json!(["#FF5500", "#1D4ED8"]));
        assert_eq!(bj["cssVariables"]["--brand-primary"], "#f50");
        assert_eq!(bj["cssVariables"]["--surface"], "#ffffff");
        assert_eq!(bj["sourceUrl"], "https://design.example/tokens");
        assert_eq!(bj["extractedAt"], "2026-12-03T06:00:00.000Z");

        // 5. POST /api/collect/asset accepts a 3.5 MiB Retina PNG preview (~4.67 MiB Base64 body > 4 MiB, < 6 MiB)
        let mut retina_png = vec![0u8; 3_500_000];
        retina_png[..8].copy_from_slice(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
        let retina_b64 = base64::engine::general_purpose::STANDARD.encode(&retina_png);
        let bm_retina = json!({
            "kind": "web_bookmark",
            "title": "Retina Capture",
            "url": "https://example.com/retina",
            "previewDataBase64": retina_b64,
        })
        .to_string();
        assert!(bm_retina.len() > MAX_BODY_BYTES && bm_retina.len() <= MAX_COLLECT_ASSET_HTTP_BODY_BYTES);
        let r_ret = raw_http(
            p,
            &format!(
                "POST /api/collect/asset HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{bm_retina}",
                bm_retina.len()
            ),
        );
        assert!(r_ret.starts_with("HTTP/1.1 200 OK"), "Retina preview should not 413: {r_ret}");
        assert!(r_ret.contains("\"coverLen\":3500000"), "{r_ret}");

        drop(srv);
    }

    #[test]
    fn svg_magic_and_html_sanitizer_block_padded_xss_slash_attrs_and_entities() {
        // 1. SVG with > 4 KiB comment padding before <script> MUST be rejected
        let pad = "a".repeat(5000);
        let padded_script = format!(
            "<svg xmlns='http://www.w3.org/2000/svg'><!--{pad}--><script>alert(1)</script></svg>"
        );
        assert!(detect_valid_upload_magic(padded_script.as_bytes()).is_none());

        // 2. SVG with onload, /onload, <foreignObject>, or entity-encoded javascript: MUST be rejected
        let svg_onload = b"<svg xmlns='http://www.w3.org/2000/svg' onload='alert(1)'><rect/></svg>";
        assert!(detect_valid_upload_magic(svg_onload).is_none());

        let svg_slash_onload = b"<svg/onload=alert(1) xmlns='http://www.w3.org/2000/svg'></svg>";
        assert!(detect_valid_upload_magic(svg_slash_onload).is_none());

        let svg_foreign = b"<svg xmlns='http://www.w3.org/2000/svg'><foreignObject><body><img src=x onerror=alert(1)></body></foreignObject></svg>";
        assert!(detect_valid_upload_magic(svg_foreign).is_none());

        let svg_js_entity = b"<svg xmlns='http://www.w3.org/2000/svg'><a href='java&#x09;script:alert(1)'><rect/></a></svg>";
        assert!(detect_valid_upload_magic(svg_js_entity).is_none());

        // Clean SVG MUST still be accepted
        let clean_svg = b"<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'><rect width='10' height='10' fill='#fff'/></svg>";
        assert_eq!(detect_valid_upload_magic(clean_svg), Some(("svg", "image/svg+xml")));

        // 3. sanitize_svg strips full-document padded script, foreignObject, on*, and javascript:
        let sanitized_svg = sanitize_svg(&format!(
            "<svg/onload=alert(1)><!--{pad}--><script>evil()</script><foreignObject><div>bad</div></foreignObject><a href=\"&#x6a;avascript:alert(1)\"><rect width=\"10\"/></a></svg>"
        ));
        let low_svg = sanitized_svg.to_ascii_lowercase();
        assert!(!low_svg.contains("onload"), "{sanitized_svg}");
        assert!(!low_svg.contains("<script"), "{sanitized_svg}");
        assert!(!low_svg.contains("foreignobject"), "{sanitized_svg}");
        assert!(!low_svg.contains("javascript"), "{sanitized_svg}");
        assert!(low_svg.contains("<rect width=\"10\"/>"), "{sanitized_svg}");

        // 4. sanitize_web_archive_html strips `/` attribute delimiters and entity-encoded URIs
        let evil_html = r#"
            <html><body>
            <img/onload=alert(1) src="ok.png">
            <img/onerror="alert(2)"/src="ok2.png">
            <a href="java&#x09;script:alert(3)">x</a>
            <a href="&#106;avascript:alert(4)">y</a>
            <a href="vbscript&#58;msgbox(1)">z</a>
            <a href="vbscript&colon;msgbox(2)">z2</a>
            <a href="data&#x3a;text/html,<script>alert(5)</script>">d</a>
            <p class="keep">hello</p>
            </body></html>
        "#;
        let clean_html = sanitize_web_archive_html(evil_html);
        let low_html = clean_html.to_ascii_lowercase();
        assert!(!low_html.contains("onload"), "{clean_html}");
        assert!(!low_html.contains("onerror"), "{clean_html}");
        assert!(!low_html.contains("javascript"), "{clean_html}");
        assert!(!low_html.contains("vbscript"), "{clean_html}");
        assert!(!low_html.contains("data&#x3a;text/html"), "{clean_html}");
        assert!(!low_html.contains("data:text/html"), "{clean_html}");
        assert!(low_html.contains("src=\"ok.png\""), "{clean_html}");
        assert!(low_html.contains("src=\"ok2.png\""), "{clean_html}");
        assert!(low_html.contains("<p class=\"keep\">hello</p>"), "{clean_html}");
    }

    #[test]
    fn v100_pin_pairing_constant_time_one_time_ttl_lockout_and_similar_v1() {
        let srv = LoopbackHttpServer::start(
            0,
            0,
            Some("tok-secret-v1".into()),
            Arc::new(DummyBackend::default()),
        )
        .unwrap();
        let p = srv.port();

        // 1. /api/pair/request triggers PIN in memory without echoing PIN in HTTP response and emits ZERO CORS
        let r_req = raw_http(
            p,
            &format!(
                "POST /api/pair/request HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: 23\r\n\r\n{{\"client\":\"ext-v5-dev\"}}"
            ),
        );
        assert!(r_req.starts_with("HTTP/1.1 200 OK"), "{r_req}");
        assert!(!r_req.to_ascii_lowercase().contains("access-control-allow-origin"));
        let active = srv.active_pairing_pin().expect("active 6-digit PIN");
        assert_eq!(active.pin.len(), 6);
        assert!(active.pin.bytes().all(|b| b.is_ascii_digit()));
        assert!(!r_req.contains(&active.pin), "HTTP response must NEVER echo the PIN!");

        // 2. /api/pair/status reports active without leaking PIN
        let r_st = raw_http(
            p,
            &format!("GET /api/pair/status HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\n\r\n"),
        );
        assert!(r_st.starts_with("HTTP/1.1 200 OK"), "{r_st}");
        assert!(r_st.contains("\"active\":true"), "{r_st}");
        assert!(!r_st.contains(&active.pin), "status must NEVER leak PIN");

        // 3. Cross-origin webpage attempting /api/pair/exchange is strictly rejected (403)
        let bad_origin = raw_http(
            p,
            &format!(
                "POST /api/pair/exchange HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: https://evil.example\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: 16\r\n\r\n{{\"pin\":\"{}\"}}",
                active.pin
            ),
        );
        assert!(bad_origin.starts_with("HTTP/1.1 403 Forbidden"), "{bad_origin}");

        // 4. Wrong PIN fails 4 times (401) and locks on 5th attempt (429 pin_locked)
        let wrong_pin = if active.pin == "000000" { "999999" } else { "000000" };
        for attempt in 1..=MAX_PIN_PAIRING_ATTEMPTS {
            let body = format!(r#"{{"pin":"{wrong_pin}"}}"#);
            let r_bad = raw_http(
                p,
                &format!(
                    "POST /api/v1/pair/exchange HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                ),
            );
            if attempt < MAX_PIN_PAIRING_ATTEMPTS {
                assert!(r_bad.starts_with("HTTP/1.1 401 Unauthorized"), "attempt {attempt}: {r_bad}");
                assert!(r_bad.contains("invalid_pin"), "{r_bad}");
            } else {
                assert!(r_bad.starts_with("HTTP/1.1 429 Too Many Requests"), "attempt {attempt}: {r_bad}");
                assert!(r_bad.contains("pin_locked"), "{r_bad}");
            }
        }
        assert!(srv.active_pairing_pin().is_none(), "locked PIN must be invalidated");

        // 5. Fresh PIN succeeds ONCE and returns X-Trove-Token, replay fails with 401
        let pin2 = srv.issue_pairing_pin();
        let body2 = format!(r#"{{"pin":"{}"}}"#, pin2.pin);
        let r_ok = raw_http(
            p,
            &format!(
                "POST /api/pair/exchange HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body2}",
                body2.len()
            ),
        );
        assert!(r_ok.starts_with("HTTP/1.1 200 OK"), "{r_ok}");
        assert!(r_ok.contains("\"paired\":true"), "{r_ok}");
        assert!(r_ok.contains("\"token\":\"tok-secret-v1\""), "{r_ok}");
        assert!(!r_ok.to_ascii_lowercase().contains("access-control-allow-origin"));

        // Replay must fail (one-time use)
        let r_replay = raw_http(
            p,
            &format!(
                "POST /api/pair/exchange HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body2}",
                body2.len()
            ),
        );
        assert!(r_replay.starts_with("HTTP/1.1 401 Unauthorized"), "{r_replay}");
        assert!(r_replay.contains("pin_expired_or_missing"), "{r_replay}");

        // 6. Expired PIN (short TTL) is rejected
        let pin_exp = srv.issue_pairing_pin_with_ttl(Duration::from_millis(20));
        thread::sleep(Duration::from_millis(40));
        let body_exp = format!(r#"{{"pin":"{}"}}"#, pin_exp.pin);
        let r_exp = raw_http(
            p,
            &format!(
                "POST /api/pair/exchange HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body_exp}",
                body_exp.len()
            ),
        );
        assert!(r_exp.starts_with("HTTP/1.1 401 Unauthorized"), "{r_exp}");
        assert!(r_exp.contains("pin_expired_or_missing"), "{r_exp}");

        // 7. POST /api/v1/similar requires X-Trove-Token and returns matches + items
        let sim_body = r#"{"title":"sunset beach","topK":5}"#;
        let r_sim_unauth = raw_http(
            p,
            &format!(
                "POST /api/v1/similar HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{sim_body}",
                sim_body.len()
            ),
        );
        assert!(r_sim_unauth.starts_with("HTTP/1.1 401 Unauthorized"), "{r_sim_unauth}");

        let r_sim_ok = raw_http(
            p,
            &format!(
                "POST /api/v1/similar HTTP/1.1\r\nHost: 127.0.0.1:{p}\r\nX-Trove-Token: tok-secret-v1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{sim_body}",
                sim_body.len()
            ),
        );
        assert!(r_sim_ok.starts_with("HTTP/1.1 200 OK"), "{r_sim_ok}");
        assert!(r_sim_ok.contains("\"matches\":"), "{r_sim_ok}");
        assert!(r_sim_ok.contains("\"items\":"), "{r_sim_ok}");
        assert!(r_sim_ok.contains("\"IT1\""), "{r_sim_ok}");
        assert!(!r_sim_ok.to_ascii_lowercase().contains("access-control-allow-origin"));

        drop(srv);
    }
}
