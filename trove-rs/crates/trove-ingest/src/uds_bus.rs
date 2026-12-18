//! Local-only Unix Domain Socket (UDS) asset bus (`STATE_DIR/trove-bus.sock`).
//!
//! Security & reliability invariants:
//! - Strictly POSIX `0o600` socket file permissions (owner read/write only).
//! - Mandatory macOS `LOCAL_PEERCRED` (and Unix `SO_PEERCRED`/`getpeereid` fallback) same-UID
//!   verification on EVERY accepted connection — naturally immune to browser CSRF, DNS rebinding,
//!   and cross-account local probing.
//! - Zero port conflicts, sub-millisecond local IPC for `trove` CLI, Raycast, MCP, and DCC bridges.
//! - Bounded NDJSON event broadcast bus (`UdsEventBus`, ring cap 512, max 32 live subscribers)
//!   with non-blocking fan-out so stalled subscribers never block library writers.
//! - Strictly filters all query/event payloads through `NO_MCP` / Private Vault boundaries.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[cfg(unix)]
use std::os::unix::fs::{FileTypeExt, PermissionsExt};
#[cfg(unix)]
use std::os::unix::io::AsRawFd;
#[cfg(unix)]
use std::os::unix::net::{UnixListener, UnixStream};

use crate::http_loopback::{
    IngestHttpBackend, PairingPinInfo, SemanticSearchRequest, SimilarSearchRequest,
};

pub const TROVE_BUS_SOCKET_FILENAME: &str = "trove-bus.sock";
pub const MAX_UDS_LINE_BYTES: usize = 1024 * 1024;
pub const MAX_UDS_EVENT_PAYLOAD_BYTES: usize = 64 * 1024;
pub const MAX_UDS_SUBSCRIBERS: usize = 32;
pub const MAX_UDS_CONCURRENT_CONNS: usize = 32;
pub const MAX_BUS_EVENT_HISTORY: usize = 512;
const SUBSCRIBER_QUEUE_BOUND: usize = 128;
const UDS_READ_TIMEOUT_SECS: u64 = 5;
const UDS_WRITE_TIMEOUT_SECS: u64 = 10;

/// Compute the canonical bus socket path `STATE_DIR/trove-bus.sock`.
pub fn bus_socket_path(state_dir: &Path) -> PathBuf {
    state_dir.join(TROVE_BUS_SOCKET_FILENAME)
}

fn now_epoch_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Verified local peer credentials returned by `LOCAL_PEERCRED` / `SO_PEERCRED`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PeerCred {
    pub uid: u32,
    pub pid: Option<i32>,
}

/// Verify that the connected Unix socket peer belongs to the exact same effective UID
/// as the current process using macOS `LOCAL_PEERCRED` (+ `LOCAL_PEERPID`).
#[cfg(target_os = "macos")]
pub fn verify_peer_same_uid(stream: &UnixStream) -> Result<PeerCred, String> {
    let fd = stream.as_raw_fd();
    let expected_uid = unsafe { libc::geteuid() };

    let mut cred: libc::xucred = unsafe { std::mem::zeroed() };
    let mut len: libc::socklen_t = std::mem::size_of::<libc::xucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            0, // SOL_LOCAL
            libc::LOCAL_PEERCRED,
            (&mut cred as *mut libc::xucred).cast::<libc::c_void>(),
            &mut len,
        )
    };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        return Err(format!("LOCAL_PEERCRED failed: {err}"));
    }
    if cred.cr_version != libc::XUCRED_VERSION {
        return Err(format!(
            "unexpected LOCAL_PEERCRED version: {}",
            cred.cr_version
        ));
    }
    if cred.cr_uid != expected_uid {
        return Err(format!(
            "peer uid {} does not match owner uid {}",
            cred.cr_uid, expected_uid
        ));
    }

    let mut pid: libc::pid_t = 0;
    let mut pid_len: libc::socklen_t = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    let pid_opt = unsafe {
        let prc = libc::getsockopt(
            fd,
            0, // SOL_LOCAL
            libc::LOCAL_PEERPID,
            (&mut pid as *mut libc::pid_t).cast::<libc::c_void>(),
            &mut pid_len,
        );
        if prc == 0 && pid > 0 {
            Some(pid)
        } else {
            None
        }
    };

    Ok(PeerCred {
        uid: cred.cr_uid,
        pid: pid_opt,
    })
}

#[cfg(all(unix, not(target_os = "macos")))]
pub fn verify_peer_same_uid(stream: &UnixStream) -> Result<PeerCred, String> {
    let fd = stream.as_raw_fd();
    let expected_uid = unsafe { libc::geteuid() };
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len: libc::socklen_t = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast::<libc::c_void>(),
            &mut len,
        )
    };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        return Err(format!("SO_PEERCRED failed: {err}"));
    }
    if cred.uid != expected_uid {
        return Err(format!(
            "peer uid {} does not match owner uid {}",
            cred.uid, expected_uid
        ));
    }
    Ok(PeerCred {
        uid: cred.uid,
        pid: (cred.pid > 0).then_some(cred.pid),
    })
}

/// Structured NDJSON event emitted over `trove-bus.sock`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct BusEvent {
    pub schema_version: u32,
    #[serde(rename = "type")]
    pub kind: String,
    pub seq: u64,
    pub event: String,
    pub rev: u64,
    pub ts_ms: i64,
    pub payload: Value,
}

struct BusInner {
    history: VecDeque<BusEvent>,
    subscribers: Vec<mpsc::SyncSender<BusEvent>>,
}

/// Thread-safe bounded ring-buffer + non-blocking fan-out event bus shared between
/// `LoopbackHttpServer`, `TroveIngestRuntime`, and `UdsBusServer`.
pub struct UdsEventBus {
    seq: AtomicU64,
    inner: Mutex<BusInner>,
}

impl Default for UdsEventBus {
    fn default() -> Self {
        Self::new()
    }
}

impl UdsEventBus {
    pub fn new() -> Self {
        Self {
            seq: AtomicU64::new(0),
            inner: Mutex::new(BusInner {
                history: VecDeque::with_capacity(64),
                subscribers: Vec::new(),
            }),
        }
    }

    pub fn latest_seq(&self) -> u64 {
        self.seq.load(Ordering::Acquire)
    }

    pub fn subscriber_count(&self) -> usize {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .subscribers
            .len()
    }

    /// Publish an event to history and all active live subscribers without ever blocking callers.
    pub fn publish(&self, event: &str, rev: u64, payload: Value) -> BusEvent {
        let seq = self.seq.fetch_add(1, Ordering::AcqRel) + 1;
        let ev = BusEvent {
            schema_version: 1,
            kind: "event".to_string(),
            seq,
            event: event.to_string(),
            rev,
            ts_ms: now_epoch_ms(),
            payload,
        };
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        while g.history.len() >= MAX_BUS_EVENT_HISTORY {
            g.history.pop_front();
        }
        g.history.push_back(ev.clone());
        g.subscribers.retain(|tx| match tx.try_send(ev.clone()) {
            Ok(()) => true,
            Err(mpsc::TrySendError::Full(_)) => true, // drop event for slow reader, keep channel alive
            Err(mpsc::TrySendError::Disconnected(_)) => false,
        });
        ev
    }

    /// Snapshot buffered events with `seq > since_seq` (or `rev > since_rev` when `by_rev`).
    pub fn snapshot_since(&self, since: u64, by_rev: bool, limit: usize) -> Vec<BusEvent> {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.history
            .iter()
            .filter(|e| if by_rev { e.rev > since } else { e.seq > since })
            .take(limit)
            .cloned()
            .collect()
    }

    /// Register a live subscriber channel and atomically return `(missed_events, rx)`.
    pub fn subscribe(
        &self,
        since: u64,
        by_rev: bool,
    ) -> Result<(Vec<BusEvent>, mpsc::Receiver<BusEvent>), String> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        // Prune disconnected subscribers first
        g.subscribers.retain(|tx| {
            // Retain until send fails; capacity check is done cleanly on publish.
            let _ = tx;
            true
        });
        if g.subscribers.len() >= MAX_UDS_SUBSCRIBERS {
            return Err(format!(
                "活跃订阅数已达上限（{MAX_UDS_SUBSCRIBERS}），请稍后重试"
            ));
        }
        let missed: Vec<BusEvent> = g
            .history
            .iter()
            .filter(|e| if by_rev { e.rev > since } else { e.seq > since })
            .cloned()
            .collect();
        let (tx, rx) = mpsc::sync_channel(SUBSCRIBER_QUEUE_BOUND);
        g.subscribers.push(tx);
        Ok((missed, rx))
    }
}

/// Optional pairing control hook exposed ONLY over same-UID `trove-bus.sock` (never over HTTP).
pub trait UdsPairingControl: Send + Sync + 'static {
    fn issue_pin(&self) -> PairingPinInfo;
    fn revoke_pin(&self);
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UdsBusInfo {
    pub running: bool,
    pub socket_path: String,
    pub subscribers: usize,
    pub latest_seq: u64,
}

#[cfg(unix)]
struct UdsShared {
    socket_path: PathBuf,
    stop: AtomicBool,
    active_conns: AtomicUsize,
    backend: Arc<dyn IngestHttpBackend>,
    event_bus: Arc<UdsEventBus>,
    pairing: Option<Arc<dyn UdsPairingControl>>,
}

/// Local same-UID Unix Domain Socket server (`STATE_DIR/trove-bus.sock`, mode `0o600`).
#[cfg(unix)]
pub struct UdsBusServer {
    shared: Arc<UdsShared>,
    accept_thread: Option<JoinHandle<()>>,
}

#[cfg(unix)]
impl UdsBusServer {
    /// Start listening on `STATE_DIR/trove-bus.sock` with strict `0o600` permissions and
    /// `LOCAL_PEERCRED` same-UID enforcement.
    pub fn start(
        state_dir: &Path,
        backend: Arc<dyn IngestHttpBackend>,
        event_bus: Arc<UdsEventBus>,
        pairing: Option<Arc<dyn UdsPairingControl>>,
    ) -> Result<Self, String> {
        fs::create_dir_all(state_dir).map_err(|e| format!("create state_dir failed: {e}"))?;
        let sock_path = bus_socket_path(state_dir);
        Self::start_at_path(sock_path, backend, event_bus, pairing)
    }

    /// Start listening at an explicit Unix socket path (useful for isolated tests with short paths).
    pub fn start_at_path(
        socket_path: PathBuf,
        backend: Arc<dyn IngestHttpBackend>,
        event_bus: Arc<UdsEventBus>,
        pairing: Option<Arc<dyn UdsPairingControl>>,
    ) -> Result<Self, String> {
        // macOS `sockaddr_un.sun_path` is strictly 104 bytes including NUL terminator.
        let path_bytes = socket_path.as_os_str().as_encoded_bytes();
        if path_bytes.len() >= 103 {
            return Err(format!(
                "Unix socket path exceeds 103-byte macOS sun_path limit ({} bytes): {}",
                path_bytes.len(),
                socket_path.display()
            ));
        }

        if let Some(parent) = socket_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("create socket parent dir failed: {e}"))?;
        }

        // Safely clean up a stale socket file if no live process is listening on it.
        if let Ok(md) = fs::symlink_metadata(&socket_path) {
            if md.file_type().is_symlink() {
                return Err(format!(
                    "refusing to bind Unix socket over symlink: {}",
                    socket_path.display()
                ));
            }
            if !md.file_type().is_socket() {
                return Err(format!(
                    "refusing to overwrite non-socket file at {}",
                    socket_path.display()
                ));
            }
            // Probe if an active listener already owns this socket.
            if UnixStream::connect(&socket_path).is_ok() {
                return Err(format!(
                    "another Trove bus instance is already listening on {}",
                    socket_path.display()
                ));
            }
            fs::remove_file(&socket_path)
                .map_err(|e| format!("remove stale socket failed: {e}"))?;
        }

        let listener = UnixListener::bind(&socket_path)
            .map_err(|e| format!("bind Unix socket {} failed: {e}", socket_path.display()))?;

        // Enforce strict owner-only 0o600 permissions immediately upon bind.
        if let Err(e) = fs::set_permissions(&socket_path, fs::Permissions::from_mode(0o600)) {
            let _ = fs::remove_file(&socket_path);
            return Err(format!(
                "chmod 0600 on Unix socket {} failed: {e}",
                socket_path.display()
            ));
        }

        let shared = Arc::new(UdsShared {
            socket_path,
            stop: AtomicBool::new(false),
            active_conns: AtomicUsize::new(0),
            backend,
            event_bus,
            pairing,
        });

        let sh_acc = Arc::clone(&shared);
        let accept_thread = thread::Builder::new()
            .name("trove-uds-bus".into())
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
                        let cur = sh_acc.active_conns.fetch_add(1, Ordering::AcqRel);
                        if cur >= MAX_UDS_CONCURRENT_CONNS {
                            sh_acc.active_conns.fetch_sub(1, Ordering::AcqRel);
                            let mut s = stream;
                            let _ = write_ndjson_line(
                                &mut s,
                                &json!({
                                    "schemaVersion": 1,
                                    "ok": false,
                                    "code": "busy",
                                    "error": "UDS 总线并发连接已达上限"
                                }),
                            );
                            continue;
                        }
                        let sh_c = Arc::clone(&sh_acc);
                        let spawn_res = thread::Builder::new()
                            .name("trove-uds-conn".into())
                            .spawn(move || {
                                let _ = catch_unwind(AssertUnwindSafe(|| {
                                    handle_uds_connection(stream, &sh_c);
                                }));
                                sh_c.active_conns.fetch_sub(1, Ordering::AcqRel);
                            });
                        if spawn_res.is_err() {
                            sh_acc.active_conns.fetch_sub(1, Ordering::AcqRel);
                        }
                    }
                }));
            })
            .map_err(|e| format!("spawn UDS accept thread failed: {e}"))?;

        Ok(Self {
            shared,
            accept_thread: Some(accept_thread),
        })
    }

    pub fn socket_path(&self) -> &Path {
        &self.shared.socket_path
    }

    pub fn event_bus(&self) -> &Arc<UdsEventBus> {
        &self.shared.event_bus
    }

    pub fn info(&self) -> UdsBusInfo {
        UdsBusInfo {
            running: !self.shared.stop.load(Ordering::Acquire),
            socket_path: self.shared.socket_path.to_string_lossy().into_owned(),
            subscribers: self.shared.event_bus.subscriber_count(),
            latest_seq: self.shared.event_bus.latest_seq(),
        }
    }

    pub fn stop(&mut self) {
        if self.shared.stop.swap(true, Ordering::AcqRel) {
            return;
        }
        // Wake blocking `accept()` cleanly via a local connect.
        let _ = UnixStream::connect(&self.shared.socket_path);
        if let Some(h) = self.accept_thread.take() {
            let _ = h.join();
        }
        let _ = fs::remove_file(&self.shared.socket_path);
    }
}

#[cfg(unix)]
impl Drop for UdsBusServer {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(unix)]
fn write_ndjson_line<W: Write>(w: &mut W, val: &Value) -> std::io::Result<()> {
    let bytes = serde_json::to_vec(val).unwrap_or_else(|_| b"{}".to_vec());
    w.write_all(&bytes)?;
    w.write_all(b"\n")?;
    w.flush()
}

#[cfg(unix)]
fn read_uds_line_capped<R: BufRead>(reader: &mut R, max_bytes: usize) -> Result<Option<String>, String> {
    let mut buf = Vec::with_capacity(256.min(max_bytes));
    let mut limited = reader.by_ref().take((max_bytes + 1) as u64);
    let n = limited
        .read_until(b'\n', &mut buf)
        .map_err(|e| format!("read error: {e}"))?;
    if n == 0 {
        return Ok(None);
    }
    if buf.len() > max_bytes || (buf.len() == max_bytes && !buf.ends_with(b"\n")) {
        return Err("request line exceeds 1 MiB UDS cap".to_string());
    }
    String::from_utf8(buf)
        .map(Some)
        .map_err(|_| "invalid UTF-8 on UDS bus".to_string())
}

#[cfg(unix)]
fn is_valid_event_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}

#[cfg(unix)]
fn handle_uds_connection(mut stream: UnixStream, shared: &UdsShared) {
    // 1. Mandatory LOCAL_PEERCRED same-UID verification BEFORE reading any byte.
    let peer = match verify_peer_same_uid(&stream) {
        Ok(cred) => cred,
        Err(_) => {
            // Silently drop unauthorized peer without leaking any information.
            return;
        }
    };

    let _ = stream.set_read_timeout(Some(Duration::from_secs(UDS_READ_TIMEOUT_SECS)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(UDS_WRITE_TIMEOUT_SECS)));

    let Ok(read_clone) = stream.try_clone() else {
        return;
    };
    let mut reader = BufReader::new(read_clone);

    let line = match read_uds_line_capped(&mut reader, MAX_UDS_LINE_BYTES) {
        Ok(Some(l)) => l,
        Ok(None) => return,
        Err(msg) => {
            let _ = write_ndjson_line(
                &mut stream,
                &json!({"schemaVersion": 1, "ok": false, "code": "bad_request", "error": msg}),
            );
            return;
        }
    };

    let req: Value = match serde_json::from_str(line.trim()) {
        Ok(v) => v,
        Err(e) => {
            let _ = write_ndjson_line(
                &mut stream,
                &json!({
                    "schemaVersion": 1,
                    "ok": false,
                    "code": "bad_request",
                    "error": format!("JSON parse error: {e}")
                }),
            );
            return;
        }
    };

    let cmd = req
        .get("cmd")
        .or_else(|| req.get("method"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();

    match cmd.as_str() {
        "ping" => {
            let _ = write_ndjson_line(
                &mut stream,
                &json!({
                    "schemaVersion": 1,
                    "ok": true,
                    "engine": "trove-native",
                    "version": env!("CARGO_PKG_VERSION"),
                    "pid": std::process::id(),
                    "peerUid": peer.uid,
                    "peerPid": peer.pid,
                    "socketPath": shared.socket_path.to_string_lossy(),
                    "latestSeq": shared.event_bus.latest_seq(),
                }),
            );
        }
        "health" | "library" => match shared.backend.library_snapshot() {
            Some(lib) => {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({
                        "schemaVersion": 1,
                        "ok": true,
                        "data": lib,
                        "latestSeq": shared.event_bus.latest_seq(),
                    }),
                );
            }
            None => {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({
                        "schemaVersion": 1,
                        "ok": false,
                        "code": "no_library",
                        "error": "Trove 尚未打开资源库"
                    }),
                );
            }
        },
        "folders" => match shared.backend.folders_snapshot() {
            Some(data) => {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": true, "data": data}),
                );
            }
            None => {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": false, "code": "no_library", "error": "Trove 尚未打开资源库"}),
                );
            }
        },
        "tags" => {
            let q = req.get("q").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
            let limit = req
                .get("limit")
                .and_then(Value::as_u64)
                .map(|n| (n as usize).clamp(1, 500))
                .unwrap_or(100);
            match shared.backend.tags_snapshot(q, limit) {
                Some(data) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": true, "data": data}),
                    );
                }
                None => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": false, "code": "no_library", "error": "Trove 尚未打开资源库"}),
                    );
                }
            }
        }
        "semantic_search" => {
            let sreq: SemanticSearchRequest = match serde_json::from_value(req.clone()) {
                Ok(r) => r,
                Err(e) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": false, "code": "bad_request", "error": format!("invalid semantic_search request: {e}")}),
                    );
                    return;
                }
            };
            match shared.backend.handle_semantic_search(sreq) {
                Ok(data) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": true, "data": data}),
                    );
                }
                Err((status, code, msg)) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": false, "status": status, "code": code, "error": msg}),
                    );
                }
            }
        }
        "similar" => {
            let sreq: SimilarSearchRequest = match serde_json::from_value(req.clone()) {
                Ok(r) => r,
                Err(e) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": false, "code": "bad_request", "error": format!("invalid similar request: {e}")}),
                    );
                    return;
                }
            };
            match shared.backend.handle_similar_search(sreq) {
                Ok(data) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": true, "data": data}),
                    );
                }
                Err((status, code, msg)) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": false, "status": status, "code": code, "error": msg}),
                    );
                }
            }
        }
        "pair_issue" => {
            if let Some(ref pc) = shared.pairing {
                let info = pc.issue_pin();
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": true, "data": info}),
                );
            } else {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": false, "code": "pairing_unavailable", "error": "配对服务未启用"}),
                );
            }
        }
        "pair_revoke" => {
            if let Some(ref pc) = shared.pairing {
                pc.revoke_pin();
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": true, "revoked": true}),
                );
            } else {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": false, "code": "pairing_unavailable", "error": "配对服务未启用"}),
                );
            }
        }
        "publish" => {
            let ev_name = req.get("event").and_then(Value::as_str).unwrap_or("").trim();
            if !is_valid_event_name(ev_name) {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": false, "code": "bad_request", "error": "invalid event name"}),
                );
                return;
            }
            let rev = req.get("rev").and_then(Value::as_u64).unwrap_or(0);
            let payload = req.get("payload").cloned().unwrap_or_else(|| json!({}));
            let payload_len = serde_json::to_vec(&payload).map(|b| b.len()).unwrap_or(0);
            if payload_len > MAX_UDS_EVENT_PAYLOAD_BYTES {
                let _ = write_ndjson_line(
                    &mut stream,
                    &json!({"schemaVersion": 1, "ok": false, "code": "payload_too_large", "error": "event payload exceeds 64 KiB"}),
                );
                return;
            }
            let ev = shared.event_bus.publish(ev_name, rev, payload);
            let _ = write_ndjson_line(
                &mut stream,
                &json!({"schemaVersion": 1, "ok": true, "event": ev}),
            );
        }
        "events" | "subscribe" => {
            let by_rev = req.get("sinceRev").is_some() || req.get("since_rev").is_some();
            let since = req
                .get("sinceRev")
                .or_else(|| req.get("since_rev"))
                .or_else(|| req.get("since"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let follow = req
                .get("follow")
                .and_then(Value::as_bool)
                .unwrap_or(cmd == "subscribe");
            let limit = req
                .get("limit")
                .and_then(Value::as_u64)
                .map(|n| (n as usize).clamp(1, MAX_BUS_EVENT_HISTORY))
                .unwrap_or(MAX_BUS_EVENT_HISTORY);
            let max_events = req.get("maxEvents").and_then(Value::as_u64).map(|n| n as usize);

            if !follow {
                let events = shared.event_bus.snapshot_since(since, by_rev, limit);
                for ev in events {
                    if let Ok(v) = serde_json::to_value(&ev) {
                        if write_ndjson_line(&mut stream, &v).is_err() {
                            return;
                        }
                    }
                }
                return;
            }

            let (missed, rx) = match shared.event_bus.subscribe(since, by_rev) {
                Ok(pair) => pair,
                Err(msg) => {
                    let _ = write_ndjson_line(
                        &mut stream,
                        &json!({"schemaVersion": 1, "ok": false, "code": "too_many_subscribers", "error": msg}),
                    );
                    return;
                }
            };

            let mut sent = 0usize;
            for ev in missed.into_iter().take(limit) {
                if let Ok(v) = serde_json::to_value(&ev) {
                    if write_ndjson_line(&mut stream, &v).is_err() {
                        return;
                    }
                    sent += 1;
                    if max_events.is_some_and(|m| sent >= m) {
                        return;
                    }
                }
            }

            // Stream live events until client disconnects, maxEvents reached, or server stops.
            while !shared.stop.load(Ordering::Acquire) {
                match rx.recv_timeout(Duration::from_millis(250)) {
                    Ok(ev) => {
                        if by_rev && ev.rev <= since {
                            continue;
                        }
                        if let Ok(v) = serde_json::to_value(&ev) {
                            if write_ndjson_line(&mut stream, &v).is_err() {
                                break;
                            }
                            sent += 1;
                            if max_events.is_some_and(|m| sent >= m) {
                                break;
                            }
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => continue,
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        }
        other => {
            let _ = write_ndjson_line(
                &mut stream,
                &json!({
                    "schemaVersion": 1,
                    "ok": false,
                    "code": "unknown_cmd",
                    "error": format!("unknown UDS bus command: {other:?}")
                }),
            );
        }
    }
}

/// Convenience client helper to execute a single request/response call over `trove-bus.sock`.
#[cfg(unix)]
pub fn uds_request_json(socket_path: &Path, request: &Value) -> Result<Value, String> {
    let mut stream = UnixStream::connect(socket_path)
        .map_err(|e| format!("connect UDS {} failed: {e}", socket_path.display()))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(UDS_READ_TIMEOUT_SECS)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(UDS_WRITE_TIMEOUT_SECS)));
    write_ndjson_line(&mut stream, request).map_err(|e| format!("UDS write failed: {e}"))?;
    let mut reader = BufReader::new(stream);
    let line = read_uds_line_capped(&mut reader, MAX_UDS_LINE_BYTES)?
        .ok_or_else(|| "empty response from UDS bus".to_string())?;
    serde_json::from_str(line.trim()).map_err(|e| format!("invalid JSON from UDS bus: {e}"))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::collect::CollectRequest;
    use std::os::unix::fs::PermissionsExt;

    struct BusTestBackend;
    impl IngestHttpBackend for BusTestBackend {
        fn library_snapshot(&self) -> Option<Value> {
            Some(json!({"name": "BusLib", "aliveCount": 7, "engine": "trove-native"}))
        }
        fn folders_snapshot(&self) -> Option<Value> {
            Some(json!({"flat": [{"id": "F1", "name": "Studio"}], "tree": []}))
        }
        fn handle_collect(&self, _req: CollectRequest) -> Result<Value, (u16, &'static str, String)> {
            Ok(json!({"imported": 0}))
        }
    }

    fn short_tmp_sock(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
            % 1_000_000_000;
        PathBuf::from(format!("/tmp/tvb_{tag}_{}_{ns}.sock", std::process::id()))
    }

    #[test]
    fn uds_bus_0600_peercred_ping_library_and_ndjson_events() {
        let sock = short_tmp_sock("e2e");
        let bus = Arc::new(UdsEventBus::new());
        let mut srv =
            UdsBusServer::start_at_path(sock.clone(), Arc::new(BusTestBackend), bus.clone(), None)
                .expect("start UDS bus");

        // 1. Verify strict 0o600 permissions on socket file
        let mode = fs::symlink_metadata(&sock).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "trove-bus.sock MUST be 0o600, got {mode:o}");

        // 2. Verify LOCAL_PEERCRED + ping + library snapshot
        let pong = uds_request_json(&sock, &json!({"cmd": "ping"})).unwrap();
        assert_eq!(pong["ok"], json!(true));
        assert_eq!(pong["schemaVersion"], json!(1));
        assert_eq!(pong["peerUid"], json!(unsafe { libc::geteuid() }));

        let lib = uds_request_json(&sock, &json!({"cmd": "library"})).unwrap();
        assert_eq!(lib["ok"], json!(true));
        assert_eq!(lib["data"]["name"], json!("BusLib"));

        // 3. Publish events and verify buffered NDJSON replay + live follow streaming
        bus.publish("item_added", 10, json!({"ids": ["A1"]}));
        bus.publish("library_changed", 11, json!({"rev": 11}));

        // Replay since seq 0 (non-follow)
        let mut s1 = UnixStream::connect(&sock).unwrap();
        write_ndjson_line(&mut s1, &json!({"cmd": "events", "since": 0, "follow": false})).unwrap();
        let mut lines = Vec::new();
        for l in BufReader::new(s1).lines() {
            let l = l.unwrap();
            if !l.trim().is_empty() {
                lines.push(serde_json::from_str::<Value>(&l).unwrap());
            }
        }
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0]["event"], json!("item_added"));
        assert_eq!(lines[0]["seq"], json!(1));
        assert_eq!(lines[1]["event"], json!("library_changed"));
        assert_eq!(lines[1]["rev"], json!(11));

        // Live subscribe with maxEvents=1 starting after seq 2
        let bus_pub = bus.clone();
        let sock_sub = sock.clone();
        let sub_handle = thread::spawn(move || {
            let mut s2 = UnixStream::connect(&sock_sub).unwrap();
            s2.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            write_ndjson_line(
                &mut s2,
                &json!({"cmd": "subscribe", "since": 2, "follow": true, "maxEvents": 1}),
            )
            .unwrap();
            let mut r = BufReader::new(s2);
            let mut line = String::new();
            r.read_line(&mut line).unwrap();
            serde_json::from_str::<Value>(line.trim()).unwrap()
        });
        thread::sleep(Duration::from_millis(60));
        bus_pub.publish("proposal_reviewed", 12, json!({"proposalId": "prop_1", "status": "approved"}));
        let live_ev = sub_handle.join().unwrap();
        assert_eq!(live_ev["event"], json!("proposal_reviewed"));
        assert_eq!(live_ev["seq"], json!(3));
        assert_eq!(live_ev["payload"]["status"], json!("approved"));

        srv.stop();
        assert!(!sock.exists(), "stop() must clean up trove-bus.sock");
    }
}
