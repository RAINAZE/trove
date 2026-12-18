//! HTTP route handlers matching `src/m1-viewer/api_routes.py`, `api_handlers_read.py`,
//! and `api_handlers_write.py`.

use axum::{
    body::Body,
    extract::{Path as AxumPath, RawQuery, State},
    http::{header, HeaderMap, Method, StatusCode},
    response::{
        sse::{Event as SseEvent, KeepAlive, Sse},
        IntoResponse, Response,
    },
    Extension,
};
use bytes::Bytes;
use chrono::{Local, TimeZone};
use futures_core::Stream;
use serde_json::{json, Map, Value};
use sha1::{Digest, Sha1};
use std::collections::{HashMap, HashSet, VecDeque};
use std::convert::Infallible;
use std::fs;
use std::io::SeekFrom;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeekExt, ReadBuf};
use tokio::sync::broadcast;
use trove_conditions::{fields_meta, unsupported_properties, validate_conditions};
use trove_core::dup::{find_duplicates_ex, find_similar_duplicates_ex};
use trove_core::phash::{DEFAULT_THRESHOLD as PHASH_DEFAULT_THRESHOLD, MAX_THRESHOLD as PHASH_MAX_THRESHOLD};
use trove_core::group::{group_items, group_keys_meta, GROUP_KEYS};
use trove_core::platform::{norm_path_str, path_is_inside, reveal_in_file_manager};
use trove_core::{load_item_raw, query_ex, rand_window_order, valid_id, Library, LibraryMode, QueryParams};
use trove_ingest::collect::{collect_with_importer, CollectRequest, MAX_ITEMS as COLLECT_MAX_ITEMS};
use trove_ingest::http_loopback::{
    parse_collect_asset_request, parse_collect_upload_request, CollectCheckRequest,
};
use trove_ingest::watch::{
    validate_watch_dir, watch_status_value, WatchMode, WatchRule,
};
use trove_store::compound_reconcile::V3ProbeEnrichment;
use trove_store::{AssetDomainMetaRow, AssetRow, AssetUpsert, VirtualAssetCreate};
use trove_types::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};
use trove_write::actions::{list_actions, run_action_with_lib};
use trove_write::atomic::{now_ms, ts_name, WriteError};
use trove_write::files::{
    import_files_with_lib, import_tree_with_lib, list_trash, merge_duplicates, merge_plan,
    rename_batch, rename_item, trash_empty, trash_purge,
};
use trove_write::folder::{
    folder_create, folder_delete, folder_move, folder_rename, folder_scope_ids,
    folder_set_order_by, folder_sort,
};
use trove_write::guard::{acquire_write_lock, ensure_writable_for_lib};
use trove_write::journal::{apply as apply_items, build_changes, undo};
use trove_write::savedfilter::{
    list_saved_filters, savedfilter_create, savedfilter_delete, savedfilter_update,
};
use trove_write::smartfolder::{smartfolder_create, smartfolder_delete, smartfolder_update};
use trove_write::store_ops;
use trove_write::tag::{tag_delete, tag_merge, tag_rename, tag_set};
use trove_write::taggroup::{taggroup_create, taggroup_delete, taggroup_update};

use crate::mime::{guess_mime_from_path, sniff_mime};
use crate::state::{
    fs_dir_allowed, looks_like_library_in, reveal_target_allowed, AppState, AuthRole, ServerEvent,
};

const LIMIT_MAX: usize = 20_000;
const EXPORT_LIMIT_DEFAULT: usize = 200_000;
const EXPORT_LIMIT_MAX: usize = 1_000_000;
const IMMUTABLE_CACHE: &str = "public, max-age=31536000, immutable";

// --------------------------------------------------------------------------
// Response & Query Helpers
// --------------------------------------------------------------------------

pub fn resp_json_bytes(
    status: StatusCode,
    bytes: Bytes,
    etag: Option<&str>,
    cache_control: &str,
    head_only: bool,
) -> Response {
    let mut b = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, "application/json; charset=utf-8")
        .header(header::CONTENT_LENGTH, bytes.len())
        .header(header::CACHE_CONTROL, cache_control)
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff");
    if let Some(et) = etag {
        b = b.header(header::ETAG, et);
    }
    let body = if head_only { Body::empty() } else { Body::from(bytes) };
    b.body(body).unwrap()
}

pub fn json_ok(data: Value, etag: Option<&str>, cache_control: &str, head_only: bool) -> Response {
    let payload = json!({"status": "success", "data": data});
    let bytes = Bytes::from(serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec()));
    resp_json_bytes(StatusCode::OK, bytes, etag, cache_control, head_only)
}

#[inline]
fn json_ok_no_store(data: Value) -> Response {
    json_ok(data, None, "no-store", false)
}

fn json_str_vec(val: &Value, key: &str) -> Vec<String> {
    val.get(key)
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

fn json_opt_str_vec(val: &Value, key: &str) -> Option<Vec<String>> {
    val.get(key).and_then(|v| v.as_array()).map(|a| {
        a.iter()
            .filter_map(|x| x.as_str().map(str::to_string))
            .collect()
    })
}

pub fn json_err(status: StatusCode, code: &str, msg: &str) -> Response {
    let payload = trove_write::response::error_payload(code, msg);
    let bytes = Bytes::from(serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec()));
    resp_json_bytes(status, bytes, None, "no-store", false)
}

fn committed_refresh_error(err: impl std::fmt::Display) -> Response {
    json_err(
        StatusCode::INTERNAL_SERVER_ERROR,
        trove_write::response::COMMITTED_REFRESH_FAILED,
        &trove_core::library::committed_refresh_message(err),
    )
}

pub fn write_err_resp(e: WriteError) -> Response {
    match e {
        WriteError::Refused(m) => json_err(StatusCode::CONFLICT, "write_refused", &m),
        WriteError::UndoRefused(m) => json_err(StatusCode::CONFLICT, "undo_refused", &m),
        WriteError::NotFound(m) => {
            let code = if m.contains("日志") { "no_journal" } else { "not_found" };
            json_err(StatusCode::NOT_FOUND, code, &m)
        }
        WriteError::BadRequest(m) => json_err(StatusCode::BAD_REQUEST, "bad_request", &m),
        WriteError::Io(m) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "server_error", &m),
    }
}

fn etag_matched(headers: &HeaderMap, etag: &str) -> bool {
    let Some(inm) = headers.get(header::IF_NONE_MATCH).and_then(|v| v.to_str().ok()) else {
        return false;
    };
    let inm = inm.trim();
    if inm.is_empty() {
        return false;
    }
    if inm == "*" {
        return true;
    }
    let want = etag.strip_prefix("W/").unwrap_or(etag);
    for part in inm.split(',') {
        let tok = part.trim();
        if tok == etag || tok.strip_prefix("W/").unwrap_or(tok) == want {
            return true;
        }
    }
    false
}

fn resp_304(etag: &str) -> Response {
    Response::builder()
        .status(StatusCode::NOT_MODIFIED)
        .header(header::ETAG, etag)
        .header(header::CACHE_CONTROL, "no-cache")
        .body(Body::empty())
        .unwrap()
}

pub use trove_core::net_guard::percent_decode as pct_decode;

fn parse_query_map(raw_q: Option<&str>) -> HashMap<String, String> {
    let mut m = HashMap::new();
    let Some(qs) = raw_q else { return m };
    for pair in qs.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = match pair.split_once('=') {
            Some((a, b)) => (pct_decode(a), pct_decode(b)),
            None => (pct_decode(pair), String::new()),
        };
        m.insert(k, v);
    }
    m
}

fn qs_non_empty<'a>(qs: &'a HashMap<String, String>, key: &str) -> Option<&'a str> {
    qs.get(key).map(String::as_str).filter(|s| !s.is_empty())
}

fn guard_write(state: &AppState) -> Result<(), Response> {
    if state.write_enabled {
        Ok(())
    } else {
        Err(json_err(
            StatusCode::FORBIDDEN,
            "read_only",
            "服务以只读模式启动（--read-only），写入被禁用",
        ))
    }
}

fn parse_json_body(body: &[u8]) -> Result<Value, Response> {
    if body.is_empty() {
        return Ok(json!({}));
    }
    serde_json::from_slice::<Value>(body)
        .map_err(|e| json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("JSON 解析失败：{e}")))
}

async fn run_blocking<F>(f: F) -> Response
where
    F: FnOnce() -> Response + Send + 'static,
{
    match tokio::task::spawn_blocking(f).await {
        Ok(resp) => resp,
        Err(e) => json_err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "server_error",
            &format!("后台任务失败：{e}"),
        ),
    }
}

async fn run_write_json<F>(st: Arc<AppState>, body: Bytes, f: F) -> Response
where
    F: FnOnce(&AppState, Value, PathBuf) -> Response + Send + 'static,
{
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let b = match parse_json_body(&body) {
        Ok(v) => v,
        Err(r) => return r,
    };
    run_blocking(move || {
        let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let lib_path = st.lib.read().unwrap().path.clone();
        f(&st, b, lib_path)
    })
    .await
}

// --------------------------------------------------------------------------
// GET: Static UI & Assets
// --------------------------------------------------------------------------

pub async fn get_index(method: Method, headers: HeaderMap, State(st): State<Arc<AppState>>) -> Response {
    let p = st.assets_root.join("index.html");
    let Some(cached) = st.read_cached_asset(&p) else {
        return json_err(StatusCode::NOT_FOUND, "not_found", "资源不存在");
    };
    if etag_matched(&headers, &cached.etag) {
        return resp_304(&cached.etag);
    }
    let body = if method == Method::HEAD { Body::empty() } else { Body::from(cached.data.clone()) };
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/html; charset=utf-8")
        .header(header::CONTENT_LENGTH, cached.data.len())
        .header(header::ETAG, cached.etag)
        .header(header::CACHE_CONTROL, "no-cache")
        .header("X-Frame-Options", "DENY")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header("Referrer-Policy", "no-referrer")
        .body(body)
        .unwrap()
}

pub async fn get_asset(
    method: Method,
    headers: HeaderMap,
    AxumPath(rel_raw): AxumPath<String>,
    State(st): State<Arc<AppState>>,
) -> Response {
    let rel = pct_decode(&rel_raw);
    if rel.is_empty() || rel.starts_with('/') || rel.contains('\\') || rel.contains('\0') {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "非法资源路径");
    }
    let parts: Vec<&str> = rel.split('/').collect();
    if parts.iter().any(|s| s.is_empty() || *s == "." || *s == ".." || s.contains(':')) {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "非法资源路径");
    }
    let fname = parts.last().unwrap();
    let mime = if fname.ends_with(".css") || fname.ends_with(".CSS") {
        "text/css; charset=utf-8"
    } else if fname.ends_with(".js") || fname.ends_with(".JS") {
        "text/javascript; charset=utf-8"
    } else {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "非法资源路径");
    };
    let assets_dir = st.assets_root.join("assets");
    let mut target = assets_dir.clone();
    for seg in &parts {
        target.push(seg);
    }
    if let (Ok(canon_root), Ok(canon_tgt)) = (fs::canonicalize(&assets_dir), fs::canonicalize(&target)) {
        if !path_is_inside(&canon_tgt, &canon_root) {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "非法资源路径");
        }
        let Some(cached) = st.read_cached_asset(&canon_tgt) else {
            return json_err(StatusCode::NOT_FOUND, "not_found", "资源不存在");
        };
        if etag_matched(&headers, &cached.etag) {
            return resp_304(&cached.etag);
        }
        let body = if method == Method::HEAD { Body::empty() } else { Body::from(cached.data.clone()) };
        Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, mime)
            .header(header::CONTENT_LENGTH, cached.data.len())
            .header(header::ETAG, cached.etag)
            .header(header::CACHE_CONTROL, "no-cache")
            .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
            .body(body)
            .unwrap()
    } else {
        json_err(StatusCode::NOT_FOUND, "not_found", "资源不存在")
    }
}

// --------------------------------------------------------------------------
// GET: Health, Library & Core Read Endpoints
// --------------------------------------------------------------------------

pub async fn get_health(
    role_opt: Option<Extension<AuthRole>>,
    State(st): State<Arc<AppState>>,
) -> Response {
    let token_required = st.api_token.is_some() || st.review_token.is_some();
    let authenticated = matches!(
        role_opt,
        Some(Extension(AuthRole::Full)) | Some(Extension(AuthRole::ReviewReadOnly))
    );
    let is_review = matches!(role_opt, Some(Extension(AuthRole::ReviewReadOnly)));
    let (lib_name, lib_info) = if authenticated {
        let (_, _, ws) = if is_review {
            (
                false,
                false,
                json!({
                    "enabled": false,
                    "blockedByEagle": false,
                    "canWrite": false,
                    "reviewMode": true,
                }),
            )
        } else {
            st.write_state_cached()
        };
        let lib = st.lib.read().unwrap();
        let (vis_total, vis_alive, _) = lib.mcp_item_counts();
        let vis_alive_bytes: i64 = lib
            .records
            .iter()
            .filter(|m| !m.is_deleted && !lib.is_rec_mcp_hidden(m))
            .map(|m| m.size.unwrap_or(0).max(0))
            .sum();
        let vis_folders_cnt = lib.mcp_visible_flat_folders().len();
        let snap = json!({
            "name": lib.name,
            "path": if is_review { String::new() } else { lib.path.to_string_lossy().into_owned() },
            "libraryKind": lib.mode.wire_kind(),
            "itemCount": vis_total,
            "aliveCount": vis_alive,
            "aliveBytes": vis_alive_bytes,
            "foldersCount": vis_folders_cnt,
            "engine": "trove-server",
            "write": ws,
        });
        (Some(lib.name.clone()), Some(snap))
    } else {
        (None, None)
    };
    json_ok_no_store(json!({
        "ok": true,
        "engine": "trove-server",
        "version": env!("CARGO_PKG_VERSION"),
        "capabilities": [
            "tags",
            "collect_check",
            "collect_upload",
            "collect_asset",
            "collect_bookmark",
            "collect_snippet",
            "collect_palette",
            "collect_archive"
        ],
        "host": st.bind_host,
        "port": st.port,
        "fallbackUsed": false,
        "tokenRequired": token_required,
        "authenticated": authenticated,
        "libraryName": lib_name,
        "library": lib_info,
    }))
}

pub async fn get_library(
    method: Method,
    headers: HeaderMap,
    role_opt: Option<Extension<AuthRole>>,
    State(st): State<Arc<AppState>>,
) -> Response {
    let head = method == Method::HEAD;
    let is_review = matches!(role_opt, Some(Extension(AuthRole::ReviewReadOnly)));
    let (en_b, blk_b, ws) = if is_review {
        (
            false,
            false,
            json!({
                "enabled": false,
                "blockedByEagle": false,
                "eagleLibrary": Value::Null,
                "canWrite": false,
                "reviewMode": true,
            }),
        )
    } else {
        st.write_state_cached()
    };
    let en = if en_b { 1 } else { 0 };
    let blk = if blk_b { 1 } else { 0 };
    let rev_tag = if is_review { "-rev" } else { "" };
    let lib = st.lib.read().unwrap();
    let etag = format!("W/\"lib-{}-{en}-{blk}{rev_tag}\"", lib.rev);
    if etag_matched(&headers, &etag) {
        return resp_304(&etag);
    }
    let lib_key = lib.path.to_string_lossy().into_owned();
    if !is_review {
        if let Some((ref ck, crev, cen, cblk, ref cet, ref cbytes)) = *st.library_json_cache.read().unwrap() {
            if crev == lib.rev && cen == en_b && cblk == blk_b && ck == &lib_key {
                let bytes = cbytes.clone();
                let et = cet.clone();
                drop(lib);
                return resp_json_bytes(StatusCode::OK, bytes, Some(&et), "no-cache", head);
            }
        }
    }
    let (vis_total, vis_alive, vis_missing) = lib.mcp_item_counts();
    let vis_flat_folders = lib.mcp_visible_flat_folders();
    let (tags_json, vis_tag_counts) = lib.mcp_tags_summary();
    let vis_tag_lows: HashSet<String> = vis_tag_counts.keys().map(|k| k.to_lowercase()).collect();
    let vis_exts_map = lib.mcp_exts_counts();
    let mut exts: Vec<(&String, &usize)> = vis_exts_map.iter().collect();
    exts.sort_by(|a, b| b.1.cmp(a.1).then_with(|| a.0.cmp(b.0)));
    let exts_json: Vec<Value> = exts
        .into_iter()
        .map(|(k, v)| json!({"ext": k, "count": v}))
        .collect();
    let mut unfiled_cnt = 0usize;
    let mut untagged_cnt = 0usize;
    let mut star_counts: HashMap<String, usize> = HashMap::new();
    for m in &lib.records {
        if m.is_deleted || lib.is_rec_mcp_hidden(m) {
            continue;
        }
        if m.folders.is_empty() {
            unfiled_cnt += 1;
        }
        if m.tags.is_empty() {
            untagged_cnt += 1;
        }
        if let Some(st_val) = Option::<i64>::from(m.star) {
            *star_counts.entry(st_val.to_string()).or_insert(0) += 1;
        }
    }
    let sfs: Vec<Value> = lib
        .smart_folders
        .iter()
        .filter(|s| crate::state::smart_folder_is_visible(&lib, s))
        .map(|s| json!({"id": s.get("id"), "name": s.get("name")}))
        .collect();
    let vis_tag_groups: Vec<Value> = lib
        .tag_groups
        .iter()
        .cloned()
        .map(|mut g| {
            if let Some(arr) = g.get_mut("tags").and_then(|v| v.as_array_mut()) {
                arr.retain(|t| {
                    t.as_str()
                        .is_some_and(|s| vis_tag_lows.contains(&s.to_lowercase()))
                });
            }
            g
        })
        .collect();
    let vis_tag_history: Vec<String> = lib
        .tag_history
        .iter()
        .filter(|t| vis_tag_lows.contains(&t.to_lowercase()))
        .cloned()
        .collect();

    let data = json!({
        "name": lib.name,
        "path": if is_review { String::new() } else { lib.path.to_string_lossy().into_owned() },
        "libraryKind": lib.mode.wire_kind(),
        "reviewMode": is_review,
        "applicationVersion": lib.app_version,
        "compatNotes": lib.compat_notes.iter().take(5).cloned().collect::<Vec<_>>(),
        "itemCount": vis_total,
        "aliveCount": vis_alive,
        "unfiledCount": unfiled_cnt,
        "untaggedCount": untagged_cnt,
        "starCounts": star_counts,
        "folders": vis_flat_folders,
        "smartFolders": sfs,
        "tagGroups": vis_tag_groups,
        "tags": tags_json,
        "exts": exts_json,
        "tagHistory": vis_tag_history,
        "thumbWidths": crate::state::ALLOWED_WIDTHS,
        "missingCount": vis_missing,
        "write": ws,
    });
    let payload = json!({"status": "success", "data": data});
    let bytes = Bytes::from(serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec()));
    let rev = lib.rev;
    drop(lib);
    if !is_review {
        *st.library_json_cache.write().unwrap() = Some((lib_key, rev, en_b, blk_b, etag.clone(), bytes.clone()));
    }
    resp_json_bytes(StatusCode::OK, bytes, Some(&etag), "no-cache", head)
}

// --------------------------------------------------------------------------
// GET: Lightweight SSE Event Stream (`GET /api/events`)
// --------------------------------------------------------------------------

struct BroadcastSseStream {
    initial: Option<SseEvent>,
    rx: broadcast::Receiver<ServerEvent>,
    is_review: bool,
    pending: Option<Pin<Box<dyn std::future::Future<Output = (broadcast::Receiver<ServerEvent>, Result<ServerEvent, broadcast::error::RecvError>)> + Send>>>,
}

impl BroadcastSseStream {
    fn new(initial: SseEvent, rx: broadcast::Receiver<ServerEvent>, is_review: bool) -> Self {
        Self {
            initial: Some(initial),
            rx,
            is_review,
            pending: None,
        }
    }

    fn format_event_data(&self, mut ev: ServerEvent) -> SseEvent {
        if self.is_review {
            if let Some(obj) = ev.data.as_object_mut() {
                obj.remove("path");
            }
        }
        let data_s = serde_json::to_string(&ev.data).unwrap_or_else(|_| "{}".into());
        SseEvent::default().event(ev.event).data(data_s)
    }
}

impl Stream for BroadcastSseStream {
    type Item = Result<SseEvent, Infallible>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        if let Some(ev) = self.initial.take() {
            return Poll::Ready(Some(Ok(ev)));
        }
        loop {
            if self.pending.is_none() {
                match self.rx.try_recv() {
                    Ok(ev) => {
                        return Poll::Ready(Some(Ok(self.format_event_data(ev))));
                    }
                    Err(broadcast::error::TryRecvError::Lagged(skipped)) => {
                        let data_s = json!({"skipped": skipped}).to_string();
                        return Poll::Ready(Some(Ok(SseEvent::default().event("resync").data(data_s))));
                    }
                    Err(broadcast::error::TryRecvError::Closed) => return Poll::Ready(None),
                    Err(broadcast::error::TryRecvError::Empty) => {
                        let mut rx = std::mem::replace(&mut self.rx, broadcast::channel(1).1);
                        self.pending = Some(Box::pin(async move {
                            let res = rx.recv().await;
                            (rx, res)
                        }));
                    }
                }
            }
            let fut = self.pending.as_mut().unwrap();
            match fut.as_mut().poll(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready((rx, res)) => {
                    self.rx = rx;
                    self.pending = None;
                    match res {
                        Ok(ev) => {
                            return Poll::Ready(Some(Ok(self.format_event_data(ev))));
                        }
                        Err(broadcast::error::RecvError::Lagged(skipped)) => {
                            let data_s = json!({"skipped": skipped}).to_string();
                            return Poll::Ready(Some(Ok(SseEvent::default().event("resync").data(data_s))));
                        }
                        Err(broadcast::error::RecvError::Closed) => return Poll::Ready(None),
                    }
                }
            }
        }
    }
}

pub async fn get_events(
    role_opt: Option<Extension<AuthRole>>,
    State(st): State<Arc<AppState>>,
) -> Response {
    let is_review = matches!(role_opt, Some(Extension(AuthRole::ReviewReadOnly)));
    let (rev, name, kind) = {
        let lib = st.lib.read().unwrap();
        (lib.rev, lib.name.clone(), lib.mode.wire_kind())
    };
    let init_data = json!({
        "rev": rev,
        "library": name,
        "libraryKind": kind,
        "reviewMode": is_review,
    })
    .to_string();
    let initial = SseEvent::default().event("connected").data(init_data);
    let stream = BroadcastSseStream::new(initial, st.events_tx.subscribe(), is_review);
    Sse::new(stream)
        .keep_alive(KeepAlive::new().interval(Duration::from_secs(20)).text("ping"))
        .into_response()
}

fn parse_query_params_from_qs<'a>(
    qs: &'a HashMap<String, String>,
    ids: Option<&'a [String]>,
    conditions: Option<&'a Value>,
    offset: usize,
    limit: Option<usize>,
    need_bytes: bool,
) -> QueryParams<'a> {
    QueryParams {
        folder: qs_non_empty(qs, "folder"),
        tag: qs_non_empty(qs, "tag"),
        ext: qs_non_empty(qs, "ext"),
        q: qs_non_empty(qs, "q"),
        sort: qs_non_empty(qs, "sort").unwrap_or("btime_desc"),
        offset,
        limit,
        include_deleted: qs_non_empty(qs, "includeDeleted") == Some("1"),
        deleted_only: qs_non_empty(qs, "deletedOnly") == Some("1"),
        untagged: qs_non_empty(qs, "untagged") == Some("1"),
        unfiled: qs_non_empty(qs, "unfiled") == Some("1"),
        missing: qs_non_empty(qs, "missing") == Some("1"),
        ids,
        conditions,
        need_bytes,
        // Fail-closed Private Vault & NO_MCP isolation across all HTTP viewer/review queries.
        mcp_context: true,
        count_only: false,
    }
}

pub async fn get_groups() -> Response {
    json_ok_no_store(json!({"groups": group_keys_meta()}))
}

fn parse_and_merge_conditions(
    lib: &Library,
    sf_id: Option<&str>,
    raw_conds: Option<&str>,
) -> Result<(Option<Value>, Vec<String>), Response> {
    let mut merged: Vec<Value> = Vec::new();
    let mut notes: Vec<String> = Vec::new();

    if let Some(id) = sf_id.filter(|s| !s.is_empty()) {
        let Some(sf) = lib
            .smart_folders
            .iter()
            .find(|s| {
                s.get("id").and_then(|v| v.as_str()) == Some(id)
                    && crate::state::smart_folder_is_visible(lib, s)
            })
        else {
            return Err(json_err(StatusCode::NOT_FOUND, "not_found", &format!("智能文件夹不存在：{id}")));
        };
        if let Some(arr) = sf.get("conditions").and_then(|v| v.as_array()) {
            merged.extend(arr.iter().cloned());
        }
    }
    if let Some(rc) = raw_conds.map(str::trim).filter(|s| !s.is_empty()) {
        let parsed: Value = serde_json::from_str(rc).map_err(|e| {
            json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("conditions 解析失败：{e}"))
        })?;
        let arr = if parsed.is_object() {
            vec![parsed]
        } else if let Some(a) = parsed.as_array() {
            a.clone()
        } else {
            return Err(json_err(StatusCode::BAD_REQUEST, "bad_request", "conditions 必须是对象或数组"));
        };
        if !arr.is_empty() {
            let v_arr = Value::Array(arr.clone());
            if let Err(e) = validate_conditions(&v_arr) {
                return Err(json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("conditions 解析失败：{e}")));
            }
            merged.extend(arr);
        }
    }
    if merged.is_empty() {
        return Ok((None, notes));
    }
    let val = Value::Array(merged);
    for p in unsupported_properties(&val) {
        notes.push(format!("{p} 在本库里没有数据，这条条件不会命中"));
    }
    Ok((Some(val), notes))
}

pub async fn get_items(
    method: Method,
    headers: HeaderMap,
    RawQuery(raw_q): RawQuery,
    State(st): State<Arc<AppState>>,
) -> Response {
    let head = method == Method::HEAD;
    let raw_query_str = raw_q.as_deref().unwrap_or("");
    let qs = parse_query_map(Some(raw_query_str));
    let gkey = qs_non_empty(&qs, "group");
    if let Some(gk) = gkey {
        if !GROUP_KEYS.iter().any(|&(k, _, _)| k == gk) {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("不认识的分组方式：{gk}"));
        }
    }
    let offset = match qs_non_empty(&qs, "offset") {
        Some(s) => match s.parse::<i64>() {
            Ok(v) => v.max(0) as usize,
            Err(_) => return json_err(StatusCode::BAD_REQUEST, "bad_request", "offset/limit/rand/seed 必须是整数"),
        },
        None => 0,
    };
    let limit = match qs_non_empty(&qs, "limit") {
        Some(s) => match s.parse::<i64>() {
            Ok(v) => (v.max(0) as usize).min(LIMIT_MAX),
            Err(_) => return json_err(StatusCode::BAD_REQUEST, "bad_request", "offset/limit/rand/seed 必须是整数"),
        },
        None => 120usize.min(LIMIT_MAX),
    };
    let spread = match qs_non_empty(&qs, "rand") {
        Some(s) => match s.parse::<i64>() {
            Ok(v) => Some(v.clamp(0, 100) as usize),
            Err(_) => return json_err(StatusCode::BAD_REQUEST, "bad_request", "offset/limit/rand/seed 必须是整数"),
        },
        None => None,
    };
    let seed = match qs_non_empty(&qs, "seed") {
        Some(s) => match s.parse::<i64>() {
            Ok(v) => v.max(0) as u64,
            Err(_) => return json_err(StatusCode::BAD_REQUEST, "bad_request", "offset/limit/rand/seed 必须是整数"),
        },
        None => 0,
    };

    let mut qhasher = Sha1::new();
    qhasher.update(raw_query_str.as_bytes());
    let qhex = format!("{:x}", qhasher.finalize());
    let qhash = &qhex[..12];

    let lib = st.lib.read().unwrap();
    let (conds_opt, sf_notes) = match parse_and_merge_conditions(
        &lib,
        qs_non_empty(&qs, "sf"),
        qs_non_empty(&qs, "conditions"),
    ) {
        Ok(x) => x,
        Err(resp) => return resp,
    };

    let (ids_vec, ids_empty): (Option<Vec<String>>, bool) = if let Some(raw_ids) = qs.get("ids") {
        let v: Vec<String> = raw_ids
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        let em = v.is_empty();
        (Some(v), em)
    } else {
        (None, false)
    };

    if ids_empty {
        let data = if let Some(gk) = gkey {
            json!({"items": [], "total": 0, "totalBytes": 0, "sfNotes": sf_notes, "groups": [], "group": gk})
        } else {
            json!({"items": [], "total": 0, "totalBytes": 0, "sfNotes": sf_notes})
        };
        drop(lib);
        return json_ok(data, None, "no-store", head);
    }

    let qp = parse_query_params_from_qs(
        &qs,
        ids_vec.as_deref(),
        conds_opt.as_ref(),
        offset,
        Some(limit),
        true,
    );

    if let Some(gk) = gkey {
        let mut qp_all = qp.clone();
        qp_all.offset = 0;
        qp_all.limit = None;
        let (all_rows, total, total_bytes) = query_ex(&lib, &qp_all);
        let mut by_id: HashMap<&str, VecDeque<&trove_core::ItemRecord>> = HashMap::new();
        for &m in &all_rows {
            by_id.entry(m.id.as_str()).or_default().push_back(m);
        }
        let visible_folder_names: HashMap<String, String> = lib
            .folder_names
            .iter()
            .filter(|(fid, _)| lib.is_folder_mcp_visible(fid))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let buckets = group_items(&all_rows, gk, &visible_folder_names).unwrap_or_default();
        let mut flat = Vec::with_capacity(all_rows.len());
        let mut meta = Vec::with_capacity(buckets.len());
        let mut seen: HashSet<*const trove_core::ItemRecord> = HashSet::new();
        for g in buckets {
            let mut g_cnt = 0usize;
            for iid in g.ids {
                if let Some(q) = by_id.get_mut(iid.as_str()) {
                    if let Some(&front) = q.front() {
                        let ptr = front as *const _;
                        if seen.insert(ptr) {
                            q.pop_front();
                            g_cnt += 1;
                            flat.push((g.key.clone(), g.label.clone(), front));
                        }
                    }
                }
            }
            if g_cnt > 0 {
                meta.push(json!({"key": g.key, "label": g.label, "count": g_cnt}));
            }
        }
        let end = offset.saturating_add(limit).min(flat.len());
        let items: Vec<Value> = if offset < end {
            flat[offset..end]
                .iter()
                .map(|(k, l, m)| {
                    let mut v = m.brief_value();
                    if let Some(o) = v.as_object_mut() {
                        o.insert("_group".into(), json!(k));
                        o.insert("_groupLabel".into(), json!(l));
                    }
                    v
                })
                .collect()
        } else {
            Vec::new()
        };
        drop(lib);
        return json_ok(
            json!({"items": items, "total": total, "totalBytes": total_bytes, "groups": meta, "group": gk, "sfNotes": sf_notes}),
            None,
            "no-store",
            head,
        );
    }

    let etag_opt = if spread.is_none() {
        let et = format!("W/\"items-{}-{qhash}\"", lib.rev);
        if etag_matched(&headers, &et) {
            return resp_304(&et);
        }
        Some(et)
    } else {
        None
    };

    let (rows, total, total_bytes) = if let Some(sp) = spread {
        let mut qp_all = qp.clone();
        qp_all.offset = 0;
        qp_all.limit = None;
        let (all_rows, total, total_bytes) = query_ex(&lib, &qp_all);
        let shuffled = rand_window_order(&all_rows, sp, seed);
        let end = offset.saturating_add(limit).min(shuffled.len());
        let sliced = if offset < end { shuffled[offset..end].to_vec() } else { Vec::new() };
        (sliced, total, total_bytes)
    } else {
        query_ex(&lib, &qp)
    };

    // Fast path: assemble JSON bytes directly from pre-serialized ItemRecord::brief_json() slices!
    let mut buf = Vec::with_capacity(128 + rows.len() * 320);
    buf.extend_from_slice(br#"{"status":"success","data":{"items":["#);
    for (i, &m) in rows.iter().enumerate() {
        if i > 0 {
            buf.push(b',');
        }
        buf.extend_from_slice(m.brief_json().as_bytes());
    }
    buf.extend_from_slice(br#"],"total":"#);
    buf.extend_from_slice(total.to_string().as_bytes());
    buf.extend_from_slice(br#","totalBytes":"#);
    buf.extend_from_slice(total_bytes.to_string().as_bytes());
    buf.extend_from_slice(br#","sfNotes":"#);
    buf.extend_from_slice(&serde_json::to_vec(&sf_notes).unwrap_or_else(|_| b"[]".to_vec()));
    buf.extend_from_slice(b"}}");
    drop(lib);

    let cc = if etag_opt.is_some() { "no-cache" } else { "no-store" };
    resp_json_bytes(
        StatusCode::OK,
        Bytes::from(buf),
        etag_opt.as_deref(),
        cc,
        head,
    )
}

pub async fn get_export_csv(RawQuery(raw_q): RawQuery, State(st): State<Arc<AppState>>) -> Response {
    let qs = parse_query_map(raw_q.as_deref());
    let exp_limit = qs_non_empty(&qs, "limit")
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(EXPORT_LIMIT_DEFAULT)
        .clamp(1, EXPORT_LIMIT_MAX);

    let briefs: Vec<Value> = {
        let lib = st.lib.read().unwrap();
        let (conds_opt, _) = match parse_and_merge_conditions(&lib, qs_non_empty(&qs, "sf"), qs_non_empty(&qs, "conditions")) {
            Ok(x) => x,
            Err(r) => return r,
        };
        let ids_vec: Option<Vec<String>> = qs.get("ids").map(|r| {
            r.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect()
        });
        if ids_vec.as_ref().is_some_and(|v| v.is_empty()) {
            Vec::new()
        } else {
            let qp = parse_query_params_from_qs(
                &qs,
                ids_vec.as_deref(),
                conds_opt.as_ref(),
                0,
                Some(exp_limit + 1),
                false,
            );
            let (rows, _) = lib.query(&qp);
            if rows.len() > exp_limit {
                return json_err(
                    StatusCode::BAD_REQUEST,
                    "bad_request",
                    &format!("导出超过上限 {exp_limit} 行；请收窄筛选或加 ?limit="),
                );
            }
            rows.into_iter().map(|m| m.brief_value()).collect()
        }
    };

    let cols = [
        "id", "name", "ext", "width", "height", "size", "star", "tags", "folders", "url",
        "annotation", "btime", "mtime", "isDeleted", "path", "dir",
    ];
    let mut lines = Vec::with_capacity(briefs.len() + 1);
    lines.push(format!("\u{FEFF}{}", cols.join(",")));
    for b in &briefs {
        let mut cells = Vec::with_capacity(cols.len());
        for c in cols {
            let mut s = match b.get(c) {
                Some(Value::Array(arr)) => arr
                    .iter()
                    .filter_map(|v| v.as_str())
                    .collect::<Vec<_>>()
                    .join(";"),
                Some(Value::Number(n)) if (c == "btime" || c == "mtime") => {
                    if let Some(ms) = n.as_i64().filter(|&x| x > 0) {
                        Local
                            .timestamp_millis_opt(ms)
                            .single()
                            .map(|dt| dt.format("%Y-%m-%d %H:%M:%S").to_string())
                            .unwrap_or_else(|| n.to_string())
                    } else {
                        n.to_string()
                    }
                }
                Some(Value::Null) | None => String::new(),
                Some(Value::String(st)) => st.clone(),
                Some(v) => v.to_string(),
            };
            if s.starts_with(['=', '+', '-', '@', '\t', '\r']) {
                s.insert(0, '\'');
            }
            if s.contains(['"', ',', '\r', '\n']) {
                s = format!("\"{}\"", s.replace('"', "\"\""));
            }
            cells.push(s);
        }
        lines.push(cells.join(","));
    }
    let body = Bytes::from(format!("{}\r\n", lines.join("\r\n")));
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/csv; charset=utf-8")
        .header(header::CONTENT_DISPOSITION, "attachment; filename=\"eagle-export.csv\"")
        .header(header::CONTENT_LENGTH, body.len())
        .body(Body::from(body))
        .unwrap()
}

pub async fn get_item(AxumPath(id): AxumPath<String>, State(st): State<Arc<AppState>>) -> Response {
    let lib = st.lib.read().unwrap();
    let Some(&idx) = lib.id_to_idx.get(&id) else {
        return json_err(StatusCode::NOT_FOUND, "not_found", "条目不存在");
    };
    let rec = &lib.records[idx];
    // Fail-closed Private Vault & NO_MCP isolation: zero existence oracle.
    if lib.is_rec_mcp_hidden(rec) {
        return json_err(StatusCode::NOT_FOUND, "not_found", "条目不存在");
    }
    let mut out = if lib.mode == LibraryMode::EagleLegacy {
        load_item_raw(&lib.path, &id).unwrap_or_else(|| rec.brief_value())
    } else {
        rec.to_raw_meta_value()
    };
    let has_thumb = rec.thumb.is_some();
    let has_orig = rec.original.is_some();
    let rel_dir = rec
        .dir_path()
        .and_then(|d| d.strip_prefix(&lib.path).ok())
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    drop(lib);
    if let Some(obj) = out.as_object_mut() {
        obj.insert("_hasThumb".into(), json!(has_thumb));
        obj.insert("_hasOriginal".into(), json!(has_orig));
        obj.insert("_dir".into(), json!(rel_dir));
    }
    json_ok_no_store(out)
}

pub async fn get_stats(State(st): State<Arc<AppState>>) -> Response {
    let mut data = {
        let lib = st.lib.read().unwrap();
        serde_json::to_value(lib.mcp_summary_stats()).unwrap()
    };
    if let Some(obj) = data.as_object_mut() {
        obj.insert("atlas".into(), Value::Null);
        obj.insert(
            "thumbCache".into(),
            json!({
                "dir": st.thumb_cache_dir.to_string_lossy(),
                "generate": st.generate_thumbs,
                "hits": 0,
                "generated": 0,
                "failed": 0,
            }),
        );
    }
    json_ok_no_store(data)
}

async fn serve_media_by_id(
    method: Method,
    headers: &HeaderMap,
    id: &str,
    st: &AppState,
    prefer_thumb: bool,
) -> Response {
    if !valid_id(id) {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "非法 ID");
    }
    {
        let lib = st.lib.read().unwrap();
        if let Some(&idx) = lib.id_to_idx.get(id) {
            if lib.is_rec_mcp_hidden(&lib.records[idx]) {
                return json_err(StatusCode::NOT_FOUND, "not_found", "条目不存在");
            }
        }
    }
    let entry = st.media_map.read().unwrap().get(id).cloned();
    let Some(me) = entry else {
        return json_err(StatusCode::NOT_FOUND, "not_found", "条目不存在");
    };
    let target = if prefer_thumb {
        me.thumb.or(me.original)
    } else {
        me.original
    };
    let Some(target) = target else {
        return json_err(StatusCode::NOT_FOUND, "not_found", "无该文件");
    };
    serve_file_response(
        method,
        headers,
        &target,
        prefer_thumb.then_some(IMMUTABLE_CACHE),
    )
    .await
}

pub async fn get_media_thumb(
    method: Method,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
    RawQuery(_raw_q): RawQuery,
    State(st): State<Arc<AppState>>,
) -> Response {
    serve_media_by_id(method, &headers, &id, &st, true).await
}

pub async fn get_media_file(
    method: Method,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
    State(st): State<Arc<AppState>>,
) -> Response {
    serve_media_by_id(method, &headers, &id, &st, false).await
}

const FILE_STREAM_CHUNK_BYTES: usize = 64 * 1024;

/// Constant-memory (<= 64 KiB) async range stream for large media files (4K video / RAW).
struct FileRangeStream {
    file: tokio::fs::File,
    remaining: u64,
    buf: Vec<u8>,
}

impl FileRangeStream {
    fn new(file: tokio::fs::File, remaining: u64) -> Self {
        let cap = (remaining as usize).min(FILE_STREAM_CHUNK_BYTES);
        Self {
            file,
            remaining,
            buf: vec![0u8; cap],
        }
    }
}

impl Stream for FileRangeStream {
    type Item = Result<Bytes, std::io::Error>;

    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let this = self.get_mut();
        if this.remaining == 0 {
            return Poll::Ready(None);
        }
        let want = (this.remaining as usize).min(this.buf.len());
        let mut read_buf = ReadBuf::new(&mut this.buf[..want]);
        match Pin::new(&mut this.file).poll_read(cx, &mut read_buf) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(Err(e)) => {
                this.remaining = 0;
                Poll::Ready(Some(Err(e)))
            }
            Poll::Ready(Ok(())) => {
                let n = read_buf.filled().len();
                if n == 0 {
                    this.remaining = 0;
                    Poll::Ready(None)
                } else {
                    this.remaining -= n as u64;
                    Poll::Ready(Some(Ok(Bytes::copy_from_slice(read_buf.filled()))))
                }
            }
        }
    }
}

/// Returns `true` for active web MIME types / extensions that could execute scripts
/// if rendered inline on the same origin as `/api/*`.
fn is_active_web_asset(mime: &str, path: &Path) -> bool {
    let base = mime
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if matches!(
        base.as_str(),
        "text/html"
            | "image/svg+xml"
            | "application/xhtml+xml"
            | "application/xml"
            | "text/xml"
            | "text/javascript"
            | "application/javascript"
            | "application/x-javascript"
            | "text/ecmascript"
            | "application/ecmascript"
            | "application/x-shockwave-flash"
            | "text/xsl"
            | "application/xslt+xml"
            | "multipart/related"
            | "message/rfc822"
    ) {
        return true;
    }
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    matches!(
        ext.as_str(),
        "html" | "htm" | "xhtml" | "svg" | "svgz" | "xml" | "js" | "mjs" | "mhtml" | "mht" | "swf"
    )
}

fn range_not_satisfiable(size: u64) -> Response {
    Response::builder()
        .status(StatusCode::RANGE_NOT_SATISFIABLE)
        .header(header::CONTENT_RANGE, format!("bytes */{size}"))
        .header(header::CONTENT_LENGTH, 0)
        .body(Body::empty())
        .unwrap()
}

async fn serve_file_response(
    method: Method,
    headers: &HeaderMap,
    path: &Path,
    cache_control: Option<&str>,
) -> Response {
    let head_only = method == Method::HEAD;
    let mut f = match tokio::fs::File::open(path).await {
        Ok(f) => f,
        Err(e) => return json_err(StatusCode::NOT_FOUND, "not_found", &format!("文件不可读：{e}")),
    };
    let size = f.metadata().await.map(|m| m.len()).unwrap_or(0);
    let mut head_buf = [0u8; 16];
    let n = f.read(&mut head_buf).await.unwrap_or(0);
    let mime = sniff_mime(&head_buf[..n], guess_mime_from_path(path));

    let mut start = 0u64;
    let mut end = size.saturating_sub(1);
    let mut code = 200u16;

    if let Some(rng) = headers.get(header::RANGE).and_then(|v| v.to_str().ok()) {
        if let Some(spec) = rng.strip_prefix("bytes=") {
            let first = spec.split(',').next().unwrap_or("").trim();
            if let Some((a_s, b_s)) = first.split_once('-') {
                if a_s.is_empty() {
                    match b_s.parse::<u64>() {
                        Ok(suf) if suf > 0 && size > 0 => {
                            start = size.saturating_sub(suf);
                            end = size - 1;
                            code = 206;
                        }
                        Ok(_) => {
                            // `Range: bytes=-0` or empty file (`size == 0`) is unsatisfiable per RFC 9110.
                            return range_not_satisfiable(size);
                        }
                        Err(_) => {}
                    }
                } else if let Ok(st_v) = a_s.parse::<u64>() {
                    start = st_v;
                    end = if b_s.is_empty() {
                        size.saturating_sub(1)
                    } else {
                        match b_s.parse::<u64>() {
                            Ok(ev) => ev.min(size.saturating_sub(1)),
                            Err(_) => return range_not_satisfiable(size),
                        }
                    };
                    if size == 0 || start >= size || start > end {
                        return range_not_satisfiable(size);
                    }
                    code = 206;
                }
            }
        }
    }

    let length = if code == 200 && size == 0 {
        0
    } else {
        debug_assert!(start <= end && end < size);
        if start > end || end >= size {
            return range_not_satisfiable(size);
        }
        end - start + 1
    };
    let body = if head_only || length == 0 {
        Body::empty()
    } else {
        if let Err(e) = f.seek(SeekFrom::Start(start)).await {
            return json_err(StatusCode::INTERNAL_SERVER_ERROR, "server_error", &e.to_string());
        }
        Body::from_stream(FileRangeStream::new(f, length))
    };

    let status = StatusCode::from_u16(code).unwrap_or(StatusCode::OK);
    let mut b = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, mime)
        .header(header::CONTENT_LENGTH, length)
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(header::CACHE_CONTROL, cache_control.unwrap_or("public, max-age=3600"));
    if is_active_web_asset(mime, path) {
        b = b
            .header(header::CONTENT_SECURITY_POLICY, "sandbox; default-src 'none'")
            .header(header::CONTENT_DISPOSITION, "attachment");
    }
    if code == 206 {
        b = b.header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{size}"));
    }
    b.body(body).unwrap()
}

pub async fn get_folders(State(st): State<Arc<AppState>>) -> Response {
    let lib = st.lib.read().unwrap();
    let data = json!({
        "flat": lib.mcp_visible_flat_folders(),
        "tree": lib.mcp_visible_folders_tree(),
    });
    drop(lib);
    json_ok_no_store(data)
}

pub async fn get_smartfolders(State(st): State<Arc<AppState>>) -> Response {
    let lib = st.lib.read().unwrap();
    let sfs: Vec<Value> = lib
        .smart_folders
        .iter()
        .filter(|s| crate::state::smart_folder_is_visible(&lib, s))
        .map(|s| json!({
            "id": s.get("id"),
            "name": s.get("name"),
            "icon": s.get("icon").and_then(|v| v.as_str()).unwrap_or(""),
            "iconColor": s.get("iconColor").and_then(|v| v.as_str()).unwrap_or(""),
            "conditions": s.get("conditions").cloned().unwrap_or_else(|| json!([])),
        }))
        .collect();
    drop(lib);
    json_ok_no_store(json!({"smartFolders": sfs}))
}

pub async fn get_condition_fields() -> Response {
    json_ok_no_store(
        json!({
            "fields": fields_meta(),
            "maxConditions": trove_conditions::MAX_CONDITIONS,
            "maxRules": trove_conditions::MAX_RULES,
            "aliases": {"ext": "type"},
        })
    )
}

pub async fn get_duplicates(RawQuery(raw_q): RawQuery, State(st): State<Arc<AppState>>) -> Response {
    let qs = parse_query_map(raw_q.as_deref());
    let mode = qs_non_empty(&qs, "mode")
        .unwrap_or("exact")
        .trim()
        .to_ascii_lowercase();
    let min_size = qs_non_empty(&qs, "minSize")
        .or_else(|| qs_non_empty(&qs, "min_size"))
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(1024);

    if mode == "similar" {
        let threshold = match qs_non_empty(&qs, "threshold") {
            Some(raw) => match raw.parse::<u32>() {
                Ok(v) if v <= PHASH_MAX_THRESHOLD => v,
                _ => {
                    return json_err(
                        StatusCode::BAD_REQUEST,
                        "bad_request",
                        &format!("threshold 必须是 0..={} 的整数", PHASH_MAX_THRESHOLD),
                    );
                }
            },
            None => PHASH_DEFAULT_THRESHOLD,
        };
        return run_blocking(move || {
            let lib = st.lib.read().unwrap();
            let rep = serde_json::to_value(find_similar_duplicates_ex(
                &lib,
                threshold,
                min_size,
                Some(&st.state_dir),
                true,
            ))
            .unwrap();
            drop(lib);
            json_ok_no_store(rep)
        })
        .await;
    }

    if mode != "exact" {
        return json_err(
            StatusCode::BAD_REQUEST,
            "bad_request",
            &format!("mode 仅支持 exact / similar（收到 {mode:?}）"),
        );
    }

    run_blocking(move || {
        let lib = st.lib.read().unwrap();
        let mut rep = serde_json::to_value(find_duplicates_ex(&lib, min_size, None, true)).unwrap();
        drop(lib);
        if let Some(o) = rep.as_object_mut() {
            o.insert("mode".into(), json!("exact"));
        }
        json_ok_no_store(rep)
    })
    .await
}

pub async fn get_trash(State(st): State<Arc<AppState>>) -> Response {
    let items = {
        let rlib = st.lib.read().unwrap();
        let mut rows = if rlib.mode != LibraryMode::EagleLegacy {
            store_ops::list_trash_managed(&rlib.path, Some(&*rlib))
        } else {
            list_trash(&rlib.path)
        };
        rows.retain(|r| {
            r.get("id")
                .and_then(|v| v.as_str())
                .is_some_and(|id| {
                    rlib.id_to_idx
                        .get(id)
                        .is_some_and(|&idx| !rlib.is_rec_mcp_hidden(&rlib.records[idx]))
                })
        });
        rows
    };
    json_ok_no_store(json!({"items": items}))
}

pub async fn get_savedfilters(State(st): State<Arc<AppState>>) -> Response {
    let items = {
        let rlib = st.lib.read().unwrap();
        if rlib.mode != LibraryMode::EagleLegacy {
            rlib.saved_filters.clone()
        } else {
            list_saved_filters(&rlib.path)
        }
    };
    json_ok_no_store(json!({"items": items}))
}

pub async fn get_tags(State(st): State<Arc<AppState>>) -> Response {
    let (tags, _) = st.lib.read().unwrap().mcp_tags_summary();
    json_ok_no_store(json!({"tags": tags}))
}

pub async fn get_missing(State(st): State<Arc<AppState>>) -> Response {
    let lib = st.lib.read().unwrap();
    let mut idxs: Vec<usize> = lib
        .missing_ids
        .iter()
        .filter_map(|id| lib.id_to_idx.get(id).copied())
        .collect();
    idxs.sort_unstable();
    let mut items = Vec::with_capacity(idxs.len());
    let mut alive = 0usize;
    for idx in idxs {
        let rec = &lib.records[idx];
        if lib.is_rec_mcp_hidden(rec) || !rec.is_missing() {
            continue;
        }
        if !rec.is_deleted {
            alive += 1;
        }
        let mut b = rec.brief_value();
        if let Some(o) = b.as_object_mut() {
            let exp = rec.dir.join(format!("{}.{}", rec.name, rec.ext));
            o.insert("expectPath".into(), json!(exp.to_string_lossy()));
        }
        items.push(b);
    }
    drop(lib);
    json_ok_no_store(json!({"total": items.len(), "alive": alive, "items": items}))
}

pub async fn get_libraries(State(st): State<Arc<AppState>>) -> Response {
    let (path, name) = {
        let lib = st.lib.read().unwrap();
        (lib.path.clone(), lib.name.clone())
    };
    let hint = path.parent().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
    json_ok_no_store(
        json!({
            "current": {"path": path.to_string_lossy(), "name": name},
            "hint": hint,
            "recent": st.load_recent(),
        })
    )
}

pub async fn get_fs(RawQuery(raw_q): RawQuery, State(st): State<Arc<AppState>>) -> Response {
    let qs = parse_query_map(raw_q.as_deref());
    let lib_path = st.lib.read().unwrap().path.clone();
    let target_str = qs_non_empty(&qs, "path")
        .map(str::to_string)
        .unwrap_or_else(|| lib_path.parent().unwrap_or(&lib_path).to_string_lossy().into_owned());
    let target = PathBuf::from(&target_str);
    if !target.is_absolute() {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("需要绝对路径：{target_str}"));
    }
    if !fs_dir_allowed(&lib_path, &target) {
        return json_err(
            StatusCode::FORBIDDEN,
            "outside_browse_root",
            "只能浏览当前库目录，或确实含 Eagle 库的目录",
        );
    }
    if !target.is_dir() {
        return json_err(StatusCode::NOT_FOUND, "not_found", &format!("目录不存在：{target_str}"));
    }
    let mut dirs = Vec::new();
    let mut libs = Vec::new();
    let Ok(rd) = fs::read_dir(&target) else {
        return json_err(StatusCode::FORBIDDEN, "permission_denied", "无权限读取该目录");
    };
    let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
    entries.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
    for p in entries {
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("").to_string();
        if name.starts_with('.') || !p.is_dir() {
            continue;
        }
        let lower = name.to_lowercase();
        if (lower.ends_with(".library") || lower.ends_with(".trovelib"))
            && looks_like_library_in(&p, &st.state_dir)
        {
            libs.push(json!({"name": name, "path": p.to_string_lossy()}));
        } else {
            dirs.push(json!({"name": name, "path": p.to_string_lossy()}));
        }
    }
    let parent = target.parent().map(|p| p.to_string_lossy().into_owned());
    json_ok_no_store(
        json!({"path": target.to_string_lossy(), "parent": parent, "dirs": dirs, "libraries": libs})
    )
}

pub async fn get_cache(State(st): State<Arc<AppState>>) -> Response {
    json_ok_no_store(
        json!({
            "dir": st.thumb_cache_dir.to_string_lossy(),
            "files": 0,
            "bytes": 0,
            "generate": st.generate_thumbs,
            "maxBytes": 0,
            "over": false,
            "face": {"cached": 0, "bytes": 0},
        })
    )
}

pub async fn get_capabilities() -> Response {
    let acts = list_actions();
    json_ok_no_store(
        json!({
            "routes": [],
            "count": 72,
            "counts": {"routes": 72, "actions": acts.len()},
            "byMethod": {"GET": 36, "POST": 36},
            "engine": "trove-server-rust",
            "features": ["sse", "token_auth", "review_share", "inplace_custom_state_dir"],
        })
    )
}

pub async fn get_actions() -> Response {
    json_ok_no_store(json!({"actions": list_actions()}))
}

pub async fn get_journal(State(st): State<Arc<AppState>>) -> Response {
    run_blocking(move || {
        let lib_path = st.lib.read().unwrap().path.clone();
        let want_lib = norm_path_str(&lib_path);
        let jdir = &st.journal_dir;
        let mut rows = Vec::new();
        let mut mine_count = 0usize;
        if jdir.is_dir() {
            let mut entries = Vec::new();
            if let Ok(rd) = fs::read_dir(jdir) {
                for e in rd.flatten() {
                    let p = e.path();
                    if p.extension().and_then(|s| s.to_str()) == Some("json") {
                        let md = e.metadata().ok();
                        let size = md.as_ref().map(|m| m.len()).unwrap_or(0);
                        let mtime = md
                            .and_then(|m| m.modified().ok())
                            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                            .map(|d| d.as_secs_f64())
                            .unwrap_or(0.0);
                        entries.push((mtime, size, p));
                    }
                }
            }
            entries.sort_by(|a, b| b.0.total_cmp(&a.0));
            for (mt, sz, p) in entries {
                let mut info = json!({
                    "path": p.to_string_lossy(),
                    "name": p.file_name().unwrap_or_default().to_string_lossy(),
                    "size": sz,
                    "mtime": (mt * 1000.0).round() / 1000.0,
                    "state": Value::Null,
                    "op": Value::Null,
                    "library": Value::Null,
                    "consumed": false,
                    "mine": false,
                    "error": Value::Null,
                });
                if let Ok(raw) = fs::read_to_string(&p) {
                    if let Ok(d) = serde_json::from_str::<Value>(&raw) {
                        info["state"] = d.get("state").cloned().unwrap_or(Value::Null);
                        info["op"] = d.get("op").cloned().unwrap_or(Value::Null);
                        info["library"] = d.get("library").cloned().unwrap_or(Value::Null);
                        info["consumed"] = json!(d.get("consumed").and_then(|v| v.as_bool()).unwrap_or(false));
                        let jlib = d.get("library").and_then(|v| v.as_str()).filter(|s| !s.is_empty());
                        let is_mine = match jlib {
                            Some(s) => norm_path_str(Path::new(s)) == want_lib,
                            None => true,
                        };
                        info["mine"] = json!(is_mine);
                        if is_mine {
                            mine_count += 1;
                        }
                    }
                }
                rows.push(info);
            }
        }
        json_ok_no_store(
            json!({
                "journalDir": st.journal_dir.to_string_lossy(),
                "library": lib_path.to_string_lossy(),
                "count": rows.len(),
                "mine": mine_count,
                "journals": rows,
            })
    )
    })
    .await
}

// --------------------------------------------------------------------------
// Graceful Optional AI / Sidecar Stubs
// --------------------------------------------------------------------------

pub async fn get_semantic_status() -> Response {
    json_ok_no_store(
        json!({
            "available": false,
            "reason": "no_cache",
            "message": "Rust HTTP 服务未挂载 Python ONNX 语义旁路",
            "backend": Value::Null,
            "count": 0,
            "cacheDir": "",
            "modelsDir": "",
            "dim": 0,
            "items": {"total": 0, "indexed": 0, "missing": 0, "stale": 0},
            "building": false,
            "progress": {"building": false, "phase": "idle"},
        })
    )
}

pub async fn get_face_status() -> Response {
    json_ok_no_store(
        json!({"available": false, "scanning": false, "people": 0, "faces": 0})
    )
}

pub async fn get_face_people() -> Response {
    json_ok_no_store(json!({"people": [], "available": false}))
}

pub async fn get_face_item(AxumPath(id): AxumPath<String>) -> Response {
    json_ok_no_store(json!({"id": id, "faces": []}))
}

pub async fn get_face_setup_status() -> Response {
    json_ok_no_store(json!({"ready": false, "models": [], "runtime": false}))
}

pub async fn get_snapshot_list() -> Response {
    json_ok_no_store(json!({"snapshots": [], "status": {"count": 0, "bytes": 0}}))
}

fn watch_status_json_for(st: &AppState) -> Value {
    let g = st.watch_engine.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(ref eng) = *g {
        let wst = eng.status();
        let dirs: Vec<String> = wst.config.rules.iter().map(|r| r.dir.clone()).collect();
        let mut v = watch_status_value(&wst);
        if let Some(obj) = v.as_object_mut() {
            obj.insert("dirs".into(), json!(dirs));
            obj.insert("interval".into(), json!(30));
        }
        v
    } else {
        json!({"enabled": false, "dirs": [], "interval": 30, "rules": []})
    }
}

pub async fn get_watch_status(State(st): State<Arc<AppState>>) -> Response {
    json_ok_no_store(watch_status_json_for(&st))
}

pub async fn post_watch_dirs(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let b = match parse_json_body(&body) {
        Ok(v) => v,
        Err(r) => return r,
    };
    let d = b
        .get("dir")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if d.is_empty() {
        return json_err(StatusCode::BAD_REQUEST, "bad_dir", "目录不能为空");
    }
    let p = PathBuf::from(&d);
    if !p.is_absolute() {
        return json_err(
            StatusCode::BAD_REQUEST,
            "bad_dir",
            &format!("需要绝对路径：{d}"),
        );
    }
    let remove = b.get("remove").and_then(|v| v.as_bool()).unwrap_or(false);
    run_blocking(move || {
        let lib_path = st.lib.read().unwrap().path.clone();
        let mut wg = st.watch_engine.lock().unwrap_or_else(|e| e.into_inner());
        let Some(ref mut eng) = *wg else {
            return json_err(StatusCode::SERVICE_UNAVAILABLE, "watch_unavailable", "监视引擎未初始化");
        };
        let mut cfg = eng.config().clone();
        if remove {
            let want_norm = norm_path_str(&p);
            cfg.rules
                .retain(|r| r.dir != d && norm_path_str(Path::new(&r.dir)) != want_norm);
        } else {
            let canon = match validate_watch_dir(&d, Some(&lib_path)) {
                Ok(c) => c,
                Err(msg) => return json_err(StatusCode::BAD_REQUEST, "bad_dir", &msg),
            };
            let canon_str = canon.to_string_lossy().into_owned();
            let want_norm = norm_path_str(&canon);
            let cur_lib_id = trove_core::platform::stable_library_key_in(&st.state_dir, &lib_path);
            let exists = cfg.rules.iter().any(|r| {
                r.matches_library_id(Some(&cur_lib_id))
                    && norm_path_str(Path::new(&r.dir)) == want_norm
            });
            if !exists {
                cfg.rules.push(WatchRule {
                    id: format!("srv-{}", cfg.rules.len() + 1),
                    dir: canon_str,
                    enabled: true,
                    mode: WatchMode::Copy,
                    folder_id: None,
                    preserve_subdirs: false,
                    auto_tags: Vec::new(),
                    import_existing: false,
                    library_id: Some(cur_lib_id),
                });
            }
        }
        match eng.configure(cfg) {
            Ok(_) => {
                drop(wg);
                json_ok_no_store(watch_status_json_for(&st))
            }
            Err(e) => json_err(StatusCode::BAD_REQUEST, "bad_dir", &e),
        }
    })
    .await
}

pub async fn post_watch_toggle(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let b = match parse_json_body(&body) {
        Ok(v) => v,
        Err(r) => return r,
    };
    let Some(val) = b.get("enabled") else {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "缺少 enabled");
    };
    let enabled = match val {
        Value::Bool(flag) => *flag,
        Value::String(s) => matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        ),
        Value::Number(n) => n.as_i64().unwrap_or(0) != 0,
        _ => false,
    };
    run_blocking(move || {
        let mut wg = st.watch_engine.lock().unwrap_or_else(|e| e.into_inner());
        let Some(ref mut eng) = *wg else {
            return json_err(StatusCode::SERVICE_UNAVAILABLE, "watch_unavailable", "监视引擎未初始化");
        };
        let mut cfg = eng.config().clone();
        cfg.enabled = enabled;
        match eng.configure(cfg) {
            Ok(_) => {
                drop(wg);
                json_ok_no_store(watch_status_json_for(&st))
            }
            Err(e) => json_err(StatusCode::BAD_REQUEST, "bad_request", &e),
        }
    })
    .await
}

pub async fn post_collect(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let req: CollectRequest = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(e) => {
            return json_err(
                StatusCode::BAD_REQUEST,
                "bad_request",
                &format!("JSON 解析失败：{e}"),
            )
        }
    };
    if req.items.is_empty() {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "items 必须是非空数组");
    }
    if req.items.len() > COLLECT_MAX_ITEMS {
        return json_err(
            StatusCode::BAD_REQUEST,
            "bad_request",
            &format!("items 一次最多 {COLLECT_MAX_ITEMS} 条"),
        );
    }
    run_blocking(move || {
        let rules_file = st.state_dir.join("collect-rules.json");
        let existing_urls = st.active_collected_urls();
        let mut refresh_error = None;
        let res = collect_with_importer(
            &st.state_dir,
            &req,
            Some(&rules_file),
            Some(&existing_urls),
            None,
            |paths, folder_id, tags, overrides| {
                let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
                let lib_path = st.lib.read().unwrap().path.clone();
                let imp = {
                    let rlib = st.lib.read().unwrap();
                    import_files_with_lib(
                        &lib_path,
                        Some(&*rlib),
                        paths,
                        folder_id,
                        Some(tags),
                        Some(&st.journal_dir),
                        false,
                        false,
                        true,
                        Some(overrides),
                    )
                }?;
                let ids: Vec<String> = imp
                    .get("ids")
                    .and_then(|v| v.as_array())
                    .map(|a| {
                        a.iter()
                            .filter_map(|x| x.as_str().map(str::to_string))
                            .collect()
                    })
                    .unwrap_or_default();
                if !ids.is_empty() {
                    match st.refresh_items(&ids) {
                        Ok(()) => st.emit_event("items_updated", json!({"op": "collect", "ids": ids})),
                        Err(e) => refresh_error = Some(e),
                    }
                }
                Ok(imp)
            },
        );
        match res {
            Ok(out) => {
                st.record_collected_urls(&out.url_to_id);
                if let Some(e) = refresh_error {
                    return committed_refresh_error(e);
                }
                json_ok_no_store(serde_json::to_value(&out).unwrap_or_else(|_| json!({})))
            }
            Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, "collect_failed", &e),
        }
    })
    .await
}

fn write_server_cover_bytes(
    mode: LibraryMode,
    lib_path: &Path,
    catalog_path: Option<&Path>,
    asset_id: &str,
    cover_bytes: &[u8],
    cover_ext: &str,
) -> Result<String, Response> {
    let fname = format!("{asset_id}_cover.{cover_ext}");
    if mode == LibraryMode::InPlace {
        let Some(att_dir) = catalog_path.and_then(|p| p.parent()).map(|p| p.join("attachments")) else {
            return Err(json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                "无法定位原位库外 attachments 目录",
            ));
        };
        if let Err(e) = fs::create_dir_all(&att_dir) {
            return Err(json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                &format!("创建库外 attachments 目录失败：{e}"),
            ));
        }
        let dst = att_dir.join(&fname);
        if let Err(e) = fs::write(&dst, cover_bytes) {
            return Err(json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                &format!("写入库外封面失败：{e}"),
            ));
        }
        Ok(format!("{}{fname}", trove_store::STATE_ATTACHMENTS_PREFIX))
    } else {
        let att_dir = lib_path.join("attachments");
        if let Err(e) = fs::create_dir_all(&att_dir) {
            return Err(json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                &format!("创建 attachments 目录失败：{e}"),
            ));
        }
        let dst = att_dir.join(&fname);
        if let Err(e) = fs::write(&dst, cover_bytes) {
            return Err(json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                &format!("写入封面失败：{e}"),
            ));
        }
        Ok(format!("attachments/{fname}"))
    }
}

fn server_hex_colors_to_palettes(colors: &[String]) -> (Option<i64>, Option<String>) {
    if colors.is_empty() {
        return (None, None);
    }
    let mut rgbs: Vec<[u8; 3]> = Vec::with_capacity(colors.len());
    for c in colors {
        let hex = c.trim().trim_start_matches('#');
        if hex.len() == 6 {
            if let (Ok(r), Ok(g), Ok(b)) = (
                u8::from_str_radix(&hex[0..2], 16),
                u8::from_str_radix(&hex[2..4], 16),
                u8::from_str_radix(&hex[4..6], 16),
            ) {
                rgbs.push([r, g, b]);
            }
        }
    }
    if rgbs.is_empty() {
        return (None, None);
    }
    let dom = ((rgbs[0][0] as i64) << 16) | ((rgbs[0][1] as i64) << 8) | (rgbs[0][2] as i64);
    let ratio = ((100.0 / rgbs.len() as f64) * 10.0).round() / 10.0;
    let arr: Vec<Value> = rgbs
        .iter()
        .map(|rgb| json!({"color": [rgb[0], rgb[1], rgb[2]], "ratio": ratio}))
        .collect();
    (Some(dom), serde_json::to_string(&arr).ok())
}

fn http_status_from_u16(code: u16) -> StatusCode {
    StatusCode::from_u16(code).unwrap_or(StatusCode::BAD_REQUEST)
}

pub async fn post_collect_check(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    let mut req: CollectCheckRequest = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(e) => {
            return json_err(
                StatusCode::BAD_REQUEST,
                "bad_request",
                &format!("JSON 解析失败：{e}"),
            );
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
    run_blocking(move || {
        st.ensure_collected_urls_loaded();
        let l = st.lib.read().unwrap();
        let mut url_map: HashMap<String, (String, String)> = HashMap::new();
        {
            let g = st.collected_urls.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(lib_map) = g.get(&l.path) {
                for (u, iid) in lib_map {
                    if let Some(&idx) = l.id_to_idx.get(iid) {
                        let rec = &l.records[idx];
                        if !rec.is_deleted && !l.is_item_in_vault(rec) {
                            url_map.insert(u.clone(), (rec.id.clone(), rec.name.clone()));
                        }
                    }
                }
            }
        }
        if !req.urls.is_empty() {
            let want: HashSet<&str> = req.urls.iter().map(|s| s.trim()).collect();
            for rec in &l.records {
                if !rec.is_deleted && !rec.url.is_empty() && !l.is_item_in_vault(rec) {
                    let u = rec.url.trim();
                    if want.contains(u) {
                        url_map
                            .entry(u.to_string())
                            .or_insert_with(|| (rec.id.clone(), rec.name.clone()));
                    }
                }
            }
        }

        let mut matches: Vec<Value> = Vec::new();
        let mut existing_urls: Vec<String> = Vec::new();
        let mut existing_sha256s: Vec<String> = Vec::new();

        for raw_u in &req.urls {
            let u = raw_u.trim();
            if u.is_empty() {
                continue;
            }
            if let Some((iid, name)) = url_map.get(u) {
                existing_urls.push(u.to_string());
                matches.push(json!({
                    "url": u,
                    "exists": true,
                    "itemId": iid,
                    "name": name,
                }));
            }
        }

        if !req.sha256s.is_empty() {
            if let Some(ref mtx) = l.store {
                let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                for raw_h in &req.sha256s {
                    let h = raw_h.trim().to_ascii_lowercase();
                    if h.len() != 64 || !h.bytes().all(|b| b.is_ascii_hexdigit()) {
                        continue;
                    }
                    let mut digest = [0u8; 32];
                    for (i, chunk) in h.as_bytes().chunks_exact(2).enumerate() {
                        if let Ok(s) = std::str::from_utf8(chunk) {
                            if let Ok(byte) = u8::from_str_radix(s, 16) {
                                digest[i] = byte;
                            }
                        }
                    }
                    if let Ok(Some((iid, name))) = store.find_asset_id_by_sha256(&digest) {
                        let is_vault = l
                            .id_to_idx
                            .get(&iid)
                            .and_then(|&idx| l.records.get(idx))
                            .is_some_and(|rec| l.is_item_in_vault(rec));
                        if !is_vault {
                            existing_sha256s.push(h.clone());
                            matches.push(json!({
                                "sha256": h,
                                "exists": true,
                                "itemId": iid,
                                "name": name,
                            }));
                        }
                    }
                }
            }
        }

        json_ok_no_store(json!({
            "matches": matches,
            "existingUrls": existing_urls,
            "existingSha256s": existing_sha256s,
        }))
    })
    .await
}

pub async fn post_collect_upload(
    headers: HeaderMap,
    State(st): State<Arc<AppState>>,
    body: Bytes,
) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let mut hdr_map: HashMap<String, String> = HashMap::new();
    for (k, v) in headers.iter() {
        if let Ok(vs) = v.to_str() {
            hdr_map.insert(k.as_str().to_ascii_lowercase(), vs.trim().to_string());
        }
    }
    let req = match parse_collect_upload_request(&hdr_map, &body) {
        Ok(r) => r,
        Err((code, err_code, msg)) => return json_err(http_status_from_u16(code), err_code, &msg),
    };
    run_blocking(move || {
        let target_fid = req
            .folder_id
            .as_deref()
            .or_else(|| req.folder_ids.first().map(String::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let (lib_path, mode, cat_path) = {
            let rlib = st.lib.read().unwrap();
            if let Some(ref fid) = target_fid {
                if !rlib.folder_nodes.contains_key(fid) {
                    return json_err(
                        StatusCode::BAD_REQUEST,
                        "bad_request",
                        &format!("文件夹不存在：{fid}"),
                    );
                }
            }
            if let Err(e) = ensure_writable_for_lib(&rlib.path, Some(&*rlib), false) {
                return json_err(StatusCode::CONFLICT, "write_refused", &e.to_string());
            }
            (rlib.path.clone(), rlib.mode, rlib.catalog_path.clone())
        };

        if req.is_web_archive && mode != LibraryMode::EagleLegacy {
            let id = trove_write::new_id(&HashSet::new());
            let stem_raw = req
                .title
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| Path::new(&req.filename).file_stem().and_then(|s| s.to_str()))
                .unwrap_or("web_archive");
            let safe_stem = trove_ingest::rules::safe_name(stem_raw, "web_archive");
            let display_name = req
                .title
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(&safe_stem)
                .to_string();

            let (root_id, rel_path, html_dst) = if mode == LibraryMode::InPlace {
                let Some(att_dir) = cat_path
                    .as_deref()
                    .and_then(|p| p.parent())
                    .map(|p| p.join("attachments").join("web_archives"))
                else {
                    return json_err(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "io_error",
                        "无法定位原位库外 attachments 目录",
                    );
                };
                if let Err(e) = fs::create_dir_all(&att_dir) {
                    return json_err(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "io_error",
                        &format!("创建库外 web_archives 目录失败：{e}"),
                    );
                }
                let fname = format!("{id}__{safe_stem}.html");
                (
                    "virtual".to_string(),
                    format!("{}web_archives/{fname}", trove_store::STATE_ATTACHMENTS_PREFIX),
                    att_dir.join(&fname),
                )
            } else {
                let rel = trove_store::managed_media_rel_path(&id, &safe_stem, "html");
                let dst = lib_path.join("media").join(&rel);
                if let Some(parent) = dst.parent() {
                    if let Err(e) = fs::create_dir_all(parent) {
                        return json_err(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            "io_error",
                            &format!("创建 media 目录失败：{e}"),
                        );
                    }
                }
                ("managed".to_string(), rel, dst)
            };

            if let Err(e) = fs::write(&html_dst, &req.bytes) {
                return json_err(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "io_error",
                    &format!("写入清洗后的网页归档失败：{e}"),
                );
            }
            let thumb_rel_path = if let Some((ref cb, ref cext)) = req.cover_bytes {
                match write_server_cover_bytes(mode, &lib_path, cat_path.as_deref(), &id, cb, cext) {
                    Ok(p) => Some(p),
                    Err(resp) => return resp,
                }
            } else {
                None
            };
            let now = now_ms();
            let folder_ids_vec: Vec<String> = target_fid.iter().cloned().collect();
            let upsert = AssetUpsert {
                asset: AssetRow {
                    id: id.clone(),
                    root_id: root_id.clone(),
                    rel_path,
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: display_name,
                    ext: "html".into(),
                    mime: Some("text/html".into()),
                    width: None,
                    height: None,
                    size_bytes: req.bytes.len() as i64,
                    duration_sec: None,
                    btime_ms: now,
                    mtime_ms: now,
                    file_mtime_ns: 0,
                    star: 0,
                    triage: 0,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: req.page_url.clone().unwrap_or_default(),
                    annotation: req.annotation.clone().unwrap_or_default(),
                    dominant_rgb: None,
                    palettes_json: None,
                    thumb_rel_path,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                },
                folder_ids: folder_ids_vec,
                tags: req.tags.clone(),
                shadow_tags: Vec::new(),
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: Vec::new(),
            };
            let enrichment = V3ProbeEnrichment {
                asset_id: id.clone(),
                domain: AssetDomain::WebArchive as u8,
                subtype: AssetSubtype::WebArchive as u8,
                card_grammar: CardGrammar::VisualCanvas as u8,
                traits: trait_bits::SANDBOX_ACTIVE | trait_bits::READABLE_TEXT,
                frame_count: 1,
                width: None,
                height: None,
                duration_sec: None,
                raw_preview_offset: None,
                raw_preview_len: None,
                color_profile: None,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: id.clone(),
                    code_lang: Some("html".into()),
                    meta_json: Some(json!({"format": "web_archive", "sanitized": true}).to_string()),
                    updated_at_ms: now,
                    ..Default::default()
                }),
                audio_waveform: None,
                extracted_text: req.extracted_web_text.clone(),
                text_source_kind: req.extracted_web_text.as_ref().map(|_| "web_text".to_string()),
                text_segments: Vec::new(),
            };

            let final_rev: u64;
            {
                let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
                let history = {
                    let rlib = st.lib.read().unwrap();
                    let Some(ref mtx) = rlib.store else {
                        return json_err(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            "store_missing",
                            "资源库存储引擎未就绪",
                        );
                    };
                    let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    let rep = match store.upsert_assets_batch(&[upsert], "采集离线网页归档") {
                        Ok(r) => r,
                        Err(e) => {
                            return json_err(
                                StatusCode::INTERNAL_SERVER_ERROR,
                                "store_error",
                                &format!("写入网页归档失败：{e}"),
                            );
                        }
                    };
                    if let Err(e) = store.apply_v3_import_enrichments(&root_id, &[enrichment], &[]) {
                        return json_err(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            "store_error",
                            &format!("写入网页归档索引失败：{e}"),
                        );
                    }
                    rep.history
                };
                {
                    let mut w = st.lib.write().unwrap();
                    if let Err(err) = w.sync_from_store_delta(&[id.clone()], false, Some(history)) {
                        return committed_refresh_error(err);
                    }
                    final_rev = w.rev;
                }
                st.sync_media_map();
                *st.library_json_cache.write().unwrap() = None;
            }
            st.emit_event("items_updated", json!({"op": "collect_upload", "ids": [&id]}));
            return json_ok_no_store(json!({
                "imported": [&id],
                "itemId": id,
                "duplicate": false,
                "count": 1,
                "libRev": final_rev,
            }));
        }

        let tmp_dir = st
            .state_dir
            .join("tmp-upload")
            .join(format!("srv-up-{}-{}", ts_name(), std::process::id()));
        if let Err(e) = fs::create_dir_all(&tmp_dir) {
            return json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                &format!("创建上传临时目录失败：{e}"),
            );
        }
        let stem_raw = req
            .title
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| Path::new(&req.filename).file_stem().and_then(|s| s.to_str()))
            .unwrap_or("capture");
        let safe_stem = trove_ingest::rules::safe_name(stem_raw, "capture");
        let tmp_file = tmp_dir.join(format!("{safe_stem}.{}", req.detected_ext));
        if let Err(e) = fs::write(&tmp_file, &req.bytes) {
            let _ = fs::remove_dir_all(&tmp_dir);
            return json_err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "io_error",
                &format!("写入上传临时文件失败：{e}"),
            );
        }
        let tmp_path_str = tmp_file.to_string_lossy().into_owned();
        let mut ov_map = Map::new();
        if let Some(title) = req.title.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            ov_map.insert("name".into(), json!(title));
        }
        if let Some(u) = req.page_url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            ov_map.insert("url".into(), json!(u));
        }
        if let Some(a) = req.annotation.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            ov_map.insert("annotation".into(), json!(a));
        }
        let mut overrides = HashMap::new();
        if !ov_map.is_empty() {
            overrides.insert(tmp_path_str.clone(), Value::Object(ov_map));
        }

        let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let imp_res = {
            let rlib = st.lib.read().unwrap();
            import_files_with_lib(
                &lib_path,
                Some(&*rlib),
                &[tmp_path_str],
                target_fid.as_deref(),
                Some(&req.tags),
                Some(&st.journal_dir),
                false,
                false,
                true,
                if overrides.is_empty() { None } else { Some(&overrides) },
            )
        };
        let _ = fs::remove_dir_all(&tmp_dir);
        let imp = match imp_res {
            Ok(v) => v,
            Err(e) => return write_err_resp(e),
        };
        let ids = json_str_vec(&imp, "ids");
        if !ids.is_empty() {
            if let Err(err) = st.refresh_items(&ids) {
                return committed_refresh_error(err);
            }
            st.emit_event("items_updated", json!({"op": "collect_upload", "ids": ids}));
        }
        let final_rev = st.lib.read().unwrap().rev;
        let item_id = ids.first().cloned();
        json_ok_no_store(json!({
            "imported": ids,
            "itemId": item_id,
            "duplicate": false,
            "count": ids.len(),
            "libRev": final_rev,
        }))
    })
    .await
}

pub async fn post_collect_asset(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let req = match parse_collect_asset_request(&body) {
        Ok(r) => r,
        Err((code, err_code, msg)) => return json_err(http_status_from_u16(code), err_code, &msg),
    };
    run_blocking(move || {
        let target_fid = req
            .folder_id
            .as_deref()
            .or_else(|| req.folder_ids.first().map(String::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let (lib_path, mode, cat_path) = {
            let rlib = st.lib.read().unwrap();
            if rlib.mode == LibraryMode::EagleLegacy {
                return json_err(
                    StatusCode::CONFLICT,
                    "unsupported_library_mode",
                    "旧版 Eagle .library 不支持虚拟书签/片段/色板采集，请打开 .trovelib 或原位目录库",
                );
            }
            if let Some(ref fid) = target_fid {
                if !rlib.folder_nodes.contains_key(fid) {
                    return json_err(
                        StatusCode::BAD_REQUEST,
                        "bad_request",
                        &format!("文件夹不存在：{fid}"),
                    );
                }
            }
            if let Err(e) = ensure_writable_for_lib(&rlib.path, Some(&*rlib), false) {
                return json_err(StatusCode::CONFLICT, "write_refused", &e.to_string());
            }
            (rlib.path.clone(), rlib.mode, rlib.catalog_path.clone())
        };

        let id = trove_write::new_id(&HashSet::new());
        let thumb_rel_path = if let Some((ref cb, ref cext)) = req.cover_bytes {
            match write_server_cover_bytes(mode, &lib_path, cat_path.as_deref(), &id, cb, cext) {
                Ok(p) => Some(p),
                Err(resp) => return resp,
            }
        } else {
            None
        };
        let (dominant_rgb, palettes_json) = if req.payload_kind == "palette" {
            server_hex_colors_to_palettes(&req.colors)
        } else {
            (None, None)
        };
        let folder_ids_vec: Vec<String> = target_fid.iter().cloned().collect();
        let vreq = VirtualAssetCreate {
            id: Some(id),
            payload_kind: req.payload_kind.clone(),
            name: req.title.clone(),
            body_text: req.body_text.clone(),
            body_json: req.body_json.clone(),
            url: req.url.clone(),
            annotation: req.annotation.clone(),
            tags: req.tags.clone(),
            folder_ids: folder_ids_vec,
            dominant_rgb,
            palettes_json,
            thumb_rel_path,
            code_lang: req.code_lang.clone(),
            ..Default::default()
        };

        let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let (created_id, history) = {
            let rlib = st.lib.read().unwrap();
            let Some(ref mtx) = rlib.store else {
                return json_err(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "store_missing",
                    "资源库存储引擎未就绪",
                );
            };
            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            match store.create_virtual_asset(vreq, "浏览器采集轻量资产") {
                Ok((cid, rep)) => (cid, rep.history),
                Err(e) => {
                    return json_err(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "store_error",
                        &format!("创建虚拟资产失败：{e}"),
                    );
                }
            }
        };
        let final_rev = {
            let mut w = st.lib.write().unwrap();
            if let Err(err) = w.sync_from_store_delta(&[created_id.clone()], false, Some(history)) {
                return committed_refresh_error(err);
            }
            w.rev
        };
        st.sync_media_map();
        *st.library_json_cache.write().unwrap() = None;
        st.emit_event("items_updated", json!({"op": "collect_asset", "ids": [&created_id]}));

        json_ok_no_store(json!({
            "id": created_id,
            "itemId": created_id,
            "imported": [&created_id],
            "payloadKind": req.payload_kind,
            "count": 1,
            "libRev": final_rev,
        }))
    })
    .await
}

pub async fn get_atlas_webp() -> Response {
    json_err(StatusCode::SERVICE_UNAVAILABLE, "disabled", "本服务未启用图集，请按单张路径显示")
}

pub async fn get_atlas_json() -> Response {
    let bytes = Bytes::from(
        serde_json::to_vec(&json!({"status": "disabled", "code": "disabled", "message": "本服务未启用图集"}))
            .unwrap(),
    );
    resp_json_bytes(StatusCode::OK, bytes, None, "no-store", false)
}

// --------------------------------------------------------------------------
// POST: Mutations & Actions
// --------------------------------------------------------------------------

pub async fn post_item_update(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let ids = json_str_vec(&b, "ids");
        if ids.is_empty() {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "ids 不能为空");
        }
        if ids.len() > 1000 {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "一次最多 1000 条");
        }
        let spec_keys = [
            "tags", "addTags", "removeTags", "star", "annotation", "url", "addFolders",
            "removeFolders", "isDeleted",
        ];
        let mut spec = Map::new();
        if let Some(obj) = b.as_object() {
            for k in spec_keys {
                if let Some(v) = obj.get(k) {
                    spec.insert(k.into(), v.clone());
                }
            }
        }
        if spec.is_empty() {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "没有要修改的字段");
        }

        let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
        if is_store {
            let res_managed = {
                let rlib = st.lib.read().unwrap();
                trove_write::store_ops::update_items_from_spec_managed(
                    &lib_path,
                    Some(&*rlib),
                    &ids,
                    &spec,
                    None,
                    false,
                )
            };
            return match res_managed {
                Ok((rep_opt, r)) => {
                    if let Some(rep) = rep_opt {
                        let meta_changed = !rep.touched_folder_ids.is_empty();
                        {
                            let mut w = st.lib.write().unwrap();
                            if let Err(err) = w.sync_from_store_delta(
                                &rep.touched_asset_ids,
                                meta_changed,
                                Some(rep.history),
                            ) {
                                return committed_refresh_error(err);
                            }
                        }
                        st.sync_media_map();
                        *st.library_json_cache.write().unwrap() = None;
                        st.emit_event(
                            "items_updated",
                            json!({"op": "item.update", "ids": rep.touched_asset_ids}),
                        );
                    }
                    json_ok_no_store(r)
                }
                Err(e) => write_err_resp(e),
            };
        }

        let _flock = match acquire_write_lock(&lib_path) {
            Ok(g) => g,
            Err(e) => return write_err_resp(e),
        };
        let mut planned = Vec::new();
        let mut notes = Map::new();
        for iid in &ids {
            let Some(raw) = load_item_raw(&lib_path, iid) else {
                continue;
            };
            match build_changes(&raw, &spec) {
                Ok((ch, ns)) if !ch.is_empty() => {
                    planned.push((iid.clone(), ch));
                    notes.insert(iid.clone(), json!(ns.join("、")));
                }
                Ok(_) => {}
                Err(e) => return write_err_resp(e),
            }
        }
        if planned.is_empty() {
            return json_ok_no_store(json!({"updated": 0, "message": "没有需要变更的条目"}));
        }
        let mut r = match apply_items(&lib_path, &planned, "api-update", Some(&st.journal_dir), false, true) {
            Ok(v) => v,
            Err(e) => return write_err_resp(e),
        };
        let upd_ids = json_str_vec(&r, "ids");
        if let Err(err) = st.refresh_items(&upd_ids) {
            return committed_refresh_error(err);
        }
        st.emit_event("items_updated", json!({"op": "item.update", "ids": upd_ids}));
        if let Some(o) = r.as_object_mut() {
            o.insert("notes".into(), Value::Object(notes));
        }
        json_ok_no_store(r)
    })
    .await
}

pub async fn post_undo(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        if st.lib.read().unwrap().mode != LibraryMode::EagleLegacy {
            let u_res = {
                let rlib = st.lib.read().unwrap();
                trove_write::store_ops::undo_managed(&lib_path, Some(&*rlib), false)
            };
            return match u_res {
                Ok((res, val)) => {
                    let meta_changed = !res.touched_folder_ids.is_empty() || res.workflow_changed;
                    {
                        let mut w = st.lib.write().unwrap();
                        if let Err(err) = w.sync_from_store_delta(
                            &res.touched_asset_ids,
                            meta_changed,
                            Some(res.history),
                        ) {
                            return committed_refresh_error(err);
                        }
                    }
                    st.sync_media_map();
                    *st.library_json_cache.write().unwrap() = None;
                    st.emit_event("library_updated", json!({"op": "undo", "ids": res.touched_asset_ids}));
                    json_ok_no_store(val)
                }
                Err(e) => write_err_resp(e),
            };
        }
        let jp = b
            .get("journal")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
        let r = match undo(&lib_path, jp.as_deref(), Some(&st.journal_dir), false) {
            Ok(v) => v,
            Err(e) => return write_err_resp(e),
        };
        let _ = st.reload_library();
        st.emit_event("library_updated", json!({"op": "undo"}));
        json_ok_no_store(r)
    })
    .await
}

pub async fn post_library_switch(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let b = match parse_json_body(&body) {
        Ok(v) => v,
        Err(r) => return r,
    };
    let raw = b.get("path").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let inplace_flag = b.get("inplace").and_then(|v| v.as_bool()).unwrap_or(false);
    if raw.is_empty() {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "path 不能为空");
    }
    run_blocking(move || {
        let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let target = PathBuf::from(&raw);
        if !target.is_dir() {
            return json_err(StatusCode::NOT_FOUND, "not_found", &format!("库路径不存在：{raw}"));
        }
        let canon = fs::canonicalize(&target).unwrap_or(target);
        if !looks_like_library_in(&canon, &st.state_dir) && !inplace_flag {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("这不像一个 Trove/Eagle/原位库：{}", canon.display()));
        }
        let t0 = std::time::Instant::now();
        let fresh_res = if inplace_flag && !trove_core::is_valid_library_dir(&canon) {
            Library::open_inplace(
                &canon,
                &st.state_dir,
                &trove_store::InPlaceOpenOptions::default(),
            )
        } else {
            Library::open_auto(&canon, Some(&st.state_dir), Some(&st.index_cache_dir))
        };
        let mut fresh = match fresh_res {
            Ok(l) => l,
            Err(e) => return json_err(StatusCode::INTERNAL_SERVER_ERROR, "server_error", &e),
        };
        if !fresh.cache_hit {
            let _ = fresh.write_index_cache();
        }
        AppState::sync_legacy_vault_folders(&mut fresh, &st.state_dir);
        let load_ms = t0.elapsed().as_millis() as u64;
        let mmap = AppState::build_media_map(&fresh);
        let (vis_total, _, _) = fresh.mcp_item_counts();
        let vis_folders = fresh.mcp_visible_flat_folders().len();
        let (_, vis_tags) = fresh.mcp_tags_summary();
        let resp_data = json!({
            "path": canon.to_string_lossy(),
            "name": fresh.name,
            "changed": true,
            "itemCount": vis_total,
            "folders": vis_folders,
            "tags": vis_tags.len(),
            "corrupt": fresh.corrupt.len(),
            "loadMs": load_ms,
            "faceMs": 0,
            "recent": st.remember_library(&canon),
        });
        let fresh_mode = fresh.mode;
        st.remember_library_file(&canon);
        {
            let mut w = st.lib.write().unwrap();
            *w = fresh;
        }
        *st.media_map.write().unwrap() = mmap;
        *st.library_json_cache.write().unwrap() = None;
        if let Ok(mut wg) = st.watch_engine.lock() {
            if let Some(ref mut eng) = *wg {
                eng.bind_library_with_mode(Some(canon.clone()), Some(fresh_mode));
            }
        }
        st.emit_event("library_switched", json!({"path": canon.to_string_lossy()}));
        json_ok_no_store(resp_data)
    })
    .await
}

pub async fn post_cache_clear() -> Response {
    json_ok_no_store(json!({"removed": 0, "bytes": 0}))
}

pub async fn post_cache_prune() -> Response {
    json_ok_no_store(json!({"removed": 0, "bytes": 0, "total": 0, "kept": 0, "over": false}))
}

pub async fn post_reveal(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    let b = match parse_json_body(&body) {
        Ok(v) => v,
        Err(r) => return r,
    };
    run_blocking(move || {
        let mut target = b.get("path").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
        let allowed = {
            let lib = st.lib.read().unwrap();
            if target.is_empty() {
                if let Some(arr) = b.get("ids").and_then(|v| v.as_array()) {
                    for idv in arr {
                        if let Some(iid) = idv.as_str() {
                            if let Some(&idx) = lib.id_to_idx.get(iid) {
                                if let Some(ref orig) = lib.records[idx].original {
                                    target = orig.to_string_lossy().into_owned();
                                    break;
                                }
                            }
                        }
                    }
                }
            }
            if target.is_empty() {
                return json_err(StatusCode::NOT_FOUND, "not_found", "这些条目没有原文件");
            }
            reveal_target_allowed(&lib, Path::new(&target))
        };
        if !allowed {
            return json_err(StatusCode::FORBIDDEN, "forbidden", "只允许定位库内文件，或条目登记过的原文件");
        }
        match reveal_in_file_manager(Path::new(&target)) {
            Ok(()) => json_ok_no_store(json!({"path": target})),
            Err(e) => json_err(StatusCode::BAD_REQUEST, "reveal_failed", &e),
        }
    })
    .await
}

/// Shared managed-vs-legacy metadata mutation driver for folder / smartfolder / savedfilter / taggroup routes.
fn run_meta_mutation<FM, FL>(
    st: &AppState,
    event_name: &str,
    event_data: Value,
    reload_legacy_meta: bool,
    managed: FM,
    legacy: FL,
) -> Response
where
    FM: FnOnce(&Library) -> Result<Value, WriteError>,
    FL: FnOnce() -> Result<Value, WriteError>,
{
    let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
    let res = if is_store {
        let rlib = st.lib.read().unwrap();
        managed(&rlib)
    } else {
        legacy()
    };
    match res {
        Ok(v) => {
            if is_store || reload_legacy_meta {
                if let Err(err) = st.refresh_items_and_meta(&[], true) {
                    return committed_refresh_error(err);
                }
            }
            st.emit_event(event_name, event_data);
            json_ok_no_store(v)
        }
        Err(e) => write_err_resp(e),
    }
}

/// Shared managed-vs-legacy tag mutation driver for `tag.{rename,merge,delete}`.
fn run_tag_mutation<FM, FL>(
    st: &AppState,
    lookup_tag: &str,
    event_data: Value,
    managed: FM,
    legacy: FL,
) -> Response
where
    FM: FnOnce(&Library) -> Result<Value, WriteError>,
    FL: FnOnce(Option<&[String]>) -> Result<Value, WriteError>,
{
    let res = {
        let rlib = st.lib.read().unwrap();
        if rlib.mode != LibraryMode::EagleLegacy {
            managed(&rlib)
        } else {
            let cand = rlib
                .tag_items
                .get(&lookup_tag.trim().to_lowercase())
                .map(|s| {
                    s.iter()
                        .map(|&i| rlib.records[i as usize].id.clone())
                        .collect::<Vec<_>>()
                });
            drop(rlib);
            legacy(cand.as_deref())
        }
    };
    match res {
        Ok(v) => {
            let ids = json_str_vec(&v, "ids");
            if let Err(err) = st.refresh_items_and_meta(&ids, true) {
                return committed_refresh_error(err);
            }
            st.emit_event("tags_updated", event_data);
            json_ok_no_store(v)
        }
        Err(e) => write_err_resp(e),
    }
}

fn finish_trash_drop(st: &AppState, op: &str, v: Value) -> Response {
    let dropped = json_str_vec(&v, "ids");
    if !dropped.is_empty() {
        st.lib.write().unwrap().drop_items(&dropped);
        st.sync_media_map();
        *st.library_json_cache.write().unwrap() = None;
        st.emit_event("items_updated", json!({"op": op, "ids": dropped}));
    }
    json_ok_no_store(v)
}

pub async fn post_folder_create(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let parent_id = b.get("parentId").and_then(|v| v.as_str());
        run_meta_mutation(
            st,
            "folders_updated",
            json!({"op": "folder.create"}),
            true,
            |rlib| store_ops::folder_create_managed(&lib_path, Some(rlib), name, parent_id, false),
            || folder_create(&lib_path, name, parent_id, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_folder_rename(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let fid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        run_meta_mutation(
            st,
            "folders_updated",
            json!({"op": "folder.rename", "id": fid}),
            true,
            |rlib| store_ops::folder_rename_managed(&lib_path, Some(rlib), fid, name, false),
            || folder_rename(&lib_path, fid, name, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_folder_delete(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let fid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let rec = b.get("recursive").and_then(|v| v.as_bool()).unwrap_or(false);
        let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
        let scope: HashSet<String> = if is_store {
            let rlib = st.lib.read().unwrap();
            if rec {
                rlib.descendants(fid)
            } else {
                HashSet::from([fid.to_string()])
            }
        } else {
            folder_scope_ids(&lib_path, fid, rec)
                .unwrap_or_else(|_| vec![fid.to_string()])
                .into_iter()
                .collect()
        };
        let strip_ids: Vec<String> = {
            let lib = st.lib.read().unwrap();
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            for sf in &scope {
                if let Some(idxs) = lib.folder_items.get(sf) {
                    for &idx in idxs {
                        if seen.insert(idx) {
                            out.push(lib.records[idx as usize].id.clone());
                        }
                    }
                }
            }
            out
        };
        let res = if is_store {
            let rlib = st.lib.read().unwrap();
            store_ops::folder_delete_managed(&lib_path, Some(&*rlib), fid, rec, false)
        } else {
            folder_delete(&lib_path, fid, rec, Some(&strip_ids), Some(&st.journal_dir), false, true)
        };
        match res {
            Ok(v) => {
                if let Err(err) = st.refresh_items_and_meta(&strip_ids, true) {
                    return committed_refresh_error(err);
                }
                st.emit_event("folders_updated", json!({"op": "folder.delete", "id": fid}));
                json_ok_no_store(v)
            }
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_folder_move(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let fid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let parent_id = b.get("parentId").and_then(|v| v.as_str());
        let index = b.get("index").and_then(|v| v.as_i64());
        run_meta_mutation(
            st,
            "folders_updated",
            json!({"op": "folder.move", "id": fid}),
            true,
            |rlib| store_ops::folder_move_managed(&lib_path, Some(rlib), fid, parent_id, index, false),
            || folder_move(&lib_path, fid, parent_id, index, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_folder_sort(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let order = json_str_vec(&b, "order");
        let parent_id = b.get("parentId").and_then(|v| v.as_str());
        run_meta_mutation(
            st,
            "folders_updated",
            json!({"op": "folder.sort"}),
            true,
            |rlib| store_ops::folder_sort_managed(&lib_path, Some(rlib), parent_id, &order, false),
            || folder_sort(&lib_path, parent_id, &order, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_folder_order(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let fid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let order_by = b.get("orderBy").and_then(|v| v.as_str()).unwrap_or("BTIME");
        let sort_inc = b.get("sortIncrease").and_then(|v| v.as_bool()).unwrap_or(true);
        run_meta_mutation(
            st,
            "folders_updated",
            json!({"op": "folder.order", "id": fid}),
            true,
            |rlib| {
                store_ops::folder_set_order_by_managed(
                    &lib_path,
                    Some(rlib),
                    fid,
                    order_by,
                    sort_inc,
                    false,
                )
            },
            || folder_set_order_by(&lib_path, fid, order_by, sort_inc, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_tag_rename(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let old = b.get("old").and_then(|v| v.as_str()).unwrap_or("");
        let new = b.get("new").and_then(|v| v.as_str()).unwrap_or("");
        run_tag_mutation(
            st,
            old,
            json!({"op": "tag.rename", "old": old, "new": new}),
            |rlib| store_ops::tag_rename_managed(&lib_path, Some(rlib), old, new, false),
            |cand| tag_rename(&lib_path, old, new, cand, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_tag_merge(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let src = b.get("src").and_then(|v| v.as_str()).unwrap_or("");
        let dst = b.get("dst").and_then(|v| v.as_str()).unwrap_or("");
        run_tag_mutation(
            st,
            src,
            json!({"op": "tag.merge", "src": src, "dst": dst}),
            |rlib| store_ops::tag_merge_managed(&lib_path, Some(rlib), src, dst, false),
            |cand| tag_merge(&lib_path, src, dst, cand, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_tag_delete(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        run_tag_mutation(
            st,
            name,
            json!({"op": "tag.delete", "name": name}),
            |rlib| store_ops::tag_delete_managed(&lib_path, Some(rlib), name, false),
            |cand| tag_delete(&lib_path, name, cand, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_tag_set(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let id = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let tags = json_str_vec(&b, "tags");
        let res = {
            let rlib = st.lib.read().unwrap();
            if rlib.mode != LibraryMode::EagleLegacy {
                store_ops::tag_set_managed(&lib_path, Some(&*rlib), id, &tags, false)
            } else {
                drop(rlib);
                tag_set(&lib_path, id, &tags, Some(&st.journal_dir), false, true)
            }
        };
        match res {
            Ok(v) => {
                if let Err(err) = st.refresh_items(&[id.to_string()]) {
                    return committed_refresh_error(err);
                }
                st.emit_event("items_updated", json!({"op": "tag.set", "ids": [id]}));
                json_ok_no_store(v)
            }
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_item_rename(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let id = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let nn = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let rename_disk = b
            .get("renameDisk")
            .or_else(|| b.get("rename_disk"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
        let res = if is_store {
            let rlib = st.lib.read().unwrap();
            store_ops::rename_item_store(&lib_path, Some(&*rlib), id, nn, rename_disk, false)
        } else {
            rename_item(&lib_path, id, nn, Some(&st.journal_dir), false, true)
        };
        match res {
            Ok(v) => {
                if is_store {
                    if let Err(err) = st.refresh_items(&[id.to_string()]) {
                        return committed_refresh_error(err);
                    }
                } else {
                    let new_n = v["new"].as_str().unwrap_or("");
                    if st.lib.write().unwrap().apply_rename(id, new_n) {
                        st.sync_media_map();
                        *st.library_json_cache.write().unwrap() = None;
                    } else {
                        let _ = st.reload_library();
                    }
                }
                st.emit_event("items_updated", json!({"op": "item.rename", "ids": [id]}));
                json_ok_no_store(v)
            }
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_item_rename_batch(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let ids = json_str_vec(&b, "ids");
        let names = json_str_vec(&b, "names");
        if ids.is_empty() {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "没有要重命名的条目");
        }
        if ids.len() != names.len() {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "ids 与 names 数量不一致");
        }
        if ids.len() > 500 {
            return json_err(StatusCode::BAD_REQUEST, "bad_request", "一次最多重命名 500 条");
        }
        let rename_disk = b
            .get("renameDisk")
            .or_else(|| b.get("rename_disk"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let pairs: Vec<(String, String)> = ids.iter().cloned().zip(names).collect();
        let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
        let res = if is_store {
            let rlib = st.lib.read().unwrap();
            store_ops::rename_batch_store(&lib_path, Some(&*rlib), &pairs, rename_disk, false)
        } else {
            rename_batch(&lib_path, &pairs, Some(&st.journal_dir), false)
        };
        match res {
            Ok(v) => {
                if is_store {
                    if let Err(err) = st.refresh_items(&ids) {
                        return committed_refresh_error(err);
                    }
                } else {
                    let _ = st.reload_library();
                }
                st.emit_event("items_updated", json!({"op": "item.rename_batch", "ids": ids}));
                json_ok_no_store(v)
            }
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_smartfolder_create(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let conds = b.get("conditions").cloned().unwrap_or_else(|| json!([]));
        let icon = b.get("icon").and_then(|v| v.as_str()).unwrap_or("");
        let icon_color = b.get("iconColor").and_then(|v| v.as_str()).unwrap_or("");
        run_meta_mutation(
            st,
            "library_updated",
            json!({"op": "smartfolder.create"}),
            true,
            |rlib| {
                store_ops::smartfolder_create_managed(
                    &lib_path,
                    Some(rlib),
                    name,
                    &conds,
                    icon,
                    icon_color,
                    false,
                )
            },
            || smartfolder_create(&lib_path, name, &conds, icon, icon_color, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_smartfolder_update(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let sfid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let empty_obj = json!({});
        let patch = b.get("patch").unwrap_or(&empty_obj);
        run_meta_mutation(
            st,
            "library_updated",
            json!({"op": "smartfolder.update", "id": sfid}),
            true,
            |rlib| store_ops::smartfolder_update_managed(&lib_path, Some(rlib), sfid, patch, false),
            || smartfolder_update(&lib_path, sfid, patch, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_smartfolder_delete(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let sfid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        run_meta_mutation(
            st,
            "library_updated",
            json!({"op": "smartfolder.delete", "id": sfid}),
            true,
            |rlib| store_ops::smartfolder_delete_managed(&lib_path, Some(rlib), sfid, false),
            || smartfolder_delete(&lib_path, sfid, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_savedfilter_create(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let empty_obj = json!({});
        let rule = b.get("rule").unwrap_or(&empty_obj);
        run_meta_mutation(
            st,
            "library_updated",
            json!({"op": "savedfilter.create"}),
            false,
            |rlib| store_ops::savedfilter_create_managed(&lib_path, Some(rlib), name, rule, false),
            || savedfilter_create(&lib_path, name, rule, Some(&st.journal_dir), false),
        )
    })
    .await
}

pub async fn post_savedfilter_update(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let id = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let empty_obj = json!({});
        let patch = b.get("patch").unwrap_or(&empty_obj);
        run_meta_mutation(
            st,
            "library_updated",
            json!({"op": "savedfilter.update", "id": id}),
            false,
            |rlib| {
                let new_name = patch
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let new_rule = patch.get("rule").filter(|v| !v.is_null()).cloned();
                store_ops::savedfilter_update_managed(
                    &lib_path,
                    Some(rlib),
                    id,
                    new_name,
                    new_rule,
                    false,
                )
            },
            || savedfilter_update(&lib_path, id, patch, Some(&st.journal_dir), false),
        )
    })
    .await
}

pub async fn post_savedfilter_delete(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let id = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        run_meta_mutation(
            st,
            "library_updated",
            json!({"op": "savedfilter.delete", "id": id}),
            false,
            |rlib| store_ops::savedfilter_delete_managed(&lib_path, Some(rlib), id, false),
            || savedfilter_delete(&lib_path, id, Some(&st.journal_dir), false),
        )
    })
    .await
}

fn clean_taggroup_tags(tags: Option<&Value>) -> Result<Vec<String>, WriteError> {
    let Some(val) = tags.filter(|v| !v.is_null()) else {
        return Ok(Vec::new());
    };
    let Some(arr) = val.as_array() else {
        return Err(WriteError::BadRequest("tags 必须是字符串数组".into()));
    };
    let mut out = Vec::with_capacity(arr.len());
    let mut seen = HashSet::new();
    for v in arr {
        let Some(s) = v.as_str() else {
            return Err(WriteError::BadRequest("tags 元素必须是字符串".into()));
        };
        let t = s.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            out.push(t.to_string());
        }
    }
    Ok(out)
}

pub async fn post_taggroup_create(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let name = b.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let color = b.get("color").and_then(|v| v.as_str());
        let desc = b.get("description").and_then(|v| v.as_str());
        run_meta_mutation(
            st,
            "tags_updated",
            json!({"op": "taggroup.create"}),
            true,
            |rlib| {
                let tags = clean_taggroup_tags(b.get("tags"))?;
                store_ops::taggroup_create_managed(&lib_path, Some(rlib), name, &tags, color, desc, false)
            },
            || taggroup_create(&lib_path, name, b.get("tags"), color, desc, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_taggroup_update(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let gid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let empty_obj = json!({});
        let patch = b.get("patch").unwrap_or(&empty_obj);
        run_meta_mutation(
            st,
            "tags_updated",
            json!({"op": "taggroup.update", "id": gid}),
            true,
            |rlib| {
                let empty_map = Map::new();
                let pobj = patch.as_object().unwrap_or(&empty_map);
                let new_name = pobj
                    .get("name")
                    .filter(|v| !v.is_null())
                    .map(|v| v.as_str().unwrap_or("").to_string());
                let new_tags = pobj
                    .get("tags")
                    .filter(|v| !v.is_null())
                    .map(|v| clean_taggroup_tags(Some(v)))
                    .transpose()?;
                store_ops::taggroup_update_managed(
                    &lib_path,
                    Some(rlib),
                    gid,
                    new_name,
                    new_tags,
                    pobj,
                    false,
                )
            },
            || taggroup_update(&lib_path, gid, patch, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_taggroup_delete(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let gid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        run_meta_mutation(
            st,
            "tags_updated",
            json!({"op": "taggroup.delete", "id": gid}),
            true,
            |rlib| store_ops::taggroup_delete_managed(&lib_path, Some(rlib), gid, false),
            || taggroup_delete(&lib_path, gid, Some(&st.journal_dir), false, true),
        )
    })
    .await
}

pub async fn post_trash_empty(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let ids = json_opt_str_vec(&b, "ids");
        let res = {
            let rlib = st.lib.read().unwrap();
            if rlib.mode != LibraryMode::EagleLegacy {
                store_ops::trash_empty_managed_with_jdir(
                    &lib_path,
                    Some(&*rlib),
                    ids.as_deref(),
                    Some(&st.journal_dir),
                    false,
                )
            } else {
                drop(rlib);
                trash_empty(&lib_path, ids.as_deref(), Some(&st.journal_dir), false)
            }
        };
        match res {
            Ok(v) => finish_trash_drop(st, "trash.empty", v),
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_trash_purge(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let days = b.get("days").and_then(|v| v.as_i64()).unwrap_or(0);
        let res = {
            let rlib = st.lib.read().unwrap();
            if rlib.mode != LibraryMode::EagleLegacy {
                if days < 0 {
                    Err(WriteError::BadRequest("days 不能为负数".into()))
                } else {
                    let cutoff_ms = trove_write::atomic::now_ms() - days.saturating_mul(86_400_000);
                    let due: Vec<String> = store_ops::list_trash_managed(&lib_path, Some(&*rlib))
                        .into_iter()
                        .filter(|row| {
                            days == 0
                                || row
                                    .get("deletedTime")
                                    .and_then(|v| v.as_i64())
                                    .is_some_and(|dt| dt <= cutoff_ms)
                        })
                        .filter_map(|row| row.get("id").and_then(|v| v.as_str()).map(str::to_string))
                        .collect();
                    store_ops::trash_empty_managed_with_jdir(
                        &lib_path,
                        Some(&*rlib),
                        Some(&due),
                        Some(&st.journal_dir),
                        false,
                    )
                }
            } else {
                drop(rlib);
                trash_purge(&lib_path, days, Some(&st.journal_dir), false)
            }
        };
        match res {
            Ok(v) => finish_trash_drop(st, "trash.purge", v),
            Err(WriteError::BadRequest(m)) => json_err(StatusCode::BAD_REQUEST, "bad_days", &m),
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_import(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    run_write_json(st, body, |st, b, lib_path| {
        let fid = b.get("folderId").and_then(|v| v.as_str());
        let tags = json_opt_str_vec(&b, "tags");
        let mv = b.get("move").and_then(|v| v.as_bool()).unwrap_or(false);

        let mut files = Vec::new();
        let mut dirs = Vec::new();
        let mut skipped = Vec::new();
        for x in b.get("paths").and_then(|v| v.as_array()).map(Vec::as_slice).unwrap_or(&[]) {
            let Some(s) = x.as_str().map(str::trim).filter(|s| !s.is_empty()) else { continue };
            let p = PathBuf::from(s);
            if path_is_inside(&p, &lib_path) {
                skipped.push(json!({"path": s, "reason": "路径在当前库内，已跳过"}));
            } else if p.is_dir() {
                dirs.push(p);
            } else if p.is_file() {
                files.push(s.to_string());
            } else {
                skipped.push(json!({"path": s, "reason": "文件不存在或不是文件"}));
            }
        }

        let mut imported_ids = Vec::new();
        let mut folders = Vec::new();
        let mut notes = Vec::new();
        let mut tree = false;
        let mut dir_cnt = 0usize;

        if !files.is_empty() {
            let imp_res = {
                let rlib = st.lib.read().unwrap();
                import_files_with_lib(&lib_path, Some(&*rlib), &files, fid, tags.as_deref(), Some(&st.journal_dir), false, mv, true, None)
            };
            match imp_res {
                Ok(r) => {
                    imported_ids.extend(json_str_vec(&r, "ids"));
                    if let Some(a) = r.get("skipped").and_then(|v| v.as_array()) { skipped.extend(a.iter().cloned()); }
                    if let Some(a) = r.get("notes").and_then(|v| v.as_array()) { notes.extend(a.iter().cloned()); }
                }
                Err(e) => return write_err_resp(e),
            }
        }
        for d in dirs {
            let tree_res = {
                let rlib = st.lib.read().unwrap();
                import_tree_with_lib(&lib_path, Some(&*rlib), &d, fid, tags.as_deref(), Some(&st.journal_dir), false, mv, true)
            };
            match tree_res {
                Ok(r) => {
                    tree = true;
                    dir_cnt += r.get("dirs").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                    imported_ids.extend(json_str_vec(&r, "ids"));
                    if let Some(a) = r.get("skipped").and_then(|v| v.as_array()) { skipped.extend(a.iter().cloned()); }
                    if let Some(a) = r.get("folders").and_then(|v| v.as_array()) { folders.extend(a.iter().cloned()); }
                    if let Some(a) = r.get("notes").and_then(|v| v.as_array()) { notes.extend(a.iter().cloned()); }
                }
                Err(e) => skipped.push(json!({"path": d.to_string_lossy(), "reason": e.to_string()})),
            }
        }
        if !imported_ids.is_empty() || !folders.is_empty() {
            let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
            if is_store {
                if let Err(err) = st.refresh_items_and_meta(&imported_ids, tree || !folders.is_empty()) {
                    return committed_refresh_error(err);
                }
            } else {
                let recs = Library::load_records_from_disk(&lib_path, &imported_ids);
                if recs.len() == imported_ids.len() {
                    {
                        let mut w = st.lib.write().unwrap();
                        w.apply_records_batch(recs, tree);
                    }
                    st.sync_media_map();
                    *st.library_json_cache.write().unwrap() = None;
                } else {
                    let _ = st.reload_library();
                }
            }
            st.emit_event("items_updated", json!({"op": "import", "ids": imported_ids}));
        }
        json_ok_no_store(json!({
            "imported": imported_ids.len(),
            "ids": imported_ids,
            "skipped": skipped,
            "folders": folders,
            "dirs": dir_cnt,
            "notes": notes,
            "tree": tree,
            "folder": fid,
        }))
    })
    .await
}

pub async fn post_action(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    let b = match parse_json_body(&body) { Ok(v) => v, Err(r) => return r };
    let Some(name) = b.get("action").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string) else {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", "action 必须是 action 名的字符串");
    };
    let acts = list_actions();
    let Some(meta) = acts.iter().find(|a| a.get("name").and_then(|v| v.as_str()) == Some(name.as_str())).cloned() else {
        return json_err(StatusCode::BAD_REQUEST, "bad_request", &format!("未知 action：{name}"));
    };
    let needs_write = meta.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false);
    let dry = if needs_write {
        b.get("dryRun").and_then(|v| v.as_bool()).unwrap_or(true)
    } else {
        false
    };
    let will_write = !dry && needs_write;
    if will_write {
        if let Err(r) = guard_write(&st) {
            return r;
        }
    }
    let mut params = match b.get("params") {
        None | Some(Value::Null) => Map::new(),
        Some(Value::Object(o)) => o.clone(),
        _ => return json_err(StatusCode::BAD_REQUEST, "bad_request", "params 必须是对象"),
    };
    if meta.get("params").and_then(|v| v.as_object()).is_some_and(|p| p.contains_key("journal_dir"))
        && params.get("journal_dir").is_none_or(Value::is_null)
    {
        params.insert("journal_dir".into(), json!(st.journal_dir.to_string_lossy()));
    }
    run_blocking(move || {
        // Only serialize on `write_mutex` when actually mutating; dry-run & read-only actions run concurrently.
        let _g = will_write.then(|| st.write_mutex.lock().unwrap_or_else(|e| e.into_inner()));
        let lib_path = st.lib.read().unwrap().path.clone();
        let res = {
            let rlib = st.lib.read().unwrap();
            run_action_with_lib(&name, &lib_path, Some(&*rlib), Some(&params), dry)
        };
        match res {
            Ok(res) => {
                if will_write {
                    let cat = meta.get("category").and_then(|v| v.as_str()).unwrap_or("");
                    if matches!(cat, "folder" | "smartfolder" | "taggroup") {
                        if let Err(err) = st.refresh_items_and_meta(&[], true) {
                            return committed_refresh_error(err);
                        }
                    } else {
                        let _ = st.reload_library();
                    }
                    st.emit_event("library_updated", json!({"op": name}));
                }
                json_ok_no_store(res)
            }
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_dup_merge(State(st): State<Arc<AppState>>, body: Bytes) -> Response {
    let b = match parse_json_body(&body) { Ok(v) => v, Err(r) => return r };
    let dry = b.get("dryRun").and_then(|v| v.as_bool()).unwrap_or(true);
    if !dry {
        if let Err(r) = guard_write(&st) { return r; }
    }
    run_blocking(move || {
        let keep = b.get("keep").and_then(|v| v.as_str()).unwrap_or("");
        let ids = json_str_vec(&b, "ids");
        let _g = (!dry).then(|| st.write_mutex.lock().unwrap_or_else(|e| e.into_inner()));
        let lib_path = st.lib.read().unwrap().path.clone();
        let is_store = st.lib.read().unwrap().mode != LibraryMode::EagleLegacy;
        if dry {
            let plan_res = if is_store {
                let rlib = st.lib.read().unwrap();
                store_ops::merge_plan_managed(&lib_path, Some(&*rlib), keep, &ids)
            } else {
                merge_plan(&lib_path, keep, &ids)
            };
            return match plan_res {
                Ok(p) => json_ok_no_store(json!({"action": "dup.merge", "dry_run": true, "needs_write": true, "plan": p})),
                Err(e) => write_err_resp(e),
            };
        }
        let merge_res = if is_store {
            let rlib = st.lib.read().unwrap();
            store_ops::merge_duplicates_managed(&lib_path, Some(&*rlib), keep, &ids, false)
        } else {
            merge_duplicates(&lib_path, keep, &ids, Some(&st.journal_dir), false, true)
        };
        match merge_res {
            Ok(v) => {
                if is_store {
                    let mut touched = ids.clone();
                    touched.push(keep.to_string());
                    if let Err(err) = st.refresh_items_and_meta(&touched, true) {
                        return committed_refresh_error(err);
                    }
                } else {
                    let _ = st.reload_library();
                }
                st.emit_event("items_updated", json!({"op": "dup.merge", "keep": keep}));
                json_ok_no_store(v)
            }
            Err(e) => write_err_resp(e),
        }
    })
    .await
}

pub async fn post_shutdown(State(st): State<Arc<AppState>>) -> Response {
    if let Err(r) = guard_write(&st) {
        return r;
    }
    let tx_opt = st.shutdown_tx.lock().unwrap().take();
    if let Some(tx) = tx_opt {
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            let _ = tx.send(());
        });
    }
    json_ok_no_store(json!({"stopping": true}))
}
