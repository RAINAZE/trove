//! `IngestSink` trait implementation for `Store` and Day-0 / open / migration `probe_library` inspection.

use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use crate::{
    cloud_provider_for_path, find_inplace_registry_entry, inplace_catalog_path,
    is_cloud_evicted_path, load_inplace_registry, load_net_profile_from_meta,
    parse_last_writer_from_meta, reconcile_inplace_paths, scan_sync_conflict_files,
    volume_mount_info, AssetUpsert, FolderCreate, LibraryKind, ManifestDoc, MutationReport,
    NetProfile, ReconcileStats, Store, StoreResult, XmpMode, SCHEMA_VERSION,
};

/// Result of `probe_library(path, state_dir)` for Day-0 / open / migration routing.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeResult {
    pub path: String,
    pub exists: bool,
    pub library_kind: LibraryKind,
    pub library_id: Option<String>,
    pub name: Option<String>,
    pub format_version: Option<u32>,
    pub sync_safe_mode: Option<bool>,
    pub has_sync_conflict: bool,
    pub conflict_files: Vec<String>,
    pub is_cloud_synced_path: bool,
    pub cloud_provider: Option<String>,
    pub is_catalog_dataless: bool,
    pub store_suspended: bool,
    pub data_version: Option<i64>,
    pub last_writer_device: Option<String>,
    pub last_writer_host: Option<String>,
    pub last_writer_ts_ms: Option<i64>,
    pub writable: bool,
    pub xmp_mode: Option<String>,
    pub catalog_path: Option<String>,
    pub item_count: Option<usize>,
    pub folder_count: Option<usize>,
    pub tag_count: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_provider: Option<String>,
    #[serde(default)]
    pub is_network_mount: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mount_fs_type: Option<String>,
}

/// Shared batch-write interface pre-reserved for `trove-ingest` (M2/M3).
pub trait IngestSink {
    fn sink_upsert_assets_batch(
        &mut self,
        assets: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport>;

    fn sink_create_folders_batch(
        &mut self,
        folders: &[FolderCreate],
        label: &str,
    ) -> StoreResult<MutationReport>;

    fn sink_reconcile_inplace_paths(
        &mut self,
        changed_paths: &[PathBuf],
        full_scan: bool,
    ) -> StoreResult<ReconcileStats>;
}

impl IngestSink for Store {
    fn sink_upsert_assets_batch(
        &mut self,
        assets: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.upsert_assets_batch(assets, label)
    }

    fn sink_create_folders_batch(
        &mut self,
        folders: &[FolderCreate],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.create_folders_batch(folders, label)
    }

    fn sink_reconcile_inplace_paths(
        &mut self,
        changed_paths: &[PathBuf],
        full_scan: bool,
    ) -> StoreResult<ReconcileStats> {
        reconcile_inplace_paths(self, changed_paths, full_scan)
    }
}

pub(crate) fn load_meta_map(conn: &Connection) -> StoreResult<HashMap<String, String>> {
    let mut stmt = conn.prepare("SELECT key, value FROM library_meta")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
    let mut map = HashMap::new();
    for item in rows {
        let (k, v) = item?;
        map.insert(k, v);
    }
    Ok(map)
}

fn count_eagle_folders(nodes: &[serde_json::Value]) -> usize {
    let mut total = 0usize;
    for n in nodes {
        total += 1;
        if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
            total += count_eagle_folders(ch);
        }
    }
    total
}

#[derive(Default)]
struct SqliteProbeInfo {
    sync_safe: Option<bool>,
    xmp_mode: Option<String>,
    items: Option<usize>,
    folders: Option<usize>,
    tags: Option<usize>,
    data_version: Option<i64>,
    last_writer_device: Option<String>,
    last_writer_host: Option<String>,
    last_writer_ts_ms: Option<i64>,
    source_provider: Option<String>,
    net_profile: NetProfile,
}

fn query_sqlite_probe_info(catalog_path: &Path) -> SqliteProbeInfo {
    if is_cloud_evicted_path(catalog_path) {
        return SqliteProbeInfo::default();
    }
    let Ok(conn) = Connection::open_with_flags(catalog_path, OpenFlags::SQLITE_OPEN_READ_ONLY) else {
        return SqliteProbeInfo::default();
    };
    let meta = load_meta_map(&conn).unwrap_or_default();
    let sync_safe = meta
        .get("sync_safe_mode")
        .map(|val| val == "1" || val.eq_ignore_ascii_case("true"));
    let xmp_mode = conn
        .query_row::<String, _, _>(
            "SELECT xmp_mode FROM in_place_roots ORDER BY root_id LIMIT 1",
            [],
            |r| r.get(0),
        )
        .ok()
        .or_else(|| meta.get("xmp_mode").cloned())
        .and_then(|raw| XmpMode::parse(&raw).map(|m| m.as_str().to_string()));
    let items = conn
        .query_row::<i64, _, _>("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
        .ok()
        .map(|v| v.max(0) as usize);
    let folders = conn
        .query_row::<i64, _, _>("SELECT COUNT(*) FROM folders", [], |r| r.get(0))
        .ok()
        .map(|v| v.max(0) as usize);
    let tags = conn
        .query_row::<i64, _, _>("SELECT COUNT(*) FROM tags", [], |r| r.get(0))
        .ok()
        .map(|v| v.max(0) as usize);
    let data_version = conn
        .query_row::<i64, _, _>("PRAGMA data_version", [], |r| r.get(0))
        .ok();
    let (last_writer_device, last_writer_host, last_writer_ts_ms) =
        parse_last_writer_from_meta(&meta);
    let source_provider = meta
        .get("source_provider")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let net_profile = load_net_profile_from_meta(&meta);
    SqliteProbeInfo {
        sync_safe,
        xmp_mode,
        items,
        folders,
        tags,
        data_version,
        last_writer_device,
        last_writer_host,
        last_writer_ts_ms,
        source_provider,
        net_profile,
    }
}

fn is_path_writable_best_effort(p: &Path) -> bool {
    let Ok(md) = fs::metadata(p) else {
        return false;
    };
    if md.permissions().readonly() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        if let Ok(c) = CString::new(p.as_os_str().as_bytes()) {
            return unsafe { libc::access(c.as_ptr(), libc::W_OK) } == 0;
        }
    }
    true
}

/// Probe any local directory to classify it as `trove_managed`, `eagle_legacy`, `in_place`, or `plain_dir`.
/// Never opens cloud-evicted (`SF_DATALESS` or `.icloud`) catalog/manifest files!
pub fn probe_library(path: &Path, state_dir: Option<&Path>) -> ProbeResult {
    let exists = path.exists();
    let canon = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let path_str = canon.to_string_lossy().into_owned();
    let cloud_provider = cloud_provider_for_path(&canon)
        .or_else(|| cloud_provider_for_path(path))
        .map(str::to_string);
    let cloud_synced = cloud_provider.is_some();
    let mount_info = volume_mount_info(&canon).or_else(|| volume_mount_info(path));
    let is_net_mount = mount_info.as_ref().is_some_and(|m| m.is_network);
    let mount_fs_type = mount_info
        .as_ref()
        .map(|m| m.fs_type.clone())
        .filter(|s| !s.is_empty());

    if !exists || !canon.is_dir() {
        // Check whether this offline/unmounted path is a registered In-Place root!
        if let Some(sdir) = state_dir {
            let reg = load_inplace_registry(sdir);
            if let Some(entry) = find_inplace_registry_entry(&reg, path) {
                let cat = inplace_catalog_path(sdir, &entry.library_id);
                let cat_dataless = is_cloud_evicted_path(&cat);
                let conflicts = cat
                    .parent()
                    .map(scan_sync_conflict_files)
                    .unwrap_or_default();
                let info = if cat.is_file() && !cat_dataless {
                    query_sqlite_probe_info(&cat)
                } else {
                    SqliteProbeInfo {
                        xmp_mode: entry.xmp_mode.clone(),
                        ..Default::default()
                    }
                };
                return ProbeResult {
                    path: path_str,
                    exists,
                    library_kind: LibraryKind::InPlace,
                    library_id: Some(entry.library_id.clone()),
                    name: entry.name.clone().or_else(|| {
                        path.file_name().and_then(|s| s.to_str()).map(str::to_string)
                    }),
                    format_version: Some(SCHEMA_VERSION as u32),
                    sync_safe_mode: info.sync_safe,
                    has_sync_conflict: !conflicts.is_empty(),
                    conflict_files: conflicts,
                    is_cloud_synced_path: cloud_synced,
                    cloud_provider,
                    is_catalog_dataless: cat_dataless,
                    store_suspended: false,
                    data_version: info.data_version,
                    last_writer_device: info.last_writer_device,
                    last_writer_host: info.last_writer_host,
                    last_writer_ts_ms: info.last_writer_ts_ms,
                    writable: false,
                    xmp_mode: info.xmp_mode,
                    catalog_path: Some(cat.to_string_lossy().into_owned()),
                    item_count: info.items,
                    folder_count: info.folders,
                    tag_count: info.tags,
                    source_provider: info.source_provider,
                    is_network_mount: is_net_mount
                        || entry
                            .volume_uuid
                            .as_deref()
                            .is_some_and(|v| v.starts_with("netvol:")),
                    mount_fs_type,
                };
            }
        }
        return ProbeResult {
            path: path_str,
            exists,
            library_kind: LibraryKind::PlainDir,
            library_id: None,
            name: None,
            format_version: None,
            sync_safe_mode: None,
            has_sync_conflict: false,
            conflict_files: Vec::new(),
            is_cloud_synced_path: cloud_synced,
            cloud_provider,
            is_catalog_dataless: false,
            store_suspended: false,
            data_version: None,
            last_writer_device: None,
            last_writer_host: None,
            last_writer_ts_ms: None,
            writable: false,
            xmp_mode: None,
            catalog_path: None,
            item_count: None,
            folder_count: None,
            tag_count: None,
            source_provider: None,
            is_network_mount: is_net_mount,
            mount_fs_type,
        };
    }

    // 1. Managed `.trovelib` package (including when manifest.json or catalog.sqlite is cloud-evicted!)
    let manifest_path = canon.join("manifest.json");
    let catalog_path = canon.join("catalog.sqlite");
    let manifest_dataless = is_cloud_evicted_path(&manifest_path);
    let catalog_dataless = is_cloud_evicted_path(&catalog_path);
    let has_manifest = manifest_path.is_file() || manifest_dataless;
    let has_catalog = catalog_path.is_file() || catalog_dataless;
    if has_manifest && has_catalog {
        let conflicts = scan_sync_conflict_files(&canon);
        let manifest: Option<ManifestDoc> = if manifest_dataless {
            None
        } else {
            fs::read_to_string(&manifest_path)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
        };
        let info = if catalog_dataless {
            SqliteProbeInfo::default()
        } else {
            query_sqlite_probe_info(&catalog_path)
        };
        let has_conflict = !conflicts.is_empty();
        let is_cat_dataless = manifest_dataless || catalog_dataless;
        let forward_compat_ro = manifest
            .as_ref()
            .is_some_and(|m| m.format_version > SCHEMA_VERSION as u32);
        let network_mount_ro = is_net_mount || info.net_profile == NetProfile::On;
        let writable = !has_conflict
            && !is_cat_dataless
            && !forward_compat_ro
            && !network_mount_ro
            && is_path_writable_best_effort(&catalog_path);
        return ProbeResult {
            path: path_str,
            exists: true,
            library_kind: LibraryKind::TroveManaged,
            library_id: manifest.as_ref().map(|m| m.library_id.clone()),
            name: manifest
                .as_ref()
                .map(|m| m.name.clone())
                .or_else(|| canon.file_stem().and_then(|s| s.to_str()).map(str::to_string)),
            format_version: manifest.as_ref().map(|m| m.format_version),
            sync_safe_mode: info.sync_safe,
            has_sync_conflict: has_conflict,
            conflict_files: conflicts,
            is_cloud_synced_path: cloud_synced,
            cloud_provider,
            is_catalog_dataless: is_cat_dataless,
            store_suspended: false,
            data_version: info.data_version,
            last_writer_device: info.last_writer_device,
            last_writer_host: info.last_writer_host,
            last_writer_ts_ms: info.last_writer_ts_ms,
            writable,
            xmp_mode: info.xmp_mode,
            catalog_path: Some(catalog_path.to_string_lossy().into_owned()),
            item_count: info.items,
            folder_count: info.folders,
            tag_count: info.tags,
            source_provider: info.source_provider,
            is_network_mount: network_mount_ro,
            mount_fs_type,
        };
    }

    // 2. Legacy Eagle `.library`
    let eagle_images = canon.join("images");
    let eagle_meta = canon.join("metadata.json");
    let eagle_meta_dataless = is_cloud_evicted_path(&eagle_meta);
    if eagle_images.is_dir() && (eagle_meta.is_file() || eagle_meta_dataless) {
        let conflicts = scan_sync_conflict_files(&canon);
        let has_conflict = !conflicts.is_empty();
        let meta_val: Option<serde_json::Value> = if eagle_meta_dataless {
            None
        } else {
            fs::read_to_string(&eagle_meta)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
        };
        let name = meta_val
            .as_ref()
            .and_then(|v| v.get("name").and_then(|n| n.as_str()).map(str::to_string))
            .filter(|s| !s.is_empty())
            .or_else(|| canon.file_stem().and_then(|s| s.to_str()).map(str::to_string));
        let folder_count = meta_val
            .as_ref()
            .and_then(|v| v.get("folders").and_then(|f| f.as_array()))
            .map(|arr| count_eagle_folders(arr));
        let item_count = fs::read_dir(&eagle_images).ok().map(|rd| {
            rd.flatten()
                .filter(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|n| n.ends_with(".info"))
                })
                .count()
        });
        let tags_json_path = canon.join("tags.json");
        let tag_count = if is_cloud_evicted_path(&tags_json_path) {
            None
        } else {
            fs::read_to_string(tags_json_path)
                .ok()
                .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
                .and_then(|v| v.get("historyTags").and_then(|a| a.as_array()).map(|a| a.len()))
        };
        let writable = !has_conflict && !eagle_meta_dataless && is_path_writable_best_effort(&canon);
        return ProbeResult {
            path: path_str,
            exists: true,
            library_kind: LibraryKind::EagleLegacy,
            library_id: None,
            name,
            format_version: None,
            sync_safe_mode: None,
            has_sync_conflict: has_conflict,
            conflict_files: conflicts,
            is_cloud_synced_path: cloud_synced,
            cloud_provider,
            is_catalog_dataless: eagle_meta_dataless,
            store_suspended: false,
            data_version: None,
            last_writer_device: None,
            last_writer_host: None,
            last_writer_ts_ms: None,
            writable,
            xmp_mode: None,
            catalog_path: None,
            item_count,
            folder_count,
            tag_count,
            source_provider: None,
            is_network_mount: is_net_mount,
            mount_fs_type,
        };
    }

    // 3. Registered In-Place directory in `<state_dir>/inplace_registry.json`
    if let Some(sdir) = state_dir {
        let reg = load_inplace_registry(sdir);
        if let Some(entry) = find_inplace_registry_entry(&reg, &canon) {
            let cat = inplace_catalog_path(sdir, &entry.library_id);
            let cat_dataless = is_cloud_evicted_path(&cat);
            // In-Place iron law: only inspect the out-of-library `STATE_DIR/inplace/<id>/` catalog dir,
            // never the user's original mounted folder `canon`.
            let conflicts = cat
                .parent()
                .map(scan_sync_conflict_files)
                .unwrap_or_default();
            let has_conflict = !conflicts.is_empty();
            let info = if cat.is_file() && !cat_dataless {
                query_sqlite_probe_info(&cat)
            } else {
                SqliteProbeInfo {
                    xmp_mode: entry.xmp_mode.clone(),
                    ..Default::default()
                }
            };
            let writable = !has_conflict
                && !cat_dataless
                && is_path_writable_best_effort(&canon)
                && (!cat.is_file() || is_path_writable_best_effort(&cat));
            return ProbeResult {
                path: path_str,
                exists: true,
                library_kind: LibraryKind::InPlace,
                library_id: Some(entry.library_id.clone()),
                name: entry.name.clone().or_else(|| {
                    canon.file_name().and_then(|s| s.to_str()).map(str::to_string)
                }),
                format_version: Some(SCHEMA_VERSION as u32),
                sync_safe_mode: info.sync_safe,
                has_sync_conflict: has_conflict,
                conflict_files: conflicts,
                is_cloud_synced_path: cloud_synced,
                cloud_provider,
                is_catalog_dataless: cat_dataless,
                store_suspended: false,
                data_version: info.data_version,
                last_writer_device: info.last_writer_device,
                last_writer_host: info.last_writer_host,
                last_writer_ts_ms: info.last_writer_ts_ms,
                writable,
                xmp_mode: info.xmp_mode,
                catalog_path: Some(cat.to_string_lossy().into_owned()),
                item_count: info.items,
                folder_count: info.folders,
                tag_count: info.tags,
                source_provider: info.source_provider,
                is_network_mount: is_net_mount || info.net_profile == NetProfile::On,
                mount_fs_type,
            };
        }
    }

    // 4. Plain directory
    ProbeResult {
        path: path_str,
        exists: true,
        library_kind: LibraryKind::PlainDir,
        library_id: None,
        name: canon.file_name().and_then(|s| s.to_str()).map(str::to_string),
        format_version: None,
        sync_safe_mode: None,
        has_sync_conflict: false,
        conflict_files: Vec::new(),
        is_cloud_synced_path: cloud_synced,
        cloud_provider,
        is_catalog_dataless: false,
        store_suspended: false,
        data_version: None,
        last_writer_device: None,
        last_writer_host: None,
        last_writer_ts_ms: None,
        writable: is_path_writable_best_effort(&canon),
        xmp_mode: None,
        catalog_path: None,
        item_count: None,
        folder_count: None,
        tag_count: None,
        source_provider: None,
        is_network_mount: is_net_mount,
        mount_fs_type,
    }
}
