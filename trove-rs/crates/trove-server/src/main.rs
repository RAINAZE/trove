//! Trove native Rust HTTP server (`trove-server`), drop-in compatible with `src/m1-viewer/server.py`
//! plus v2 security (`X-Trove-Token`, strict `Host` check, `--review-token` read-only share mode),
//! custom `--state-dir` In-Place support, `preserve_subdirs` watch import, and `GET /api/events` SSE.

mod handlers;
mod mime;
mod state;

use axum::{
    extract::{DefaultBodyLimit, Request, State},
    http::{Method, StatusCode},
    middleware::{self, Next},
    response::Response,
    routing::{get, post},
    Router,
};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock, Weak};
use tokio::net::TcpListener;
use tokio::sync::{broadcast, oneshot};
use trove_core::platform::state_dir_default;
use trove_core::{is_valid_library_dir, Library, LibraryMode};
use trove_ingest::http_loopback::{
    MAX_COLLECT_ASSET_HTTP_BODY_BYTES, MAX_UPLOAD_HTTP_BODY_BYTES,
};
use trove_ingest::watch::{
    import_stable_watch_batch, WatchBatchHandler, WatchEngine, WatchImportBatch,
};
use trove_store::InPlaceOpenOptions;

use crate::handlers::*;
use crate::state::{
    authorize_request, host_allowed_for, looks_like_library_in, origin_allowed,
    review_route_allowed, route_requires_auth, AppState, AuthRole,
};

struct ServerWatchHandler {
    st: Weak<AppState>,
}

impl WatchBatchHandler for ServerWatchHandler {
    fn on_stable_batch(&self, batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String> {
        let Some(st) = self.st.upgrade() else {
            return Err("server shutting down".into());
        };
        if !st.write_enabled {
            return Err("只读模式下跳过监视导入".into());
        }
        let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let lib_path = st.lib.read().unwrap().path.clone();
        let rule_id = batch.rule.id.clone();
        let res = import_stable_watch_batch(
            &st.lib,
            &lib_path,
            &batch,
            Some(&st.journal_dir),
            false,
            &|| {},
        )?;
        if !res.imported_ids.is_empty() || res.meta_changed {
            if let Err(e) = st.refresh_items_and_meta(&res.imported_ids, res.meta_changed) {
                self.on_error(&rule_id, &batch.rule.dir, &format!("导入已提交，内存刷新失败。{e}"));
                return Ok(res.failed_paths);
            }
            st.emit_event(
                "watch_imported",
                json!({"ruleId": rule_id, "ids": res.imported_ids, "count": res.imported_ids.len()}),
            );
        }
        Ok(res.failed_paths)
    }

    fn on_error(&self, _rule_id: &str, _dir: &str, msg: &str) {
        if let Some(st) = self.st.upgrade() {
            if !st.quiet {
                eprintln!("[trove-server][watch] {msg}");
            }
        }
    }

    fn on_inplace_changes(
        &self,
        _root_dir: &Path,
        changed_paths: Vec<PathBuf>,
        full_scan: bool,
    ) -> Result<usize, String> {
        let Some(st) = self.st.upgrade() else {
            return Ok(0);
        };
        let str_paths: Vec<String> = changed_paths
            .into_iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        let _g = st.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let rep = {
            let mut w = st.lib.write().unwrap();
            if w.mode != LibraryMode::InPlace {
                return Ok(0);
            }
            w.reconcile_inplace(&str_paths, full_scan)?
        };
        st.sync_media_map();
        *st.library_json_cache.write().unwrap() = None;
        let changed = rep.added + rep.updated + rep.moved + rep.relinked + rep.restored + rep.missing;
        if changed > 0 {
            st.emit_event("inplace_reconciled", json!({"changed": changed}));
        }
        Ok(changed)
    }
}

async fn local_guard_mw(
    State(st): State<Arc<AppState>>,
    mut req: Request,
    next: Next,
) -> Response {
    let hdrs = req.headers();
    let host = hdrs.get("host").and_then(|v| v.to_str().ok());
    let extra_host = if st.review_token.is_some() {
        Some(st.bind_host.as_str())
    } else {
        None
    };
    if !host_allowed_for(host, extra_host) {
        return json_err(
            StatusCode::FORBIDDEN,
            "forbidden",
            "只服务本机地址：缺少或非法 Host 头（要求 127.0.0.1 / localhost / ::1）",
        );
    }
    let origin = hdrs.get("origin").and_then(|v| v.to_str().ok());
    let sfs = hdrs.get("sec-fetch-site").and_then(|v| v.to_str().ok());
    let strict_site = req.method() == Method::POST;
    if !origin_allowed(origin, sfs, st.port, strict_site) {
        return json_err(
            StatusCode::FORBIDDEN,
            "forbidden",
            "拒绝跨站请求：来源必须是本机页面或浏览器扩展",
        );
    }

    let path = req.uri().path().to_string();
    let role = authorize_request(
        req.headers(),
        req.uri().query(),
        st.api_token.as_deref(),
        st.review_token.as_deref(),
    );
    match role {
        AuthRole::Denied => {
            if route_requires_auth(&path) {
                return json_err(
                    StatusCode::UNAUTHORIZED,
                    "unauthorized",
                    "鉴权失败：缺少或错误的 X-Trove-Token",
                );
            }
        }
        AuthRole::ReviewReadOnly => {
            if !review_route_allowed(req.method(), &path) {
                return json_err(
                    StatusCode::FORBIDDEN,
                    "review_read_only",
                    "只读审片分享模式仅允许查看与预览接口，禁止写操作或敏感系统路由",
                );
            }
            req.extensions_mut().insert(AuthRole::ReviewReadOnly);
        }
        AuthRole::Full => {
            req.extensions_mut().insert(AuthRole::Full);
        }
    }

    next.run(req).await
}

fn resolve_default_assets_dir() -> PathBuf {
    for cand in [
        PathBuf::from("src/m1-viewer"),
        PathBuf::from("../src/m1-viewer"),
        PathBuf::from("../../src/m1-viewer"),
    ] {
        if cand.join("index.html").is_file() {
            return cand;
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for anc in exe.ancestors() {
            let cand = anc.join("src/m1-viewer");
            if cand.join("index.html").is_file() {
                return cand;
            }
        }
    }
    PathBuf::from("src/m1-viewer")
}

pub(crate) fn build_router(st: Arc<AppState>) -> Router {
    Router::new()
        .route("/", get(get_index))
        .route("/index.html", get(get_index))
        .route("/ui.html", get(get_index))
        .route("/assets/{*rel}", get(get_asset))
        .route("/api/health", get(get_health))
        .route("/api/library", get(get_library))
        .route("/api/events", get(get_events))
        .route("/api/groups", get(get_groups))
        .route("/api/items", get(get_items))
        .route("/api/export.csv", get(get_export_csv))
        .route("/api/item/{*id}", get(get_item))
        .route("/api/stats", get(get_stats))
        .route("/thumb/{id}", get(get_media_thumb))
        .route("/file/{id}", get(get_media_file))
        .route("/api/folders", get(get_folders))
        .route("/api/smartfolders", get(get_smartfolders))
        .route("/api/conditions/fields", get(get_condition_fields))
        .route("/api/duplicates", get(get_duplicates))
        .route("/api/trash", get(get_trash))
        .route("/api/savedfilters", get(get_savedfilters))
        .route("/api/tags", get(get_tags))
        .route("/api/missing", get(get_missing))
        .route("/api/libraries", get(get_libraries))
        .route("/api/fs", get(get_fs))
        .route("/api/cache", get(get_cache))
        .route("/api/capabilities", get(get_capabilities))
        .route("/api/actions", get(get_actions))
        .route("/api/journal", get(get_journal))
        .route("/api/semantic/status", get(get_semantic_status))
        .route("/api/face/status", get(get_face_status))
        .route("/api/face/people", get(get_face_people))
        .route("/api/face/item/{id}", get(get_face_item))
        .route("/api/face/setup/status", get(get_face_setup_status))
        .route("/api/snapshot/list", get(get_snapshot_list))
        .route("/api/watch/status", get(get_watch_status))
        .route("/atlas", get(get_atlas_webp))
        .route("/atlas.json", get(get_atlas_json))
        .route("/api/item/update", post(post_item_update))
        .route("/api/undo", post(post_undo))
        .route("/api/library/switch", post(post_library_switch))
        .route("/api/cache/clear", post(post_cache_clear))
        .route("/api/cache/prune", post(post_cache_prune))
        .route("/api/reveal", post(post_reveal))
        .route("/api/folder/create", post(post_folder_create))
        .route("/api/folder/rename", post(post_folder_rename))
        .route("/api/folder/delete", post(post_folder_delete))
        .route("/api/folder/move", post(post_folder_move))
        .route("/api/folder/sort", post(post_folder_sort))
        .route("/api/folder/order", post(post_folder_order))
        .route("/api/tag/rename", post(post_tag_rename))
        .route("/api/tag/merge", post(post_tag_merge))
        .route("/api/tag/delete", post(post_tag_delete))
        .route("/api/tag/set", post(post_tag_set))
        .route("/api/item/rename", post(post_item_rename))
        .route("/api/item/rename-batch", post(post_item_rename_batch))
        .route("/api/smartfolder/create", post(post_smartfolder_create))
        .route("/api/smartfolder/update", post(post_smartfolder_update))
        .route("/api/smartfolder/delete", post(post_smartfolder_delete))
        .route("/api/savedfilter/create", post(post_savedfilter_create))
        .route("/api/savedfilter/update", post(post_savedfilter_update))
        .route("/api/savedfilter/delete", post(post_savedfilter_delete))
        .route("/api/taggroup/create", post(post_taggroup_create))
        .route("/api/taggroup/update", post(post_taggroup_update))
        .route("/api/taggroup/delete", post(post_taggroup_delete))
        .route("/api/trash/empty", post(post_trash_empty))
        .route("/api/trash/purge", post(post_trash_purge))
        .route("/api/import", post(post_import))
        .route("/api/collect", post(post_collect))
        .route("/api/collect/check", post(post_collect_check))
        .route(
            "/api/collect/upload",
            post(post_collect_upload).layer(DefaultBodyLimit::max(MAX_UPLOAD_HTTP_BODY_BYTES)),
        )
        .route(
            "/api/collect/asset",
            post(post_collect_asset)
                .layer(DefaultBodyLimit::max(MAX_COLLECT_ASSET_HTTP_BODY_BYTES)),
        )
        .route("/api/watch/dirs", post(post_watch_dirs))
        .route("/api/watch/toggle", post(post_watch_toggle))
        .route("/api/action", post(post_action))
        .route("/api/dup/merge", post(post_dup_merge))
        .route("/api/shutdown", post(post_shutdown))
        .layer(DefaultBodyLimit::max(4 * 1024 * 1024))
        .layer(middleware::from_fn_with_state(st.clone(), local_guard_mw))
        .with_state(st)
}

fn server_usage() -> &'static str {
    concat!(
        "trove-server — Trove Native Rust HTTP/SSE Server\n",
        "\n",
        "Usage:\n",
        "  trove-server <LIB> [OPTIONS]\n",
        "  trove-server --lib <LIB> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>           Path to .trovelib, In-Place folder, or Eagle .library\n",
        "  --host <ADDR>          Bind host (default: 127.0.0.1)\n",
        "  --port <PORT>          Bind TCP port 0..=65535 (default: 8770)\n",
        "  --state-dir <DIR>      Override STATE_DIR (for In-Place libraries & caches)\n",
        "  --assets-dir <DIR>     Override static viewer assets directory\n",
        "  --token <SECRET>       Require X-Trove-Token / Bearer secret (env: TROVE_API_TOKEN)\n",
        "  --review-token <SEC>   Enable read-only review share token (env: TROVE_REVIEW_TOKEN)\n",
        "  --read-only            Disable all write endpoints\n",
        "  --inplace              Open a plain directory as an In-Place library\n",
        "  --no-generate          Disable on-demand thumbnail generation\n",
        "  --no-open              Do not auto-open browser (compatibility flag)\n",
        "  --quiet                Suppress startup and watch logs\n",
        "  -V, --version          Show version and exit\n",
        "  -h, --help             Show this help message and exit"
    )
}

#[derive(Debug, PartialEq, Eq)]
struct ServerCliConfig {
    lib_raw: String,
    host: String,
    port: u16,
    state_dir: Option<PathBuf>,
    assets_dir: Option<PathBuf>,
    read_only: bool,
    inplace: bool,
    generate_thumbs: bool,
    quiet: bool,
    api_token: Option<String>,
    review_token: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
enum ServerCliAction {
    Help,
    Version,
    Run(ServerCliConfig),
}

fn take_srv_flag_value<'a>(
    args: &'a [String],
    idx: &mut usize,
    flag: &str,
) -> Result<Option<&'a str>, String> {
    let arg = args[*idx].as_str();
    if arg == flag {
        if *idx + 1 < args.len() {
            *idx += 2;
            Ok(Some(args[*idx - 1].as_str()))
        } else {
            Err(format!("error: {flag} requires a value"))
        }
    } else if let Some(rest) = arg.strip_prefix(flag).and_then(|s| s.strip_prefix('=')) {
        if rest.is_empty() {
            Err(format!("error: {flag} requires a non-empty value"))
        } else {
            *idx += 1;
            Ok(Some(rest))
        }
    } else {
        Ok(None)
    }
}

fn parse_server_cli_args(
    args: &[String],
    env_api_token: Option<String>,
    env_review_token: Option<String>,
) -> Result<ServerCliAction, String> {
    let mut lib_pos: Option<String> = None;
    let mut lib_opt: Option<String> = None;
    let mut host = "127.0.0.1".to_string();
    let mut port: u16 = 8770;
    let mut state_dir: Option<PathBuf> = None;
    let mut assets_dir: Option<PathBuf> = None;
    let mut read_only = false;
    let mut inplace = false;
    let mut generate_thumbs = true;
    let mut quiet = false;
    let mut api_token = env_api_token
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let mut review_token = env_review_token
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut i = if args.is_empty() { 0 } else { 1 };
    while i < args.len() {
        let arg = args[i].as_str();
        match arg {
            "-h" | "--help" => return Ok(ServerCliAction::Help),
            "-V" | "--version" => return Ok(ServerCliAction::Version),
            "--read-only" => {
                read_only = true;
                i += 1;
            }
            "--inplace" => {
                inplace = true;
                i += 1;
            }
            "--no-generate" => {
                generate_thumbs = false;
                i += 1;
            }
            "--no-open" => {
                i += 1;
            }
            "--quiet" => {
                quiet = true;
                i += 1;
            }
            _ => {
                if let Some(v) = take_srv_flag_value(args, &mut i, "--lib")? {
                    lib_opt = Some(v.to_string());
                } else if let Some(v) = take_srv_flag_value(args, &mut i, "--host")? {
                    host = v.to_string();
                } else if let Some(v) = take_srv_flag_value(args, &mut i, "--port")? {
                    port = v
                        .parse::<u16>()
                        .map_err(|_| format!("error: invalid --port '{v}' (expected 0..=65535)"))?;
                } else if let Some(v) = take_srv_flag_value(args, &mut i, "--state-dir")? {
                    state_dir = Some(PathBuf::from(v));
                } else if let Some(v) = take_srv_flag_value(args, &mut i, "--assets-dir")? {
                    assets_dir = Some(PathBuf::from(v));
                } else if let Some(v) = take_srv_flag_value(args, &mut i, "--token")? {
                    let t = v.trim().to_string();
                    api_token = (!t.is_empty()).then_some(t);
                } else if let Some(v) = take_srv_flag_value(args, &mut i, "--review-token")? {
                    let t = v.trim().to_string();
                    review_token = (!t.is_empty()).then_some(t);
                } else if !arg.starts_with('-') && lib_pos.is_none() {
                    lib_pos = Some(arg.to_string());
                    i += 1;
                } else {
                    return Err(format!("error: unknown argument '{arg}'"));
                }
            }
        }
    }

    let Some(lib_raw) = lib_opt.or(lib_pos) else {
        return Err("error: missing library path".to_string());
    };
    Ok(ServerCliAction::Run(ServerCliConfig {
        lib_raw,
        host,
        port,
        state_dir,
        assets_dir,
        read_only,
        inplace,
        generate_thumbs,
        quiet,
        api_token,
        review_token,
    }))
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let cfg = match parse_server_cli_args(
        &args,
        std::env::var("TROVE_API_TOKEN").ok(),
        std::env::var("TROVE_REVIEW_TOKEN").ok(),
    ) {
        Ok(ServerCliAction::Help) => {
            println!("{}", server_usage());
            return;
        }
        Ok(ServerCliAction::Version) => {
            println!("{}", env!("CARGO_PKG_VERSION"));
            return;
        }
        Ok(ServerCliAction::Run(c)) => c,
        Err(msg) => {
            eprintln!("{msg}\n\n{}", server_usage());
            std::process::exit(2);
        }
    };

    let ServerCliConfig {
        lib_raw,
        host,
        port,
        state_dir,
        assets_dir,
        read_only,
        inplace,
        generate_thumbs,
        quiet,
        api_token,
        review_token,
    } = cfg;
    let sdir = state_dir.unwrap_or_else(|| state_dir_default(None));
    let lib_p = Path::new(&lib_raw);
    if !looks_like_library_in(lib_p, &sdir) && !(inplace && lib_p.is_dir()) {
        eprintln!("[trove-server] invalid library: {lib_raw}");
        std::process::exit(2);
    }

    let idx_dir = sdir.join("libindex");
    let thumb_dir = sdir.join("thumbcache");
    let jdir = lib_p
        .canonicalize()
        .ok()
        .and_then(|c| c.parent().map(|p| p.join("m2-journal")))
        .unwrap_or_else(|| sdir.join("journal"));
    let assets_root = assets_dir.unwrap_or_else(resolve_default_assets_dir);

    let open_res = if inplace && !is_valid_library_dir(lib_p) {
        Library::open_inplace(lib_p, &sdir, &InPlaceOpenOptions::default())
    } else {
        Library::open_auto(lib_p, Some(&sdir), Some(&idx_dir))
    };
    let mut lib = match open_res {
        Ok(l) => l,
        Err(e) => {
            eprintln!("[trove-server] failed to open library: {e}");
            std::process::exit(1);
        }
    };
    if !lib.cache_hit {
        let _ = lib.write_index_cache();
    }
    AppState::sync_legacy_vault_folders(&mut lib, &sdir);
    let media_map = AppState::build_media_map(&lib);

    let listener = TcpListener::bind((host.as_str(), port))
        .await
        .unwrap_or_else(|e| {
            eprintln!("[trove-server] failed to bind {host}:{port}: {e}");
            std::process::exit(1);
        });
    let bound_port = listener.local_addr().map(|a| a.port()).unwrap_or(port);

    let lib_init_path = lib.path.clone();
    let lib_init_mode = lib.mode;
    let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
    let (events_tx, _) = broadcast::channel(128);
    let st = Arc::new(AppState {
        lib: RwLock::new(lib),
        media_map: RwLock::new(media_map),
        write_mutex: Mutex::new(()),
        asset_cache: RwLock::new(HashMap::new()),
        write_state_cache: RwLock::new(None),
        library_json_cache: RwLock::new(None),
        state_dir: sdir.clone(),
        assets_root,
        journal_dir: jdir,
        index_cache_dir: idx_dir,
        thumb_cache_dir: thumb_dir,
        library_file: None,
        write_enabled: !read_only,
        quiet,
        generate_thumbs,
        port: bound_port,
        bind_host: host.clone(),
        api_token,
        review_token,
        events_tx,
        shutdown_tx: Mutex::new(Some(shutdown_tx)),
        watch_engine: Mutex::new(None),
        collected_urls: Mutex::new(HashMap::new()),
    });
    {
        let mut eng = WatchEngine::new(
            sdir,
            Arc::new(ServerWatchHandler {
                st: Arc::downgrade(&st),
            }),
        );
        eng.bind_library_with_mode(Some(lib_init_path), Some(lib_init_mode));
        *st.watch_engine.lock().unwrap() = Some(eng);
    }
    if !quiet {
        eprintln!(
            "[trove-server] http://{}:{}/ ({} items)",
            host,
            bound_port,
            st.lib.read().unwrap().records.len()
        );
    }

    let app = build_router(st.clone());

    let shutdown_fut = async move {
        let ctrl_c = async {
            let _ = tokio::signal::ctrl_c().await;
        };
        tokio::select! {
            _ = shutdown_rx => {}
            _ = ctrl_c => {}
        }
    };

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_fut)
        .await
        .unwrap();

    if let Ok(mut wg) = st.watch_engine.lock() {
        if let Some(mut eng) = wg.take() {
            eng.stop();
        }
    }

    let mut l = st.lib.write().unwrap();
    if !l.cache_written {
        let _ = l.write_index_cache();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;
    use trove_ingest::watch::{WatchMode, WatchRule};

    fn unique_tmp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = std::env::temp_dir().join(format!(
            "trove_srv_{tag}_{}_{nanos}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        p
    }

    async fn http_raw(port: u16, req: &str) -> (u16, String) {
        let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        s.write_all(req.as_bytes()).await.unwrap();
        let mut buf = Vec::new();
        s.read_to_end(&mut buf).await.unwrap();
        let text = String::from_utf8_lossy(&buf).into_owned();
        let code = text
            .lines()
            .next()
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|c| c.parse::<u16>().ok())
            .unwrap_or(0);
        (code, text)
    }

    fn build_test_state(
        mut lib: Library,
        sdir: PathBuf,
        port: u16,
        api_token: Option<String>,
        review_token: Option<String>,
    ) -> Arc<AppState> {
        AppState::sync_legacy_vault_folders(&mut lib, &sdir);
        let media_map = AppState::build_media_map(&lib);
        let (shutdown_tx, _shutdown_rx) = oneshot::channel();
        let (events_tx, _) = broadcast::channel(64);
        Arc::new(AppState {
            lib: RwLock::new(lib),
            media_map: RwLock::new(media_map),
            write_mutex: Mutex::new(()),
            asset_cache: RwLock::new(HashMap::new()),
            write_state_cache: RwLock::new(None),
            library_json_cache: RwLock::new(None),
            state_dir: sdir.clone(),
            assets_root: sdir.join("assets"),
            journal_dir: sdir.join("journal"),
            index_cache_dir: sdir.join("libindex"),
            thumb_cache_dir: sdir.join("thumbcache"),
            library_file: None,
            write_enabled: true,
            quiet: true,
            generate_thumbs: false,
            port,
            bind_host: "127.0.0.1".into(),
            api_token,
            review_token,
            events_tx,
            shutdown_tx: Mutex::new(Some(shutdown_tx)),
            watch_engine: Mutex::new(None),
            collected_urls: Mutex::new(HashMap::new()),
        })
    }

    #[test]
    fn host_allowed_rejects_missing_empty_and_foreign_hosts() {
        assert!(!crate::state::host_allowed(None));
        assert!(!crate::state::host_allowed(Some("")));
        assert!(!crate::state::host_allowed(Some("   ")));
        assert!(!crate::state::host_allowed(Some("evil.example:8770")));
        assert!(!crate::state::host_allowed(Some("192.168.1.9:8770")));
        assert!(crate::state::host_allowed(Some("127.0.0.1:8770")));
        assert!(crate::state::host_allowed(Some("localhost:8770")));
        assert!(crate::state::host_allowed(Some("[::1]:8770")));
    }

    #[tokio::test]
    async fn server_v2_custom_state_dir_inplace_writes_auth_review_mode_and_sse() {
        let base = unique_tmp_dir("v2_all");
        let ip_root = base.join("Photos");
        let custom_state = base.join("custom_state");
        std::fs::create_dir_all(ip_root.join("Trip")).unwrap();
        std::fs::create_dir_all(&custom_state).unwrap();
        std::fs::write(
            ip_root.join("Trip/shot.svg"),
            r##"<svg viewBox="0 0 64 64"></svg>"##,
        )
        .unwrap();

        let lib = Library::open_inplace(&ip_root, &custom_state, &InPlaceOpenOptions::default())
            .unwrap();
        let item_id = lib.records[0].id.clone();

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let st = build_test_state(
            lib,
            custom_state.clone(),
            port,
            Some("admin-tok-999".into()),
            Some("review-tok-123".into()),
        );
        let app = build_router(st.clone());
        let srv_handle = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        // 1. Missing Host header -> 403 Forbidden
        let (c_nohost, _) = http_raw(port, "GET /api/library HTTP/1.0\r\n\r\n").await;
        assert_eq!(c_nohost, 403);

        // 2. Missing X-Trove-Token -> 401 Unauthorized
        let (c_noauth, _) = http_raw(
            port,
            &format!("GET /api/library HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_noauth, 401);

        // 3. Review token -> read-only share mode works for GET /api/library + /api/items, blocks writes & /api/fs
        let (c_rev_lib, body_rev_lib) = http_raw(
            port,
            &format!("GET /api/library?review_token=review-tok-123 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_rev_lib, 200, "body: {body_rev_lib}");
        assert!(body_rev_lib.contains("\"reviewMode\":true"));

        let (c_rev_fs, _) = http_raw(
            port,
            &format!("GET /api/fs HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: review-tok-123\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_rev_fs, 403);

        let rev_post_body = r#"{"name":"Illegal"}"#;
        let (c_rev_post, _) = http_raw(
            port,
            &format!(
                "POST /api/folder/create HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: review-tok-123\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{rev_post_body}",
                rev_post_body.len()
            ),
        )
        .await;
        assert_eq!(c_rev_post, 403);

        // 4. Open SSE stream (`GET /api/events`) and verify initial `connected` + live mutation event!
        let mut sse_stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        sse_stream
            .write_all(
                format!(
                    "GET /api/events?token=admin-tok-999 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: text/event-stream\r\n\r\n"
                )
                .as_bytes(),
            )
            .await
            .unwrap();
        let mut sse_buf = vec![0u8; 4096];
        let n1 = tokio::time::timeout(
            std::time::Duration::from_secs(3),
            sse_stream.read(&mut sse_buf),
        )
        .await
        .unwrap()
        .unwrap();
        let first_chunk = String::from_utf8_lossy(&sse_buf[..n1]).into_owned();
        assert!(
            first_chunk.contains("text/event-stream") && first_chunk.contains("event: connected"),
            "unexpected SSE init: {first_chunk}"
        );

        // 5. Custom --state-dir In-Place writes via admin token MUST ALL SUCCEED (no default state-dir bug!)
        let f_body = r#"{"name":"VirtualCurated"}"#;
        let (c_fc, b_fc) = http_raw(
            port,
            &format!(
                "POST /api/folder/create HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: admin-tok-999\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{f_body}",
                f_body.len()
            ),
        )
        .await;
        assert_eq!(c_fc, 200, "folder create on custom --state-dir InPlace failed: {b_fc}");

        // SSE stream should receive the `folders_updated` event!
        let n2 = tokio::time::timeout(
            std::time::Duration::from_secs(3),
            sse_stream.read(&mut sse_buf),
        )
        .await
        .unwrap()
        .unwrap();
        let ev_chunk = String::from_utf8_lossy(&sse_buf[..n2]).into_owned();
        assert!(
            ev_chunk.contains("event: folders_updated"),
            "missing folders_updated SSE event: {ev_chunk}"
        );

        let tag_body = json!({"id": item_id, "tags": ["curated", "in-place"]}).to_string();
        let (c_ts, b_ts) = http_raw(
            port,
            &format!(
                "POST /api/tag/set HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: admin-tok-999\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{tag_body}",
                tag_body.len()
            ),
        )
        .await;
        assert_eq!(c_ts, 200, "tag set failed: {b_ts}");

        let ren_body = json!({"id": item_id, "name": "HeroShot"}).to_string();
        let (c_rn, b_rn) = http_raw(
            port,
            &format!(
                "POST /api/item/rename HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: admin-tok-999\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{ren_body}",
                ren_body.len()
            ),
        )
        .await;
        assert_eq!(c_rn, 200, "item alias rename failed: {b_rn}");
        // In-Place safety redline: disk filename MUST remain untouched!
        assert!(ip_root.join("Trip/shot.svg").is_file());

        let sf_body = r#"{"name":"CuratedFilter","rule":{"tag":"curated"}}"#;
        let (c_sf, b_sf) = http_raw(
            port,
            &format!(
                "POST /api/savedfilter/create HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: admin-tok-999\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{sf_body}",
                sf_body.len()
            ),
        )
        .await;
        assert_eq!(c_sf, 200, "savedfilter create failed: {b_sf}");

        let (c_gsf, b_gsf) = http_raw(
            port,
            &format!("GET /api/savedfilters HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: admin-tok-999\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_gsf, 200);
        assert!(b_gsf.contains("CuratedFilter"), "missing saved filter: {b_gsf}");

        let (c_tr, _) = http_raw(
            port,
            &format!("GET /api/trash HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: admin-tok-999\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_tr, 200);

        // 6. Streaming file endpoint (`GET /file/{id}` full + `Range: bytes=0-9` 206 + 416)
        let (c_f_full, b_f_full) = http_raw(
            port,
            &format!("GET /file/{item_id} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: review-tok-123\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_f_full, 200, "full stream failed: {b_f_full}");
        assert!(b_f_full.contains("<svg viewBox=\"0 0 64 64\"></svg>"));

        let (c_f_rng, b_f_rng) = http_raw(
            port,
            &format!("GET /file/{item_id} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: review-tok-123\r\nRange: bytes=0-9\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_f_rng, 206, "range stream failed: {b_f_rng}");
        assert!(b_f_rng.contains("content-length: 10") || b_f_rng.contains("Content-Length: 10"));
        assert!(b_f_rng.ends_with("<svg viewB"));

        let (c_f_416, _) = http_raw(
            port,
            &format!("GET /file/{item_id} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: review-tok-123\r\nRange: bytes=9999-\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_f_416, 416);

        srv_handle.abort();
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn server_watch_handler_honors_preserve_subdirs() {
        let base = unique_tmp_dir("watch_subdirs");
        let lib_dir = base.join("WatchLib.trovelib");
        let watch_dir = base.join("Inbox");
        let nested = watch_dir.join("ClientA").join("Drafts");
        std::fs::create_dir_all(&nested).unwrap();
        let f1 = nested.join("art1.svg");
        std::fs::write(&f1, r##"<svg viewBox="0 0 32 32"></svg>"##).unwrap();

        let _store = trove_store::Store::create_managed(&lib_dir, "WatchLib").unwrap();
        let lib = Library::open_managed_v1(&lib_dir).unwrap();
        let st = build_test_state(lib, base.join("state"), 0, None, None);
        let handler = ServerWatchHandler {
            st: Arc::downgrade(&st),
        };
        let batch = WatchImportBatch {
            rule: WatchRule {
                id: "rule-1".into(),
                dir: watch_dir.to_string_lossy().into_owned(),
                enabled: true,
                mode: WatchMode::Copy,
                folder_id: None,
                preserve_subdirs: true,
                auto_tags: vec!["inbox".into()],
                import_existing: false,
                library_id: None,
            },
            files: vec![f1],
        };
        let failed = handler.on_stable_batch(batch).unwrap();
        assert!(failed.is_empty());

        let rlib = st.lib.read().unwrap();
        assert_eq!(rlib.records.len(), 1);
        let names: HashSet<&str> = rlib.flat_folders.iter().map(|f| f.name.as_str()).collect();
        assert!(names.contains("ClientA") && names.contains("Drafts"), "folders: {names:?}");
        let drafts_id = rlib
            .flat_folders
            .iter()
            .find(|f| f.name == "Drafts")
            .unwrap()
            .id
            .clone();
        assert!(rlib.records[0].folders.contains(&drafts_id));

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1a_server_cli_arg_validation() {
        let s = |xs: &[&str]| xs.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert_eq!(
            parse_server_cli_args(&s(&["trove-server", "--help"]), None, None),
            Ok(ServerCliAction::Help)
        );
        assert_eq!(
            parse_server_cli_args(&s(&["trove-server", "-h"]), None, None),
            Ok(ServerCliAction::Help)
        );
        assert_eq!(
            parse_server_cli_args(&s(&["trove-server", "--version"]), None, None),
            Ok(ServerCliAction::Version)
        );
        // Unknown flag rejected
        let err_unk = parse_server_cli_args(
            &s(&["trove-server", "/tmp/a.trovelib", "--unknown-flag"]),
            None,
            None,
        )
        .unwrap_err();
        assert!(err_unk.contains("unknown argument"), "{err_unk}");
        // Invalid --port rejected
        let err_port = parse_server_cli_args(
            &s(&["trove-server", "/tmp/a.trovelib", "--port", "99999"]),
            None,
            None,
        )
        .unwrap_err();
        assert!(err_port.contains("invalid --port"), "{err_port}");
        let err_port2 = parse_server_cli_args(
            &s(&["trove-server", "/tmp/a.trovelib", "--port=abc"]),
            None,
            None,
        )
        .unwrap_err();
        assert!(err_port2.contains("invalid --port"), "{err_port2}");
        // Valid configuration parses cleanly
        let ok = parse_server_cli_args(
            &s(&[
                "trove-server",
                "--lib",
                "/tmp/a.trovelib",
                "--port",
                "9123",
                "--read-only",
            ]),
            None,
            None,
        )
        .unwrap();
        match ok {
            ServerCliAction::Run(cfg) => {
                assert_eq!(cfg.lib_raw, "/tmp/a.trovelib");
                assert_eq!(cfg.port, 9123);
                assert!(cfg.read_only);
            }
            other => panic!("expected Run, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn wave1a_server_health_and_collect_parity() {
        let base = unique_tmp_dir("collect_parity");
        let lib_dir = base.join("CollectParity.trovelib");
        let state_dir = base.join("state");
        std::fs::create_dir_all(&state_dir).unwrap();
        let _store = trove_store::Store::create_managed(&lib_dir, "CollectParity").unwrap();
        drop(_store);

        let lib = Library::open_managed_v1(&lib_dir).unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let st = build_test_state(lib, state_dir, port, Some("tok-123".into()), None);
        let app = build_router(st.clone());
        let srv_handle = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        // 1. GET /api/health works without auth token (for browser extension discovery, hiding library info)
        let (c_h, b_h) = http_raw(
            port,
            &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_h, 200, "health failed: {b_h}");
        assert!(b_h.contains("\"engine\":\"trove-server\""), "{b_h}");
        assert!(b_h.contains("\"collect_check\"") && b_h.contains("\"collect_upload\"") && b_h.contains("\"collect_asset\""), "{b_h}");
        assert!(b_h.contains("\"tokenRequired\":true"), "{b_h}");
        assert!(b_h.contains("\"authenticated\":false"), "{b_h}");

        // With token, GET /api/health reports authenticated=true and library metadata
        let (c_ha, b_ha) = http_raw(
            port,
            &format!("GET /api/health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: tok-123\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_ha, 200, "authed health failed: {b_ha}");
        assert!(b_ha.contains("\"authenticated\":true"), "{b_ha}");
        assert!(b_ha.contains("\"libraryKind\":\"trove_managed\""), "{b_ha}");

        // 2. POST /api/collect/asset creates a virtual bookmark asset
        let asset_body = json!({
            "kind": "web_bookmark",
            "name": "Reference Site",
            "url": "https://example.org/design-system",
            "tags": ["web"]
        })
        .to_string();
        let (c_ca, b_ca) = http_raw(
            port,
            &format!(
                "POST /api/collect/asset HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: tok-123\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{asset_body}",
                asset_body.len()
            ),
        )
        .await;
        assert_eq!(c_ca, 200, "collect/asset failed: {b_ca}");
        assert!(b_ca.contains("\"status\":\"success\""), "{b_ca}");

        // 3. POST /api/collect/upload uploads base64 PNG and records pageUrl
        let png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC";
        let page_url = "https://example.org/gallery";
        let up_body = json!({
            "filename": "hero.png",
            "dataBase64": png_b64,
            "pageUrl": page_url,
            "tags": ["clip"]
        })
        .to_string();
        let (c_up, b_up) = http_raw(
            port,
            &format!(
                "POST /api/collect/upload HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: tok-123\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{up_body}",
                up_body.len()
            ),
        )
        .await;
        assert_eq!(c_up, 200, "collect/upload failed: {b_up}");
        assert!(b_up.contains("\"status\":\"success\"") && b_up.contains("\"count\":1"), "{b_up}");

        // 4. POST /api/collect/check recognizes both the uploaded pageUrl and the bookmark URL
        let chk_body = json!({
            "urls": [
                page_url,
                "https://example.org/design-system",
                "https://example.org/not-in-library"
            ]
        })
        .to_string();
        let (c_chk, b_chk) = http_raw(
            port,
            &format!(
                "POST /api/collect/check HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: tok-123\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{chk_body}",
                chk_body.len()
            ),
        )
        .await;
        assert_eq!(c_chk, 200, "collect/check failed: {b_chk}");
        assert!(b_chk.contains(page_url), "expected uploaded URL match: {b_chk}");
        assert!(
            b_chk.contains("https://example.org/design-system"),
            "expected bookmark URL match: {b_chk}"
        );
        assert!(!b_chk.contains("not-in-library"), "{b_chk}");

        srv_handle.abort();
        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn server_vault_and_no_mcp_full_isolation_xss_headers_range_and_readonly_guards() {
        let base = unique_tmp_dir("sec_p0_p1");
        let lib_dir = base.join("Sec.trovelib");
        let sdir = base.join("state");
        std::fs::create_dir_all(&sdir).unwrap();
        let _store = trove_store::Store::create_managed(&lib_dir, "Sec").unwrap();

        // Create Public and Vault folders
        let f_pub = trove_write::actions::run_action(
            "folder.create",
            &lib_dir,
            Some(json!({"name": "Public"}).as_object().unwrap()),
            false,
        )
        .unwrap()["result"]["id"]
            .as_str()
            .unwrap()
            .to_string();
        let f_vault = trove_write::actions::run_action(
            "folder.create",
            &lib_dir,
            Some(json!({"name": "TopSecretVault"}).as_object().unwrap()),
            false,
        )
        .unwrap()["result"]["id"]
            .as_str()
            .unwrap()
            .to_string();

        // Create sample assets: public HTML, public SVG, public PNG, vault duplicate PNG
        let html_file = base.join("page.html");
        let svg_file = base.join("vec.svg");
        let png_pub = base.join("pub.png");
        let png_vault = base.join("secret.png");
        let png_bytes = vec![0x89u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];
        // Make png_bytes >= 1024 bytes so exact duplicate check sees them if unfiltered
        let mut big_png = png_bytes.clone();
        big_png.resize(2048, 0x42);
        std::fs::write(&html_file, b"<html><body><script>alert(1)</script></body></html>").unwrap();
        std::fs::write(&svg_file, b"<svg xmlns='http://www.w3.org/2000/svg'><rect/></svg>").unwrap();
        std::fs::write(&png_pub, &big_png).unwrap();
        std::fs::write(&png_vault, &big_png).unwrap();

        let id_html = trove_write::actions::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [html_file.to_string_lossy()], "folder_id": &f_pub, "tags": ["pub_tag"]}).as_object().unwrap()),
            false,
        ).unwrap()["ids"][0].as_str().unwrap().to_string();
        let id_svg = trove_write::actions::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [svg_file.to_string_lossy()], "folder_id": &f_pub, "tags": ["pub_tag"]}).as_object().unwrap()),
            false,
        ).unwrap()["ids"][0].as_str().unwrap().to_string();
        let id_pub = trove_write::actions::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [png_pub.to_string_lossy()], "folder_id": &f_pub, "tags": ["pub_tag"]}).as_object().unwrap()),
            false,
        ).unwrap()["ids"][0].as_str().unwrap().to_string();
        let id_vault = trove_write::actions::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [png_vault.to_string_lossy()], "folder_id": &f_vault, "tags": ["vault_only_tag"]}).as_object().unwrap()),
            false,
        ).unwrap()["ids"][0].as_str().unwrap().to_string();

        // Mark f_vault as Private Vault in workflow_kv
        {
            let mut st = trove_store::Store::open_managed(&lib_dir).unwrap();
            st.workflow_mutate_json(
                "vault_folders.set",
                &json!({"folderIds": [&f_vault]}).to_string(),
            )
            .unwrap();
        }

        let lib = Library::open_auto(&lib_dir, Some(&sdir), None).unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut st = Arc::try_unwrap(build_test_state(
            lib,
            sdir.clone(),
            port,
            Some("adm-tok".into()),
            Some("rev-tok".into()),
        ))
        .ok()
        .unwrap();
        st.write_enabled = false; // test --read-only guards too
        let st = Arc::new(st);
        let app = build_router(st.clone());
        let srv_handle = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        // 1. Vault isolation across /api/library, /api/items, /api/item/{id}, /api/stats,
        //    /api/folders, /api/tags, /api/duplicates, /file/{id}, /thumb/{id}
        for (path, desc) in [
            ("/api/library", "library"),
            ("/api/items", "items"),
            ("/api/folders", "folders"),
            ("/api/tags", "tags"),
            ("/api/stats", "stats"),
            ("/api/duplicates?mode=exact&minSize=1", "duplicates exact"),
            ("/api/duplicates?mode=similar&minSize=1", "duplicates similar"),
        ] {
            let (code, body) = http_raw(
                port,
                &format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Review-Token: rev-tok\r\nConnection: close\r\n\r\n"),
            )
            .await;
            if path.starts_with("/api/duplicates") {
                // Review mode blocks /api/duplicates, test with admin token instead
                let (c2, b2) = http_raw(
                    port,
                    &format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nConnection: close\r\n\r\n"),
                )
                .await;
                assert_eq!(c2, 200, "{desc} failed: {b2}");
                assert!(!b2.contains(&id_vault), "{desc} leaked vault item id: {b2}");
                assert!(!b2.contains("TopSecretVault"), "{desc} leaked vault folder: {b2}");
                assert!(!b2.contains("vault_only_tag"), "{desc} leaked vault tag: {b2}");
            } else {
                assert_eq!(code, 200, "{desc} failed: {body}");
                assert!(!body.contains(&id_vault), "{desc} leaked vault item id: {body}");
                assert!(!body.contains(&f_vault), "{desc} leaked vault folder id: {body}");
                assert!(!body.contains("TopSecretVault"), "{desc} leaked vault folder name: {body}");
                assert!(!body.contains("vault_only_tag"), "{desc} leaked vault tag: {body}");
            }
        }

        // Direct item / file / thumb fetch on vault item MUST 404
        for path in [
            format!("/api/item/{id_vault}"),
            format!("/file/{id_vault}"),
            format!("/thumb/{id_vault}"),
        ] {
            let (code, body) = http_raw(
                port,
                &format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nConnection: close\r\n\r\n"),
            )
            .await;
            assert_eq!(code, 404, "{path} must 404 for vault item: {body}");
        }

        // 2. /file/{id} Stored XSS headers on HTML & SVG, but NOT attachment on PNG
        for (iid, kind) in [(&id_html, "html"), (&id_svg, "svg")] {
            let (code, resp) = http_raw(
                port,
                &format!("GET /file/{iid} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nConnection: close\r\n\r\n"),
            )
            .await;
            assert_eq!(code, 200, "{kind} file fetch failed: {resp}");
            let low = resp.to_ascii_lowercase();
            assert!(
                low.contains("content-security-policy: sandbox; default-src 'none'"),
                "{kind} missing CSP sandbox header: {resp}"
            );
            assert!(
                low.contains("content-disposition: attachment"),
                "{kind} missing attachment header: {resp}"
            );
        }
        let (c_png, r_png) = http_raw(
            port,
            &format!("GET /file/{id_pub} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_png, 200);
        assert!(
            !r_png.to_ascii_lowercase().contains("content-disposition: attachment"),
            "normal PNG should remain inline: {r_png}"
        );

        // 3. Range: bytes=-0 MUST return 416 Range Not Satisfiable (zero underflow panic!)
        let (c_rng, r_rng) = http_raw(
            port,
            &format!("GET /file/{id_pub} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nRange: bytes=-0\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_rng, 416, "Range: bytes=-0 must return 416: {r_rng}");

        // Valid suffix range Range: bytes=-4 returns 206 with 4 bytes
        let (c_rng_ok, r_rng_ok) = http_raw(
            port,
            &format!("GET /file/{id_pub} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nRange: bytes=-4\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert_eq!(c_rng_ok, 206, "valid suffix range must return 206: {r_rng_ok}");

        // 4. --read-only MUST block post_watch_dirs, post_watch_toggle, post_library_switch, post_shutdown
        for (path, payload) in [
            ("/api/watch/dirs", r#"{"dir":"/tmp"}"#),
            ("/api/watch/toggle", r#"{"enabled":true}"#),
            ("/api/library/switch", r#"{"path":"/tmp"}"#),
            ("/api/shutdown", r#"{}"#),
        ] {
            let (code, body) = http_raw(
                port,
                &format!(
                    "POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trove-Token: adm-tok\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
                    payload.len()
                ),
            )
            .await;
            assert_eq!(code, 403, "{path} must be 403 in --read-only mode: {body}");
            assert!(body.contains("read_only"), "{path} expected read_only error: {body}");
        }

        // 5. EagleLegacy STATE_DIR/vault-folders/ isolation check
        let legacy_dir = base.join("LegacyVault.library");
        std::fs::create_dir_all(legacy_dir.join("images/LEGSEC0000001.info")).unwrap();
        std::fs::write(
            legacy_dir.join("metadata.json"),
            json!({
                "folders": [{"id": "F_LEG_VAULT", "name": "LegacySecret", "children": []}],
                "smartFolders": [],
                "quickAccess": [],
                "tagsGroups": [],
                "modificationTime": 1700000000000i64,
                "applicationVersion": "3.0.0"
            })
            .to_string(),
        )
        .unwrap();
        std::fs::write(
            legacy_dir.join("images/LEGSEC0000001.info/pic.png"),
            b"\x89PNG\r\n\x1a\n",
        )
        .unwrap();
        std::fs::write(
            legacy_dir.join("images/LEGSEC0000001.info/metadata.json"),
            json!({
                "id": "LEGSEC0000001",
                "name": "pic",
                "ext": "png",
                "size": 8,
                "btime": 1700000000000i64,
                "mtime": 1700000000000i64,
                "folders": ["F_LEG_VAULT"],
                "tags": ["leg_secret"],
                "isDeleted": false
            })
            .to_string(),
        )
        .unwrap();
        let legacy_key = trove_core::platform::stable_library_key_in(&sdir, &legacy_dir);
        std::fs::create_dir_all(sdir.join("vault-folders")).unwrap();
        std::fs::write(
            sdir.join("vault-folders").join(format!("{legacy_key}.json")),
            r#"["F_LEG_VAULT"]"#,
        )
        .unwrap();
        let mut legacy_lib = Library::open(&legacy_dir, None).unwrap();
        AppState::sync_legacy_vault_folders(&mut legacy_lib, &sdir);
        assert!(!legacy_lib.is_folder_mcp_visible("F_LEG_VAULT"));
        assert!(legacy_lib.is_rec_mcp_hidden(&legacy_lib.records[0]));
        assert!(AppState::build_media_map(&legacy_lib).is_empty());

        srv_handle.abort();
        let _ = std::fs::remove_dir_all(&base);
    }
}
