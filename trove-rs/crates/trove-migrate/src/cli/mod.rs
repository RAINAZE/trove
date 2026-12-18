//! Unified `trove` CLI entry point for Raycast, Apple Shortcuts, shell pipelines, and automation.
//!
//! Subcommands:
//!   search    Query assets across `.trovelib`, In-Place, or Eagle `.library`
//!   semantic  Natural-language semantic search via running GUI ANE engine (with lexical fallback)
//!   collect   Collect a web URL or bookmark into the active library via loopback GUI / offline store
//!   action    List or execute any registered Trove write/query action (safe dry-run by default)
//!   open      Open a library, asset (`trove://item/<id>`), folder, or reveal file in Finder
//!   import    Import files or directory trees into a library
//!   export    Transcode/resize assets (incl. 10-bit HEIC/AVIF/HDR/animated) or anti-lock-in (`dir` / `eagle`)
//!   migrate   Convert Eagle `.library`, In-Place folder, or `.eaglepack` into `.trovelib`
//!   pack      Stream-pack a `.trovelib` (full or subset) into a `.trovepack` archive
//!   unpack    Stream-unpack & SHA-256 verify a `.trovepack` archive into `.trovelib`
//!   health    Run SQLite integrity, FK, sync-conflict, orphan-media, and optional SHA-256 bit-rot checks
//!   compact   Prune undo log, truncate WAL, and `VACUUM` a catalog database
//!   mcp       Launch the sibling `trove-mcp` MCP server (forwards all args)
//!   serve     Launch the sibling `trove-server` HTTP/SSE server (forwards all args)


mod bus;
mod maint;
mod query;
mod transfer;

use bus::{cmd_collect, cmd_events, cmd_open, exec_sibling};
use maint::{cmd_action, cmd_compact, cmd_completions, cmd_health, cmd_refs, cmd_resolve};
use query::{cmd_info, cmd_list, cmd_search, cmd_semantic};
use transfer::{cmd_export, cmd_import, cmd_migrate, cmd_mount, cmd_pack, cmd_unpack};

use serde::Deserialize;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::time::Duration;
use trove_core::platform::{state_dir_default, stable_library_key_in};
use trove_core::query::QueryParams;
use trove_core::record::ItemRecord;
use trove_core::Library;
use trove_store::{load_inplace_registry, probe_library, InPlaceOpenOptions, LibraryKind, Store};

const CLI_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const CLI_JSON_SCHEMA_VERSION: u32 = 1;

pub const EXIT_OK: u8 = 0;
pub const EXIT_RUNTIME: u8 = 1;
pub const EXIT_USAGE: u8 = 2;
pub const EXIT_CONFLICT: u8 = 3;
pub const EXIT_PRIVACY_DENIED: u8 = 4;
pub const EXIT_DATALESS: u8 = 5;

fn global_usage() -> &'static str {
    concat!(
        "trove — Unified CLI 1.0 for Trove Native DAM\n",
        "\n",
        "Usage:\n",
        "  trove [--privacy-safe] <command> [options]\n",
        "\n",
        "Library Discovery (automatic when <LIB> / --lib is omitted):\n",
        "  1. TROVE_LIBRARY env var\n",
        "  2. Running GUI discovery (STATE_DIR/ingest-runtime.json)\n",
        "  3. Last opened / recent libraries (library.txt, recent-libraries.json, inplace_registry.json)\n",
        "\n",
        "Commands:\n",
        "  list         List assets, folders, or tags in a library (--format table|json|ndjson|ids|paths|uris|null)\n",
        "  search       Query assets in .trovelib / In-Place / Eagle .library (--format ...)\n",
        "  info         Inspect library summary, asset metadata, or folder metadata (--ids - supported)\n",
        "  semantic     Natural-language semantic search via running GUI ANE (auto lexical fallback)\n",
        "  resolve      3-tier CAS self-healing resolver for trove://a/<lib>/<id>[?sha256=&rev=&t=&xywh=]\n",
        "  events       Stream NDJSON library events via STATE_DIR/trove-bus.sock (offline catalog fallback)\n",
        "  refs         Manage external backlinks / Used-In references (`refs list|add|remove`)\n",
        "  mount        Create APFS clonefile zero-space project projection + SHA-256 manifest\n",
        "  completions  Generate shell completions (`completions zsh|bash|fish`)\n",
        "  collect      Collect a web URL or bookmark into the active library\n",
        "  action       List or run any Trove action (safe dry-run preview unless --apply)\n",
        "  open         Open library, item, folder, or search in Trove GUI (or --reveal in Finder)\n",
        "  import       Import files or folder trees into a library\n",
        "  export       Export assets (original|jpeg|png|webp|heic|heic10|avif|heics|dtcg) or full library (dir|eagle|bagit)\n",
        "  migrate      Migrate Eagle .library, In-Place folder, or .eaglepack to .trovelib\n",
        "  pack         Stream-pack .trovelib (full or subset) into .trovepack\n",
        "  unpack       Stream-unpack & verify .trovepack into .trovelib\n",
        "  health       Check catalog integrity, FKs, sync conflicts, orphan media & bit-rot (--verify-sha256)\n",
        "  compact      Prune undo log, truncate WAL, and VACUUM SQLite catalog\n",
        "  mcp          Start trove-mcp MCP server (forwards all trailing arguments)\n",
        "  serve        Start trove-server HTTP/SSE server (forwards all trailing arguments)\n",
        "\n",
        "Exit Codes:\n",
        "  0  Success\n",
        "  1  Runtime / I/O / not-found / integrity error\n",
        "  2  Invalid CLI usage or flag\n",
        "  3  Conflict / read-only / lock / destination exists\n",
        "  4  Privacy denied (Private Vault / NO_MCP policy)\n",
        "  5  Cloud-evicted file (SF_DATALESS) requires local download\n",
        "\n",
        "Global Options:\n",
        "  --privacy-safe  Enforce fail-closed Private Vault isolation (default: ON; never leaks vault assets)\n",
        "  -h, --help      Show help (use `trove help <command>` or `trove <command> --help`)\n",
        "  -V, --version   Show CLI version"
    )
}

#[derive(Debug, Clone)]
pub struct CliOutput {
    pub exit_code: u8,
    pub stdout: String,
    pub stderr: String,
}

/// Fail-closed query wrapper that ALWAYS isolates Private Vault folders and all descendant assets.
fn query_library_privacy_safe<'a>(
    lib: &'a Library,
    qp: &QueryParams<'_>,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    if let Some(fid) = qp.folder {
        if lib.is_folder_in_vault(fid) {
            return (Vec::new(), 0, 0);
        }
    }
    if lib.effective_vault_folder_ids.is_empty() {
        return lib.query_ex(qp);
    }
    let full_qp = QueryParams {
        offset: 0,
        limit: None,
        need_bytes: false,
        count_only: false,
        ..*qp
    };
    let (all_rows, _, _) = lib.query_ex(&full_qp);
    let filtered: Vec<&'a ItemRecord> = all_rows
        .into_iter()
        .filter(|r| !lib.is_item_in_vault(r))
        .collect();
    let total = filtered.len();
    let total_bytes: u64 = if qp.need_bytes {
        filtered
            .iter()
            .map(|r| r.size.unwrap_or(0).max(0) as u64)
            .sum()
    } else {
        0
    };
    let start = qp.offset.min(total);
    let end = match qp.limit {
        Some(lim) => start.saturating_add(lim).min(total),
        None => total,
    };
    (filtered[start..end].to_vec(), total, total_bytes)
}

fn visible_folders_for_record(lib: &Library, rec: &ItemRecord) -> Vec<String> {
    if lib.effective_vault_folder_ids.is_empty() {
        return rec.folders.clone();
    }
    rec.folders
        .iter()
        .filter(|fid| !lib.is_folder_in_vault(fid))
        .cloned()
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum ListOutputFormat {
    #[default]
    Table,
    Json,
    Ndjson,
    Ids,
    Paths,
    Uris,
    Null,
}

impl ListOutputFormat {
    fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "table" | "text" => Ok(Self::Table),
            "json" => Ok(Self::Json),
            "ndjson" | "jsonl" => Ok(Self::Ndjson),
            "ids" | "id" => Ok(Self::Ids),
            "paths" | "path" => Ok(Self::Paths),
            "uris" | "uri" => Ok(Self::Uris),
            "null" | "nul" | "zero" => Ok(Self::Null),
            other => Err(format!(
                "invalid --format '{other}' (expected table|json|ndjson|ids|paths|uris|null)"
            )),
        }
    }
}

fn effective_library_id(lib: &Library, state_dir: Option<&Path>) -> String {
    if let Some(ref lid) = lib.library_id {
        if !lid.trim().is_empty() {
            return lid.clone();
        }
    }
    let eff = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));
    stable_library_key_in(&eff, &lib.path)
}

fn lookup_asset_sha256(lib: &Library, asset_id: &str) -> Option<String> {
    let mtx = lib.store.as_ref()?;
    let guard = mtx.lock().ok()?;
    guard
        .conn()
        .query_row(
            "SELECT CASE WHEN content_sha256 IS NOT NULL AND length(content_sha256) > 0 THEN LOWER(hex(content_sha256)) ELSE NULL END FROM assets WHERE id = ?1",
            [asset_id],
            |r| r.get::<_, Option<String>>(0),
        )
        .ok()
        .flatten()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn canonical_asset_uri_for(lib: &Library, state_dir: Option<&Path>, asset_id: &str, sha256: Option<&str>) -> String {
    let lid = effective_library_id(lib, state_dir);
    match sha256.map(str::trim).filter(|s| !s.is_empty()) {
        Some(s) => {
            let short: String = s.chars().take(16).collect();
            format!("trove://a/{lid}/{asset_id}?sha256={short}")
        }
        None => format!("trove://a/{lid}/{asset_id}"),
    }
}

fn format_asset_json(lib: &Library, r: &ItemRecord) -> Value {
    let lid = effective_library_id(lib, None);
    let sha = lookup_asset_sha256(lib, &r.id);
    let uri = canonical_asset_uri_for(lib, None, &r.id, sha.as_deref());
    json!({
        "id": r.id,
        "libraryId": lid,
        "name": r.name,
        "ext": r.ext,
        "size": r.size,
        "width": r.width,
        "height": r.height,
        "star": r.star,
        "triage": r.triage,
        "tags": r.tags,
        "folders": visible_folders_for_record(lib, r),
        "url": r.url,
        "annotation": r.annotation,
        "btime": r.btime,
        "mtime": r.mtime,
        "isDeleted": r.is_deleted,
        "sha256": sha,
        "canonicalUri": uri,
        "path": r.original.as_ref().map(|p| p.to_string_lossy().into_owned()),
    })
}

fn format_items_with_mode(
    lib: &Library,
    items: &[&ItemRecord],
    fmt: ListOutputFormat,
) -> Option<CliOutput> {
    match fmt {
        ListOutputFormat::Table | ListOutputFormat::Json => None,
        ListOutputFormat::Ndjson => {
            let mut lines = Vec::with_capacity(items.len());
            for r in items {
                let mut v = format_asset_json(lib, r);
                if let Some(m) = v.as_object_mut() {
                    m.insert("schemaVersion".into(), json!(CLI_JSON_SCHEMA_VERSION));
                }
                lines.push(serde_json::to_string(&v).unwrap_or_default());
            }
            Some(CliOutput::ok(lines.join("\n")))
        }
        ListOutputFormat::Ids => {
            let lines: Vec<String> = items.iter().map(|r| r.id.clone()).collect();
            Some(CliOutput::ok(lines.join("\n")))
        }
        ListOutputFormat::Paths => {
            let lines: Vec<String> = items
                .iter()
                .filter_map(|r| r.original.as_ref().map(|p| p.to_string_lossy().into_owned()))
                .collect();
            Some(CliOutput::ok(lines.join("\n")))
        }
        ListOutputFormat::Uris => {
            let lines: Vec<String> = items
                .iter()
                .map(|r| {
                    let sha = lookup_asset_sha256(lib, &r.id);
                    canonical_asset_uri_for(lib, None, &r.id, sha.as_deref())
                })
                .collect();
            Some(CliOutput::ok(lines.join("\n")))
        }
        ListOutputFormat::Null => {
            let paths: Vec<String> = items
                .iter()
                .filter_map(|r| r.original.as_ref().map(|p| p.to_string_lossy().into_owned()))
                .collect();
            let mut joined = paths.join("\0");
            if !joined.is_empty() {
                joined.push('\0');
            }
            Some(CliOutput::ok(joined))
        }
    }
}

fn read_ids_spec(raw: &str, stdin_override: Option<&str>) -> Vec<String> {
    if raw.trim() == "-" {
        let content = if let Some(s) = stdin_override {
            s.to_string()
        } else {
            let mut buf = String::new();
            let _ = std::io::stdin().read_to_string(&mut buf);
            buf
        };
        let mut out = Vec::new();
        for tok in content.split(|c: char| c == '\n' || c == '\r' || c == ',' || c == '\0' || c.is_whitespace()) {
            let t = tok.trim();
            if !t.is_empty() {
                // Also accept `trove://a/<lib>/<id>[?...]` or `trove://item/<id>` piped via stdin!
                if let Some(id) = extract_id_from_uri_or_raw(t) {
                    out.push(id);
                }
            }
        }
        out
    } else {
        split_csv(raw)
    }
}

fn extract_id_from_uri_or_raw(raw: &str) -> Option<String> {
    let t = raw.trim();
    if t.is_empty() {
        return None;
    }
    if let Some(rest) = t.strip_prefix("trove://a/") {
        let base = rest.split('?').next().unwrap_or(rest);
        let mut parts = base.split('/');
        let _lib = parts.next()?;
        let id = parts.next()?.trim();
        return (!id.is_empty()).then(|| id.to_string());
    }
    if let Some(rest) = t.strip_prefix("trove://item/") {
        let id = rest.split('?').next().unwrap_or(rest).trim();
        return (!id.is_empty()).then(|| id.to_string());
    }
    Some(t.to_string())
}

impl CliOutput {
    fn ok(stdout: impl Into<String>) -> Self {
        Self {
            exit_code: EXIT_OK,
            stdout: stdout.into(),
            stderr: String::new(),
        }
    }

    fn err(code: u8, msg: impl Into<String>, as_json: bool) -> Self {
        let m = msg.into();
        if as_json {
            Self {
                exit_code: code,
                stdout: json!({
                    "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                    "ok": false,
                    "exitCode": code,
                    "error": m
                })
                .to_string(),
                stderr: String::new(),
            }
        } else {
            Self {
                exit_code: code,
                stdout: String::new(),
                stderr: m,
            }
        }
    }
}

fn take_val(
    args: &[String],
    idx: &mut usize,
    inline: Option<&str>,
    flag: &str,
) -> Result<String, String> {
    if let Some(v) = inline {
        if v.is_empty() {
            return Err(format!("error: {flag} requires a non-empty value"));
        }
        return Ok(v.to_string());
    }
    *idx += 1;
    match args.get(*idx) {
        Some(v) => Ok(v.clone()),
        None => Err(format!("error: {flag} requires a value")),
    }
}

fn split_flag(raw: &str) -> (&str, Option<&str>) {
    match raw.split_once('=') {
        Some((k, v)) if k.starts_with("--") => (k, Some(v)),
        _ => (raw, None),
    }
}

fn split_csv(raw: &str) -> Vec<String> {
    raw.split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

#[doc(hidden)]
pub fn extract_count_field(val: &Value, key: &str) -> usize {
    let read_v = |v: &Value| -> Option<usize> {
        v.as_u64()
            .map(|n| n as usize)
            .or_else(|| v.as_array().map(|a| a.len()))
    };
    val.get(key)
        .and_then(read_v)
        .or_else(|| val.pointer(&format!("/result/{key}")).and_then(read_v))
        .or_else(|| val.get("count").and_then(|v| v.as_u64()).map(|n| n as usize))
        .or_else(|| val.pointer("/result/count").and_then(|v| v.as_u64()).map(|n| n as usize))
        .unwrap_or(0)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CliRuntimeDiscovery {
    #[allow(dead_code)]
    #[serde(default)]
    pid: u32,
    #[serde(default = "default_loopback_host")]
    host: String,
    port: u16,
    #[serde(default)]
    library_path: Option<String>,
    #[allow(dead_code)]
    #[serde(default)]
    auth_required: bool,
    #[serde(default)]
    token: Option<String>,
    #[serde(default)]
    socket_path: Option<String>,
}

fn default_loopback_host() -> String {
    "127.0.0.1".to_string()
}

fn read_runtime_discovery(state_dir: &Path) -> Option<CliRuntimeDiscovery> {
    let raw = std::fs::read(state_dir.join("ingest-runtime.json")).ok()?;
    serde_json::from_slice(&raw).ok()
}

fn looks_like_known_library(p: &Path, state_dir: &Path) -> bool {
    if !p.exists() {
        return false;
    }
    let probed = probe_library(p, Some(state_dir));
    matches!(
        probed.library_kind,
        LibraryKind::TroveManaged | LibraryKind::InPlace | LibraryKind::EagleLegacy
    )
}

/// Automatically discover the active library when `--lib` / `<LIB>` is omitted:
/// 1. Explicit path -> 2. `TROVE_LIBRARY` env -> 3. `STATE_DIR/ingest-runtime.json` (`libraryPath`)
/// -> 4. `STATE_DIR/library.txt` -> 5. `STATE_DIR/recent-libraries.json` -> 6. `STATE_DIR/inplace-registry.json`.
fn resolve_library_path(
    explicit: Option<PathBuf>,
    state_dir: Option<&Path>,
) -> Result<PathBuf, String> {
    if let Some(p) = explicit {
        return Ok(p);
    }
    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));

    if let Ok(env_lib) = std::env::var("TROVE_LIBRARY") {
        let trimmed = env_lib.trim();
        if !trimmed.is_empty() {
            let cand = PathBuf::from(trimmed);
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    if let Some(disc) = read_runtime_discovery(&eff_state) {
        if let Some(lp) = disc.library_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            let cand = PathBuf::from(lp);
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    if let Ok(raw) = std::fs::read_to_string(eff_state.join("library.txt")) {
        if let Some(line) = raw.lines().map(str::trim).find(|s| !s.is_empty()) {
            let cand = PathBuf::from(line);
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    if let Ok(raw) = std::fs::read(eff_state.join("recent-libraries.json")) {
        if let Ok(Value::Array(entries)) = serde_json::from_slice::<Value>(&raw) {
            for ent in entries {
                if let Some(p_str) = ent
                    .get("path")
                    .or_else(|| ent.get("libraryPath"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let cand = PathBuf::from(p_str);
                    if cand.exists() {
                        return Ok(cand);
                    }
                }
            }
        }
    }

    let reg = load_inplace_registry(&eff_state);
    if !reg.roots.is_empty() {
        let mut entries = reg.roots;
        entries.sort_by(|a, b| b.updated_at_ms.cmp(&a.updated_at_ms));
        for ent in entries {
            let cand = PathBuf::from(ent.abs_path.trim());
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    Err(
        "no library specified and auto-discovery found no active or recent library (pass --lib <PATH> or open a library in Trove.app)"
            .to_string(),
    )
}

fn parse_loopback_gui_url(raw: &str) -> Result<(String, u16), String> {
    let trimmed = raw.trim();
    let rest = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("HTTP://"))
        .ok_or_else(|| format!("--gui-url only accepts loopback http://127.0.0.1:<port> (got {raw:?})"))?;
    let hostport = rest.split('/').next().unwrap_or("").trim();
    let Some((host, Some(port))) = trove_core::net_guard::parse_host_port(hostport) else {
        return Err(format!("invalid --gui-url host:port: {raw:?}"));
    };
    if !matches!(host.as_str(), "127.0.0.1" | "localhost" | "[::1]") {
        return Err(format!("refusing non-loopback --gui-url host {host:?}"));
    }
    if port == 0 {
        return Err("--gui-url port cannot be 0".into());
    }
    Ok((host, port))
}

fn resolve_gui_endpoint(
    gui_url: Option<&str>,
    token_override: Option<&str>,
    state_dir: &Path,
) -> Result<(String, u16, Option<String>), String> {
    if let Some(raw) = gui_url {
        let (host, port) = parse_loopback_gui_url(raw)?;
        let tok = token_override
            .map(str::to_string)
            .or_else(|| read_runtime_discovery(state_dir).and_then(|d| d.token));
        return Ok((host, port, tok));
    }
    let Some(disc) = read_runtime_discovery(state_dir) else {
        return Err(format!(
            "Trove.app local capture endpoint not found ({})",
            state_dir.join("ingest-runtime.json").display()
        ));
    };
    let host = if matches!(disc.host.as_str(), "127.0.0.1" | "localhost" | "[::1]") {
        disc.host
    } else {
        "127.0.0.1".to_string()
    };
    if disc.port == 0 {
        return Err("invalid port 0 in ingest-runtime.json".into());
    }
    let tok = token_override.map(str::to_string).or(disc.token);
    Ok((host, disc.port, tok))
}

fn post_loopback_json(
    host: &str,
    port: u16,
    path: &str,
    token: Option<&str>,
    body: &Value,
) -> Result<(u16, Value), String> {
    let connect_host = if host == "localhost" { "127.0.0.1" } else { host };
    let addr: SocketAddr = format!("{connect_host}:{port}")
        .parse()
        .map_err(|e| format!("invalid loopback address {connect_host}:{port}: {e}"))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|e| format!("failed connecting to Trove GUI at {connect_host}:{port}: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let body_bytes = serde_json::to_vec(body).map_err(|e| format!("json encode: {e}"))?;
    let mut req = format!(
        "POST {path} HTTP/1.1\r\nHost: {connect_host}:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n",
        body_bytes.len()
    );
    if let Some(tok) = token.map(str::trim).filter(|s| !s.is_empty()) {
        let clean: String = tok.chars().filter(|&c| c != '\r' && c != '\n').collect();
        if !clean.is_empty() {
            req.push_str(&format!("X-Trove-Token: {clean}\r\n"));
        }
    }
    req.push_str("\r\n");

    let mut frame = Vec::with_capacity(req.len() + body_bytes.len());
    frame.extend_from_slice(req.as_bytes());
    frame.extend_from_slice(&body_bytes);

    stream
        .write_all(&frame)
        .and_then(|_| stream.flush())
        .map_err(|e| format!("loopback write failed: {e}"))?;

    let mut raw = Vec::new();
    let mut buf = [0u8; 8192];
    const MAX_RESP: usize = 8 * 1024 * 1024;
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if raw.len().saturating_add(n) > MAX_RESP {
                    return Err("loopback HTTP response exceeded 8 MiB limit".into());
                }
                raw.extend_from_slice(&buf[..n]);
            }
            Err(e) => return Err(format!("loopback read failed: {e}")),
        }
    }
    let split_pos = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| "malformed HTTP response from Trove GUI".to_string())?;
    let header_str = std::str::from_utf8(&raw[..split_pos]).unwrap_or("");
    let status_code = header_str
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(500);
    let body_slice = &raw[split_pos + 4..];
    let parsed = serde_json::from_slice::<Value>(body_slice)
        .unwrap_or_else(|_| json!({"raw": String::from_utf8_lossy(body_slice)}));
    Ok((status_code, parsed))
}

fn url_encode_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.as_bytes() {
        let keep = b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~');
        if keep {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn open_store_auto(lib_path: &Path, state_dir: Option<&Path>) -> Result<Store, String> {
    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(lib_path, Some(&eff_state));
    match probed.library_kind {
        LibraryKind::TroveManaged => Store::open_managed(lib_path).map_err(|e| e.to_string()),
        LibraryKind::InPlace => Store::open_inplace_in_state_dir(
            lib_path,
            &eff_state,
            &InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id: probed.library_id,
                ..Default::default()
            },
        )
        .map_err(|e| e.to_string()),
        LibraryKind::EagleLegacy => Err(
            "library is an Eagle legacy .library without a Trove SQLite catalog (migrate first or use supported Eagle subcommands)".to_string(),
        ),
        LibraryKind::PlainDir => Err(format!(
            "unrecognized library path (not .trovelib / registered In-Place): {}",
            lib_path.display()
        )),
    }
}


fn ensure_cli_json_schema_version(mut out: CliOutput, args: &[String]) -> CliOutput {
    let wants_json = args.iter().any(|a| {
        a == "--json"
            || a == "--format=json"
            || a == "--format=openassetio"
            || a == "-f=json"
    }) || args.windows(2).any(|w| {
        (w[0] == "--format" || w[0] == "-f")
            && (w[1].eq_ignore_ascii_case("json") || w[1].eq_ignore_ascii_case("openassetio"))
    });
    if !wants_json || out.stdout.trim().is_empty() {
        return out;
    }
    if let Ok(mut val) = serde_json::from_str::<Value>(&out.stdout) {
        if let Some(obj) = val.as_object_mut() {
            obj.entry("schemaVersion".to_string())
                .or_insert_with(|| json!(CLI_JSON_SCHEMA_VERSION));
            obj.entry("ok".to_string())
                .or_insert_with(|| json!(out.exit_code == EXIT_OK));
            if let Ok(pretty) = serde_json::to_string_pretty(&val) {
                out.stdout = pretty;
            }
        }
    }
    out
}

const KNOWN_SUBCOMMANDS: &[&str] = &[
    "list",
    "search",
    "info",
    "semantic",
    "resolve",
    "events",
    "refs",
    "mount",
    "completions",
    "collect",
    "action",
    "open",
    "import",
    "export",
    "migrate",
    "pack",
    "unpack",
    "health",
    "compact",
    "mcp",
    "serve",
    "help",
    "version",
];

fn levenshtein_distance(a: &str, b: &str) -> usize {
    let a_chars: Vec<char> = a.chars().collect();
    let b_chars: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=b_chars.len()).collect();
    let mut curr = vec![0usize; b_chars.len() + 1];
    for (i, &ca) in a_chars.iter().enumerate() {
        curr[0] = i + 1;
        for (j, &cb) in b_chars.iter().enumerate() {
            let cost = usize::from(ca != cb);
            curr[j + 1] = (prev[j + 1] + 1).min(curr[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b_chars.len()]
}

fn suggest_subcommand(input: &str) -> Option<&'static str> {
    let lowered = input.trim().to_ascii_lowercase();
    if lowered.is_empty() {
        return None;
    }
    let mut best: Option<(&'static str, usize)> = None;
    for &cmd in KNOWN_SUBCOMMANDS {
        let dist = levenshtein_distance(&lowered, cmd);
        if dist <= 2 && best.map_or(true, |(_, d)| dist < d) {
            best = Some((cmd, dist));
        }
    }
    best.map(|(cmd, _)| cmd)
}

fn unknown_subcommand_error(other: &str) -> CliOutput {
    let msg = if let Some(suggestion) = suggest_subcommand(other) {
        format!(
            "unknown subcommand '{other}'. Did you mean '{suggestion}'?\nRun 'trove --help' to see available commands."
        )
    } else {
        format!(
            "unknown subcommand '{other}'.\nRun 'trove --help' to see available commands."
        )
    };
    CliOutput::err(EXIT_USAGE, msg, false)
}

pub fn run_cli(args: &[String]) -> CliOutput {
    run_cli_with_stdin(args, None)
}

/// Testable CLI entry point supporting explicit `stdin_override` for `--ids -` pipelines.
pub fn run_cli_with_stdin(args: &[String], stdin_override: Option<&str>) -> CliOutput {
    // Strip leading global `--privacy-safe` flags (fail-closed default ON; explicitly reject
    // any attempt to disable Private Vault isolation from unauthenticated CLI).
    let mut start = 0usize;
    while start < args.len() {
        match args[start].as_str() {
            "--privacy-safe" => start += 1,
            "--no-privacy-safe" | "--include-vault" | "--unsafe-vault" => {
                return CliOutput::err(
                    EXIT_USAGE,
                    "Private Vault isolation cannot be disabled from CLI (--privacy-safe is mandatory fail-closed)",
                    false,
                );
            }
            _ => break,
        }
    }
    let slice = &args[start..];
    if slice.is_empty() {
        return CliOutput {
            exit_code: EXIT_USAGE,
            stdout: String::new(),
            stderr: global_usage().to_string(),
        };
    }

    let raw_out = match slice[0].as_str() {
        "-h" | "--help" => CliOutput::ok(global_usage()),
        "help" => {
            if slice.len() >= 2 {
                let target = slice[1].as_str();
                if matches!(target, "help" | "-h" | "--help") {
                    CliOutput::ok(global_usage())
                } else if KNOWN_SUBCOMMANDS.contains(&target) {
                    run_cli_with_stdin(&[target.to_string(), "--help".to_string()], None)
                } else {
                    unknown_subcommand_error(target)
                }
            } else {
                CliOutput::ok(global_usage())
            }
        }
        "-V" | "--version" | "version" => CliOutput::ok(format!("trove {CLI_VERSION}")),
        "list" => cmd_list(&slice[1..]),
        "search" => cmd_search(&slice[1..]),
        "info" => cmd_info(&slice[1..], stdin_override),
        "semantic" => cmd_semantic(&slice[1..]),
        "resolve" => cmd_resolve(&slice[1..]),
        "events" => cmd_events(&slice[1..]),
        "refs" => cmd_refs(&slice[1..], stdin_override),
        "mount" => cmd_mount(&slice[1..], stdin_override),
        "completions" => cmd_completions(&slice[1..]),
        "collect" => cmd_collect(&slice[1..]),
        "action" => cmd_action(&slice[1..]),
        "open" => cmd_open(&slice[1..]),
        "import" => cmd_import(&slice[1..]),
        "export" => cmd_export(&slice[1..], stdin_override),
        "migrate" => cmd_migrate(&slice[1..]),
        "pack" => cmd_pack(&slice[1..]),
        "unpack" => cmd_unpack(&slice[1..]),
        "health" => cmd_health(&slice[1..]),
        "compact" => cmd_compact(&slice[1..]),
        "mcp" => exec_sibling("trove-mcp", &slice[1..]),
        "serve" => exec_sibling("trove-server", &slice[1..]),
        other => unknown_subcommand_error(other),
    };
    ensure_cli_json_schema_version(raw_out, slice)
}

/// Shared CLI execution entry point invoked by both the standalone `trove` binary and
/// C-ABI `#78 trove_cli_run` (`libtrove_ffi.dylib` Plan C thin launcher).
pub fn cli_run(args: &[String]) -> i32 {
    let out = run_cli(args);
    if !out.stdout.is_empty() {
        println!("{}", out.stdout);
    }
    if !out.stderr.is_empty() {
        eprintln!("{}", out.stderr);
    }
    out.exit_code as i32
}

#[cfg(test)]
mod cli_ergonomics_tests {
    use super::*;

    #[test]
    fn help_subcommand_routes_to_subcommand_usage() {
        let out = run_cli(&["help".to_string(), "search".to_string()]);
        assert_eq!(out.exit_code, EXIT_OK);
        assert!(
            out.stdout.contains("Usage: trove search"),
            "expected search usage, got: {}",
            out.stdout
        );
    }

    #[test]
    fn unknown_subcommand_suggests_closest_match_concisely() {
        let out = run_cli(&["serch".to_string()]);
        assert_eq!(out.exit_code, EXIT_USAGE);
        assert!(out.stderr.contains("Did you mean 'search'?"));
        assert!(out.stderr.contains("trove --help"));
        assert!(out.stderr.lines().count() <= 3);
    }

    #[test]
    fn unknown_subcommand_far_typo_omits_suggestion() {
        let out = run_cli(&["zzzzzzzz".to_string()]);
        assert_eq!(out.exit_code, EXIT_USAGE);
        assert!(!out.stderr.contains("Did you mean"));
        assert!(out.stderr.contains("trove --help"));
    }
}
