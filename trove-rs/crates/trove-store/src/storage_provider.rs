//! Unified asset source abstraction layer (`StorageProvider`).
//!
//! Decouples upper indexing, reconciliation, media streaming, and UI layers from local OS
//! filesystem path assumptions. Ships production implementations for `LocalFsProvider` and
//! `ICloudDriveProvider` (with strict Download-Storm Gate protection), and defines the extension
//! contract for Phase 2 network/cloud providers (`SmbNasProvider`, `WebDavProvider`,
//! `GoogleDriveProvider`).

use crate::{
    is_cloud_evicted_path, is_default_ignored_name, is_file_dataless, is_skipped_bundle_dir,
    normalize_path_best_effort, prefix_sha1_8kb, sha256_file_streaming, StoreError, StoreResult,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, RwLock};
use std::time::UNIX_EPOCH;

/// Storage backend kind.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StorageKind {
    Local,
    ICloudDrive,
    SmbNas,
    WebDav,
    GoogleDrive,
    ApplePhotos,
    Custom(String),
}

/// Capabilities advertised by a storage provider so indexing/playback schedulers can adapt
/// automatically (e.g. polling reconcile when `supports_fsevents == false`, or local thumbnail
/// pre-caching when `requires_local_cache == true`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageCapabilities {
    pub supports_byte_range: bool,
    pub supports_change_token: bool,
    pub supports_fsevents: bool,
    pub requires_local_cache: bool,
    pub is_read_only: bool,
    pub max_concurrent_reads: usize,
}

/// Transport-independent locator identifying an asset inside a registered provider.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetLocator {
    pub provider_id: String,
    pub kind: StorageKind,
    pub canonical_uri: String,
    pub rel_path: String,
}

/// Normalized entry returned by `StorageProvider::list_entries` / `stat_entry`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderEntry {
    pub rel_path: String,
    pub size_bytes: u64,
    pub mtime_ns: i64,
    pub content_fingerprint: Option<String>,
    pub is_cloud_placeholder: bool,
    pub etag: Option<String>,
}

/// Paginated enumeration result.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnumerationBatch {
    pub entries: Vec<ProviderEntry>,
    pub next_cursor: Option<String>,
    pub change_token: Option<String>,
}

/// Byte-range request for streaming media playback or partial header probing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ByteRange {
    pub offset: u64,
    pub length: u64,
}

/// Result of a byte-range read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderReadResult {
    pub bytes: Vec<u8>,
    pub total_size: u64,
    pub etag: Option<String>,
}

/// Incremental reconciliation delta computed against previously indexed `(size_bytes, mtime_ns)`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReconcileDelta {
    pub added: Vec<ProviderEntry>,
    pub modified: Vec<ProviderEntry>,
    pub removed_rel_paths: Vec<String>,
    pub next_token: Option<String>,
}

/// Unified asset source trait implemented by local, iCloud, NAS (SMB/WebDAV), and cloud adapters.
pub trait StorageProvider: Send + Sync {
    fn provider_id(&self) -> &str;
    fn kind(&self) -> StorageKind;
    fn capabilities(&self) -> StorageCapabilities;

    /// Lightweight availability probe (e.g., verifies mount is online before scanning).
    fn is_available(&self) -> bool;

    /// Build a transport-independent locator for `rel_path`.
    fn locator_for(&self, rel_path: &str) -> StoreResult<AssetLocator>;

    /// Enumerate entries under an optional relative prefix with cursor pagination.
    fn list_entries(
        &self,
        rel_prefix: Option<&str>,
        cursor: Option<&str>,
        limit: usize,
    ) -> StoreResult<EnumerationBatch>;

    /// Fetch current metadata for a single relative path without downloading cold content.
    fn stat_entry(&self, rel_path: &str) -> StoreResult<ProviderEntry>;

    /// Stream an arbitrary byte range (used for video seeking, EXIF/header probes, etc.).
    fn read_range(&self, rel_path: &str, range: ByteRange) -> StoreResult<ProviderReadResult>;

    /// Fast fingerprint (`prefix-sha1-8kb` hex or provider ETag) for incremental reconciliation.
    fn quick_fingerprint(&self, rel_path: &str) -> StoreResult<String>;

    /// Full streaming SHA-256 hex digest for CAS deduplication and bit-rot verification.
    fn sha256_hex(&self, rel_path: &str) -> StoreResult<String>;

    /// Compute added/modified/removed entries relative to known `(size_bytes, mtime_ns)` state.
    fn diff_since(
        &self,
        since_token: Option<&str>,
        known: &HashMap<String, (u64, i64)>,
    ) -> StoreResult<ReconcileDelta>;
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn validate_rel_path(rel_path: &str) -> StoreResult<PathBuf> {
    if rel_path.is_empty() {
        return Err(StoreError::InvalidArgument(
            "storage provider rel_path must not be empty".to_string(),
        ));
    }
    let rel = Path::new(rel_path);
    if rel.is_absolute() {
        return Err(StoreError::InvalidArgument(format!(
            "storage provider rel_path must be relative: {rel_path}"
        )));
    }
    let mut cleaned = PathBuf::new();
    for comp in rel.components() {
        match comp {
            Component::Normal(seg) => cleaned.push(seg),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(StoreError::InvalidArgument(format!(
                    "storage provider rel_path escapes root boundary: {rel_path}"
                )));
            }
        }
    }
    if cleaned.as_os_str().is_empty() {
        return Err(StoreError::InvalidArgument(format!(
            "storage provider rel_path resolves empty: {rel_path}"
        )));
    }
    Ok(cleaned)
}

fn mtime_ns_from_meta(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}

fn rel_string_posix(rel: &Path) -> String {
    rel.components()
        .filter_map(|c| match c {
            Component::Normal(s) => Some(s.to_string_lossy().into_owned()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("/")
}

/// Local filesystem `StorageProvider` with strict root-boundary confinement.
#[derive(Debug, Clone)]
pub struct LocalFsProvider {
    provider_id: String,
    root: PathBuf,
    read_only: bool,
}

impl LocalFsProvider {
    pub fn new(provider_id: impl Into<String>, root: impl AsRef<Path>, read_only: bool) -> StoreResult<Self> {
        let id = provider_id.into();
        if id.trim().is_empty() {
            return Err(StoreError::InvalidArgument(
                "provider_id must not be empty".to_string(),
            ));
        }
        let norm_root = normalize_path_best_effort(root.as_ref());
        Ok(Self {
            provider_id: id,
            root: norm_root,
            read_only,
        })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn resolve_confined(&self, rel_path: &str) -> StoreResult<PathBuf> {
        let clean = validate_rel_path(rel_path)?;
        let candidate = self.root.join(&clean);
        // Reject symlink escape outside `self.root` when target exists.
        if candidate.exists() {
            let canon_root = normalize_path_best_effort(&self.root);
            let canon_target = normalize_path_best_effort(&candidate);
            if !canon_target.starts_with(&canon_root) {
                return Err(StoreError::InvalidArgument(format!(
                    "resolved path escapes provider root: {rel_path}"
                )));
            }
        }
        Ok(candidate)
    }

    fn walk_all(&self, rel_prefix: Option<&str>, check_icloud: bool) -> StoreResult<Vec<ProviderEntry>> {
        let start_dir = match rel_prefix {
            Some(p) if !p.is_empty() => self.resolve_confined(p)?,
            _ => self.root.clone(),
        };
        if !start_dir.is_dir() {
            return Err(StoreError::NotFound(format!(
                "provider directory not found: {}",
                start_dir.display()
            )));
        }

        let mut entries = Vec::new();
        let mut stack = vec![start_dir];
        while let Some(dir) = stack.pop() {
            let rd = match fs::read_dir(&dir) {
                Ok(r) => r,
                Err(_) => continue,
            };
            let mut children: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|x| x.path())).collect();
            children.sort();
            for path in children {
                let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                let is_placeholder = check_icloud && is_cloud_evicted_path(&path);
                if !is_placeholder && is_default_ignored_name(name) {
                    continue;
                }
                let Ok(meta) = fs::symlink_metadata(&path) else {
                    continue;
                };
                if meta.file_type().is_symlink() {
                    continue;
                }
                if meta.is_dir() {
                    if is_skipped_bundle_dir(&path) {
                        continue;
                    }
                    stack.push(path);
                    continue;
                }
                if !meta.is_file() {
                    continue;
                }
                let Ok(rel) = path.strip_prefix(&self.root) else {
                    continue;
                };
                entries.push(ProviderEntry {
                    rel_path: rel_string_posix(rel),
                    size_bytes: meta.len(),
                    mtime_ns: mtime_ns_from_meta(&meta),
                    content_fingerprint: None,
                    is_cloud_placeholder: is_placeholder,
                    etag: None,
                });
            }
        }
        entries.sort_by(|a, b| a.rel_path.cmp(&b.rel_path));
        Ok(entries)
    }

    fn paginate(
        mut all: Vec<ProviderEntry>,
        cursor: Option<&str>,
        limit: usize,
    ) -> EnumerationBatch {
        let start = cursor
            .and_then(|c| c.parse::<usize>().ok())
            .unwrap_or(0)
            .min(all.len());
        let page_len = if limit == 0 {
            all.len().saturating_sub(start)
        } else {
            limit.min(all.len().saturating_sub(start))
        };
        let next_idx = start + page_len;
        let next_cursor = if next_idx < all.len() {
            Some(next_idx.to_string())
        } else {
            None
        };
        let slice = all.drain(start..next_idx).collect();
        EnumerationBatch {
            entries: slice,
            next_cursor,
            change_token: None,
        }
    }

    fn compute_diff(
        current: Vec<ProviderEntry>,
        known: &HashMap<String, (u64, i64)>,
    ) -> ReconcileDelta {
        let mut seen = HashSet::with_capacity(current.len());
        let mut added = Vec::new();
        let mut modified = Vec::new();
        for entry in current {
            seen.insert(entry.rel_path.clone());
            match known.get(&entry.rel_path) {
                None => added.push(entry),
                Some(&(prev_size, prev_mtime)) => {
                    if prev_size != entry.size_bytes || prev_mtime != entry.mtime_ns {
                        modified.push(entry);
                    }
                }
            }
        }
        let mut removed_rel_paths: Vec<String> = known
            .keys()
            .filter(|k| !seen.contains(*k))
            .cloned()
            .collect();
        removed_rel_paths.sort();
        ReconcileDelta {
            added,
            modified,
            removed_rel_paths,
            next_token: None,
        }
    }
}

impl StorageProvider for LocalFsProvider {
    fn provider_id(&self) -> &str {
        &self.provider_id
    }

    fn kind(&self) -> StorageKind {
        StorageKind::Local
    }

    fn capabilities(&self) -> StorageCapabilities {
        StorageCapabilities {
            supports_byte_range: true,
            supports_change_token: false,
            supports_fsevents: true,
            requires_local_cache: false,
            is_read_only: self.read_only,
            max_concurrent_reads: 8,
        }
    }

    fn is_available(&self) -> bool {
        self.root.is_dir()
    }

    fn locator_for(&self, rel_path: &str) -> StoreResult<AssetLocator> {
        let clean = validate_rel_path(rel_path)?;
        let norm = rel_string_posix(&clean);
        Ok(AssetLocator {
            provider_id: self.provider_id.clone(),
            kind: StorageKind::Local,
            canonical_uri: format!("local://{}/{}", self.provider_id, norm),
            rel_path: norm,
        })
    }

    fn list_entries(
        &self,
        rel_prefix: Option<&str>,
        cursor: Option<&str>,
        limit: usize,
    ) -> StoreResult<EnumerationBatch> {
        let all = self.walk_all(rel_prefix, false)?;
        Ok(Self::paginate(all, cursor, limit))
    }

    fn stat_entry(&self, rel_path: &str) -> StoreResult<ProviderEntry> {
        let target = self.resolve_confined(rel_path)?;
        let meta = fs::symlink_metadata(&target).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                StoreError::NotFound(format!("entry not found: {rel_path}"))
            } else {
                StoreError::Io(e)
            }
        })?;
        Ok(ProviderEntry {
            rel_path: rel_string_posix(&validate_rel_path(rel_path)?),
            size_bytes: meta.len(),
            mtime_ns: mtime_ns_from_meta(&meta),
            content_fingerprint: None,
            is_cloud_placeholder: false,
            etag: None,
        })
    }

    fn read_range(&self, rel_path: &str, range: ByteRange) -> StoreResult<ProviderReadResult> {
        let target = self.resolve_confined(rel_path)?;
        let mut f = File::open(&target)?;
        let total_size = f.metadata()?.len();
        if range.offset >= total_size || range.length == 0 {
            return Ok(ProviderReadResult {
                bytes: Vec::new(),
                total_size,
                etag: None,
            });
        }
        f.seek(SeekFrom::Start(range.offset))?;
        let to_read = range.length.min(total_size - range.offset) as usize;
        let mut buf = vec![0u8; to_read];
        let mut read_total = 0usize;
        while read_total < to_read {
            let n = f.read(&mut buf[read_total..])?;
            if n == 0 {
                break;
            }
            read_total += n;
        }
        buf.truncate(read_total);
        Ok(ProviderReadResult {
            bytes: buf,
            total_size,
            etag: None,
        })
    }

    fn quick_fingerprint(&self, rel_path: &str) -> StoreResult<String> {
        let target = self.resolve_confined(rel_path)?;
        let digest = prefix_sha1_8kb(&target)?;
        Ok(hex_lower(&digest))
    }

    fn sha256_hex(&self, rel_path: &str) -> StoreResult<String> {
        let target = self.resolve_confined(rel_path)?;
        let digest = sha256_file_streaming(&target)?;
        Ok(hex_lower(&digest))
    }

    fn diff_since(
        &self,
        _since_token: Option<&str>,
        known: &HashMap<String, (u64, i64)>,
    ) -> StoreResult<ReconcileDelta> {
        let current = self.walk_all(None, false)?;
        Ok(Self::compute_diff(current, known))
    }
}

/// iCloud Drive `StorageProvider` honoring Trove's Download-Storm Gate:
/// evicted `.icloud` placeholders and `SF_DATALESS` stubs are reported with
/// `is_cloud_placeholder = true` and never hydrated during enumeration or fingerprinting.
#[derive(Debug, Clone)]
pub struct ICloudDriveProvider {
    inner: LocalFsProvider,
}

impl ICloudDriveProvider {
    pub fn new(provider_id: impl Into<String>, root: impl AsRef<Path>, read_only: bool) -> StoreResult<Self> {
        Ok(Self {
            inner: LocalFsProvider::new(provider_id, root, read_only)?,
        })
    }

    fn guard_not_evicted(&self, rel_path: &str) -> StoreResult<PathBuf> {
        let target = self.inner.resolve_confined(rel_path)?;
        if is_cloud_evicted_path(&target) || is_file_dataless(&target) {
            return Err(StoreError::Conflict(format!(
                "iCloud asset is evicted/dataless (hydration skipped to avoid download storm): {rel_path}"
            )));
        }
        Ok(target)
    }
}

impl StorageProvider for ICloudDriveProvider {
    fn provider_id(&self) -> &str {
        self.inner.provider_id()
    }

    fn kind(&self) -> StorageKind {
        StorageKind::ICloudDrive
    }

    fn capabilities(&self) -> StorageCapabilities {
        StorageCapabilities {
            supports_byte_range: true,
            supports_change_token: false,
            supports_fsevents: true,
            requires_local_cache: true,
            is_read_only: self.inner.read_only,
            max_concurrent_reads: 4,
        }
    }

    fn is_available(&self) -> bool {
        self.inner.is_available()
    }

    fn locator_for(&self, rel_path: &str) -> StoreResult<AssetLocator> {
        let clean = validate_rel_path(rel_path)?;
        let norm = rel_string_posix(&clean);
        Ok(AssetLocator {
            provider_id: self.provider_id().to_string(),
            kind: StorageKind::ICloudDrive,
            canonical_uri: format!("icloud://{}/{}", self.provider_id(), norm),
            rel_path: norm,
        })
    }

    fn list_entries(
        &self,
        rel_prefix: Option<&str>,
        cursor: Option<&str>,
        limit: usize,
    ) -> StoreResult<EnumerationBatch> {
        let all = self.inner.walk_all(rel_prefix, true)?;
        Ok(LocalFsProvider::paginate(all, cursor, limit))
    }

    fn stat_entry(&self, rel_path: &str) -> StoreResult<ProviderEntry> {
        let target = self.inner.resolve_confined(rel_path)?;
        let mut entry = self.inner.stat_entry(rel_path)?;
        entry.is_cloud_placeholder = is_cloud_evicted_path(&target) || is_file_dataless(&target);
        Ok(entry)
    }

    fn read_range(&self, rel_path: &str, range: ByteRange) -> StoreResult<ProviderReadResult> {
        let _ = self.guard_not_evicted(rel_path)?;
        self.inner.read_range(rel_path, range)
    }

    fn quick_fingerprint(&self, rel_path: &str) -> StoreResult<String> {
        let _ = self.guard_not_evicted(rel_path)?;
        self.inner.quick_fingerprint(rel_path)
    }

    fn sha256_hex(&self, rel_path: &str) -> StoreResult<String> {
        let _ = self.guard_not_evicted(rel_path)?;
        self.inner.sha256_hex(rel_path)
    }

    fn diff_since(
        &self,
        _since_token: Option<&str>,
        known: &HashMap<String, (u64, i64)>,
    ) -> StoreResult<ReconcileDelta> {
        let current = self.inner.walk_all(None, true)?;
        Ok(LocalFsProvider::compute_diff(current, known))
    }
}

/// Thread-safe registry mapping `provider_id -> Arc<dyn StorageProvider>` so new storage
/// backends (SMB NAS, WebDAV, Google Drive) can plug in without modifying indexing or UI code.
#[derive(Default)]
pub struct StorageProviderRegistry {
    providers: RwLock<HashMap<String, Arc<dyn StorageProvider>>>,
}

impl StorageProviderRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register(&self, provider: Arc<dyn StorageProvider>) -> StoreResult<()> {
        let id = provider.provider_id().to_string();
        let mut guard = self
            .providers
            .write()
            .map_err(|_| StoreError::Conflict("storage provider registry lock poisoned".into()))?;
        guard.insert(id, provider);
        Ok(())
    }

    pub fn get(&self, provider_id: &str) -> Option<Arc<dyn StorageProvider>> {
        self.providers
            .read()
            .ok()
            .and_then(|g| g.get(provider_id).cloned())
    }

    pub fn remove(&self, provider_id: &str) -> Option<Arc<dyn StorageProvider>> {
        self.providers
            .write()
            .ok()
            .and_then(|mut g| g.remove(provider_id))
    }

    pub fn list_ids(&self) -> Vec<String> {
        let mut ids: Vec<String> = self
            .providers
            .read()
            .ok()
            .map(|g| g.keys().cloned().collect())
            .unwrap_or_default();
        ids.sort();
        ids
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!(
            "trove_sp_{tag}_{}_{}",
            std::process::id(),
            rand::random::<u32>()
        ));
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn local_provider_enumerates_streams_hashes_and_diffs() {
        let root = temp_root("local");
        fs::create_dir_all(root.join("sub")).unwrap();
        fs::write(root.join("a.jpg"), b"0123456789abcdef").unwrap();
        fs::write(root.join("sub/b.mp4"), b"hello-video-stream").unwrap();

        let p = LocalFsProvider::new("local-main", &root, false).unwrap();
        assert!(p.is_available());
        assert_eq!(p.kind(), StorageKind::Local);

        // Pagination
        let page1 = p.list_entries(None, None, 1).unwrap();
        assert_eq!(page1.entries.len(), 1);
        assert_eq!(page1.entries[0].rel_path, "a.jpg");
        assert_eq!(page1.next_cursor.as_deref(), Some("1"));
        let page2 = p
            .list_entries(None, page1.next_cursor.as_deref(), 10)
            .unwrap();
        assert_eq!(page2.entries.len(), 1);
        assert_eq!(page2.entries[0].rel_path, "sub/b.mp4");
        assert!(page2.next_cursor.is_none());

        // Byte-range streaming
        let slice = p
            .read_range("a.jpg", ByteRange { offset: 4, length: 6 })
            .unwrap();
        assert_eq!(slice.bytes, b"456789");
        assert_eq!(slice.total_size, 16);

        // Hashes
        assert_eq!(p.quick_fingerprint("a.jpg").unwrap().len(), 40);
        assert_eq!(p.sha256_hex("a.jpg").unwrap().len(), 64);

        // Incremental diff
        let mut known = HashMap::new();
        let st_a = p.stat_entry("a.jpg").unwrap();
        known.insert("a.jpg".to_string(), (st_a.size_bytes, st_a.mtime_ns));
        known.insert("deleted.png".to_string(), (12, 123));
        let delta = p.diff_since(None, &known).unwrap();
        assert_eq!(delta.added.len(), 1);
        assert_eq!(delta.added[0].rel_path, "sub/b.mp4");
        assert!(delta.modified.is_empty());
        assert_eq!(delta.removed_rel_paths, vec!["deleted.png"]);

        // Boundary escape rejected
        assert!(p.stat_entry("../etc/passwd").is_err());
        assert!(p.locator_for("/abs/path.jpg").is_err());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn icloud_provider_flags_placeholder_without_hydrating() {
        let root = temp_root("icloud");
        fs::write(root.join(".IMG_0001.HEIC.icloud"), b"stub").unwrap();
        fs::write(root.join("local.jpg"), b"real-image-bytes").unwrap();

        let p = ICloudDriveProvider::new("icloud-main", &root, false).unwrap();
        let batch = p.list_entries(None, None, 0).unwrap();
        assert_eq!(batch.entries.len(), 2);

        let stub = batch
            .entries
            .iter()
            .find(|e| e.rel_path == ".IMG_0001.HEIC.icloud")
            .unwrap();
        assert!(stub.is_cloud_placeholder);
        assert!(p.read_range(".IMG_0001.HEIC.icloud", ByteRange { offset: 0, length: 4 }).is_err());
        assert!(p.quick_fingerprint(".IMG_0001.HEIC.icloud").is_err());

        let real = batch.entries.iter().find(|e| e.rel_path == "local.jpg").unwrap();
        assert!(!real.is_cloud_placeholder);
        assert_eq!(
            p.read_range("local.jpg", ByteRange { offset: 0, length: 4 })
                .unwrap()
                .bytes,
            b"real"
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn registry_registers_looks_up_and_lists_providers() {
        let root = temp_root("reg");
        let reg = StorageProviderRegistry::new();
        let lp = Arc::new(LocalFsProvider::new("p-local", &root, false).unwrap());
        let ip = Arc::new(ICloudDriveProvider::new("p-icloud", &root, true).unwrap());
        reg.register(lp).unwrap();
        reg.register(ip).unwrap();
        assert_eq!(reg.list_ids(), vec!["p-icloud", "p-local"]);
        assert_eq!(reg.get("p-local").unwrap().kind(), StorageKind::Local);
        assert_eq!(reg.get("p-icloud").unwrap().kind(), StorageKind::ICloudDrive);
        let _ = fs::remove_dir_all(&root);
    }
}
