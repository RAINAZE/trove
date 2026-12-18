//! C-ABI static library bridging Swift AppKit/SwiftUI/Metal native macOS UI directly
//! into `trove-core` and `trove-write` with zero HTTP IPC hop and strict panic isolation.

pub mod ai_ffi;
mod ffi_util;
pub mod ingest_ffi;
pub mod layout;
pub mod mcp_ffi;
pub mod query_ffi;
pub mod store_ffi;
pub mod tokenizer;
pub mod vec_ffi;
pub mod write_ffi;

use serde_json::{json, Map, Value};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::fmt::Write as _;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, RwLock, RwLockReadGuard, RwLockWriteGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use trove_core::platform::{
    resolve_library_identity_in, reveal_in_file_manager, state_dir_default, LibraryIdentity,
};
use trove_core::record::palette_ratio_from_u16;
use trove_core::{extract_prompt_vars, query_ex, ItemRecord, Library, LibraryMode, QueryParams};
use trove_store::{resolve_state_attachment_path, InPlaceOpenOptions, STATE_ATTACHMENTS_PREFIX};
use trove_types::{
    format_key, traits_to_names, AssetDomain, AssetRepresentation, CardGrammar, CompoundKind,
    FORMAT_ORDER, KNOWN_EXT_TABLE, TAXONOMY_VERSION,
};
use trove_write::ensure_writable_for_lib;

pub(crate) use ffi_util::*;

pub use ai_ffi::*;
pub use ingest_ffi::*;
pub use layout::*;
pub use mcp_ffi::*;
pub use query_ffi::*;
pub use store_ffi::*;
pub use vec_ffi::*;
pub use write_ffi::*;

thread_local! {
    static LAST_FFI_ERROR: RefCell<Option<String>> = const { RefCell::new(None) };
}

pub(crate) fn set_last_error(code: &str, message: &str, detail: Option<&str>) {
    let payload = json!({
        "code": code,
        "message": message,
        "detail": detail,
    })
    .to_string();
    LAST_FFI_ERROR.with(|slot| {
        *slot.borrow_mut() = Some(payload);
    });
}

pub(crate) fn clear_last_error() {
    LAST_FFI_ERROR.with(|slot| {
        *slot.borrow_mut() = None;
    });
}

const WRITABLE_CACHE_TTL: Duration = Duration::from_secs(2);

#[derive(Default)]
pub(crate) struct ViewMetaState {
    pub collapsed_groups: HashSet<String>,
    pub stack_counts: HashMap<String, u16>,
    pub hidden_ids: HashSet<String>,
    pub triage_map: HashMap<String, u8>,
    pub meta_rev: u64,
}

/// Lock ordering invariant (never invert): `write_mutex -> lib -> view_meta` (`writable_cache` & `smart_folder_counts_cache` & `device_info` are leaf-only).
pub(crate) struct TroveLibInner {
    pub(crate) write_mutex: Mutex<()>,
    pub(crate) lib: RwLock<Library>,
    pub(crate) cache_dir: Option<PathBuf>,
    pub(crate) writable_cache: Mutex<Option<(Instant, bool)>>,
    pub(crate) smart_folder_counts_cache: Mutex<Option<(u64, Vec<Value>)>>,
    pub(crate) view_meta: RwLock<ViewMetaState>,
    pub(crate) last_self_write_ms: AtomicU64,
    pub(crate) device_info: Mutex<(Option<String>, Option<String>)>,
}

impl TroveLibInner {
    #[inline]
    pub(crate) fn read_lib(&self) -> RwLockReadGuard<'_, Library> {
        self.lib.read().unwrap_or_else(|e| e.into_inner())
    }

    #[inline]
    pub(crate) fn write_lib(&self) -> RwLockWriteGuard<'_, Library> {
        self.lib.write().unwrap_or_else(|e| e.into_inner())
    }

    #[inline]
    pub(crate) fn read_view_meta(&self) -> RwLockReadGuard<'_, ViewMetaState> {
        self.view_meta.read().unwrap_or_else(|e| e.into_inner())
    }

    #[inline]
    pub(crate) fn write_view_meta(&self) -> RwLockWriteGuard<'_, ViewMetaState> {
        self.view_meta.write().unwrap_or_else(|e| e.into_inner())
    }

    #[inline]
    pub(crate) fn lock_write(&self) -> MutexGuard<'_, ()> {
        self.write_mutex.lock().unwrap_or_else(|e| e.into_inner())
    }

    #[inline]
    pub(crate) fn mark_self_write(&self) {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        self.last_self_write_ms.fetch_max(now, Ordering::AcqRel);
    }

    #[inline]
    pub(crate) fn last_self_write_ms(&self) -> u64 {
        self.last_self_write_ms.load(Ordering::Acquire)
    }

    pub(crate) fn invalidate_writable_cache(&self) {
        let mut guard = self.writable_cache.lock().unwrap_or_else(|e| e.into_inner());
        *guard = None;
    }

    pub(crate) fn cached_is_writable_with_lib(&self, lib: &Library, force_refresh: bool) -> bool {
        let store_blocked = lib.store.as_ref().is_some_and(|mtx| {
            let s = mtx.lock().unwrap_or_else(|e| e.into_inner());
            !s.is_writable()
        });
        if !lib.is_writable_state() || store_blocked {
            let mut guard = self.writable_cache.lock().unwrap_or_else(|e| e.into_inner());
            *guard = Some((Instant::now(), false));
            return false;
        }
        if !force_refresh {
            let guard = self.writable_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((ts, val)) = *guard {
                if ts.elapsed() < WRITABLE_CACHE_TTL {
                    return val;
                }
            }
        }
        let val = ensure_writable_for_lib(&lib.path, Some(lib), false).is_ok();
        let mut guard = self.writable_cache.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some((Instant::now(), val));
        val
    }
}

pub struct TroveLib {
    pub(crate) inner: Arc<TroveLibInner>,
}

impl TroveLib {
    #[inline]
    pub(crate) fn clone_inner(&self) -> Arc<TroveLibInner> {
        self.inner.clone()
    }

    #[inline]
    #[doc(hidden)]
    pub fn read_lib(&self) -> RwLockReadGuard<'_, Library> {
        self.inner.read_lib()
    }

    #[inline]
    pub(crate) fn write_lib(&self) -> RwLockWriteGuard<'_, Library> {
        self.inner.write_lib()
    }

    #[inline]
    pub(crate) fn read_view_meta(&self) -> RwLockReadGuard<'_, ViewMetaState> {
        self.inner.read_view_meta()
    }

    #[inline]
    pub(crate) fn write_view_meta(&self) -> RwLockWriteGuard<'_, ViewMetaState> {
        self.inner.write_view_meta()
    }

    #[inline]
    #[doc(hidden)]
    pub fn lock_write(&self) -> MutexGuard<'_, ()> {
        self.inner.lock_write()
    }

    #[inline]
    pub(crate) fn mark_self_write(&self) {
        self.inner.mark_self_write();
    }

    #[inline]
    pub(crate) fn last_self_write_ms(&self) -> u64 {
        self.inner.last_self_write_ms()
    }
}

enum QueryPositions {
    Dense(Box<[u32]>),
    Sparse(HashMap<u32, u32>),
}

pub struct TroveQuery {
    pub(crate) indices: Vec<usize>,
    pub(crate) max_idx: usize,
    pub(crate) total: usize,
    pub(crate) total_bytes: u64,
    pos_map: OnceLock<QueryPositions>,
}

impl TroveQuery {
    #[doc(hidden)]
    pub fn from_raw_indices(indices: Vec<usize>) -> Self {
        let max_idx = indices.iter().copied().max().unwrap_or(0);
        let total = indices.len();
        Self {
            indices,
            max_idx,
            total,
            total_bytes: 0,
            pos_map: OnceLock::new(),
        }
    }
}

#[doc(hidden)]
pub fn guard_panic<T, F: FnOnce() -> T>(fallback: T, f: F) -> T {
    ffi_util::ffi_guard(fallback, f)
}

#[repr(C)]
pub struct TroveIdBlob {
    pub offsets: *const u32,
    pub data: *const u8,
    pub count: usize,
    pub data_len: usize,
}

#[repr(C)]
pub(crate) struct OwnedIdBlob {
    pub(crate) result: TroveIdBlob,
    pub(crate) _offsets: Box<[u32]>,
    pub(crate) _data: Box<[u8]>,
}

pub(crate) fn resolve_ffi_state_dir(cache_dir: Option<&Path>) -> PathBuf {
    if let Ok(env_dir) = std::env::var("TROVE_STATE_DIR") {
        if !env_dir.trim().is_empty() {
            return state_dir_default(None);
        }
    }
    if let Some(cd) = cache_dir {
        if cd.file_name().and_then(|s| s.to_str()) == Some("libindex") {
            if let Some(parent) = cd.parent() {
                return parent.to_path_buf();
            }
        }
    }
    state_dir_default(None)
}

pub(crate) fn resolve_ffi_library_identity(handle: &TroveLib, lib_path: &Path) -> LibraryIdentity {
    let sdir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
    resolve_library_identity_in(&sdir, lib_path)
}

pub(crate) fn cached_is_writable(handle: &TroveLib, lib: &Library, force_refresh: bool) -> bool {
    handle.inner.cached_is_writable_with_lib(lib, force_refresh)
}

pub(crate) fn invalidate_writable_cache(handle: &TroveLib) {
    handle.inner.invalidate_writable_cache();
}

/// Full reload while preserving in-memory AI overlays (OCR & people).
/// Caller MUST hold `handle.write_mutex`.
pub(crate) fn reload_under_write_lock(handle: &TroveLib) -> bool {
    let (lib_path, mode, state_dir, library_id, overlays) = {
        let l = handle.read_lib();
        (
            l.path.clone(),
            l.mode,
            l.state_dir.clone(),
            l.library_id.clone(),
            l.extract_overlays(),
        )
    };
    let fresh_res = if mode == LibraryMode::InPlace {
        let sdir = state_dir
            .unwrap_or_else(|| resolve_ffi_state_dir(handle.inner.cache_dir.as_deref()));
        let opts = InPlaceOpenOptions {
            initial_scan: Some(false),
            library_id,
            ..Default::default()
        };
        Library::open_inplace(&lib_path, &sdir, &opts)
    } else {
        Library::open(&lib_path, handle.inner.cache_dir.as_deref())
    };
    let Ok(mut fresh) = fresh_res else {
        return false;
    };
    if handle.inner.cache_dir.is_some() && !fresh.cache_hit {
        let _ = fresh.write_index_cache();
    }
    if !overlays.is_empty() {
        fresh.restore_overlays(overlays);
    }
    // Re-apply registered runtime device identity onto the freshly reopened Store (zero DB write).
    let (dev_id, host_name) = handle
        .inner
        .device_info
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    if dev_id.is_some() || host_name.is_some() {
        if let Some(ref mtx) = fresh.store {
            let mut s = mtx.lock().unwrap_or_else(|e| e.into_inner());
            s.set_device_info(dev_id, host_name);
        }
    }
    handle.write_lib().replace_after_reload(fresh);
    invalidate_writable_cache(handle);
    true
}

/// Build hierarchical folder tree JSON with recursive item counts.
/// When `filter_vault` is `true`, strips locked Private Vault folders & items (zero-leak parity).
pub(crate) fn build_folder_tree_json(
    nodes: &[Value],
    l: &Library,
    filter_vault: bool,
) -> (Vec<Value>, HashSet<u32>) {
    let mut out = Vec::with_capacity(nodes.len());
    let mut union_ids = HashSet::new();
    for n in nodes {
        let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if filter_vault && l.is_folder_in_vault(&fid) {
            continue;
        }
        let name = n.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let source = n
            .get("source")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("virtual")
            .to_string();
        let fs_rel_dir = n
            .get("fsRelDir")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let icon_color = n
            .get("iconColor")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let order_by = n
            .get("orderBy")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let sort_increase = n.get("sortIncrease").and_then(|v| v.as_bool());
        let mut sub_ids: HashSet<u32> = l
            .folder_items
            .get(&fid)
            .map(|v| {
                if filter_vault {
                    v.iter()
                        .copied()
                        .filter(|&idx| {
                            l.records
                                .get(idx as usize)
                                .is_some_and(|rec| !l.is_item_in_vault(rec))
                        })
                        .collect()
                } else {
                    v.iter().copied().collect()
                }
            })
            .unwrap_or_default();
        let own = sub_ids.len();
        let children = if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
            if !ch.is_empty() {
                let (ch_json, ch_ids) = build_folder_tree_json(ch, l, filter_vault);
                sub_ids.extend(ch_ids);
                ch_json
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };
        let count = sub_ids.len();
        union_ids.extend(sub_ids);
        let mut obj = Map::new();
        obj.insert("id".into(), Value::String(fid));
        obj.insert("name".into(), Value::String(name));
        obj.insert("count".into(), json!(count));
        obj.insert("own".into(), json!(own));
        obj.insert("source".into(), Value::String(source));
        if let Some(rel) = fs_rel_dir {
            obj.insert("fsRelDir".into(), Value::String(rel));
        }
        if let Some(col) = icon_color {
            obj.insert("iconColor".into(), Value::String(col));
        }
        if let Some(ob) = order_by {
            obj.insert("orderBy".into(), Value::String(ob));
        }
        if let Some(inc) = sort_increase {
            obj.insert("sortIncrease".into(), Value::Bool(inc));
        }
        if !children.is_empty() {
            obj.insert("children".into(), Value::Array(children));
        }
        out.push(Value::Object(obj));
    }
    (out, union_ids)
}

pub(crate) struct ExtendedSyncInfo {
    pub is_cloud_path: bool,
    pub cloud_provider: Option<&'static str>,
    pub sync_safe_mode: bool,
    pub store_suspended: bool,
    pub has_sync_conflict: bool,
    pub conflict_files: Vec<String>,
    pub data_version: i64,
    pub last_writer_device: Option<String>,
    pub last_writer_host: Option<String>,
    pub last_writer_ts_ms: Option<i64>,
    pub is_catalog_dataless: bool,
    pub xmp_mode: &'static str,
}

pub(crate) fn extended_sync_info_for_lib(l: &Library) -> ExtendedSyncInfo {
    let cloud_provider = trove_store::cloud_provider_for_path(&l.path);
    let is_cloud_path = cloud_provider.is_some();
    if let Some(ref mtx) = l.store {
        let s = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let mut conflicts = s.sync_conflict_files().to_vec();
        if conflicts.is_empty() && l.mode == LibraryMode::ManagedV1 {
            conflicts = trove_store::scan_sync_conflict_files(&l.path);
        }
        let has_conflict = s.has_sync_conflict() || !conflicts.is_empty();
        let (lw_dev, lw_host, lw_ts) = s.last_writer_info();
        let is_cat_dataless = trove_store::is_cloud_evicted_path(s.db_path());
        return ExtendedSyncInfo {
            is_cloud_path,
            cloud_provider,
            sync_safe_mode: s.is_sync_safe_mode(),
            store_suspended: s.is_suspended(),
            has_sync_conflict: has_conflict,
            conflict_files: conflicts,
            data_version: s.data_version(),
            last_writer_device: lw_dev,
            last_writer_host: lw_host,
            last_writer_ts_ms: lw_ts,
            is_catalog_dataless: is_cat_dataless,
            xmp_mode: s.xmp_mode().as_str(),
        };
    }
    let conflicts = trove_store::scan_sync_conflict_files(&l.path);
    let is_cat_dataless = trove_store::is_cloud_evicted_path(&l.path.join("metadata.json"));
    ExtendedSyncInfo {
        is_cloud_path,
        cloud_provider,
        sync_safe_mode: false,
        store_suspended: false,
        has_sync_conflict: !conflicts.is_empty(),
        conflict_files: conflicts,
        data_version: 0,
        last_writer_device: None,
        last_writer_host: None,
        last_writer_ts_ms: None,
        is_catalog_dataless: is_cat_dataless,
        xmp_mode: "off",
    }
}

pub(crate) fn sync_state_for_lib(l: &Library) -> (bool, bool, Vec<String>, bool, &'static str) {
    let info = extended_sync_info_for_lib(l);
    (
        info.sync_safe_mode,
        info.has_sync_conflict,
        info.conflict_files,
        info.is_cloud_path,
        info.xmp_mode,
    )
}

#[no_mangle]
pub extern "C" fn trove_lib_open(path_utf8: *const c_char, cache_dir_utf8: *const c_char) -> *mut TroveLib {
    ffi_guard(std::ptr::null_mut(), || {
        clear_last_error();
        let Some(p) = cstr_opt(path_utf8) else {
            set_last_error("invalid_arg", "trove_lib_open: missing path", None);
            return std::ptr::null_mut();
        };
        let cdir = cstr_opt(cache_dir_utf8).map(PathBuf::from);
        let mut lib = match Library::open(Path::new(p), cdir.as_deref()) {
            Ok(l) => l,
            Err(e) => {
                set_last_error("lib_open_failed", &e, Some(p));
                return std::ptr::null_mut();
            }
        };
        if cdir.is_some() && !lib.cache_hit {
            let _ = lib.write_index_cache();
        }
        wrap_opened_lib(lib, cdir)
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_last_self_write_ms(lib: *const TroveLib) -> u64 {
    ffi_guard(0, || {
        if lib.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        handle.last_self_write_ms()
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_free(lib: *mut TroveLib) {
    ffi_guard((), || {
        if !lib.is_null() {
            unsafe {
                drop(Box::from_raw(lib));
            }
        }
    });
}

#[no_mangle]
pub extern "C" fn trove_lib_rev(lib: *const TroveLib) -> u64 {
    ffi_guard(0, || {
        if lib.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        handle.read_lib().rev
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_cache_hit(lib: *const TroveLib) -> u8 {
    ffi_guard(0, || {
        if lib.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        if handle.read_lib().cache_hit { 1 } else { 0 }
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_item_count(lib: *const TroveLib) -> usize {
    ffi_guard(0, || {
        if lib.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        handle.read_lib().records.len()
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_is_writable(lib: *const TroveLib) -> bool {
    ffi_guard(false, || {
        if lib.is_null() {
            return false;
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        cached_is_writable(handle, &l, false)
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_reload(lib: *mut TroveLib) -> bool {
    ffi_guard(false, || {
        if lib.is_null() {
            return false;
        }
        let handle = unsafe { &*lib };
        let _guard = handle.lock_write();
        reload_under_write_lock(handle)
    })
}

fn top_counts<'a>(
    counts: impl IntoIterator<Item = (&'a str, usize)>,
    limit: usize,
    key: &str,
) -> Vec<Value> {
    let mut rows: Vec<_> = counts.into_iter().collect();
    let rank = |a: &(&str, usize), b: &(&str, usize)| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0));
    if rows.len() > limit {
        rows.select_nth_unstable_by(limit, rank);
        rows.truncate(limit);
    }
    rows.sort_unstable_by(rank);
    rows.into_iter().map(|(name, count)| json!({(key): name, "count": count})).collect()
}

#[no_mangle]
pub extern "C" fn trove_lib_summary_json(lib: *const TroveLib) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let tags_json = top_counts(l.tag_counts.iter().map(|(k, &v)| (k.as_str(), v)), 5000, "name");
        let exts_json = top_counts(l.exts.iter().map(|(k, &v)| (k.as_str(), v)), 80, "ext");

        let mut fmt_totals: HashMap<&'static str, usize> = HashMap::new();
        for (ext, &cnt) in &l.exts {
            let fk = if ext == "?" { "other" } else { format_key(ext) };
            *fmt_totals.entry(fk).or_insert(0) += cnt;
        }
        let format_counts: Vec<Value> = FORMAT_ORDER
            .iter()
            .filter_map(|&(key, label)| {
                let count = fmt_totals.get(key).copied().unwrap_or(0);
                if count > 0 {
                    Some(json!({"key": key, "label": label, "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let smart_folders_json: Vec<Value> = {
            let cached = {
                let g = handle
                    .inner
                    .smart_folder_counts_cache
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                g.as_ref().and_then(|(rev, vals)| {
                    if *rev == l.rev {
                        Some(vals.clone())
                    } else {
                        None
                    }
                })
            };
            if let Some(vals) = cached {
                vals
            } else {
                let computed: Vec<Value> = l
                    .smart_folders
                    .iter()
                    .enumerate()
                    .map(|(idx, sf)| {
                        let mut cloned = sf.clone();
                        if let Some(obj) = cloned.as_object_mut() {
                            let norm_conds = match obj.get("conditions") {
                                Some(Value::Array(a)) => Value::Array(a.clone()),
                                Some(Value::Object(_)) => json!([obj.get("conditions").unwrap()]),
                                _ => Value::Array(Vec::new()),
                            };
                            obj.insert("conditions".into(), norm_conds.clone());
                            if idx < 64 {
                                let count = if norm_conds.as_array().is_some_and(|a| !a.is_empty())
                                {
                                    let qp = QueryParams {
                                        conditions: Some(&norm_conds),
                                        limit: Some(0),
                                        need_bytes: false,
                                        count_only: true,
                                        ..Default::default()
                                    };
                                    query_ex(&l, &qp).1
                                } else {
                                    0
                                };
                                obj.insert("count".into(), json!(count));
                            }
                        }
                        cloned
                    })
                    .collect();
                let mut g = handle
                    .inner
                    .smart_folder_counts_cache
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                *g = Some((l.rev, computed.clone()));
                computed
            }
        };

        let tag_groups_json: Vec<Value> = l
            .tag_groups
            .iter()
            .filter_map(|g| {
                let obj = g.as_object()?;
                let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").trim();
                if id.is_empty() {
                    return None;
                }
                let name = obj.get("name").and_then(|v| v.as_str()).unwrap_or("");
                let color = obj.get("color").and_then(|v| v.as_str()).unwrap_or("");
                let tags: Vec<Value> = obj
                    .get("tags")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|x| x.as_str().map(|s| Value::String(s.to_string())))
                            .collect()
                    })
                    .unwrap_or_default();
                let mut out = Map::new();
                out.insert("id".into(), Value::String(id.to_string()));
                out.insert("name".into(), Value::String(name.to_string()));
                out.insert("color".into(), Value::String(color.to_string()));
                out.insert("tags".into(), Value::Array(tags));
                if let Some(desc) = obj
                    .get("description")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    out.insert("description".into(), Value::String(desc.to_string()));
                }
                Some(Value::Object(out))
            })
            .collect();

        let missing_ids_json: Vec<String> = if l.missing_ids.is_empty() {
            Vec::new()
        } else {
            let mut mids: Vec<String> = l
                .missing_ids
                .iter()
                .filter(|id| {
                    l.id_to_idx
                        .get(id.as_str())
                        .is_some_and(|&idx| !l.records[idx].is_deleted)
                })
                .cloned()
                .collect();
            mids.sort();
            if mids.len() > 5000 {
                mids.truncate(5000);
            }
            mids
        };

        let (folder_tree, _) = build_folder_tree_json(&l.folders, &l, false);
        let sync_info = extended_sync_info_for_lib(&l);
        let writable =
            !sync_info.has_sync_conflict && !sync_info.store_suspended && cached_is_writable(handle, &l, false);
        let identity = resolve_ffi_library_identity(handle, &l.path);
        let effective_key = l
            .library_id
            .clone()
            .unwrap_or_else(|| identity.library_key.clone());
        let history = store_ffi::history_state_for_lib(handle, &l);
        let mut folder_privacy_obj = Map::new();
        for (fid, pf) in &l.folder_privacy {
            folder_privacy_obj.insert(
                fid.clone(),
                json!({
                    "aiIndexingAllowed": pf.ai_indexing_allowed,
                    "mcpVisible": pf.mcp_visible,
                    "cloudAiAllowed": pf.cloud_ai_allowed,
                }),
            );
        }

        let dom_lens: [usize; trove_types::ASSET_DOMAIN_COUNT] =
            std::array::from_fn(|i| l.domain_items[i].len());
        let (domain_counts, representation_counts) =
            Library::domain_rep_counts_json(&dom_lens, &l.repr_counts);

        let source_provider: Option<String> = l.store.as_ref().and_then(|mtx| {
            mtx.lock()
                .ok()
                .and_then(|s| s.source_provider())
        });

        let mut payload = json!({
            "name": l.name,
            "path": l.path.to_string_lossy(),
            "library_key": effective_key,
            "legacy_sha1_key": identity.legacy_library_key,
            "libraryKind": l.mode.wire_kind(),
            "offlineReadOnly": l.is_offline_readonly,
            "syncSafeMode": sync_info.sync_safe_mode,
            "hasSyncConflict": sync_info.has_sync_conflict,
            "conflictFiles": sync_info.conflict_files,
            "isCloudSyncedPath": sync_info.is_cloud_path,
            "cloudProvider": sync_info.cloud_provider,
            "isCatalogDataless": sync_info.is_catalog_dataless,
            "storeSuspended": sync_info.store_suspended,
            "dataVersion": sync_info.data_version,
            "lastWriterDevice": sync_info.last_writer_device,
            "lastWriterHost": sync_info.last_writer_host,
            "lastWriterTsMs": sync_info.last_writer_ts_ms,
            "xmpMode": sync_info.xmp_mode,
            "canUndo": history.can_undo,
            "canRedo": history.can_redo,
            "undoLabel": history.undo_label.unwrap_or_default(),
            "redoLabel": history.redo_label.unwrap_or_default(),
            "folderPrivacy": Value::Object(folder_privacy_obj),
            "itemCount": l.records.len(),
            "aliveCount": l.alive_count,
            "aliveBytes": l.alive_bytes,
            "deletedCount": l.deleted_set_idx.len(),
            "unfiledCount": l.unfiled_set.len(),
            "untaggedCount": l.untagged_set.len(),
            "missingCount": l.missing_alive_count,
            "missingIds": missing_ids_json,
            "writable": writable,
            "starCounts": l.star_counts,
            "folders": l.flat_folders,
            "folderTree": folder_tree,
            "smartFolders": smart_folders_json,
            "tagGroups": tag_groups_json,
            "tags": tags_json,
            "exts": exts_json,
            "formatCounts": format_counts,
            "stats": l.summary_stats(),
        });
        if let Some(obj) = payload.as_object_mut() {
            obj.insert("sourceProvider".into(), json!(source_provider));
        }
        if let Some(obj) = payload.as_object_mut() {
            obj.insert("taxonomyVersion".into(), json!(TAXONOMY_VERSION));
            obj.insert("domainCounts".into(), Value::Array(domain_counts));
            obj.insert("representationCounts".into(), Value::Array(representation_counts));
            obj.insert("extTable".into(), json!(KNOWN_EXT_TABLE));
        }
        into_c_string(payload.to_string())
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_all_item_ids_blob(lib: *const TroveLib) -> *mut TroveIdBlob {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let count = l.records.len();
        let mut offsets = Vec::with_capacity(count + 1);
        let total_bytes: usize = l.records.iter().map(|r| r.id.len()).sum();
        let mut data = Vec::with_capacity(total_bytes);
        for r in &l.records {
            offsets.push(data.len() as u32);
            data.extend_from_slice(r.id.as_bytes());
        }
        offsets.push(data.len() as u32);
        pack_id_blob(offsets, data, count)
    })
}

#[no_mangle]
pub extern "C" fn trove_id_blob_free(blob: *mut TroveIdBlob) {
    ffi_guard((), || {
        if !blob.is_null() {
            unsafe {
                let owned = blob as *mut OwnedIdBlob;
                drop(Box::from_raw(owned));
            }
        }
    });
}

#[no_mangle]
pub extern "C" fn trove_item_media_info(
    lib: *const TroveLib,
    item_idx: u32,
    out_thumb_max_dim: *mut u16,
    out_orig_max_dim: *mut u32,
    out_mtime_ns: *mut i64,
) -> bool {
    ffi_guard(false, || {
        if lib.is_null() {
            return false;
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let Some(rec) = l.records.get(item_idx as usize) else {
            return false;
        };
        if !out_thumb_max_dim.is_null() {
            unsafe { *out_thumb_max_dim = rec.thumb_max_dim; }
        }
        if !out_orig_max_dim.is_null() {
            let orig_max = rec
                .width
                .unwrap_or(0.0)
                .max(rec.height.unwrap_or(0.0))
                .max(0.0)
                .min(u32::MAX as f64) as u32;
            unsafe { *out_orig_max_dim = orig_max; }
        }
        if !out_mtime_ns.is_null() {
            unsafe { *out_mtime_ns = rec.thumb_mtime_ns; }
        }
        true
    })
}

fn write_bytes_compact(out: &mut String, bytes: i64) {
    let b = bytes.max(0) as f64;
    if b < 1000.0 {
        let _ = write!(out, "{:.0} B", b);
    } else if b < 1_000_000.0 {
        let _ = write!(out, "{:.0} KB", b / 1000.0);
    } else if b < 1_000_000_000.0 {
        let _ = write!(out, "{:.1} MB", b / 1_000_000.0);
    } else {
        let _ = write!(out, "{:.2} GB", b / 1_000_000_000.0);
    }
}

fn write_item_caption(
    out: &mut String,
    rec: &ItemRecord,
    include_name: bool,
    include_dims: bool,
    include_size: bool,
) {
    if include_name && !rec.name.is_empty() {
        out.push_str(&rec.name);
    }
    let has_dims = include_dims
        && rec.width.is_some_and(|w| w > 0.0)
        && rec.height.is_some_and(|h| h > 0.0);
    let has_size = include_size && rec.size.is_some_and(|s| s > 0);
    if has_dims || has_size {
        if !out.is_empty() {
            out.push('\n');
        }
        if has_dims {
            let w = rec.width.unwrap_or(0.0).max(0.0) as u32;
            let h = rec.height.unwrap_or(0.0).max(0.0) as u32;
            let _ = write!(out, "{w}×{h}");
        }
        if has_dims && has_size {
            out.push_str(" · ");
        }
        if has_size {
            write_bytes_compact(out, rec.size.unwrap_or(0));
        }
    }
}

/// C-ABI v1 runtime negotiation & struct-layout handshake metadata (`sizeof == 40`).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TroveAbiInfo {
    pub struct_size: u32,
    pub abi_major: u32,
    pub abi_minor: u32,
    pub schema_version: u32,
    pub feature_flags: u64,
    pub rect_v4_size: u32,
    pub params_v3_size: u32,
    pub summary_v4_size: u32,
    pub _reserved: u32,
}

pub const TROVE_ABI_FEATURE_V4_LAYOUT_EX: u64 = 1 << 0;
pub const TROVE_ABI_FEATURE_VEC_BINARY: u64 = 1 << 1;
pub const TROVE_ABI_FEATURE_CLI_RUN: u64 = 1 << 2;
pub const TROVE_ABI_FEATURE_SCHEMA_V4: u64 = 1 << 3;
pub const TROVE_ABI_FEATURE_BM25_FTS5: u64 = 1 << 4;

/// Populate caller-owned `TroveAbiInfo` with C-ABI v1 version, Schema v4 version,
/// feature bitmask, and compile-time struct byte sizes for runtime ABI verification.
#[no_mangle]
pub extern "C" fn trove_abi_info(out_info: *mut TroveAbiInfo) -> bool {
    ffi_guard(false, || {
        if out_info.is_null() {
            set_last_error("invalid_arg", "trove_abi_info: null out_info", None);
            return false;
        }
        let info = TroveAbiInfo {
            struct_size: std::mem::size_of::<TroveAbiInfo>() as u32,
            abi_major: 1,
            abi_minor: 0,
            schema_version: trove_store::SCHEMA_VERSION as u32,
            feature_flags: TROVE_ABI_FEATURE_V4_LAYOUT_EX
                | TROVE_ABI_FEATURE_VEC_BINARY
                | TROVE_ABI_FEATURE_CLI_RUN
                | TROVE_ABI_FEATURE_SCHEMA_V4
                | TROVE_ABI_FEATURE_BM25_FTS5,
            rect_v4_size: std::mem::size_of::<TroveCardRectV4>() as u32,
            params_v3_size: std::mem::size_of::<TroveLayoutParamsV3>() as u32,
            summary_v4_size: std::mem::size_of::<TroveLayoutSummaryV4>() as u32,
            _reserved: 0,
        };
        unsafe {
            *out_info = info;
        }
        true
    })
}

#[no_mangle]
pub extern "C" fn trove_item_thumb_path(lib: *const TroveLib, item_idx: u32) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let Some(rec) = l.records.get(item_idx as usize) else {
            return std::ptr::null_mut();
        };
        let Some(p) = rec.thumb.as_ref().or(rec.original.as_ref()) else {
            return std::ptr::null_mut();
        };
        into_c_string(p.to_string_lossy().into_owned())
    })
}

#[no_mangle]
pub extern "C" fn trove_item_original_path(lib: *const TroveLib, item_idx: u32) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let Some(rec) = l.records.get(item_idx as usize) else {
            return std::ptr::null_mut();
        };
        let Some(ref p) = rec.original else {
            return std::ptr::null_mut();
        };
        into_c_string(p.to_string_lossy().into_owned())
    })
}

#[no_mangle]
pub extern "C" fn trove_item_id(lib: *const TroveLib, item_idx: u32) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let Some(rec) = l.records.get(item_idx as usize) else {
            return std::ptr::null_mut();
        };
        into_c_string(rec.id.clone())
    })
}

#[no_mangle]
pub extern "C" fn trove_item_brief_json(lib: *const TroveLib, item_idx: u32) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let Some(rec) = l.records.get(item_idx as usize) else {
            return std::ptr::null_mut();
        };
        into_c_string(rec.brief_json().to_string())
    })
}

#[no_mangle]
pub extern "C" fn trove_item_detail_json(lib: *const TroveLib, item_idx: u32) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let Some(rec) = l.records.get(item_idx as usize) else {
            return std::ptr::null_mut();
        };
        let mut b = rec.brief_value();
        let pals: Vec<Value> = rec
            .palettes
            .iter()
            .map(|&(c, ratio_q)| {
                json!({"color": [c[0], c[1], c[2]], "ratio": palette_ratio_from_u16(ratio_q)})
            })
            .collect();
        if let Some(obj) = b.as_object_mut() {
            let (dom, repr, subtype, grammar, ckind) = rec.effective_taxonomy();
            let traits = rec.effective_traits();
            let trait_names = traits_to_names(traits);
            obj.insert("palettes".into(), Value::Array(pals));
            obj.insert("itemUid".into(), json!(rec.item_uid));
            obj.insert("triage".into(), json!(rec.triage));
            obj.insert("mediaFlags".into(), json!((traits & 0xFFFF_FFFF) as u32));
            obj.insert("frameCount".into(), json!(rec.frame_count));
            obj.insert("focalX".into(), json!(rec.focal_x));
            obj.insert("focalY".into(), json!(rec.focal_y));
            obj.insert("rotationDeg".into(), json!((rec.rotation_q as u16) * 90));
            obj.insert("domain".into(), json!(dom.key()));
            obj.insert("domainCode".into(), json!(dom as u8));
            obj.insert("representation".into(), json!(repr.key()));
            obj.insert("representationCode".into(), json!(repr as u8));
            obj.insert("subtype".into(), json!(subtype.key()));
            obj.insert("subtypeCode".into(), json!(subtype as u8));
            obj.insert("cardGrammar".into(), json!(grammar.key()));
            obj.insert("cardGrammarCode".into(), json!(grammar as u8));
            obj.insert("compoundKind".into(), json!(ckind.key()));
            obj.insert("compoundKindCode".into(), json!(ckind as u8));
            obj.insert("compoundCount".into(), json!(rec.compound_count));
            obj.insert("bundlePolicy".into(), json!(rec.bundle_policy));
            obj.insert("traitsBits".into(), json!(traits));
            obj.insert("traitsLo".into(), json!((traits & 0xFFFF_FFFF) as u32));
            obj.insert("traitsHi".into(), json!((traits >> 32) as u32));
            obj.insert("traits".into(), json!(trait_names));
            obj.insert("traitNames".into(), json!(trait_names));
            obj.insert("privacyFlags".into(), json!(rec.privacy_flags));
            obj.insert(
                "privacy".into(),
                json!({
                    "flags": rec.privacy_flags,
                    "noAI": rec.no_ai_index(),
                    "noMCP": rec.no_mcp(),
                    "noCloudAI": rec.no_cloud_ai(),
                    "aiIndexingAllowed": !rec.no_ai_index(),
                    "mcpVisible": !rec.no_mcp(),
                    "cloudAiAllowed": !rec.no_cloud_ai(),
                }),
            );
            if let Some(ref ex) = rec.exif {
                obj.insert("exif".into(), json!(ex.as_ref()));
            }
            let need_ai_meta = rec.ai_meta.is_some();
            let need_apple_photos = rec
                .original
                .as_deref()
                .is_some_and(trove_store::is_apple_photos_uri);
            let need_members = rec.compound_count > 0 || repr == AssetRepresentation::Compound;
            let need_payload = repr == AssetRepresentation::Virtual
                || repr == AssetRepresentation::Reference
                || ckind == CompoundKind::ArchiveContainer;
            let need_audio_waveform =
                dom == AssetDomain::AudioSound || grammar == CardGrammar::AudioWaveform;
            let is_plain_atomic_raster = dom == AssetDomain::Visual2d
                && repr == AssetRepresentation::Atomic
                && grammar == CardGrammar::VisualCanvas
                && ckind == CompoundKind::None
                && rec.compound_count == 0
                && rec.domain_meta.is_none()
                && matches!(
                    rec.ext.to_ascii_lowercase().as_str(),
                    "jpg"
                        | "jpeg"
                        | "png"
                        | "webp"
                        | "heic"
                        | "heif"
                        | "gif"
                        | "avif"
                        | "bmp"
                        | "ico"
                        | "jfif"
                );
            let need_domain_meta = !is_plain_atomic_raster;

            let font_activated = rec
                .domain_meta
                .as_deref()
                .is_some_and(|d| d.font_activated);

            if let Some(ref mtx) = l.store {
                if let Ok(guard) = mtx.lock() {
                    if let Some(ref ai) = rec.ai_meta {
                        let mut ai_val = json!(ai.as_ref());
                        if let Ok(Some(full_ai)) = guard.load_asset_ai_meta_full(&rec.id) {
                            if let Some(ai_obj) = ai_val.as_object_mut() {
                                if let Some(wf) = full_ai.workflow_json {
                                    ai_obj.insert("workflowJson".into(), Value::String(wf));
                                }
                                if let Some(rp) = full_ai.raw_params_text {
                                    ai_obj.insert("rawParamsText".into(), Value::String(rp));
                                }
                            }
                        }
                        obj.insert("aiMeta".into(), ai_val);
                    }
                    if need_apple_photos {
                        if let Ok(Some(ap_meta)) = guard.load_apple_photos_item_meta(&rec.id) {
                            obj.insert("applePhotos".into(), ap_meta);
                        }
                    }
                    if need_members {
                        if let Ok(members) = guard.load_asset_members(&rec.id) {
                            if !members.is_empty() {
                                let mem_json: Vec<Value> = members
                                    .into_iter()
                                    .map(|m| {
                                        let resolved = resolve_member_disk_path(&l, &m.rel_path);
                                        json!({
                                            "id": m.id,
                                            "parentAssetId": m.parent_asset_id,
                                            "relPath": m.rel_path,
                                            "role": m.role,
                                            "isPrimary": m.is_primary,
                                            "sortOrder": m.sort_order,
                                            "frameIndex": m.frame_index,
                                            "weightValue": m.weight_value,
                                            "subLabel": m.sub_label,
                                            "ext": m.ext,
                                            "sizeBytes": m.size_bytes,
                                            "width": m.width,
                                            "height": m.height,
                                            "isMissing": m.is_missing,
                                            "resolvedPath": resolved,
                                        })
                                    })
                                    .collect();
                                obj.insert("members".into(), Value::Array(mem_json));
                            }
                        }
                    }
                    if need_payload {
                        if let Ok(Some(p)) = guard.load_asset_payload(&rec.id) {
                            obj.insert(
                                "payload".into(),
                                json!({
                                    "payloadKind": p.payload_kind,
                                    "schemaVersion": p.schema_version,
                                    "mime": p.mime,
                                    "bodyText": p.body_text,
                                    "bodyJson": p.body_json,
                                    "previewText": p.preview_text,
                                    "updatedAtMs": p.updated_at_ms,
                                }),
                            );
                        }
                    }
                    if font_activated || dom == AssetDomain::Typography {
                        obj.insert("fontActivated".into(), json!(font_activated));
                    }
                    if need_domain_meta {
                        let mut dm_meta_json_raw: Option<String> = None;
                        if let Ok(Some(dm)) = guard.load_asset_domain_meta(&rec.id) {
                            dm_meta_json_raw = dm.meta_json.clone();
                            obj.insert(
                                "domainMeta".into(),
                                json!({
                                    "fontFamily": dm.font_family,
                                    "fontSubfamily": dm.font_subfamily,
                                    "fontStyleCls": dm.font_style_cls,
                                    "fontLicense": dm.font_license,
                                    "fontCjkMask": dm.font_cjk_mask,
                                    "fontAxesJson": dm.font_axes_json,
                                    "fontActivated": font_activated,
                                    "audioBpm": dm.audio_bpm,
                                    "audioKey": dm.audio_key,
                                    "audioLufs": dm.audio_lufs,
                                    "audioUcsCat": dm.audio_ucs_cat,
                                    "meshTriangles": dm.mesh_triangles,
                                    "meshMaterials": dm.mesh_materials,
                                    "pbrSlotsMask": dm.pbr_slots_mask,
                                    "aigcArch": dm.aigc_arch,
                                    "pageCount": dm.page_count,
                                    "codeLang": dm.code_lang,
                                    "aggregationKey": dm.aggregation_key,
                                    "embeddedPreviewJson": dm.embedded_preview_json,
                                    "metaJson": dm.meta_json,
                                }),
                            );
                        }
                        if let Some(meta_raw) = dm_meta_json_raw.as_deref() {
                            if let Ok(Value::Object(mobj)) = serde_json::from_str::<Value>(meta_raw)
                            {
                                if let Some(fps) =
                                    mobj.get("fps").and_then(|v| v.as_f64()).filter(|v| *v > 0.0)
                                {
                                    obj.insert("fps".into(), json!(fps));
                                }
                                if let Some(vfr) = mobj.get("isVfr").and_then(|v| v.as_bool()) {
                                    obj.insert("isVfr".into(), json!(vfr));
                                }
                                if let Some(vc) = mobj
                                    .get("videoCodec")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                {
                                    obj.insert("videoCodec".into(), json!(vc));
                                }
                                if let Some(br) = mobj
                                    .get("bitrateKbps")
                                    .and_then(|v| v.as_u64())
                                    .filter(|v| *v > 0)
                                {
                                    obj.insert("videoBitrateKbps".into(), json!(br));
                                }
                                if let Some(bd) = mobj
                                    .get("bitDepth")
                                    .and_then(|v| v.as_u64())
                                    .filter(|v| *v > 0)
                                {
                                    obj.insert("bitDepth".into(), json!(bd));
                                }
                                if let Some(hdr) = mobj
                                    .get("hdrTransfer")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                {
                                    obj.insert("hdrTransfer".into(), json!(hdr));
                                }
                                if let Some(lp) = mobj
                                    .get("logProfile")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                {
                                    obj.insert("logProfile".into(), json!(lp));
                                }
                                if let Some(ha) = mobj.get("hasAudio").and_then(|v| v.as_bool()) {
                                    obj.insert("hasAudio".into(), json!(ha));
                                }
                                if let Some(alpha) = mobj.get("hasAlpha").and_then(|v| v.as_bool())
                                {
                                    obj.insert("hasAlpha".into(), json!(alpha));
                                }
                                if let Some(ac) = mobj
                                    .get("audioCodec")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                {
                                    obj.insert("audioCodec".into(), json!(ac));
                                }
                                if let Some(ch) = mobj
                                    .get("audioChannels")
                                    .and_then(|v| v.as_u64())
                                    .filter(|v| *v > 0)
                                {
                                    obj.insert("audioChannels".into(), json!(ch));
                                }
                                if let Some(sr) = mobj
                                    .get("audioSampleRate")
                                    .and_then(|v| v.as_u64())
                                    .filter(|v| *v > 0)
                                {
                                    obj.insert("audioSampleRate".into(), json!(sr));
                                }
                                if let Some(bps) = mobj
                                    .get("audioBitsPerSample")
                                    .and_then(|v| v.as_u64())
                                    .filter(|v| *v > 0)
                                {
                                    obj.insert("audioBitsPerSample".into(), json!(bps));
                                }
                                if let Some(tc) = mobj
                                    .get("startTimecode")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                {
                                    obj.insert("startTimecode".into(), json!(tc));
                                }
                                if let Some(reel) = mobj
                                    .get("reelName")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                {
                                    obj.insert("reelName".into(), json!(reel));
                                }
                                if rec.rotation_q == 0 {
                                    if let Some(rot) = mobj
                                        .get("rotationDeg")
                                        .and_then(|v| v.as_u64())
                                        .filter(|v| *v > 0)
                                    {
                                        obj.insert("rotationDeg".into(), json!(rot));
                                    }
                                }
                                if let Some(nfo) = mobj.get("nfo").filter(|v| v.is_object()) {
                                    obj.insert("nfo".into(), nfo.clone());
                                }
                            }
                        }
                    }
                    if need_audio_waveform {
                        if let Ok((peaks, sr, br, wbpm)) = guard.conn().query_row(
                            "SELECT peaks, sample_rate, bitrate_kbps, bpm FROM audio_waveforms WHERE asset_id = ?1",
                            [rec.id.as_str()],
                            |r| {
                                Ok((
                                    r.get::<_, Vec<u8>>(0)?,
                                    r.get::<_, Option<i64>>(1)?,
                                    r.get::<_, Option<i64>>(2)?,
                                    r.get::<_, Option<f64>>(3)?,
                                ))
                            },
                        ) {
                            if !peaks.is_empty() {
                                obj.insert(
                                    "audioWaveform".into(),
                                    json!({
                                        "peaks": peaks,
                                        "sampleRate": sr,
                                        "bitrateKbps": br,
                                        "bpm": wbpm,
                                    }),
                                );
                            }
                        }
                    }
                    // O(1) root-page check avoids dual-index OR scan + sort on libraries with zero asset links.
                    let has_any_links = guard
                        .conn()
                        .prepare_cached("SELECT 1 FROM asset_links LIMIT 1")
                        .ok()
                        .and_then(|mut s| s.exists([]).ok())
                        .unwrap_or(false);
                    if has_any_links {
                        if let Ok(links) = guard.load_asset_links(&rec.id) {
                            if !links.is_empty() {
                                let links_json: Vec<Value> = links
                                    .into_iter()
                                    .map(|lk| {
                                        json!({
                                            "srcAssetId": lk.src_asset_id,
                                            "dstAssetId": lk.dst_asset_id,
                                            "linkKind": lk.link_kind,
                                            "metaJson": lk.meta_json,
                                            "createdAtMs": lk.created_at_ms,
                                        })
                                    })
                                    .collect();
                                obj.insert("links".into(), Value::Array(links_json));
                            }
                        }
                    }
                }
            } else if need_ai_meta {
                if let Some(ref ai) = rec.ai_meta {
                    obj.insert("aiMeta".into(), json!(ai.as_ref()));
                }
            }
            // Fallback / live RAM hydration for video specs & bookmark count (works even without SQLite store)
            if let Some(dm) = rec.domain_meta.as_deref() {
                if !obj.contains_key("fps") {
                    if let Some(fps) = dm.video_fps() {
                        obj.insert("fps".into(), json!(fps));
                    }
                }
                if !obj.contains_key("isVfr") && dm.video_is_vfr() {
                    obj.insert("isVfr".into(), json!(true));
                }
                if !obj.contains_key("videoCodec") {
                    if let Some(vc) = dm.video_codec.as_deref() {
                        obj.insert("videoCodec".into(), json!(vc));
                    }
                }
                if !obj.contains_key("videoBitrateKbps") {
                    if let Some(br) = dm.video_bitrate_kbps {
                        obj.insert("videoBitrateKbps".into(), json!(br));
                    }
                }
                if !obj.contains_key("logProfile") {
                    if let Some(lp) = dm.video_log_profile.as_deref() {
                        obj.insert("logProfile".into(), json!(lp));
                    }
                }
                if !obj.contains_key("hasAudio") {
                    if let Some(ha) = dm.video_has_audio() {
                        obj.insert("hasAudio".into(), json!(ha));
                    }
                }
                if !obj.contains_key("hasAlpha") && dm.video_has_alpha() {
                    obj.insert("hasAlpha".into(), json!(true));
                }
                if !obj.contains_key("audioChannels") && dm.video_audio_channels > 0 {
                    obj.insert("audioChannels".into(), json!(dm.video_audio_channels));
                }
                if !obj.contains_key("startTimecode") {
                    if let Some(tc) = dm.video_start_timecode.as_deref() {
                        obj.insert("startTimecode".into(), json!(tc));
                    }
                }
                if dm.video_bookmark_count > 0 {
                    obj.insert("videoBookmarkCount".into(), json!(dm.video_bookmark_count));
                }
            }
            if let Some(ws) = l.watch_stats_by_id.get(&rec.id) {
                if ws.pc > 0 || ws.ws > 0 {
                    obj.insert("playCount".into(), json!(ws.pc));
                    obj.insert("lastViewedAtMs".into(), json!(ws.lv));
                    obj.insert("watchSeconds".into(), json!(ws.ws));
                }
            }
        }
        into_c_string(b.to_string())
    })
}

#[no_mangle]
pub extern "C" fn trove_reveal_item(lib: *const TroveLib, item_idx: u32) -> bool {
    ffi_guard(false, || {
        if lib.is_null() {
            return false;
        }
        let handle = unsafe { &*lib };
        let target = {
            let l = handle.read_lib();
            let Some(rec) = l.records.get(item_idx as usize) else {
                return false;
            };
            rec.original.as_ref().unwrap_or(&rec.dir).clone()
        };
        reveal_in_file_manager(&target).is_ok()
    })
}

#[no_mangle]
pub extern "C" fn trove_string_free(s: *mut c_char) {
    ffi_guard((), || {
        if !s.is_null() {
            unsafe {
                drop(CString::from_raw(s));
            }
        }
    });
}

// ============================================================================
// v0.8.0 C-ABI Exports: Rev Delta, Batch Captions Slab, Last Structured Error
// ============================================================================

/// Incrementally return the set of changed `item_uid` values since `since_rev`
/// (`{"rev": u64, "sinceRev": u64, "fullReset": bool, "changedUids": [u64,...], "changedIndices": [u32,...]}`).
#[no_mangle]
pub extern "C" fn trove_lib_delta_since_rev(lib: *const TroveLib, since_rev: u64) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let (cur_rev, full_reset, changed_uids, changed_indices) =
            l.delta_since_rev_with_indices(since_rev);
        let payload = json!({
            "rev": cur_rev,
            "sinceRev": since_rev,
            "fullReset": full_reset,
            "changedUids": changed_uids,
            "changedIndices": changed_indices,
        });
        into_c_string(payload.to_string())
    })
}

/// Format captions for a batch of visible viewport item indices in ONE C-ABI call,
/// returning a `TroveIdBlob` (freed with existing `trove_id_blob_free`).
#[no_mangle]
pub extern "C" fn trove_items_captions_slab(
    lib: *const TroveLib,
    item_indices: *const u32,
    count: usize,
    include_name: bool,
    include_dims: bool,
    include_size: bool,
) -> *mut TroveIdBlob {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() || (count > 0 && item_indices.is_null()) {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let indices = if count == 0 {
            &[][..]
        } else {
            unsafe { std::slice::from_raw_parts(item_indices, count) }
        };
        let l = handle.read_lib();
        let mut offsets = Vec::with_capacity(count + 1);
        let mut data = Vec::with_capacity(count.saturating_mul(32));
        let mut scratch = String::with_capacity(64);
        for &item_idx in indices {
            offsets.push(data.len() as u32);
            scratch.clear();
            if let Some(rec) = l.records.get(item_idx as usize) {
                write_item_caption(&mut scratch, rec, include_name, include_dims, include_size);
                data.extend_from_slice(scratch.as_bytes());
            }
        }
        offsets.push(data.len() as u32);
        pack_id_blob(offsets, data, count)
    })
}

/// Return thread-local structured diagnostic JSON for the most recent FFI error on the calling thread,
/// or `NULL` if no error is recorded. Freed with `trove_string_free`.
#[no_mangle]
pub extern "C" fn trove_last_error_json() -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        LAST_FFI_ERROR.with(|slot| match slot.borrow().as_ref() {
            Some(s) => into_c_string(s.clone()),
            None => std::ptr::null_mut(),
        })
    })
}

fn resolve_member_disk_path(l: &Library, rel_path: &str) -> Option<String> {
    let trimmed = rel_path.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.starts_with(STATE_ATTACHMENTS_PREFIX) {
        if let Some(ref db_path) = l.catalog_path {
            if let Some(p) = resolve_state_attachment_path(db_path, trimmed) {
                return Some(p.to_string_lossy().into_owned());
            }
        }
        return None;
    }
    let p = Path::new(trimmed);
    if p.is_absolute() {
        return Some(trimmed.to_string());
    }
    Some(l.path.join(trimmed).to_string_lossy().into_owned())
}

fn extract_swatches_from_payload(body_json: Option<&str>, body_text: Option<&str>) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(bj) = body_json {
        if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(bj) {
            for key in ["colors", "swatches"] {
                if let Some(arr) = map.get(key).and_then(|v| v.as_array()) {
                    for v in arr {
                        if let Some(s) = v.as_str() {
                            let t = s.trim();
                            if t.starts_with('#') && t.len() >= 4 {
                                out.push(t.to_string());
                                if out.len() >= 8 {
                                    return out;
                                }
                            }
                        }
                    }
                    if !out.is_empty() {
                        return out;
                    }
                }
            }
            if let Some(stops) = map.get("stops").and_then(|v| v.as_array()) {
                for st in stops {
                    if let Some(c) = st.get("color").and_then(|v| v.as_str()) {
                        let t = c.trim();
                        if t.starts_with('#') && t.len() >= 4 {
                            out.push(t.to_string());
                            if out.len() >= 8 {
                                return out;
                            }
                        }
                    }
                }
                if !out.is_empty() {
                    return out;
                }
            }
        }
    }
    if let Some(txt) = body_text {
        let bytes = txt.as_bytes();
        let mut i = 0usize;
        while i + 7 <= bytes.len() {
            if bytes[i] == b'#' && bytes[i + 1..i + 7].iter().all(|b| b.is_ascii_hexdigit()) {
                out.push(txt[i..i + 7].to_string());
                if out.len() >= 8 {
                    break;
                }
                i += 7;
                continue;
            }
            i += 1;
        }
    }
    out
}

fn extract_curve_from_payload(body_json: Option<&str>) -> Option<[f64; 4]> {
    let bj = body_json?;
    let Value::Object(map) = serde_json::from_str::<Value>(bj).ok()? else {
        return None;
    };
    for key in ["points", "cubicBezier", "curve"] {
        if let Some(arr) = map.get(key).and_then(|v| v.as_array()) {
            if arr.len() == 4 {
                let a = arr[0].as_f64()?;
                let b = arr[1].as_f64()?;
                let c = arr[2].as_f64()?;
                let d = arr[3].as_f64()?;
                if a.is_finite() && b.is_finite() && c.is_finite() && d.is_finite() {
                    return Some([a, b, c, d]);
                }
            }
        }
    }
    None
}

fn extract_font_axis_tags(raw: Option<&str>) -> Vec<String> {
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty() && *s != "[]") else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(s) else {
        return Vec::new();
    };
    let Some(arr) = val.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let tag_opt = item
            .as_str()
            .or_else(|| item.get("tag").and_then(|v| v.as_str()));
        if let Some(t) = tag_opt.map(str::trim).filter(|s| !s.is_empty()) {
            let owned = t.to_string();
            if !out.contains(&owned) {
                out.push(owned);
                if out.len() >= 16 {
                    break;
                }
            }
        }
    }
    out
}

/// Slot #78/78: Batched viewport heterogeneous card metadata slab returning a `TroveIdBlob`
/// (freed with existing `trove_id_blob_free`).
/// Plain visual raster cards receive a 0-byte slice (`offsets[i] == offsets[i+1]`) with zero SQLite overhead.
#[no_mangle]
pub extern "C" fn trove_items_card_meta_slab(
    lib: *const TroveLib,
    item_indices: *const u32,
    count: usize,
    fields_mask: u32,
) -> *mut TroveIdBlob {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() || (count > 0 && item_indices.is_null()) {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let indices = if count == 0 {
            &[][..]
        } else {
            unsafe { std::slice::from_raw_parts(item_indices, count) }
        };
        let l = handle.read_lib();

        // Fast-path filter: only query SQLite when bits 0..=5 are requested and card is not plain visual.
        // Bit 6 (`videoSummary`) and v0.9.5 bits 7..=10 (`quality`, `aiEnrichment`, `revLinks`, `c2pa`)
        // are served 100% from sparse RAM maps / `rec.domain_meta` with ZERO SQLite roundtrips!
        let mut needed_ids: Vec<&str> = Vec::new();
        let mut seen_ids: HashSet<&str> = HashSet::new();
        if (fields_mask & 0x3F) != 0 && l.store.is_some() {
            for &item_idx in indices {
                let Some(rec) = l.records.get(item_idx as usize) else {
                    continue;
                };
                let (_dom, repr, _sub, gram, ckind) = rec.effective_taxonomy();
                let is_plain_visual = repr == AssetRepresentation::Atomic
                    && gram == CardGrammar::VisualCanvas
                    && ckind == CompoundKind::None
                    && rec.compound_count == 0
                    && rec.domain_meta.is_none();
                if !is_plain_visual && seen_ids.insert(rec.id.as_str()) {
                    needed_ids.push(rec.id.as_str());
                }
            }
        }

        let batch_map = if !needed_ids.is_empty() {
            l.store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|guard| guard.batch_load_card_meta_inputs(&needed_ids, fields_mask).ok())
                .unwrap_or_default()
        } else {
            HashMap::new()
        };

        let mut offsets = Vec::with_capacity(count + 1);
        let mut data = Vec::with_capacity(needed_ids.len().saturating_mul(96));

        for &item_idx in indices {
            offsets.push(data.len() as u32);
            if fields_mask == 0 {
                continue;
            }
            let idx_usize = item_idx as usize;
            let Some(rec) = l.records.get(idx_usize) else {
                continue;
            };
            let (dom, repr, subtype, gram, ckind) = rec.effective_taxonomy();
            let has_watch_pc = (fields_mask & (1 << 6)) != 0
                && dom == AssetDomain::MotionVideo
                && !l.watch_stats_by_id.is_empty()
                && l.watch_stats_by_id.get(&rec.id).is_some_and(|w| w.pc > 0);
            let is_plain_visual = repr == AssetRepresentation::Atomic
                && gram == CardGrammar::VisualCanvas
                && ckind == CompoundKind::None
                && rec.compound_count == 0
                && rec.domain_meta.is_none()
                && !has_watch_pc;

            // v0.9.5 sparse RAM-only lookups (bits 7..=10) — O(1) empty-map short-circuit, zero SQLite I/O.
            let ram_qual = if (fields_mask & (1 << 7)) != 0 {
                l.quality_meta_for(idx_usize)
            } else {
                None
            };
            let ram_ai = if (fields_mask & (1 << 8)) != 0 {
                l.ai_enrichment_for(idx_usize)
            } else {
                None
            };
            let ram_rev_links = if (fields_mask & (1 << 9)) != 0 {
                l.rev_link_counts_for(idx_usize)
            } else {
                None
            };
            let ram_c2pa = if (fields_mask & (1 << 10)) != 0 {
                l.c2pa_summary_for(idx_usize)
            } else {
                None
            };
            let has_sparse_ram_meta = ram_qual.is_some()
                || ram_ai.is_some()
                || ram_rev_links.is_some()
                || ram_c2pa.is_some();

            if is_plain_visual && !has_sparse_ram_meta {
                continue;
            }

            let mut obj = Map::new();

            if !is_plain_visual {
                let batch = batch_map.get(rec.id.as_str());
                let batch_mc = batch.map(|b| b.member_count).unwrap_or(0);
                let eff_mc = rec.compound_count.max(batch_mc);

                // bit 0: compound summary (mc, ck, roles)
                if (fields_mask & (1 << 0)) != 0
                    && (eff_mc > 0
                        || repr == AssetRepresentation::Compound
                        || ckind != CompoundKind::None)
                {
                    if eff_mc > 0 {
                        obj.insert("mc".into(), json!(eff_mc));
                    }
                    if ckind != CompoundKind::None {
                        obj.insert("ck".into(), json!(ckind as u8));
                    }
                    if let Some(b) = batch {
                        if !b.member_roles.is_empty() {
                            obj.insert("roles".into(), json!(b.member_roles));
                        }
                    }
                }

                // bit 1: text / prompt / code snippet summary (ex, lang, vars)
                if (fields_mask & (1 << 1)) != 0 {
                    let preview = batch
                        .and_then(|b| b.preview_text.as_deref())
                        .filter(|s| !s.is_empty())
                        .or_else(|| l.payload_text_by_id.get(rec.id.as_str()).map(String::as_str))
                        .filter(|s| !s.is_empty());
                    if let Some(ex_raw) = preview {
                        let excerpt: String = ex_raw.chars().take(240).collect();
                        obj.insert("ex".into(), json!(excerpt));
                    }
                    let code_lang = batch
                        .and_then(|b| b.domain_meta.as_ref())
                        .and_then(|dm| dm.code_lang.as_deref())
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.code_lang.as_deref()))
                        .filter(|s| !s.is_empty());
                    if let Some(lang) = code_lang {
                        obj.insert("lang".into(), json!(lang));
                    }
                    let is_prompt = batch
                        .and_then(|b| b.payload_kind.as_deref())
                        == Some("prompt_template")
                        || subtype == trove_types::AssetSubtype::PromptTemplate;
                    if is_prompt {
                        let src_text = l
                            .payload_text_by_id
                            .get(rec.id.as_str())
                            .map(String::as_str)
                            .or(preview)
                            .unwrap_or("");
                        let vars = extract_prompt_vars(src_text);
                        if !vars.is_empty() {
                            obj.insert("vars".into(), json!(vars));
                        }
                    }
                }

                // bit 2: swatch / gradient / easing curve summary (sw, curve)
                if (fields_mask & (1 << 2)) != 0 {
                    let bj = batch.and_then(|b| b.body_json.as_deref());
                    let pkind = batch.and_then(|b| b.payload_kind.as_deref()).unwrap_or("");
                    let bt = if matches!(pkind, "palette" | "gradient") {
                        l.payload_text_by_id.get(rec.id.as_str()).map(String::as_str)
                    } else {
                        None
                    };
                    let sw = extract_swatches_from_payload(bj, bt);
                    if !sw.is_empty() {
                        obj.insert("sw".into(), json!(sw));
                    }
                    if let Some(curve) = extract_curve_from_payload(bj) {
                        obj.insert("curve".into(), json!(curve));
                    }
                }

                // bit 3: audio summary (bpm, key, lufs, ucs, pk)
                if (fields_mask & (1 << 3)) != 0 {
                    let dm_batch = batch.and_then(|b| b.domain_meta.as_ref());
                    let bpm = dm_batch
                        .and_then(|dm| dm.audio_bpm)
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.audio_bpm.map(f64::from)));
                    if let Some(v) = bpm {
                        obj.insert("bpm".into(), json!(v));
                    }
                    let akey = dm_batch
                        .and_then(|dm| dm.audio_key.as_deref())
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.audio_key.as_deref()))
                        .filter(|s| !s.is_empty());
                    if let Some(v) = akey {
                        obj.insert("key".into(), json!(v));
                    }
                    let lufs = dm_batch
                        .and_then(|dm| dm.audio_lufs)
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.audio_lufs.map(f64::from)));
                    if let Some(v) = lufs {
                        obj.insert("lufs".into(), json!(v));
                    }
                    let ucs = dm_batch
                        .and_then(|dm| dm.audio_ucs_cat.as_deref())
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.audio_ucs_cat.as_deref()))
                        .filter(|s| !s.is_empty());
                    if let Some(v) = ucs {
                        obj.insert("ucs".into(), json!(v));
                    }
                    if let Some(pk) = batch.and_then(|b| b.audio_peaks_64.as_ref()) {
                        if !pk.is_empty() {
                            obj.insert("pk".into(), json!(pk));
                        }
                    }
                }

                // bit 4: font summary (fam, fstyles, cjk, lic, axes)
                if (fields_mask & (1 << 4)) != 0 {
                    let dm_batch = batch.and_then(|b| b.domain_meta.as_ref());
                    let fam = dm_batch
                        .and_then(|dm| dm.font_family.as_deref())
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.font_family.as_deref()))
                        .filter(|s| !s.is_empty());
                    if let Some(v) = fam {
                        obj.insert("fam".into(), json!(v));
                    }
                    let fstyles = if ckind == CompoundKind::FontFamily {
                        eff_mc
                    } else if dom == AssetDomain::Typography {
                        if eff_mc > 0 {
                            eff_mc
                        } else if fam.is_some() {
                            1
                        } else {
                            0
                        }
                    } else {
                        0
                    };
                    if fstyles > 0 {
                        obj.insert("fstyles".into(), json!(fstyles));
                    }
                    let cjk = dm_batch
                        .map(|dm| dm.font_cjk_mask)
                        .or_else(|| rec.domain_meta.as_ref().map(|dm| dm.font_cjk_mask as i64))
                        .unwrap_or(0);
                    if cjk != 0 {
                        obj.insert("cjk".into(), json!(cjk));
                    }
                    let lic = dm_batch
                        .and_then(|dm| dm.font_license.as_deref())
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.font_license.as_deref()))
                        .filter(|s| !s.is_empty());
                    if let Some(v) = lic {
                        obj.insert("lic".into(), json!(v));
                    }
                    let axes = extract_font_axis_tags(
                        dm_batch.and_then(|dm| dm.font_axes_json.as_deref()),
                    );
                    if !axes.is_empty() {
                        obj.insert("axes".into(), json!(axes));
                    }
                }

                // bit 5: archive / document / subtype summary (pages, sub)
                if (fields_mask & (1 << 5)) != 0 {
                    let dm_batch = batch.and_then(|b| b.domain_meta.as_ref());
                    let pages = dm_batch
                        .and_then(|dm| dm.page_count)
                        .or_else(|| rec.domain_meta.as_ref().and_then(|dm| dm.page_count.map(i64::from)));
                    if let Some(p) = pages {
                        if p > 0 {
                            obj.insert("pages".into(), json!(p));
                        }
                    }
                    let sub_str = dm_batch
                        .and_then(|dm| dm.font_subfamily.as_deref())
                        .or_else(|| dm_batch.and_then(|dm| dm.aigc_arch.as_deref()))
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| subtype.key());
                    if !sub_str.is_empty() && sub_str != "generic" {
                        obj.insert("sub".into(), json!(sub_str));
                    }
                }

                // bit 6: video summary (fps, vc, log, ac, bc, vfr, br, tc, ha, alpha) — pure RAM, zero SQLite I/O
                if (fields_mask & (1 << 6)) != 0 {
                    if let Some(dm) = rec.domain_meta.as_deref() {
                        if let Some(fps) = dm.video_fps() {
                            obj.insert("fps".into(), json!(fps));
                        }
                        if let Some(vc) = dm.video_codec.as_deref().filter(|s| !s.is_empty()) {
                            obj.insert("vc".into(), json!(vc));
                        }
                        if let Some(lp) = dm.video_log_profile.as_deref().filter(|s| !s.is_empty()) {
                            obj.insert("log".into(), json!(lp));
                        }
                        if dm.video_audio_channels > 0 {
                            obj.insert("ac".into(), json!(dm.video_audio_channels));
                        }
                        if dm.video_bookmark_count > 0 {
                            obj.insert("bc".into(), json!(dm.video_bookmark_count));
                        }
                        if dm.video_is_vfr() {
                            obj.insert("vfr".into(), json!(true));
                        }
                        if let Some(br) = dm.video_bitrate_kbps {
                            obj.insert("br".into(), json!(br));
                        }
                        if let Some(tc) = dm.video_start_timecode.as_deref().filter(|s| !s.is_empty()) {
                            obj.insert("tc".into(), json!(tc));
                        }
                        if let Some(ha) = dm.video_has_audio() {
                            obj.insert("ha".into(), json!(ha));
                        }
                        if dm.video_has_alpha() {
                            obj.insert("alpha".into(), json!(true));
                        }
                    }
                    if dom == AssetDomain::MotionVideo {
                        if let Some(ws) = l.watch_stats_by_id.get(&rec.id) {
                            if ws.pc > 0 {
                                obj.insert("pc".into(), json!(ws.pc));
                            }
                        }
                    }
                }
            }

            // bit 7 (0x080): quality ("qual": {"ae"?, "sh"?, "bl"?, "ec"?, "ut"?}) — pure RAM, zero SQLite I/O
            if let Some(q) = ram_qual {
                let mut qm = Map::new();
                if let Some(v) = q.aesthetic_score.filter(|v| v.is_finite()) {
                    qm.insert("ae".into(), json!(v));
                }
                if let Some(v) = q.sharp_score.filter(|v| v.is_finite()) {
                    qm.insert("sh".into(), json!(v));
                }
                if let Some(v) = q.blur_score.filter(|v| v.is_finite()) {
                    qm.insert("bl".into(), json!(v));
                }
                if q.eyes_closed {
                    qm.insert("ec".into(), json!(true));
                }
                if q.is_utility {
                    qm.insert("ut".into(), json!(true));
                }
                if !qm.is_empty() {
                    obj.insert("qual".into(), Value::Object(qm));
                }
            }

            // bit 8 (0x100): AI enrichment ("ai": {"st"?, "lt"?, "md"?, "cap"?(<=120)}) — pure RAM, zero SQLite I/O
            if let Some(ai) = ram_ai {
                let mut am = Map::new();
                let st = ai.style.trim();
                if !st.is_empty() {
                    am.insert("st".into(), json!(st));
                }
                let lt = ai.lighting.trim();
                if !lt.is_empty() {
                    am.insert("lt".into(), json!(lt));
                }
                let md = ai.mood.trim();
                if !md.is_empty() {
                    am.insert("md".into(), json!(md));
                }
                let cap = ai.caption.trim();
                if !cap.is_empty() {
                    let cap_trunc: String = cap.chars().take(120).collect();
                    am.insert("cap".into(), json!(cap_trunc));
                }
                if !am.is_empty() {
                    obj.insert("ai".into(), Value::Object(am));
                }
            }

            // bit 9 (0x200): revision & lineage counts ("rev"?:u16, "lnk"?:u16) — pure RAM, zero SQLite I/O
            if let Some((rev_cnt, lnk_cnt)) = ram_rev_links {
                if rev_cnt > 0 {
                    obj.insert("rev".into(), json!(rev_cnt));
                }
                if lnk_cnt > 0 {
                    obj.insert("lnk".into(), json!(lnk_cnt));
                }
            }

            // bit 10 (0x400): C2PA summary ("c2pa": {"src", "iss"?}) — pure RAM, zero SQLite I/O
            if let Some(c2pa) = ram_c2pa {
                let mut cm = Map::new();
                let src = c2pa.digital_source_type.trim();
                cm.insert(
                    "src".into(),
                    json!(if src.is_empty() { "unknown" } else { src }),
                );
                if let Some(iss) = c2pa.issuer.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    cm.insert("iss".into(), json!(iss));
                }
                obj.insert("c2pa".into(), Value::Object(cm));
            }

            if !obj.is_empty() {
                let _ = serde_json::to_writer(&mut data, &Value::Object(obj));
            }
        }
        offsets.push(data.len() as u32);
        pack_id_blob(offsets, data, count)
    })
}
