//! Phase 2 remote storage providers implementing [`StorageProvider`]:
//! - [`SmbNasProvider`]: Mounted LAN NAS (SMB/NFS) cold source with bounded concurrency,
//!   offline-safe availability checks, and polling incremental reconciliation (bypassing
//!   unreliable macOS FSEvents over SMB).
//! - [`WebDavProvider`]: WebDAV endpoint adapter with XML `PROPFIND` parsing, ETag delta
//!   reconciliation, and HTTP `Range` streaming over an injectable [`RemoteHttpTransport`].
//! - [`GoogleDriveProvider`]: Google Drive v3 adapter with OAuth Bearer auth, Change-Token
//!   incremental sync (`changes.list`), and `alt=media` Byte-Range streaming.

use crate::storage_provider::{
    AssetLocator, ByteRange, EnumerationBatch, LocalFsProvider, ProviderEntry, ProviderReadResult,
    ReconcileDelta, StorageCapabilities, StorageKind, StorageProvider,
};
use crate::{StoreError, StoreResult};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

// ---------------------------------------------------------------------------
// 1. SMB / NFS LAN NAS Provider (Mounted Cold Source)
// ---------------------------------------------------------------------------

/// Configuration for a mounted LAN NAS share (SMB/NFS).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SmbNasConfig {
    pub provider_id: String,
    pub mount_root: PathBuf,
    pub server_label: String,
    pub read_only: bool,
    pub max_concurrent_reads: usize,
}

/// Mounted LAN NAS cold source implementing [`StorageProvider`].
///
/// Key invariants:
/// - Advertises `supports_fsevents = false` and `requires_local_cache = true` so upper schedulers
///   rely on low-priority background polling reconciliation and local thumbnail/LRU caching.
/// - Never writes SQLite catalogs, sidecars, or hidden metadata onto the NAS share.
/// - Gracefully reports `is_available() == false` when the share is unmounted or offline.
#[derive(Debug, Clone)]
pub struct SmbNasProvider {
    inner: LocalFsProvider,
    server_label: String,
    max_concurrent_reads: usize,
}

impl SmbNasProvider {
    pub fn new(config: SmbNasConfig) -> StoreResult<Self> {
        let inner = LocalFsProvider::new(
            config.provider_id,
            &config.mount_root,
            config.read_only,
        )?;
        Ok(Self {
            inner,
            server_label: config.server_label,
            max_concurrent_reads: config.max_concurrent_reads.clamp(1, 4),
        })
    }

    pub fn server_label(&self) -> &str {
        &self.server_label
    }

    pub fn mount_root(&self) -> &Path {
        self.inner.root()
    }

    fn ensure_online(&self) -> StoreResult<()> {
        if !self.is_available() {
            return Err(StoreError::NotFound(format!(
                "NAS share '{}' is offline or unmounted: {}",
                self.server_label,
                self.inner.root().display()
            )));
        }
        Ok(())
    }
}

impl StorageProvider for SmbNasProvider {
    fn provider_id(&self) -> &str {
        self.inner.provider_id()
    }

    fn kind(&self) -> StorageKind {
        StorageKind::SmbNas
    }

    fn capabilities(&self) -> StorageCapabilities {
        StorageCapabilities {
            supports_byte_range: true,
            supports_change_token: false,
            supports_fsevents: false,
            requires_local_cache: true,
            is_read_only: self.inner.capabilities().is_read_only,
            max_concurrent_reads: self.max_concurrent_reads,
        }
    }

    fn is_available(&self) -> bool {
        self.inner.root().is_dir() && std::fs::read_dir(self.inner.root()).is_ok()
    }

    fn locator_for(&self, rel_path: &str) -> StoreResult<AssetLocator> {
        let mut loc = self.inner.locator_for(rel_path)?;
        loc.kind = StorageKind::SmbNas;
        loc.canonical_uri = format!(
            "smb://{}/{}/{}",
            self.server_label,
            self.provider_id(),
            loc.rel_path
        );
        Ok(loc)
    }

    fn list_entries(
        &self,
        rel_prefix: Option<&str>,
        cursor: Option<&str>,
        limit: usize,
    ) -> StoreResult<EnumerationBatch> {
        self.ensure_online()?;
        self.inner.list_entries(rel_prefix, cursor, limit)
    }

    fn stat_entry(&self, rel_path: &str) -> StoreResult<ProviderEntry> {
        self.ensure_online()?;
        self.inner.stat_entry(rel_path)
    }

    fn read_range(&self, rel_path: &str, range: ByteRange) -> StoreResult<ProviderReadResult> {
        self.ensure_online()?;
        self.inner.read_range(rel_path, range)
    }

    fn quick_fingerprint(&self, rel_path: &str) -> StoreResult<String> {
        self.ensure_online()?;
        self.inner.quick_fingerprint(rel_path)
    }

    fn sha256_hex(&self, rel_path: &str) -> StoreResult<String> {
        self.ensure_online()?;
        self.inner.sha256_hex(rel_path)
    }

    fn diff_since(
        &self,
        since_token: Option<&str>,
        known: &HashMap<String, (u64, i64)>,
    ) -> StoreResult<ReconcileDelta> {
        self.ensure_online()?;
        self.inner.diff_since(since_token, known)
    }
}

// ---------------------------------------------------------------------------
// 2. Injectable HTTP Transport Abstraction for WebDAV & Google Drive
// ---------------------------------------------------------------------------

/// Minimal HTTP request representation for remote storage adapters (keeps `trove-store`
/// zero-extra-crate while allowing real `reqwest`/NSURLSession transports in binary crates
/// and deterministic mock transports in unit tests).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteHttpRequest {
    pub method: String,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Option<Vec<u8>>,
}

/// Minimal HTTP response representation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteHttpResponse {
    pub status: u16,
    pub headers: HashMap<String, String>,
    pub body: Vec<u8>,
}

impl RemoteHttpResponse {
    pub fn header_ci(&self, name: &str) -> Option<&str> {
        let lower = name.to_ascii_lowercase();
        self.headers
            .iter()
            .find(|(k, _)| k.to_ascii_lowercase() == lower)
            .map(|(_, v)| v.as_str())
    }
}

/// Pluggable HTTP transport implemented by CLI/server/native host runtimes.
pub trait RemoteHttpTransport: Send + Sync {
    fn execute(&self, req: RemoteHttpRequest) -> StoreResult<RemoteHttpResponse>;
}

fn parse_content_range_total(header_val: &str) -> Option<u64> {
    // Format: "bytes 0-1023/4096" or "bytes */4096"
    let slash = header_val.rsplit('/').next()?.trim();
    slash.parse::<u64>().ok()
}

fn sanitize_remote_rel_path(rel_path: &str) -> StoreResult<String> {
    let trimmed = rel_path.trim().trim_start_matches('/');
    if trimmed.is_empty() {
        return Err(StoreError::InvalidArgument(
            "remote rel_path must not be empty".to_string(),
        ));
    }
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(StoreError::InvalidArgument(format!(
                "invalid remote rel_path segment: {rel_path}"
            )));
        }
    }
    Ok(trimmed.to_string())
}

// ---------------------------------------------------------------------------
// 3. WebDAV Provider
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavConfig {
    pub provider_id: String,
    pub base_url: String,
    pub root_prefix: String,
    pub auth_header: Option<String>,
    pub read_only: bool,
    pub max_concurrent_reads: usize,
}

/// WebDAV `StorageProvider` supporting `PROPFIND` directory enumeration, ETag change detection,
/// and HTTP `Range` streaming.
pub struct WebDavProvider {
    config: WebDavConfig,
    transport: Arc<dyn RemoteHttpTransport>,
}

impl WebDavProvider {
    pub fn new(config: WebDavConfig, transport: Arc<dyn RemoteHttpTransport>) -> StoreResult<Self> {
        if config.provider_id.trim().is_empty() || config.base_url.trim().is_empty() {
            return Err(StoreError::InvalidArgument(
                "WebDavConfig requires non-empty provider_id and base_url".to_string(),
            ));
        }
        Ok(Self { config, transport })
    }

    fn build_url(&self, rel: Option<&str>) -> String {
        let base = self.config.base_url.trim_end_matches('/');
        let prefix = self.config.root_prefix.trim_matches('/');
        let mut out = if prefix.is_empty() {
            base.to_string()
        } else {
            format!("{base}/{prefix}")
        };
        if let Some(r) = rel {
            let clean = r.trim_matches('/');
            if !clean.is_empty() {
                out.push('/');
                out.push_str(clean);
            }
        }
        out
    }

    fn auth_headers(&self) -> Vec<(String, String)> {
        let mut h = Vec::new();
        if let Some(ref auth) = self.config.auth_header {
            h.push(("Authorization".to_string(), auth.clone()));
        }
        h
    }

    /// Lightweight zero-dependency WebDAV `<D:response>` XML parser extracting href, content length,
    /// ETag, and collection marker.
    pub fn parse_propfind_xml(xml: &str, strip_prefix: &str) -> Vec<ProviderEntry> {
        let mut entries = Vec::new();
        let norm_prefix = strip_prefix.trim_matches('/');

        for chunk in xml.split("<D:response>").skip(1).chain(xml.split("<d:response>").skip(1)) {
            let block = chunk
                .split("</D:response>")
                .next()
                .and_then(|s| s.split("</d:response>").next())
                .unwrap_or(chunk);

            // Skip collections (directories)
            if block.contains("<D:collection") || block.contains("<d:collection") {
                continue;
            }
            let Some(href_raw) = extract_xml_tag(block, "href") else {
                continue;
            };
            let href = href_raw.trim().trim_matches('/');
            let rel = if !norm_prefix.is_empty() && href.starts_with(norm_prefix) {
                href[norm_prefix.len()..].trim_start_matches('/')
            } else {
                href
            };
            if rel.is_empty() {
                continue;
            }
            let size_bytes = extract_xml_tag(block, "getcontentlength")
                .and_then(|s| s.trim().parse::<u64>().ok())
                .unwrap_or(0);
            let etag = extract_xml_tag(block, "getetag")
                .map(|s| s.trim().trim_matches('"').to_string())
                .filter(|s| !s.is_empty());
            entries.push(ProviderEntry {
                rel_path: rel.to_string(),
                size_bytes,
                mtime_ns: 0,
                content_fingerprint: etag.clone(),
                is_cloud_placeholder: false,
                etag,
            });
        }
        entries.sort_by(|a, b| a.rel_path.cmp(&b.rel_path));
        entries.dedup_by(|a, b| a.rel_path == b.rel_path);
        entries
    }
}

fn extract_xml_tag(xml: &str, local_name: &str) -> Option<String> {
    for prefix in ["D:", "d:", ""] {
        let open = format!("<{prefix}{local_name}>");
        let close = format!("</{prefix}{local_name}>");
        if let Some(start) = xml.find(&open) {
            let rest = &xml[start + open.len()..];
            if let Some(end) = rest.find(&close) {
                return Some(rest[..end].to_string());
            }
        }
    }
    None
}

impl StorageProvider for WebDavProvider {
    fn provider_id(&self) -> &str {
        &self.config.provider_id
    }

    fn kind(&self) -> StorageKind {
        StorageKind::WebDav
    }

    fn capabilities(&self) -> StorageCapabilities {
        StorageCapabilities {
            supports_byte_range: true,
            supports_change_token: false,
            supports_fsevents: false,
            requires_local_cache: true,
            is_read_only: self.config.read_only,
            max_concurrent_reads: self.config.max_concurrent_reads.clamp(1, 4),
        }
    }

    fn is_available(&self) -> bool {
        let req = RemoteHttpRequest {
            method: "OPTIONS".to_string(),
            url: self.build_url(None),
            headers: self.auth_headers(),
            body: None,
        };
        matches!(self.transport.execute(req), Ok(resp) if (200..400).contains(&resp.status))
    }

    fn locator_for(&self, rel_path: &str) -> StoreResult<AssetLocator> {
        let clean = sanitize_remote_rel_path(rel_path)?;
        Ok(AssetLocator {
            provider_id: self.config.provider_id.clone(),
            kind: StorageKind::WebDav,
            canonical_uri: format!("webdav://{}/{}", self.config.provider_id, clean),
            rel_path: clean,
        })
    }

    fn list_entries(
        &self,
        rel_prefix: Option<&str>,
        cursor: Option<&str>,
        limit: usize,
    ) -> StoreResult<EnumerationBatch> {
        let mut headers = self.auth_headers();
        headers.push(("Depth".to_string(), "infinity".to_string()));
        headers.push(("Content-Type".to_string(), "application/xml; charset=utf-8".to_string()));
        let req = RemoteHttpRequest {
            method: "PROPFIND".to_string(),
            url: self.build_url(rel_prefix),
            headers,
            body: Some(
                br#"<?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getetag/></D:prop></D:propfind>"#.to_vec(),
            ),
        };
        let resp = self.transport.execute(req)?;
        if resp.status != 207 && resp.status != 200 {
            return Err(StoreError::Conflict(format!(
                "WebDAV PROPFIND failed with HTTP {}",
                resp.status
            )));
        }
        let xml = String::from_utf8_lossy(&resp.body);
        let all = Self::parse_propfind_xml(&xml, &self.config.root_prefix);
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
        let next_cursor = (next_idx < all.len()).then(|| next_idx.to_string());
        Ok(EnumerationBatch {
            entries: all[start..next_idx].to_vec(),
            next_cursor,
            change_token: None,
        })
    }

    fn stat_entry(&self, rel_path: &str) -> StoreResult<ProviderEntry> {
        let clean = sanitize_remote_rel_path(rel_path)?;
        let req = RemoteHttpRequest {
            method: "HEAD".to_string(),
            url: self.build_url(Some(&clean)),
            headers: self.auth_headers(),
            body: None,
        };
        let resp = self.transport.execute(req)?;
        if resp.status == 404 {
            return Err(StoreError::NotFound(format!("WebDAV entry not found: {clean}")));
        }
        if !(200..300).contains(&resp.status) {
            return Err(StoreError::Conflict(format!(
                "WebDAV HEAD failed with HTTP {}",
                resp.status
            )));
        }
        let size_bytes = resp
            .header_ci("content-length")
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0);
        let etag = resp
            .header_ci("etag")
            .map(|v| v.trim_matches('"').to_string());
        Ok(ProviderEntry {
            rel_path: clean,
            size_bytes,
            mtime_ns: 0,
            content_fingerprint: etag.clone(),
            is_cloud_placeholder: false,
            etag,
        })
    }

    fn read_range(&self, rel_path: &str, range: ByteRange) -> StoreResult<ProviderReadResult> {
        let clean = sanitize_remote_rel_path(rel_path)?;
        if range.length == 0 {
            let st = self.stat_entry(&clean)?;
            return Ok(ProviderReadResult {
                bytes: Vec::new(),
                total_size: st.size_bytes,
                etag: st.etag,
            });
        }
        let end = range.offset.saturating_add(range.length.saturating_sub(1));
        let mut headers = self.auth_headers();
        headers.push(("Range".to_string(), format!("bytes={}-{end}", range.offset)));
        let req = RemoteHttpRequest {
            method: "GET".to_string(),
            url: self.build_url(Some(&clean)),
            headers,
            body: None,
        };
        let resp = self.transport.execute(req)?;
        if resp.status == 404 {
            return Err(StoreError::NotFound(format!("WebDAV entry not found: {clean}")));
        }
        if resp.status != 206 && resp.status != 200 {
            return Err(StoreError::Conflict(format!(
                "WebDAV GET range failed with HTTP {}",
                resp.status
            )));
        }
        let total_size = resp
            .header_ci("content-range")
            .and_then(parse_content_range_total)
            .or_else(|| {
                resp.header_ci("content-length")
                    .and_then(|v| v.parse::<u64>().ok())
            })
            .unwrap_or(resp.body.len() as u64);
        let etag = resp
            .header_ci("etag")
            .map(|v| v.trim_matches('"').to_string());
        Ok(ProviderReadResult {
            bytes: resp.body,
            total_size,
            etag,
        })
    }

    fn quick_fingerprint(&self, rel_path: &str) -> StoreResult<String> {
        let st = self.stat_entry(rel_path)?;
        if let Some(etag) = st.etag {
            return Ok(format!("etag:{etag}"));
        }
        let chunk = self.read_range(rel_path, ByteRange { offset: 0, length: 8192 })?;
        let digest = crate::sha256_bytes(&chunk.bytes);
        Ok(hex_lower(&digest[..16]))
    }

    fn sha256_hex(&self, rel_path: &str) -> StoreResult<String> {
        let st = self.stat_entry(rel_path)?;
        let full = self.read_range(
            rel_path,
            ByteRange {
                offset: 0,
                length: st.size_bytes.max(1),
            },
        )?;
        Ok(hex_lower(&crate::sha256_bytes(&full.bytes)))
    }

    fn diff_since(
        &self,
        _since_token: Option<&str>,
        known: &HashMap<String, (u64, i64)>,
    ) -> StoreResult<ReconcileDelta> {
        let batch = self.list_entries(None, None, 0)?;
        Ok(diff_entries(batch.entries, known, None))
    }
}

// ---------------------------------------------------------------------------
// 4. Google Drive Provider (Drive API v3 + Change Token Incremental Sync)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GoogleDriveConfig {
    pub provider_id: String,
    pub root_folder_id: String,
    pub bearer_token: String,
    pub api_base_url: String,
    pub max_concurrent_reads: usize,
}

impl GoogleDriveConfig {
    pub fn with_default_api(
        provider_id: impl Into<String>,
        root_folder_id: impl Into<String>,
        bearer_token: impl Into<String>,
    ) -> Self {
        Self {
            provider_id: provider_id.into(),
            root_folder_id: root_folder_id.into(),
            bearer_token: bearer_token.into(),
            api_base_url: "https://www.googleapis.com/drive/v3".to_string(),
            max_concurrent_reads: 3,
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DriveFileObj {
    id: String,
    name: Option<String>,
    size: Option<String>,
    md5_checksum: Option<String>,
    #[serde(default)]
    trashed: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DriveListResp {
    #[serde(default)]
    files: Vec<DriveFileObj>,
    next_page_token: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DriveChangeObj {
    file_id: String,
    #[serde(default)]
    removed: bool,
    file: Option<DriveFileObj>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DriveChangesResp {
    #[serde(default)]
    changes: Vec<DriveChangeObj>,
    next_page_token: Option<String>,
    new_start_page_token: Option<String>,
}

/// Google Drive v3 `StorageProvider` supporting Change-Token incremental sync (`changes.list`)
/// and Byte-Range streaming (`files/{id}?alt=media`).
///
/// Relative paths use `<file_id>` (or `<file_id>/<display_name>`) so renames in Google Drive do
/// not orphan cached thumbnails or metadata.
pub struct GoogleDriveProvider {
    config: GoogleDriveConfig,
    transport: Arc<dyn RemoteHttpTransport>,
}

impl GoogleDriveProvider {
    pub fn new(
        config: GoogleDriveConfig,
        transport: Arc<dyn RemoteHttpTransport>,
    ) -> StoreResult<Self> {
        if config.provider_id.trim().is_empty() || config.bearer_token.trim().is_empty() {
            return Err(StoreError::InvalidArgument(
                "GoogleDriveConfig requires non-empty provider_id and bearer_token".to_string(),
            ));
        }
        Ok(Self { config, transport })
    }

    fn auth_headers(&self) -> Vec<(String, String)> {
        vec![(
            "Authorization".to_string(),
            format!("Bearer {}", self.config.bearer_token),
        )]
    }

    fn extract_file_id(rel_path: &str) -> StoreResult<String> {
        let clean = sanitize_remote_rel_path(rel_path)?;
        Ok(clean.split('/').next().unwrap_or(&clean).to_string())
    }

    fn entry_from_drive(f: DriveFileObj) -> ProviderEntry {
        let size_bytes = f
            .size
            .as_deref()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let rel_path = match f.name {
            Some(n) if !n.is_empty() => format!("{}/{}", f.id, n.replace('/', "_")),
            _ => f.id,
        };
        ProviderEntry {
            rel_path,
            size_bytes,
            mtime_ns: 0,
            content_fingerprint: f.md5_checksum.clone(),
            is_cloud_placeholder: true,
            etag: f.md5_checksum,
        }
    }
}

impl StorageProvider for GoogleDriveProvider {
    fn provider_id(&self) -> &str {
        &self.config.provider_id
    }

    fn kind(&self) -> StorageKind {
        StorageKind::GoogleDrive
    }

    fn capabilities(&self) -> StorageCapabilities {
        StorageCapabilities {
            supports_byte_range: true,
            supports_change_token: true,
            supports_fsevents: false,
            requires_local_cache: true,
            is_read_only: true,
            max_concurrent_reads: self.config.max_concurrent_reads.clamp(1, 4),
        }
    }

    fn is_available(&self) -> bool {
        let url = format!(
            "{}/about?fields=user(emailAddress)",
            self.config.api_base_url.trim_end_matches('/')
        );
        let req = RemoteHttpRequest {
            method: "GET".to_string(),
            url,
            headers: self.auth_headers(),
            body: None,
        };
        matches!(self.transport.execute(req), Ok(r) if r.status == 200)
    }

    fn locator_for(&self, rel_path: &str) -> StoreResult<AssetLocator> {
        let clean = sanitize_remote_rel_path(rel_path)?;
        let fid = Self::extract_file_id(&clean)?;
        Ok(AssetLocator {
            provider_id: self.config.provider_id.clone(),
            kind: StorageKind::GoogleDrive,
            canonical_uri: format!("gdrive://{}/{}", self.config.provider_id, fid),
            rel_path: clean,
        })
    }

    fn list_entries(
        &self,
        _rel_prefix: Option<&str>,
        cursor: Option<&str>,
        limit: usize,
    ) -> StoreResult<EnumerationBatch> {
        let page_size = if limit == 0 { 100 } else { limit.min(1000) };
        let mut url = format!(
            "{}/files?pageSize={page_size}&fields=nextPageToken,files(id,name,size,md5Checksum,trashed)&q='{}'+in+parents+and+trashed=false",
            self.config.api_base_url.trim_end_matches('/'),
            self.config.root_folder_id
        );
        if let Some(tok) = cursor {
            url.push_str("&pageToken=");
            url.push_str(tok);
        }
        let resp = self.transport.execute(RemoteHttpRequest {
            method: "GET".to_string(),
            url,
            headers: self.auth_headers(),
            body: None,
        })?;
        if resp.status != 200 {
            return Err(StoreError::Conflict(format!(
                "Google Drive files.list failed with HTTP {}",
                resp.status
            )));
        }
        let parsed: DriveListResp = serde_json::from_slice(&resp.body)?;
        let entries = parsed
            .files
            .into_iter()
            .filter(|f| !f.trashed)
            .map(Self::entry_from_drive)
            .collect();
        Ok(EnumerationBatch {
            entries,
            next_cursor: parsed.next_page_token,
            change_token: None,
        })
    }

    fn stat_entry(&self, rel_path: &str) -> StoreResult<ProviderEntry> {
        let fid = Self::extract_file_id(rel_path)?;
        let url = format!(
            "{}/files/{fid}?fields=id,name,size,md5Checksum,trashed",
            self.config.api_base_url.trim_end_matches('/')
        );
        let resp = self.transport.execute(RemoteHttpRequest {
            method: "GET".to_string(),
            url,
            headers: self.auth_headers(),
            body: None,
        })?;
        if resp.status == 404 {
            return Err(StoreError::NotFound(format!("Google Drive file not found: {fid}")));
        }
        if resp.status != 200 {
            return Err(StoreError::Conflict(format!(
                "Google Drive files.get failed with HTTP {}",
                resp.status
            )));
        }
        let file: DriveFileObj = serde_json::from_slice(&resp.body)?;
        Ok(Self::entry_from_drive(file))
    }

    fn read_range(&self, rel_path: &str, range: ByteRange) -> StoreResult<ProviderReadResult> {
        let fid = Self::extract_file_id(rel_path)?;
        let url = format!(
            "{}/files/{fid}?alt=media",
            self.config.api_base_url.trim_end_matches('/')
        );
        let end = range.offset.saturating_add(range.length.saturating_sub(1));
        let mut headers = self.auth_headers();
        if range.length > 0 {
            headers.push(("Range".to_string(), format!("bytes={}-{end}", range.offset)));
        }
        let resp = self.transport.execute(RemoteHttpRequest {
            method: "GET".to_string(),
            url,
            headers,
            body: None,
        })?;
        if resp.status == 404 {
            return Err(StoreError::NotFound(format!("Google Drive file not found: {fid}")));
        }
        if resp.status != 206 && resp.status != 200 {
            return Err(StoreError::Conflict(format!(
                "Google Drive media range GET failed with HTTP {}",
                resp.status
            )));
        }
        let total_size = resp
            .header_ci("content-range")
            .and_then(parse_content_range_total)
            .unwrap_or(resp.body.len() as u64);
        let etag = resp
            .header_ci("etag")
            .map(|s| s.trim_matches('"').to_string());
        Ok(ProviderReadResult {
            bytes: resp.body,
            total_size,
            etag,
        })
    }

    fn quick_fingerprint(&self, rel_path: &str) -> StoreResult<String> {
        let st = self.stat_entry(rel_path)?;
        Ok(st
            .content_fingerprint
            .map(|m| format!("md5:{m}"))
            .unwrap_or_else(|| format!("size:{}", st.size_bytes)))
    }

    fn sha256_hex(&self, rel_path: &str) -> StoreResult<String> {
        let st = self.stat_entry(rel_path)?;
        let full = self.read_range(
            rel_path,
            ByteRange {
                offset: 0,
                length: st.size_bytes.max(1),
            },
        )?;
        Ok(hex_lower(&crate::sha256_bytes(&full.bytes)))
    }

    fn diff_since(
        &self,
        since_token: Option<&str>,
        known: &HashMap<String, (u64, i64)>,
    ) -> StoreResult<ReconcileDelta> {
        let Some(token) = since_token.filter(|t| !t.trim().is_empty()) else {
            let batch = self.list_entries(None, None, 0)?;
            return Ok(diff_entries(batch.entries, known, None));
        };
        let url = format!(
            "{}/changes?pageToken={token}&fields=nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,size,md5Checksum,trashed))",
            self.config.api_base_url.trim_end_matches('/')
        );
        let resp = self.transport.execute(RemoteHttpRequest {
            method: "GET".to_string(),
            url,
            headers: self.auth_headers(),
            body: None,
        })?;
        if resp.status != 200 {
            return Err(StoreError::Conflict(format!(
                "Google Drive changes.list failed with HTTP {}",
                resp.status
            )));
        }
        let parsed: DriveChangesResp = serde_json::from_slice(&resp.body)?;
        let mut added = Vec::new();
        let mut modified = Vec::new();
        let mut removed = Vec::new();
        for ch in parsed.changes {
            let is_removed = ch.removed || ch.file.as_ref().map(|f| f.trashed).unwrap_or(false);
            if is_removed {
                removed.push(ch.file_id);
                continue;
            }
            if let Some(f) = ch.file {
                let entry = Self::entry_from_drive(f);
                if known.contains_key(&entry.rel_path) {
                    modified.push(entry);
                } else {
                    added.push(entry);
                }
            }
        }
        Ok(ReconcileDelta {
            added,
            modified,
            removed_rel_paths: removed,
            next_token: parsed.new_start_page_token.or(parsed.next_page_token),
        })
    }
}

fn diff_entries(
    current: Vec<ProviderEntry>,
    known: &HashMap<String, (u64, i64)>,
    next_token: Option<String>,
) -> ReconcileDelta {
    let mut seen = HashSet::with_capacity(current.len());
    let mut added = Vec::new();
    let mut modified = Vec::new();
    for e in current {
        seen.insert(e.rel_path.clone());
        match known.get(&e.rel_path) {
            None => added.push(e),
            Some(&(prev_sz, prev_mt)) if prev_sz != e.size_bytes || prev_mt != e.mtime_ns => {
                modified.push(e)
            }
            _ => {}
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
        next_token,
    }
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct MockTransport {
        handler: Box<dyn Fn(&RemoteHttpRequest) -> StoreResult<RemoteHttpResponse> + Send + Sync>,
        calls: Mutex<Vec<String>>,
    }

    impl MockTransport {
        fn new(
            f: impl Fn(&RemoteHttpRequest) -> StoreResult<RemoteHttpResponse> + Send + Sync + 'static,
        ) -> Arc<Self> {
            Arc::new(Self {
                handler: Box::new(f),
                calls: Mutex::new(Vec::new()),
            })
        }
    }

    impl RemoteHttpTransport for MockTransport {
        fn execute(&self, req: RemoteHttpRequest) -> StoreResult<RemoteHttpResponse> {
            self.calls
                .lock()
                .unwrap()
                .push(format!("{} {}", req.method, req.url));
            (self.handler)(&req)
        }
    }

    #[test]
    fn smb_nas_provider_capabilities_and_offline_handling() {
        let missing = std::env::temp_dir().join("trove_nonexistent_smb_mount_xyz");
        let nas = SmbNasProvider::new(SmbNasConfig {
            provider_id: "nas-fnos".to_string(),
            mount_root: missing,
            server_label: "TRIM-012B".to_string(),
            read_only: true,
            max_concurrent_reads: 8,
        })
        .unwrap();
        let caps = nas.capabilities();
        assert!(!caps.supports_fsevents);
        assert!(caps.requires_local_cache);
        assert_eq!(caps.max_concurrent_reads, 4);
        assert!(!nas.is_available());
        assert!(nas.list_entries(None, None, 10).is_err());

        let loc = nas.locator_for("Colar/1001.jpg").unwrap();
        assert_eq!(loc.canonical_uri, "smb://TRIM-012B/nas-fnos/Colar/1001.jpg");
    }

    #[test]
    fn webdav_provider_parses_propfind_and_streams_byte_ranges() {
        let transport = MockTransport::new(|req| {
            let mut headers = HashMap::new();
            match req.method.as_str() {
                "OPTIONS" => Ok(RemoteHttpResponse {
                    status: 200,
                    headers,
                    body: Vec::new(),
                }),
                "PROPFIND" => Ok(RemoteHttpResponse {
                    status: 207,
                    headers,
                    body: br#"<?xml version="1.0"?>
                    <D:multistatus xmlns:D="DAV:">
                      <D:response><D:href>/dav/media/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
                      <D:response><D:href>/dav/media/Colar/a.jpg</D:href><D:propstat><D:prop><D:getcontentlength>10</D:getcontentlength><D:getetag>"e1"</D:getetag></D:prop></D:propstat></D:response>
                    </D:multistatus>"#.to_vec(),
                }),
                "GET" => {
                    headers.insert("Content-Range".to_string(), "bytes 2-5/10".to_string());
                    headers.insert("ETag".to_string(), "\"e1\"".to_string());
                    Ok(RemoteHttpResponse {
                        status: 206,
                        headers,
                        body: b"2345".to_vec(),
                    })
                }
                _ => Ok(RemoteHttpResponse {
                    status: 404,
                    headers,
                    body: Vec::new(),
                }),
            }
        });

        let dav = WebDavProvider::new(
            WebDavConfig {
                provider_id: "nas-dav".to_string(),
                base_url: "http://198.51.100.10:5005".to_string(),
                root_prefix: "dav/media".to_string(),
                auth_header: Some("Basic dGVzdDp0ZXN0".to_string()),
                read_only: true,
                max_concurrent_reads: 2,
            },
            transport,
        )
        .unwrap();

        assert!(dav.is_available());
        let batch = dav.list_entries(None, None, 10).unwrap();
        assert_eq!(batch.entries.len(), 1);
        assert_eq!(batch.entries[0].rel_path, "Colar/a.jpg");
        assert_eq!(batch.entries[0].etag.as_deref(), Some("e1"));

        let slice = dav
            .read_range("Colar/a.jpg", ByteRange { offset: 2, length: 4 })
            .unwrap();
        assert_eq!(slice.bytes, b"2345");
        assert_eq!(slice.total_size, 10);
    }

    #[test]
    fn google_drive_provider_supports_change_tokens_and_range_reads() {
        let transport = MockTransport::new(|req| {
            let mut headers = HashMap::new();
            if req.url.contains("/changes?") {
                return Ok(RemoteHttpResponse {
                    status: 200,
                    headers,
                    body: br#"{
                        "newStartPageToken": "tok_43",
                        "changes": [
                            {"fileId": "fid_1", "removed": false, "file": {"id": "fid_1", "name": "clip.mp4", "size": "2048", "md5Checksum": "abc123", "trashed": false}},
                            {"fileId": "fid_old", "removed": true}
                        ]
                    }"#.to_vec(),
                });
            }
            if req.url.contains("alt=media") {
                headers.insert("Content-Range".to_string(), "bytes 0-3/2048".to_string());
                return Ok(RemoteHttpResponse {
                    status: 206,
                    headers,
                    body: b"ftyp".to_vec(),
                });
            }
            Ok(RemoteHttpResponse {
                status: 200,
                headers,
                body: br#"{"user":{"emailAddress":"me@example.com"}}"#.to_vec(),
            })
        });

        let gd = GoogleDriveProvider::new(
            GoogleDriveConfig::with_default_api("gdrive-1", "root", "ya29.test"),
            transport,
        )
        .unwrap();

        assert!(gd.is_available());
        assert!(gd.capabilities().supports_change_token);
        let delta = gd.diff_since(Some("tok_42"), &HashMap::new()).unwrap();
        assert_eq!(delta.added.len(), 1);
        assert_eq!(delta.added[0].rel_path, "fid_1/clip.mp4");
        assert_eq!(delta.removed_rel_paths, vec!["fid_old"]);
        assert_eq!(delta.next_token.as_deref(), Some("tok_43"));

        let hdr = gd
            .read_range("fid_1/clip.mp4", ByteRange { offset: 0, length: 4 })
            .unwrap();
        assert_eq!(hdr.bytes, b"ftyp");
        assert_eq!(hdr.total_size, 2048);
    }
}
