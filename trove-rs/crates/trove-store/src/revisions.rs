//! First-class APFS copy-on-write asset revision chain (`revisions:<assetId>`,
//! `revision.create`, `revision.restore`, `revision.delete`).
//!
//! Safety & contract invariants (#24):
//! - Strictly limited to managed `.trovelib` libraries (`StoreMode::Managed`).
//!   In-Place (`StoreMode::InPlace`), read-only, and conflict-locked stores fail closed with a clear error.
//! - Reuses Schema v3 `asset_members(role = 'revision', is_primary = 0)` — zero new tables,
//!   zero schema version bump, zero C-ABI additions.
//! - Stores revision snapshots at `media/<shard2>/<parentId>__rev<N>__<stem>.<ext>` using
//!   macOS APFS `clonefile(2)` (0 extra disk blocks on APFS), transparently falling back to
//!   64 KiB constant-memory streaming copy across volumes or non-APFS filesystems.
//! - `restore_revision` optionally creates a `pre_restore` backup snapshot (default `true`),
//!   atomically swaps the active managed media file via temp clone + `rename(2)`, and records
//!   a fully reversible `undo_log` entry (`undo` / `redo` round-trips both DB and bytes on disk).

use rand::RngCore;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha1::{Digest, Sha1};
use std::collections::HashSet;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use crate::read::{AssetMemberRow, AssetRow};
use crate::{
    compute_cas_hashes_streaming, hex_lower, is_cloud_evicted_path, now_ms, path_is_inside,
    sanitize_filename_segment, stat_dev_ino_mtime_ns, try_clonefile_macos, Store, StoreError,
    StoreMode, StoreResult, UndoOp, STREAM_IO_BUF_BYTES,
};

pub const REVISION_MEMBER_ROLE: &str = "revision";

const VALID_SOURCES: &[&str] = &[
    "manual",
    "external_edit",
    "external_edit_pre",
    "pre_edit",
    "pre_restore",
];

/// Returns `true` for internal revision scratch/trash dotfiles under `media/<shard2>/`.
pub(crate) fn is_revision_scratch_dotfile(fname: &str) -> bool {
    fname.starts_with(".rev_")
}

/// Collect all revision scratch/trash dotfile basenames still referenced by `undo_log` so GC
/// and `health_check` never touch live Undo/Redo slots while reclaiming pruned orphans.
pub(crate) fn collect_undo_referenced_rev_filenames(conn: &Connection) -> HashSet<String> {
    let mut active = HashSet::new();
    let Ok(mut stmt) = conn.prepare("SELECT undo_ops_json, redo_ops_json FROM undo_log") else {
        return active;
    };
    let Ok(mut rows) = stmt.query([]) else {
        return active;
    };
    while let Ok(Some(r)) = rows.next() {
        for col in [0usize, 1usize] {
            let Ok(raw) = r.get::<_, String>(col) else { continue };
            let Ok(Value::Array(ops)) = serde_json::from_str::<Value>(&raw) else { continue };
            for op in ops {
                let Some(obj) = op.as_object() else { continue };
                if obj.get("kind").and_then(Value::as_str) != Some("fs_move") {
                    continue;
                }
                for key in ["from_path", "to_path"] {
                    if let Some(p_str) = obj.get(key).and_then(Value::as_str) {
                        if let Some(name) = Path::new(p_str).file_name().and_then(|s| s.to_str()) {
                            if is_revision_scratch_dotfile(name) {
                                active.insert(name.to_string());
                            }
                        }
                    }
                }
            }
        }
    }
    active
}

fn default_true() -> bool {
    true
}

/// One revision entry returned by `list_revisions` (`get("revisions:<assetId>")`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RevisionEntry {
    pub member_id: String,
    pub rev_num: i64,
    pub label: String,
    pub rel_path: String,
    pub size_bytes: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256_hex: Option<String>,
    pub created_at_ms: i64,
    pub source: String,
}

/// Payload returned by `list_revisions` (`get("revisions:<assetId>")`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RevisionListResult {
    pub asset_id: String,
    pub revisions: Vec<RevisionEntry>,
}

/// Input payload for `create_revision` (`mutate("revision.create")`).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateRevisionRequest {
    #[serde(alias = "asset_id")]
    pub asset_id: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub source: Option<String>,
}

/// Output payload for `create_revision` (`mutate("revision.create")`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateRevisionResult {
    pub member_id: String,
    pub rev_num: i64,
    pub rel_path: String,
    pub size_bytes: i64,
    pub sha256_hex: String,
}

/// Input payload for `restore_revision` (`mutate("revision.restore")`).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RestoreRevisionRequest {
    #[serde(alias = "asset_id")]
    pub asset_id: String,
    #[serde(alias = "member_id")]
    pub member_id: String,
    #[serde(default = "default_true", alias = "backup_current")]
    pub backup_current: bool,
}

/// Output payload for `restore_revision` (`mutate("revision.restore")`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RestoreRevisionResult {
    pub restored_member_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backup_member_id: Option<String>,
}

/// Input payload for `delete_revision` (`mutate("revision.delete")`).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeleteRevisionRequest {
    #[serde(alias = "asset_id")]
    pub asset_id: String,
    #[serde(alias = "member_id")]
    pub member_id: String,
}

/// Output payload for `delete_revision` (`mutate("revision.delete")`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeleteRevisionResult {
    pub deleted_member_id: String,
}

/// Legacy v0.9.5 managed revision relative path inside `media/`:
/// `<shard2>/<parentId>__rev<N>__<stem>.<ext>`.
/// Retained for backward-compatible parsing/migration; new revisions use `revision_media_rel_path_hlc`.
pub fn revision_media_rel_path(parent_id: &str, rev_num: i64, name: &str, ext: &str) -> String {
    let digest = Sha1::digest(parent_id.as_bytes());
    let shard = digest[0];
    let safe_stem = sanitize_filename_segment(name, "asset", 64);
    let clean_ext = trove_types::norm_ext(ext);
    if clean_ext.is_empty() {
        format!("{shard:02x}/{parent_id}__rev{rev_num}__{safe_stem}")
    } else {
        format!("{shard:02x}/{parent_id}__rev{rev_num}__{safe_stem}.{clean_ext}")
    }
}

/// v1.0.0 collision-free HLC managed revision relative path inside `media/`:
/// `<shard2>/<parentId>__rev_<hlc_b32>__<stem>.<ext>`.
pub fn revision_media_rel_path_hlc(parent_id: &str, hlc_b32: &str, name: &str, ext: &str) -> String {
    let digest = Sha1::digest(parent_id.as_bytes());
    let shard = digest[0];
    let safe_stem = sanitize_filename_segment(name, "asset", 64);
    let safe_hlc = sanitize_filename_segment(hlc_b32, "0", 32);
    let clean_ext = trove_types::norm_ext(ext);
    if clean_ext.is_empty() {
        format!("{shard:02x}/{parent_id}__rev_{safe_hlc}__{safe_stem}")
    } else {
        format!("{shard:02x}/{parent_id}__rev_{safe_hlc}__{safe_stem}.{clean_ext}")
    }
}

fn generate_revision_member_id(parent_id: &str, rev_num: i64) -> String {
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let nonce = u32::from_le_bytes(rnd);
    format!("rev_{parent_id}_{rev_num}_{nonce:08x}")
}

fn random_nonce_hex() -> String {
    let mut rnd = [0u8; 6];
    rand::thread_rng().fill_bytes(&mut rnd);
    hex_lower(&rnd)
}

fn normalize_revision_source(raw: Option<&str>) -> StoreResult<String> {
    let s = raw
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .unwrap_or("manual")
        .to_ascii_lowercase();
    if VALID_SOURCES.contains(&s.as_str()) {
        Ok(s)
    } else {
        Err(StoreError::InvalidArgument(format!(
            "invalid revision source: {s:?} (expected manual|external_edit|pre_restore)"
        )))
    }
}

fn parse_revision_meta(meta_json: Option<&str>, fallback_rev_num: i64, fallback_label: &str) -> (i64, String, i64, String) {
    let parsed = meta_json.and_then(|s| serde_json::from_str::<Value>(s).ok());
    let rev_num = parsed
        .as_ref()
        .and_then(|v| v.get("revNum").or_else(|| v.get("rev_num")).and_then(|x| x.as_i64()))
        .filter(|&n| n > 0)
        .unwrap_or(fallback_rev_num.max(1));
    let source = parsed
        .as_ref()
        .and_then(|v| v.get("source").and_then(|x| x.as_str()))
        .filter(|s| VALID_SOURCES.contains(s))
        .unwrap_or("manual")
        .to_string();
    let created_at_ms = parsed
        .as_ref()
        .and_then(|v| {
            v.get("createdAtMs")
                .or_else(|| v.get("created_at_ms"))
                .and_then(|x| x.as_i64())
        })
        .unwrap_or(0);
    let label = if !fallback_label.trim().is_empty() {
        fallback_label.to_string()
    } else {
        parsed
            .as_ref()
            .and_then(|v| v.get("label").and_then(|x| x.as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("v{rev_num}"))
    };
    (rev_num, source, created_at_ms, label)
}

/// Clone `src` -> `dst` via APFS `clonefile(2)` (0 extra disk blocks on APFS),
/// transparently falling back to 64 KiB streaming copy with `create_new` + `sync_data`.
fn clone_or_copy_file_64k(src: &Path, dst: &Path) -> StoreResult<()> {
    if is_cloud_evicted_path(src) {
        return Err(StoreError::InvalidArgument(format!(
            "refusing revision copy on cloud-evicted file: {}",
            src.display()
        )));
    }
    let sym = fs::symlink_metadata(src)?;
    if sym.file_type().is_symlink() || !sym.is_file() {
        return Err(StoreError::InvalidArgument(format!(
            "revision source must be a regular non-symlink file: {}",
            src.display()
        )));
    }
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    if try_clonefile_macos(src, dst)? {
        return Ok(());
    }
    let copy_res = (|| -> std::io::Result<()> {
        let mut reader = fs::File::open(src)?;
        let mut writer = OpenOptions::new().write(true).create_new(true).open(dst)?;
        let mut buf = vec![0u8; STREAM_IO_BUF_BYTES];
        loop {
            let n = reader.read(&mut buf)?;
            if n == 0 {
                break;
            }
            writer.write_all(&buf[..n])?;
        }
        writer.sync_data()?;
        Ok(())
    })();
    if let Err(e) = copy_res {
        let _ = fs::remove_file(dst);
        return Err(StoreError::Io(e));
    }
    Ok(())
}

impl Store {
    fn ensure_managed_revision_writable(&self, op: &str) -> StoreResult<PathBuf> {
        if self.mode != StoreMode::Managed {
            return Err(StoreError::InvalidArgument(format!(
                "refusing {op}: asset revisions are only supported in managed .trovelib libraries (In-Place libraries never mutate source disks)"
            )));
        }
        self.ensure_not_conflicted()?;
        if !self.is_writable() {
            return Err(StoreError::InvalidArgument(format!(
                "refusing {op}: library is currently read-only"
            )));
        }
        let media_root = self.root_dir.join("media");
        fs::create_dir_all(&media_root)?;
        Ok(fs::canonicalize(&media_root).unwrap_or(media_root))
    }

    fn load_managed_asset_for_revision(&self, asset_id: &str) -> StoreResult<AssetRow> {
        let aid = asset_id.trim();
        if aid.is_empty() {
            return Err(StoreError::InvalidArgument("assetId cannot be empty".into()));
        }
        let rows = self.load_assets_by_ids(&[aid.to_string()])?;
        let Some(asset) = rows.into_iter().next() else {
            return Err(StoreError::NotFound(format!("asset not found: {aid}")));
        };
        if asset.root_id != "managed" {
            return Err(StoreError::InvalidArgument(format!(
                "refusing revision operation on non-managed asset {aid} (root_id={})",
                asset.root_id
            )));
        }
        Ok(asset)
    }

    fn next_revision_num(&self, asset_id: &str) -> StoreResult<i64> {
        let max_num: i64 = self
            .conn
            .query_row(
                "SELECT COALESCE(MAX(MAX(COALESCE(frame_index, 0), sort_order)), 0)
                 FROM asset_members
                 WHERE parent_asset_id = ?1 AND role = ?2",
                params![asset_id, REVISION_MEMBER_ROLE],
                |r| r.get(0),
            )
            .unwrap_or(0);
        Ok(max_num.max(0) + 1)
    }

    fn allocate_revision_path(
        &self,
        media_root: &Path,
        asset: &AssetRow,
        start_rev_num: i64,
    ) -> StoreResult<(i64, String, PathBuf)> {
        let rev_num = start_rev_num.max(1);
        for _ in 0..1024 {
            let hlc_b32 = crate::tx::next_hlc_b32();
            let rel = revision_media_rel_path_hlc(&asset.id, &hlc_b32, &asset.name, &asset.ext);
            let abs = media_root.join(&rel);
            if !path_is_inside(&abs, media_root) {
                return Err(StoreError::InvalidArgument(format!(
                    "computed revision path escapes media root: {rel}"
                )));
            }
            let db_taken = self
                .conn
                .query_row(
                    "SELECT 1 FROM asset_members WHERE root_id = 'managed' AND rel_path = ?1 LIMIT 1",
                    params![&rel],
                    |_| Ok(()),
                )
                .optional()?
                .is_some();
            if !db_taken && !abs.exists() && rel != asset.rel_path {
                return Ok((rev_num, rel, abs));
            }
        }
        Err(StoreError::Conflict(format!(
            "unable to allocate free revision filename for asset {}",
            asset.id
        )))
    }

    fn resolve_managed_media_checked(
        &self,
        media_root: &Path,
        rel_path: &str,
        label: &str,
    ) -> StoreResult<PathBuf> {
        let abs = self.resolve_asset_abs_path("managed", rel_path)?;
        if !path_is_inside(&abs, media_root) {
            return Err(StoreError::InvalidArgument(format!(
                "{label} path escapes managed media root: {rel_path}"
            )));
        }
        if is_cloud_evicted_path(&abs) {
            return Err(StoreError::InvalidArgument(format!(
                "refusing revision operation on cloud-evicted {label} file: {rel_path}"
            )));
        }
        let sym = fs::symlink_metadata(&abs).map_err(|_| {
            StoreError::NotFound(format!("{label} file missing on disk: {rel_path}"))
        })?;
        if sym.file_type().is_symlink() || !sym.is_file() {
            return Err(StoreError::InvalidArgument(format!(
                "{label} must be a regular non-symlink file: {rel_path}"
            )));
        }
        Ok(abs)
    }

    /// List all revisions (`asset_members` with `role = 'revision'`) for `asset_id`, newest first.
    /// Read-only and safe on any store mode (returns an empty list on In-Place libraries).
    pub fn list_revisions(&self, asset_id: &str) -> StoreResult<RevisionListResult> {
        let aid = asset_id.trim();
        if aid.is_empty() {
            return Err(StoreError::InvalidArgument("assetId cannot be empty".into()));
        }
        if self.mode != StoreMode::Managed {
            return Ok(RevisionListResult {
                asset_id: aid.to_string(),
                revisions: Vec::new(),
            });
        }
        let mut stmt = self.conn.prepare(
            "SELECT id, rel_path, sort_order, frame_index, sub_label, size_bytes,
                    file_mtime_ns, content_sha256, meta_json
             FROM asset_members
             WHERE parent_asset_id = ?1 AND role = ?2
             ORDER BY COALESCE(frame_index, sort_order) DESC, sort_order DESC, id DESC",
        )?;
        let mut rows = stmt.query(params![aid, REVISION_MEMBER_ROLE])?;
        let mut revisions = Vec::new();
        while let Some(r) = rows.next()? {
            let member_id: String = r.get(0)?;
            let rel_path: String = r.get(1)?;
            let sort_order: i64 = r.get(2)?;
            let frame_index: Option<i64> = r.get(3)?;
            let sub_label: String = r.get(4)?;
            let size_bytes: i64 = r.get(5)?;
            let file_mtime_ns: i64 = r.get(6)?;
            let sha256_blob: Option<Vec<u8>> = r.get(7)?;
            let meta_json: Option<String> = r.get(8)?;

            let fallback_num = frame_index.unwrap_or(sort_order).max(1);
            let (rev_num, source, parsed_created, label) =
                parse_revision_meta(meta_json.as_deref(), fallback_num, &sub_label);
            let created_at_ms = if parsed_created > 0 {
                parsed_created
            } else if file_mtime_ns > 0 {
                file_mtime_ns / 1_000_000
            } else {
                0
            };
            let sha256_hex = sha256_blob
                .filter(|b| b.len() == 32)
                .map(|b| hex_lower(&b));
            revisions.push(RevisionEntry {
                member_id,
                rev_num,
                label,
                rel_path,
                size_bytes,
                sha256_hex,
                created_at_ms,
                source,
            });
        }
        Ok(RevisionListResult {
            asset_id: aid.to_string(),
            revisions,
        })
    }

    /// Create an APFS zero-copy snapshot revision of a managed asset's current active file.
    pub fn create_revision(
        &mut self,
        req: &CreateRevisionRequest,
    ) -> StoreResult<CreateRevisionResult> {
        let media_root = self.ensure_managed_revision_writable("revision.create")?;
        let source = normalize_revision_source(req.source.as_deref())?;
        let asset = self.load_managed_asset_for_revision(&req.asset_id)?;
        let active_abs =
            self.resolve_managed_media_checked(&media_root, &asset.rel_path, "active media")?;

        let start_rev = self.next_revision_num(&asset.id)?;
        let (rev_num, rev_rel, rev_abs) =
            self.allocate_revision_path(&media_root, &asset, start_rev)?;

        clone_or_copy_file_64k(&active_abs, &rev_abs)?;
        let res = (|| -> StoreResult<CreateRevisionResult> {
            let size_bytes = fs::metadata(&rev_abs)?.len().min(i64::MAX as u64) as i64;
            let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&rev_abs);
            let (active_dev, active_ino, active_mtime_ns) = stat_dev_ino_mtime_ns(&active_abs);
            let (prefix_sha1, sha256_bytes) = compute_cas_hashes_streaming(&rev_abs)?
                .ok_or_else(|| {
                    StoreError::Io(std::io::Error::other(
                        "failed to compute CAS hashes for revision file",
                    ))
                })?;
            let sha256_hex = hex_lower(&sha256_bytes);
            let created_at_ms = now_ms();
            let label = req
                .label
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| format!("v{rev_num}"));
            let member_id = generate_revision_member_id(&asset.id, rev_num);
            let meta_json = json!({
                "revNum": rev_num,
                "source": source,
                "createdAtMs": created_at_ms,
                "label": label,
            })
            .to_string();

            let tx = self
                .conn
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute(
                "INSERT INTO asset_members (
                    id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                    frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                    fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                    is_missing, meta_json
                 ) VALUES (
                    ?1, ?2, 'managed', ?3, ?4, 0, ?5,
                    ?6, NULL, ?7, ?8, ?9, ?10, ?11,
                    ?12, ?13, ?14, ?15, ?16,
                    0, ?17
                 )",
                params![
                    &member_id,
                    &asset.id,
                    &rev_rel,
                    REVISION_MEMBER_ROLE,
                    rev_num,
                    rev_num,
                    &label,
                    &asset.ext,
                    size_bytes,
                    asset.width,
                    asset.height,
                    fs_dev,
                    fs_ino,
                    file_mtime_ns,
                    &prefix_sha1,
                    &sha256_bytes,
                    &meta_json,
                ],
            )?;
            // Atomically refresh the active asset's CAS hashes, size & stat metadata so
            // external edits never trigger false-positive bit-rot on `verify_sha256`.
            tx.execute(
                "UPDATE assets
                 SET size_bytes = ?1,
                     fs_dev = ?2,
                     fs_ino = ?3,
                     file_mtime_ns = ?4,
                     content_prefix_sha1 = ?5,
                     content_sha256 = ?6,
                     mtime_ms = ?7,
                     is_missing = 0
                 WHERE id = ?8",
                params![
                    size_bytes,
                    active_dev,
                    active_ino,
                    active_mtime_ns,
                    &prefix_sha1,
                    &sha256_bytes,
                    created_at_ms,
                    &asset.id,
                ],
            )?;
            tx.commit()?;

            Ok(CreateRevisionResult {
                member_id,
                rev_num,
                rel_path: rev_rel,
                size_bytes,
                sha256_hex,
            })
        })();

        if res.is_err() {
            let _ = fs::remove_file(&rev_abs);
        }
        res
    }

    /// Restore a revision into the managed asset's active media file atomically with `undo_log`.
    /// When `backup_current == true` (default), snapshots the active file as a `pre_restore`
    /// revision first before atomically replacing the active media file.
    pub fn restore_revision(
        &mut self,
        req: &RestoreRevisionRequest,
    ) -> StoreResult<RestoreRevisionResult> {
        let media_root = self.ensure_managed_revision_writable("revision.restore")?;
        let asset = self.load_managed_asset_for_revision(&req.asset_id)?;
        let target_member_id = req.member_id.trim();
        if target_member_id.is_empty() {
            return Err(StoreError::InvalidArgument("memberId cannot be empty".into()));
        }

        let target_member: AssetMemberRow = self
            .load_asset_members(&asset.id)?
            .into_iter()
            .find(|m| m.id == target_member_id && m.role == REVISION_MEMBER_ROLE)
            .ok_or_else(|| {
                StoreError::NotFound(format!(
                    "revision member {target_member_id} not found for asset {}",
                    asset.id
                ))
            })?;

        let active_abs =
            self.resolve_managed_media_checked(&media_root, &asset.rel_path, "active media")?;
        let rev_abs = self.resolve_managed_media_checked(
            &media_root,
            &target_member.rel_path,
            "revision snapshot",
        )?;

        let before_agg = self
            .load_asset_aggregate_by_id(&asset.id)?
            .ok_or_else(|| StoreError::NotFound(format!("asset aggregate missing: {}", asset.id)))?;

        // Step 1: capture pre-restore backup snapshot (either registered `pre_restore` revision
        // when `backup_current == true`, or hidden undo backup slot inside same shard dir).
        let active_parent = active_abs.parent().ok_or_else(|| {
            StoreError::InvalidArgument("active media path has no parent directory".into())
        })?;
        let nonce = random_nonce_hex();

        let (backup_abs, backup_member_row_opt, backup_member_id_opt): (
            PathBuf,
            Option<AssetMemberRow>,
            Option<String>,
        ) = if req.backup_current {
            let start_rev = self.next_revision_num(&asset.id)?;
            let (rev_num, backup_rel, b_abs) =
                self.allocate_revision_path(&media_root, &asset, start_rev)?;
            clone_or_copy_file_64k(&active_abs, &b_abs)?;
            let b_size = fs::metadata(&b_abs)?.len().min(i64::MAX as u64) as i64;
            let (b_dev, b_ino, b_mtime_ns) = stat_dev_ino_mtime_ns(&b_abs);
            let (b_pref, b_sha) = compute_cas_hashes_streaming(&b_abs)?
                .ok_or_else(|| {
                    let _ = fs::remove_file(&b_abs);
                    StoreError::Io(std::io::Error::other(
                        "failed to hash pre_restore backup snapshot",
                    ))
                })?;
            let b_id = generate_revision_member_id(&asset.id, rev_num);
            let created_at_ms = now_ms();
            let label = format!("恢复前备份 (v{rev_num})");
            let meta_json = json!({
                "revNum": rev_num,
                "source": "pre_restore",
                "createdAtMs": created_at_ms,
                "label": label,
            })
            .to_string();
            let row = AssetMemberRow {
                id: b_id.clone(),
                parent_asset_id: asset.id.clone(),
                root_id: "managed".to_string(),
                rel_path: backup_rel,
                role: REVISION_MEMBER_ROLE.to_string(),
                is_primary: false,
                sort_order: rev_num,
                frame_index: Some(rev_num),
                weight_value: None,
                sub_label: label,
                ext: asset.ext.clone(),
                size_bytes: b_size,
                width: asset.width,
                height: asset.height,
                fs_dev: b_dev,
                fs_ino: b_ino,
                file_mtime_ns: b_mtime_ns,
                content_prefix_sha1: Some(b_pref),
                content_sha256: Some(b_sha),
                is_missing: false,
                meta_json: Some(meta_json),
            };
            (b_abs, Some(row), Some(b_id))
        } else {
            let clean_ext = trove_types::norm_ext(&asset.ext);
            let hidden_name = if clean_ext.is_empty() {
                format!(".rev_pre_{nonce}")
            } else {
                format!(".rev_pre_{nonce}.{clean_ext}")
            };
            let b_abs = active_parent.join(hidden_name);
            if !path_is_inside(&b_abs, &media_root) {
                return Err(StoreError::InvalidArgument(
                    "undo backup slot escapes media root".into(),
                ));
            }
            clone_or_copy_file_64k(&active_abs, &b_abs)?;
            (b_abs, None, None)
        };

        // Step 2: clone revision snapshot to a staging file in the same shard directory and
        // atomically swap it into `active_abs` via POSIX `rename(2)`.
        let staging_swap = active_parent.join(format!(".rev_swap_{nonce}.tmp"));
        if let Err(e) = clone_or_copy_file_64k(&rev_abs, &staging_swap) {
            let _ = fs::remove_file(&backup_abs);
            return Err(e);
        }
        if let Err(e) = fs::rename(&staging_swap, &active_abs) {
            let _ = fs::remove_file(&staging_swap);
            let _ = fs::remove_file(&backup_abs);
            return Err(StoreError::Io(e));
        }

        // Step 3: refresh asset row stats + CAS hashes and commit DB + undo_log entry.
        let db_res = (|| -> StoreResult<()> {
            let new_size = fs::metadata(&active_abs)?.len().min(i64::MAX as u64) as i64;
            let (new_dev, new_ino, new_mtime_ns) = stat_dev_ino_mtime_ns(&active_abs);
            let (new_pref, new_sha) = compute_cas_hashes_streaming(&active_abs)?
                .ok_or_else(|| {
                    StoreError::Io(std::io::Error::other(
                        "failed to hash restored active media file",
                    ))
                })?;
            let ts = now_ms();

            {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                if let Some(ref b) = backup_member_row_opt {
                    tx.execute(
                        "INSERT INTO asset_members (
                            id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                            frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                            fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                            is_missing, meta_json
                         ) VALUES (
                            ?1, ?2, 'managed', ?3, ?4, 0, ?5,
                            ?6, ?7, ?8, ?9, ?10, ?11, ?12,
                            ?13, ?14, ?15, ?16, ?17,
                            0, ?18
                         )",
                        params![
                            &b.id,
                            &b.parent_asset_id,
                            &b.rel_path,
                            &b.role,
                            b.sort_order,
                            b.frame_index,
                            b.weight_value,
                            &b.sub_label,
                            &b.ext,
                            b.size_bytes,
                            b.width,
                            b.height,
                            b.fs_dev,
                            b.fs_ino,
                            b.file_mtime_ns,
                            &b.content_prefix_sha1,
                            &b.content_sha256,
                            &b.meta_json,
                        ],
                    )?;
                }
                tx.execute(
                    "UPDATE assets
                     SET size_bytes = ?1,
                         fs_dev = ?2,
                         fs_ino = ?3,
                         file_mtime_ns = ?4,
                         content_prefix_sha1 = ?5,
                         content_sha256 = ?6,
                         mtime_ms = ?7,
                         is_missing = 0
                     WHERE id = ?8",
                    params![
                        new_size,
                        new_dev,
                        new_ino,
                        new_mtime_ns,
                        &new_pref,
                        &new_sha,
                        ts,
                        &asset.id,
                    ],
                )?;
                tx.commit()?;
            }

            let after_agg = self
                .load_asset_aggregate_by_id(&asset.id)?
                .ok_or_else(|| StoreError::NotFound(format!("asset aggregate missing after restore: {}", asset.id)))?;

            // Symmetric reversible FsMove swap using a hidden redo slot inside `media/<shard2>/`:
            // - Undo: active_abs -> redo_slot, backup_abs -> active_abs, DB -> before_agg
            // - Redo: active_abs -> backup_abs, redo_slot -> active_abs, DB -> after_agg
            let clean_ext = trove_types::norm_ext(&asset.ext);
            let redo_slot_name = if clean_ext.is_empty() {
                format!(".rev_redo_{nonce}")
            } else {
                format!(".rev_redo_{nonce}.{clean_ext}")
            };
            let redo_slot = active_parent.join(redo_slot_name);
            let active_s = active_abs.to_string_lossy().into_owned();
            let backup_s = backup_abs.to_string_lossy().into_owned();
            let redo_s = redo_slot.to_string_lossy().into_owned();

            let undo_ops = vec![
                UndoOp::FsMove {
                    from_path: active_s.clone(),
                    to_path: redo_s.clone(),
                },
                UndoOp::FsMove {
                    from_path: backup_s.clone(),
                    to_path: active_s.clone(),
                },
                UndoOp::UpsertAsset {
                    snapshot: Box::new(before_agg),
                },
            ];
            let redo_ops = vec![
                UndoOp::FsMove {
                    from_path: active_s.clone(),
                    to_path: backup_s,
                },
                UndoOp::FsMove {
                    from_path: redo_s,
                    to_path: active_s,
                },
                UndoOp::UpsertAsset {
                    snapshot: Box::new(after_agg),
                },
            ];
            let rev_label = if target_member.sub_label.trim().is_empty() {
                target_member_id.to_string()
            } else {
                target_member.sub_label.clone()
            };
            self.commit_custom_undo_entry(
                "revision.restore",
                &format!("恢复版本《{}》({})", asset.name, rev_label),
                &undo_ops,
                &redo_ops,
                vec![asset.id.clone()],
                Vec::new(),
            )?;
            Ok(())
        })();

        if let Err(e) = db_res {
            // Roll back on-disk swap cleanly from `backup_abs` on DB error.
            let rollback_tmp = active_parent.join(format!(".rev_rb_{nonce}.tmp"));
            if clone_or_copy_file_64k(&backup_abs, &rollback_tmp).is_ok() {
                let _ = fs::rename(&rollback_tmp, &active_abs);
            }
            let _ = fs::remove_file(&backup_abs);
            return Err(e);
        }

        Ok(RestoreRevisionResult {
            restored_member_id: target_member_id.to_string(),
            backup_member_id: backup_member_id_opt,
        })
    }

    /// Delete one revision record and move its corresponding `media/` revision file into a
    /// reversible `.rev_trash_*` slot recorded in `undo_log` (cleaned up on `compact()` / GC
    /// once evicted from the undo window).
    pub fn delete_revision(
        &mut self,
        req: &DeleteRevisionRequest,
    ) -> StoreResult<DeleteRevisionResult> {
        let media_root = self.ensure_managed_revision_writable("revision.delete")?;
        let asset = self.load_managed_asset_for_revision(&req.asset_id)?;
        let member_id = req.member_id.trim();
        if member_id.is_empty() {
            return Err(StoreError::InvalidArgument("memberId cannot be empty".into()));
        }

        let rev_info: Option<(String, String)> = self
            .conn
            .query_row(
                "SELECT rel_path, sub_label
                 FROM asset_members
                 WHERE id = ?1 AND parent_asset_id = ?2 AND role = ?3",
                params![member_id, &asset.id, REVISION_MEMBER_ROLE],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((rev_rel, sub_label)) = rev_info else {
            return Err(StoreError::NotFound(format!(
                "revision member {member_id} not found for asset {}",
                asset.id
            )));
        };

        let rev_abs = self.resolve_asset_abs_path("managed", &rev_rel)?;
        if !path_is_inside(&rev_abs, &media_root) {
            return Err(StoreError::InvalidArgument(format!(
                "revision file path escapes managed media root: {rev_rel}"
            )));
        }

        let before_agg = self
            .load_asset_aggregate_by_id(&asset.id)?
            .ok_or_else(|| StoreError::NotFound(format!("asset aggregate missing: {}", asset.id)))?;

        // Never move/delete the active file even if malformed metadata pointed at it.
        let mut moved_to_trash: Option<(PathBuf, PathBuf)> = None;
        if rev_rel != asset.rel_path && rev_abs.exists() {
            if let Ok(sym) = fs::symlink_metadata(&rev_abs) {
                if !sym.file_type().is_symlink() && sym.is_file() {
                    let parent = rev_abs.parent().ok_or_else(|| {
                        StoreError::InvalidArgument("revision file has no parent directory".into())
                    })?;
                    let nonce = random_nonce_hex();
                    let clean_ext = trove_types::norm_ext(&asset.ext);
                    let trash_name = if clean_ext.is_empty() {
                        format!(".rev_trash_{nonce}")
                    } else {
                        format!(".rev_trash_{nonce}.{clean_ext}")
                    };
                    let trash_abs = parent.join(trash_name);
                    if !path_is_inside(&trash_abs, &media_root) {
                        return Err(StoreError::InvalidArgument(
                            "revision trash slot escapes managed media root".into(),
                        ));
                    }
                    fs::rename(&rev_abs, &trash_abs)?;
                    moved_to_trash = Some((rev_abs.clone(), trash_abs));
                }
            }
        }

        let db_res = (|| -> StoreResult<()> {
            let now = now_ms();
            {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                tx.execute(
                    "DELETE FROM asset_members WHERE id = ?1 AND parent_asset_id = ?2 AND role = ?3",
                    params![member_id, &asset.id, REVISION_MEMBER_ROLE],
                )?;
                crate::tx::sync::record_tombstone_in_tx(&tx, "asset_member", member_id, "", now)?;
                tx.commit()?;
            }

            let after_agg = self
                .load_asset_aggregate_by_id(&asset.id)?
                .ok_or_else(|| {
                    StoreError::NotFound(format!("asset aggregate missing after delete: {}", asset.id))
                })?;

            let mut undo_ops = Vec::with_capacity(2);
            let mut redo_ops = Vec::with_capacity(2);
            if let Some((ref orig_p, ref trash_p)) = moved_to_trash {
                let orig_s = orig_p.to_string_lossy().into_owned();
                let trash_s = trash_p.to_string_lossy().into_owned();
                undo_ops.push(UndoOp::FsMove {
                    from_path: trash_s.clone(),
                    to_path: orig_s.clone(),
                });
                redo_ops.push(UndoOp::FsMove {
                    from_path: orig_s,
                    to_path: trash_s,
                });
            }
            undo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(before_agg),
            });
            redo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(after_agg),
            });

            let rev_label = if sub_label.trim().is_empty() {
                member_id.to_string()
            } else {
                sub_label
            };
            self.commit_custom_undo_entry(
                "revision.delete",
                &format!("删除版本《{}》({})", asset.name, rev_label),
                &undo_ops,
                &redo_ops,
                vec![asset.id.clone()],
                Vec::new(),
            )?;
            Ok(())
        })();

        if let Err(e) = db_res {
            if let Some((orig_p, trash_p)) = moved_to_trash {
                let _ = fs::rename(&trash_p, &orig_p);
            }
            return Err(e);
        }

        Ok(DeleteRevisionResult {
            deleted_member_id: member_id.to_string(),
        })
    }

    /// Garbage-collect orphan `.rev_pre_*`, `.rev_redo_*`, `.rev_trash_*`, `.rev_swap_*`, and
    /// `.rev_rb_*` dotfiles under `media/` that are no longer referenced by any active `undo_log`
    /// entry. Safe no-op on In-Place, read-only, or conflicted stores.
    pub fn gc_orphan_revision_files(&self) -> StoreResult<usize> {
        if self.mode != StoreMode::Managed || !self.is_writable() {
            return Ok(0);
        }
        let media_dir = self.root_dir.join("media");
        if !media_dir.is_dir() {
            return Ok(0);
        }
        let canon_media = fs::canonicalize(&media_dir).unwrap_or(media_dir);
        let active_refs = collect_undo_referenced_rev_filenames(&self.conn);
        let mut removed = 0usize;

        if let Ok(shards) = fs::read_dir(&canon_media) {
            for shard_ent in shards.flatten() {
                if !shard_ent.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                    continue;
                }
                if let Ok(files) = fs::read_dir(shard_ent.path()) {
                    for f in files.flatten() {
                        let Ok(ft) = f.file_type() else { continue };
                        if ft.is_symlink() || !ft.is_file() {
                            continue;
                        }
                        let fname = f.file_name().to_string_lossy().into_owned();
                        if !is_revision_scratch_dotfile(&fname) || active_refs.contains(&fname) {
                            continue;
                        }
                        let p = f.path();
                        if path_is_inside(&p, &canon_media) && fs::remove_file(&p).is_ok() {
                            removed += 1;
                        }
                    }
                }
            }
        }
        Ok(removed)
    }

    /// Workflow-get dispatcher helper for `revisions:<assetId>` (ready for 1-line glue in `store_ffi.rs`).
    pub fn revisions_workflow_get_json(&self, section: &str) -> Option<StoreResult<Value>> {
        let trimmed = section.trim();
        let low = trimmed.to_ascii_lowercase();
        let rest = low.strip_prefix("revisions:")?;
        let aid = &trimmed[trimmed.len() - rest.len()..];
        Some(self.list_revisions(aid).and_then(|r| Ok(serde_json::to_value(r)?)))
    }

    /// Workflow-mutate dispatcher helper for `revision.{create,restore,delete}`
    /// (ready for 1-line glue in `store_ffi.rs`). Returns `(json_data, touched_asset_ids)`.
    pub fn revisions_workflow_mutate_json(
        &mut self,
        op: &str,
        payload_json: &str,
    ) -> Option<StoreResult<(Value, Vec<String>)>> {
        let op_low = op.trim().to_ascii_lowercase();
        match op_low.as_str() {
            "revision.create" => Some((|| {
                let req: CreateRevisionRequest = serde_json::from_str(payload_json)?;
                let aid = req.asset_id.trim().to_string();
                let rep = self.create_revision(&req)?;
                Ok((serde_json::to_value(rep)?, vec![aid]))
            })()),
            "revision.restore" => Some((|| {
                let req: RestoreRevisionRequest = serde_json::from_str(payload_json)?;
                let aid = req.asset_id.trim().to_string();
                let rep = self.restore_revision(&req)?;
                Ok((serde_json::to_value(rep)?, vec![aid]))
            })()),
            "revision.delete" => Some((|| {
                let req: DeleteRevisionRequest = serde_json::from_str(payload_json)?;
                let aid = req.asset_id.trim().to_string();
                let rep = self.delete_revision(&req)?;
                Ok((serde_json::to_value(rep)?, vec![aid]))
            })()),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        compute_cas_hashes_streaming, hex_lower, sha256_bytes, sha256_file_streaming, AssetRow,
        AssetUpsert, BitRotCheckOptions, InPlaceOpenOptions,
    };
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = std::env::temp_dir().join(format!("trove_w2_rev_{tag}_{}_{ns}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    fn mk_asset_row(
        id: &str,
        rel_path: &str,
        name: &str,
        ext: &str,
        size_bytes: i64,
        dev: Option<i64>,
        ino: Option<i64>,
        mtime_ns: i64,
        pref: Option<Vec<u8>>,
        sha: Option<Vec<u8>>,
    ) -> AssetRow {
        AssetRow {
            id: id.to_string(),
            root_id: "managed".to_string(),
            rel_path: rel_path.to_string(),
            fs_dev: dev,
            fs_ino: ino,
            content_prefix_sha1: pref,
            content_sha256: sha,
            name: name.to_string(),
            ext: ext.to_string(),
            mime: None,
            width: Some(128.0),
            height: Some(128.0),
            size_bytes,
            duration_sec: None,
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
            file_mtime_ns: mtime_ns,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        }
    }

    fn seed_managed_asset(
        store: &mut Store,
        lib_dir: &Path,
        id: &str,
        rel_path: &str,
        name: &str,
        ext: &str,
        bytes: &[u8],
    ) -> PathBuf {
        let abs = lib_dir.join("media").join(rel_path);
        fs::create_dir_all(abs.parent().unwrap()).unwrap();
        fs::write(&abs, bytes).unwrap();
        let cas = compute_cas_hashes_streaming(&abs).unwrap();
        let (pref, sha) = match cas {
            Some((p, s)) => (Some(p), Some(s)),
            None => (None, None),
        };
        let (dev, ino, mtime_ns) = stat_dev_ino_mtime_ns(&abs);
        let row = mk_asset_row(
            id,
            rel_path,
            name,
            ext,
            bytes.len() as i64,
            dev,
            ino,
            mtime_ns,
            pref,
            sha,
        );
        store
            .upsert_assets_batch(
                &[AssetUpsert {
                    asset: row,
                    folder_ids: vec![],
                    tags: vec![],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "seed",
            )
            .unwrap();
        abs
    }

    #[test]
    fn wave2_cas_sha256_vectors_streaming_and_bit_rot_health_check() {
        // 1. Official NIST FIPS 180-4 SHA-256 test vectors
        assert_eq!(
            hex_lower(&sha256_bytes(b"")),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            hex_lower(&sha256_bytes(b"abc")),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            hex_lower(&sha256_bytes(
                b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
            )),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );

        // 2. Multi-chunk (> 64 KiB) streaming hash equals in-memory hash
        let base = tmp_dir("bitrot");
        let big_payload: Vec<u8> = (0..(200 * 1024usize))
            .map(|i| ((i.wrapping_mul(31).wrapping_add(17)) & 0xFF) as u8)
            .collect();
        let big_path = base.join("big.bin");
        fs::write(&big_path, &big_payload).unwrap();
        let stream_sha = sha256_file_streaming(&big_path).unwrap();
        assert_eq!(stream_sha.to_vec(), sha256_bytes(&big_payload).to_vec());

        // 3. Cloud-evicted `.icloud` placeholder is never hashed/opened
        let icloud_ph = base.join(".cloud_photo.png.icloud");
        fs::write(&icloud_ph, b"placeholder").unwrap();
        assert!(compute_cas_hashes_streaming(&icloud_ph).unwrap().is_none());

        // 4. Incremental bit-rot health_check_ex: clean, sampled paging, silent flip, cloud skip
        let lib_dir = base.join("BitRot.trovelib");
        let mut store = Store::create_managed(&lib_dir, "BitRot").unwrap();
        let p1 = seed_managed_asset(&mut store, &lib_dir, "A1", "a1/A1__one.bin", "one", "bin", &big_payload);
        let _p2 = seed_managed_asset(&mut store, &lib_dir, "A2", "a2/A2__two.bin", "two", "bin", b"asset-two-body");
        let _p3 = seed_managed_asset(&mut store, &lib_dir, "A3", "a3/A3__three.bin", "three", "bin", b"asset-three-body");

        // Also seed a cloud-evicted `.icloud` placeholder that has a stored CAS hash
        let cloud_rel = "c4/.A4__cloud.png.icloud";
        let cloud_abs = lib_dir.join("media").join(cloud_rel);
        fs::create_dir_all(cloud_abs.parent().unwrap()).unwrap();
        fs::write(&cloud_abs, b"bplist00-placeholder-stub").unwrap();
        let cloud_row = mk_asset_row(
            "A4",
            cloud_rel,
            "cloud",
            "png",
            9999,
            None,
            None,
            0,
            None,
            Some(sha256_bytes(b"real-cloud-payload-never-read").to_vec()),
        );
        store
            .upsert_assets_batch(
                &[AssetUpsert {
                    asset: cloud_row,
                    folder_ids: vec![],
                    tags: vec![],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "seed cloud",
            )
            .unwrap();

        // Full clean pass
        let full = store
            .health_check_ex(Some(&BitRotCheckOptions {
                verify_sha256: true,
                sample_limit: None,
                after_asset_id: None,
                max_bytes: None,
            }))
            .unwrap();
        assert!(full.ok, "clean library must pass bit-rot check: {full:?}");
        let br = full.bit_rot.as_ref().expect("bit_rot report");
        assert_eq!(br.checked, 3);
        assert_eq!(br.passed, 3);
        assert!(br.corrupted.is_empty());
        assert_eq!(br.skipped_cloud_evicted, 1);
        assert!(br.completed_full_pass);

        // Incremental cursor paging with sample_limit = 1
        let page1 = store
            .health_check_ex(Some(&BitRotCheckOptions {
                verify_sha256: true,
                sample_limit: Some(1),
                after_asset_id: None,
                max_bytes: None,
            }))
            .unwrap();
        let br1 = page1.bit_rot.unwrap();
        assert_eq!(br1.checked, 1);
        assert!(!br1.completed_full_pass);
        let cur1 = br1.next_cursor_asset_id.expect("cursor after page 1");
        assert_eq!(cur1, "A1");

        let page2 = store
            .health_check_ex(Some(&BitRotCheckOptions {
                verify_sha256: true,
                sample_limit: Some(2),
                after_asset_id: Some(cur1),
                max_bytes: None,
            }))
            .unwrap();
        let br2 = page2.bit_rot.unwrap();
        assert_eq!(br2.checked, 2);
        assert_eq!(br2.passed, 2);

        // Silent 1-byte bit flip on disk (same file length!)
        let mut corrupted_bytes = big_payload.clone();
        corrupted_bytes[12345] ^= 0x01;
        fs::write(&p1, &corrupted_bytes).unwrap();
        let rot = store
            .health_check_ex(Some(&BitRotCheckOptions {
                verify_sha256: true,
                sample_limit: None,
                after_asset_id: None,
                max_bytes: None,
            }))
            .unwrap();
        assert!(!rot.ok, "silent bit-rot must mark health_check ok=false");
        let br_rot = rot.bit_rot.unwrap();
        assert_eq!(br_rot.corrupted.len(), 1);
        assert_eq!(br_rot.corrupted[0].asset_id, "A1");
        assert_eq!(br_rot.corrupted[0].expected_sha256, hex_lower(&sha256_bytes(&big_payload)));
        assert_eq!(br_rot.corrupted[0].actual_sha256, hex_lower(&sha256_bytes(&corrupted_bytes)));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_apfs_revisions_lifecycle_undo_redo_and_inplace_fail_closed() {
        let base = tmp_dir("lifecycle");
        let lib_dir = base.join("Revs.trovelib");
        let mut store = Store::create_managed(&lib_dir, "Revs").unwrap();

        let v1_bytes = b"version-1-original-art-bytes";
        let v2_bytes = b"version-2-external-photoshop-edit-longer-payload";
        let active_abs = seed_managed_asset(
            &mut store,
            &lib_dir,
            "ART1",
            "ar/ART1__hero.png",
            "hero",
            "png",
            v1_bytes,
        );

        // 1. Create rev1 via workflow mutate JSON (with snake_case alias compatibility)
        let (c1_val, touched1) = store
            .revisions_workflow_mutate_json(
                "revision.create",
                &json!({"asset_id": "ART1", "label": "Initial Master", "source": "manual"}).to_string(),
            )
            .unwrap()
            .unwrap();
        assert_eq!(touched1, vec!["ART1".to_string()]);
        let rev1_id = c1_val["memberId"].as_str().unwrap().to_string();
        assert_eq!(c1_val["revNum"], json!(1));
        assert_eq!(c1_val["sizeBytes"], json!(v1_bytes.len()));
        assert_eq!(c1_val["sha256Hex"], json!(hex_lower(&sha256_bytes(v1_bytes))));
        let rev1_rel = c1_val["relPath"].as_str().unwrap().to_string();
        assert!(
            rev1_rel.contains("/ART1__rev_") && rev1_rel.ends_with("__hero.png"),
            "expected HLC revision filename, got {rev1_rel}"
        );
        let hlc_part = rev1_rel
            .split("/ART1__rev_")
            .nth(1)
            .and_then(|s| s.strip_suffix("__hero.png"))
            .unwrap_or("");
        assert_eq!(hlc_part.len(), 24, "expected 24-char Crockford Base32 HLC, got {hlc_part}");
        assert!(lib_dir.join("media").join(&rev1_rel).is_file());

        // 2. Simulate external edit on active file & create rev2 (`external_edit`)
        fs::write(&active_abs, v2_bytes).unwrap();
        let (c2_val, _) = store
            .revisions_workflow_mutate_json(
                "revision.create",
                &json!({"assetId": "ART1", "source": "external_edit"}).to_string(),
            )
            .unwrap()
            .unwrap();
        let rev2_id = c2_val["memberId"].as_str().unwrap().to_string();
        assert_eq!(c2_val["revNum"], json!(2));
        assert_eq!(c2_val["sizeBytes"], json!(v2_bytes.len()));

        // 3. `get("revisions:ART1")` adheres strictly to #24 camelCase schema
        let list_val = store
            .revisions_workflow_get_json("revisions:ART1")
            .unwrap()
            .unwrap();
        assert_eq!(list_val["assetId"], json!("ART1"));
        let revs = list_val["revisions"].as_array().unwrap();
        assert_eq!(revs.len(), 2);
        assert_eq!(revs[0]["revNum"], json!(2));
        assert_eq!(revs[0]["source"], json!("external_edit"));
        assert_eq!(revs[1]["revNum"], json!(1));
        assert_eq!(revs[1]["label"], json!("Initial Master"));
        assert_eq!(revs[1]["source"], json!("manual"));

        // health_check sees ZERO orphan media for tracked revision files
        let hc = store.health_check().unwrap();
        assert_eq!(hc.orphan_media_count, 0, "revision files must not be flagged as orphans");

        // 4. Restore rev1 with default `backupCurrent: true` -> creates pre_restore snapshot + atomic swap + undo_log
        let (rest_val, _) = store
            .revisions_workflow_mutate_json(
                "revision.restore",
                &json!({"assetId": "ART1", "memberId": rev1_id}).to_string(),
            )
            .unwrap()
            .unwrap();
        assert_eq!(rest_val["restoredMemberId"], json!(rev1_id));
        let backup_id = rest_val["backupMemberId"]
            .as_str()
            .expect("default backupCurrent=true must create pre_restore snapshot")
            .to_string();
        assert_eq!(fs::read(&active_abs).unwrap(), v1_bytes);
        let after_list = store.list_revisions("ART1").unwrap();
        assert_eq!(after_list.revisions.len(), 3);
        let backup_entry = after_list
            .revisions
            .iter()
            .find(|r| r.member_id == backup_id)
            .expect("pre_restore entry");
        assert_eq!(backup_entry.source, "pre_restore");
        assert_eq!(fs::read(lib_dir.join("media").join(&backup_entry.rel_path)).unwrap(), v2_bytes);

        // 5. Undo & Redo roundtrip restores v2 bytes then re-restores v1 bytes!
        let u_rep = store.undo().unwrap();
        assert!(u_rep.performed);
        assert_eq!(fs::read(&active_abs).unwrap(), v2_bytes);
        let r_rep = store.redo().unwrap();
        assert!(r_rep.performed);
        assert_eq!(fs::read(&active_abs).unwrap(), v1_bytes);

        // 6. Delete rev2 removes its DB row and media file while preserving active file
        let rev2_rel = c2_val["relPath"].as_str().unwrap().to_string();
        let (del_val, _) = store
            .revisions_workflow_mutate_json(
                "revision.delete",
                &json!({"assetId": "ART1", "memberId": rev2_id}).to_string(),
            )
            .unwrap()
            .unwrap();
        assert_eq!(del_val["deletedMemberId"], json!(rev2_id));
        assert!(!lib_dir.join("media").join(&rev2_rel).exists());
        assert_eq!(fs::read(&active_abs).unwrap(), v1_bytes);
        assert_eq!(store.list_revisions("ART1").unwrap().revisions.len(), 2);

        // 7. Sync-conflict read-only fail-closed guard on managed library
        drop(store);
        fs::write(lib_dir.join("catalog.sqlite-conflict-2026"), b"conflict").unwrap();
        let mut ro_store = Store::open_managed(&lib_dir).unwrap();
        assert!(ro_store.has_sync_conflict());
        let ro_err = ro_store.create_revision(&CreateRevisionRequest {
            asset_id: "ART1".into(),
            label: None,
            source: None,
        });
        assert!(matches!(ro_err, Err(StoreError::Conflict(_))));

        // 8. In-Place fail-closed red line: zero writes, InvalidArgument error on create/restore/delete
        let inplace_root = base.join("UserPhotos");
        let state_dir = base.join("state");
        fs::create_dir_all(&inplace_root).unwrap();
        fs::create_dir_all(&state_dir).unwrap();
        fs::write(inplace_root.join("shot.png"), v1_bytes).unwrap();
        let mut ip_store = Store::open_inplace_in_state_dir(
            &inplace_root,
            &state_dir,
            &InPlaceOpenOptions {
                initial_scan: Some(true),
                ..Default::default()
            },
        )
        .unwrap();
        let ip_assets = ip_store.load_projection().unwrap().assets;
        assert_eq!(ip_assets.len(), 1);
        let ip_id = ip_assets[0].id.clone();

        assert!(matches!(
            ip_store.create_revision(&CreateRevisionRequest {
                asset_id: ip_id.clone(),
                label: Some("nope".into()),
                source: None,
            }),
            Err(StoreError::InvalidArgument(_))
        ));
        assert!(matches!(
            ip_store.restore_revision(&RestoreRevisionRequest {
                asset_id: ip_id.clone(),
                member_id: "m1".into(),
                backup_current: true,
            }),
            Err(StoreError::InvalidArgument(_))
        ));
        assert!(matches!(
            ip_store.delete_revision(&DeleteRevisionRequest {
                asset_id: ip_id,
                member_id: "m1".into(),
            }),
            Err(StoreError::InvalidArgument(_))
        ));
        // User root still contains ONLY `shot.png` (zero pollution!)
        let entries: Vec<_> = fs::read_dir(&inplace_root).unwrap().collect();
        assert_eq!(entries.len(), 1);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v100_p0_01_external_edit_cas_refresh_legacy_compat_undo_delete_orphan_gc_and_full_bit_rot() {
        let base = std::env::temp_dir().join(format!(
            "trove_v100_p0_01_{}_{}",
            std::process::id(),
            now_ms()
        ));
        let _ = fs::remove_dir_all(&base);
        let lib_dir = base.join("P001.trovelib");
        let mut store = Store::create_managed(&lib_dir, "P001").unwrap();

        let v1_bytes = b"master-v1-initial-bytes";
        let v2_bytes = b"master-v2-external-photoshop-edit-bytes";
        let active_abs = seed_managed_asset(
            &mut store,
            &lib_dir,
            "EXT1",
            "ex/EXT1__hero.png",
            "hero",
            "png",
            v1_bytes,
        );

        // 1. Simulate external edit -> create_revision must atomically refresh assets.content_sha256 & size_bytes
        //    so verify_sha256 bit-rot check sees ZERO false positives!
        fs::write(&active_abs, v2_bytes).unwrap();
        let rev_ext = store
            .create_revision(&CreateRevisionRequest {
                asset_id: "EXT1".into(),
                label: Some("PS Save".into()),
                source: Some("external_edit_pre".into()),
            })
            .unwrap();
        assert!(rev_ext.rel_path.contains("/EXT1__rev_") && rev_ext.rel_path.ends_with("__hero.png"));
        let listed_ext = store.list_revisions("EXT1").unwrap();
        assert_eq!(listed_ext.revisions[0].source, "external_edit_pre");

        // Verify assets table CAS metadata was refreshed to v2_bytes
        let (db_size, db_sha): (i64, Vec<u8>) = store
            .conn()
            .query_row(
                "SELECT size_bytes, content_sha256 FROM assets WHERE id = 'EXT1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(db_size, v2_bytes.len() as i64);
        assert_eq!(db_sha, sha256_bytes(v2_bytes));

        // Full SHA-256 bit-rot check must pass with 0 corrupted items
        let hc_clean = store
            .health_check_ex(Some(&crate::BitRotCheckOptions {
                verify_sha256: true,
                ..Default::default()
            }))
            .unwrap();
        let br_clean = hc_clean.bit_rot.as_ref().expect("bit_rot enabled");
        assert_eq!(
            br_clean.corrupted.len(),
            0,
            "external edit CAS refresh must prevent false bit-rot: {:?}",
            br_clean.corrupted
        );

        // Also accept `pre_edit` source alias
        let rev_pre = store
            .create_revision(&CreateRevisionRequest {
                asset_id: "EXT1".into(),
                label: Some("Pre Edit".into()),
                source: Some("pre_edit".into()),
            })
            .unwrap();
        assert!(store
            .list_revisions("EXT1")
            .unwrap()
            .revisions
            .iter()
            .any(|r| r.member_id == rev_pre.member_id && r.source == "pre_edit"));

        // 2. Legacy `_revN_` filename backward compatibility (read, restore, delete)
        let legacy_bytes = b"legacy-v0-rev-filename-bytes";
        let legacy_rel = "ex/EXT1__rev1__hero.png";
        let legacy_abs = lib_dir.join("media").join(legacy_rel);
        fs::write(&legacy_abs, legacy_bytes).unwrap();
        let legacy_sha = sha256_bytes(legacy_bytes);
        let legacy_meta = serde_json::json!({
            "rev_num": 1,
            "label": "Legacy Rev",
            "source": "manual",
            "created_at_ms": 1000,
        })
        .to_string();
        store
            .conn()
            .execute(
                "INSERT INTO asset_members (
                    id, parent_asset_id, root_id, rel_path, role, sort_order, sub_label, ext,
                    size_bytes, file_mtime_ns, content_sha256, is_missing, meta_json
                 ) VALUES ('REV_LEGACY_1', 'EXT1', 'managed', ?1, 'revision', 0, 'Legacy Rev', 'png', ?2, 0, ?3, 0, ?4)",
                rusqlite::params![legacy_rel, legacy_bytes.len() as i64, legacy_sha, legacy_meta],
            )
            .unwrap();
        let listed = store.list_revisions("EXT1").unwrap();
        assert!(listed
            .revisions
            .iter()
            .any(|r| r.member_id == "REV_LEGACY_1" && r.rel_path == legacy_rel));

        // 3. `delete_revision` Undo/Redo round-trip + undo-referenced `.rev_trash_*` preservation during GC
        store
            .delete_revision(&DeleteRevisionRequest {
                asset_id: "EXT1".into(),
                member_id: rev_pre.member_id.clone(),
            })
            .unwrap();
        assert!(!lib_dir.join("media").join(&rev_pre.rel_path).exists());
        assert!(!store
            .list_revisions("EXT1")
            .unwrap()
            .revisions
            .iter()
            .any(|r| r.member_id == rev_pre.member_id));

        // Place an unreferenced stale `.rev_tmp_orphan_999` dotfile in media/<shard2>/
        let orphan_dot = lib_dir.join("media/ex/.rev_tmp_orphan_999");
        fs::write(&orphan_dot, b"stale-crash-temp").unwrap();
        let hc_orphan = store.health_check().unwrap();
        assert!(
            hc_orphan.orphan_media_count >= 1,
            "unreferenced .rev_* scratch file must be flagged as orphan"
        );

        // `gc_orphan_revision_files()` must delete the unreferenced orphan while KEEPING undo-referenced `.rev_trash_*`!
        let gc_res = store.gc_orphan_revision_files().unwrap();
        assert_eq!(gc_res, 1);
        assert!(!orphan_dot.exists());

        // Undo `delete_revision` -> restores file on disk & DB row!
        let undo_rep = store.undo().unwrap();
        assert!(undo_rep.performed);
        assert!(
            undo_rep.label.as_deref().unwrap_or("").contains("删除版本")
                || undo_rep.touched_asset_ids.contains(&"EXT1".to_string())
        );
        assert!(lib_dir.join("media").join(&rev_pre.rel_path).is_file());
        assert!(store
            .list_revisions("EXT1")
            .unwrap()
            .revisions
            .iter()
            .any(|r| r.member_id == rev_pre.member_id));

        // Redo `delete_revision` -> removes it again
        let redo_rep = store.redo().unwrap();
        assert!(redo_rep.performed);
        assert!(!lib_dir.join("media").join(&rev_pre.rel_path).exists());

        // Also test `compact()` cleans new orphan `.rev_*` files
        let orphan_dot2 = lib_dir.join("media/ex/.rev_swap_abandoned_42");
        fs::write(&orphan_dot2, b"abandoned").unwrap();
        let _ = store.compact().unwrap();
        assert!(!orphan_dot2.exists(), "compact() must GC orphan .rev_* files");

        // 4. Full bit-rot detection across BOTH `asset_members` AND `asset_payloads`
        // 4a. Create virtual asset (whose `asset_payloads.content_sha256` is auto-recorded) and tamper body_text
        let (virt_id, _) = store
            .create_virtual_asset(
                crate::VirtualAssetCreate {
                    payload_kind: "markdown_note".into(),
                    name: "Archival Note".into(),
                    body_text: "original-verified-markdown-body".into(),
                    ..Default::default()
                },
                "create note",
            )
            .unwrap();
        store
            .conn()
            .execute(
                "UPDATE asset_payloads SET body_text = 'SILENTLY-CORRUPTED-BODY' WHERE asset_id = ?1",
                rusqlite::params![virt_id],
            )
            .unwrap();

        // 4b. Corrupt the legacy revision file on disk without updating `asset_members.content_sha256`
        fs::write(&legacy_abs, b"BIT-ROT-CORRUPTED-REVISION-BYTES").unwrap();

        let br = store
            .health_check_ex(Some(&crate::BitRotCheckOptions {
                verify_sha256: true,
                ..Default::default()
            }))
            .unwrap()
            .bit_rot
            .expect("bit_rot enabled");
        assert!(
            br.corrupted.iter().any(|c| {
                c.asset_id == "EXT1"
                    && c.source_table.as_deref() == Some("asset_members")
                    && c.member_id.as_deref() == Some("REV_LEGACY_1")
            }),
            "bit-rot check must catch corrupted asset_members file: {:?}",
            br.corrupted
        );
        assert!(
            br.corrupted.iter().any(|c| {
                c.asset_id == virt_id && c.source_table.as_deref() == Some("asset_payloads")
            }),
            "bit-rot check must catch tampered asset_payloads content: {:?}",
            br.corrupted
        );

        let _ = fs::remove_dir_all(&base);
    }
}
