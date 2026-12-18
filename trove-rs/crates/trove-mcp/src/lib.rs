//! Unified Native Rust MCP 2.5 server (JSON-RPC 2.0, protocols `2025-03-26` / `2025-06-18` /
//! `2024-11-05`) exposed as a library for in-process `TroveNative.app --mcp` execution as well as
//! the standalone `trove-mcp` / `trove mcp` CLI binary.
//!
//! Features:
//! - Default stdio transport (with bidirectional `roots/list` & `notifications/roots/list_changed`)
//!   + optional `--http 127.0.0.1:<port>` Streamable HTTP transport (`Mcp-Session-Id`)
//! - `--toolset core|curate|full` token-budget tiers & repeatable `--allow-root <DIR>`
//! - Multimodal `type: "image"` (`<= 512 px` Base64) thumbnails & 4×4 `#1..#N` contact sheets
//! - Multi-library discovery (`list_libraries`) & safe hot switching (`switch_library`)
//! - Controlled host delivery & ingest (`export_to_root`, `import_from_root`, `collect_url`)
//!   with zero `ureq` dependency, strict `roots` whitelist, `realpath` + `path_is_inside`,
//!   and `NO_MCP` fail-closed privacy isolation
//! - MCP Resources (3 static + 7 templates: `summary`, `moodboards`, `prompts`,
//!   `item/{id}/{thumb,workflow_json,payload,members,transcript,text,bookmarks}`),
//!   3 Curation Prompts & `completion/complete`
//! - Incremental SQLite `PRAGMA data_version` concurrent sync (replaces `sess.forget()`)
//! - Strict fail-closed `NO_MCP` privacy isolation with zero existence oracle across every surface.

mod cli;
pub mod contact_sheet;
pub mod http_transport;
pub mod mcp3;
pub mod ocap;
mod privacy;
mod resources;
pub mod roots;
pub mod sandbox;
mod schema;
pub mod semantic;
pub mod semantic_client;
pub mod thumb;
mod tools_read;
mod tools_write;

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};
use trove_core::platform::state_dir_default;
use trove_core::{detect_library_mode, is_valid_library_dir, Library, LibraryMode};
use trove_store::read::StoreSyncCursor;
use trove_store::{probe_library, InPlaceOpenOptions, LibraryKind};
use trove_write::actions::run_action_with_lib_ex;

use crate::mcp3::{
    tool_asset_lineage_graph, tool_asset_refs, tool_cluster_graph, tool_export_bagit,
    tool_job_cancel, tool_job_status, tool_lease_acquire, tool_lease_list, tool_lease_release,
    tool_lease_renew, tool_proposal_cancel, tool_proposal_create, tool_proposal_get,
    tool_proposal_list, tool_recipe_search, tool_trails_query, AsyncJobRegistry, AsyncJobState,
    CancellationRegistry, SseNotificationHub,
};
use crate::ocap::{CapWriteMode, CapabilityClaims};
use crate::privacy::{
    guard_item_update_folder_params, guard_mcp_undo_redo, sanitize_mcp_undo_redo_response,
};
use crate::resources::{
    build_prompts_list, build_resource_templates_list, build_resources_list, complete_argument,
    get_prompt, read_resource as read_resource_inner,
};
use crate::roots::{effective_allowed_roots, parse_roots_list_result};
use crate::sandbox::{
    build_item_update_proposal_op, build_workflow_proposal_op, resolve_sandbox_library_id,
    AgentSandbox,
};
use crate::schema::cached_derived_action;
use crate::semantic::SemanticBridgeConfig;
use crate::tools_read::{
    build_library_summary_value, run_color_query, run_library_health_check, run_people_query,
    tool_actions, tool_archive_inspect, tool_compound_members, tool_duplicates,
    tool_item_contact_sheet, tool_item_get, tool_item_reveal_in_gui, tool_item_thumbnail,
    tool_list_folders, tool_list_libraries, tool_list_tags, tool_ocr_search, tool_prompt_render,
    tool_search_items, tool_switch_library, tool_text_search, tool_video_bookmarks_get,
    tool_workflow_query,
};
use crate::tools_write::{
    ensure_write_enabled, run_moodboard_create, run_moodboard_update, run_stack_create,
    run_stack_dissolve, run_stack_update, run_video_bookmarks_mutate, tool_collect_url,
    tool_export_to_root, tool_import_from_root, tool_item_update,
};

pub use cli::{run_mcp_stdio_from_args, run_mcp_stdio_io};
pub use privacy::is_mcp_restricted_action;
pub use schema::build_tools;
#[doc(hidden)]
pub use schema::build_tools_for_toolset;

#[doc(hidden)]
pub fn read_resource(sess: &mut Session, uri: &str) -> Result<Value, (i64, String)> {
    read_resource_inner(sess, uri)
}

/// Tool surface tier controlled via `--toolset core|curate|full` (default `full`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Toolset {
    Core,
    Curate,
    #[default]
    Full,
}

impl Toolset {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "core" => Ok(Self::Core),
            "curate" => Ok(Self::Curate),
            "full" => Ok(Self::Full),
            other => Err(format!(
                "--toolset 仅支持 core | curate | full（收到 {other:?}）"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Core => "core",
            Self::Curate => "curate",
            Self::Full => "full",
        }
    }
}

const DEFAULT_PROTOCOL_VERSION: &str = "2025-03-26";
const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2025-03-26", "2025-06-18", "2024-11-05"];
pub(crate) const DEFAULT_LIMIT: usize = 120;
pub(crate) const DEFAULT_SEARCH_TOOL_LIMIT: usize = 50;
pub(crate) const DEFAULT_SEMANTIC_LIMIT: usize = 30;
pub(crate) const MAX_LIMIT: usize = 500;
pub(crate) const MAX_SEMANTIC_LIMIT: usize = 200;
const MAX_TEXT: usize = 200_000;
pub(crate) const MAX_GROUPS: usize = 200;
pub(crate) const MAX_GROUP_ITEMS: usize = 50;
pub(crate) const MAX_TAG_ROWS: usize = 500;
pub(crate) const MAX_OCR_TEXT_CHARS: usize = 2000;
pub(crate) const DEFAULT_COLOR_SIMILAR_DIST: f64 = 0.25;
pub(crate) const DEFAULT_COLOR_SEARCH_TOLERANCE: f64 = 0.16;

fn negotiate_protocol_version(requested: Option<&str>) -> &'static str {
    if let Some(req) = requested.map(str::trim).filter(|s| !s.is_empty()) {
        for &supported in SUPPORTED_PROTOCOL_VERSIONS {
            if supported == req {
                return supported;
            }
        }
    }
    DEFAULT_PROTOCOL_VERSION
}

#[doc(hidden)]
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub(crate) fn gen_workflow_id(prefix: &str) -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!(
        "{prefix}_{:x}_{:x}",
        nanos & 0xFFFF_FFFF_FFFF,
        std::process::id()
    )
}

/// Result of calling an MCP tool: JSON text payload plus optional multimodal `type: "image"` blocks.
#[derive(Debug)]
pub struct ToolOutput {
    pub payload: Value,
    pub images: Vec<Value>,
}

impl ToolOutput {
    pub(crate) fn json(payload: Value) -> Self {
        Self {
            payload,
            images: Vec::new(),
        }
    }

    pub(crate) fn with_image(payload: Value, mime_type: &str, base64_data: String) -> Self {
        Self {
            payload,
            images: vec![json!({
                "type": "image",
                "data": base64_data,
                "mimeType": mime_type,
            })],
        }
    }
}

/// Immutable server-wide template used to spawn isolated per-session `Session` instances
/// in Streamable HTTP mode (`--http`), sharing a single read-only `SharedLibraryPool`.
#[derive(Debug, Clone)]
pub struct SessionConfig {
    pub default_path: PathBuf,
    pub cache_dir: Option<PathBuf>,
    pub state_dir: Option<PathBuf>,
    pub inplace: bool,
    pub allow_write: bool,
    pub write_mode: CapWriteMode,
    pub capability: Option<CapabilityClaims>,
    pub agent_label: String,
    pub gui_url: Option<String>,
    pub gui_token: Option<String>,
    pub toolset: Toolset,
    pub allow_roots: Vec<PathBuf>,
}

impl SessionConfig {
    pub fn effective_state_dir(&self) -> PathBuf {
        self.state_dir
            .clone()
            .unwrap_or_else(|| state_dir_default(None))
    }

    pub fn library_mode_label(&self) -> &'static str {
        match detect_library_mode(&self.default_path) {
            Some(LibraryMode::ManagedV1) => ".trovelib",
            Some(LibraryMode::InPlace) => "In-Place",
            Some(LibraryMode::EagleLegacy) => "Eagle",
            None => {
                if self.inplace {
                    "In-Place"
                } else {
                    let sdir = self.effective_state_dir();
                    match probe_library(&self.default_path, Some(&sdir)).library_kind {
                        LibraryKind::TroveManaged => ".trovelib",
                        LibraryKind::InPlace => "In-Place",
                        _ => "Eagle",
                    }
                }
            }
        }
    }
}

fn canonical_lib_key(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn open_library_fresh(
    path: &Path,
    state_dir: &Path,
    cache_dir: Option<&Path>,
    inplace: bool,
) -> Result<Library, String> {
    let idx_dir = cache_dir.map(|d| d.join("libindex"));
    let mut l = if inplace && !is_valid_library_dir(path) {
        Library::open_inplace(path, state_dir, &InPlaceOpenOptions::default())?
    } else {
        Library::open_auto(path, Some(state_dir), idx_dir.as_deref())?
    };
    if !l.cache_hit {
        let _ = l.write_index_cache();
    }
    Ok(l)
}

fn sync_library_incremental(
    lib: &mut Library,
    prev_cursor: Option<StoreSyncCursor>,
    hint_ids: Option<&[String]>,
    force_sync: bool,
) -> Result<(Option<StoreSyncCursor>, bool), String> {
    let Some(cur) = Session::read_store_cursor(lib)? else {
        return Ok((None, false));
    };
    if !force_sync && prev_cursor == Some(cur) {
        return Ok((Some(cur), false));
    }
    let mut touched_set: HashSet<String> = hint_ids
        .into_iter()
        .flatten()
        .filter(|id| !id.is_empty())
        .cloned()
        .collect();
    {
        let mtx = lib.store.as_ref().ok_or("library store unavailable")?;
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let mut seen = HashSet::with_capacity(lib.records.len());
        store.visit_sync_rows(|row| {
            let changed = lib.id_to_idx.get(&row.id).is_none_or(|&idx| {
                let rec = &lib.records[idx];
                rec.mtime != row.mtime_ms
                    || rec.is_deleted != row.deleted
                    || rec.star.unwrap_or(0) != row.star
                    || rec.triage != row.triage
                    || rec.name != row.name
                    || rec.base_privacy_flags != row.privacy
            });
            if changed {
                touched_set.insert(row.id.clone());
            }
            seen.insert(row.id);
        }).map_err(|e| e.to_string())?;
        touched_set.extend(lib.id_to_idx.keys().filter(|id| !seen.contains(*id)).cloned());
    }
    let touched_ids: Vec<String> = touched_set.into_iter().collect();
    lib.sync_from_store_delta(&touched_ids, true, None).map_err(|e| e.to_string())?;
    // Keep the cursor sampled before the scan. A concurrent commit during
    // refresh must cause another scan, not be acknowledged prematurely.
    Ok((Some(cur), true))
}

struct PooledLibrarySlot {
    lib: Option<Arc<Library>>,
    sync_cursor: Option<StoreSyncCursor>,
    rev: u64,
}

/// Process-wide shared read-only `Arc<Library>` snapshot pool keyed by canonical library path.
///
/// Concurrent HTTP sessions bound to the same library share a single in-memory `Library`
/// snapshot while isolating their own `path`, `inplace`, and `client_roots` state.
/// Per-library write serialization + monotonic `rev` counters power `if_match_rev`
/// optimistic concurrency control across concurrent sessions.
#[derive(Default)]
pub struct SharedLibraryPool {
    slots: Mutex<HashMap<PathBuf, Arc<Mutex<PooledLibrarySlot>>>>,
    write_locks: Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>,
}

impl fmt::Debug for SharedLibraryPool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let count = self.slots.lock().map(|g| g.len()).unwrap_or(0);
        f.debug_struct("SharedLibraryPool")
            .field("cached_libraries", &count)
            .finish()
    }
}

impl SharedLibraryPool {
    pub fn new() -> Self {
        Self::default()
    }

    /// Number of distinct libraries currently cached in the shared pool.
    pub fn cached_library_count(&self) -> usize {
        self.slots.lock().unwrap_or_else(|e| e.into_inner()).len()
    }

    /// Return the per-library write serialization mutex for `path`.
    pub fn write_lock(&self, path: &Path) -> Arc<Mutex<()>> {
        let key = canonical_lib_key(path);
        let mut locks = self.write_locks.lock().unwrap_or_else(|e| e.into_inner());
        Arc::clone(locks.entry(key).or_insert_with(|| Arc::new(Mutex::new(()))))
    }

    /// Acquire a fresh shared `Arc<Library>` snapshot and current monotonic `rev` for `path`.
    /// Returns `(arc_lib, rev, did_incremental_sync)`.
    pub fn acquire(
        &self,
        path: &Path,
        state_dir: &Path,
        cache_dir: Option<&Path>,
        inplace: bool,
    ) -> Result<(Arc<Library>, u64, bool), String> {
        let key = canonical_lib_key(path);
        let existing = self
            .slots
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&key)
            .cloned();

        if let Some(slot_mtx) = existing {
            let mut slot = slot_mtx.lock().unwrap_or_else(|e| e.into_inner());
            if slot.lib.is_none() {
                let fresh = open_library_fresh(path, state_dir, cache_dir, inplace)?;
                slot.sync_cursor = Session::read_store_cursor(&fresh)?;
                let arc = Arc::new(fresh);
                slot.lib = Some(Arc::clone(&arc));
                return Ok((arc, slot.rev, false));
            }
            let mut did_sync = false;
            let cur = Session::read_store_cursor(slot.lib.as_ref().unwrap())?;
            let needs_external_refresh = cur.is_some() && slot.sync_cursor != cur;
            if needs_external_refresh {
                let prev_cursor = slot.sync_cursor;
                let mut next_cursor = prev_cursor;
                if let Some(ref mut arc_lib) = slot.lib {
                    if let Some(lib_mut) = Arc::get_mut(arc_lib) {
                        let (new_cur, synced) =
                            sync_library_incremental(lib_mut, prev_cursor, None, true)?;
                        next_cursor = new_cur;
                        did_sync = synced;
                    } else {
                        let is_inplace = arc_lib.mode == LibraryMode::InPlace;
                        let lib_path = arc_lib.path.clone();
                        let fresh =
                            open_library_fresh(&lib_path, state_dir, cache_dir, is_inplace)?;
                        next_cursor = Session::read_store_cursor(&fresh)?;
                        *arc_lib = Arc::new(fresh);
                        did_sync = true;
                    }
                }
                slot.sync_cursor = next_cursor;
                slot.rev = slot.rev.saturating_add(1);
            }
            let arc = Arc::clone(slot.lib.as_ref().unwrap());
            return Ok((arc, slot.rev, did_sync));
        }

        // Cold open outside `self.slots` lock so slow opens never stall other libraries.
        let fresh = open_library_fresh(path, state_dir, cache_dir, inplace)?;
        let canon = canonical_lib_key(&fresh.path);
        let cursor = Session::read_store_cursor(&fresh)?;

        let existing_raced = {
            let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(slot_mtx) = slots.get(&canon).or_else(|| slots.get(&key)).cloned() {
                Some(slot_mtx)
            } else {
                let arc = Arc::new(fresh);
                let slot = Arc::new(Mutex::new(PooledLibrarySlot {
                    lib: Some(Arc::clone(&arc)),
                    sync_cursor: cursor,
                    rev: 1,
                }));
                slots.insert(canon, slot);
                return Ok((arc, 1, false));
            }
        };

        // Another thread opened the exact same library concurrently: reuse the canonical slot.
        let slot_mtx = existing_raced.unwrap();
        let mut slot = slot_mtx.lock().unwrap_or_else(|e| e.into_inner());
        if slot.lib.is_none() {
            slot.sync_cursor = cursor;
            slot.lib = Some(Arc::new(fresh));
        }
        let arc = Arc::clone(slot.lib.as_ref().unwrap());
        Ok((arc, slot.rev, false))
    }

    /// Refresh the pooled library after a committed write, atomically bumping `rev`.
    /// Uses O(Δ) in-place delta sync when no other reader holds a live clone, otherwise
    /// installs a fresh MVCC snapshot so active readers are never blocked or mutated.
    pub fn refresh_after_write(
        &self,
        path: &Path,
        state_dir: &Path,
        cache_dir: Option<&Path>,
        inplace: bool,
        hint_ids: &[String],
    ) -> Result<(Option<Arc<Library>>, u64, bool), String> {
        let key = canonical_lib_key(path);
        let slot_mtx = {
            let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
            Arc::clone(slots.entry(key).or_insert_with(|| {
                Arc::new(Mutex::new(PooledLibrarySlot {
                    lib: None,
                    sync_cursor: None,
                    rev: 1,
                }))
            }))
        };
        let mut slot = slot_mtx.lock().unwrap_or_else(|e| e.into_inner());
        slot.rev = slot.rev.saturating_add(1);
        let is_legacy = slot
            .lib
            .as_ref()
            .is_some_and(|l| l.mode == LibraryMode::EagleLegacy)
            || detect_library_mode(path) == Some(LibraryMode::EagleLegacy);
        if is_legacy {
            slot.lib = None;
            slot.sync_cursor = None;
            return Ok((None, slot.rev, false));
        }
        let prev_cursor = slot.sync_cursor;
        let rev_now = slot.rev;
        // Remove the old snapshot first. On any refresh error the next read
        // reopens the catalog, and the already committed write is never replayed.
        let Some(mut arc_lib) = slot.lib.take() else {
            return Ok((None, rev_now, false));
        };
        slot.sync_cursor = None;
        let (new_cur, did_sync) = if let Some(lib_mut) = Arc::get_mut(&mut arc_lib) {
            sync_library_incremental(lib_mut, prev_cursor, Some(hint_ids), true)?
        } else {
            let fresh = open_library_fresh(path, state_dir, cache_dir, inplace)?;
            arc_lib = Arc::new(fresh);
            (Session::read_store_cursor(&arc_lib)?, true)
        };
        slot.sync_cursor = new_cur;
        slot.lib = Some(Arc::clone(&arc_lib));
        Ok((Some(arc_lib), rev_now, did_sync))
    }

    /// Drop the cached `Library` for `path` (e.g. after a legacy Eagle JSON write) while
    /// preserving and incrementing its monotonic `rev`.
    pub fn invalidate_after_write(&self, path: &Path) -> u64 {
        let key = canonical_lib_key(path);
        let slot_mtx = {
            let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
            Arc::clone(slots.entry(key).or_insert_with(|| {
                Arc::new(Mutex::new(PooledLibrarySlot {
                    lib: None,
                    sync_cursor: None,
                    rev: 1,
                }))
            }))
        };
        let mut slot = slot_mtx.lock().unwrap_or_else(|e| e.into_inner());
        slot.lib = None;
        slot.sync_cursor = None;
        slot.rev = slot.rev.saturating_add(1);
        slot.rev
    }
}

/// Extract optional `if_match_rev` / `ifMatchRev` (top-level or inside `patch`) from tool arguments.
pub fn extract_if_match_rev(args: &Map<String, Value>) -> Result<Option<u64>, String> {
    let raw = args
        .get("if_match_rev")
        .or_else(|| args.get("ifMatchRev"))
        .or_else(|| {
            args.get("patch")
                .and_then(|v| v.as_object())
                .and_then(|p| p.get("if_match_rev").or_else(|| p.get("ifMatchRev")))
        });
    let Some(v) = raw else {
        return Ok(None);
    };
    if v.is_null() {
        return Ok(None);
    }
    if let Some(u) = v.as_u64() {
        return Ok(Some(u));
    }
    if let Some(i) = v.as_i64() {
        if i >= 0 {
            return Ok(Some(i as u64));
        }
    }
    Err(format!("if_match_rev 必须为非负整数（收到 {v}）"))
}

pub struct Session {
    pub path: PathBuf,
    pub cache_dir: Option<PathBuf>,
    pub state_dir: Option<PathBuf>,
    pub inplace: bool,
    pub allow_write: bool,
    pub write_mode: CapWriteMode,
    pub capability: Option<CapabilityClaims>,
    pub agent_label: String,
    pub session_id: String,
    pub gui_url: Option<String>,
    pub gui_token: Option<String>,
    pub toolset: Toolset,
    pub allow_roots: Vec<PathBuf>,
    pub client_roots: Vec<PathBuf>,
    pub client_supports_roots: bool,
    pub roots_dirty: bool,
    pub lib: Option<Arc<Library>>,
    pool: Option<Arc<SharedLibraryPool>>,
    pub local_rev: u64,
    sync_cursor: Option<StoreSyncCursor>,
    #[doc(hidden)]
    pub incremental_sync_count: usize,
    #[doc(hidden)]
    pub reveal_hook: Option<fn(&str) -> Result<(), String>>,
    pub subscribed_uris: HashSet<String>,
    pub pending_notifications: Vec<Value>,
    pub cancel_registry: Arc<CancellationRegistry>,
    pub sse_hub: Option<Arc<SseNotificationHub>>,
    pub jobs: Arc<AsyncJobRegistry>,
}

impl Session {
    pub fn new(
        path: PathBuf,
        cache_dir: Option<PathBuf>,
        state_dir: Option<PathBuf>,
        inplace: bool,
        allow_write: bool,
        gui_url: Option<String>,
        gui_token: Option<String>,
    ) -> Self {
        Self {
            path,
            cache_dir,
            state_dir,
            inplace,
            allow_write,
            write_mode: if allow_write {
                CapWriteMode::DirectWrite
            } else {
                CapWriteMode::ReadOnly
            },
            capability: None,
            agent_label: "MCP Agent".to_string(),
            session_id: String::new(),
            gui_url,
            gui_token,
            toolset: Toolset::Full,
            allow_roots: Vec::new(),
            client_roots: Vec::new(),
            client_supports_roots: false,
            roots_dirty: false,
            lib: None,
            pool: None,
            local_rev: 1,
            sync_cursor: None,
            incremental_sync_count: 0,
            reveal_hook: None,
            subscribed_uris: HashSet::new(),
            pending_notifications: Vec::new(),
            cancel_registry: Arc::new(CancellationRegistry::new()),
            sse_hub: None,
            jobs: Arc::new(AsyncJobRegistry::new()),
        }
    }

    /// Construct an isolated per-session `Session` backed by a shared read-only `SharedLibraryPool`.
    pub fn from_config(cfg: &SessionConfig, pool: Arc<SharedLibraryPool>) -> Self {
        let eff_write_mode = if let Some(ref cap) = cfg.capability {
            cap.write_mode
        } else if cfg.allow_write {
            cfg.write_mode
        } else {
            CapWriteMode::ReadOnly
        };
        let eff_allow_write = cfg.allow_write || eff_write_mode != CapWriteMode::ReadOnly;
        Self {
            path: cfg.default_path.clone(),
            cache_dir: cfg.cache_dir.clone(),
            state_dir: cfg.state_dir.clone(),
            inplace: cfg.inplace,
            allow_write: eff_allow_write,
            write_mode: eff_write_mode,
            capability: cfg.capability.clone(),
            agent_label: if cfg.agent_label.trim().is_empty() {
                "MCP Agent".to_string()
            } else {
                cfg.agent_label.clone()
            },
            session_id: String::new(),
            gui_url: cfg.gui_url.clone(),
            gui_token: cfg.gui_token.clone(),
            toolset: cfg.toolset,
            allow_roots: cfg.allow_roots.clone(),
            client_roots: Vec::new(),
            client_supports_roots: false,
            roots_dirty: false,
            lib: None,
            pool: Some(pool),
            local_rev: 1,
            sync_cursor: None,
            incremental_sync_count: 0,
            reveal_hook: None,
            subscribed_uris: HashSet::new(),
            pending_notifications: Vec::new(),
            cancel_registry: Arc::new(CancellationRegistry::new()),
            sse_hub: None,
            jobs: Arc::new(AsyncJobRegistry::new()),
        }
    }

    pub fn with_write_mode(mut self, mode: CapWriteMode) -> Self {
        self.write_mode = mode;
        self.allow_write = mode != CapWriteMode::ReadOnly;
        self
    }

    pub fn with_capability(mut self, claims: CapabilityClaims) -> Self {
        if !claims.label.trim().is_empty() {
            self.agent_label = claims.label.clone();
        }
        self.write_mode = claims.write_mode;
        self.allow_write = claims.write_mode != CapWriteMode::ReadOnly;
        if !claims.allowed_roots.is_empty() {
            self.allow_roots = claims.allowed_roots.iter().map(PathBuf::from).collect();
        }
        self.capability = Some(claims);
        self
    }

    pub fn with_agent_label(mut self, label: impl Into<String>) -> Self {
        let s = label.into();
        if !s.trim().is_empty() {
            self.agent_label = s;
        }
        self
    }

    pub fn with_session_id(mut self, sid: impl Into<String>) -> Self {
        self.session_id = sid.into();
        self
    }

    pub fn with_sse_hub(mut self, hub: Arc<SseNotificationHub>) -> Self {
        self.sse_hub = Some(hub);
        self
    }

    pub fn with_cancel_registry(mut self, reg: Arc<CancellationRegistry>) -> Self {
        self.cancel_registry = reg;
        self
    }

    pub fn with_jobs(mut self, jobs: Arc<AsyncJobRegistry>) -> Self {
        self.jobs = jobs;
        self
    }

    pub fn drain_notifications(&mut self) -> Vec<Value> {
        std::mem::take(&mut self.pending_notifications)
    }

    pub fn emit_progress(
        &mut self,
        progress_token: &Value,
        progress: f64,
        total: Option<f64>,
        message: Option<&str>,
    ) {
        let mut p = Map::new();
        p.insert("progressToken".into(), progress_token.clone());
        p.insert("progress".into(), json!(progress));
        if let Some(t) = total {
            p.insert("total".into(), json!(t));
        }
        if let Some(m) = message {
            p.insert("message".into(), json!(m));
        }
        let notif = json!({
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": Value::Object(p),
        });
        if let Some(ref hub) = self.sse_hub {
            let sid = (!self.session_id.is_empty()).then_some(self.session_id.as_str());
            hub.push_notification(sid, notif.clone());
        }
        self.pending_notifications.push(notif);
    }

    pub fn notify_resource_updated(&mut self, uri: &str) {
        if self.subscribed_uris.contains(uri) {
            self.pending_notifications.push(json!({
                "jsonrpc": "2.0",
                "method": "notifications/resources/updated",
                "params": { "uri": uri }
            }));
        }
        if let Some(ref hub) = self.sse_hub {
            hub.emit_resource_updated(uri);
        }
    }

    pub fn with_pool(mut self, pool: Arc<SharedLibraryPool>) -> Self {
        self.pool = Some(pool);
        self
    }

    /// Release this session's local `Arc<Library>` reference after an HTTP request completes,
    /// leaving the library hot in `SharedLibraryPool` while allowing idle-peer writes to take
    /// the O(Δ) in-place `Arc::get_mut` fast path.
    pub fn release_pooled_snapshot(&mut self) {
        if self.pool.is_some() {
            self.lib = None;
        }
    }

    pub(crate) fn write_lock_arc(&self) -> Option<Arc<Mutex<()>>> {
        self.pool.as_ref().map(|p| p.write_lock(&self.path))
    }

    /// Ensure the active library is loaded and up-to-date, returning its current monotonic `rev`.
    pub fn current_rev(&mut self) -> Result<u64, String> {
        self.ensure_loaded()?;
        Ok(self.local_rev)
    }

    /// Enforce optional `if_match_rev` / `ifMatchRev` optimistic concurrency guard before writes.
    pub fn check_if_match_rev(&mut self, args: &Map<String, Value>) -> Result<Option<u64>, String> {
        let Some(expected) = extract_if_match_rev(args)? else {
            return Ok(None);
        };
        let actual = self.current_rev()?;
        if expected != actual {
            return Err(format!(
                "[rev_conflict] 乐观并发校验失败（409 Conflict）：if_match_rev={expected} 与当前库版本 rev={actual} 不一致，请先调用 library_info 刷新最新状态后重试"
            ));
        }
        Ok(Some(expected))
    }

    pub fn with_toolset(mut self, toolset: Toolset) -> Self {
        self.toolset = toolset;
        self
    }

    pub fn with_allow_roots(mut self, allow_roots: Vec<PathBuf>) -> Self {
        self.allow_roots = allow_roots;
        self
    }

    pub fn set_client_roots(&mut self, roots: Vec<PathBuf>) {
        self.client_roots = roots;
        self.roots_dirty = false;
    }

    pub fn apply_roots_list_response(&mut self, val: &Value) -> usize {
        let parsed = parse_roots_list_result(val);
        let n = parsed.len();
        self.set_client_roots(parsed);
        n
    }

    pub fn effective_allowed_roots(&self) -> Vec<PathBuf> {
        let sdir = self.effective_state_dir();
        effective_allowed_roots(&self.allow_roots, &self.client_roots, &self.path, &sdir)
    }

    /// Transactionally open and bind a new library path (leaving current session untouched on error).
    pub fn switch_library(&mut self, new_path: PathBuf, inplace: bool) -> Result<(), String> {
        let sdir = self.effective_state_dir();
        if let Some(pool) = self.pool.clone() {
            let (arc_lib, rev, did_sync) =
                pool.acquire(&new_path, &sdir, self.cache_dir.as_deref(), inplace)?;
            self.path = arc_lib.path.clone();
            self.inplace = arc_lib.mode == LibraryMode::InPlace;
            self.sync_cursor = None;
            self.local_rev = rev;
            if did_sync {
                self.incremental_sync_count += 1;
            }
            self.lib = Some(arc_lib);
            return Ok(());
        }
        let l = open_library_fresh(&new_path, &sdir, self.cache_dir.as_deref(), inplace)?;
        let cursor = Self::read_store_cursor(&l)?;
        self.path = l.path.clone();
        self.inplace = l.mode == LibraryMode::InPlace;
        self.sync_cursor = cursor;
        self.local_rev = 1;
        self.lib = Some(Arc::new(l));
        Ok(())
    }

    pub(crate) fn effective_state_dir(&self) -> PathBuf {
        self.state_dir
            .clone()
            .unwrap_or_else(|| state_dir_default(None))
    }

    pub(crate) fn library_mode_label(&self) -> &'static str {
        if let Some(ref l) = self.lib {
            return match l.mode {
                LibraryMode::ManagedV1 => ".trovelib",
                LibraryMode::InPlace => "In-Place",
                LibraryMode::EagleLegacy => "Eagle",
            };
        }
        match detect_library_mode(&self.path) {
            Some(LibraryMode::ManagedV1) => ".trovelib",
            Some(LibraryMode::InPlace) => "In-Place",
            Some(LibraryMode::EagleLegacy) => "Eagle",
            None => {
                if self.inplace {
                    "In-Place"
                } else {
                    let sdir = self.effective_state_dir();
                    match probe_library(&self.path, Some(&sdir)).library_kind {
                        LibraryKind::TroveManaged => ".trovelib",
                        LibraryKind::InPlace => "In-Place",
                        _ => "Eagle",
                    }
                }
            }
        }
    }

    fn read_store_cursor(lib: &Library) -> Result<Option<StoreSyncCursor>, String> {
        if lib.mode == LibraryMode::EagleLegacy {
            return Ok(None);
        }
        let mtx = lib.store.as_ref().ok_or("library store unavailable")?;
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store.sync_cursor().map(Some).map_err(|e| e.to_string())
    }

    /// Incrementally refresh in-memory `Library` projection from SQLite without tearing down
    /// the session (`sess.forget()`). Detects concurrent external writes via `PRAGMA data_version`
    /// as well as our own writes on the same connection.
    fn sync_store_incremental(&mut self, hint_ids: Option<&[String]>, force_sync: bool) -> Result<(), String> {
        let Some(lib) = self.lib.as_mut().and_then(Arc::get_mut) else {
            return Ok(());
        };
        let (new_cursor, did_sync) =
            sync_library_incremental(lib, self.sync_cursor, hint_ids, force_sync)?;
        if did_sync {
            self.sync_cursor = new_cursor;
            self.incremental_sync_count += 1;
            if !force_sync {
                self.local_rev = self.local_rev.saturating_add(1);
            }
        }
        Ok(())
    }

    pub fn ensure_loaded(&mut self) -> Result<(), String> {
        if let Some(pool) = self.pool.clone() {
            let sdir = self.effective_state_dir();
            let (arc_lib, rev, did_sync) =
                pool.acquire(&self.path, &sdir, self.cache_dir.as_deref(), self.inplace)?;
            self.local_rev = rev;
            if did_sync {
                self.incremental_sync_count += 1;
            }
            self.lib = Some(arc_lib);
            return Ok(());
        }
        if self.lib.is_none() {
            let sdir = self.effective_state_dir();
            let l = open_library_fresh(&self.path, &sdir, self.cache_dir.as_deref(), self.inplace)?;
            self.sync_cursor = Self::read_store_cursor(&l)?;
            self.lib = Some(Arc::new(l));
        } else {
            self.sync_store_incremental(None, false)?;
        }
        Ok(())
    }

    #[doc(hidden)]
    pub fn lib_mut(&mut self) -> Result<&Library, String> {
        self.ensure_loaded()?;
        Ok(self.lib.as_deref().unwrap())
    }

    pub(crate) fn forget(&mut self) {
        self.lib = None;
        self.sync_cursor = None;
        if let Some(pool) = self.pool.clone() {
            self.local_rev = pool.invalidate_after_write(&self.path);
        } else {
            self.local_rev = self.local_rev.saturating_add(1);
        }
    }

    /// Sync after our own write: incremental delta refresh on SQLite libraries,
    /// full forget only on legacy JSON Eagle `.library`.
    pub(crate) fn after_self_write(&mut self, action_result: &Value) -> Result<(), String> {
        use trove_core::library::committed_refresh_message as committed_error;
        let mut hints: Vec<String> = Vec::new();
        for key in ["id", "primaryId"] {
            if let Some(id) = action_result.get(key).and_then(|v| v.as_str()) {
                hints.push(id.to_string());
            }
        }
        for key in ["ids", "touched", "touchedAssetIds", "restoredIds"] {
            if let Some(arr) = action_result.get(key).and_then(|v| v.as_array()) {
                hints.extend(arr.iter().filter_map(|v| v.as_str().map(str::to_string)));
            }
        }
        if let Some(pool) = self.pool.clone() {
            let sdir = self.effective_state_dir();
            // Drop our local Arc refcount first so `pool.refresh_after_write` can take the
            // O(Δ) in-place `Arc::get_mut` path whenever no other request is actively reading.
            self.lib = None;
            let (arc_opt, rev, did_sync) = pool.refresh_after_write(
                &self.path,
                &sdir,
                self.cache_dir.as_deref(),
                self.inplace,
                &hints,
            ).map_err(committed_error)?;
            self.local_rev = rev;
            if did_sync {
                self.incremental_sync_count += 1;
            }
            self.lib = arc_opt;
            return Ok(());
        }
        let is_legacy = self
            .lib
            .as_ref()
            .is_none_or(|l| l.mode == LibraryMode::EagleLegacy);
        if is_legacy {
            self.forget();
            return Ok(());
        }
        self.local_rev = self.local_rev.saturating_add(1);
        if let Err(e) = self.sync_store_incremental(Some(&hints), true) {
            self.lib = None;
            self.sync_cursor = None;
            return Err(committed_error(e));
        }
        Ok(())
    }
}

fn attach_rev(mut val: Value, rev: u64) -> Value {
    if let Some(obj) = val.as_object_mut() {
        obj.insert("rev".into(), json!(rev));
    }
    val
}

fn is_write_tool_name(name: &str) -> bool {
    matches!(
        name,
        "item_update"
            | "moodboard_create"
            | "moodboard_update"
            | "stack_create"
            | "stack_update"
            | "stack_dissolve"
            | "video_bookmarks_mutate"
            | "export_to_root"
            | "export_bagit"
            | "import_from_root"
            | "collect_url"
            | "proposal_create"
            | "proposal_cancel"
            | "lease_acquire"
            | "lease_renew"
            | "lease_release"
    ) || cached_derived_action(name)
        .and_then(|a| a.get("needs_write").and_then(Value::as_bool))
        .unwrap_or(false)
}

fn check_ocap_authorization(sess: &mut Session, tool_name: &str) -> Result<(), String> {
    let Some(cap) = sess.capability.clone() else {
        return Ok(());
    };
    let is_write = is_write_tool_name(tool_name);
    if !cap.permits_op(tool_name, is_write) {
        return Err(format!(
            "[ocap_denied] OCap 能力令牌（{}）未授权操作：{tool_name}",
            cap.jti
        ));
    }
    if !cap.libs.is_empty() && !matches!(tool_name, "list_libraries" | "switch_library") {
        let sdir = sess.effective_state_dir();
        let lib = sess.lib_mut()?;
        let lib_id = resolve_sandbox_library_id(lib, &sdir);
        if !cap.permits_library(&lib_id) {
            return Err(format!(
                "[ocap_denied] OCap 能力令牌（{}）未授权访问资源库：{lib_id}",
                cap.jti
            ));
        }
    }
    Ok(())
}

/// In `writeMode: "propose_only"`, intercept non-dry-run library mutations and stage them into
/// out-of-library `STATE_DIR/agent-sandbox/<library_id>.sqlite` for human Visual Diff approval.
fn stage_write_as_proposal(
    sess: &mut Session,
    kind: &str,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let state_dir = sess.effective_state_dir();
    let base_rev = sess.current_rev()?;
    let (lib_id, op) = {
        let lib = sess.lib_mut()?;
        let lib_id = resolve_sandbox_library_id(lib, &state_dir);
        let op = match kind {
            "item_update" | "item_batch_update" => build_item_update_proposal_op(lib, 0, args)?,
            other => build_workflow_proposal_op(lib, 0, other, args)?,
        };
        (lib_id, op)
    };
    if let Some(ref cap) = sess.capability {
        let max_tx = cap.effective_max_items_per_tx();
        if op.asset_ids.len() > max_tx {
            return Err(format!(
                "[ocap_denied] 单次提案涉及 {} 条资产，超过 maxItemsPerTx={max_tx}",
                op.asset_ids.len()
            ));
        }
    }
    let summary = op.summary.clone();
    let sandbox = AgentSandbox::open(&state_dir, &lib_id)?;
    let cap_jti = sess
        .capability
        .as_ref()
        .map(|c| c.jti.as_str())
        .unwrap_or("");
    let prop = sandbox.create_proposal(
        &sess.agent_label,
        &sess.session_id,
        cap_jti,
        &summary,
        "Auto-staged by OCap writeMode=propose_only",
        base_rev,
        vec![op],
    )?;
    sess.notify_resource_updated("trove://proposals");
    Ok(ToolOutput::json(json!({
        "proposed": true,
        "dry_run": false,
        "writeMode": "propose_only",
        "proposalId": prop.id,
        "status": prop.status,
        "summary": prop.summary,
        "affectedCount": prop.affected_asset_ids.len(),
        "rev": sess.local_rev,
        "message": "当前处于 propose_only 沙盒模式：变更已提交至 Agent 提案队列等待人类视觉审批，未直接修改主库。",
    })))
}

fn run_write_tool_with_rev<F>(
    sess: &mut Session,
    tool_name: &str,
    args: &Map<String, Value>,
    f: F,
) -> Result<ToolOutput, String>
where
    F: FnOnce(&mut Session, &Map<String, Value>) -> Result<Value, String>,
{
    ensure_write_enabled(sess)?;
    let dry = args.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(true);
    if !dry
        && sess.write_mode == CapWriteMode::ProposeOnly
        && matches!(
            tool_name,
            "item_update"
                | "moodboard_create"
                | "moodboard_update"
                | "stack_create"
                | "stack_update"
                | "stack_dissolve"
        )
    {
        return stage_write_as_proposal(sess, tool_name, args);
    }
    let write_lock_arc = sess.write_lock_arc();
    let _write_guard = write_lock_arc
        .as_ref()
        .map(|m| m.lock().unwrap_or_else(|e| e.into_inner()));
    sess.check_if_match_rev(args)?;
    let res = f(sess, args)?;
    let rev = sess.local_rev;
    if !dry {
        sess.notify_resource_updated("trove://library/summary");
    }
    Ok(ToolOutput::json(attach_rev(res, rev)))
}

fn run_keyframes_scope_search(lib: &Library, args: &Map<String, Value>) -> Value {
    let q = args
        .get("q")
        .or_else(|| args.get("query"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .map(|n| (n as usize).clamp(1, 200))
        .unwrap_or(30);
    let mut hits: Vec<Value> = Vec::new();
    if let Some(ref mtx) = lib.store {
        if let Ok(guard) = mtx.lock() {
            if let Ok(mut stmt) = guard.conn().prepare(
                "SELECT asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json
                 FROM video_keyframes ORDER BY asset_id, frame_idx LIMIT 5000",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        let Ok(aid) = r.get::<_, String>(0) else {
                            continue;
                        };
                        let Some(&idx) = lib.id_to_idx.get(&aid) else {
                            continue;
                        };
                        let rec = &lib.records[idx];
                        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                            continue;
                        }
                        if let Some(q_str) = q {
                            let ql = q_str.to_lowercase();
                            let name_hit = rec.name.to_lowercase().contains(&ql);
                            let tag_hit = rec.tags.iter().any(|t| t.to_lowercase().contains(&ql));
                            let extra: Option<String> = r.get(4).ok().flatten();
                            let extra_hit = extra
                                .as_deref()
                                .is_some_and(|s| s.to_lowercase().contains(&ql));
                            if !name_hit && !tag_hit && !extra_hit {
                                continue;
                            }
                        }
                        hits.push(json!({
                            "id": rec.id,
                            "name": rec.name,
                            "frameIdx": r.get::<_, i64>(1).unwrap_or(0),
                            "tsSec": r.get::<_, f64>(2).unwrap_or(0.0),
                            "thumbRelPath": r.get::<_, Option<String>>(3).ok().flatten(),
                        }));
                        if hits.len() >= limit {
                            break;
                        }
                    }
                }
            }
        }
    }
    json!({
        "available": true,
        "mode": "keyframes",
        "scope": "keyframes",
        "query": q,
        "total": hits.len(),
        "returned": hits.len(),
        "items": hits,
    })
}

pub fn call_tool_ex(
    sess: &mut Session,
    name: &str,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    call_tool_ex_with_meta(sess, name, args, None, None)
}

pub(crate) fn call_tool_ex_with_meta(
    sess: &mut Session,
    name: &str,
    args: &Map<String, Value>,
    cancel_flag: Option<&Arc<std::sync::atomic::AtomicBool>>,
    progress_token: Option<&Value>,
) -> Result<ToolOutput, String> {
    check_ocap_authorization(sess, name)?;
    if cancel_flag.is_some_and(|f| f.load(Ordering::Acquire)) {
        return Err(format!("工具调用 {name} 已被取消（cancelled）"));
    }

    match name {
        "list_libraries" => tool_list_libraries(sess),
        "switch_library" => tool_switch_library(sess, args),
        "library_info" => {
            let summary = build_library_summary_value(sess.lib_mut()?);
            let rev = sess.local_rev;
            Ok(ToolOutput::json(attach_rev(summary, rev)))
        }
        "stats" => Ok(ToolOutput::json(
            serde_json::to_value(sess.lib_mut()?.mcp_summary_stats()).unwrap(),
        )),
        "library_health_check" => Ok(ToolOutput::json(run_library_health_check(sess.lib_mut()?)?)),
        "search_items" => tool_search_items(sess, args),
        "item_get" => tool_item_get(sess, args),
        "item_thumbnail" => tool_item_thumbnail(sess, args),
        "item_contact_sheet" => tool_item_contact_sheet(sess, args),
        "item_reveal_in_gui" => tool_item_reveal_in_gui(sess, args),
        "ocr_search" => Ok(ToolOutput::json(tool_ocr_search(sess, args)?)),
        "prompt_render" => Ok(ToolOutput::json(tool_prompt_render(sess, args)?)),
        "text_search" => Ok(ToolOutput::json(tool_text_search(sess, args)?)),
        "compound_members" => Ok(ToolOutput::json(tool_compound_members(sess, args)?)),
        "archive_inspect" => Ok(ToolOutput::json(tool_archive_inspect(sess, args)?)),
        "workflow_query" => Ok(ToolOutput::json(tool_workflow_query(sess, args)?)),
        "recipe_search" => Ok(ToolOutput::json(tool_recipe_search(sess, args)?)),
        "cluster_graph" => Ok(ToolOutput::json(tool_cluster_graph(sess, args)?)),
        "asset_refs" => Ok(ToolOutput::json(tool_asset_refs(sess, args)?)),
        "asset_lineage_graph" => Ok(ToolOutput::json(tool_asset_lineage_graph(sess, args)?)),
        "trails_query" => Ok(ToolOutput::json(tool_trails_query(sess, args)?)),
        "proposal_create" => Ok(ToolOutput::json(tool_proposal_create(sess, args)?)),
        "proposal_list" => Ok(ToolOutput::json(tool_proposal_list(sess, args)?)),
        "proposal_get" => Ok(ToolOutput::json(tool_proposal_get(sess, args)?)),
        "proposal_cancel" => Ok(ToolOutput::json(tool_proposal_cancel(sess, args)?)),
        "lease_acquire" => Ok(ToolOutput::json(tool_lease_acquire(sess, args)?)),
        "lease_renew" => Ok(ToolOutput::json(tool_lease_renew(sess, args)?)),
        "lease_release" => Ok(ToolOutput::json(tool_lease_release(sess, args)?)),
        "lease_list" => Ok(ToolOutput::json(tool_lease_list(sess)?)),
        "job_status" => Ok(ToolOutput::json(tool_job_status(sess, args)?)),
        "job_cancel" => Ok(ToolOutput::json(tool_job_cancel(sess, args)?)),
        "semantic_search" => {
            let mode = args
                .get("mode")
                .and_then(Value::as_str)
                .unwrap_or("auto")
                .trim()
                .to_ascii_lowercase();
            let scope = args
                .get("scope")
                .and_then(Value::as_str)
                .unwrap_or("assets")
                .trim()
                .to_ascii_lowercase();
            if mode == "recipe" {
                return Ok(ToolOutput::json(tool_recipe_search(sess, args)?));
            }
            if mode == "cluster" {
                return Ok(ToolOutput::json(tool_cluster_graph(sess, args)?));
            }
            if scope == "keyframes" {
                let lib = sess.lib_mut()?;
                return Ok(ToolOutput::json(run_keyframes_scope_search(lib, args)));
            }
            let sdir = sess.effective_state_dir();
            let gui_url = sess.gui_url.clone();
            let gui_token = sess.gui_token.clone();
            let lib = sess.lib_mut()?;
            let bridge = SemanticBridgeConfig {
                gui_url: gui_url.as_deref(),
                gui_token: gui_token.as_deref(),
            };
            Ok(ToolOutput::json(semantic::run_semantic_search(
                lib, &sdir, &bridge, args,
            )?))
        }
        "color_similar" | "color_search" => Ok(ToolOutput::json(run_color_query(
            sess.lib_mut()?,
            args,
            name == "color_search",
        )?)),
        "people_list" | "list_people" => {
            Ok(ToolOutput::json(run_people_query(sess.lib_mut()?, args)?))
        }
        "list_folders" => tool_list_folders(sess),
        "list_tags" => tool_list_tags(sess),
        "duplicates" => tool_duplicates(sess, args),
        "actions" => Ok(tool_actions(sess)),
        "video_bookmarks_get" => Ok(ToolOutput::json(tool_video_bookmarks_get(sess, args)?)),
        "item_update" => run_write_tool_with_rev(sess, "item_update", args, tool_item_update),
        "moodboard_create" => {
            run_write_tool_with_rev(sess, "moodboard_create", args, run_moodboard_create)
        }
        "moodboard_update" => {
            run_write_tool_with_rev(sess, "moodboard_update", args, run_moodboard_update)
        }
        "stack_create" => run_write_tool_with_rev(sess, "stack_create", args, run_stack_create),
        "stack_update" => run_write_tool_with_rev(sess, "stack_update", args, run_stack_update),
        "stack_dissolve" => {
            run_write_tool_with_rev(sess, "stack_dissolve", args, run_stack_dissolve)
        }
        "video_bookmarks_mutate" => {
            run_write_tool_with_rev(sess, "video_bookmarks_mutate", args, run_video_bookmarks_mutate)
        }
        "export_to_root" => Ok(ToolOutput::json(tool_export_to_root(sess, args)?)),
        "export_bagit" => {
            let is_async = args.get("async").and_then(Value::as_bool).unwrap_or(false);
            if is_async {
                ensure_write_enabled(sess)?;
                let job_id = gen_workflow_id("job");
                let flag = sess.cancel_registry.register(&job_id);
                let now = now_ms();
                let pt = progress_token
                    .cloned()
                    .unwrap_or_else(|| Value::String(job_id.clone()));
                sess.jobs.insert(AsyncJobState {
                    job_id: job_id.clone(),
                    tool: "export_bagit".to_string(),
                    status: "running".to_string(),
                    progress: 0.0,
                    total: 1.0,
                    message: "starting export_bagit".to_string(),
                    progress_token: Some(pt.clone()),
                    result: None,
                    error: None,
                    created_at_ms: now,
                    updated_at_ms: now,
                });
                let jobs = Arc::clone(&sess.jobs);
                let hub = sess.sse_hub.clone();
                let sid = (!sess.session_id.is_empty()).then(|| sess.session_id.clone());
                let cancel_reg = Arc::clone(&sess.cancel_registry);
                let mut bg_sess = Session::new(
                    sess.path.clone(),
                    sess.cache_dir.clone(),
                    sess.state_dir.clone(),
                    sess.inplace,
                    sess.allow_write,
                    sess.gui_url.clone(),
                    sess.gui_token.clone(),
                )
                .with_write_mode(sess.write_mode)
                .with_allow_roots(sess.effective_allowed_roots());
                if let Some(ref h) = hub {
                    bg_sess = bg_sess.with_sse_hub(Arc::clone(h));
                }
                if let Some(ref s) = sid {
                    bg_sess = bg_sess.with_session_id(s.clone());
                }
                let bg_args = args.clone();
                let jid_bg = job_id.clone();
                let pt_bg = pt.clone();
                let _ = std::thread::Builder::new()
                    .name("trove-mcp-job".into())
                    .spawn(move || {
                        if flag.load(Ordering::Acquire) {
                            jobs.update(&jid_bg, |j| {
                                j.status = "cancelled".to_string();
                                j.message = "cancelled before start".to_string();
                            });
                            cancel_reg.remove(&jid_bg);
                            return;
                        }
                        if let Some(ref h) = hub {
                            h.emit_progress(sid.as_deref(), &pt_bg, 0.2, Some(1.0), Some("export_bagit running"));
                        }
                        match tool_export_bagit(&mut bg_sess, &bg_args, Some(&flag), Some(&pt_bg)) {
                            Ok(res) => {
                                if flag.load(Ordering::Acquire) {
                                    jobs.update(&jid_bg, |j| {
                                        j.status = "cancelled".to_string();
                                        j.message = "cancelled".to_string();
                                    });
                                } else {
                                    jobs.update(&jid_bg, |j| {
                                        j.status = "completed".to_string();
                                        j.progress = 1.0;
                                        j.message = "completed".to_string();
                                        j.result = Some(res);
                                    });
                                }
                            }
                            Err(e) => {
                                let was_cancelled = flag.load(Ordering::Acquire);
                                jobs.update(&jid_bg, |j| {
                                    j.status = if was_cancelled { "cancelled" } else { "failed" }.to_string();
                                    j.error = Some(e);
                                });
                            }
                        }
                        cancel_reg.remove(&jid_bg);
                    });
                return Ok(ToolOutput::json(json!({
                    "action": "export_bagit",
                    "async": true,
                    "jobId": job_id,
                    "status": "running",
                    "progressToken": pt,
                })));
            }
            Ok(ToolOutput::json(tool_export_bagit(
                sess,
                args,
                cancel_flag,
                progress_token,
            )?))
        }
        "import_from_root" => {
            run_write_tool_with_rev(sess, "import_from_root", args, tool_import_from_root)
        }
        "collect_url" => run_write_tool_with_rev(sess, "collect_url", args, tool_collect_url),
        _ => {
            let Some(a) = cached_derived_action(name) else {
                return Err(format!("没有这个工具：{name:?}"));
            };
            let aname = a["name"].as_str().unwrap();
            if is_mcp_restricted_action(aname) {
                return Err(format!("MCP 上下文禁止执行受限管理动作：{aname}"));
            }
            if !a.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false) {
                return Err(format!("没有这个工具：{name:?}"));
            }
            ensure_write_enabled(sess)?;
            let dry = args.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(true);
            if !dry
                && sess.write_mode == CapWriteMode::ProposeOnly
                && matches!(
                    aname,
                    "item.update" | "item.batch_update" | "folder.create"
                )
            {
                let kind = match aname {
                    "item.update" | "item.batch_update" => "item_update",
                    "folder.create" => "folder_create",
                    _ => name,
                };
                return stage_write_as_proposal(sess, kind, args);
            }
            let write_lock_arc = sess.write_lock_arc();
            let _write_guard = write_lock_arc
                .as_ref()
                .map(|m| m.lock().unwrap_or_else(|e| e.into_inner()));
            sess.check_if_match_rev(args)?;
            let params: Map<String, Value> = args
                .iter()
                .filter(|(k, _)| {
                    !matches!(k.as_str(), "dry_run" | "if_match_rev" | "ifMatchRev")
                })
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect();
            sess.ensure_loaded()?;
            if matches!(aname, "item.update" | "item.batch_update") {
                if let Some(ref lib) = sess.lib {
                    guard_item_update_folder_params(lib, &params)?;
                }
            }
            if matches!(aname, "undo" | "redo") {
                if let Some(ref lib) = sess.lib {
                    guard_mcp_undo_redo(lib, aname == "undo")?;
                }
            }
            let mut res = run_action_with_lib_ex(
                aname,
                &sess.path,
                sess.lib.as_deref(),
                Some(&params),
                dry,
                true,
            )
            .map_err(|e| e.to_string())?;
            if !dry {
                sess.after_self_write(&res)?;
                sess.notify_resource_updated("trove://library/summary");
            }
            if matches!(aname, "undo" | "redo") {
                if let Some(ref lib) = sess.lib {
                    sanitize_mcp_undo_redo_response(lib, &mut res);
                }
            }
            if let Some(obj) = res.as_object_mut() {
                obj.insert("dry_run".into(), json!(dry));
                obj.insert("rev".into(), json!(sess.local_rev));
            }
            Ok(ToolOutput::json(res))
        }
    }
}

pub fn call_tool(
    sess: &mut Session,
    name: &str,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    call_tool_ex(sess, name, args).map(|o| o.payload)
}

pub fn handle_msg(sess: &mut Session, msg: &Value) -> Option<Value> {
    let Some(obj) = msg.as_object() else {
        return Some(json!({
            "jsonrpc": "2.0",
            "id": Value::Null,
            "error": {"code": -32600, "message": "不是 JSON-RPC 对象"}
        }));
    };
    // Handle client-to-server JSON-RPC response (e.g. response to server's `roots/list` request).
    if !obj.contains_key("method") && obj.contains_key("id") {
        if let Some(res) = obj.get("result") {
            if res.get("roots").is_some() {
                sess.apply_roots_list_response(res);
            }
        }
        return None;
    }

    let mid = obj.get("id").cloned().unwrap_or(Value::Null);
    let has_id = obj.contains_key("id");
    let method = obj.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = obj
        .get("params")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();

    let resp = match method {
        "initialize" => {
            if let Some(caps) = params.get("capabilities").and_then(|v| v.as_object()) {
                if let Some(roots_cap) = caps.get("roots") {
                    if !roots_cap.is_null() && roots_cap.as_bool() != Some(false) {
                        sess.client_supports_roots = true;
                        sess.roots_dirty = true;
                    }
                }
            }
            if params.get("roots").is_some() {
                sess.apply_roots_list_response(&Value::Object(params.clone()));
            }
            let negotiated = negotiate_protocol_version(
                params.get("protocolVersion").and_then(|v| v.as_str()),
            );
            let rw = if sess.allow_write { "可写" } else { "只读" };
            let kind = sess.library_mode_label();
            let tier = sess.toolset.as_str();
            json!({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "protocolVersion": negotiated,
                    "capabilities": {
                        "tools": {"listChanged": false},
                        "resources": {"subscribe": true, "listChanged": false},
                        "prompts": {"listChanged": false},
                        "completions": {},
                    },
                    "serverInfo": {
                        "name": "trove",
                        "title": format!("Trove 资源库（{kind}·{rw}）"),
                        "version": env!("CARGO_PKG_VERSION"),
                    },
                    "instructions": format!(
                        "Trove 资源库（{kind} 模式·{rw}·writeMode={}·toolset={tier}）的原生 Rust MCP 3.0 服务：支持 OCap 衰减能力令牌与库外 agent-sandbox 视觉提案沙盒、120s 人类优先软租约、C2PA 四态、APFS 版本链、视觉配方 recipe_search、DPP 16-图凸包拼板、Leiden 聚类 cluster_graph、外部反链/轨迹、Export 2.0 + BagIt 逃生舱、GET /mcp SSE 事件流、outputSchema/structuredContent、resources/subscribe 与带真取消的异步 progressToken。",
                        sess.write_mode.as_str()
                    ),
                }
            })
        }
        "notifications/initialized" => return None,
        "notifications/cancelled" => {
            let key_opt = params
                .get("requestId")
                .or_else(|| params.get("jobId"))
                .map(|v| match v {
                    Value::String(s) => s.clone(),
                    other => other.to_string(),
                });
            if let Some(key) = key_opt {
                if sess.cancel_registry.cancel(&key) {
                    sess.jobs.update(&key, |j| {
                        if j.status == "running" {
                            j.status = "cancelled".to_string();
                            j.message = "cancelled via notifications/cancelled".to_string();
                        }
                    });
                }
            }
            return None;
        }
        "notifications/roots/list_changed" => {
            if params.get("roots").is_some() {
                sess.apply_roots_list_response(&Value::Object(params));
            } else {
                // Fail-closed: clear stale client roots immediately and mark dirty for `roots/list` refresh.
                sess.client_roots.clear();
                sess.roots_dirty = true;
            }
            return None;
        }
        "ping" => json!({"jsonrpc": "2.0", "id": mid, "result": {}}),
        "tools/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"tools": build_tools_for_toolset(sess.allow_write, sess.toolset)}
        }),
        "tools/call" => {
            let tname = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let targs = params
                .get("arguments")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let progress_token = params
                .get("_meta")
                .and_then(Value::as_object)
                .and_then(|m| m.get("progressToken"))
                .cloned()
                .or_else(|| targs.get("progress_token").cloned());
            let req_cancel_key = match &mid {
                Value::String(s) if !s.is_empty() => Some(s.clone()),
                Value::Number(n) => Some(n.to_string()),
                _ => None,
            };
            let cancel_flag = req_cancel_key
                .as_deref()
                .map(|k| sess.cancel_registry.register(k));
            if let Some(ref pt) = progress_token {
                sess.emit_progress(pt, 0.0, Some(1.0), Some(&format!("starting {tname}")));
            }
            let call_res = call_tool_ex_with_meta(
                sess,
                tname,
                &targs,
                cancel_flag.as_ref(),
                progress_token.as_ref(),
            );
            if let Some(ref key) = req_cancel_key {
                sess.cancel_registry.remove(key);
            }
            let content = match call_res {
                Ok(out) => {
                    if let Some(ref pt) = progress_token {
                        sess.emit_progress(pt, 1.0, Some(1.0), Some(&format!("finished {tname}")));
                    }
                    let mut text =
                        serde_json::to_string_pretty(&out.payload).unwrap_or_else(|_| "{}".into());
                    if text.chars().count() > MAX_TEXT {
                        let clipped: String = text.chars().take(MAX_TEXT).collect();
                        text = format!("{clipped}\n…（结果被截断；用 limit/offset 缩小范围）");
                    }
                    let mut blocks = vec![json!({"type": "text", "text": text})];
                    blocks.extend(out.images);
                    let mut res_obj = json!({"content": blocks, "isError": false});
                    if out.payload.is_object() {
                        res_obj
                            .as_object_mut()
                            .unwrap()
                            .insert("structuredContent".into(), out.payload);
                    }
                    res_obj
                }
                Err(e) => {
                    eprintln!("[mcp] {tname} failed: {e}");
                    json!({"content": [{"type": "text", "text": e}], "isError": true})
                }
            };
            json!({"jsonrpc": "2.0", "id": mid, "result": content})
        }
        "resources/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"resources": build_resources_list()}
        }),
        "resources/templates/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"resourceTemplates": build_resource_templates_list()}
        }),
        "resources/subscribe" => {
            let uri = params
                .get("uri")
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("");
            if !uri.starts_with("trove://") || uri.len() > 512 {
                json!({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": -32602, "message": format!("非法资源订阅 URI：{uri:?}")}
                })
            } else {
                sess.subscribed_uris.insert(uri.to_string());
                if let Some(ref hub) = sess.sse_hub {
                    if !sess.session_id.is_empty() {
                        hub.subscribe_resource(&sess.session_id, uri);
                    }
                }
                json!({"jsonrpc": "2.0", "id": mid, "result": {}})
            }
        }
        "resources/unsubscribe" => {
            let uri = params
                .get("uri")
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("");
            sess.subscribed_uris.remove(uri);
            if let Some(ref hub) = sess.sse_hub {
                if !sess.session_id.is_empty() {
                    hub.unsubscribe_resource(&sess.session_id, uri);
                }
            }
            json!({"jsonrpc": "2.0", "id": mid, "result": {}})
        }
        "resources/read" => {
            let uri = params.get("uri").and_then(|v| v.as_str()).unwrap_or("");
            match read_resource(sess, uri) {
                Ok(result) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
                Err((code, message)) => json!({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": code, "message": message}
                }),
            }
        }
        "prompts/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"prompts": build_prompts_list()}
        }),
        "prompts/get" => {
            let pname = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let pargs = params
                .get("arguments")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            match get_prompt(pname, &pargs) {
                Ok(result) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
                Err((code, message)) => json!({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": code, "message": message}
                }),
            }
        }
        "completion/complete" => match complete_argument(sess, &params) {
            Ok(result) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
            Err((code, message)) => json!({
                "jsonrpc": "2.0",
                "id": mid,
                "error": {"code": code, "message": message}
            }),
        },
        _ => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "error": {"code": -32601, "message": format!("不认识的方法：{method:?}")}
        }),
    };
    has_id.then_some(resp)
}
