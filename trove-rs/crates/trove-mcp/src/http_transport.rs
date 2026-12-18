//! Optional Streamable HTTP JSON-RPC 2.0 transport (`--http 127.0.0.1:<port>`) for `trove-mcp`.
//!
//! Security guarantees:
//! - Strictly loopback-only bind (`127.0.0.1` / `::1` / `localhost`).
//! - Mandatory `Host` whitelist rejecting missing/empty or non-loopback `Host` (`403 Forbidden`).
//! - Strict `Origin` & `Sec-Fetch-Site` checks with ZERO CORS headers (`Access-Control-Allow-Origin`).
//! - Optional constant-time `X-Trove-Token` / `Authorization: Bearer <token>` authentication (`401`).
//! - Pure `std::net` implementation (zero async runtime bloat).

use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use trove_core::net_guard::{
    ct_eq, loopback_host_allowed, origin_sec_fetch_allowed, OriginPolicy,
};

use crate::mcp3::{AsyncJobRegistry, CancellationRegistry, SseNotificationHub};
use crate::ocap::CapKeyStore;
use crate::{handle_msg, Session, SessionConfig, SharedLibraryPool};

const MAX_HTTP_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_HEADER_LINES: usize = 128;
pub const MAX_REQUEST_LINE_BYTES: usize = 8192;
pub const MAX_HEADER_LINE_BYTES: usize = 8192;
pub const MAX_HTTP_CONCURRENT_CONNS: usize = 8;
pub const MAX_HTTP_SESSIONS: usize = 64;
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(5);
const BODY_READ_TIMEOUT: Duration = Duration::from_secs(15);

static SESSION_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Default)]
struct SessionRegistryState {
    order: VecDeque<String>,
    by_id: HashMap<String, Arc<Mutex<Session>>>,
}

/// Bounded, thread-safe registry of active Streamable HTTP `Mcp-Session-Id` values
/// and their isolated per-session `Session` states backed by a shared read-only `SharedLibraryPool`.
pub struct HttpSessionRegistry {
    state: Mutex<SessionRegistryState>,
    template: Option<SessionConfig>,
    pool: Arc<SharedLibraryPool>,
    sse_hub: Arc<SseNotificationHub>,
    cancel_registry: Arc<CancellationRegistry>,
    jobs: Arc<AsyncJobRegistry>,
}

impl Default for HttpSessionRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Debug for HttpSessionRegistry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let active = self.state.lock().map(|g| g.order.len()).unwrap_or(0);
        f.debug_struct("HttpSessionRegistry")
            .field("active_sessions", &active)
            .field("has_template", &self.template.is_some())
            .field("pool", &self.pool)
            .field("sse_hub", &self.sse_hub)
            .finish()
    }
}

impl HttpSessionRegistry {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(SessionRegistryState::default()),
            template: None,
            pool: Arc::new(SharedLibraryPool::new()),
            sse_hub: Arc::new(SseNotificationHub::new()),
            cancel_registry: Arc::new(CancellationRegistry::new()),
            jobs: Arc::new(AsyncJobRegistry::new()),
        }
    }

    /// Construct a multi-session registry that spawns an isolated `Session` per `Mcp-Session-Id`
    /// from `template`, sharing a single read-only `SharedLibraryPool`.
    pub fn with_template(template: SessionConfig) -> Self {
        Self::with_template_and_pool(template, Arc::new(SharedLibraryPool::new()))
    }

    pub fn with_template_and_pool(template: SessionConfig, pool: Arc<SharedLibraryPool>) -> Self {
        Self {
            state: Mutex::new(SessionRegistryState::default()),
            template: Some(template),
            pool,
            sse_hub: Arc::new(SseNotificationHub::new()),
            cancel_registry: Arc::new(CancellationRegistry::new()),
            jobs: Arc::new(AsyncJobRegistry::new()),
        }
    }

    pub fn pool(&self) -> &Arc<SharedLibraryPool> {
        &self.pool
    }

    pub fn sse_hub(&self) -> &Arc<SseNotificationHub> {
        &self.sse_hub
    }

    pub fn cancel_registry(&self) -> &Arc<CancellationRegistry> {
        &self.cancel_registry
    }

    pub fn jobs(&self) -> &Arc<AsyncJobRegistry> {
        &self.jobs
    }

    pub fn effective_state_dir(&self) -> std::path::PathBuf {
        self.template
            .as_ref()
            .map(SessionConfig::effective_state_dir)
            .unwrap_or_else(|| trove_core::platform::state_dir_default(None))
    }

    pub fn session_count(&self) -> usize {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).order.len()
    }

    /// Build a fresh isolated `Session` from the configured template (sharing `self.pool`,
    /// `self.sse_hub`, `self.cancel_registry`, and `self.jobs`).
    pub fn new_session(&self) -> Option<Session> {
        self.template.as_ref().map(|tpl| {
            Session::from_config(tpl, Arc::clone(&self.pool))
                .with_sse_hub(Arc::clone(&self.sse_hub))
                .with_cancel_registry(Arc::clone(&self.cancel_registry))
                .with_jobs(Arc::clone(&self.jobs))
        })
    }

    fn generate_sid() -> String {
        let mut bytes = [0u8; 16];
        let mut filled = false;
        if let Ok(mut f) = File::open("/dev/urandom") {
            if f.read_exact(&mut bytes).is_ok() {
                filled = true;
            }
        }
        if !filled {
            let seq = SESSION_SEQ.fetch_add(1, Ordering::Relaxed);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let pid = std::process::id() as u64;
            let lo = (nanos as u64) ^ (seq.wrapping_mul(0x9E37_79B9_7F4A_7C15));
            let hi = ((nanos >> 64) as u64) ^ (pid.wrapping_mul(0xBF58_476D_1CE4_E5B9)) ^ seq;
            bytes[..8].copy_from_slice(&hi.to_be_bytes());
            bytes[8..].copy_from_slice(&lo.to_be_bytes());
        }
        let mut sid = String::with_capacity(10 + 32);
        sid.push_str("trove_mcp_");
        for b in bytes {
            sid.push_str(&format!("{b:02x}"));
        }
        sid
    }

    /// Generate a high-entropy `Mcp-Session-Id` (128-bit OS randomness with monotonic fallback)
    /// and register it in the bounded active session ring.
    pub fn mint_session(&self) -> String {
        let sid = Self::generate_sid();
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        while guard.order.len() >= MAX_HTTP_SESSIONS {
            if let Some(evicted) = guard.order.pop_front() {
                guard.by_id.remove(&evicted);
            }
        }
        guard.order.push_back(sid.clone());
        sid
    }

    /// Mint a fresh `Mcp-Session-Id` and atomically bind `sess` to it in the bounded registry.
    pub fn register_session(&self, mut sess: Session) -> String {
        let sid = Self::generate_sid();
        sess.session_id = sid.clone();
        let mut evicted_ids = Vec::new();
        {
            let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
            while guard.order.len() >= MAX_HTTP_SESSIONS {
                if let Some(evicted) = guard.order.pop_front() {
                    guard.by_id.remove(&evicted);
                    evicted_ids.push(evicted);
                }
            }
            guard.by_id.insert(sid.clone(), Arc::new(Mutex::new(sess)));
            guard.order.push_back(sid.clone());
        }
        for evicted in evicted_ids {
            self.sse_hub.remove_session(&evicted);
        }
        sid
    }

    /// Constant-time membership check for an incoming `Mcp-Session-Id`.
    pub fn contains(&self, candidate: &str) -> bool {
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            return false;
        }
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .order
            .iter()
            .any(|s| constant_time_eq(s.as_bytes(), trimmed.as_bytes()))
    }

    /// Constant-time lookup returning the isolated `Arc<Mutex<Session>>` bound to `candidate`.
    pub fn get_session(&self, candidate: &str) -> Option<Arc<Mutex<Session>>> {
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            return None;
        }
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let matched = guard
            .order
            .iter()
            .find(|s| constant_time_eq(s.as_bytes(), trimmed.as_bytes()))?;
        guard.by_id.get(matched).cloned()
    }

    /// Terminate an active `Mcp-Session-Id` (`DELETE /mcp`). Returns `true` if it existed.
    pub fn remove(&self, candidate: &str) -> bool {
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            return false;
        }
        let removed_id = {
            let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(pos) = guard
                .order
                .iter()
                .position(|s| constant_time_eq(s.as_bytes(), trimmed.as_bytes()))
            {
                let removed = guard.order.remove(pos);
                if let Some(ref r) = removed {
                    guard.by_id.remove(r);
                }
                removed
            } else {
                None
            }
        };
        if let Some(id) = removed_id {
            self.sse_hub.remove_session(&id);
            true
        } else {
            false
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum LineReadError {
    TooLong,
    InvalidUtf8,
    Io,
}

/// Read a single `\n`-terminated line strictly capped at `max_bytes` using `Read::take`,
/// preventing unbounded heap growth (OOM DoS) from unauthenticated clients.
fn read_line_capped<R: BufRead>(
    reader: &mut R,
    max_bytes: usize,
) -> Result<Option<String>, LineReadError> {
    let mut buf: Vec<u8> = Vec::with_capacity(256.min(max_bytes));
    let mut limited = reader.by_ref().take((max_bytes + 1) as u64);
    let n = limited.read_until(b'\n', &mut buf).map_err(|_| LineReadError::Io)?;
    if n == 0 {
        return Ok(None);
    }
    if buf.len() > max_bytes || (buf.len() == max_bytes && !buf.ends_with(b"\n")) {
        return Err(LineReadError::TooLong);
    }
    String::from_utf8(buf)
        .map(Some)
        .map_err(|_| LineReadError::InvalidUtf8)
}

struct ActiveSlotGuard {
    active: Arc<AtomicUsize>,
}

impl ActiveSlotGuard {
    fn try_acquire(active: &Arc<AtomicUsize>, limit: usize) -> Option<Self> {
        let mut cur = active.load(Ordering::Acquire);
        loop {
            if cur >= limit {
                return None;
            }
            match active.compare_exchange_weak(
                cur,
                cur + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => {
                    return Some(Self {
                        active: Arc::clone(active),
                    });
                }
                Err(actual) => cur = actual,
            }
        }
    }
}

impl Drop for ActiveSlotGuard {
    fn drop(&mut self) {
        self.active.fetch_sub(1, Ordering::AcqRel);
    }
}

pub fn parse_loopback_bind(raw: &str) -> Result<SocketAddr, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("--http 地址不能为空，例如 127.0.0.1:8775".into());
    }
    let addrs: Vec<SocketAddr> = trimmed
        .to_socket_addrs()
        .map_err(|e| format!("无法解析 --http 监听地址 {trimmed:?}：{e}"))?
        .collect();
    let Some(addr) = addrs.into_iter().find(|a| a.ip().is_loopback()) else {
        return Err(format!(
            "安全拒绝：--http 仅允许绑定本机回环地址（127.0.0.1 / localhost / [::1]），收到 {trimmed:?}"
        ));
    };
    Ok(addr)
}

#[inline]
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    ct_eq(a, b)
}

#[inline]
pub fn http_host_allowed(host_hdr: Option<&str>) -> bool {
    loopback_host_allowed(host_hdr, None, None)
}

#[inline]
pub fn http_origin_allowed(origin_hdr: Option<&str>, sec_fetch_site: Option<&str>, port: u16) -> bool {
    origin_sec_fetch_allowed(origin_hdr, sec_fetch_site, port, OriginPolicy::MCP_STRICT)
}

pub fn token_authorized(headers: &HashMap<String, String>, expected_token: Option<&str>) -> bool {
    let Some(expected) = expected_token.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    if let Some(got) = headers.get("x-trove-token") {
        if constant_time_eq(got.trim().as_bytes(), expected.as_bytes()) {
            return true;
        }
    }
    if let Some(auth) = headers.get("authorization") {
        if let Some(bearer) = auth
            .trim()
            .strip_prefix("Bearer ")
            .or_else(|| auth.trim().strip_prefix("bearer "))
        {
            if constant_time_eq(bearer.trim().as_bytes(), expected.as_bytes()) {
                return true;
            }
        }
    }
    false
}

fn write_http_response(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    protocol_version: Option<&str>,
    session_id: Option<&str>,
) {
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Connection: close\r\n",
        body.len()
    );
    if let Some(pv) = protocol_version {
        head.push_str(&format!("MCP-Protocol-Version: {pv}\r\n"));
    }
    if let Some(sid) = session_id.map(str::trim).filter(|s| !s.is_empty()) {
        head.push_str(&format!("Mcp-Session-Id: {sid}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes());
    if !body.is_empty() {
        let _ = stream.write_all(body);
    }
    let _ = stream.flush();
}

struct ValidatedHttpRequest {
    method: String,
    path: String,
    query: Option<String>,
    incoming_sid: Option<String>,
    cap_token: Option<String>,
    body: Vec<u8>,
}

fn read_validated_http_request(
    stream: &mut TcpStream,
    bound_port: u16,
    expected_token: Option<&str>,
) -> Option<ValidatedHttpRequest> {
    let _ = stream.set_read_timeout(Some(HEADER_READ_TIMEOUT));
    let _ = stream.set_write_timeout(Some(BODY_READ_TIMEOUT));

    let mut reader = BufReader::new(stream.try_clone().ok()?);

    let req_line = match read_line_capped(&mut reader, MAX_REQUEST_LINE_BYTES) {
        Ok(Some(line)) => line,
        Ok(None) | Err(LineReadError::Io) => return None,
        Err(LineReadError::TooLong) => {
            write_http_response(
                stream,
                414,
                "URI Too Long",
                "application/json; charset=utf-8",
                br#"{"error":"request line too long"}"#,
                None,
                None,
            );
            return None;
        }
        Err(LineReadError::InvalidUtf8) => {
            write_http_response(
                stream,
                400,
                "Bad Request",
                "application/json; charset=utf-8",
                br#"{"error":"invalid utf-8 in request line"}"#,
                None,
                None,
            );
            return None;
        }
    };
    let parts: Vec<&str> = req_line.trim_end().split_whitespace().collect();
    if parts.len() < 2 {
        write_http_response(
            stream,
            400,
            "Bad Request",
            "application/json; charset=utf-8",
            br#"{"error":"invalid request line"}"#,
            None,
            None,
        );
        return None;
    }
    let method = parts[0].to_string();
    let (path, query) = match parts[1].split_once('?') {
        Some((p, q)) => (p.to_string(), Some(q.to_string())),
        None => (parts[1].to_string(), None),
    };

    let mut headers: HashMap<String, String> = HashMap::new();
    let mut header_terminator_seen = false;
    for _ in 0..MAX_HEADER_LINES {
        match read_line_capped(&mut reader, MAX_HEADER_LINE_BYTES) {
            Ok(None) | Err(LineReadError::Io) => break,
            Err(LineReadError::TooLong) => {
                write_http_response(
                    stream,
                    431,
                    "Request Header Fields Too Large",
                    "application/json; charset=utf-8",
                    br#"{"error":"header line too long"}"#,
                    None,
                    None,
                );
                return None;
            }
            Err(LineReadError::InvalidUtf8) => {
                write_http_response(
                    stream,
                    400,
                    "Bad Request",
                    "application/json; charset=utf-8",
                    br#"{"error":"invalid utf-8 in header"}"#,
                    None,
                    None,
                );
                return None;
            }
            Ok(Some(line)) => {
                let t = line.trim_end_matches(['\r', '\n']);
                if t.is_empty() {
                    header_terminator_seen = true;
                    break;
                }
                if let Some((k, v)) = t.split_once(':') {
                    headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
                }
            }
        }
    }
    if !header_terminator_seen && headers.len() >= MAX_HEADER_LINES {
        write_http_response(
            stream,
            431,
            "Request Header Fields Too Large",
            "application/json; charset=utf-8",
            br#"{"error":"too many headers"}"#,
            None,
            None,
        );
        return None;
    }

    // 1. Strict Host whitelist (reject missing/empty or non-loopback)
    if !http_host_allowed(headers.get("host").map(String::as_str)) {
        write_http_response(
            stream,
            403,
            "Forbidden",
            "application/json; charset=utf-8",
            br#"{"error":"forbidden: Host must be 127.0.0.1 / localhost / [::1]"}"#,
            None,
            None,
        );
        return None;
    }

    // 2. Strict Origin + Sec-Fetch-Site guard (zero CORS headers)
    if !http_origin_allowed(
        headers.get("origin").map(String::as_str),
        headers.get("sec-fetch-site").map(String::as_str),
        bound_port,
    ) {
        write_http_response(
            stream,
            403,
            "Forbidden",
            "application/json; charset=utf-8",
            br#"{"error":"forbidden: cross-origin request rejected"}"#,
            None,
            None,
        );
        return None;
    }

    // 3. Optional X-Trove-Token / Bearer authentication
    if !token_authorized(&headers, expected_token) {
        write_http_response(
            stream,
            401,
            "Unauthorized",
            "application/json; charset=utf-8",
            br#"{"error":"unauthorized: invalid or missing X-Trove-Token"}"#,
            None,
            None,
        );
        return None;
    }

    // Headers passed auth/origin checks: allow longer read timeout for request body.
    let _ = stream.set_read_timeout(Some(BODY_READ_TIMEOUT));
    let _ = reader.get_ref().set_read_timeout(Some(BODY_READ_TIMEOUT));

    // Read body if Content-Length specified
    let content_len: usize = headers
        .get("content-length")
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(0);
    if content_len > MAX_HTTP_BODY_BYTES {
        write_http_response(
            stream,
            413,
            "Payload Too Large",
            "application/json; charset=utf-8",
            br#"{"error":"request body too large"}"#,
            None,
            None,
        );
        return None;
    }
    let mut body = vec![0u8; content_len];
    if content_len > 0 && reader.read_exact(&mut body).is_err() {
        write_http_response(
            stream,
            400,
            "Bad Request",
            "application/json; charset=utf-8",
            br#"{"error":"incomplete request body"}"#,
            None,
            None,
        );
        return None;
    }

    let incoming_sid = headers
        .get("mcp-session-id")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let cap_token = headers
        .get("x-trove-cap")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    Some(ValidatedHttpRequest {
        method,
        path,
        query,
        incoming_sid,
        cap_token,
        body,
    })
}

fn parse_query_usize(query: Option<&str>, key: &str) -> Option<usize> {
    let q = query?;
    for pair in q.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k.eq_ignore_ascii_case(key) {
                if let Ok(n) = v.trim().parse::<usize>() {
                    return Some(n);
                }
            }
        }
    }
    None
}

fn handle_sse_stream(
    stream: &mut TcpStream,
    query: Option<&str>,
    incoming_sid: Option<&str>,
    sessions: &HttpSessionRegistry,
) {
    if let Some(sid) = incoming_sid {
        if !sessions.contains(sid) {
            write_http_response(
                stream,
                404,
                "Not Found",
                "application/json; charset=utf-8",
                br#"{"error":"unknown or expired Mcp-Session-Id"}"#,
                Some("2025-06-18"),
                None,
            );
            return;
        }
    }
    let rx = match sessions
        .sse_hub()
        .register_stream(incoming_sid.map(str::to_string))
    {
        Ok(rx) => rx,
        Err(msg) => {
            let bytes = serde_json::to_vec(&json!({"error": msg}))
                .unwrap_or_else(|_| br#"{"error":"sse limit reached"}"#.to_vec());
            write_http_response(
                stream,
                503,
                "Service Unavailable",
                "application/json; charset=utf-8",
                &bytes,
                Some("2025-06-18"),
                incoming_sid,
            );
            return;
        }
    };

    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let mut head = String::from(
        "HTTP/1.1 200 OK\r\n\
         Content-Type: text/event-stream; charset=utf-8\r\n\
         Cache-Control: no-cache, no-store\r\n\
         X-Content-Type-Options: nosniff\r\n\
         MCP-Protocol-Version: 2025-06-18\r\n\
         Connection: keep-alive\r\n",
    );
    if let Some(sid) = incoming_sid {
        head.push_str(&format!("Mcp-Session-Id: {sid}\r\n"));
    }
    head.push_str("\r\n: trove-mcp-sse-connected\n\n");
    if stream.write_all(head.as_bytes()).is_err() || stream.flush().is_err() {
        return;
    }

    let max_events = parse_query_usize(query, "maxEvents").filter(|&n| n > 0);
    let timeout_ms = parse_query_usize(query, "timeoutMs").map(|ms| (ms as u64).min(60_000));
    let deadline = timeout_ms.map(|ms| Instant::now() + Duration::from_millis(ms));
    let keepalive = Duration::from_secs(15);
    let mut sent: usize = 0;

    loop {
        let wait = if let Some(dl) = deadline {
            let now = Instant::now();
            if now >= dl {
                break;
            }
            dl.saturating_duration_since(now).min(keepalive)
        } else {
            keepalive
        };
        match rx.recv_timeout(wait) {
            Ok(msg) => {
                let data = serde_json::to_string(&msg).unwrap_or_else(|_| "{}".into());
                let frame = format!("event: message\ndata: {data}\n\n");
                if stream.write_all(frame.as_bytes()).is_err() || stream.flush().is_err() {
                    break;
                }
                sent += 1;
                if max_events.is_some_and(|m| sent >= m) {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if deadline.is_some_and(|dl| Instant::now() >= dl) {
                    break;
                }
                if stream.write_all(b": keepalive\n\n").is_err() || stream.flush().is_err() {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
}

fn handle_non_post_route(
    stream: &mut TcpStream,
    method: &str,
    path: &str,
    query: Option<&str>,
    incoming_sid: Option<&str>,
    sessions: &HttpSessionRegistry,
) -> bool {
    match (method, path) {
        ("GET", "/health") => {
            let payload = json!({
                "status": "ok",
                "transport": "streamable-http",
                "protocolVersion": "2025-06-18",
                "server": "trove-mcp",
                "sse": true,
                "activeSseStreams": sessions.sse_hub().active_stream_count(),
                "activeSessions": sessions.session_count(),
            });
            let bytes = serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec());
            write_http_response(
                stream,
                200,
                "OK",
                "application/json; charset=utf-8",
                &bytes,
                Some("2025-06-18"),
                None,
            );
            true
        }
        ("GET", "/mcp") | ("GET", "/") => {
            handle_sse_stream(stream, query, incoming_sid, sessions);
            true
        }
        ("DELETE", "/mcp") | ("DELETE", "/") => {
            if let Some(sid) = incoming_sid {
                if !sessions.remove(sid) {
                    write_http_response(
                        stream,
                        404,
                        "Not Found",
                        "application/json; charset=utf-8",
                        br#"{"error":"unknown or expired Mcp-Session-Id"}"#,
                        Some("2025-03-26"),
                        None,
                    );
                    return true;
                }
                let payload = json!({"closed": true, "sessionId": sid});
                let bytes = serde_json::to_vec(&payload).unwrap_or_else(|_| br#"{"closed":true}"#.to_vec());
                write_http_response(
                    stream,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    &bytes,
                    Some("2025-03-26"),
                    None,
                );
            } else {
                write_http_response(
                    stream,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    br#"{"closed":true}"#,
                    Some("2025-03-26"),
                    None,
                );
            }
            true
        }
        ("POST", "/mcp") | ("POST", "/") => false,
        _ => {
            write_http_response(
                stream,
                404,
                "Not Found",
                "application/json; charset=utf-8",
                br#"{"error":"not found; use POST /mcp or GET /health"}"#,
                None,
                None,
            );
            true
        }
    }
}

pub fn handle_http_connection<F>(
    stream: TcpStream,
    bound_port: u16,
    expected_token: Option<&str>,
    dispatch_jsonrpc: F,
) where
    F: FnMut(&Value) -> Option<Value>,
{
    let local_sessions = HttpSessionRegistry::new();
    handle_http_connection_with_sessions(
        stream,
        bound_port,
        expected_token,
        &local_sessions,
        dispatch_jsonrpc,
    );
}

pub fn handle_http_connection_with_sessions<F>(
    mut stream: TcpStream,
    bound_port: u16,
    expected_token: Option<&str>,
    sessions: &HttpSessionRegistry,
    mut dispatch_jsonrpc: F,
) where
    F: FnMut(&Value) -> Option<Value>,
{
    let Some(req) = read_validated_http_request(&mut stream, bound_port, expected_token) else {
        return;
    };
    let incoming_sid = req.incoming_sid.as_deref();
    if handle_non_post_route(
        &mut stream,
        &req.method,
        &req.path,
        req.query.as_deref(),
        incoming_sid,
        sessions,
    ) {
        return;
    }
    let body = req.body;
    let parsed: Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => {
            let err = json!({
                "jsonrpc": "2.0",
                "id": Value::Null,
                "error": {"code": -32700, "message": format!("JSON 解析失败：{e}")}
            });
            let bytes = serde_json::to_vec(&err).unwrap();
            write_http_response(
                &mut stream,
                400,
                "Bad Request",
                "application/json; charset=utf-8",
                &bytes,
                Some("2025-03-26"),
                None,
            );
            return;
        }
    };

    let is_init = match &parsed {
        Value::Object(o) => o.get("method").and_then(|v| v.as_str()) == Some("initialize"),
        Value::Array(arr) => arr
            .iter()
            .any(|item| item.get("method").and_then(|v| v.as_str()) == Some("initialize")),
        _ => false,
    };

    // Validate incoming `Mcp-Session-Id` on non-initialize calls (per MCP Streamable HTTP spec).
    if !is_init {
        if let Some(sid) = incoming_sid {
            if !sessions.contains(sid) {
                write_http_response(
                    &mut stream,
                    404,
                    "Not Found",
                    "application/json; charset=utf-8",
                    br#"{"error":"invalid or expired Mcp-Session-Id"}"#,
                    Some("2025-03-26"),
                    None,
                );
                return;
            }
        }
    }

    if let Some(arr) = parsed.as_array() {
        let mut responses = Vec::new();
        let mut init_succeeded = false;
        for item in arr {
            let item_is_init =
                item.get("method").and_then(|v| v.as_str()) == Some("initialize");
            if let Some(resp) = dispatch_jsonrpc(item) {
                if item_is_init && resp.get("result").is_some() {
                    init_succeeded = true;
                }
                responses.push(resp);
            }
        }
        let out_sid: Option<String> = if init_succeeded {
            Some(sessions.mint_session())
        } else {
            incoming_sid.map(str::to_string)
        };
        if responses.is_empty() {
            write_http_response(
                &mut stream,
                202,
                "Accepted",
                "application/json; charset=utf-8",
                b"",
                Some("2025-03-26"),
                out_sid.as_deref(),
            );
        } else {
            let bytes = serde_json::to_vec(&Value::Array(responses)).unwrap();
            write_http_response(
                &mut stream,
                200,
                "OK",
                "application/json; charset=utf-8",
                &bytes,
                Some("2025-03-26"),
                out_sid.as_deref(),
            );
        }
    } else {
        match dispatch_jsonrpc(&parsed) {
            Some(resp) => {
                let pv = resp
                    .get("result")
                    .and_then(|r| r.get("protocolVersion"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("2025-03-26")
                    .to_string();
                let out_sid: Option<String> = if is_init && resp.get("result").is_some() {
                    Some(sessions.mint_session())
                } else {
                    incoming_sid.map(str::to_string)
                };
                let bytes = serde_json::to_vec(&resp).unwrap();
                write_http_response(
                    &mut stream,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    &bytes,
                    Some(&pv),
                    out_sid.as_deref(),
                );
            }
            None => {
                write_http_response(
                    &mut stream,
                    202,
                    "Accepted",
                    "application/json; charset=utf-8",
                    b"",
                    Some("2025-03-26"),
                    incoming_sid,
                );
            }
        }
    }
}

fn dispatch_parsed_on_session(
    sess: &mut Session,
    parsed: &Value,
    is_init: bool,
) -> (Option<Vec<u8>>, String, bool) {
    if let Some(arr) = parsed.as_array() {
        let mut responses = Vec::new();
        let mut init_succeeded = false;
        let mut pv = "2025-03-26".to_string();
        for item in arr {
            let item_is_init =
                item.get("method").and_then(|v| v.as_str()) == Some("initialize");
            if let Some(resp) = handle_msg(sess, item) {
                if item_is_init && resp.get("result").is_some() {
                    init_succeeded = true;
                    if let Some(v) = resp
                        .get("result")
                        .and_then(|r| r.get("protocolVersion"))
                        .and_then(|v| v.as_str())
                    {
                        pv = v.to_string();
                    }
                }
                responses.push(resp);
            }
        }
        let body = if responses.is_empty() {
            None
        } else {
            Some(serde_json::to_vec(&Value::Array(responses)).unwrap())
        };
        (body, pv, init_succeeded)
    } else {
        match handle_msg(sess, parsed) {
            Some(resp) => {
                let pv = resp
                    .get("result")
                    .and_then(|r| r.get("protocolVersion"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("2025-03-26")
                    .to_string();
                let init_ok = is_init && resp.get("result").is_some();
                let body = serde_json::to_vec(&resp).unwrap();
                (Some(body), pv, init_ok)
            }
            None => (None, "2025-03-26".to_string(), false),
        }
    }
}

/// Handle one Streamable HTTP connection with **strict per-`Mcp-Session-Id` isolation**.
///
/// - `initialize` creates a dedicated `Session` (own `path`, `inplace`, `client_roots`) backed
///   by `sessions.pool()` and registers it under a freshly minted `Mcp-Session-Id`.
/// - Subsequent requests with `Mcp-Session-Id` lock ONLY that session's mutex, so concurrent
///   sessions calling `switch_library`, updating `roots`, or querying execute independently
///   without cross-session interference.
/// - Stateless non-initialize requests without `Mcp-Session-Id` run on an ephemeral session
///   that never mutates any registered session.
pub fn handle_http_connection_isolated(
    mut stream: TcpStream,
    bound_port: u16,
    expected_token: Option<&str>,
    sessions: &HttpSessionRegistry,
) {
    let Some(req) = read_validated_http_request(&mut stream, bound_port, expected_token) else {
        return;
    };
    let incoming_sid = req.incoming_sid.as_deref();
    if handle_non_post_route(
        &mut stream,
        &req.method,
        &req.path,
        req.query.as_deref(),
        incoming_sid,
        sessions,
    ) {
        return;
    }

    let parsed: Value = match serde_json::from_slice(&req.body) {
        Ok(v) => v,
        Err(e) => {
            let err = json!({
                "jsonrpc": "2.0",
                "id": Value::Null,
                "error": {"code": -32700, "message": format!("JSON 解析失败：{e}")}
            });
            let bytes = serde_json::to_vec(&err).unwrap();
            write_http_response(
                &mut stream,
                400,
                "Bad Request",
                "application/json; charset=utf-8",
                &bytes,
                Some("2025-03-26"),
                None,
            );
            return;
        }
    };

    let is_init = match &parsed {
        Value::Object(o) => o.get("method").and_then(|v| v.as_str()) == Some("initialize"),
        Value::Array(arr) => arr
            .iter()
            .any(|item| item.get("method").and_then(|v| v.as_str()) == Some("initialize")),
        _ => false,
    };

    let verified_cap = if let Some(ref raw_cap) = req.cap_token {
        let state_dir = sessions.effective_state_dir();
        let store = match CapKeyStore::load_or_create(&state_dir) {
            Ok(s) => s,
            Err(e) => {
                let bytes = serde_json::to_vec(&json!({"error": format!("cap keystore error: {e}")}))
                    .unwrap_or_else(|_| br#"{"error":"cap keystore error"}"#.to_vec());
                write_http_response(
                    &mut stream,
                    500,
                    "Internal Server Error",
                    "application/json; charset=utf-8",
                    &bytes,
                    Some("2025-06-18"),
                    None,
                );
                return;
            }
        };
        match store.verify_token(raw_cap, crate::now_ms()) {
            Ok(claims) => Some(claims),
            Err(e) => {
                let bytes = serde_json::to_vec(&json!({"error": format!("unauthorized capability token: {e}")}))
                    .unwrap_or_else(|_| br#"{"error":"unauthorized capability token"}"#.to_vec());
                write_http_response(
                    &mut stream,
                    401,
                    "Unauthorized",
                    "application/json; charset=utf-8",
                    &bytes,
                    Some("2025-06-18"),
                    None,
                );
                return;
            }
        }
    } else {
        None
    };

    if is_init {
        let Some(mut new_sess) = sessions.new_session() else {
            write_http_response(
                &mut stream,
                500,
                "Internal Server Error",
                "application/json; charset=utf-8",
                br#"{"error":"session registry missing SessionConfig template"}"#,
                Some("2025-03-26"),
                None,
            );
            return;
        };
        if let Some(claims) = verified_cap {
            new_sess = new_sess.with_capability(claims);
        }
        let (body_opt, pv, init_ok) = dispatch_parsed_on_session(&mut new_sess, &parsed, true);
        new_sess.release_pooled_snapshot();
        let out_sid = if init_ok {
            Some(sessions.register_session(new_sess))
        } else {
            None
        };
        match body_opt {
            Some(bytes) => write_http_response(
                &mut stream,
                200,
                "OK",
                "application/json; charset=utf-8",
                &bytes,
                Some(&pv),
                out_sid.as_deref(),
            ),
            None => write_http_response(
                &mut stream,
                202,
                "Accepted",
                "application/json; charset=utf-8",
                b"",
                Some(&pv),
                out_sid.as_deref(),
            ),
        }
        return;
    }

    if let Some(sid) = incoming_sid {
        let Some(sess_mtx) = sessions.get_session(sid) else {
            write_http_response(
                &mut stream,
                404,
                "Not Found",
                "application/json; charset=utf-8",
                br#"{"error":"invalid or expired Mcp-Session-Id"}"#,
                Some("2025-03-26"),
                None,
            );
            return;
        };
        let (body_opt, pv, _) = {
            let mut guard = sess_mtx.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(claims) = verified_cap {
                guard.write_mode = claims.write_mode;
                guard.allow_write = claims.write_mode != crate::ocap::CapWriteMode::ReadOnly;
                if !claims.label.trim().is_empty() {
                    guard.agent_label = claims.label.clone();
                }
                guard.capability = Some(claims);
            }
            let out = dispatch_parsed_on_session(&mut guard, &parsed, false);
            guard.release_pooled_snapshot();
            out
        };
        match body_opt {
            Some(bytes) => write_http_response(
                &mut stream,
                200,
                "OK",
                "application/json; charset=utf-8",
                &bytes,
                Some(&pv),
                Some(sid),
            ),
            None => write_http_response(
                &mut stream,
                202,
                "Accepted",
                "application/json; charset=utf-8",
                b"",
                Some(&pv),
                Some(sid),
            ),
        }
        return;
    }

    // Stateless non-initialize call without `Mcp-Session-Id`: ephemeral isolated session.
    let Some(mut ephemeral) = sessions.new_session() else {
        write_http_response(
            &mut stream,
            500,
            "Internal Server Error",
            "application/json; charset=utf-8",
            br#"{"error":"session registry missing SessionConfig template"}"#,
            Some("2025-03-26"),
            None,
        );
        return;
    };
    if let Some(claims) = verified_cap {
        ephemeral = ephemeral.with_capability(claims);
    }
    let (body_opt, pv, _) = dispatch_parsed_on_session(&mut ephemeral, &parsed, false);
    match body_opt {
        Some(bytes) => write_http_response(
            &mut stream,
            200,
            "OK",
            "application/json; charset=utf-8",
            &bytes,
            Some(&pv),
            None,
        ),
        None => write_http_response(
            &mut stream,
            202,
            "Accepted",
            "application/json; charset=utf-8",
            b"",
            Some(&pv),
            None,
        ),
    }
}

/// Dispatch an accepted `TcpStream` onto a bounded worker slot (`MAX_HTTP_CONCURRENT_CONNS`),
/// with full per-`Mcp-Session-Id` session isolation and shared read-only library pool.
pub fn spawn_http_connection_isolated(
    mut stream: TcpStream,
    bound_port: u16,
    expected_token: Option<Arc<str>>,
    active_slots: &Arc<AtomicUsize>,
    sessions: &Arc<HttpSessionRegistry>,
) {
    let Some(slot_guard) = ActiveSlotGuard::try_acquire(active_slots, MAX_HTTP_CONCURRENT_CONNS)
    else {
        let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
        write_http_response(
            &mut stream,
            503,
            "Service Unavailable",
            "application/json; charset=utf-8",
            br#"{"error":"server busy: too many concurrent connections"}"#,
            None,
            None,
        );
        return;
    };
    let sess_reg = Arc::clone(sessions);
    let _ = thread::Builder::new()
        .name("trove-mcp-http".into())
        .spawn(move || {
            let _guard = slot_guard;
            handle_http_connection_isolated(
                stream,
                bound_port,
                expected_token.as_deref(),
                &sess_reg,
            );
        });
}

/// Serve Streamable HTTP MCP with per-session isolation (`HttpSessionRegistry`) and shared
/// read-only `SharedLibraryPool`.
pub fn serve_streamable_http_isolated(
    bind_raw: &str,
    expected_token: Option<&str>,
    template: SessionConfig,
) -> Result<(), String> {
    let addr = parse_loopback_bind(bind_raw)?;
    let listener = TcpListener::bind(addr)
        .map_err(|e| format!("无法绑定 --http {addr}：{e}"))?;
    let bound_port = listener.local_addr().map(|a| a.port()).unwrap_or(addr.port());
    eprintln!(
        "[mcp] Streamable HTTP 监听 http://{}:{}/mcp（{}·多会话隔离）",
        addr.ip(),
        bound_port,
        if expected_token.is_some() {
            "X-Trove-Token 已启用"
        } else {
            "本机回环鉴权"
        }
    );
    let token_arc: Option<Arc<str>> = expected_token.map(Arc::from);
    let active_slots = Arc::new(AtomicUsize::new(0));
    let sessions = Arc::new(HttpSessionRegistry::with_template(template));
    for stream in listener.incoming().flatten() {
        spawn_http_connection_isolated(
            stream,
            bound_port,
            token_arc.clone(),
            &active_slots,
            &sessions,
        );
    }
    Ok(())
}

/// Dispatch an accepted `TcpStream` onto a bounded worker slot (`MAX_HTTP_CONCURRENT_CONNS`),
/// returning `503 Service Unavailable` immediately when all slots are busy so slow/stalled
/// clients never block the accept loop or exhaust threads.
pub fn spawn_http_connection_bounded<F>(
    stream: TcpStream,
    bound_port: u16,
    expected_token: Option<Arc<str>>,
    active_slots: &Arc<AtomicUsize>,
    dispatcher: &Arc<Mutex<F>>,
) where
    F: FnMut(&Value) -> Option<Value> + Send + 'static,
{
    let sessions = Arc::new(HttpSessionRegistry::new());
    spawn_http_connection_bounded_with_sessions(
        stream,
        bound_port,
        expected_token,
        active_slots,
        &sessions,
        dispatcher,
    );
}

pub fn spawn_http_connection_bounded_with_sessions<F>(
    mut stream: TcpStream,
    bound_port: u16,
    expected_token: Option<Arc<str>>,
    active_slots: &Arc<AtomicUsize>,
    sessions: &Arc<HttpSessionRegistry>,
    dispatcher: &Arc<Mutex<F>>,
) where
    F: FnMut(&Value) -> Option<Value> + Send + 'static,
{
    let Some(slot_guard) = ActiveSlotGuard::try_acquire(active_slots, MAX_HTTP_CONCURRENT_CONNS)
    else {
        let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
        write_http_response(
            &mut stream,
            503,
            "Service Unavailable",
            "application/json; charset=utf-8",
            br#"{"error":"server busy: too many concurrent connections"}"#,
            None,
            None,
        );
        return;
    };
    let disp = Arc::clone(dispatcher);
    let sess_reg = Arc::clone(sessions);
    let spawn_res = thread::Builder::new()
        .name("trove-mcp-http".into())
        .spawn(move || {
            let _guard = slot_guard;
            handle_http_connection_with_sessions(
                stream,
                bound_port,
                expected_token.as_deref(),
                &sess_reg,
                |msg| {
                    let mut f = disp.lock().unwrap_or_else(|e| e.into_inner());
                    (*f)(msg)
                },
            );
        });
    if spawn_res.is_err() {
        // `slot_guard` already dropped if move didn't happen or inside thread failure.
    }
}

pub fn serve_streamable_http<F>(
    bind_raw: &str,
    expected_token: Option<&str>,
    dispatch_jsonrpc: F,
) -> Result<(), String>
where
    F: FnMut(&Value) -> Option<Value> + Send + 'static,
{
    let addr = parse_loopback_bind(bind_raw)?;
    let listener = TcpListener::bind(addr)
        .map_err(|e| format!("无法绑定 --http {addr}：{e}"))?;
    let bound_port = listener.local_addr().map(|a| a.port()).unwrap_or(addr.port());
    eprintln!(
        "[mcp] Streamable HTTP 监听 http://{}:{}/mcp（{}）",
        addr.ip(),
        bound_port,
        if expected_token.is_some() {
            "X-Trove-Token 已启用"
        } else {
            "本机回环鉴权"
        }
    );
    let token_arc: Option<Arc<str>> = expected_token.map(Arc::from);
    let active_slots = Arc::new(AtomicUsize::new(0));
    let sessions = Arc::new(HttpSessionRegistry::new());
    let dispatcher = Arc::new(Mutex::new(dispatch_jsonrpc));
    for stream in listener.incoming().flatten() {
        spawn_http_connection_bounded_with_sessions(
            stream,
            bound_port,
            token_arc.clone(),
            &active_slots,
            &sessions,
            &dispatcher,
        );
    }
    Ok(())
}
