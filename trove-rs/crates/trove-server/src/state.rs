//! Server application state, lock-free media index, static asset cache, auth/review guards,
//! SSE broadcast hub, and path security guards — aligned with `src/m1-viewer/viewer_context.py`.

use axum::http::{HeaderMap, Method};
use bytes::Bytes;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, RwLock};
use std::time::Instant;
use tokio::sync::{broadcast, oneshot};
use trove_core::cache::stat_mtime_ns;
use trove_core::net_guard::{
    ct_eq, loopback_host_allowed, origin_sec_fetch_allowed, OriginPolicy,
};
use trove_core::platform::{
    norm_path_str, path_is_inside, stable_library_key_in, state_dir_default,
};
use trove_core::{is_valid_library_dir, Library, LibraryMode};
use trove_ingest::watch::WatchEngine;
use trove_store::{probe_library, InPlaceOpenOptions, LibraryKind};
use trove_write::atomic::{atomic_write_json, jload, now_ms};
use trove_write::guard::ensure_writable_for_lib;
use trove_write::journal::eagle_open_library;

pub const ALLOWED_WIDTHS: &[u32] = &[160, 320, 640, 1280, 2560];
pub const RECENT_LIMIT: usize = 8;

#[derive(Clone, Debug)]
pub struct ServerEvent {
    pub event: String,
    pub data: Value,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AuthRole {
    Full,
    ReviewReadOnly,
    Denied,
}

#[derive(Clone)]
pub struct CachedAsset {
    pub mtime_ns: i128,
    pub size: u64,
    pub data: Bytes,
    pub etag: String,
}

#[derive(Clone)]
pub struct MediaEntry {
    pub thumb: Option<PathBuf>,
    pub original: Option<PathBuf>,
}

pub struct AppState {
    pub lib: RwLock<Library>,
    /// Lock-free (separate from heavy mutations) fast media map updated on reindex/switch.
    pub media_map: RwLock<HashMap<String, MediaEntry>>,
    pub write_mutex: Mutex<()>,
    pub asset_cache: RwLock<HashMap<PathBuf, CachedAsset>>,
    pub write_state_cache: RwLock<Option<(Instant, String, bool, bool, Option<String>)>>,
    pub library_json_cache: RwLock<Option<(String, u64, bool, bool, String, Bytes)>>,
    pub state_dir: PathBuf,
    pub assets_root: PathBuf,
    pub journal_dir: PathBuf,
    pub index_cache_dir: PathBuf,
    pub thumb_cache_dir: PathBuf,
    pub library_file: Option<PathBuf>,
    pub write_enabled: bool,
    #[allow(dead_code)]
    pub quiet: bool,
    pub generate_thumbs: bool,
    pub port: u16,
    pub bind_host: String,
    pub api_token: Option<String>,
    pub review_token: Option<String>,
    pub events_tx: broadcast::Sender<ServerEvent>,
    pub shutdown_tx: Mutex<Option<oneshot::Sender<()>>>,
    pub watch_engine: Mutex<Option<WatchEngine>>,
    /// Per-library ledger of `(source_cdn_url -> item_id)` persisted in `workflow_kv`.
    pub collected_urls: Mutex<HashMap<PathBuf, HashMap<String, String>>>,
}

fn legacy_fnv64_library_key(path: &Path) -> String {
    let std = path.to_string_lossy();
    let mut h1: u64 = 0xcbf29ce484222325;
    let mut h2: u64 = 0x84222325cbf29ce4;
    for byte in std.as_bytes() {
        h1 ^= *byte as u64;
        h1 = h1.wrapping_mul(0x100000001b3);
        h2 = h2.wrapping_mul(0x100000001b3);
        h2 ^= (*byte as u64).wrapping_add(0x9e3779b9);
    }
    let stem_raw = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("library")
        .replace('/', "_");
    let stem: String = stem_raw.chars().take(24).collect();
    format!("{stem}_{:08x}{:08x}", h1 & 0xffff_ffff, h2 & 0xffff_ffff)
}

fn sanitize_vault_key(raw: &str) -> String {
    raw.replace('/', "_").replace("..", "_")
}

/// Fail-closed check whether a smart folder references any hidden / Private Vault folder.
pub fn smart_folder_is_visible(lib: &Library, sf: &Value) -> bool {
    fn walk_conds(lib: &Library, v: &Value) -> bool {
        match v {
            Value::Array(arr) => arr.iter().all(|x| walk_conds(lib, x)),
            Value::Object(obj) => {
                let prop = obj
                    .get("property")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_ascii_lowercase();
                if matches!(prop.as_str(), "folder" | "folders") {
                    if let Some(val) = obj.get("value") {
                        match val {
                            Value::String(fid) => {
                                let t = fid.trim();
                                if !t.is_empty() && !lib.is_folder_mcp_visible(t) {
                                    return false;
                                }
                            }
                            Value::Array(fids) => {
                                for fv in fids {
                                    if let Some(fid) = fv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                        if !lib.is_folder_mcp_visible(fid) {
                                            return false;
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
                obj.values().all(|x| walk_conds(lib, x))
            }
            _ => true,
        }
    }
    sf.get("conditions")
        .map(|c| walk_conds(lib, c))
        .unwrap_or(true)
}

impl AppState {
    /// Load and expand Private Vault root folder IDs for `EagleLegacy` libraries from
    /// `<STATE_DIR>/vault-folders/<library_key>.json` (matching Swift `PrivacyVaultController`).
    /// For `.trovelib` / `InPlace`, `trove-core` already loads `workflow_kv` `vault_folders`
    /// and `folder_privacy` (`mcp_visible`); this ensures all 3 library modes share one
    /// unified fail-closed privacy boundary.
    pub fn sync_legacy_vault_folders(lib: &mut Library, state_dir: &Path) {
        if lib.mode != LibraryMode::EagleLegacy {
            return;
        }
        let vault_dir = state_dir.join("vault-folders");
        if !vault_dir.is_dir() {
            lib.vault_folder_ids.clear();
            lib.effective_vault_folder_ids.clear();
            return;
        }
        let mut keys: Vec<String> = Vec::new();
        let stable_k = sanitize_vault_key(&stable_library_key_in(state_dir, &lib.path));
        if !stable_k.is_empty() {
            keys.push(stable_k);
        }
        let fnv_raw = sanitize_vault_key(&legacy_fnv64_library_key(&lib.path));
        if !keys.contains(&fnv_raw) {
            keys.push(fnv_raw);
        }
        if let Ok(canon) = fs::canonicalize(&lib.path) {
            let fnv_canon = sanitize_vault_key(&legacy_fnv64_library_key(&canon));
            if !keys.contains(&fnv_canon) {
                keys.push(fnv_canon);
            }
        }

        let mut loaded_roots: HashSet<String> = HashSet::new();
        let mut failed_closed = false;
        for key in keys {
            let path = vault_dir.join(format!("{key}.json"));
            if !path.exists() {
                continue;
            }
            match fs::read_to_string(&path)
                .ok()
                .and_then(|s| serde_json::from_str::<Vec<String>>(&s).ok())
            {
                Some(list) => {
                    for raw in list {
                        let t = raw.trim();
                        if !t.is_empty() {
                            loaded_roots.insert(t.to_string());
                        }
                    }
                }
                None => {
                    // Fail-closed: malformed/unreadable vault file hides all folders.
                    failed_closed = true;
                }
            }
        }
        if failed_closed {
            for fid in lib.folder_nodes.keys() {
                loaded_roots.insert(fid.clone());
            }
        }
        let mut expanded = HashSet::with_capacity(loaded_roots.len());
        for fid in &loaded_roots {
            expanded.insert(fid.clone());
            for desc in lib.descendants(fid) {
                expanded.insert(desc);
            }
        }
        lib.vault_folder_ids = loaded_roots;
        lib.effective_vault_folder_ids = expanded;
    }

    pub fn build_media_map(lib: &Library) -> HashMap<String, MediaEntry> {
        let mut m = HashMap::with_capacity(lib.records.len());
        for rec in &lib.records {
            if lib.is_rec_mcp_hidden(rec) {
                continue;
            }
            m.insert(
                rec.id.clone(),
                MediaEntry {
                    thumb: rec.thumb.clone(),
                    original: rec.original.clone(),
                },
            );
        }
        m
    }

    pub fn emit_event(&self, event: &str, mut data: Value) {
        // Fail-closed SSE privacy filter: never leak hidden/vault item or folder IDs over `/api/events`.
        if let Ok(lib) = self.lib.read() {
            if let Some(obj) = data.as_object_mut() {
                let mut filtered_ids_len: Option<usize> = None;
                if let Some(arr) = obj.get_mut("ids").and_then(|v| v.as_array_mut()) {
                    let had_items = !arr.is_empty();
                    arr.retain(|v| {
                        v.as_str().is_some_and(|iid| {
                            lib.id_to_idx
                                .get(iid)
                                .is_none_or(|&idx| !lib.is_rec_mcp_hidden(&lib.records[idx]))
                        })
                    });
                    if had_items && arr.is_empty() {
                        return;
                    }
                    filtered_ids_len = Some(arr.len());
                }
                if let Some(n) = filtered_ids_len {
                    if obj.contains_key("count") {
                        obj.insert("count".into(), json!(n));
                    }
                }
                if event == "folders_updated" {
                    if let Some(fid) = obj.get("id").and_then(|v| v.as_str()) {
                        if !fid.is_empty() && !lib.is_folder_mcp_visible(fid) {
                            return;
                        }
                    }
                }
                for key in ["id", "keep"] {
                    if let Some(iid) = obj.get(key).and_then(|v| v.as_str()) {
                        if lib
                            .id_to_idx
                            .get(iid)
                            .is_some_and(|&idx| lib.is_rec_mcp_hidden(&lib.records[idx]))
                        {
                            return;
                        }
                    }
                }
            }
        }
        let _ = self.events_tx.send(ServerEvent {
            event: event.to_string(),
            data,
        });
    }

    pub fn sync_media_map(&self) {
        let map = {
            let l = self.lib.read().unwrap();
            Self::build_media_map(&l)
        };
        let mut mm = self.media_map.write().unwrap();
        *mm = map;
    }

    pub fn reload_library(&self) -> Result<(), String> {
        let (path, mode, state_dir, library_id, idx_dir) = {
            let l = self.lib.read().unwrap();
            (
                l.path.clone(),
                l.mode,
                l.state_dir.clone(),
                l.library_id.clone(),
                Some(self.index_cache_dir.clone()),
            )
        };
        let mut fresh = if mode == LibraryMode::InPlace {
            let sdir = state_dir.unwrap_or_else(|| self.state_dir.clone());
            let opts = InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id,
                ..Default::default()
            };
            Library::open_inplace(&path, &sdir, &opts)?
        } else {
            Library::open(&path, idx_dir.as_deref())?
        };
        if !fresh.cache_hit {
            let _ = fresh.write_index_cache();
        }
        Self::sync_legacy_vault_folders(&mut fresh, &self.state_dir);
        let mmap = Self::build_media_map(&fresh);
        {
            let mut w = self.lib.write().unwrap();
            *w = fresh;
        }
        *self.media_map.write().unwrap() = mmap;
        *self.library_json_cache.write().unwrap() = None;
        Ok(())
    }

    pub fn refresh_items(&self, ids: &[String]) -> Result<(), String> {
        self.refresh_items_and_meta(ids, false)
    }

    pub fn refresh_items_and_meta(&self, ids: &[String], meta_changed: bool) -> Result<(), String> {
        if ids.is_empty() && !meta_changed {
            return Ok(());
        }
        let (lib_path, mode) = {
            let l = self.lib.read().unwrap();
            (l.path.clone(), l.mode)
        };
        if mode == LibraryMode::EagleLegacy {
            let recs = Library::load_records_from_disk(&lib_path, ids);
            if recs.len() != ids.len() {
                return self.reload_library();
            }
            let mut w = self.lib.write().unwrap();
            if meta_changed {
                w.load_meta();
                Self::sync_legacy_vault_folders(&mut w, &self.state_dir);
            }
            w.apply_records_batch(recs, false);
        } else {
            self.lib.write().unwrap().sync_from_store_delta(ids, meta_changed, None)
                .map_err(|e| e.to_string())?;
        }
        self.sync_media_map();
        *self.library_json_cache.write().unwrap() = None;
        Ok(())
    }

    pub fn write_state_cached(&self) -> (bool, bool, Value) {
        let (lib_path, lib_key, mode) = {
            let l = self.lib.read().unwrap();
            (l.path.clone(), norm_path_str(&l.path), l.mode)
        };
        let enabled = self.write_enabled;
        if let Some((ts, ref k, en, blk, ref opened)) = *self.write_state_cache.read().unwrap() {
            if ts.elapsed().as_secs_f64() < 1.0 && k == &lib_key && en == enabled {
                return (
                    enabled,
                    blk,
                    json!({
                        "enabled": enabled,
                        "blockedByEagle": blk,
                        "eagleLibrary": opened,
                        "canWrite": enabled && !blk,
                    }),
                );
            }
        }
        let opened = if mode == LibraryMode::EagleLegacy {
            eagle_open_library()
        } else {
            None
        };
        let blocked = {
            let rlib = self.lib.read().unwrap();
            ensure_writable_for_lib(&lib_path, Some(&*rlib), false).is_err()
        };
        *self.write_state_cache.write().unwrap() =
            Some((Instant::now(), lib_key, enabled, blocked, opened.clone()));
        (
            enabled,
            blocked,
            json!({
                "enabled": enabled,
                "blockedByEagle": blocked,
                "eagleLibrary": opened,
                "canWrite": enabled && !blocked,
            }),
        )
    }

    #[allow(dead_code)]
    pub fn write_state_json(&self) -> Value {
        self.write_state_cached().2
    }

    pub fn recent_file(&self) -> PathBuf {
        self.state_dir.join("recent-libraries.json")
    }

    pub fn load_recent(&self) -> Vec<Value> {
        let Ok(v) = jload(&self.recent_file()) else {
            return Vec::new();
        };
        v.get("libraries")
            .and_then(|x| x.as_array())
            .map(|a| {
                a.iter()
                    .filter(|d| d.get("path").and_then(|p| p.as_str()).is_some())
                    .cloned()
                    .collect()
            })
            .unwrap_or_default()
    }

    pub fn remember_library(&self, target: &Path) -> Vec<Value> {
        let key = target.to_string_lossy().into_owned();
        let name = target
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("library")
            .to_string();
        let mut items: Vec<Value> = self
            .load_recent()
            .into_iter()
            .filter(|d| d.get("path").and_then(|v| v.as_str()) != Some(&key))
            .collect();
        items.insert(0, json!({"path": key, "name": name, "time": now_ms()}));
        items.truncate(RECENT_LIMIT);
        let rf = self.recent_file();
        let _ = fs::create_dir_all(&self.state_dir);
        let _ = atomic_write_json(&json!({"libraries": items}), &rf);
        items
    }

    pub fn remember_library_file(&self, target: &Path) {
        if let Some(ref lf) = self.library_file {
            if let Some(p) = lf.parent() {
                let _ = fs::create_dir_all(p);
            }
            let _ = fs::write(lf, format!("{}\n", target.display()));
        }
    }

    pub fn read_cached_asset(&self, p: &Path) -> Option<CachedAsset> {
        let md = fs::metadata(p).ok()?;
        if !md.is_file() {
            return None;
        }
        let mtime_ns = stat_mtime_ns(&md);
        let size = md.len();
        {
            let r = self.asset_cache.read().unwrap();
            if let Some(hit) = r.get(p) {
                if hit.mtime_ns == mtime_ns && hit.size == size {
                    return Some(hit.clone());
                }
            }
        }
        let raw = fs::read(p).ok()?;
        let etag = format!("W/\"{:x}-{:x}\"", mtime_ns, size);
        let entry = CachedAsset {
            mtime_ns,
            size,
            data: Bytes::from(raw),
            etag,
        };
        self.asset_cache
            .write()
            .unwrap()
            .insert(p.to_path_buf(), entry.clone());
        Some(entry)
    }

    pub fn ensure_collected_urls_loaded(&self) {
        let (lib_path, persisted) = {
            let l = self.lib.read().unwrap();
            let lp = l.path.clone();
            {
                let g = self.collected_urls.lock().unwrap_or_else(|e| e.into_inner());
                if g.contains_key(&lp) {
                    return;
                }
            }
            let pairs = l
                .store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|s| s.load_collected_source_urls().ok())
                .unwrap_or_default();
            (lp, pairs)
        };
        let mut g = self.collected_urls.lock().unwrap_or_else(|e| e.into_inner());
        let entry = g.entry(lib_path).or_default();
        for (url, iid) in persisted {
            entry.entry(url).or_insert(iid);
        }
    }

    pub fn active_collected_urls(&self) -> HashSet<String> {
        self.ensure_collected_urls_loaded();
        let mut alive = HashSet::new();
        let l = self.lib.read().unwrap();
        let mut g = self.collected_urls.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(lib_map) = g.get_mut(&l.path) {
            lib_map.retain(|url, iid| {
                let Some(rec) = l.id_to_idx.get(iid).and_then(|&idx| l.records.get(idx)) else {
                    return false;
                };
                if rec.is_deleted {
                    return false;
                }
                if !l.is_rec_mcp_hidden(rec) {
                    alive.insert(url.clone());
                }
                true
            });
        }
        for rec in &l.records {
            if !rec.is_deleted && !rec.url.is_empty() && !l.is_rec_mcp_hidden(rec) {
                let u = rec.url.trim();
                if u.starts_with("http://") || u.starts_with("https://") {
                    alive.insert(u.to_string());
                }
            }
        }
        alive
    }

    pub fn record_collected_urls(&self, pairs: &[(String, String)]) {
        if pairs.is_empty() {
            return;
        }
        let lib_path = self.lib.read().unwrap().path.clone();
        {
            let mut g = self.collected_urls.lock().unwrap_or_else(|e| e.into_inner());
            let entry = g.entry(lib_path).or_default();
            for (url, iid) in pairs {
                entry.insert(url.clone(), iid.clone());
            }
        }
        let _wguard = self.write_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let rlib = self.lib.read().unwrap();
        if let Some(ref mtx) = rlib.store {
            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if store.is_writable() {
                let existing = store.load_collected_source_urls().unwrap_or_default();
                let merged = trove_ingest::collect::merge_bounded_collected_urls(
                    &existing,
                    pairs,
                    trove_ingest::collect::MAX_PERSISTED_COLLECTED_URLS,
                );
                let _ = store.save_collected_source_urls(&merged);
            }
        }
    }
}

pub fn looks_like_library_in(p: &Path, state_dir: &Path) -> bool {
    is_valid_library_dir(p) || probe_library(p, Some(state_dir)).library_kind == LibraryKind::InPlace
}

pub fn looks_like_library(p: &Path) -> bool {
    is_valid_library_dir(p)
        || probe_library(p, Some(&state_dir_default(None))).library_kind == LibraryKind::InPlace
}

pub fn fs_dir_allowed(lib_path: &Path, target: &Path) -> bool {
    if path_is_inside(target, lib_path) {
        return true;
    }
    let t = norm_path_str(target);
    if t.is_empty() {
        return false;
    }
    if let Some(par) = lib_path.parent() {
        if t == norm_path_str(par) {
            return true;
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        if path_is_inside(target, Path::new(&home)) {
            return true;
        }
    }
    #[cfg(not(target_os = "windows"))]
    if t == "/" {
        return true;
    }
    #[cfg(target_os = "macos")]
    if path_is_inside(target, Path::new("/Volumes")) {
        return true;
    }
    if let Ok(rd) = fs::read_dir(target) {
        for e in rd.flatten() {
            let nm = e.file_name().to_string_lossy().to_lowercase();
            if (nm.ends_with(".library") || nm.ends_with(".trovelib"))
                && e.file_type().is_ok_and(|ft| ft.is_dir())
                && looks_like_library(&e.path())
            {
                return true;
            }
        }
    }
    false
}

pub fn reveal_target_allowed(lib: &Library, target: &Path) -> bool {
    let want = norm_path_str(target);
    for rec in &lib.records {
        if let Some(ref orig) = rec.original {
            if norm_path_str(orig) == want {
                return !lib.is_rec_mcp_hidden(rec);
            }
        }
    }
    path_is_inside(target, &lib.path)
}

pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    ct_eq(a, b)
}

/// Strict loopback Host whitelist — rejects `None` / empty / non-loopback `Host` headers.
#[allow(dead_code)]
pub fn host_allowed(host_hdr: Option<&str>) -> bool {
    host_allowed_for(host_hdr, None)
}

/// Host whitelist allowing loopback hosts and (when explicitly configured with `--review-token`)
/// the server's own non-loopback bind host. Always rejects `None` / empty `Host`.
pub fn host_allowed_for(host_hdr: Option<&str>, extra_allowed_host: Option<&str>) -> bool {
    loopback_host_allowed(host_hdr, None, extra_allowed_host)
}

pub fn origin_allowed(
    origin_hdr: Option<&str>,
    sec_fetch_site: Option<&str>,
    port: u16,
    strict_site: bool,
) -> bool {
    let policy = if strict_site {
        OriginPolicy::SERVER_STRICT
    } else {
        OriginPolicy::SERVER_RELAXED
    };
    origin_sec_fetch_allowed(origin_hdr, sec_fetch_site, port, policy)
}

fn query_param_raw<'a>(raw_query: Option<&'a str>, key: &str) -> Option<&'a str> {
    let qs = raw_query?;
    for pair in qs.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key && !v.is_empty() {
                return Some(v);
            }
        }
    }
    None
}

/// Evaluate `X-Trove-Token` / `Authorization: Bearer` / `X-Review-Token` / `?token=` / `?review_token=`.
pub fn authorize_request(
    headers: &HeaderMap,
    raw_query: Option<&str>,
    api_token: Option<&str>,
    review_token: Option<&str>,
) -> AuthRole {
    let api_tok = api_token.map(str::trim).filter(|s| !s.is_empty());
    let rev_tok = review_token.map(str::trim).filter(|s| !s.is_empty());
    if api_tok.is_none() && rev_tok.is_none() {
        return AuthRole::Full;
    }

    let mut candidates: Vec<String> = Vec::with_capacity(4);
    if let Some(v) = headers
        .get("x-trove-token")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        candidates.push(v.to_string());
    }
    if let Some(v) = headers
        .get("x-review-token")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        candidates.push(v.to_string());
    }
    if let Some(auth) = headers.get("authorization").and_then(|v| v.to_str().ok()) {
        if let Some(b) = auth
            .trim()
            .strip_prefix("Bearer ")
            .or_else(|| auth.trim().strip_prefix("bearer "))
        {
            let bt = b.trim();
            if !bt.is_empty() {
                candidates.push(bt.to_string());
            }
        }
    }
    if let Some(v) = query_param_raw(raw_query, "token") {
        candidates.push(crate::handlers::pct_decode(v));
    }
    if let Some(v) = query_param_raw(raw_query, "review_token") {
        candidates.push(crate::handlers::pct_decode(v));
    }

    if let Some(expected_api) = api_tok {
        if candidates
            .iter()
            .any(|c| constant_time_eq(c.as_bytes(), expected_api.as_bytes()))
        {
            return AuthRole::Full;
        }
    }
    if let Some(expected_rev) = rev_tok {
        if candidates
            .iter()
            .any(|c| constant_time_eq(c.as_bytes(), expected_rev.as_bytes()))
        {
            return AuthRole::ReviewReadOnly;
        }
    }
    AuthRole::Denied
}

/// Routes accessible under `--review-token` read-only review share mode.
pub fn review_route_allowed(method: &Method, path: &str) -> bool {
    if !matches!(*method, Method::GET | Method::HEAD) {
        return false;
    }
    matches!(
        path,
        "/" | "/index.html"
            | "/ui.html"
            | "/api/health"
            | "/api/library"
            | "/api/items"
            | "/api/folders"
            | "/api/tags"
            | "/api/groups"
            | "/api/stats"
            | "/api/events"
            | "/api/capabilities"
    ) || path.starts_with("/assets/")
        || path.starts_with("/api/item/")
        || path.starts_with("/thumb/")
        || path.starts_with("/file/")
}

/// Returns `true` when the path requires token auth (when `--token` or `--review-token` is set).
pub fn route_requires_auth(path: &str) -> bool {
    if path == "/api/health" {
        return false;
    }
    path.starts_with("/api/")
        || path.starts_with("/thumb/")
        || path.starts_with("/file/")
        || path.starts_with("/atlas")
}
