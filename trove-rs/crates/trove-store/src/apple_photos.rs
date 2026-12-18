//! Apple Photos (PhotoKit) zero-copy virtual source indexing inside `trove-store`.
//!
//! Hard guarantees:
//! - Zero media files are ever copied or written into `~/Pictures/Photos Library.photoslibrary`.
//! - All catalog metadata, tags, ratings, virtual folders, annotations, and sync state live inside
//!   the out-of-library SQLite catalog (`STATE_DIR/inplace/<library_id>/catalog.sqlite`).
//! - Sync operations NEVER clobber user-authored Trove fields (`star`, `triage`, `is_deleted`,
//!   `deleted_at_ms`, `annotation`, `ai_privacy`, `dominant_rgb`, `palettes_json`, `thumb_rel_path`,
//!   `url`, tags, or `folders(source = 'virtual')`).
//! - Every Apple Photos asset uses `root_id = "apple_photos"` and
//!   `rel_path = "apple-photos://asset/<PHAsset.localIdentifier>"` with
//!   `AssetRepresentation::Reference` (`3`) and `trait_bits::EXTERNAL_REF`.

use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use trove_types::{trait_bits, AssetDomain, AssetRepresentation, AssetSubtype, CardGrammar, CompoundKind};

use crate::tx::MutationReport;
use crate::{now_ms, Store, StoreResult};

pub const APPLE_PHOTOS_SOURCE_PROVIDER: &str = "apple_photos";
pub const APPLE_PHOTOS_ROOT_ID: &str = "apple_photos";
pub const APPLE_PHOTOS_URI_PREFIX: &str = "apple-photos://asset/";
pub const APPLE_PHOTOS_FOLDER_PREFIX: &str = "apple-photos://";

/// Returns `true` when `path` is a virtual Apple Photos asset URI (`apple-photos://asset/...`).
#[inline]
pub fn is_apple_photos_uri(path: &Path) -> bool {
    path.to_str()
        .is_some_and(|s| s.starts_with(APPLE_PHOTOS_URI_PREFIX))
}

/// Returns `true` when a raw path string is a virtual Apple Photos asset URI.
#[inline]
pub fn is_apple_photos_uri_str(raw: &str) -> bool {
    raw.starts_with(APPLE_PHOTOS_URI_PREFIX)
}

/// Read `library_meta['source_provider']` from any SQLite connection.
pub fn source_provider_from_conn(conn: &Connection) -> Option<String> {
    conn.query_row::<String, _, _>(
        "SELECT value FROM library_meta WHERE key = 'source_provider'",
        [],
        |r| r.get(0),
    )
    .optional()
    .ok()
    .flatten()
    .map(|s| s.trim().to_string())
    .filter(|s| !s.is_empty())
}

/// Returns `true` if `conn` belongs to an Apple Photos virtual In-Place catalog.
#[inline]
pub fn is_apple_photos_conn(conn: &Connection) -> bool {
    source_provider_from_conn(conn).as_deref() == Some(APPLE_PHOTOS_SOURCE_PROVIDER)
}

/// Aggregated local vs. iCloud-only residency statistics for an Apple Photos catalog.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplePhotosCloudStats {
    pub evicted_count: usize,
    pub evicted_bytes: u64,
    pub local_count: usize,
    pub local_bytes: u64,
    pub evicted_item_ids: Vec<String>,
    pub adjusted_item_ids: Vec<String>,
    pub truncated: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplePhotosAlbumInput {
    id: String,
    #[serde(default)]
    parent_id: Option<String>,
    name: String,
    fs_rel_dir: String,
    #[serde(default)]
    icon: Option<String>,
    #[serde(default)]
    sort_order: Option<i64>,
    #[serde(default)]
    member_asset_ids: Option<Vec<String>>,
}

#[derive(Debug, Clone, Default)]
struct ApplePhotosRecomputedStats {
    total_count: usize,
    photo_count: usize,
    video_count: usize,
    live_photo_count: usize,
    local_count: usize,
    cloud_only_count: usize,
    adjusted_count: usize,
    album_count: usize,
    local_bytes: u64,
    cloud_only_bytes: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplePhotosAssetInput {
    id: String,
    local_id: String,
    name: String,
    ext: String,
    #[serde(default)]
    mime: Option<String>,
    #[serde(default)]
    width: Option<f64>,
    #[serde(default)]
    height: Option<f64>,
    #[serde(default)]
    size_bytes: Option<i64>,
    #[serde(default)]
    duration_sec: Option<f64>,
    #[serde(default)]
    btime_ms: Option<i64>,
    #[serde(default)]
    mtime_ms: Option<i64>,
    #[serde(default)]
    taken_at_ms: Option<i64>,
    #[serde(default)]
    gps_lat: Option<f64>,
    #[serde(default)]
    gps_lon: Option<f64>,
    #[serde(default)]
    is_favorite: bool,
    #[serde(default)]
    is_cloud_only: bool,
    #[serde(default)]
    has_adjustments: bool,
    #[serde(default)]
    is_live_photo: bool,
    #[serde(default)]
    is_hdr: bool,
    #[serde(default)]
    is_raw: bool,
    #[serde(default)]
    is_video: bool,
    #[serde(default)]
    is_timelapse: bool,
    #[serde(default)]
    is_spatial: bool,
    #[serde(default)]
    original_filename: Option<String>,
    #[serde(default)]
    uti: Option<String>,
    #[serde(default)]
    subtypes: Vec<String>,
    #[serde(default)]
    album_ids: Option<Vec<String>>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplePhotosCloudUpdateInput {
    id: String,
    is_cloud_only: bool,
    #[serde(default)]
    size_bytes: Option<i64>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplePhotosPaletteSwatchInput {
    color: [u8; 3],
    #[serde(default)]
    ratio: f64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApplePhotosPaletteUpdateInput {
    #[serde(alias = "itemId", alias = "assetId", alias = "item_id", alias = "asset_id")]
    id: String,
    #[serde(default, alias = "dominant_rgb")]
    dominant_rgb: Option<i64>,
    #[serde(default)]
    palettes: Option<Vec<ApplePhotosPaletteSwatchInput>>,
    #[serde(default, alias = "palettes_json")]
    palettes_json: Option<String>,
}

fn kv_upsert(tx: &Transaction<'_>, section: &str, key: &str, val: &Value, now: i64) -> StoreResult<()> {
    tx.execute(
        "INSERT INTO workflow_kv(section, key, value_json, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(section, key) DO UPDATE SET
            value_json = excluded.value_json,
            updated_at_ms = excluded.updated_at_ms",
        params![section, key, val.to_string(), now],
    )?;
    Ok(())
}

fn kv_read(conn: &Connection, section: &str, key: &str) -> Option<Value> {
    conn.query_row::<String, _, _>(
        "SELECT value_json FROM workflow_kv WHERE section = ?1 AND key = ?2",
        params![section, key],
        |r| r.get(0),
    )
    .optional()
    .ok()
    .flatten()
    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
}

fn set_library_meta_in_tx(tx: &Transaction<'_>, key: &str, val: &str) -> StoreResult<()> {
    tx.execute(
        "INSERT INTO library_meta(key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![key, val],
    )?;
    Ok(())
}

fn merge_apple_photos_extra_json(existing: Option<&str>, ap_meta: Value) -> String {
    let mut root = existing
        .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default();
    root.insert("applePhotos".to_string(), ap_meta);
    Value::Object(root).to_string()
}

fn recompute_apple_photos_stats_in_tx(tx: &Transaction<'_>) -> StoreResult<ApplePhotosRecomputedStats> {
    let mut stats = ApplePhotosRecomputedStats::default();
    {
        let mut stmt = tx.prepare_cached(
            "SELECT size_bytes, domain, subtype, extra_json
             FROM assets
             WHERE is_deleted = 0 AND is_missing = 0 AND root_id = ?1",
        )?;
        let mut rows = stmt.query(params![APPLE_PHOTOS_ROOT_ID])?;
        while let Some(r) = rows.next()? {
            let sz: u64 = r.get::<_, i64>(0).unwrap_or(0).max(0) as u64;
            let domain: i64 = r.get::<_, i64>(1).unwrap_or(0);
            let subtype: i64 = r.get::<_, i64>(2).unwrap_or(0);
            let extra_raw: Option<String> = r.get(3)?;
            let mut is_cloud = false;
            let mut has_adj = false;
            if let Some(ref raw) = extra_raw {
                let might_cloud = raw.contains("\"isCloudOnly\":true")
                    || raw.contains("\"isCloudOnly\": true");
                let might_adj = raw.contains("\"hasAdjustments\":true")
                    || raw.contains("\"hasAdjustments\": true");
                if might_cloud || might_adj {
                    if let Ok(v) = serde_json::from_str::<Value>(raw) {
                        if let Some(ap) = v.get("applePhotos").and_then(|x| x.as_object()) {
                            is_cloud = ap
                                .get("isCloudOnly")
                                .and_then(|b| b.as_bool())
                                .unwrap_or(false);
                            has_adj = ap
                                .get("hasAdjustments")
                                .and_then(|b| b.as_bool())
                                .unwrap_or(false);
                        }
                    }
                }
            }
            stats.total_count += 1;
            if domain == AssetDomain::MotionVideo as i64 {
                stats.video_count += 1;
            } else {
                stats.photo_count += 1;
                if subtype == AssetSubtype::LivePhoto as i64 {
                    stats.live_photo_count += 1;
                }
            }
            if has_adj {
                stats.adjusted_count += 1;
            }
            if is_cloud {
                stats.cloud_only_count += 1;
                stats.cloud_only_bytes = stats.cloud_only_bytes.saturating_add(sz);
            } else {
                stats.local_count += 1;
                stats.local_bytes = stats.local_bytes.saturating_add(sz);
            }
        }
    }
    let album_count: i64 = tx.query_row(
        "SELECT COUNT(*) FROM folders
         WHERE source = 'fs'
           AND (fs_rel_dir LIKE 'apple-photos://album/%'
             OR fs_rel_dir LIKE 'apple-photos://folder/%')",
        [],
        |r| r.get(0),
    )?;
    stats.album_count = album_count.max(0) as usize;
    Ok(stats)
}

fn apply_change_token_override(merged: &mut Map<String, Value>, token_val: &Value) {
    match token_val {
        Value::Null => {
            merged.remove("changeTokenBase64");
        }
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                merged.remove("changeTokenBase64");
            } else {
                merged.insert("changeTokenBase64".to_string(), Value::String(trimmed.to_string()));
            }
        }
        _ => {}
    }
}

fn classify_apple_photos_item(item: &ApplePhotosAssetInput) -> (u8, u8, u8, u8, u64, u8) {
    let domain = if item.is_video {
        AssetDomain::MotionVideo as u8
    } else {
        AssetDomain::Visual2d as u8
    };
    let representation = AssetRepresentation::Reference as u8;
    let subtype = if item.is_video {
        AssetSubtype::VideoClip as u8
    } else if item.is_live_photo {
        AssetSubtype::LivePhoto as u8
    } else if item.is_raw {
        AssetSubtype::CameraRaw as u8
    } else {
        AssetSubtype::RasterImage as u8
    };
    let card_grammar = CardGrammar::VisualCanvas as u8;
    let mut traits: u64 = trait_bits::EXTERNAL_REF;
    if item.is_hdr {
        traits |= trait_bits::HDR;
    }
    if item.is_raw {
        traits |= trait_bits::CAMERA_RAW;
    }
    if item.gps_lat.is_some() && item.gps_lon.is_some() {
        traits |= trait_bits::HAS_GPS;
    }
    if item.is_live_photo {
        traits |= trait_bits::LIVE_PHOTO;
    }
    if item.is_timelapse {
        traits |= trait_bits::HAS_TIMELAPSE;
    }
    if item.is_spatial {
        traits |= trait_bits::SPATIAL_MVHEVC;
    }
    // Keep compound_kind = None for PhotoKit single-PHAsset entries (including Live Photo)
    // so InspectionStageRegistry routes images/Live Photos to Metal 2D Canvas cleanly.
    let compound_kind = CompoundKind::None as u8;
    (domain, representation, subtype, card_grammar, traits, compound_kind)
}

fn topo_order_albums(albums: &[ApplePhotosAlbumInput]) -> Vec<&ApplePhotosAlbumInput> {
    let by_id: HashMap<&str, &ApplePhotosAlbumInput> =
        albums.iter().map(|a| (a.id.as_str(), a)).collect();
    let mut visited: HashSet<&str> = HashSet::with_capacity(albums.len());
    let mut visiting: HashSet<&str> = HashSet::new();
    let mut out: Vec<&ApplePhotosAlbumInput> = Vec::with_capacity(albums.len());

    fn dfs<'a>(
        id: &'a str,
        by_id: &HashMap<&'a str, &'a ApplePhotosAlbumInput>,
        visited: &mut HashSet<&'a str>,
        visiting: &mut HashSet<&'a str>,
        out: &mut Vec<&'a ApplePhotosAlbumInput>,
    ) {
        if visited.contains(id) || visiting.contains(id) {
            return;
        }
        let Some(&node) = by_id.get(id) else {
            return;
        };
        visiting.insert(id);
        if let Some(ref pid) = node.parent_id {
            let p = pid.trim();
            if !p.is_empty() && p != id && by_id.contains_key(p) {
                dfs(p, by_id, visited, visiting, out);
            }
        }
        visiting.remove(id);
        visited.insert(id);
        out.push(node);
    }

    for a in albums {
        dfs(a.id.as_str(), &by_id, &mut visited, &mut visiting, &mut out);
    }
    out
}

impl Store {
    /// Return `library_meta['source_provider']` if configured (e.g. `Some("apple_photos")`).
    pub fn source_provider(&self) -> Option<String> {
        source_provider_from_conn(&self.conn)
    }

    /// Return `true` when this store is backed by an Apple Photos virtual source.
    #[inline]
    pub fn is_apple_photos_source(&self) -> bool {
        self.source_provider().as_deref() == Some(APPLE_PHOTOS_SOURCE_PROVIDER)
    }

    /// Load the `applePhotos` sub-object from `assets.extra_json` for a single asset.
    pub fn load_apple_photos_item_meta(&self, asset_id: &str) -> StoreResult<Option<Value>> {
        let raw: Option<String> = self
            .conn
            .query_row(
                "SELECT extra_json FROM assets WHERE id = ?1",
                params![asset_id],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        let Some(s) = raw else {
            return Ok(None);
        };
        let Ok(v) = serde_json::from_str::<Value>(&s) else {
            return Ok(None);
        };
        Ok(v.get("applePhotos").cloned())
    }

    /// Fast scan of cloud-only and adjusted Apple Photos assets directly from SQLite `assets.extra_json`.
    pub fn apple_photos_cloud_stats(&self, max_evicted_ids: usize) -> StoreResult<ApplePhotosCloudStats> {
        let mut stats = ApplePhotosCloudStats::default();
        let mut stmt = self.conn.prepare_cached(
            "SELECT id, size_bytes, extra_json
             FROM assets
             WHERE is_deleted = 0 AND is_missing = 0 AND root_id = ?1",
        )?;
        let mut rows = stmt.query(params![APPLE_PHOTOS_ROOT_ID])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let sz: u64 = r.get::<_, i64>(1).unwrap_or(0).max(0) as u64;
            let extra_raw: Option<String> = r.get(2)?;
            let mut is_cloud = false;
            let mut has_adj = false;
            if let Some(ref raw) = extra_raw {
                // Fast substring pre-check before JSON parsing for 100k+ photo libraries.
                let might_cloud = raw.contains("\"isCloudOnly\":true")
                    || raw.contains("\"isCloudOnly\": true");
                let might_adj = raw.contains("\"hasAdjustments\":true")
                    || raw.contains("\"hasAdjustments\": true");
                if might_cloud || might_adj {
                    if let Ok(v) = serde_json::from_str::<Value>(raw) {
                        if let Some(ap) = v.get("applePhotos").and_then(|x| x.as_object()) {
                            is_cloud = ap
                                .get("isCloudOnly")
                                .and_then(|b| b.as_bool())
                                .unwrap_or(false);
                            has_adj = ap
                                .get("hasAdjustments")
                                .and_then(|b| b.as_bool())
                                .unwrap_or(false);
                        }
                    }
                }
            }
            if has_adj {
                stats.adjusted_item_ids.push(id.clone());
            }
            if is_cloud {
                stats.evicted_count += 1;
                stats.evicted_bytes = stats.evicted_bytes.saturating_add(sz);
                if stats.evicted_item_ids.len() < max_evicted_ids {
                    stats.evicted_item_ids.push(id);
                } else {
                    stats.truncated = true;
                }
            } else {
                stats.local_count += 1;
                stats.local_bytes = stats.local_bytes.saturating_add(sz);
            }
        }
        Ok(stats)
    }

    /// Read persisted `workflow_kv("apple_photos", "state")` JSON object if present.
    pub fn apple_photos_persisted_sync_state_json(&self) -> Option<Value> {
        kv_read(&self.conn, "apple_photos", "state")
    }

    /// JSON state payload returned by `workflow_get_json("apple_photos_state")`.
    pub fn apple_photos_state_json(&self) -> StoreResult<Value> {
        let provider = self.source_provider();
        let is_ap = provider.as_deref() == Some(APPLE_PHOTOS_SOURCE_PROVIDER);
        let config = kv_read(&self.conn, "apple_photos", "config").unwrap_or_else(|| json!({}));
        let sync_state = kv_read(&self.conn, "apple_photos", "state").unwrap_or_else(|| json!({}));
        let stats = if is_ap {
            self.apple_photos_cloud_stats(50_000)?
        } else {
            ApplePhotosCloudStats::default()
        };
        Ok(json!({
            "sourceProvider": provider,
            "isApplePhotos": is_ap,
            "config": config,
            "syncState": sync_state,
            "evictedCount": stats.evicted_count,
            "evictedBytes": stats.evicted_bytes,
            "localCount": stats.local_count,
            "localBytes": stats.local_bytes,
            "evictedItemIds": stats.evicted_item_ids,
            "adjustedItemIds": stats.adjusted_item_ids,
            "adjustedCount": stats.adjusted_item_ids.len(),
            "truncated": stats.truncated,
        }))
    }

    /// Mark this In-Place catalog as an Apple Photos virtual source and persist config.
    pub fn apple_photos_configure(&mut self, obj: &Map<String, Value>) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let display_name = obj
            .get("name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let cfg = Value::Object(obj.clone());
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        set_library_meta_in_tx(&tx, "source_provider", APPLE_PHOTOS_SOURCE_PROVIDER)?;
        if let Some(ref name) = display_name {
            set_library_meta_in_tx(&tx, "name", name)?;
        }
        set_library_meta_in_tx(&tx, "updated_at_ms", &now.to_string())?;
        kv_upsert(&tx, "apple_photos", "config", &cfg, now)?;
        tx.commit()?;
        if let Some(name) = display_name {
            self.name = name;
        }
        Ok(MutationReport {
            seq: 0,
            op: "apple_photos.configure".into(),
            label: "配置 Apple 照片原位索引".into(),
            touched_asset_ids: Vec::new(),
            touched_folder_ids: Vec::new(),
            history: self.history_state()?,
        })
    }

    /// Synchronize Apple Photos album/smart-album hierarchy into `folders(source = 'fs')`
    /// while 100% preserving user-created `folders(source = 'virtual')`.
    ///
    /// - When an album omits `memberAssetIds` (`None`), existing `asset_folders` rows for surviving
    ///   albums are left untouched (pruned albums still cascade-delete their `asset_folders` links).
    /// - When an album includes `memberAssetIds: [...]`, `asset_folders` links for that `source = 'fs'`
    ///   album are atomically reconciled to match the provided `assets.id` list, and any added/removed
    ///   `asset_id`s are returned in `touched_asset_ids`.
    pub fn apple_photos_sync_albums(&mut self, obj: &Map<String, Value>) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let albums: Vec<ApplePhotosAlbumInput> = obj
            .get("albums")
            .cloned()
            .map(serde_json::from_value)
            .transpose()?
            .unwrap_or_default();
        let prune_missing = obj
            .get("pruneMissing")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);

        let now = now_ms();
        let ordered = topo_order_albums(&albums);
        let active_ids: HashSet<String> = ordered.iter().map(|a| a.id.clone()).collect();
        let has_member_updates = ordered.iter().any(|a| a.member_asset_ids.is_some());
        let mut touched_folders: Vec<String> = Vec::with_capacity(ordered.len());
        let mut touched_assets: HashSet<String> = HashSet::new();

        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        set_library_meta_in_tx(&tx, "source_provider", APPLE_PHOTOS_SOURCE_PROVIDER)?;

        let existing_fs_folders: HashSet<String> = if !prune_missing {
            let mut set = HashSet::new();
            let mut fstmt = tx.prepare_cached("SELECT id FROM folders WHERE source = 'fs'")?;
            let mut rows = fstmt.query([])?;
            while let Some(r) = rows.next()? {
                set.insert(r.get::<_, String>(0)?);
            }
            set
        } else {
            HashSet::new()
        };

        {
            let mut upsert_stmt = tx.prepare_cached(
                "INSERT INTO folders(
                    id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
                    sort_order, order_by, sort_increase, password_hash, password_tips,
                    ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                    created_at_ms, updated_at_ms, extra_json
                ) VALUES (
                    ?1, ?2, ?3, '', ?4, '', 'fs', ?5,
                    ?6, 'GLOBAL', 1, '', '',
                    1, 1, 0, NULL,
                    ?7, ?7, NULL
                )
                ON CONFLICT(id) DO UPDATE SET
                    parent_id = excluded.parent_id,
                    name = excluded.name,
                    icon = CASE WHEN excluded.icon != '' THEN excluded.icon ELSE folders.icon END,
                    source = 'fs',
                    fs_rel_dir = excluded.fs_rel_dir,
                    sort_order = excluded.sort_order,
                    updated_at_ms = excluded.updated_at_ms",
            )?;

            for (idx, alb) in ordered.iter().enumerate() {
                if alb.id.trim().is_empty() || alb.name.trim().is_empty() {
                    continue;
                }
                let parent = alb
                    .parent_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|p| {
                        !p.is_empty()
                            && *p != alb.id.as_str()
                            && (active_ids.contains(*p)
                                || (!prune_missing && existing_fs_folders.contains(*p)))
                    });
                let icon = alb.icon.as_deref().unwrap_or("");
                let sort_order = alb.sort_order.unwrap_or(idx as i64);
                upsert_stmt.execute(params![
                    alb.id,
                    parent,
                    alb.name.trim(),
                    icon,
                    alb.fs_rel_dir.trim(),
                    sort_order,
                    now,
                ])?;
                touched_folders.push(alb.id.clone());
            }
        }

        if has_member_updates {
            let mut valid_ap_assets: HashSet<String> = HashSet::new();
            {
                let mut astmt = tx.prepare_cached(
                    "SELECT id FROM assets WHERE root_id = ?1",
                )?;
                let mut rows = astmt.query(params![APPLE_PHOTOS_ROOT_ID])?;
                while let Some(r) = rows.next()? {
                    valid_ap_assets.insert(r.get::<_, String>(0)?);
                }
            }
            let mut sel_members = tx.prepare_cached(
                "SELECT asset_id FROM asset_folders WHERE folder_id = ?1",
            )?;
            let mut del_member = tx.prepare_cached(
                "DELETE FROM asset_folders WHERE asset_id = ?1 AND folder_id = ?2",
            )?;
            let mut ins_member = tx.prepare_cached(
                "INSERT OR IGNORE INTO asset_folders(asset_id, folder_id, added_at_ms)
                 VALUES (?1, ?2, ?3)",
            )?;

            for alb in &ordered {
                let fid = alb.id.trim();
                if fid.is_empty() || alb.name.trim().is_empty() {
                    continue;
                }
                let Some(ref member_ids) = alb.member_asset_ids else {
                    continue;
                };
                let mut existing: HashSet<String> = HashSet::new();
                {
                    let mut rows = sel_members.query(params![fid])?;
                    while let Some(r) = rows.next()? {
                        existing.insert(r.get::<_, String>(0)?);
                    }
                }
                let mut desired: HashSet<String> = HashSet::with_capacity(member_ids.len());
                for raw_aid in member_ids {
                    let aid = raw_aid.trim();
                    if !aid.is_empty() && valid_ap_assets.contains(aid) {
                        desired.insert(aid.to_string());
                    }
                }
                for aid in existing.difference(&desired) {
                    del_member.execute(params![aid, fid])?;
                    touched_assets.insert(aid.clone());
                }
                for aid in desired.difference(&existing) {
                    ins_member.execute(params![aid, fid, now])?;
                    touched_assets.insert(aid.clone());
                }
            }
        }

        if prune_missing {
            let mut stale: Vec<String> = Vec::new();
            {
                let mut sel = tx.prepare_cached(
                    "SELECT id FROM folders
                     WHERE source = 'fs' AND fs_rel_dir LIKE 'apple-photos://%'",
                )?;
                let mut rows = sel.query([])?;
                while let Some(r) = rows.next()? {
                    let fid: String = r.get(0)?;
                    if !active_ids.contains(&fid) {
                        stale.push(fid);
                    }
                }
            }
            if !stale.is_empty() {
                let mut sel_members = tx.prepare_cached(
                    "SELECT asset_id FROM asset_folders WHERE folder_id = ?1",
                )?;
                let mut del = tx.prepare_cached("DELETE FROM folders WHERE id = ?1 AND source = 'fs'")?;
                for fid in stale {
                    {
                        let mut rows = sel_members.query(params![&fid])?;
                        while let Some(r) = rows.next()? {
                            touched_assets.insert(r.get::<_, String>(0)?);
                        }
                    }
                    del.execute(params![&fid])?;
                    touched_folders.push(fid);
                }
            }
        }

        set_library_meta_in_tx(&tx, "updated_at_ms", &now.to_string())?;
        tx.commit()?;

        Ok(MutationReport {
            seq: 0,
            op: "apple_photos.sync_albums".into(),
            label: "同步 Apple 照片相簿".into(),
            touched_asset_ids: touched_assets.into_iter().collect(),
            touched_folder_ids: touched_folders,
            history: self.history_state()?,
        })
    }

    /// Atomically upsert a batch of Apple Photos assets (preserving all user-authored Trove metadata).
    pub fn apple_photos_sync_batch(&mut self, obj: &Map<String, Value>) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let items: Vec<ApplePhotosAssetInput> = obj
            .get("items")
            .cloned()
            .map(serde_json::from_value)
            .transpose()?
            .unwrap_or_default();

        if items.is_empty() {
            return Ok(MutationReport {
                seq: 0,
                op: "apple_photos.sync_batch".into(),
                label: "同步 Apple 照片素材".into(),
                touched_asset_ids: Vec::new(),
                touched_folder_ids: Vec::new(),
                history: self.history_state()?,
            });
        }

        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let mut touched_assets: Vec<String> = Vec::with_capacity(items.len());
        let mut touched_folders: HashSet<String> = HashSet::new();

        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        set_library_meta_in_tx(&tx, "source_provider", APPLE_PHOTOS_SOURCE_PROVIDER)?;

        // Snapshot valid `source = 'fs'` folder IDs once so FK inserts are always safe.
        let mut valid_fs_folders: HashSet<String> = HashSet::new();
        {
            let mut fstmt = tx.prepare_cached("SELECT id FROM folders WHERE source = 'fs'")?;
            let mut rows = fstmt.query([])?;
            while let Some(r) = rows.next()? {
                valid_fs_folders.insert(r.get::<_, String>(0)?);
            }
        }

        {
            let mut sel_extra = tx.prepare_cached("SELECT extra_json FROM assets WHERE id = ?1")?;
            let mut upsert_asset = tx.prepare_cached(
                "INSERT INTO assets(
                    id, root_id, rel_path, name, ext, mime,
                    width, height, size_bytes, duration_sec,
                    btime_ms, mtime_ms, file_mtime_ns,
                    star, triage, is_deleted, deleted_at_ms, is_missing,
                    url, annotation, dominant_rgb, palettes_json,
                    thumb_rel_path, thumb_max_dim, ai_privacy, extra_json,
                    domain, representation, subtype, card_grammar,
                    traits, compound_kind, compound_count, bundle_policy
                ) VALUES (
                    ?1, ?2, ?3, ?4, ?5, ?6,
                    ?7, ?8, ?9, ?10,
                    ?11, ?12, ?13,
                    0, 0, 0, NULL, 0,
                    '', '', NULL, NULL,
                    NULL, 0, 0, ?14,
                    ?15, ?16, ?17, ?18,
                    ?19, ?20, 0, 0
                )
                ON CONFLICT(id) DO UPDATE SET
                    root_id = excluded.root_id,
                    rel_path = excluded.rel_path,
                    name = excluded.name,
                    ext = excluded.ext,
                    mime = COALESCE(excluded.mime, assets.mime),
                    width = COALESCE(excluded.width, assets.width),
                    height = COALESCE(excluded.height, assets.height),
                    size_bytes = CASE WHEN excluded.size_bytes > 0 THEN excluded.size_bytes ELSE assets.size_bytes END,
                    duration_sec = COALESCE(excluded.duration_sec, assets.duration_sec),
                    btime_ms = excluded.btime_ms,
                    mtime_ms = excluded.mtime_ms,
                    file_mtime_ns = excluded.file_mtime_ns,
                    is_missing = 0,
                    dominant_rgb = CASE WHEN excluded.mtime_ms IS NOT assets.mtime_ms THEN NULL ELSE assets.dominant_rgb END,
                    palettes_json = CASE WHEN excluded.mtime_ms IS NOT assets.mtime_ms THEN NULL ELSE assets.palettes_json END,
                    extra_json = excluded.extra_json,
                    domain = excluded.domain,
                    representation = excluded.representation,
                    subtype = excluded.subtype,
                    card_grammar = excluded.card_grammar,
                    traits = excluded.traits,
                    compound_kind = excluded.compound_kind",
            )?;

            let mut upsert_exif = tx.prepare_cached(
                "INSERT INTO asset_exif(asset_id, taken_at_ms, gps_lat, gps_lon)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(asset_id) DO UPDATE SET
                    taken_at_ms = COALESCE(excluded.taken_at_ms, asset_exif.taken_at_ms),
                    gps_lat = COALESCE(excluded.gps_lat, asset_exif.gps_lat),
                    gps_lon = COALESCE(excluded.gps_lon, asset_exif.gps_lon)",
            )?;

            let mut del_fs_links = tx.prepare_cached(
                "DELETE FROM asset_folders
                 WHERE asset_id = ?1
                   AND folder_id IN (SELECT id FROM folders WHERE source = 'fs')",
            )?;

            let mut ins_link = tx.prepare_cached(
                "INSERT OR IGNORE INTO asset_folders(asset_id, folder_id, added_at_ms)
                 VALUES (?1, ?2, ?3)",
            )?;

            for item in &items {
                let id = item.id.trim();
                let local_id = item.local_id.trim();
                if id.is_empty() || local_id.is_empty() {
                    continue;
                }
                let rel_path = format!("{APPLE_PHOTOS_URI_PREFIX}{local_id}");
                let ext = trove_types::norm_ext(&item.ext);
                let ext_final = if ext.is_empty() {
                    if item.is_video { "mov".to_string() } else { "heic".to_string() }
                } else {
                    ext
                };
                let mime = item
                    .mime
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| Some(trove_types::ext_to_mime(&ext_final).to_string()));
                let btime = item.btime_ms.unwrap_or(now);
                let mtime = item.mtime_ms.unwrap_or(btime);
                let file_mtime_ns = mtime.saturating_mul(1_000_000);
                let size_bytes = item.size_bytes.unwrap_or(0).max(0);

                let (domain, repr, subtype, grammar, traits, ckind) = classify_apple_photos_item(item);

                let ap_meta = json!({
                    "localId": local_id,
                    "originalFilename": item.original_filename,
                    "uti": item.uti,
                    "mediaType": if item.is_video { "video" } else { "image" },
                    "subtypes": item.subtypes,
                    "isFavorite": item.is_favorite,
                    "isCloudOnly": item.is_cloud_only,
                    "hasAdjustments": item.has_adjustments,
                    "isLivePhoto": item.is_live_photo,
                    "isRaw": item.is_raw,
                });

                let existing_extra: Option<String> = sel_extra
                    .query_row(params![id], |r| r.get(0))
                    .optional()?
                    .flatten();
                let merged_extra = merge_apple_photos_extra_json(existing_extra.as_deref(), ap_meta);

                upsert_asset.execute(params![
                    id,
                    APPLE_PHOTOS_ROOT_ID,
                    rel_path,
                    item.name.trim(),
                    ext_final,
                    mime,
                    item.width,
                    item.height,
                    size_bytes,
                    item.duration_sec,
                    btime,
                    mtime,
                    file_mtime_ns,
                    merged_extra,
                    domain as i64,
                    repr as i64,
                    subtype as i64,
                    grammar as i64,
                    traits as i64,
                    ckind as i64,
                ])?;

                if item.taken_at_ms.is_some() || (item.gps_lat.is_some() && item.gps_lon.is_some()) {
                    upsert_exif.execute(params![
                        id,
                        item.taken_at_ms,
                        item.gps_lat,
                        item.gps_lon,
                    ])?;
                }

                if let Some(ref album_ids) = item.album_ids {
                    del_fs_links.execute(params![id])?;
                    for fid in album_ids {
                        if valid_fs_folders.contains(fid) {
                            ins_link.execute(params![id, fid, now])?;
                            touched_folders.insert(fid.clone());
                        }
                    }
                }
                touched_assets.push(id.to_string());
            }
        }

        if fts_enabled && !touched_assets.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, true, &touched_assets)?;
        }
        set_library_meta_in_tx(&tx, "updated_at_ms", &now.to_string())?;
        tx.commit()?;

        Ok(MutationReport {
            seq: 0,
            op: "apple_photos.sync_batch".into(),
            label: "同步 Apple 照片素材".into(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders.into_iter().collect(),
            history: self.history_state()?,
        })
    }

    /// Reconcile assets removed from Apple Photos (marks `is_missing = 1`, preserving user tags/notes)
    /// and persist summary sync state (including optional `changeTokenBase64` and recomputed stats)
    /// into `workflow_kv("apple_photos", "state")`.
    pub fn apple_photos_reconcile_removals(
        &mut self,
        obj: &Map<String, Value>,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let active_ids: HashSet<String> = obj
            .get("activeAssetIds")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let has_active_list = obj.get("activeAssetIds").is_some();

        let removed_ids: Vec<String> = {
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            if let Some(arr) = obj.get("removedAssetIds").and_then(|v| v.as_array()) {
                for raw in arr.iter().filter_map(|v| v.as_str().map(str::trim)) {
                    if !raw.is_empty() && seen.insert(raw.to_string()) {
                        out.push(raw.to_string());
                    }
                }
            }
            out
        };
        let has_removed_list = obj.get("removedAssetIds").is_some();

        const CORE_STAT_KEYS: [&str; 5] = [
            "totalCount",
            "localCount",
            "cloudOnlyCount",
            "localBytes",
            "cloudOnlyBytes",
        ];
        let incoming_sync_obj = obj.get("syncState").and_then(|v| v.as_object());
        let sync_state_has_all_core_stats = incoming_sync_obj
            .is_some_and(|m| CORE_STAT_KEYS.iter().all(|k| m.get(*k).is_some()));

        let recompute_stats = match obj.get("recomputeStats").and_then(|v| v.as_bool()) {
            Some(explicit) => explicit,
            None => {
                if has_removed_list {
                    !sync_state_has_all_core_stats
                } else if !has_active_list {
                    (obj.get("syncState").is_some() || obj.get("changeTokenBase64").is_some())
                        && !sync_state_has_all_core_stats
                } else {
                    false
                }
            }
        };

        let now = now_ms();
        let mut touched_assets: Vec<String> = Vec::new();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        set_library_meta_in_tx(&tx, "source_provider", APPLE_PHOTOS_SOURCE_PROVIDER)?;

        if has_active_list {
            let mut to_mark_missing: Vec<String> = Vec::new();
            {
                let mut sel = tx.prepare_cached(
                    "SELECT id FROM assets WHERE root_id = ?1 AND is_missing = 0",
                )?;
                let mut rows = sel.query(params![APPLE_PHOTOS_ROOT_ID])?;
                while let Some(r) = rows.next()? {
                    let id: String = r.get(0)?;
                    if !active_ids.contains(&id) {
                        to_mark_missing.push(id);
                    }
                }
            }
            if !to_mark_missing.is_empty() {
                let mut upd = tx.prepare_cached(
                    "UPDATE assets SET is_missing = 1, mtime_ms = ?2 WHERE id = ?1",
                )?;
                for id in to_mark_missing {
                    upd.execute(params![id, now])?;
                    touched_assets.push(id);
                }
            }
        }

        if !removed_ids.is_empty() {
            let mut upd = tx.prepare_cached(
                "UPDATE assets
                 SET is_missing = 1, mtime_ms = ?2
                 WHERE id = ?1 AND root_id = ?3 AND is_missing = 0",
            )?;
            for id in removed_ids {
                let changed = upd.execute(params![&id, now, APPLE_PHOTOS_ROOT_ID])?;
                if changed > 0 {
                    touched_assets.push(id);
                }
            }
        }

        let should_persist_state = obj.get("syncState").is_some()
            || obj.get("changeTokenBase64").is_some()
            || recompute_stats;
        if should_persist_state {
            let existing_map = kv_read(&tx, "apple_photos", "state")
                .and_then(|v| v.as_object().cloned())
                .unwrap_or_default();
            let mut merged: Map<String, Value> = if recompute_stats {
                let mut m = existing_map.clone();
                if let Some(inc) = incoming_sync_obj {
                    for (k, v) in inc {
                        m.insert(k.clone(), v.clone());
                    }
                }
                let stats = recompute_apple_photos_stats_in_tx(&tx)?;
                m.insert("totalCount".to_string(), json!(stats.total_count));
                m.insert("photoCount".to_string(), json!(stats.photo_count));
                m.insert("videoCount".to_string(), json!(stats.video_count));
                m.insert("livePhotoCount".to_string(), json!(stats.live_photo_count));
                m.insert("localCount".to_string(), json!(stats.local_count));
                m.insert("cloudOnlyCount".to_string(), json!(stats.cloud_only_count));
                m.insert("adjustedCount".to_string(), json!(stats.adjusted_count));
                m.insert("albumCount".to_string(), json!(stats.album_count));
                m.insert("localBytes".to_string(), json!(stats.local_bytes));
                m.insert("cloudOnlyBytes".to_string(), json!(stats.cloud_only_bytes));
                if !m.contains_key("lastSyncMs") {
                    m.insert("lastSyncMs".to_string(), json!(now));
                }
                m
            } else if let Some(inc) = incoming_sync_obj {
                let mut m = inc.clone();
                if !m.contains_key("changeTokenBase64") && obj.get("changeTokenBase64").is_none() {
                    if let Some(prev_tok) = existing_map.get("changeTokenBase64") {
                        if prev_tok.as_str().is_some_and(|s| !s.trim().is_empty()) {
                            m.insert("changeTokenBase64".to_string(), prev_tok.clone());
                        }
                    }
                }
                m
            } else {
                existing_map
            };

            if let Some(tok_val) = incoming_sync_obj
                .and_then(|m| m.get("changeTokenBase64"))
                .or_else(|| obj.get("changeTokenBase64"))
            {
                apply_change_token_override(&mut merged, tok_val);
            }

            kv_upsert(&tx, "apple_photos", "state", &Value::Object(merged), now)?;
        }
        set_library_meta_in_tx(&tx, "updated_at_ms", &now.to_string())?;
        tx.commit()?;

        Ok(MutationReport {
            seq: 0,
            op: "apple_photos.reconcile_removals".into(),
            label: "对账 Apple 照片变更".into(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: Vec::new(),
            history: self.history_state()?,
        })
    }

    /// Update `isCloudOnly` (and optional `sizeBytes`) on specific Apple Photos assets after hydration.
    pub fn apple_photos_set_cloud_status(
        &mut self,
        obj: &Map<String, Value>,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let updates: Vec<ApplePhotosCloudUpdateInput> = obj
            .get("items")
            .cloned()
            .map(serde_json::from_value)
            .transpose()?
            .unwrap_or_default();
        if updates.is_empty() {
            return Ok(MutationReport {
                seq: 0,
                op: "apple_photos.set_cloud_status".into(),
                label: "更新 Apple 照片云端状态".into(),
                touched_asset_ids: Vec::new(),
                touched_folder_ids: Vec::new(),
                history: self.history_state()?,
            });
        }

        let now = now_ms();
        let mut touched: Vec<String> = Vec::with_capacity(updates.len());
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        {
            let mut sel = tx.prepare_cached(
                "SELECT extra_json, size_bytes FROM assets WHERE id = ?1 AND root_id = ?2",
            )?;
            let mut upd = tx.prepare_cached(
                "UPDATE assets SET extra_json = ?2, size_bytes = ?3 WHERE id = ?1",
            )?;
            for item in &updates {
                let id = item.id.trim();
                if id.is_empty() {
                    continue;
                }
                let row_opt: Option<(Option<String>, i64)> = sel
                    .query_row(params![id, APPLE_PHOTOS_ROOT_ID], |r| Ok((r.get(0)?, r.get(1)?)))
                    .optional()?;
                let Some((extra_opt, cur_size)) = row_opt else {
                    continue;
                };
                let mut root = extra_opt
                    .as_deref()
                    .and_then(|s| serde_json::from_str::<Value>(s).ok())
                    .and_then(|v| v.as_object().cloned())
                    .unwrap_or_default();
                let mut ap = root
                    .get("applePhotos")
                    .and_then(|v| v.as_object().cloned())
                    .unwrap_or_default();
                ap.insert("isCloudOnly".to_string(), Value::Bool(item.is_cloud_only));
                root.insert("applePhotos".to_string(), Value::Object(ap));
                let next_size = item
                    .size_bytes
                    .filter(|&s| s > 0)
                    .unwrap_or(cur_size);
                upd.execute(params![id, Value::Object(root).to_string(), next_size])?;
                touched.push(id.to_string());
            }
        }
        set_library_meta_in_tx(&tx, "updated_at_ms", &now.to_string())?;
        tx.commit()?;

        Ok(MutationReport {
            seq: 0,
            op: "apple_photos.set_cloud_status".into(),
            label: "更新 Apple 照片云端状态".into(),
            touched_asset_ids: touched,
            touched_folder_ids: Vec::new(),
            history: self.history_state()?,
        })
    }

    /// Batch-persist extracted color palettes (`dominant_rgb` + `palettes_json`) for Apple Photos
    /// assets in a single `Immediate` transaction, returning `touched_asset_ids` so FFI callers
    /// immediately update in-memory `ItemRecord.{palettes, first_palette_color}` via delta sync.
    pub fn apple_photos_set_palettes(
        &mut self,
        obj: &Map<String, Value>,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let updates: Vec<ApplePhotosPaletteUpdateInput> = obj
            .get("items")
            .cloned()
            .map(serde_json::from_value)
            .transpose()?
            .unwrap_or_default();
        if updates.is_empty() {
            return Ok(MutationReport {
                seq: 0,
                op: "apple_photos.set_palettes".into(),
                label: "写入 Apple 照片色彩调色板".into(),
                touched_asset_ids: Vec::new(),
                touched_folder_ids: Vec::new(),
                history: self.history_state()?,
            });
        }

        let now = now_ms();
        let mut touched: Vec<String> = Vec::with_capacity(updates.len());
        let mut seen: HashSet<String> = HashSet::with_capacity(updates.len());
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        {
            let mut upd = tx.prepare_cached(
                "UPDATE assets
                 SET dominant_rgb = ?2, palettes_json = ?3
                 WHERE id = ?1 AND root_id = ?4",
            )?;
            for item in &updates {
                let id = item.id.trim();
                if id.is_empty() {
                    continue;
                }
                let explicit_dom = item
                    .dominant_rgb
                    .filter(|&v| (0..=0xFF_FFFF).contains(&v));

                let (dom_rgb, pal_json): (Option<i64>, Option<String>) =
                    if let Some(ref swatches) = item.palettes {
                        if !swatches.is_empty() {
                            let arr: Vec<Value> = swatches
                                .iter()
                                .take(8)
                                .map(|sw| {
                                    let ratio = if sw.ratio.is_finite() {
                                        ((sw.ratio.clamp(0.0, 100.0)) * 100.0).round() / 100.0
                                    } else {
                                        0.0
                                    };
                                    json!({
                                        "color": [sw.color[0], sw.color[1], sw.color[2]],
                                        "ratio": ratio,
                                    })
                                })
                                .collect();
                            let c0 = swatches[0].color;
                            let dom = explicit_dom.unwrap_or_else(|| {
                                ((c0[0] as i64) << 16) | ((c0[1] as i64) << 8) | (c0[2] as i64)
                            });
                            (Some(dom), Some(Value::Array(arr).to_string()))
                        } else if let Some(dom) = explicit_dom {
                            let r = ((dom >> 16) & 0xFF) as u8;
                            let g = ((dom >> 8) & 0xFF) as u8;
                            let b = (dom & 0xFF) as u8;
                            (
                                Some(dom),
                                Some(json!([{"color": [r, g, b], "ratio": 100.0}]).to_string()),
                            )
                        } else {
                            (None, None)
                        }
                    } else if let Some(raw_json) = item
                        .palettes_json
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty() && *s != "[]")
                    {
                        if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(raw_json) {
                            let derived_dom = arr.first().and_then(|e| {
                                e.get("color").and_then(trove_types::value_to_rgb).map(|c| {
                                    ((c[0] as i64) << 16) | ((c[1] as i64) << 8) | (c[2] as i64)
                                })
                            });
                            let dom = explicit_dom.or(derived_dom);
                            if dom.is_some() && !arr.is_empty() {
                                (dom, Some(Value::Array(arr).to_string()))
                            } else {
                                (None, None)
                            }
                        } else {
                            (None, None)
                        }
                    } else if let Some(dom) = explicit_dom {
                        let r = ((dom >> 16) & 0xFF) as u8;
                        let g = ((dom >> 8) & 0xFF) as u8;
                        let b = (dom & 0xFF) as u8;
                        (
                            Some(dom),
                            Some(json!([{"color": [r, g, b], "ratio": 100.0}]).to_string()),
                        )
                    } else {
                        (None, None)
                    };

                let (Some(dom), Some(pjson)) = (dom_rgb, pal_json) else {
                    continue;
                };
                let changed = upd.execute(params![id, dom, pjson, APPLE_PHOTOS_ROOT_ID])?;
                if changed > 0 && seen.insert(id.to_string()) {
                    touched.push(id.to_string());
                }
            }
        }
        if !touched.is_empty() {
            set_library_meta_in_tx(&tx, "updated_at_ms", &now.to_string())?;
        }
        tx.commit()?;

        Ok(MutationReport {
            seq: 0,
            op: "apple_photos.set_palettes".into(),
            label: "写入 Apple 照片色彩调色板".into(),
            touched_asset_ids: touched,
            touched_folder_ids: Vec::new(),
            history: self.history_state()?,
        })
    }

    /// Return total count and up to `limit` IDs of non-deleted, non-missing Apple Photos assets
    /// that have not yet had color palettes persisted (`dominant_rgb IS NULL` or empty `palettes_json`).
    pub fn apple_photos_missing_palettes_json(&self, limit: usize) -> StoreResult<Value> {
        let eff_limit = limit.clamp(1, 10_000) as i64;
        let missing_count: i64 = self.conn.query_row(
            "SELECT COUNT(*)
             FROM assets
             WHERE root_id = ?1
               AND is_deleted = 0
               AND is_missing = 0
               AND (dominant_rgb IS NULL OR palettes_json IS NULL OR palettes_json = '' OR palettes_json = '[]')",
            params![APPLE_PHOTOS_ROOT_ID],
            |r| r.get(0),
        )?;
        let mut item_ids: Vec<String> = Vec::new();
        {
            let mut stmt = self.conn.prepare_cached(
                "SELECT id
                 FROM assets
                 WHERE root_id = ?1
                   AND is_deleted = 0
                   AND is_missing = 0
                   AND (dominant_rgb IS NULL OR palettes_json IS NULL OR palettes_json = '' OR palettes_json = '[]')
                 ORDER BY btime_ms DESC, id ASC
                 LIMIT ?2",
            )?;
            let mut rows = stmt.query(params![APPLE_PHOTOS_ROOT_ID, eff_limit])?;
            while let Some(r) = rows.next()? {
                item_ids.push(r.get::<_, String>(0)?);
            }
        }
        Ok(json!({
            "missingCount": missing_count.max(0) as usize,
            "itemIds": item_ids,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{InPlaceOpenOptions, Store};
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let p = std::env::temp_dir().join(format!("trove_ap_{tag}_{}_{nanos}", std::process::id()));
        std::fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn apple_photos_sync_preserves_user_edits_virtual_folders_and_tracks_cloud_residency() {
        let base = temp_dir("sync");
        let sentinel = base.join("apple-photos-root");
        let state_dir = base.join("state");
        std::fs::create_dir_all(&sentinel).unwrap();

        let opts = InPlaceOpenOptions {
            name: Some("Apple 照片".into()),
            ignore_globs: Some(vec!["**".into()]),
            initial_scan: Some(false),
            ..Default::default()
        };
        let mut store = Store::open_inplace_in_state_dir(&sentinel, &state_dir, &opts).unwrap();

        // 1. Configure as Apple Photos virtual source
        store
            .workflow_mutate_json("apple_photos.configure", r#"{"name":"Apple 照片","versionPolicy":"edited"}"#)
            .unwrap();
        assert!(store.is_apple_photos_source());

        // 2. Sync albums + create a user virtual folder
        store
            .workflow_mutate_json(
                "apple_photos.sync_albums",
                &json!({
                    "albums": [
                        {"id": "apf_smart", "name": "系统相簿", "fsRelDir": "apple-photos://smart", "sortOrder": 0},
                        {"id": "apf_fav", "parentId": "apf_smart", "name": "个人收藏", "fsRelDir": "apple-photos://smart/favorites", "sortOrder": 1},
                        {"id": "apf_trip", "name": "京都旅行", "fsRelDir": "apple-photos://album/TRIP-1", "sortOrder": 2}
                    ]
                })
                .to_string(),
            )
            .unwrap();
        let virt_folder = "vf_picks".to_string();
        let fc: crate::FolderCreate = serde_json::from_value(json!({
            "id": virt_folder,
            "parentId": null,
            "name": "我的精选"
        }))
        .unwrap();
        store.create_folders_batch(&[fc], "新建虚拟合集").unwrap();

        // 3. Sync 2 assets (1 local edited Live Photo, 1 iCloud-only video)
        let rep = store
            .workflow_mutate_json(
                "apple_photos.sync_batch",
                &json!({
                    "items": [
                        {
                            "id": "ap_0001",
                            "localId": "UUID-LIVE-1/L0/001",
                            "name": "IMG_1001",
                            "ext": "heic",
                            "width": 4032.0,
                            "height": 3024.0,
                            "sizeBytes": 3500000,
                            "btimeMs": 1700000000000_i64,
                            "mtimeMs": 1700000001000_i64,
                            "takenAtMs": 1700000000000_i64,
                            "gpsLat": 35.0116,
                            "gpsLon": 135.7681,
                            "isFavorite": true,
                            "isCloudOnly": false,
                            "hasAdjustments": true,
                            "isLivePhoto": true,
                            "isHdr": true,
                            "originalFilename": "IMG_1001.HEIC",
                            "albumIds": ["apf_fav", "apf_trip"]
                        },
                        {
                            "id": "ap_0002",
                            "localId": "UUID-VID-2/L0/001",
                            "name": "IMG_1002",
                            "ext": "mov",
                            "width": 3840.0,
                            "height": 2160.0,
                            "sizeBytes": 85000000,
                            "durationSec": 12.5,
                            "btimeMs": 1700000002000_i64,
                            "mtimeMs": 1700000002000_i64,
                            "isCloudOnly": true,
                            "isVideo": true,
                            "albumIds": ["apf_trip"]
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(rep.touched_asset_ids.len(), 2);

        // User rates ap_0001, puts it in virtual folder, and hides ap_0002 in Trove
        store
            .update_assets_batch(
                &[
                    crate::AssetPatch {
                        asset_id: "ap_0001".into(),
                        star: Some(5),
                        annotation: Some("最喜欢的一张".into()),
                        folder_ids: Some(vec!["apf_fav".into(), "apf_trip".into(), virt_folder.clone()]),
                        tags: Some(vec!["京都".into()]),
                        ..Default::default()
                    },
                    crate::AssetPatch {
                        asset_id: "ap_0002".into(),
                        is_deleted: Some(true),
                        ..Default::default()
                    },
                ],
                "评分与隐藏",
            )
            .unwrap();

        // 4. Re-sync batch + verify user edits, virtual folder & is_deleted=1 are preserved!
        store
            .workflow_mutate_json(
                "apple_photos.sync_batch",
                &json!({
                    "items": [
                        {
                            "id": "ap_0001",
                            "localId": "UUID-LIVE-1/L0/001",
                            "name": "IMG_1001",
                            "ext": "heic",
                            "sizeBytes": 3500000,
                            "isCloudOnly": false,
                            "hasAdjustments": true,
                            "isLivePhoto": true,
                            "albumIds": ["apf_fav"]
                        },
                        {
                            "id": "ap_0002",
                            "localId": "UUID-VID-2/L0/001",
                            "name": "IMG_1002",
                            "ext": "mov",
                            "sizeBytes": 85000000,
                            "isCloudOnly": true,
                            "isVideo": true,
                            "albumIds": ["apf_trip"]
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();

        let (star, annot, is_del): (i64, String, i64) = store
            .conn()
            .query_row(
                "SELECT star, annotation, is_deleted FROM assets WHERE id = 'ap_0001'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(star, 5);
        assert_eq!(annot, "最喜欢的一张");
        assert_eq!(is_del, 0);

        // Virtual folder link preserved while fs album updated!
        let fids: Vec<String> = {
            let mut s = store
                .conn()
                .prepare("SELECT folder_id FROM asset_folders WHERE asset_id = 'ap_0001' ORDER BY folder_id")
                .unwrap();
            s.query_map([], |r| r.get(0))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        assert_eq!(fids, vec!["apf_fav".to_string(), "vf_picks".to_string()]);

        // ap_0002 stays hidden (is_deleted = 1) even after re-sync!
        let ap2_del: i64 = store
            .conn()
            .query_row("SELECT is_deleted FROM assets WHERE id = 'ap_0002'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ap2_del, 1);

        // 5. Filesystem reconcile_paths MUST be a no-op for Apple Photos source!
        let rec_rep = store
            .reconcile_paths_with_probe(&[], true, crate::basic_file_probe)
            .unwrap();
        assert_eq!(rec_rep.missing, 0);
        let ap1_missing: i64 = store
            .conn()
            .query_row("SELECT is_missing FROM assets WHERE id = 'ap_0001'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ap1_missing, 0);

        // 6. Cloud status & hydration update
        store
            .update_assets_batch(
                &[crate::AssetPatch {
                    asset_id: "ap_0002".into(),
                    is_deleted: Some(false),
                    ..Default::default()
                }],
                "还原",
            )
            .unwrap();
        let st1 = store.workflow_get_json("apple_photos_state").unwrap();
        assert_eq!(st1["evictedCount"], json!(1));
        assert_eq!(st1["localCount"], json!(1));
        assert_eq!(st1["adjustedCount"], json!(1));

        store
            .workflow_mutate_json(
                "apple_photos.set_cloud_status",
                &json!({"items": [{"id": "ap_0002", "isCloudOnly": false, "sizeBytes": 86000000}]}).to_string(),
            )
            .unwrap();
        let st2 = store.workflow_get_json("apple_photos_state").unwrap();
        assert_eq!(st2["evictedCount"], json!(0));
        assert_eq!(st2["localCount"], json!(2));

        // 7. Reconcile removals marks absent asset missing without deleting tags/notes
        store
            .workflow_mutate_json(
                "apple_photos.reconcile_removals",
                &json!({
                    "activeAssetIds": ["ap_0002"],
                    "syncState": {"totalCount": 1, "lastSyncMs": 1700000009000_i64}
                })
                .to_string(),
            )
            .unwrap();
        let ap1_missing_after: i64 = store
            .conn()
            .query_row("SELECT is_missing FROM assets WHERE id = 'ap_0001'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ap1_missing_after, 1);

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn apple_photos_incremental_sync_removed_ids_token_recompute_and_albums() {
        let base = temp_dir("inc_sync");
        let sentinel = base.join("apple-photos-root");
        let state_dir = base.join("state");
        std::fs::create_dir_all(&sentinel).unwrap();

        let opts = InPlaceOpenOptions {
            name: Some("Apple 照片".into()),
            ignore_globs: Some(vec!["**".into()]),
            initial_scan: Some(false),
            ..Default::default()
        };
        let mut store = Store::open_inplace_in_state_dir(&sentinel, &state_dir, &opts).unwrap();

        // Configure & initial full sync
        store
            .workflow_mutate_json("apple_photos.configure", r#"{"name":"Apple 照片"}"#)
            .unwrap();
        store
            .workflow_mutate_json(
                "apple_photos.sync_albums",
                &json!({
                    "albums": [
                        {"id": "apf_smart", "name": "系统相簿", "fsRelDir": "apple-photos://smart", "sortOrder": 0},
                        {"id": "apf_fav", "parentId": "apf_smart", "name": "个人收藏", "fsRelDir": "apple-photos://smart/favorites", "sortOrder": 1},
                        {"id": "apf_root", "name": "我的相簿", "fsRelDir": "apple-photos://albums", "sortOrder": 2},
                        {"id": "apf_trip", "parentId": "apf_root", "name": "京都旅行", "fsRelDir": "apple-photos://album/TRIP-1", "sortOrder": 0}
                    ]
                })
                .to_string(),
            )
            .unwrap();

        let virt_folder = "vf_keep".to_string();
        let fc: crate::FolderCreate = serde_json::from_value(json!({
            "id": virt_folder,
            "parentId": null,
            "name": "虚拟精选"
        }))
        .unwrap();
        store.create_folders_batch(&[fc], "新建虚拟合集").unwrap();

        // Also create a non-Apple-Photos virtual asset to ensure removedAssetIds never touches it
        let (virt_asset_id, _) = store
            .create_virtual_asset(
                crate::VirtualAssetCreate {
                    id: Some("va_note_1".into()),
                    name: "Note".into(),
                    payload_kind: "markdown_note".into(),
                    body_text: "hello".into(),
                    ..Default::default()
                },
                "新建笔记",
            )
            .unwrap();

        store
            .workflow_mutate_json(
                "apple_photos.sync_batch",
                &json!({
                    "items": [
                        {
                            "id": "ap_1",
                            "localId": "UUID-1/L0/001",
                            "name": "IMG_001",
                            "ext": "heic",
                            "sizeBytes": 1000,
                            "isCloudOnly": false,
                            "hasAdjustments": true,
                            "isLivePhoto": true,
                            "albumIds": ["apf_fav", "apf_trip"]
                        },
                        {
                            "id": "ap_2",
                            "localId": "UUID-2/L0/001",
                            "name": "VID_002",
                            "ext": "mov",
                            "sizeBytes": 5000,
                            "isCloudOnly": true,
                            "isVideo": true,
                            "albumIds": ["apf_trip"]
                        },
                        {
                            "id": "ap_3",
                            "localId": "UUID-3/L0/001",
                            "name": "IMG_003",
                            "ext": "jpg",
                            "sizeBytes": 2000,
                            "isCloudOnly": false,
                            "albumIds": []
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();

        // User adds star, tag, annotation, and virtual folder on ap_1 & ap_2
        store
            .update_assets_batch(
                &[
                    crate::AssetPatch {
                        asset_id: "ap_1".into(),
                        star: Some(5),
                        annotation: Some("keep-me".into()),
                        tags: Some(vec!["旅行".into()]),
                        folder_ids: Some(vec!["apf_fav".into(), "apf_trip".into(), virt_folder.clone()]),
                        ..Default::default()
                    },
                    crate::AssetPatch {
                        asset_id: "ap_2".into(),
                        star: Some(4),
                        tags: Some(vec!["视频".into()]),
                        ..Default::default()
                    },
                ],
                "用户标注",
            )
            .unwrap();

        // Full reconcile persists initial changeTokenBase64
        let full_rep = store
            .workflow_mutate_json(
                "apple_photos.reconcile_removals",
                &json!({
                    "activeAssetIds": ["ap_1", "ap_2", "ap_3"],
                    "syncState": {
                        "lastSyncMs": 1700000001000_i64,
                        "totalCount": 3,
                        "photoCount": 2,
                        "videoCount": 1,
                        "livePhotoCount": 1,
                        "localCount": 2,
                        "cloudOnlyCount": 1,
                        "adjustedCount": 1,
                        "albumCount": 1,
                        "localBytes": 3000,
                        "cloudOnlyBytes": 5000,
                        "changeTokenBase64": "TOKEN_V1=="
                    }
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(full_rep.touched_asset_ids.len(), 0);
        let st0 = store.workflow_get_json("apple_photos_state").unwrap();
        assert_eq!(st0["syncState"]["changeTokenBase64"], json!("TOKEN_V1=="));

        // Incremental step 1: add ap_4 (cloud-only photo), flip ap_2 to local + larger sizeBytes,
        // and omit `albumIds` on ap_2 so its existing fs album link is preserved!
        store
            .workflow_mutate_json(
                "apple_photos.sync_batch",
                &json!({
                    "items": [
                        {
                            "id": "ap_2",
                            "localId": "UUID-2/L0/001",
                            "name": "VID_002_EDITED",
                            "ext": "mov",
                            "sizeBytes": 6000,
                            "isCloudOnly": false,
                            "hasAdjustments": true,
                            "isVideo": true
                        },
                        {
                            "id": "ap_4",
                            "localId": "UUID-4/L0/001",
                            "name": "IMG_004",
                            "ext": "heic",
                            "sizeBytes": 4000,
                            "isCloudOnly": true,
                            "albumIds": ["apf_trip"]
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();

        // Verify ap_2 kept its `apf_trip` link when `albumIds` was omitted
        let ap2_folders: Vec<String> = {
            let mut s = store
                .conn()
                .prepare("SELECT folder_id FROM asset_folders WHERE asset_id = 'ap_2' ORDER BY folder_id")
                .unwrap();
            s.query_map([], |r| r.get(0))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        assert_eq!(ap2_folders, vec!["apf_trip".to_string()]);

        // Incremental step 2: remove ap_3 (plus duplicate, non-existent, and non-AP virtual asset)
        // with recomputeStats: true and a new changeTokenBase64
        let inc_rep = store
            .workflow_mutate_json(
                "apple_photos.reconcile_removals",
                &json!({
                    "removedAssetIds": ["ap_3", "ap_3", "non_existent", virt_asset_id],
                    "recomputeStats": true,
                    "syncState": {
                        "lastSyncMs": 1700000002000_i64,
                        "changeTokenBase64": "TOKEN_V2=="
                    }
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(inc_rep.touched_asset_ids, vec!["ap_3".to_string()]);

        // Verify ap_3 is missing, ap_1/ap_2/ap_4 untouched, virtual asset untouched, user edits preserved
        let missing_flags: Vec<(String, i64)> = {
            let mut s = store
                .conn()
                .prepare("SELECT id, is_missing FROM assets WHERE id IN ('ap_1','ap_2','ap_3','ap_4','va_note_1') ORDER BY id")
                .unwrap();
            s.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        assert_eq!(
            missing_flags,
            vec![
                ("ap_1".into(), 0),
                ("ap_2".into(), 0),
                ("ap_3".into(), 1),
                ("ap_4".into(), 0),
                ("va_note_1".into(), 0),
            ]
        );
        let (star1, annot1): (i64, String) = store
            .conn()
            .query_row("SELECT star, annotation FROM assets WHERE id = 'ap_1'", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        assert_eq!(star1, 5);
        assert_eq!(annot1, "keep-me");

        // Verify recomputed stats match ground truth:
        // Active non-deleted AP assets: ap_1 (local, 1000, live, adj), ap_2 (local, 6000, video, adj), ap_4 (cloud, 4000, photo)
        let st1 = store.workflow_get_json("apple_photos_state").unwrap();
        let ss1 = &st1["syncState"];
        assert_eq!(ss1["changeTokenBase64"], json!("TOKEN_V2=="));
        assert_eq!(ss1["lastSyncMs"], json!(1700000002000_i64));
        assert_eq!(ss1["totalCount"], json!(3));
        assert_eq!(ss1["photoCount"], json!(2));
        assert_eq!(ss1["videoCount"], json!(1));
        assert_eq!(ss1["livePhotoCount"], json!(1));
        assert_eq!(ss1["localCount"], json!(2));
        assert_eq!(ss1["cloudOnlyCount"], json!(1));
        assert_eq!(ss1["adjustedCount"], json!(2));
        assert_eq!(ss1["albumCount"], json!(1));
        assert_eq!(ss1["localBytes"], json!(7000));
        assert_eq!(ss1["cloudOnlyBytes"], json!(4000));

        // Re-removing already-missing ap_3 is a 0-count no-op and preserves changeTokenBase64 when omitted
        let noop_rep = store
            .workflow_mutate_json(
                "apple_photos.reconcile_removals",
                &json!({
                    "removedAssetIds": ["ap_3"],
                    "syncState": {
                        "lastSyncMs": 1700000003000_i64
                    }
                })
                .to_string(),
            )
            .unwrap();
        assert!(noop_rep.touched_asset_ids.is_empty());
        let st2 = store.workflow_get_json("apple_photos_state").unwrap();
        assert_eq!(st2["syncState"]["changeTokenBase64"], json!("TOKEN_V2=="));
        assert_eq!(st2["syncState"]["lastSyncMs"], json!(1700000003000_i64));
        assert_eq!(st2["syncState"]["totalCount"], json!(3));

        // Incremental album membership sync via sync_albums(memberAssetIds, pruneMissing: false):
        // Remove ap_1 from apf_trip, keep ap_2, keep ap_4 — and verify ap_1's virtual folder `vf_keep` is untouched!
        let alb_rep = store
            .workflow_mutate_json(
                "apple_photos.sync_albums",
                &json!({
                    "pruneMissing": false,
                    "albums": [
                        {
                            "id": "apf_trip",
                            "parentId": "apf_root",
                            "name": "京都旅行（已改名）",
                            "fsRelDir": "apple-photos://album/TRIP-1",
                            "sortOrder": 0,
                            "memberAssetIds": ["ap_2", "ap_4"]
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(alb_rep.touched_asset_ids, vec!["ap_1".to_string()]);
        let ap1_folders: Vec<String> = {
            let mut s = store
                .conn()
                .prepare("SELECT folder_id FROM asset_folders WHERE asset_id = 'ap_1' ORDER BY folder_id")
                .unwrap();
            s.query_map([], |r| r.get(0))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        assert_eq!(ap1_folders, vec!["apf_fav".to_string(), virt_folder.clone()]);
        // Verify parentId `apf_root` was preserved with pruneMissing: false
        let trip_parent: Option<String> = store
            .conn()
            .query_row("SELECT parent_id FROM folders WHERE id = 'apf_trip'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(trip_parent.as_deref(), Some("apf_root"));

        // Explicitly clearing changeTokenBase64 removes it
        store
            .workflow_mutate_json(
                "apple_photos.reconcile_removals",
                &json!({
                    "syncState": {
                        "changeTokenBase64": null
                    }
                })
                .to_string(),
            )
            .unwrap();
        let st3 = store.workflow_get_json("apple_photos_state").unwrap();
        assert!(st3["syncState"].get("changeTokenBase64").is_none());
        assert_eq!(st3["syncState"]["totalCount"], json!(3));

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn apple_photos_palettes_persist_missing_query_and_mtime_invalidation() {
        let base = temp_dir("palettes");
        let sentinel = base.join("apple-photos-root");
        let state_dir = base.join("state");
        std::fs::create_dir_all(&sentinel).unwrap();

        let opts = InPlaceOpenOptions {
            name: Some("Apple 照片".into()),
            ignore_globs: Some(vec!["**".into()]),
            initial_scan: Some(false),
            ..Default::default()
        };
        let mut store = Store::open_inplace_in_state_dir(&sentinel, &state_dir, &opts).unwrap();
        store
            .workflow_mutate_json("apple_photos.configure", r#"{"name":"Apple 照片"}"#)
            .unwrap();

        let mtime1: i64 = 1_700_000_010_000;
        let mtime2: i64 = 1_700_000_020_000;
        store
            .workflow_mutate_json(
                "apple_photos.sync_batch",
                &json!({
                    "items": [
                        {
                            "id": "ap_red",
                            "localId": "UUID-RED/L0/001",
                            "name": "Sunset",
                            "ext": "heic",
                            "btimeMs": mtime1,
                            "mtimeMs": mtime1
                        },
                        {
                            "id": "ap_blue",
                            "localId": "UUID-BLUE/L0/001",
                            "name": "Ocean",
                            "ext": "heic",
                            "btimeMs": mtime2,
                            "mtimeMs": mtime2
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();

        // 1. Verify file_mtime_ns is persisted as mtime_ms * 1_000_000 (non-zero!)
        let ns1: i64 = store
            .conn()
            .query_row("SELECT file_mtime_ns FROM assets WHERE id = 'ap_red'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ns1, mtime1 * 1_000_000);

        // 2. Both assets initially lack palettes; limit=1 respects limit while reporting missingCount=2
        let miss_lim = store
            .workflow_get_json("apple_photos_missing_palettes:1")
            .unwrap();
        assert_eq!(miss_lim["missingCount"], json!(2));
        assert_eq!(miss_lim["itemIds"], json!(["ap_blue"]));

        let miss_all = store
            .workflow_get_json("apple_photos_missing_palettes")
            .unwrap();
        assert_eq!(miss_all["missingCount"], json!(2));
        assert_eq!(miss_all["itemIds"], json!(["ap_blue", "ap_red"]));

        // 3. Batch-persist palettes (auto-deriving dominantRgb for ap_red and using explicit for ap_blue)
        let pal_rep = store
            .workflow_mutate_json(
                "apple_photos.set_palettes",
                &json!({
                    "items": [
                        {
                            "id": "ap_red",
                            "palettes": [
                                { "color": [235, 35, 35], "ratio": 72.5 },
                                { "color": [250, 180, 40], "ratio": 27.5 }
                            ]
                        },
                        {
                            "id": "ap_blue",
                            "dominantRgb": (25_i64 << 16) | (90_i64 << 8) | 235_i64,
                            "palettes": [
                                { "color": [25, 90, 235], "ratio": 80.0 }
                            ]
                        },
                        {
                            "id": "nonexistent_id",
                            "palettes": [
                                { "color": [0, 0, 0], "ratio": 100.0 }
                            ]
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(
            pal_rep.touched_asset_ids,
            vec!["ap_red".to_string(), "ap_blue".to_string()]
        );

        let (dom_red, json_red): (Option<i64>, Option<String>) = store
            .conn()
            .query_row(
                "SELECT dominant_rgb, palettes_json FROM assets WHERE id = 'ap_red'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(dom_red, Some((235 << 16) | (35 << 8) | 35));
        assert!(json_red.as_deref().unwrap().contains("[235,35,35]"));

        // 4. Missing palettes count shrinks to 0
        let miss_after = store
            .workflow_get_json("apple_photos_missing_palettes")
            .unwrap();
        assert_eq!(miss_after["missingCount"], json!(0));
        assert_eq!(miss_after["itemIds"], json!([]));

        // 5. Re-syncing ap_red with UNCHANGED mtimeMs preserves its palette;
        //    re-syncing ap_blue with CHANGED mtimeMs updates file_mtime_ns and resets its stale palette!
        let mtime2_edited = mtime2 + 5_000;
        store
            .workflow_mutate_json(
                "apple_photos.sync_batch",
                &json!({
                    "items": [
                        {
                            "id": "ap_red",
                            "localId": "UUID-RED/L0/001",
                            "name": "Sunset",
                            "ext": "heic",
                            "btimeMs": mtime1,
                            "mtimeMs": mtime1
                        },
                        {
                            "id": "ap_blue",
                            "localId": "UUID-BLUE/L0/001",
                            "name": "Ocean (Edited)",
                            "ext": "heic",
                            "btimeMs": mtime2,
                            "mtimeMs": mtime2_edited,
                            "hasAdjustments": true
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();

        let (red_dom_after, blue_dom_after, blue_ns_after): (Option<i64>, Option<i64>, i64) = (
            store
                .conn()
                .query_row("SELECT dominant_rgb FROM assets WHERE id = 'ap_red'", [], |r| r.get(0))
                .unwrap(),
            store
                .conn()
                .query_row("SELECT dominant_rgb FROM assets WHERE id = 'ap_blue'", [], |r| r.get(0))
                .unwrap(),
            store
                .conn()
                .query_row("SELECT file_mtime_ns FROM assets WHERE id = 'ap_blue'", [], |r| r.get(0))
                .unwrap(),
        );
        assert_eq!(red_dom_after, Some((235 << 16) | (35 << 8) | 35));
        assert_eq!(blue_dom_after, None, "edited photo must clear stale palette");
        assert_eq!(blue_ns_after, mtime2_edited * 1_000_000);

        let miss_edited = store
            .workflow_get_json("apple_photos_missing_palettes")
            .unwrap();
        assert_eq!(miss_edited["missingCount"], json!(1));
        assert_eq!(miss_edited["itemIds"], json!(["ap_blue"]));

        let _ = std::fs::remove_dir_all(&base);
    }
}
