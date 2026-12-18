//! C-ABI exports for M1 embedded zero-Python ingestion:
//! loopback HTTP capture server, CoreServices FSEventStream Watch Folder engine,
//! direct URL collector, and 3-stage streaming batch/tree import.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::{c_void, CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use trove_core::platform::state_dir_default;
use trove_core::{
    AiMetaSummary, ExifSummary, ItemRecord, Library, LibraryDeltaBatch, LibraryMode, QueryParams,
};
use trove_store::compound_reconcile::V3ProbeEnrichment;
use trove_store::{
    AssetDomainMetaRow, AssetRow, AssetUpsert, FolderRow, HistoryState, PlannedBundle, UndoOp,
    VirtualAssetCreate,
};
use trove_types::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};
use trove_ingest::batch_import::{
    BatchImportHost, BatchImportJob, BatchImportRequest, ImportJobSnapshot, LibraryImportPreflight,
};
use trove_ingest::collect::{
    collect_with_importer, merge_bounded_collected_urls, CollectRequest,
    MAX_PERSISTED_COLLECTED_URLS,
};
use trove_ingest::http_loopback::{
    decode_validated_cover_image, CollectAssetRequest, CollectCheckRequest, CollectUploadRequest,
    IngestHttpBackend, LoopbackHttpInfo, LoopbackHttpServer, PairingPinInfo, SemanticSearchRequest,
    SimilarSearchRequest, PIN_PAIRING_TTL_SECS,
};
#[cfg(unix)]
use trove_ingest::uds_bus::UdsBusServer;
use trove_ingest::uds_bus::UdsEventBus;
use trove_ingest::watch::{
    import_stable_watch_batch, watch_status_value, WatchBatchHandler, WatchConfig, WatchEngine,
    WatchImportBatch,
};
use trove_write::atomic::{now_ms, ts_name};
use trove_write::files::import_files_with_lib;
use trove_write::guard::{acquire_write_lock_for_lib, ensure_writable_for_lib};

use crate::mcp_ffi::TroveSemanticBridgeCallback;
use crate::{
    build_folder_tree_json, cstr_opt, ffi_guard, ffi_guard_else, into_c_string, json_err_str,
    reconcile_inplace_two_phase, TroveLib, TroveLibInner,
};

pub const EVENT_LIBRARY_CHANGED: u32 = 1;
pub const EVENT_HTTP_COLLECT: u32 = 2;
pub const EVENT_WATCH_IMPORT: u32 = 3;
pub const EVENT_WATCH_ERROR: u32 = 4;
pub const EVENT_IMPORT_PROGRESS: u32 = 5;
pub const EVENT_IMPORT_FINISHED: u32 = 6;
pub const EVENT_HTTP_STATUS: u32 = 7;
pub const EVENT_PAIRING_PIN_ISSUED: u32 = 8;

const MAX_RECENT_IMPORTS: usize = 32;

pub type TroveIngestEventCallback = Option<
    extern "C" fn(
        user_data: *mut c_void,
        event_kind: u32,
        lib_rev: u64,
        payload_json_utf8: *const c_char,
    ),
>;

#[derive(Clone, Copy)]
struct EventSink {
    cb: TroveIngestEventCallback,
    user_data: usize,
}

impl EventSink {
    fn new(cb: TroveIngestEventCallback, user_data: *mut c_void) -> Self {
        Self {
            cb,
            user_data: user_data as usize,
        }
    }

    /// Invoke the C callback outside all Rust locks with panic containment.
    fn emit(&self, event_kind: u32, lib_rev: u64, payload: &Value) {
        let Some(cb) = self.cb else {
            return;
        };
        let Ok(json_str) = serde_json::to_string(payload) else {
            return;
        };
        let Ok(cstr) = CString::new(json_str) else {
            return;
        };
        let _ = catch_unwind(AssertUnwindSafe(|| {
            cb(
                self.user_data as *mut c_void,
                event_kind,
                lib_rev,
                cstr.as_ptr(),
            );
        }));
    }
}

#[derive(Clone)]
struct BoundLibrary {
    inner: Arc<TroveLibInner>,
    lib_path: PathBuf,
    journal_dir: Option<PathBuf>,
}

#[derive(Default, Clone)]
struct CollectDefaults {
    folder_id: Option<String>,
    tags: Vec<String>,
}

#[derive(Clone, Copy)]
struct SemanticBridgeSlot {
    cb: extern "C" fn(*mut c_void, *const c_char) -> *mut c_char,
    user_data: usize,
}

struct IngestShared {
    state_dir: PathBuf,
    sink: EventSink,
    event_bus: Arc<UdsEventBus>,
    bound: RwLock<Option<BoundLibrary>>,
    collect_defaults: RwLock<CollectDefaults>,
    /// Per-library ledger of `(media_url -> item_id)` for cross-request collect dedup.
    collected_urls: Mutex<HashMap<PathBuf, HashMap<String, String>>>,
    recent_imports: Mutex<VecDeque<Value>>,
    /// Thread-safe Swift semantic search callback. Holding a read lock while invoking `cb`
    /// guarantees `set_semantic_bridge(NULL)` blocks until all in-flight calls complete.
    semantic_bridge: RwLock<Option<SemanticBridgeSlot>>,
}

impl IngestShared {
    fn publish_bus_event(&self, event_kind: u32, lib_rev: u64, payload: &Value) {
        let name = match event_kind {
            EVENT_LIBRARY_CHANGED => "library_changed",
            EVENT_HTTP_COLLECT => "item_added",
            EVENT_WATCH_IMPORT => "watch_import",
            EVENT_WATCH_ERROR => "watch_error",
            EVENT_IMPORT_PROGRESS => "import_progress",
            EVENT_IMPORT_FINISHED => "import_finished",
            EVENT_HTTP_STATUS => "http_status",
            _ => return,
        };
        // Never publish pairing PINs or vault-sensitive payloads onto the shared event bus.
        self.event_bus.publish(name, lib_rev, payload.clone());
    }
    fn bound_snapshot(&self) -> Option<BoundLibrary> {
        self.bound.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn rules_file(&self) -> PathBuf {
        self.state_dir.join("collect-rules.json")
    }

    fn push_recent_items(&self, source: &str, items: &[(String, String, Option<String>)]) {
        if items.is_empty() {
            return;
        }
        let ts = now_ms();
        let mut q = self
            .recent_imports
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for (id, name, folder_id) in items {
            q.push_front(json!({
                "source": source,
                "id": id,
                "name": name,
                "folderId": folder_id,
                "timeMs": ts,
            }));
        }
        while q.len() > MAX_RECENT_IMPORTS {
            q.pop_back();
        }
    }

    fn recent_snapshot(&self) -> Vec<Value> {
        self.recent_imports
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .cloned()
            .collect()
    }

    fn ensure_collected_urls_loaded(&self, bound: &BoundLibrary) {
        {
            let map_guard = self
                .collected_urls
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if map_guard.contains_key(&bound.lib_path) {
                return;
            }
        }
        let persisted = {
            let lib = bound.inner.read_lib();
            lib.store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|s| s.load_collected_source_urls().ok())
                .unwrap_or_default()
        };
        let mut map_guard = self
            .collected_urls
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let entry = map_guard.entry(bound.lib_path.clone()).or_default();
        for (url, iid) in persisted {
            entry.entry(url).or_insert(iid);
        }
    }

    fn reload_persisted_collected_urls(&self, bound: &BoundLibrary) {
        let persisted = {
            let lib = bound.inner.read_lib();
            lib.store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|s| s.load_collected_source_urls().ok())
                .unwrap_or_default()
        };
        let mut map_guard = self
            .collected_urls
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let entry = map_guard.entry(bound.lib_path.clone()).or_default();
        for (url, iid) in persisted {
            entry.entry(url).or_insert(iid);
        }
    }

    fn active_collected_urls_for(&self, bound: &BoundLibrary) -> HashSet<String> {
        self.ensure_collected_urls_loaded(bound);
        let mut alive_urls = HashSet::new();
        let lib = bound.inner.read_lib();
        let mut map_guard = self
            .collected_urls
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(lib_map) = map_guard.get_mut(&bound.lib_path) {
            lib_map.retain(|url, iid| {
                let Some(rec) = lib.id_to_idx.get(iid).and_then(|&idx| lib.records.get(idx)) else {
                    return false;
                };
                if rec.is_deleted {
                    return false;
                }
                if !lib.is_item_in_vault(rec) {
                    alive_urls.insert(url.clone());
                }
                true
            });
        }
        // Also recognize existing alive non-vault items whose `url` is a direct media URL (no separate pageUrl).
        for rec in &lib.records {
            if !rec.is_deleted && !rec.url.is_empty() && !lib.is_item_in_vault(rec) {
                let u = rec.url.trim();
                if u.starts_with("http://") || u.starts_with("https://") {
                    alive_urls.insert(u.to_string());
                }
            }
        }
        alive_urls
    }

    fn record_collected_urls(&self, bound: &BoundLibrary, pairs: &[(String, String)]) {
        if pairs.is_empty() {
            return;
        }
        {
            let mut map_guard = self
                .collected_urls
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let entry = map_guard.entry(bound.lib_path.clone()).or_default();
            for (url, iid) in pairs {
                entry.insert(url.clone(), iid.clone());
            }
        }
        // Persist into `workflow_kv` (`collected_source_urls`) so `/api/collect/check`
        // recognizes previously collected CDN URLs across Trove restarts.
        let _wguard = bound.inner.lock_write();
        let rlib = bound.inner.read_lib();
        if let Some(ref mtx) = rlib.store {
            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if store.is_writable() {
                let existing = store.load_collected_source_urls().unwrap_or_default();
                let merged = merge_bounded_collected_urls(
                    &existing,
                    pairs,
                    MAX_PERSISTED_COLLECTED_URLS,
                );
                bound.inner.mark_self_write();
                let _ = store.save_collected_source_urls(&merged);
                bound.inner.mark_self_write();
            }
        }
    }

    /// Resolve target folder + merged tags (applying defaults when requested) and validate folder existence.
    fn resolve_collect_target(
        &self,
        bound: &BoundLibrary,
        folder_id: Option<&str>,
        folder_ids: &[String],
        in_tags: &[String],
        apply_defaults: bool,
    ) -> Result<(Option<String>, Vec<String>), (u16, &'static str, String)> {
        let mut target_fid = folder_id
            .or_else(|| folder_ids.first().map(String::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let mut tags = in_tags.to_vec();
        if apply_defaults {
            let defs = self
                .collect_defaults
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            if target_fid.is_none() {
                if let Some(dfid) = defs.folder_id.as_deref().filter(|s| !s.is_empty()) {
                    if bound.inner.read_lib().folder_nodes.contains_key(dfid) {
                        target_fid = Some(dfid.to_string());
                    }
                }
            }
            for t in defs.tags {
                if !tags.iter().any(|x| x.eq_ignore_ascii_case(&t)) {
                    tags.push(t);
                }
            }
        }
        if let Some(ref fid) = target_fid {
            if !bound.inner.read_lib().folder_nodes.contains_key(fid) {
                return Err((400, "bad_request", format!("文件夹不存在：{fid}")));
            }
        }
        Ok((target_fid, tags))
    }

    /// Incrementally sync newly imported asset IDs into in-memory `Library` (Store delta or Eagle disk load)
    /// and collect `(id, name, first_folder_id)` summaries + resulting `lib_rev`.
    /// Caller MUST hold `bound.inner.lock_write()`.
    fn sync_imported_ids_and_summaries(
        bound: &BoundLibrary,
        ids: &[String],
        meta_changed: bool,
        history: Option<HistoryState>,
        summaries: &mut Vec<(String, String, Option<String>)>,
    ) -> Result<u64, trove_store::StoreError> {
        if ids.is_empty() && !meta_changed {
            return Ok(bound.inner.read_lib().rev);
        }
        let is_store = bound.inner.read_lib().mode != LibraryMode::EagleLegacy;
        if is_store {
            let mut w = bound.inner.write_lib();
            w.sync_from_store_delta(ids, meta_changed, history)?;
            for iid in ids {
                if let Some(&idx) = w.id_to_idx.get(iid) {
                    let r = &w.records[idx];
                    summaries.push((r.id.clone(), r.name.clone(), r.folders.first().cloned()));
                }
            }
            Ok(w.rev)
        } else {
            let recs = Library::load_records_from_disk(&bound.lib_path, ids);
            for r in &recs {
                summaries.push((r.id.clone(), r.name.clone(), r.folders.first().cloned()));
            }
            let mut w = bound.inner.write_lib();
            w.apply_records_batch(recs, meta_changed);
            Ok(w.rev)
        }
    }

    fn refresh_failed(err: trove_store::StoreError) -> (u16, &'static str, String) {
        (500, trove_write::response::COMMITTED_REFRESH_FAILED,
         trove_core::library::committed_refresh_message(err))
    }

    fn execute_collect(
        &self,
        mut req: CollectRequest,
        source: &str,
        event_kind: u32,
        apply_defaults: bool,
    ) -> Result<Value, (u16, &'static str, String)> {
        let Some(bound) = self.bound_snapshot() else {
            return Err((503, "no_library", "Trove 尚未打开资源库".into()));
        };
        if req.items.is_empty() {
            return Err((400, "bad_request", "items 必须是非空数组".into()));
        }
        if req.items.len() > trove_ingest::MAX_ITEMS {
            return Err((
                400,
                "bad_request",
                format!("items 一次最多 {} 条", trove_ingest::MAX_ITEMS),
            ));
        }

        let (resolved_fid, resolved_tags) = self.resolve_collect_target(
            &bound,
            req.folder_id.as_deref(),
            &[],
            &req.tags,
            apply_defaults,
        )?;
        req.folder_id = resolved_fid;
        req.tags = resolved_tags;

        // Verify library is writable before downloading.
        {
            let rlib = bound.inner.read_lib();
            if let Err(e) = ensure_writable_for_lib(&bound.lib_path, Some(&*rlib), false) {
                bound.inner.invalidate_writable_cache();
                return Err((409, "write_refused", e.to_string()));
            }
        }

        let existing_urls = self.active_collected_urls_for(&bound);
        let rules_file = self.rules_file();

        // Collect downloads concurrently OUTSIDE all locks; only the fast local import holds write_mutex.
        let mut imported_item_summaries: Vec<(String, String, Option<String>)> = Vec::new();
        let mut final_rev = bound.inner.read_lib().rev;
        let mut refresh_error = None;

        let res = collect_with_importer(
            &self.state_dir,
            &req,
            Some(&rules_file),
            Some(&existing_urls),
            None,
            |paths, folder_id, tags, overrides| {
                let _wguard = bound.inner.lock_write();
                bound.inner.mark_self_write();
                let imp_res = {
                    let rlib = bound.inner.read_lib();
                    import_files_with_lib(
                        &bound.lib_path,
                        Some(&*rlib),
                        paths,
                        folder_id,
                        Some(tags),
                        bound.journal_dir.as_deref(),
                        false,
                        false,
                        true,
                        Some(overrides),
                    )
                }?;
                bound.inner.mark_self_write();

                let ids: Vec<String> = imp_res
                    .get("ids")
                    .and_then(|v| v.as_array())
                    .map(|a| {
                        a.iter()
                            .filter_map(|x| x.as_str().map(str::to_string))
                            .collect()
                    })
                    .unwrap_or_default();

                if !ids.is_empty() {
                    let history = imp_res
                        .get("history")
                        .and_then(|v| serde_json::from_value::<HistoryState>(v.clone()).ok());
                    match Self::sync_imported_ids_and_summaries(
                        &bound,
                        &ids,
                        false,
                        history,
                        &mut imported_item_summaries,
                    ) {
                        Ok(rev) => final_rev = rev,
                        Err(e) => refresh_error = Some(e),
                    }
                }
                Ok(imp_res)
            },
        )
        .map_err(|e| (500, "collect_failed", e))?;

        self.record_collected_urls(&bound, &res.url_to_id);
        if let Some(e) = refresh_error {
            return Err(Self::refresh_failed(e));
        }
        self.push_recent_items(source, &imported_item_summaries);

        let items_payload: Vec<Value> = imported_item_summaries
            .iter()
            .map(|(id, name, fid)| json!({"id": id, "name": name, "folderId": fid, "source": source}))
            .collect();

        // Emit event AFTER all locks have been released!
        if res.imported > 0 || event_kind == EVENT_HTTP_COLLECT {
            let ev_payload = json!({
                "source": source,
                "imported": res.imported,
                "ids": res.ids,
                "folderId": res.folder,
                "matched": res.matched,
                "enlarged": res.enlarged,
                "fallbackCount": res.fallback.len(),
                "items": items_payload,
                "libRev": final_rev,
            });
            self.sink.emit(event_kind, final_rev, &ev_payload);
            self.publish_bus_event(event_kind, final_rev, &ev_payload);
        }

        let mut data = serde_json::to_value(&res).unwrap_or_else(|_| json!({}));
        if let Some(obj) = data.as_object_mut() {
            obj.insert("libRev".into(), json!(final_rev));
        }
        Ok(data)
    }
}

fn write_loopback_cover_bytes(
    mode: LibraryMode,
    lib_path: &Path,
    catalog_path: Option<&Path>,
    asset_id: &str,
    cover_bytes: &[u8],
    cover_ext: &str,
) -> Result<String, (u16, &'static str, String)> {
    let fname = format!("{asset_id}_cover.{cover_ext}");
    if mode == LibraryMode::InPlace {
        let Some(att_dir) = catalog_path.and_then(|p| p.parent()).map(|p| p.join("attachments")) else {
            return Err((500, "io_error", "无法定位原位库外 attachments 目录".into()));
        };
        std::fs::create_dir_all(&att_dir)
            .map_err(|e| (500, "io_error", format!("创建库外 attachments 目录失败：{e}")))?;
        let dst = att_dir.join(&fname);
        std::fs::write(&dst, cover_bytes)
            .map_err(|e| (500, "io_error", format!("写入库外封面失败：{e}")))?;
        Ok(format!("{}{fname}", trove_store::STATE_ATTACHMENTS_PREFIX))
    } else {
        let att_dir = lib_path.join("attachments");
        std::fs::create_dir_all(&att_dir)
            .map_err(|e| (500, "io_error", format!("创建 attachments 目录失败：{e}")))?;
        let dst = att_dir.join(&fname);
        std::fs::write(&dst, cover_bytes)
            .map_err(|e| (500, "io_error", format!("写入封面失败：{e}")))?;
        Ok(format!("attachments/{fname}"))
    }
}

fn hex_colors_to_palettes(colors: &[String]) -> (Option<i64>, Option<String>) {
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

struct RuntimeHttpBackend {
    shared: Arc<IngestShared>,
}

impl IngestHttpBackend for RuntimeHttpBackend {
    fn library_snapshot(&self) -> Option<Value> {
        let bound = self.shared.bound_snapshot()?;
        let l = bound.inner.read_lib();
        let writable = bound.inner.cached_is_writable_with_lib(&l, false);
        let (item_count, alive_count, alive_bytes, folders_count) =
            if l.effective_vault_folder_ids.is_empty() {
                (
                    l.records.len(),
                    l.alive_count,
                    l.alive_bytes,
                    l.flat_folders.len(),
                )
            } else {
                let mut seen_vault_alive: HashSet<u32> = HashSet::new();
                let mut vault_alive_bytes: u64 = 0;
                for vfid in &l.effective_vault_folder_ids {
                    if let Some(items) = l.folder_items.get(vfid) {
                        for &idx in items {
                            if seen_vault_alive.insert(idx) {
                                if let Some(rec) = l.records.get(idx as usize) {
                                    vault_alive_bytes = vault_alive_bytes
                                        .saturating_add(rec.size.unwrap_or(0).max(0) as u64);
                                }
                            }
                        }
                    }
                }
                let vault_deleted = l
                    .deleted_set_idx
                    .iter()
                    .filter(|&&idx| {
                        l.records
                            .get(idx)
                            .is_some_and(|rec| l.is_item_in_vault(rec))
                    })
                    .count();
                let vis_folders = l
                    .flat_folders
                    .iter()
                    .filter(|f| !l.is_folder_in_vault(&f.id))
                    .count();
                (
                    l.records
                        .len()
                        .saturating_sub(seen_vault_alive.len() + vault_deleted),
                    l.alive_count.saturating_sub(seen_vault_alive.len()),
                    l.alive_bytes.saturating_sub(vault_alive_bytes),
                    vis_folders,
                )
            };
        Some(json!({
            "name": l.name,
            "path": l.path.to_string_lossy(),
            "libraryKind": l.mode.wire_kind(),
            "itemCount": item_count,
            "aliveCount": alive_count,
            "aliveBytes": alive_bytes,
            "foldersCount": folders_count,
            "engine": "trove-native",
            "write": {
                "enabled": true,
                "canWrite": writable,
                "blockedByEagle": l.mode == LibraryMode::EagleLegacy && !writable,
            }
        }))
    }

    fn folders_snapshot(&self) -> Option<Value> {
        let bound = self.shared.bound_snapshot()?;
        let l = bound.inner.read_lib();
        let has_vault = !l.effective_vault_folder_ids.is_empty();
        let (tree, _) = build_folder_tree_json(&l.folders, &l, has_vault);
        if has_vault {
            let flat: Vec<_> = l
                .flat_folders
                .iter()
                .filter(|f| !l.is_folder_in_vault(&f.id))
                .collect();
            Some(json!({ "flat": flat, "tree": tree }))
        } else {
            Some(json!({ "flat": l.flat_folders, "tree": tree }))
        }
    }

    fn handle_collect(&self, req: CollectRequest) -> Result<Value, (u16, &'static str, String)> {
        self.shared
            .execute_collect(req, "browser", EVENT_HTTP_COLLECT, true)
    }

    fn tags_snapshot(&self, query: Option<&str>, limit: usize) -> Option<Value> {
        let bound = self.shared.bound_snapshot()?;
        let l = bound.inner.read_lib();
        let q_low = query.map(|s| s.trim().to_lowercase()).unwrap_or_default();
        let vault_tag_sub: Option<HashMap<&str, usize>> = if l.effective_vault_folder_ids.is_empty() {
            None
        } else {
            let mut sub: HashMap<&str, usize> = HashMap::new();
            let mut seen_vault_idx: HashSet<u32> = HashSet::new();
            for vfid in &l.effective_vault_folder_ids {
                if let Some(items) = l.folder_items.get(vfid) {
                    for &idx in items {
                        if seen_vault_idx.insert(idx) {
                            if let Some(rec) = l.records.get(idx as usize) {
                                if !rec.is_deleted && !rec.tags.is_empty() {
                                    // Match Library::reindex_inner case-insensitive per-record dedup.
                                    let mut seen_tl: HashSet<String> =
                                        HashSet::with_capacity(rec.tags.len());
                                    for t in &rec.tags {
                                        if seen_tl.insert(t.to_lowercase()) {
                                            *sub.entry(t.as_str()).or_insert(0) += 1;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Some(sub)
        };
        let mut matched: Vec<(&String, usize)> = l
            .tag_counts
            .iter()
            .filter_map(|(name, &total_cnt)| {
                let vis_cnt = match &vault_tag_sub {
                    Some(sub) => total_cnt.saturating_sub(sub.get(name.as_str()).copied().unwrap_or(0)),
                    None => total_cnt,
                };
                if vis_cnt == 0 {
                    return None;
                }
                if !q_low.is_empty() && !name.to_lowercase().contains(&q_low) {
                    return None;
                }
                Some((name, vis_cnt))
            })
            .collect();
        matched.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        let total = matched.len();
        let tags: Vec<Value> = matched
            .into_iter()
            .take(limit)
            .map(|(name, count)| json!({"name": name, "count": count}))
            .collect();
        Some(json!({
            "tags": tags,
            "total": total,
        }))
    }

    fn handle_collect_check(
        &self,
        req: CollectCheckRequest,
    ) -> Result<Value, (u16, &'static str, String)> {
        let Some(bound) = self.shared.bound_snapshot() else {
            return Err((503, "no_library", "Trove 尚未打开资源库".into()));
        };
        self.shared.ensure_collected_urls_loaded(&bound);
        let l = bound.inner.read_lib();
        // Build URL -> (item_id, name) map from collected_urls ledger + alive non-vault record URLs
        let mut url_map: HashMap<String, (String, String)> = HashMap::new();
        {
            let map_guard = self
                .shared
                .collected_urls
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(lib_map) = map_guard.get(&bound.lib_path) {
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
            let want_urls: HashSet<&str> = req.urls.iter().map(|s| s.trim()).collect();
            for rec in &l.records {
                if !rec.is_deleted && !rec.url.is_empty() && !l.is_item_in_vault(rec) {
                    let u = rec.url.trim();
                    if want_urls.contains(u) {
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

        Ok(json!({
            "matches": matches,
            "existingUrls": existing_urls,
            "existingSha256s": existing_sha256s,
        }))
    }

    fn handle_collect_upload(
        &self,
        req: CollectUploadRequest,
    ) -> Result<Value, (u16, &'static str, String)> {
        let Some(bound) = self.shared.bound_snapshot() else {
            return Err((503, "no_library", "Trove 尚未打开资源库".into()));
        };

        let (folder_id, tags) = self.shared.resolve_collect_target(
            &bound,
            req.folder_id.as_deref(),
            &req.folder_ids,
            &req.tags,
            true,
        )?;

        {
            let rlib = bound.inner.read_lib();
            if let Err(e) = ensure_writable_for_lib(&bound.lib_path, Some(&*rlib), false) {
                bound.inner.invalidate_writable_cache();
                return Err((409, "write_refused", e.to_string()));
            }
        }

        // Phase 4 sanitized offline web archive pathway:
        // - In-Place mode writes sanitized HTML & optional cover strictly to STATE_DIR/inplace/<id>/attachments/
        //   (`root_id = "virtual"`, `rel_path = "state_attachments/web_archives/..."`) -> 0 bytes in user's folder!
        // - Managed `.trovelib` writes sanitized HTML into `media/<shard2>/` & cover into `attachments/`.
        // - Sets `SANDBOX_ACTIVE | READABLE_TEXT` and indexes clean body text into `asset_text_content(web_text)`.
        if req.is_web_archive {
            let (mode, cat_path) = {
                let rlib = bound.inner.read_lib();
                (rlib.mode, rlib.catalog_path.clone())
            };
            if mode != LibraryMode::EagleLegacy {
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
                        return Err((500, "io_error", "无法定位原位库外 attachments 目录".into()));
                    };
                    std::fs::create_dir_all(&att_dir).map_err(|e| {
                        (500, "io_error", format!("创建库外 web_archives 目录失败：{e}"))
                    })?;
                    let fname = format!("{id}__{safe_stem}.html");
                    let dst = att_dir.join(&fname);
                    (
                        "virtual".to_string(),
                        format!("{}web_archives/{fname}", trove_store::STATE_ATTACHMENTS_PREFIX),
                        dst,
                    )
                } else {
                    let rel = trove_store::managed_media_rel_path(&id, &safe_stem, "html");
                    let dst = bound.lib_path.join("media").join(&rel);
                    if let Some(parent) = dst.parent() {
                        std::fs::create_dir_all(parent).map_err(|e| {
                            (500, "io_error", format!("创建 media 目录失败：{e}"))
                        })?;
                    }
                    ("managed".to_string(), rel, dst)
                };

                std::fs::write(&html_dst, &req.bytes)
                    .map_err(|e| (500, "io_error", format!("写入清洗后的网页归档失败：{e}")))?;

                let thumb_rel_path = if let Some((ref cb, ref cext)) = req.cover_bytes {
                    Some(write_loopback_cover_bytes(
                        mode,
                        &bound.lib_path,
                        cat_path.as_deref(),
                        &id,
                        cb,
                        cext,
                    )?)
                } else {
                    None
                };

                let now = now_ms();
                let folder_ids_vec: Vec<String> = folder_id.iter().cloned().collect();
                let upsert = AssetUpsert {
                    asset: AssetRow {
                        id: id.clone(),
                        root_id: root_id.clone(),
                        rel_path,
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: display_name.clone(),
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
                    tags,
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
                        meta_json: Some(
                            json!({
                                "format": "web_archive",
                                "sanitized": true,
                            })
                            .to_string(),
                        ),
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
                    let _wguard = bound.inner.lock_write();
                    bound.inner.mark_self_write();
                    let history = {
                        let rlib = bound.inner.read_lib();
                        let Some(ref mtx) = rlib.store else {
                            return Err((500, "store_missing", "资源库存储引擎未就绪".into()));
                        };
                        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                        let rep = store
                            .upsert_assets_batch(&[upsert], "采集离线网页归档")
                            .map_err(|e| (500, "store_error", format!("写入网页归档失败：{e}")))?;
                        store
                            .apply_v3_import_enrichments(&root_id, &[enrichment], &[])
                            .map_err(|e| (500, "store_error", format!("写入网页归档索引失败：{e}")))?;
                        rep.history
                    };
                    bound.inner.mark_self_write();
                    let mut w = bound.inner.write_lib();
                    w.sync_from_store_delta(&[id.clone()], false, Some(history))
                        .map_err(IngestShared::refresh_failed)?;
                    final_rev = w.rev;
                }

                let imported_summaries = vec![(id.clone(), display_name.clone(), folder_id.clone())];
                self.shared.push_recent_items("upload", &imported_summaries);
                self.shared.sink.emit(
                    EVENT_HTTP_COLLECT,
                    final_rev,
                    &json!({
                        "source": "web_archive",
                        "imported": 1,
                        "ids": [&id],
                        "folderId": folder_id,
                        "items": [{"id": &id, "name": &display_name, "folderId": &folder_id, "source": "web_archive"}],
                        "libRev": final_rev,
                    }),
                );
                return Ok(json!({
                    "imported": [&id],
                    "itemId": id,
                    "duplicate": false,
                    "count": 1,
                    "libRev": final_rev,
                }));
            }
        }

        // Write validated bytes into a scoped temp file with safe stem + detected extension
        let tmp_dir = self
            .shared
            .state_dir
            .join("tmp-upload")
            .join(format!("up-{}-{}", ts_name(), std::process::id()));
        if let Err(e) = std::fs::create_dir_all(&tmp_dir) {
            return Err((500, "io_error", format!("创建上传临时目录失败：{e}")));
        }
        let stem_raw = req
            .title
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| Path::new(&req.filename).file_stem().and_then(|s| s.to_str()))
            .unwrap_or("capture");
        let safe_stem = trove_ingest::rules::safe_name(stem_raw, "capture");
        let tmp_file = tmp_dir.join(format!("{safe_stem}.{}", req.detected_ext));
        if let Err(e) = std::fs::write(&tmp_file, &req.bytes) {
            let _ = std::fs::remove_dir_all(&tmp_dir);
            return Err((500, "io_error", format!("写入上传临时文件失败：{e}")));
        }
        let tmp_path_str = tmp_file.to_string_lossy().into_owned();

        let mut ov_map = serde_json::Map::new();
        if let Some(ref title) = req.title.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            ov_map.insert("name".into(), json!(title));
        }
        if let Some(ref u) = req.page_url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            ov_map.insert("url".into(), json!(u));
        }
        if let Some(ref a) = req
            .annotation
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            ov_map.insert("annotation".into(), json!(a));
        }
        let mut overrides = HashMap::new();
        if !ov_map.is_empty() {
            overrides.insert(tmp_path_str.clone(), Value::Object(ov_map));
        }

        let mut imported_summaries: Vec<(String, String, Option<String>)> = Vec::new();
        let final_rev: u64;
        let ids: Vec<String>;
        {
            let _wguard = bound.inner.lock_write();
            bound.inner.mark_self_write();
            let imp_res = {
                let rlib = bound.inner.read_lib();
                import_files_with_lib(
                    &bound.lib_path,
                    Some(&*rlib),
                    &[tmp_path_str],
                    folder_id.as_deref(),
                    Some(&tags),
                    bound.journal_dir.as_deref(),
                    false,
                    false,
                    true,
                    if overrides.is_empty() {
                        None
                    } else {
                        Some(&overrides)
                    },
                )
            };
            let _ = std::fs::remove_dir_all(&tmp_dir);
            let imp_res = imp_res.map_err(|e| (500, "upload_import_failed", e.to_string()))?;
            bound.inner.mark_self_write();

            ids = imp_res
                .get("ids")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default();

            let history = imp_res
                .get("history")
                .and_then(|v| serde_json::from_value::<HistoryState>(v.clone()).ok());
            final_rev = IngestShared::sync_imported_ids_and_summaries(
                &bound,
                &ids,
                false,
                history,
                &mut imported_summaries,
            ).map_err(IngestShared::refresh_failed)?;
        }

        self.shared.push_recent_items("upload", &imported_summaries);
        if !ids.is_empty() {
            let items_payload: Vec<Value> = imported_summaries
                .iter()
                .map(|(id, name, fid)| {
                    json!({"id": id, "name": name, "folderId": fid, "source": "upload"})
                })
                .collect();
            self.shared.sink.emit(
                EVENT_HTTP_COLLECT,
                final_rev,
                &json!({
                    "source": "upload",
                    "imported": ids.len(),
                    "ids": ids,
                    "folderId": folder_id,
                    "items": items_payload,
                    "libRev": final_rev,
                }),
            );
        }

        let item_id = ids.first().cloned();
        Ok(json!({
            "imported": ids,
            "itemId": item_id,
            "duplicate": false,
            "count": ids.len(),
            "libRev": final_rev,
        }))
    }

    fn handle_collect_asset(
        &self,
        req: CollectAssetRequest,
    ) -> Result<Value, (u16, &'static str, String)> {
        let Some(bound) = self.shared.bound_snapshot() else {
            return Err((503, "no_library", "Trove 尚未打开资源库".into()));
        };

        let (folder_id, tags) = self.shared.resolve_collect_target(
            &bound,
            req.folder_id.as_deref(),
            &req.folder_ids,
            &req.tags,
            true,
        )?;

        let (mode, cat_path) = {
            let rlib = bound.inner.read_lib();
            if rlib.mode == LibraryMode::EagleLegacy {
                return Err((
                    409,
                    "unsupported_library_mode",
                    "旧版 Eagle .library 不支持虚拟书签/片段/色板采集，请打开 .trovelib 或原位目录库".into(),
                ));
            }
            if let Err(e) = ensure_writable_for_lib(&bound.lib_path, Some(&*rlib), false) {
                bound.inner.invalidate_writable_cache();
                return Err((409, "write_refused", e.to_string()));
            }
            (rlib.mode, rlib.catalog_path.clone())
        };

        let id = trove_write::new_id(&HashSet::new());
        let thumb_rel_path = if let Some((ref cb, ref cext)) = req.cover_bytes {
            Some(write_loopback_cover_bytes(
                mode,
                &bound.lib_path,
                cat_path.as_deref(),
                &id,
                cb,
                cext,
            )?)
        } else {
            None
        };
        let (dominant_rgb, palettes_json) = if req.payload_kind == "palette" {
            hex_colors_to_palettes(&req.colors)
        } else {
            (None, None)
        };

        let folder_ids_vec: Vec<String> = folder_id.iter().cloned().collect();
        let vreq = VirtualAssetCreate {
            id: Some(id.clone()),
            payload_kind: req.payload_kind.clone(),
            name: req.title.clone(),
            body_text: req.body_text.clone(),
            body_json: req.body_json.clone(),
            url: req.url.clone(),
            annotation: req.annotation.clone(),
            tags,
            folder_ids: folder_ids_vec,
            dominant_rgb,
            palettes_json,
            thumb_rel_path,
            code_lang: req.code_lang.clone(),
            ..Default::default()
        };

        let final_rev: u64;
        let created_id: String;
        {
            let _wguard = bound.inner.lock_write();
            bound.inner.mark_self_write();
            let (cid, history) = {
                let rlib = bound.inner.read_lib();
                let Some(ref mtx) = rlib.store else {
                    return Err((500, "store_missing", "资源库存储引擎未就绪".into()));
                };
                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                let (cid, rep) = store
                    .create_virtual_asset(vreq, "浏览器采集轻量资产")
                    .map_err(|e| (500, "store_error", format!("创建虚拟资产失败：{e}")))?;
                (cid, rep.history)
            };
            created_id = cid;
            bound.inner.mark_self_write();
            let mut w = bound.inner.write_lib();
            w.sync_from_store_delta(&[created_id.clone()], false, Some(history))
                .map_err(IngestShared::refresh_failed)?;
            final_rev = w.rev;
        }

        let summaries = vec![(created_id.clone(), req.title.clone(), folder_id.clone())];
        self.shared.push_recent_items("collect_asset", &summaries);
        self.shared.sink.emit(
            EVENT_HTTP_COLLECT,
            final_rev,
            &json!({
                "source": "collect_asset",
                "payloadKind": req.payload_kind,
                "imported": 1,
                "ids": [&created_id],
                "folderId": folder_id,
                "items": [{"id": &created_id, "name": &req.title, "folderId": &folder_id, "source": "collect_asset"}],
                "libRev": final_rev,
            }),
        );

        Ok(json!({
            "id": created_id,
            "itemId": created_id,
            "imported": [&created_id],
            "payloadKind": req.payload_kind,
            "count": 1,
            "libRev": final_rev,
        }))
    }

    fn handle_semantic_search(
        &self,
        req: SemanticSearchRequest,
    ) -> Result<Value, (u16, String, String)> {
        let query = req.query.trim();
        if query.is_empty() {
            return Err((400, "bad_request".into(), "query 不能为空".into()));
        }
        let Some(bound) = self.shared.bound_snapshot() else {
            return Err((503, "no_library".into(), "Trove 尚未打开资源库".into()));
        };

        let req_limit = req.limit.unwrap_or(30).clamp(1, 200);
        let fetch_limit = (req_limit.saturating_mul(2)).clamp(req_limit, 400);
        let neg_clean = req
            .negative_query
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let cb_payload = json!({
            "query": query,
            "negativeQuery": neg_clean,
            "limit": fetch_limit,
        });
        let req_cstr = CString::new(cb_payload.to_string())
            .map_err(|e| (400, "bad_request".into(), format!("请求含非法 NUL 字节：{e}")))?;

        // Invoke Swift callback while holding read lock on `semantic_bridge` (so unbind waits
        // for any in-flight call), strictly OUTSIDE all `Library` locks.
        let raw_json_opt: Option<String> = {
            let guard = self
                .shared
                .semantic_bridge
                .read()
                .unwrap_or_else(|e| e.into_inner());
            let Some(slot) = *guard else {
                return Err((
                    503,
                    "semantic_bridge_unavailable".into(),
                    "语义搜索桥接未就绪（请确认 TroveNative 已注册本地语义引擎）".into(),
                ));
            };
            let ptr_res = catch_unwind(AssertUnwindSafe(|| {
                (slot.cb)(slot.user_data as *mut c_void, req_cstr.as_ptr())
            }));
            match ptr_res {
                Ok(ptr) if !ptr.is_null() => {
                    let copied = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
                    unsafe { libc::free(ptr as *mut c_void) };
                    Some(copied)
                }
                Ok(_) => None,
                Err(_) => {
                    return Err((
                        500,
                        "bridge_panic".into(),
                        "语义桥接回调内部异常".into(),
                    ));
                }
            }
        };

        let Some(raw_json) = raw_json_opt else {
            return Err((
                503,
                "semantic_bridge_unavailable".into(),
                "语义引擎返回空结果（模型可能未安装或尚未就绪）".into(),
            ));
        };

        let parsed: Value = serde_json::from_str(&raw_json).map_err(|e| {
            (
                500,
                "invalid_bridge_response".into(),
                format!("语义桥接返回非法 JSON：{e}"),
            )
        })?;

        let mut model: Option<String> = None;
        let mut indexed_count: Option<u64> = None;
        let raw_items: Vec<Value> = if let Some(arr) = parsed.as_array() {
            arr.clone()
        } else if let Some(obj) = parsed.as_object() {
            let ok_false = obj.get("ok").and_then(|v| v.as_bool()) == Some(false)
                || obj.get("status").and_then(|v| v.as_str()) == Some("error");
            if ok_false {
                let code = obj
                    .get("code")
                    .or_else(|| obj.get("reason"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("search_failed")
                    .to_string();
                let msg = obj
                    .get("message")
                    .or_else(|| obj.get("error"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("语义搜索不可用")
                    .to_string();
                let status = match code.as_str() {
                    "bad_request" | "invalid_query" => 400,
                    "model_not_installed"
                    | "index_empty"
                    | "no_library"
                    | "semantic_bridge_unavailable" => 503,
                    _ => 503,
                };
                return Err((status, code, msg));
            }
            model = obj
                .get("model")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            indexed_count = obj.get("indexedCount").and_then(|v| v.as_u64());
            obj.get("items")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default()
        } else {
            return Err((
                500,
                "invalid_bridge_response".into(),
                "语义桥接返回结构不支持".into(),
            ));
        };

        // Extract candidate `(id, score)` list from Swift callback.
        let mut cands: Vec<(String, f64)> = Vec::with_capacity(raw_items.len());
        let mut cand_ids: Vec<String> = Vec::with_capacity(raw_items.len());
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
            cands.push((id.to_string(), score));
            cand_ids.push(id.to_string());
        }

        // MANDATORY Rust-side `mcp_context = true` filtering: drop all `mcp_visible = 0` & deleted items.
        let filtered_items: Vec<Value> = {
            let l = bound.inner.read_lib();
            let visible_map: HashMap<&str, &ItemRecord> = if cand_ids.is_empty() {
                HashMap::new()
            } else {
                let (rows, _) = l.query(&QueryParams {
                    ids: Some(&cand_ids),
                    limit: Some(cand_ids.len()),
                    include_deleted: false,
                    mcp_context: true,
                    ..Default::default()
                });
                rows.into_iter().map(|r| (r.id.as_str(), r)).collect()
            };
            let mut seen = HashSet::new();
            let mut out = Vec::with_capacity(req_limit.min(visible_map.len()));
            for (id, score) in cands {
                if out.len() >= req_limit {
                    break;
                }
                if !seen.insert(id.clone()) {
                    continue;
                }
                let Some(&rec) = visible_map.get(id.as_str()) else {
                    continue;
                };
                if l.is_rec_mcp_hidden(rec) || rec.is_deleted {
                    continue;
                }
                out.push(json!({
                    "id": rec.id,
                    "score": score,
                    "name": rec.name,
                    "ext": rec.ext.as_str(),
                }));
            }
            out
        };

        Ok(json!({
            "query": query,
            "negativeQuery": neg_clean,
            "items": filtered_items,
            "returned": filtered_items.len(),
            "model": model,
            "indexedCount": indexed_count,
        }))
    }

    fn handle_similar_search(
        &self,
        req: SimilarSearchRequest,
    ) -> Result<Value, (u16, String, String)> {
        if !req.has_any_signal() {
            return Err((
                400,
                "bad_request".into(),
                "similar 查重至少需要提供 url / sha256 / query / title / itemId / imageBase64 / colors 之一"
                    .into(),
            ));
        }
        let Some(bound) = self.shared.bound_snapshot() else {
            return Err((503, "no_library".into(), "Trove 尚未打开资源库".into()));
        };

        let limit = req.effective_limit();
        let phash_threshold = req.threshold.unwrap_or(8).clamp(0, 16);
        let mut matches: Vec<Value> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();
        let mut modes_used: Vec<&'static str> = Vec::new();
        let mut has_exact = false;

        let build_match_entry = |l: &Library,
                                 rec: &ItemRecord,
                                 lib_id: &str,
                                 sha_hex: Option<String>,
                                 score: f64,
                                 match_kind: &str,
                                 distance: Option<u32>|
         -> Value {
            let mut canonical = format!("trove://a/{lib_id}/{}", rec.id);
            if let Some(ref h) = sha_hex {
                if h.len() >= 16 {
                    canonical.push_str(&format!("?sha256={}", &h[..16]));
                }
            }
            let mut obj = json!({
                "id": rec.id,
                "name": rec.name,
                "ext": rec.ext.as_str(),
                "score": score,
                "matchKind": match_kind,
                "width": rec.width,
                "height": rec.height,
                "star": rec.star.unwrap_or(0),
                "tags": rec.tags,
                "url": rec.url,
                "sha256": sha_hex,
                "libraryId": lib_id,
                "canonicalUri": canonical,
            });
            if let Some(d) = distance {
                obj["distance"] = json!(d);
            }
            let _ = l;
            obj
        };

        let (lib_id, sha_map): (String, HashMap<String, String>) = {
            let l = bound.inner.read_lib();
            let lid = l.library_id.clone().unwrap_or_else(|| {
                trove_core::platform::stable_library_key_in(&self.shared.state_dir, &l.path)
            });
            let mut smap = HashMap::new();
            if let Some(ref mtx) = l.store {
                if let Ok(guard) = mtx.lock() {
                    if let Ok(hashes) = guard.load_asset_cas_hashes(0) {
                        for (aid, cas) in hashes {
                            if let Some(raw) = cas.sha256 {
                                let mut hex = String::with_capacity(raw.len() * 2);
                                for b in raw {
                                    hex.push_str(&format!("{b:02x}"));
                                }
                                smap.insert(aid, hex);
                            }
                        }
                    }
                }
            }
            (lid, smap)
        };

        // 1. Exact URL / SHA-256 pre-dedup matches (strictly NO_MCP + Vault filtered)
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
                let l = bound.inner.read_lib();
                if let Some(arr) = chk_val.get("matches").and_then(Value::as_array) {
                    for m in arr {
                        if matches.len() >= limit {
                            break;
                        }
                        let Some(id) = m
                            .get("itemId")
                            .or_else(|| m.get("id"))
                            .and_then(Value::as_str)
                        else {
                            continue;
                        };
                        let Some(&idx) = l.id_to_idx.get(id) else {
                            continue;
                        };
                        let rec = &l.records[idx];
                        if rec.is_deleted || l.is_rec_mcp_hidden(rec) || l.is_item_in_vault(rec) {
                            continue;
                        }
                        if !seen.insert(rec.id.clone()) {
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
                        matches.push(build_match_entry(
                            &l,
                            rec,
                            &lib_id,
                            sha_map.get(&rec.id).cloned(),
                            1.0,
                            kind,
                            Some(0),
                        ));
                    }
                }
            }
        }

        // 2. Perceptual 64-bit dHash match from `imageBase64` / `dataUrl` or `itemId`
        let target_dhash: Option<u64> = if let Some(raw_img) = req
            .image_base64
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            match decode_validated_cover_image(raw_img) {
                Ok((bytes, ext)) => {
                    let tmp_path = std::env::temp_dir().join(format!(
                        "trove_sim_{}_{}.{ext}",
                        std::process::id(),
                        now_ms()
                    ));
                    let dh = if std::fs::write(&tmp_path, &bytes).is_ok() {
                        let h = trove_core::phash::dhash_file(&tmp_path);
                        let _ = std::fs::remove_file(&tmp_path);
                        h
                    } else {
                        None
                    };
                    dh
                }
                Err(_) => None,
            }
        } else if let Some(ref iid) = req.item_id {
            let l = bound.inner.read_lib();
            l.id_to_idx
                .get(iid.trim())
                .map(|&idx| &l.records[idx])
                .filter(|rec| !rec.is_deleted && !l.is_rec_mcp_hidden(rec) && !l.is_item_in_vault(rec))
                .and_then(|rec| rec.original.as_deref())
                .and_then(trove_core::phash::dhash_file)
        } else {
            None
        };

        if let Some(q_hash) = target_dhash {
            if matches.len() < limit {
                let l = bound.inner.read_lib();
                let mut ph_hits: Vec<(u32, usize)> = Vec::new();
                for (idx, rec) in l.records.iter().enumerate() {
                    if rec.is_deleted || l.is_rec_mcp_hidden(rec) || l.is_item_in_vault(rec) {
                        continue;
                    }
                    if req.item_id.as_deref() == Some(rec.id.as_str()) {
                        continue;
                    }
                    if seen.contains(&rec.id) {
                        continue;
                    }
                    let Some(ref p) = rec.original else {
                        continue;
                    };
                    if let Some(h) = trove_core::phash::dhash_file(p) {
                        let dist = trove_core::phash::hamming(q_hash, h);
                        if dist <= phash_threshold {
                            ph_hits.push((dist, idx));
                        }
                    }
                }
                ph_hits.sort_by_key(|&(d, i)| (d, i));
                if !ph_hits.is_empty() && !modes_used.contains(&"phash") {
                    modes_used.push("phash");
                }
                for (dist, idx) in ph_hits {
                    if matches.len() >= limit {
                        break;
                    }
                    let rec = &l.records[idx];
                    if !seen.insert(rec.id.clone()) {
                        continue;
                    }
                    let score = (1.0 - (dist as f64 / 64.0)).clamp(0.0, 1.0);
                    matches.push(build_match_entry(
                        &l,
                        rec,
                        &lib_id,
                        sha_map.get(&rec.id).cloned(),
                        score,
                        "phash",
                        Some(dist),
                    ));
                }
            }
        }

        // 3. Semantic bridge (when query/title present), with FTS5/lexical fallback
        if matches.len() < limit {
            if let Some(q) = req.effective_query() {
                let mut got_semantic = false;
                let sreq = SemanticSearchRequest {
                    query: q.to_string(),
                    negative_query: None,
                    limit: Some(limit),
                };
                if let Ok(sem) = self.handle_semantic_search(sreq) {
                    let l = bound.inner.read_lib();
                    if let Some(arr) = sem.get("items").and_then(Value::as_array) {
                        for it in arr {
                            if matches.len() >= limit {
                                break;
                            }
                            let Some(id) = it.get("id").and_then(Value::as_str) else {
                                continue;
                            };
                            let Some(&idx) = l.id_to_idx.get(id) else {
                                continue;
                            };
                            let rec = &l.records[idx];
                            if rec.is_deleted
                                || l.is_rec_mcp_hidden(rec)
                                || l.is_item_in_vault(rec)
                            {
                                continue;
                            }
                            if !seen.insert(rec.id.clone()) {
                                continue;
                            }
                            got_semantic = true;
                            let score = it
                                .get("score")
                                .and_then(Value::as_f64)
                                .unwrap_or(0.5);
                            matches.push(build_match_entry(
                                &l,
                                rec,
                                &lib_id,
                                sha_map.get(&rec.id).cloned(),
                                score,
                                "semantic",
                                None,
                            ));
                        }
                    }
                }
                if got_semantic && !modes_used.contains(&"semantic") {
                    modes_used.push("semantic");
                }
                if matches.len() < limit {
                    let l = bound.inner.read_lib();
                    let (rows, _) = l.query(&QueryParams {
                        q: Some(q),
                        limit: Some(limit * 2),
                        include_deleted: false,
                        mcp_context: true,
                        ..Default::default()
                    });
                    let mut added_lex = false;
                    for (rank, rec) in rows.into_iter().enumerate() {
                        if matches.len() >= limit {
                            break;
                        }
                        if rec.is_deleted || l.is_rec_mcp_hidden(rec) || l.is_item_in_vault(rec) {
                            continue;
                        }
                        if !seen.insert(rec.id.clone()) {
                            continue;
                        }
                        added_lex = true;
                        let score = (1.0 / (1.0 + (rank as f64) * 0.15)).clamp(0.1, 0.95);
                        matches.push(build_match_entry(
                            &l,
                            rec,
                            &lib_id,
                            sha_map.get(&rec.id).cloned(),
                            score,
                            "lexical",
                            None,
                        ));
                    }
                    if added_lex && !modes_used.contains(&"lexical") {
                        modes_used.push("lexical");
                    }
                }
            }
        }

        // 4. Optional color palette similarity fallback (OKLab)
        if matches.len() < limit && !req.colors.is_empty() {
            if let Ok(norm) = trove_ingest::normalize_hex_palette_colors(&req.colors) {
                if let Some(first_hex) = norm.first() {
                    if let Some(target_rgb) = trove_types::value_to_rgb(&json!(first_hex)) {
                        let target_lab = trove_types::rgb_to_oklab(target_rgb);
                        let l = bound.inner.read_lib();
                        let mut color_hits: Vec<(f64, usize)> = Vec::new();
                        for (idx, rec) in l.records.iter().enumerate() {
                            if rec.is_deleted
                                || l.is_rec_mcp_hidden(rec)
                                || l.is_item_in_vault(rec)
                                || seen.contains(&rec.id)
                            {
                                continue;
                            }
                            let dom_rgb = rec
                                .first_palette_color
                                .or_else(|| rec.palettes.first().map(|p| p.0));
                            if let Some(rgb) = dom_rgb {
                                let lab = trove_types::rgb_to_oklab(rgb);
                                let d = trove_types::oklab_dist_sq(target_lab, lab).sqrt() as f64;
                                if d <= 0.25 {
                                    color_hits.push((d, idx));
                                }
                            }
                        }
                        color_hits.sort_by(|a, b| a.0.total_cmp(&b.0));
                        if !color_hits.is_empty() && !modes_used.contains(&"color") {
                            modes_used.push("color");
                        }
                        for (dist, idx) in color_hits {
                            if matches.len() >= limit {
                                break;
                            }
                            let rec = &l.records[idx];
                            if !seen.insert(rec.id.clone()) {
                                continue;
                            }
                            let score = (1.0 - (dist / 0.35)).clamp(0.0, 1.0);
                            matches.push(build_match_entry(
                                &l,
                                rec,
                                &lib_id,
                                sha_map.get(&rec.id).cloned(),
                                score,
                                "color",
                                None,
                            ));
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

    fn on_pairing_pin_issued(&self, info: &PairingPinInfo, client: Option<&str>) {
        let rev = self
            .shared
            .bound_snapshot()
            .map(|b| b.inner.read_lib().rev)
            .unwrap_or(0);
        self.shared.sink.emit(
            EVENT_PAIRING_PIN_ISSUED,
            rev,
            &json!({
                "pin": info.pin,
                "expiresAtMs": info.expires_at_ms,
                "ttlSeconds": info.ttl_seconds,
                "client": client,
            }),
        );
    }
}

struct RuntimeWatchHandler {
    shared: Arc<IngestShared>,
}

impl WatchBatchHandler for RuntimeWatchHandler {
    fn on_stable_batch(&self, batch: WatchImportBatch) -> Result<HashSet<PathBuf>, String> {
        let Some(bound) = self.shared.bound_snapshot() else {
            return Err("资源库未绑定".into());
        };
        let rule = &batch.rule;
        let base_folder_id: Option<String> = rule
            .folder_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && bound.inner.read_lib().folder_nodes.contains_key(*s))
            .map(str::to_string);

        let mut imported_summaries: Vec<(String, String, Option<String>)> = Vec::new();
        let (all_imported_ids, failed_paths, final_rev) = {
            let _wguard = bound.inner.lock_write();
            let _flock = {
                let rlib = bound.inner.read_lib();
                ensure_writable_for_lib(&bound.lib_path, Some(&*rlib), false).map_err(|e| {
                    bound.inner.invalidate_writable_cache();
                    e.to_string()
                })?;
                acquire_write_lock_for_lib(&bound.lib_path, Some(&*rlib))
                    .map_err(|e| e.to_string())?
            };

            let res = import_stable_watch_batch(
                &bound.inner.lib,
                &bound.lib_path,
                &batch,
                bound.journal_dir.as_deref(),
                true,
                &|| bound.inner.mark_self_write(),
            )?;

            let rev = IngestShared::sync_imported_ids_and_summaries(
                &bound,
                &res.imported_ids,
                res.meta_changed,
                None,
                &mut imported_summaries,
            );
            (res.imported_ids, res.failed_paths, rev)
        };
        // Files already imported must still be marked seen in the watch ledger.
        let final_rev = match final_rev {
            Ok(rev) => rev,
            Err(e) => {
                self.on_error(&rule.id, &rule.dir, &IngestShared::refresh_failed(e).2);
                return Ok(failed_paths);
            }
        };

        // Emit event AFTER dropping all locks!
        if !all_imported_ids.is_empty() {
            self.shared.push_recent_items("watch", &imported_summaries);
            let items_payload: Vec<Value> = imported_summaries
                .iter()
                .map(|(id, name, fid)| json!({"id": id, "name": name, "folderId": fid, "source": "watch"}))
                .collect();
            let ev_val = json!({
                "source": "watch",
                "ruleId": rule.id,
                "dir": rule.dir,
                "imported": all_imported_ids.len(),
                "ids": all_imported_ids,
                "folderId": base_folder_id,
                "items": items_payload,
                "libRev": final_rev,
            });
            self.shared.sink.emit(EVENT_WATCH_IMPORT, final_rev, &ev_val);
            self.shared
                .publish_bus_event(EVENT_WATCH_IMPORT, final_rev, &ev_val);
        }

        Ok(failed_paths)
    }

    fn on_error(&self, rule_id: &str, dir: &str, message: &str) {
        let rev = self
            .shared
            .bound_snapshot()
            .map(|b| b.inner.read_lib().rev)
            .unwrap_or(0);
        self.shared.sink.emit(
            EVENT_WATCH_ERROR,
            rev,
            &json!({
                "ruleId": rule_id,
                "dir": dir,
                "message": message,
            }),
        );
    }

    fn on_inplace_changes(
        &self,
        _root_dir: &Path,
        changed_paths: Vec<PathBuf>,
        full_scan: bool,
    ) -> Result<usize, String> {
        let Some(bound) = self.shared.bound_snapshot() else {
            return Ok(0);
        };
        let str_paths: Vec<String> = changed_paths
            .into_iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        let Some((rep, final_rev)) =
            reconcile_inplace_two_phase(&bound.inner, &str_paths, full_scan, true, true)
                .map_err(|e| e.to_string())?
        else {
            return Ok(0);
        };
        let touched = rep.added + rep.updated + rep.moved + rep.relinked + rep.restored + rep.missing;
        if touched > 0 || rep.folders_changed {
            let ev_val = json!({
                "source": "inplace_watch",
                "added": rep.added,
                "updated": rep.updated,
                "moved": rep.moved,
                "relinked": rep.relinked,
                "restored": rep.restored,
                "missing": rep.missing,
                "foldersChanged": rep.folders_changed,
                "offlineReadOnly": rep.offline,
                "touchedIds": rep.touched_ids,
                "libRev": final_rev,
            });
            self.shared.sink.emit(EVENT_LIBRARY_CHANGED, final_rev, &ev_val);
            self.shared
                .publish_bus_event(EVENT_LIBRARY_CHANGED, final_rev, &ev_val);
        }
        Ok(touched)
    }
}

pub struct TroveIngestRuntime {
    shared: Arc<IngestShared>,
    http: Mutex<Option<LoopbackHttpServer>>,
    #[cfg(unix)]
    uds: Mutex<Option<UdsBusServer>>,
    http_last_error: Mutex<Option<String>>,
    watch: Mutex<WatchEngine>,
}

impl TroveIngestRuntime {
    pub(crate) fn set_semantic_bridge(
        &self,
        cb: TroveSemanticBridgeCallback,
        user_data: *mut c_void,
    ) {
        let mut guard = self
            .shared
            .semantic_bridge
            .write()
            .unwrap_or_else(|e| e.into_inner());
        *guard = cb.map(|f| SemanticBridgeSlot {
            cb: f,
            user_data: user_data as usize,
        });
    }
}

struct FfiBatchImportHost {
    inner: Arc<TroveLibInner>,
    sink: EventSink,
}

impl BatchImportHost for FfiBatchImportHost {
    fn preflight(&self, need_dup_index: bool) -> Result<LibraryImportPreflight, String> {
        let l = self.inner.read_lib();
        Ok(LibraryImportPreflight::from_library(&l, need_dup_index))
    }

    fn mark_self_write(&self) {
        self.inner.mark_self_write();
    }

    fn commit_chunk(&self, records: Vec<ItemRecord>, meta_changed: bool) -> u64 {
        let _wguard = self.inner.lock_write();
        let mut w = self.inner.write_lib();
        w.apply_records_batch(records, meta_changed);
        w.rev
    }

    fn emit_event(&self, finished: bool, lib_rev: u64, snapshot: &ImportJobSnapshot) {
        let kind = if finished {
            EVENT_IMPORT_FINISHED
        } else {
            EVENT_IMPORT_PROGRESS
        };
        if let Ok(val) = serde_json::to_value(snapshot) {
            self.sink.emit(kind, lib_rev, &val);
        }
    }

    fn ensure_managed_folders(
        &self,
        parent_id: Option<&str>,
        rel_paths: &[Vec<String>],
    ) -> Result<(HashMap<Vec<String>, String>, Vec<FolderRow>, Vec<Value>), String> {
        let _wguard = self.inner.lock_write();
        let l = self.inner.read_lib();
        let mtx = l
            .store
            .as_ref()
            .ok_or_else(|| "managed store unavailable".to_string())?;
        let mut s = mtx.lock().unwrap_or_else(|e| e.into_inner());
        s.ensure_folder_paths(parent_id, rel_paths, false, "导入目录树")
            .map_err(|e| e.to_string())
    }

    fn commit_managed_chunk(
        &self,
        upserts: &[AssetUpsert],
        mut records: Vec<ItemRecord>,
        meta_changed: bool,
    ) -> Result<(Vec<UndoOp>, Vec<UndoOp>, Vec<String>, u64), String> {
        // Copy probed EXIF/AI summaries from `upserts` onto `records` so streaming imports
        // immediately participate in in-memory EXIF/AI search without a cold reload.
        if !upserts.is_empty() && !records.is_empty() {
            let mut meta_by_id: HashMap<&str, (Option<Box<ExifSummary>>, Option<Box<AiMetaSummary>>)> =
                HashMap::with_capacity(upserts.len());
            for up in upserts {
                let ex = up.exif.as_ref().and_then(ExifSummary::from_store_row);
                let ai = up.ai_meta.as_ref().and_then(AiMetaSummary::from_store_row);
                if ex.is_some() || ai.is_some() {
                    meta_by_id.insert(up.asset.id.as_str(), (ex, ai));
                }
            }
            if !meta_by_id.is_empty() {
                for rec in &mut records {
                    if let Some((ex, ai)) = meta_by_id.remove(rec.id.as_str()) {
                        if rec.exif.is_none() {
                            rec.exif = ex;
                        }
                        if rec.ai_meta.is_none() {
                            rec.ai_meta = ai;
                        }
                    }
                }
            }
        }
        let _wguard = self.inner.lock_write();
        let mut w = self.inner.write_lib();
        let (u_ops, r_ops, touched) = if !upserts.is_empty() {
            let mtx = w
                .store
                .as_ref()
                .ok_or_else(|| "managed store unavailable".to_string())?;
            let mut s = mtx.lock().unwrap_or_else(|e| e.into_inner());
            s.upsert_assets_batch_without_undo(upserts)
                .map_err(|e| e.to_string())?
        } else {
            (Vec::new(), Vec::new(), Vec::new())
        };
        w.apply_delta_batch(LibraryDeltaBatch {
            upserted: records,
            deleted_ids: Vec::new(),
            meta_changed,
            history: None,
        });
        Ok((u_ops, r_ops, touched, w.rev))
    }

    fn finalize_managed_undo(
        &self,
        op: &str,
        label: &str,
        undo_ops: &[UndoOp],
        redo_ops: &[UndoOp],
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> Result<u64, String> {
        let _wguard = self.inner.lock_write();
        let mut w = self.inner.write_lib();
        let rep = {
            let mtx = w
                .store
                .as_ref()
                .ok_or_else(|| "managed store unavailable".to_string())?;
            let mut s = mtx.lock().unwrap_or_else(|e| e.into_inner());
            s.commit_custom_undo_entry(
                op,
                label,
                undo_ops,
                redo_ops,
                touched_assets,
                touched_folders,
            )
            .map_err(|e| e.to_string())?
        };
        w.history_state = rep.history;
        w.rev += 1;
        Ok(w.rev)
    }

    fn reconcile_inplace_paths(&self, paths: &[PathBuf]) -> Result<u64, String> {
        let str_paths: Vec<String> = paths
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        match reconcile_inplace_two_phase(&self.inner, &str_paths, false, true, false)
            .map_err(|e| e.to_string())? {
            Some((_, rev)) => Ok(rev),
            None => Ok(self.inner.read_lib().rev),
        }
    }

    fn commit_v3_enrichments(
        &self,
        root_id: &str,
        enrichments: &[V3ProbeEnrichment],
        bundles: &[PlannedBundle],
    ) -> Result<u64, String> {
        if enrichments.is_empty() && bundles.is_empty() {
            return Ok(self.inner.read_lib().rev);
        }
        let _wguard = self.inner.lock_write();
        let mut w = self.inner.write_lib();
        let report = {
            let mtx = w
                .store
                .as_ref()
                .ok_or_else(|| "managed store unavailable".to_string())?;
            let mut s = mtx.lock().unwrap_or_else(|e| e.into_inner());
            s.apply_v3_import_enrichments(root_id, enrichments, bundles)
                .map_err(|e| e.to_string())?
        };
        if !report.touched_asset_ids.is_empty() {
            w.sync_from_store_delta(&report.touched_asset_ids, false, None)
                .map_err(|e| IngestShared::refresh_failed(e).2)?;
        }
        Ok(w.rev)
    }
}

pub struct TroveImportJob {
    job: Mutex<BatchImportJob>,
}

// ============================================================================
// C-ABI Exports (14 functions here + `trove_lib_last_self_write_ms` in lib.rs)
// ============================================================================

#[no_mangle]
pub extern "C" fn trove_ingest_runtime_create(
    state_dir_utf8: *const c_char,
    cb: TroveIngestEventCallback,
    user_data: *mut c_void,
) -> *mut TroveIngestRuntime {
    ffi_guard(std::ptr::null_mut(), || {
        let sdir = cstr_opt(state_dir_utf8)
            .map(PathBuf::from)
            .unwrap_or_else(|| state_dir_default(None));
        let initial_watch_cfg = WatchEngine::load_config_file(&sdir);
        let init_defaults = CollectDefaults {
            folder_id: initial_watch_cfg.collect_default_folder_id.clone(),
            tags: initial_watch_cfg.collect_default_tags.clone(),
        };
        let shared = Arc::new(IngestShared {
            state_dir: sdir.clone(),
            sink: EventSink::new(cb, user_data),
            event_bus: Arc::new(UdsEventBus::new()),
            bound: RwLock::new(None),
            collect_defaults: RwLock::new(init_defaults),
            collected_urls: Mutex::new(HashMap::new()),
            recent_imports: Mutex::new(VecDeque::new()),
            semantic_bridge: RwLock::new(None),
        });
        let watch_handler = Arc::new(RuntimeWatchHandler {
            shared: shared.clone(),
        });
        let watch = WatchEngine::new(sdir, watch_handler);
        Box::into_raw(Box::new(TroveIngestRuntime {
            shared,
            http: Mutex::new(None),
            #[cfg(unix)]
            uds: Mutex::new(None),
            http_last_error: Mutex::new(None),
            watch: Mutex::new(watch),
        }))
    })
}

#[no_mangle]
pub extern "C" fn trove_ingest_runtime_free(rt: *mut TroveIngestRuntime) {
    ffi_guard((), || {
        if rt.is_null() {
            return;
        }
        let boxed = unsafe { Box::from_raw(rt) };
        // Explicitly stop and join UDS + HTTP + Watch background threads BEFORE dropping.
        #[cfg(unix)]
        if let Ok(mut ug) = boxed.uds.lock() {
            if let Some(mut bus) = ug.take() {
                bus.stop();
            }
        }
        if let Ok(mut hg) = boxed.http.lock() {
            if let Some(mut srv) = hg.take() {
                srv.stop();
            }
        }
        if let Ok(mut wg) = boxed.watch.lock() {
            wg.stop();
        }
        if let Ok(mut sg) = boxed.shared.semantic_bridge.write() {
            *sg = None;
        }
        if let Ok(mut bg) = boxed.shared.bound.write() {
            *bg = None;
        }
        drop(boxed);
    });
}

#[no_mangle]
pub extern "C" fn trove_ingest_bind_library(
    rt: *mut TroveIngestRuntime,
    lib: *mut TroveLib,
    journal_dir_utf8: *const c_char,
) -> bool {
    ffi_guard(false, || {
        if rt.is_null() {
            return false;
        }
        let runtime = unsafe { &*rt };
        let jdir = cstr_opt(journal_dir_utf8).map(PathBuf::from);
        if lib.is_null() {
            {
                let mut bg = runtime
                    .shared
                    .bound
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                *bg = None;
            }
            runtime
                .watch
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .bind_library_with_mode(None, None);
            if let Ok(hg) = runtime.http.lock() {
                if let Some(ref srv) = *hg {
                    srv.refresh_discovery();
                }
            }
            return true;
        }
        let handle = unsafe { &*lib };
        let inner = handle.clone_inner();
        let (lib_path, lib_mode) = {
            let r = inner.read_lib();
            (r.path.clone(), r.mode)
        };
        let new_bound = BoundLibrary {
            inner,
            lib_path: lib_path.clone(),
            journal_dir: jdir,
        };
        runtime.shared.reload_persisted_collected_urls(&new_bound);
        {
            let mut bg = runtime
                .shared
                .bound
                .write()
                .unwrap_or_else(|e| e.into_inner());
            *bg = Some(new_bound);
        }
        runtime
            .watch
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .bind_library_with_mode(Some(lib_path), Some(lib_mode));
        if let Ok(hg) = runtime.http.lock() {
            if let Some(ref srv) = *hg {
                srv.refresh_discovery();
            }
        }
        true
    })
}

fn http_status_json(
    info: Option<&LoopbackHttpInfo>,
    fallback_preferred: Option<u16>,
    last_error: Option<Option<String>>,
    include_active: bool,
) -> Value {
    let mut obj = match info {
        Some(i) => json!({
            "running": i.running,
            "host": i.host,
            "port": i.port,
            "preferredPort": i.preferred_port,
            "fallbackUsed": i.fallback_used,
            "tokenEnabled": i.token_enabled,
        }),
        None => {
            let mut v = json!({
                "running": false,
                "host": "127.0.0.1",
                "port": 0,
                "fallbackUsed": false,
                "tokenEnabled": false,
            });
            if let Some(pp) = fallback_preferred {
                v["preferredPort"] = json!(pp);
            }
            v
        }
    };
    if include_active {
        obj["activeCollects"] = json!(info.map_or(0, |i| i.active_collects));
    }
    if let Some(err) = last_error {
        obj["lastError"] = json!(err);
    }
    obj
}

#[no_mangle]
pub extern "C" fn trove_ingest_http_start(
    rt: *mut TroveIngestRuntime,
    preferred_port: u16,
    fallback_span: u16,
    auth_token_utf8: *const c_char,
) -> bool {
    ffi_guard(false, || {
        if rt.is_null() {
            return false;
        }
        let runtime = unsafe { &*rt };
        let token = cstr_opt(auth_token_utf8).map(str::to_string);

        // Stop any existing UDS + HTTP servers first.
        #[cfg(unix)]
        {
            let mut ug = runtime.uds.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(mut old_bus) = ug.take() {
                old_bus.stop();
            }
        }
        {
            let mut hg = runtime.http.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(mut old) = hg.take() {
                old.stop();
            }
        }

        let backend = Arc::new(RuntimeHttpBackend {
            shared: runtime.shared.clone(),
        });

        let start_res = LoopbackHttpServer::start_with_state_dir(
            preferred_port,
            fallback_span,
            token,
            Some(runtime.shared.state_dir.clone()),
            backend.clone(),
        );
        let (ok, status_payload) = match start_res {
            Ok(srv) => {
                #[cfg(unix)]
                {
                    if let Ok(uds_srv) = UdsBusServer::start(
                        &runtime.shared.state_dir,
                        backend,
                        runtime.shared.event_bus.clone(),
                        Some(srv.pairing_control_handle()),
                    ) {
                        srv.set_socket_path(Some(
                            uds_srv.socket_path().to_string_lossy().into_owned(),
                        ));
                        *runtime.uds.lock().unwrap_or_else(|e| e.into_inner()) = Some(uds_srv);
                    }
                }
                let info = srv.info();
                *runtime
                    .http_last_error
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = None;
                *runtime.http.lock().unwrap_or_else(|e| e.into_inner()) = Some(srv);
                (true, http_status_json(Some(&info), None, None, false))
            }
            Err(err) => {
                *runtime
                    .http_last_error
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = Some(err.clone());
                (
                    false,
                    http_status_json(None, Some(preferred_port), Some(Some(err)), false),
                )
            }
        };

        let rev = runtime
            .shared
            .bound_snapshot()
            .map(|b| b.inner.read_lib().rev)
            .unwrap_or(0);
        runtime
            .shared
            .sink
            .emit(EVENT_HTTP_STATUS, rev, &status_payload);
        ok
    })
}

#[no_mangle]
pub extern "C" fn trove_ingest_http_stop(rt: *mut TroveIngestRuntime) {
    ffi_guard((), || {
        if rt.is_null() {
            return;
        }
        let runtime = unsafe { &*rt };
        #[cfg(unix)]
        {
            let mut ug = runtime.uds.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(mut bus) = ug.take() {
                bus.stop();
            }
        }
        let stopped = {
            let mut hg = runtime.http.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(mut srv) = hg.take() {
                srv.stop();
                true
            } else {
                false
            }
        };
        if stopped {
            let rev = runtime
                .shared
                .bound_snapshot()
                .map(|b| b.inner.read_lib().rev)
                .unwrap_or(0);
            runtime.shared.sink.emit(
                EVENT_HTTP_STATUS,
                rev,
                &http_status_json(None, None, None, false),
            );
        }
    });
}

#[no_mangle]
pub extern "C" fn trove_ingest_http_set_token(
    rt: *mut TroveIngestRuntime,
    auth_token_utf8: *const c_char,
) -> bool {
    ffi_guard(false, || {
        if rt.is_null() {
            return false;
        }
        let runtime = unsafe { &*rt };
        let token = cstr_opt(auth_token_utf8).map(str::to_string);
        let status_payload = {
            let hg = runtime.http.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(ref srv) = *hg {
                srv.set_token(token);
                let info = srv.info();
                Some(http_status_json(Some(&info), None, None, false))
            } else {
                None
            }
        };
        if let Some(payload) = status_payload {
            let rev = runtime
                .shared
                .bound_snapshot()
                .map(|b| b.inner.read_lib().rev)
                .unwrap_or(0);
            runtime.shared.sink.emit(EVENT_HTTP_STATUS, rev, &payload);
            true
        } else {
            false
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_ingest_status_json(rt: *const TroveIngestRuntime) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if rt.is_null() {
            return std::ptr::null_mut();
        }
        let runtime = unsafe { &*rt };
        let http_err = runtime
            .http_last_error
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let (http_json, pairing_json) = {
            let hg = runtime.http.lock().unwrap_or_else(|e| e.into_inner());
            let info_opt = hg.as_ref().map(LoopbackHttpServer::info);
            let pair_opt = hg.as_ref().and_then(LoopbackHttpServer::active_pairing_pin);
            let p_json = match pair_opt {
                Some(p) => json!({
                    "active": true,
                    "pin": p.pin,
                    "expiresAtMs": p.expires_at_ms,
                    "ttlSeconds": p.ttl_seconds,
                }),
                None => json!({
                    "active": false,
                    "pin": Value::Null,
                    "expiresAtMs": Value::Null,
                    "ttlSeconds": PIN_PAIRING_TTL_SECS,
                }),
            };
            (
                http_status_json(info_opt.as_ref(), Some(0), Some(http_err), true),
                p_json,
            )
        };
        #[cfg(unix)]
        let bus_json = {
            let ug = runtime.uds.lock().unwrap_or_else(|e| e.into_inner());
            match ug.as_ref().map(UdsBusServer::info) {
                Some(bi) => json!({
                    "running": bi.running,
                    "socketPath": bi.socket_path,
                    "subscribers": bi.subscribers,
                    "latestSeq": bi.latest_seq,
                }),
                None => json!({
                    "running": false,
                    "socketPath": Value::Null,
                    "subscribers": 0,
                    "latestSeq": runtime.shared.event_bus.latest_seq(),
                }),
            }
        };
        #[cfg(not(unix))]
        let bus_json = json!({
            "running": false,
            "socketPath": Value::Null,
            "subscribers": 0,
            "latestSeq": 0,
        });
        let lib_json = if let Some(bound) = runtime.shared.bound_snapshot() {
            let l = bound.inner.read_lib();
            json!({
                "bound": true,
                "path": l.path.to_string_lossy(),
                "name": l.name,
                "rev": l.rev,
            })
        } else {
            json!({
                "bound": false,
                "path": Value::Null,
                "name": Value::Null,
                "rev": 0,
            })
        };
        let watch_st = runtime
            .watch
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .status();
        let recent = runtime.shared.recent_snapshot();

        into_c_string(
            json!({
                "http": http_json,
                "bus": bus_json,
                "pairing": pairing_json,
                "library": lib_json,
                "watch": watch_status_value(&watch_st),
                "recentImports": recent,
            })
            .to_string(),
        )
    })
}

#[no_mangle]
pub extern "C" fn trove_ingest_collect_json(
    rt: *mut TroveIngestRuntime,
    request_json_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_ingest_collect_json"),
        || {
            if rt.is_null() {
                return json_err_str("null ingest runtime");
            }
            let runtime = unsafe { &*rt };
            let raw = cstr_opt(request_json_utf8).unwrap_or("{}");
            let req: CollectRequest = match serde_json::from_str(raw) {
                Ok(r) => r,
                Err(e) => return json_err_str(&format!("invalid collect request JSON: {e}")),
            };
            match runtime.shared.execute_collect(
                req,
                "direct_collect",
                EVENT_LIBRARY_CHANGED,
                false,
            ) {
                Ok(data) => into_c_string(json!({"status": "success", "data": data}).to_string()),
                Err((_, trove_write::response::COMMITTED_REFRESH_FAILED, msg)) => {
                    crate::ffi_util::json_committed_err(&msg)
                }
                Err((_, _, msg)) => json_err_str(&msg),
            }
        },
    )
}

#[no_mangle]
pub extern "C" fn trove_watch_configure_json(
    rt: *mut TroveIngestRuntime,
    config_json_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_watch_configure_json"),
        || {
            if rt.is_null() {
                return json_err_str("null ingest runtime");
            }
            let runtime = unsafe { &*rt };
            let mut wg = runtime.watch.lock().unwrap_or_else(|e| e.into_inner());
            let Some(raw) = cstr_opt(config_json_utf8) else {
                let st = wg.status();
                return into_c_string(
                    json!({"status": "success", "data": watch_status_value(&st)}).to_string(),
                );
            };
            let cfg: WatchConfig = match serde_json::from_str(raw) {
                Ok(c) => c,
                Err(e) => return json_err_str(&format!("invalid watch config JSON: {e}")),
            };
            match wg.configure(cfg) {
                Ok(applied) => {
                    {
                        let mut dg = runtime
                            .shared
                            .collect_defaults
                            .write()
                            .unwrap_or_else(|e| e.into_inner());
                        dg.folder_id = applied.collect_default_folder_id.clone();
                        dg.tags = applied.collect_default_tags.clone();
                    }
                    let st = wg.status();
                    into_c_string(
                        json!({"status": "success", "data": watch_status_value(&st)}).to_string(),
                    )
                }
                Err(err_msg) => into_c_string(
                    json!({
                        "status": "error",
                        "code": "invalid_watch_dir",
                        "message": err_msg,
                    })
                    .to_string(),
                ),
            }
        },
    )
}

#[no_mangle]
pub extern "C" fn trove_watch_scan_now(rt: *mut TroveIngestRuntime) -> bool {
    ffi_guard(false, || {
        if rt.is_null() {
            return false;
        }
        let runtime = unsafe { &*rt };
        runtime
            .watch
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .scan_now()
    })
}

#[no_mangle]
pub extern "C" fn trove_import_start_json(
    lib: *mut TroveLib,
    req_json_utf8: *const c_char,
    jdir_utf8: *const c_char,
    cb: TroveIngestEventCallback,
    user_data: *mut c_void,
) -> *mut TroveImportJob {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let raw = cstr_opt(req_json_utf8).unwrap_or("{}");
        let Ok(req) = serde_json::from_str::<BatchImportRequest>(raw) else {
            return std::ptr::null_mut();
        };
        let jdir = cstr_opt(jdir_utf8).map(PathBuf::from);
        let handle = unsafe { &*lib };
        let host = Arc::new(FfiBatchImportHost {
            inner: handle.clone_inner(),
            sink: EventSink::new(cb, user_data),
        });
        let job = BatchImportJob::start(req, jdir, host);
        Box::into_raw(Box::new(TroveImportJob {
            job: Mutex::new(job),
        }))
    })
}

#[no_mangle]
pub extern "C" fn trove_import_cancel(job: *mut TroveImportJob) {
    ffi_guard((), || {
        if job.is_null() {
            return;
        }
        let j = unsafe { &*job };
        j.job.lock().unwrap_or_else(|e| e.into_inner()).cancel();
    });
}

#[no_mangle]
pub extern "C" fn trove_import_status_json(job: *const TroveImportJob) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if job.is_null() {
            return std::ptr::null_mut();
        }
        let j = unsafe { &*job };
        let snap = j
            .job
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .status_snapshot();
        into_c_string(serde_json::to_string(&snap).unwrap_or_else(|_| "{}".into()))
    })
}

#[no_mangle]
pub extern "C" fn trove_import_job_free(job: *mut TroveImportJob) {
    ffi_guard((), || {
        if job.is_null() {
            return;
        }
        let boxed = unsafe { Box::from_raw(job) };
        if let Ok(mut g) = boxed.job.lock() {
            g.cancel();
            g.wait_and_close();
        }
        drop(boxed);
    });
}

#[cfg(test)]
mod wave1a_tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn persisted_collected_source_urls_survive_restart() {
        let base = std::env::temp_dir().join(format!(
            "trove_ffi_collect_persist_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let lib_dir = base.join("Persist.trovelib");
        let state_dir = base.join("state");
        std::fs::create_dir_all(&state_dir).unwrap();

        let mut store = trove_store::Store::create_managed(&lib_dir, "Persist").unwrap();
        let rel = trove_store::managed_media_rel_path("A1", "shot", "png");
        let abs = lib_dir.join("media").join(&rel);
        std::fs::create_dir_all(abs.parent().unwrap()).unwrap();
        std::fs::write(
            &abs,
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82",
        )
        .unwrap();
        store
            .upsert_assets_batch(
                &[trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: "A1".into(),
                        root_id: "managed".into(),
                        rel_path: rel,
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "shot".into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(1.0),
                        height: Some(1.0),
                        size_bytes: 67,
                        duration_sec: None,
                        btime_ms: 1000,
                        mtime_ms: 1000,
                        file_mtime_ns: 0,
                        star: 0,
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: "https://example.com/page/42".into(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec![],
                    tags: vec![],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "seed A1",
            )
            .unwrap();
        drop(store);

        let cdn_url = "https://cdn.example.net/originals/hash1234.png";
        let c_lib = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
        let c_state = CString::new(state_dir.to_string_lossy().as_ref()).unwrap();

        // Session 1: open library, bind ingest runtime, record CDN URL (persists into workflow_kv)
        {
            let lib_ptr = crate::trove_lib_open(c_lib.as_ptr(), std::ptr::null());
            assert!(!lib_ptr.is_null());
            let rt_ptr = trove_ingest_runtime_create(c_state.as_ptr(), None, std::ptr::null_mut());
            assert!(!rt_ptr.is_null());
            assert!(trove_ingest_bind_library(rt_ptr, lib_ptr, std::ptr::null()));

            let rt = unsafe { &*rt_ptr };
            let bound = rt.shared.bound_snapshot().expect("bound library");
            rt.shared
                .record_collected_urls(&bound, &[(cdn_url.to_string(), "A1".to_string())]);

            trove_ingest_runtime_free(rt_ptr);
            crate::trove_lib_free(lib_ptr);
        }

        // Session 2 (simulated restart with brand-new runtime & library handle):
        {
            let lib_ptr = crate::trove_lib_open(c_lib.as_ptr(), std::ptr::null());
            assert!(!lib_ptr.is_null());
            let rt_ptr = trove_ingest_runtime_create(c_state.as_ptr(), None, std::ptr::null_mut());
            assert!(!rt_ptr.is_null());
            assert!(trove_ingest_bind_library(rt_ptr, lib_ptr, std::ptr::null()));

            let rt = unsafe { &*rt_ptr };
            let backend = RuntimeHttpBackend {
                shared: rt.shared.clone(),
            };
            let res = backend
                .handle_collect_check(CollectCheckRequest {
                    url: None,
                    urls: vec![
                        cdn_url.to_string(),
                        "https://cdn.example.net/originals/never_collected.png".to_string(),
                    ],
                    sha256: None,
                    sha256s: vec![],
                })
                .unwrap();
            assert_eq!(res["existingUrls"], json!([cdn_url]));
            assert_eq!(res["matches"][0]["itemId"], json!("A1"));

            trove_ingest_runtime_free(rt_ptr);
            crate::trove_lib_free(lib_ptr);
        }

        let _ = std::fs::remove_dir_all(&base);
    }
}
