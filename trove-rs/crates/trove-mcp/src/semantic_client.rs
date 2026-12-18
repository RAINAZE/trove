//! Pure-stdlib loopback HTTP/1.1 client for `POST /api/ai/semantic-search` and
//! `STATE_DIR/ingest-runtime.json` discovery.
//!
//! Strictly refuses any non-loopback target (`127.0.0.1` / `localhost` / `[::1]`) and never
//! panics when the GUI is absent, offline, or missing semantic models.

use serde::Deserialize;
use serde_json::{json, Value};
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::Path;
use std::time::Duration;

const DISCOVERY_FILENAME: &str = "ingest-runtime.json";
const CONNECT_TIMEOUT_SECS: u64 = 2;
const IO_TIMEOUT_SECS: u64 = 15;
const MAX_RESPONSE_BYTES: usize = 8 * 1024 * 1024;

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeDiscovery {
    #[allow(dead_code)]
    pub pid: u32,
    #[serde(default = "default_loopback_host")]
    pub host: String,
    pub port: u16,
    #[serde(default)]
    pub library_path: Option<String>,
    #[serde(default)]
    pub auth_required: bool,
    #[serde(default)]
    pub token: Option<String>,
}

fn default_loopback_host() -> String {
    "127.0.0.1".to_string()
}

pub fn read_discovery(state_dir: &Path) -> Option<RuntimeDiscovery> {
    let raw = fs::read(state_dir.join(DISCOVERY_FILENAME)).ok()?;
    serde_json::from_slice(&raw).ok()
}

/// Parse an explicit `--gui-url` such as `http://127.0.0.1:8770` or `http://localhost:8770/`.
/// Strictly rejects any non-loopback host or non-http scheme.
pub fn parse_loopback_gui_url(raw: &str) -> Result<(String, u16), String> {
    let trimmed = raw.trim();
    let rest = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("HTTP://"))
        .ok_or_else(|| format!("--gui-url 仅允许本机 http://127.0.0.1:<port>（收到 {raw:?}）"))?;
    let hostport = rest.split('/').next().unwrap_or("").trim();
    if hostport.is_empty() {
        return Err(format!("--gui-url 缺少主机与端口：{raw:?}"));
    }
    let Some((host, opt_port)) = trove_core::net_guard::parse_host_port(hostport) else {
        return Err(format!("--gui-url 主机或端口格式非法：{raw:?}"));
    };
    let Some(port) = opt_port else {
        return Err(format!("--gui-url 必须显式指定端口：{raw:?}"));
    };
    if !matches!(host.as_str(), "127.0.0.1" | "localhost" | "[::1]") {
        return Err(format!(
            "安全拒绝：--gui-url 仅允许本机 loopback（127.0.0.1 / localhost / [::1]），拒绝 {host:?}"
        ));
    }
    if port == 0 {
        return Err("--gui-url 端口不能为 0".into());
    }
    Ok((host, port))
}

#[derive(Debug, Clone)]
pub struct SemanticBridgeHit {
    pub id: String,
    pub score: f64,
}

#[derive(Debug, Clone)]
pub struct SemanticBridgeSuccess {
    pub items: Vec<SemanticBridgeHit>,
    pub model: Option<String>,
    pub indexed_count: Option<u64>,
}

#[derive(Debug, Clone)]
pub enum SemanticBridgeOutcome {
    Ok(SemanticBridgeSuccess),
    Unavailable {
        code: String,
        message: String,
        hint: String,
    },
}

pub fn actionable_hint_for_code(code: &str) -> String {
    match code {
        "model_not_installed" => {
            "请在 Trove.app 打开「设置 → 智能中心」下载并安装本地语义模型，完成后即可使用自然语言语义检索；当前也可使用无需模型的 ocr_search / color_similar / search_items。".into()
        }
        "index_empty" => {
            "本地语义模型已就绪，但当前库尚未建立语义向量索引。请在 Trove.app「智能中心」触发一次语义索引（或等待后台静默队列完成）。".into()
        }
        "auth_required" => {
            "运行中的 Trove.app 启用了 X-Trove-Token 配对码。请在 MCP 启动参数补充 --gui-token <配对码>，或确认 STATE_DIR 与 GUI 一致。".into()
        }
        "no_library" => {
            "Trove.app 正在运行但尚未打开资源库。请先在 GUI 中打开同一资源库。".into()
        }
        "semantic_bridge_unavailable" => {
            "Trove.app 正在运行但语义桥接尚未注册。请确认已打开资源库并更新到最新 Trove.app。".into()
        }
        _ => {
            "请确认 Trove.app 正在运行并打开同一资源库，且在「设置 → 智能中心」安装了本地语义模型；或改用无需 GUI 的 ocr_search / color_similar / search_items。".into()
        }
    }
}

/// Invoke `POST http://127.0.0.1:<port>/api/ai/semantic-search` strictly over loopback.
pub fn call_loopback_semantic_search(
    host: &str,
    port: u16,
    token: Option<&str>,
    query: &str,
    negative_query: Option<&str>,
    limit: usize,
) -> SemanticBridgeOutcome {
    let host_norm = host.trim().to_ascii_lowercase();
    if !matches!(host_norm.as_str(), "127.0.0.1" | "localhost" | "[::1]") || port == 0 {
        return SemanticBridgeOutcome::Unavailable {
            code: "invalid_gui_url".into(),
            message: format!("拒绝连接非本机地址：{host}:{port}"),
            hint: "仅允许连接本机 127.0.0.1 / localhost 回环端口。".into(),
        };
    }

    let addr: SocketAddr = if host_norm == "[::1]" {
        ([0, 0, 0, 0, 0, 0, 0, 1], port).into()
    } else {
        ([127, 0, 0, 1], port).into()
    };

    let mut stream =
        match TcpStream::connect_timeout(&addr, Duration::from_secs(CONNECT_TIMEOUT_SECS)) {
            Ok(s) => s,
            Err(_) => {
                return SemanticBridgeOutcome::Unavailable {
                    code: "gui_not_running".into(),
                    message: format!(
                        "无法连接本机 Trove.app 语义服务（127.0.0.1:{port} 未响应）"
                    ),
                    hint: "请启动 Trove.app 并打开此资源库，在「设置 → 智能中心」安装本地语义模型；或使用无需 GUI 的 ocr_search / color_similar / search_items。".into(),
                };
            }
        };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(IO_TIMEOUT_SECS)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(CONNECT_TIMEOUT_SECS)));

    let payload = json!({
        "query": query,
        "negativeQuery": negative_query.map(str::trim).filter(|s| !s.is_empty()),
        "limit": limit,
    });
    let body = serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec());

    let mut req = format!(
        "POST /api/ai/semantic-search HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Type: application/json; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Connection: close\r\n",
        body.len()
    );
    if let Some(tok) = token.map(str::trim).filter(|s| !s.is_empty()) {
        // Strip CR/LF defensively so header injection is impossible.
        let clean: String = tok.chars().filter(|&c| c != '\r' && c != '\n').collect();
        if !clean.is_empty() {
            req.push_str(&format!("X-Trove-Token: {clean}\r\n"));
        }
    }
    req.push_str("\r\n");
    let mut frame = Vec::with_capacity(req.len() + body.len());
    frame.extend_from_slice(req.as_bytes());
    frame.extend_from_slice(&body);

    if stream.write_all(&frame).is_err() || stream.flush().is_err() {
        return SemanticBridgeOutcome::Unavailable {
            code: "bridge_io_error".into(),
            message: "向本机 Trove.app 语义服务发送请求失败".into(),
            hint: actionable_hint_for_code("bridge_io_error"),
        };
    }

    let mut raw = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if raw.len().saturating_add(n) > MAX_RESPONSE_BYTES {
                    return SemanticBridgeOutcome::Unavailable {
                        code: "response_too_large".into(),
                        message: "语义桥接响应体过大".into(),
                        hint: "请调小 limit 后重试。".into(),
                    };
                }
                raw.extend_from_slice(&chunk[..n]);
            }
            Err(_) => break,
        }
    }

    let Some(hdr_end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
        return SemanticBridgeOutcome::Unavailable {
            code: "invalid_response".into(),
            message: "本机语义服务返回了不完整的 HTTP 响应".into(),
            hint: actionable_hint_for_code("invalid_response"),
        };
    };

    let head = std::str::from_utf8(&raw[..hdr_end]).unwrap_or("");
    let status_code: u16 = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse().ok())
        .unwrap_or(500);
    let body_bytes = &raw[hdr_end + 4..];
    let parsed: Value = serde_json::from_slice(body_bytes).unwrap_or(Value::Null);

    if status_code != 200 {
        let code = parsed
            .get("code")
            .or_else(|| parsed.get("reason"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(if status_code == 401 {
                "auth_required"
            } else {
                "semantic_bridge_unavailable"
            })
            .to_string();
        let message = parsed
            .get("message")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("本机语义服务返回 HTTP {status_code}"));
        let hint = actionable_hint_for_code(&code);
        return SemanticBridgeOutcome::Unavailable {
            code,
            message,
            hint,
        };
    }

    let data = parsed.get("data").unwrap_or(&parsed);
    if data.get("ok").and_then(|v| v.as_bool()) == Some(false) {
        let code = data
            .get("code")
            .or_else(|| data.get("reason"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("semantic_bridge_unavailable")
            .to_string();
        let message = data
            .get("message")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| "语义搜索暂不可用".into());
        let hint = actionable_hint_for_code(&code);
        return SemanticBridgeOutcome::Unavailable {
            code,
            message,
            hint,
        };
    }

    let raw_items = data
        .get("items")
        .and_then(|v| v.as_array())
        .or_else(|| parsed.as_array())
        .cloned()
        .unwrap_or_default();

    let mut items = Vec::with_capacity(raw_items.len());
    for entry in raw_items {
        let Some(id) = entry.get("id").and_then(|v| v.as_str()).map(str::trim) else {
            continue;
        };
        if id.is_empty() {
            continue;
        }
        let score = entry
            .get("score")
            .and_then(|v| v.as_f64())
            .filter(|s| s.is_finite())
            .unwrap_or(0.0);
        items.push(SemanticBridgeHit {
            id: id.to_string(),
            score,
        });
    }
    let model = data
        .get("model")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let indexed_count = data.get("indexedCount").and_then(|v| v.as_u64());

    SemanticBridgeOutcome::Ok(SemanticBridgeSuccess {
        items,
        model,
        indexed_count,
    })
}

/// Outcome of calling `POST http://127.0.0.1:<port>/api/collect` over loopback.
#[derive(Debug, Clone)]
pub enum CollectBridgeOutcome {
    Ok(Value),
    Unavailable {
        code: String,
        message: String,
        hint: String,
    },
}

/// Invoke `POST http://127.0.0.1:<port>/api/collect` strictly over loopback (zero `ureq`,
/// pure stdlib `TcpStream`), delegating URL enlargement (14-site rules), 184-ext check,
/// SSRF IP pinning, and dedup to the running `Trove.app` `trove-ingest` engine.
pub fn call_loopback_collect(
    host: &str,
    port: u16,
    token: Option<&str>,
    request_body: &Value,
) -> CollectBridgeOutcome {
    let host_norm = host.trim().to_ascii_lowercase();
    if !matches!(host_norm.as_str(), "127.0.0.1" | "localhost" | "[::1]") || port == 0 {
        return CollectBridgeOutcome::Unavailable {
            code: "invalid_gui_url".into(),
            message: format!("拒绝连接非本机地址：{host}:{port}"),
            hint: "仅允许连接本机 127.0.0.1 / localhost 回环端口。".into(),
        };
    }

    let addr: SocketAddr = if host_norm == "[::1]" {
        ([0, 0, 0, 0, 0, 0, 0, 1], port).into()
    } else {
        ([127, 0, 0, 1], port).into()
    };

    let mut stream =
        match TcpStream::connect_timeout(&addr, Duration::from_secs(CONNECT_TIMEOUT_SECS)) {
            Ok(s) => s,
            Err(_) => {
                return CollectBridgeOutcome::Unavailable {
                    code: "gui_not_running".into(),
                    message: format!(
                        "无法连接本机 Trove.app 采集服务（127.0.0.1:{port} 未响应）"
                    ),
                    hint: "请启动 Trove.app 并打开同一资源库后再调用 collect_url；或先将文件下载到 MCP roots 允许目录后调用 import_from_root。".into(),
                };
            }
        };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(60)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let body = serde_json::to_vec(request_body).unwrap_or_else(|_| b"{}".to_vec());
    let mut req = format!(
        "POST /api/collect HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Type: application/json; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Connection: close\r\n",
        body.len()
    );
    if let Some(tok) = token.map(str::trim).filter(|s| !s.is_empty()) {
        let clean: String = tok.chars().filter(|&c| c != '\r' && c != '\n').collect();
        if !clean.is_empty() {
            req.push_str(&format!("X-Trove-Token: {clean}\r\n"));
        }
    }
    req.push_str("\r\n");
    let mut frame = Vec::with_capacity(req.len() + body.len());
    frame.extend_from_slice(req.as_bytes());
    frame.extend_from_slice(&body);

    if stream.write_all(&frame).is_err() || stream.flush().is_err() {
        return CollectBridgeOutcome::Unavailable {
            code: "bridge_io_error".into(),
            message: "向本机 Trove.app 采集服务发送请求失败".into(),
            hint: "请确认 Trove.app 正在运行并重试。".into(),
        };
    }

    let mut raw = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if raw.len().saturating_add(n) > MAX_RESPONSE_BYTES {
                    return CollectBridgeOutcome::Unavailable {
                        code: "response_too_large".into(),
                        message: "采集桥接响应体过大".into(),
                        hint: "请减少单次 collect_url 的条目数量后重试。".into(),
                    };
                }
                raw.extend_from_slice(&chunk[..n]);
            }
            Err(_) => break,
        }
    }

    let Some(hdr_end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
        return CollectBridgeOutcome::Unavailable {
            code: "invalid_response".into(),
            message: "本机采集服务返回了不完整的 HTTP 响应".into(),
            hint: "请确认 Trove.app 正在运行并重试。".into(),
        };
    };

    let head = std::str::from_utf8(&raw[..hdr_end]).unwrap_or("");
    let status_code: u16 = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse().ok())
        .unwrap_or(500);
    let body_bytes = &raw[hdr_end + 4..];
    let parsed: Value = serde_json::from_slice(body_bytes).unwrap_or(Value::Null);

    if status_code != 200 {
        let code = parsed
            .get("code")
            .or_else(|| parsed.get("reason"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(if status_code == 401 {
                "auth_required"
            } else if status_code == 429 {
                "collect_busy"
            } else {
                "collect_failed"
            })
            .to_string();
        let message = parsed
            .get("message")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("本机采集服务返回 HTTP {status_code}"));
        let hint = if code == "auth_required" {
            actionable_hint_for_code("auth_required")
        } else if code == "collect_busy" {
            "当前已有并发采集任务进行中，请稍后重试。".into()
        } else {
            "请确认 URL 可公网访问、格式在 184 项支持白名单内，且 Trove.app 已打开可写库。".into()
        };
        return CollectBridgeOutcome::Unavailable {
            code,
            message,
            hint,
        };
    }

    let data = parsed.get("data").cloned().unwrap_or(parsed);
    CollectBridgeOutcome::Ok(data)
}
