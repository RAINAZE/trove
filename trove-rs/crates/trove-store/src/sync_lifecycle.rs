//! Cloud sync lifecycle, WAL checkpointing, Sync-Safe mode, APFS/iCloud dataless detection,
//! suspend/resume, external DB replacement detection, and multi-device writer tracking.

use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

use crate::{
    check_or_migrate_schema_with_hint, detect_fts_table, load_meta_map, load_store_xmp_mode,
    open_connection_conflict_readonly_with_hint, open_connection_network_readonly_with_hint,
    scan_sync_conflicts_in_dirs, SchemaCheckOutcome, Store, StoreError, StoreMode, StoreResult,
    XmpMode, COMMON_SAFE_PRAGMAS, INIT_PRAGMAS_WAL, READONLY_CONFLICT_PRAGMAS, SYNC_SAFE_PRAGMAS,
};

/// Snapshot of catalog file identity captured when `Store::suspend` closes its SQLite handle.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SuspendSnapshot {
    pub db_path: String,
    pub dev: Option<i64>,
    pub ino: Option<i64>,
    pub mtime_ms: Option<i64>,
    pub data_version: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_change_counter: Option<u32>,
}

/// Outcome returned by `Store::resume` after reopening `catalog.sqlite` and re-scanning conflicts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResumeOutcome {
    pub resumed: bool,
    pub inode_changed: bool,
    pub data_version_changed: bool,
    pub has_sync_conflict: bool,
    pub conflict_files: Vec<String>,
    pub data_version: i64,
}

/// Lightweight status returned by `Store::check_external_change`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExternalChangeStatus {
    pub changed: bool,
    pub inode_changed: bool,
    pub data_version_changed: bool,
    pub suspended: bool,
    pub data_version: i64,
    pub ino: Option<i64>,
    pub mtime_ms: Option<i64>,
}

/// Result returned by `Store::checkpoint`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CheckpointStats {
    pub busy: i64,
    pub log_frames: i64,
    pub checkpointed_frames: i64,
}

/// APFS / macOS FileProvider `SF_DATALESS` flag (`<sys/stat.h>`).
pub const MACOS_SF_DATALESS: u32 = 0x4000_0000;

/// `library_meta` key storing the user-tunable network volume profile (`"auto" | "on" | "off"`).
pub const NET_PROFILE_META_KEY: &str = "net_profile";

/// User-tunable network-mount handling profile persisted in `library_meta['net_profile']`.
///
/// - `Auto` (default): rely on OS `statfs` mount classification.
/// - `On`: force network-mount behaviour (low-RTT In-Place reconciliation, polling fallback,
///   and `.trovelib` read-only protection).
/// - `Off`: disable network-mount heuristics for In-Place libraries (note: `.trovelib` on an
///   actual OS-detected network mount always remains read-only for data safety).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NetProfile {
    #[default]
    Auto,
    On,
    Off,
}

impl NetProfile {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::On => "on",
            Self::Off => "off",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "auto" => Some(Self::Auto),
            "on" => Some(Self::On),
            "off" => Some(Self::Off),
            _ => None,
        }
    }
}

/// Read `library_meta['net_profile']` from an already-loaded metadata map (defaults to `Auto`).
pub fn load_net_profile_from_meta(meta: &HashMap<String, String>) -> NetProfile {
    meta.get(NET_PROFILE_META_KEY)
        .and_then(|v| NetProfile::parse(v))
        .unwrap_or(NetProfile::Auto)
}

/// Read `library_meta['net_profile']` directly from a SQLite connection (defaults to `Auto`).
pub fn load_net_profile_from_conn(conn: &Connection) -> NetProfile {
    conn.query_row(
        "SELECT value FROM library_meta WHERE key = ?1",
        params![NET_PROFILE_META_KEY],
        |r| r.get::<_, String>(0),
    )
    .ok()
    .and_then(|v| NetProfile::parse(&v))
    .unwrap_or(NetProfile::Auto)
}

/// Effective network-volume decision combining OS `statfs` classification and `NetProfile`.
pub fn effective_is_network_mount(path: &Path, profile: NetProfile) -> bool {
    match profile {
        NetProfile::On => true,
        NetProfile::Off => false,
        NetProfile::Auto => is_network_mount(path),
    }
}

/// Cross-platform volume mount classification returned by `volume_mount_info`.
/// Never contains credentials (`mount_from_sanitized` is stripped via `sanitize_mount_from`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VolumeMountInfo {
    pub is_local: bool,
    pub is_network: bool,
    pub fs_type: String,
    pub mount_point: PathBuf,
    pub mount_from_sanitized: String,
}

fn is_known_network_fs_type(fs_type_lower: &str) -> bool {
    matches!(
        fs_type_lower,
        "smbfs" | "nfs" | "afpfs" | "webdav" | "cifs" | "osxfuse" | "macfuse"
    ) || fs_type_lower.starts_with("osxfuse")
        || fs_type_lower.starts_with("macfuse")
}

/// Strip embedded `user[:pass]@` authority credentials from a raw mount-from string
/// (e.g. `statfs.f_mntfromname`), lowercase the host/authority, and trim trailing `'/'`.
///
/// Guarantees deterministic identity regardless of mount credentials:
/// `sanitize_mount_from("//user:pass@NAS.local/share/") == sanitize_mount_from("//nas.local/share")`.
/// NEVER persists credentials.
pub fn sanitize_mount_from(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed == "/" {
        return "/".to_string();
    }

    // Separate optional `scheme://` or protocol-relative `//` prefix.
    let (prefix, rest) = if let Some(pos) = trimmed.find("://") {
        let scheme = &trimmed[..pos];
        let valid_scheme = !scheme.is_empty()
            && scheme
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'));
        if valid_scheme {
            (format!("{}://", scheme.to_ascii_lowercase()), &trimmed[pos + 3..])
        } else {
            (String::new(), trimmed)
        }
    } else if let Some(after) = trimmed.strip_prefix("//") {
        ("//".to_string(), after)
    } else {
        (String::new(), trimmed)
    };

    // Local device paths like `/dev/disk3s1s1` have no authority segment.
    if prefix.is_empty() && rest.starts_with('/') {
        let cleaned = rest.trim_end_matches('/');
        return if cleaned.is_empty() {
            "/".to_string()
        } else {
            cleaned.to_string()
        };
    }

    let (authority, path_part) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, ""),
    };

    // Strip everything up to and including the LAST '@' in the authority so passwords
    // containing '@' (e.g. `user:p@ss@host`) are completely removed.
    let host_part = match authority.rfind('@') {
        Some(at_idx) => &authority[at_idx + 1..],
        None => authority,
    };
    let host_lower = host_part.to_ascii_lowercase();
    let trimmed_path = path_part.trim_end_matches('/');

    format!("{prefix}{host_lower}{trimmed_path}")
}

/// Compute a deterministic, credential-free persistent identity for a network mount:
/// `"netvol:<fs_type>:<sha256_hex_16>"` derived from the sanitized `mount_from`.
/// Returns `None` for local volumes or when `mount_from_sanitized` is empty.
pub fn network_volume_identity(info: &VolumeMountInfo) -> Option<String> {
    if !info.is_network {
        return None;
    }
    let sanitized = sanitize_mount_from(&info.mount_from_sanitized);
    if sanitized.is_empty() {
        return None;
    }
    let fs_clean_raw = info.fs_type.trim().to_ascii_lowercase();
    let fs_clean = if fs_clean_raw.is_empty() {
        "net"
    } else {
        fs_clean_raw.as_str()
    };
    let digest = crate::cas_hash::sha256_bytes(sanitized.as_bytes());
    let hex = crate::cas_hash::hex_lower(&digest);
    Some(format!("netvol:{fs_clean}:{}", &hex[..16]))
}

#[cfg(target_os = "linux")]
fn linux_proc_mount_info_for_path(path: &Path) -> Option<(PathBuf, String, String)> {
    let target = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let raw = fs::read_to_string("/proc/mounts").ok()?;
    let mut best: Option<(usize, PathBuf, String, String)> = None;
    for line in raw.lines() {
        let mut parts = line.split_whitespace();
        let Some(src) = parts.next() else { continue };
        let Some(mnt) = parts.next() else { continue };
        let Some(fstype) = parts.next() else { continue };
        let mnt_unescaped = mnt
            .replace("\\040", " ")
            .replace("\\011", "\t")
            .replace("\\012", "\n")
            .replace("\\134", "\\");
        let mnt_path = PathBuf::from(&mnt_unescaped);
        if target.starts_with(&mnt_path) {
            let len = mnt_unescaped.len();
            if best.as_ref().is_none_or(|b| len > b.0) {
                let src_unescaped = src.replace("\\040", " ").replace("\\134", "\\");
                best = Some((
                    len,
                    mnt_path,
                    fstype.to_ascii_lowercase(),
                    sanitize_mount_from(&src_unescaped),
                ));
            }
        }
    }
    best.map(|(_, mnt, fstype, src)| (mnt, fstype, src))
}

/// Inspect OS mount metadata for `path` via `libc::statfs` without opening file content.
/// Returns `None` if `path` does not exist, `statfs` fails, or the OS is unsupported.
pub fn volume_mount_info(path: &Path) -> Option<VolumeMountInfo> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::{CStr, CString, OsStr};
        use std::os::unix::ffi::OsStrExt;

        let c_path = CString::new(path.as_os_str().as_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(c_path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        let fs_type = unsafe { CStr::from_ptr(st.f_fstypename.as_ptr()) }
            .to_string_lossy()
            .trim()
            .to_ascii_lowercase();
        let mount_point_bytes = unsafe { CStr::from_ptr(st.f_mntonname.as_ptr()) }.to_bytes();
        let mount_point = PathBuf::from(OsStr::from_bytes(mount_point_bytes));
        let mount_from_raw = unsafe { CStr::from_ptr(st.f_mntfromname.as_ptr()) }
            .to_string_lossy()
            .into_owned();
        let mount_from_sanitized = sanitize_mount_from(&mount_from_raw);
        let is_local_flag = (st.f_flags & (libc::MNT_LOCAL as u32)) != 0;
        let is_network = !is_local_flag || is_known_network_fs_type(&fs_type);
        let is_local = !is_network;
        Some(VolumeMountInfo {
            is_local,
            is_network,
            fs_type,
            mount_point,
            mount_from_sanitized,
        })
    }
    #[cfg(target_os = "linux")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;

        const SMB2_MAGIC_NUMBER: u64 = 0xfe53_4d42;
        const CIFS_MAGIC_NUMBER: u64 = 0xff53_4d42;
        const SMB_SUPER_MAGIC: u64 = 0x517b;
        const NFS_SUPER_MAGIC: u64 = 0x6969;
        const FUSE_SUPER_MAGIC: u64 = 0x6573_5546;

        let c_path = CString::new(path.as_os_str().as_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(c_path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        let f_type = st.f_type as u64;
        let magic_fs = match f_type {
            SMB2_MAGIC_NUMBER | SMB_SUPER_MAGIC => Some(("smbfs", true)),
            CIFS_MAGIC_NUMBER => Some(("cifs", true)),
            NFS_SUPER_MAGIC => Some(("nfs", true)),
            FUSE_SUPER_MAGIC => Some(("fuse", true)),
            _ => None,
        };
        let proc_info = linux_proc_mount_info_for_path(path);
        let fs_type = proc_info
            .as_ref()
            .map(|(_, ft, _)| ft.clone())
            .or_else(|| magic_fs.map(|(ft, _)| ft.to_string()))
            .unwrap_or_else(|| format!("0x{f_type:x}"));
        let is_network = magic_fs.is_some_and(|(_, net)| net)
            || is_known_network_fs_type(&fs_type)
            || fs_type.starts_with("fuse.")
            || fs_type.starts_with("nfs")
            || fs_type.starts_with("smb");
        let is_local = !is_network;
        let mount_point = proc_info
            .as_ref()
            .map(|(mp, _, _)| mp.clone())
            .unwrap_or_else(|| path.to_path_buf());
        let mount_from_sanitized = proc_info
            .map(|(_, _, src)| src)
            .unwrap_or_default();
        Some(VolumeMountInfo {
            is_local,
            is_network,
            fs_type,
            mount_point,
            mount_from_sanitized,
        })
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = path;
        None
    }
}

/// Fast zero-content-open check for whether `path` resides on a network filesystem mount
/// (SMB / NFS / AFP / WebDAV / CIFS / macFUSE / non-local mount).
pub fn is_network_mount(path: &Path) -> bool {
    volume_mount_info(path).is_some_and(|info| info.is_network)
}

/// Resolve `volume_mount_info` for `path`, walking up to the nearest existing ancestor when
/// `path` itself has not been created on disk yet (e.g. before `create_managed_with_options`).
pub fn volume_mount_info_or_ancestor(path: &Path) -> Option<VolumeMountInfo> {
    if let Some(info) = volume_mount_info(path) {
        return Some(info);
    }
    let mut cur = path.parent();
    let mut depth = 0usize;
    while let Some(p) = cur {
        if depth >= 64 {
            break;
        }
        if let Some(info) = volume_mount_info(p) {
            return Some(info);
        }
        cur = p.parent();
        depth += 1;
    }
    None
}

/// Like `is_network_mount`, but falls back to the nearest existing ancestor directory when
/// `path` does not exist yet.
pub fn is_network_mount_or_ancestor(path: &Path) -> bool {
    volume_mount_info_or_ancestor(path).is_some_and(|info| info.is_network)
}

/// Validate that creating a Managed `.trovelib` package at `path` is safe with respect to
/// network mounts (SMB/NFS/AFP/WebDAV/CIFS/FUSE) and `net_profile`.
/// Returns a clear bilingual `StoreError::Conflict` if creating a `.trovelib` is refused.
pub fn validate_managed_create_mount_info(
    mount_info: Option<&VolumeMountInfo>,
    net_profile: NetProfile,
    path: &Path,
) -> StoreResult<()> {
    let is_net = net_profile == NetProfile::On || mount_info.is_some_and(|m| m.is_network);
    if is_net {
        let fs_label = mount_info
            .map(|m| m.fs_type.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("network");
        return Err(StoreError::Conflict(format!(
            "拒绝在网络挂载卷（{fs_label}）上直接创建 .trovelib 资源库；请改用原位挂载（In-Place）或创建于本地磁盘（Refused to create .trovelib on network mount '{fs_label}'; use In-Place mount or create on a local disk）: {}",
            path.display()
        )));
    }
    Ok(())
}

/// Best-effort read-only peek of `library_meta['net_profile']` from a SQLite catalog without
/// acquiring write locks or creating WAL/SHM files (falls back to URI `?immutable=1` for
/// `0444`/read-only files). Returns `NetProfile::Auto` on any error.
pub fn peek_net_profile_readonly(db_path: &Path) -> NetProfile {
    if !db_path.is_file() || is_cloud_evicted_path(db_path) {
        return NetProfile::Auto;
    }
    let query_profile = |conn: &Connection| -> Option<NetProfile> {
        let _ = conn.execute_batch(READONLY_CONFLICT_PRAGMAS);
        conn.query_row(
            "SELECT value FROM library_meta WHERE key = ?1",
            params![NET_PROFILE_META_KEY],
            |r| r.get::<_, String>(0),
        )
        .ok()
        .map(|v| NetProfile::parse(&v).unwrap_or(NetProfile::Auto))
    };
    if let Ok(conn) = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
        if let Some(p) = query_profile(&conn) {
            return p;
        }
        // Distinguish "key absent" (table readable) from "lock/WAL-shm error on read-only file".
        if conn
            .query_row("PRAGMA user_version", [], |r| r.get::<_, i32>(0))
            .is_ok()
        {
            return NetProfile::Auto;
        }
    }
    let uri = crate::sqlite_immutable_uri(db_path);
    if let Ok(imm) = Connection::open_with_flags(
        &uri,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI,
    ) {
        if let Some(p) = query_profile(&imm) {
            return p;
        }
    }
    NetProfile::Auto
}

/// Returns `true` when a Managed `.trovelib` directory should be forced read-only because
/// it resides on a network mount OR its catalog specifies `library_meta['net_profile'] = 'on'`.
pub fn is_managed_network_readonly_path(lib_dir: &Path) -> bool {
    let db = lib_dir.join("catalog.sqlite");
    managed_on_network(lib_dir, &db) || peek_net_profile_readonly(&db) == NetProfile::On
}

fn managed_on_network(root: &Path, db: &Path) -> bool {
    is_network_mount_or_ancestor(root) || (db.exists() && is_network_mount(db))
}

/// Fast `<1 µs` zero-I/O check for macOS APFS/iCloud `SF_DATALESS` files via `libc::lstat`.
/// NEVER opens file content and NEVER triggers an iCloud download.
/// Always returns `false` on non-macOS targets or when `lstat` fails.
pub fn is_file_dataless(path: &Path) -> bool {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
            return false;
        };
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::lstat(c_path.as_ptr(), &mut st) };
        rc == 0 && (st.st_flags & MACOS_SF_DATALESS) != 0
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        false
    }
}

/// Parse a legacy macOS iCloud Drive evicted placeholder filename (`.foo.jpg.icloud` -> `Some("foo.jpg")`).
/// Rejects bare `.icloud`, `..icloud`, empty stems, path separators, or nested `.icloud` suffixes.
pub fn parse_icloud_placeholder_name(file_name: &str) -> Option<&str> {
    let rest = file_name.strip_prefix('.')?;
    let real = rest.strip_suffix(".icloud")?;
    if real.is_empty()
        || real == "."
        || real == ".."
        || real.starts_with('.')
        || real.ends_with(".icloud")
        || real.contains('/')
        || real.contains('\\')
    {
        return None;
    }
    Some(real)
}

/// Return the legacy sibling `.icloud` placeholder path for `path` (`/dir/foo.jpg` -> `/dir/.foo.jpg.icloud`).
pub fn icloud_placeholder_path_for(path: &Path) -> Option<PathBuf> {
    let fname = path.file_name()?.to_str()?;
    if fname.is_empty() || fname.starts_with('.') {
        return None;
    }
    let parent = path.parent()?;
    Some(parent.join(format!(".{fname}.icloud")))
}

/// Returns `true` if `path` is currently cloud-evicted (macOS `SF_DATALESS`, a legacy
/// `.<name>.icloud` placeholder itself, or missing locally while sibling `.<name>.icloud` exists).
/// Zero content opens — guaranteed never to trigger iCloud download.
pub fn is_cloud_evicted_path(path: &Path) -> bool {
    if is_file_dataless(path) {
        return true;
    }
    if let Some(fname) = path.file_name().and_then(|s| s.to_str()) {
        if parse_icloud_placeholder_name(fname).is_some() {
            return fs::symlink_metadata(path).is_ok();
        }
    }
    if fs::symlink_metadata(path).is_err() {
        if let Some(ph) = icloud_placeholder_path_for(path) {
            return fs::symlink_metadata(&ph).is_ok();
        }
    }
    false
}

fn path_cloud_provider_heuristic(path: &Path) -> Option<&'static str> {
    let comps: Vec<String> = path
        .components()
        .filter_map(|c| match c {
            std::path::Component::Normal(os) => Some(os.to_string_lossy().to_ascii_lowercase()),
            _ => None,
        })
        .collect();

    // 1. macOS iCloud Drive (`~/Library/Mobile Documents`) & File Provider (`~/Library/CloudStorage`)
    for (idx, win) in comps.windows(2).enumerate() {
        if win[0] == "library" && win[1] == "mobile documents" {
            return Some("icloud");
        }
        if win[0] == "library" && win[1] == "cloudstorage" {
            if let Some(provider_dir) = comps.get(idx + 2) {
                if provider_dir.contains("icloud") {
                    return Some("icloud");
                }
                if provider_dir.contains("dropbox") {
                    return Some("dropbox");
                }
                if provider_dir.contains("onedrive") {
                    return Some("onedrive");
                }
                if provider_dir.contains("googledrive") || provider_dir.contains("google drive") {
                    return Some("google_drive");
                }
                if provider_dir.contains("box") {
                    return Some("box");
                }
                if provider_dir.contains("pcloud") {
                    return Some("pcloud");
                }
                if provider_dir.contains("mega") {
                    return Some("mega");
                }
                if provider_dir.contains("nextcloud") || provider_dir.contains("owncloud") {
                    return Some("nextcloud");
                }
            }
            return Some("cloud_storage");
        }
    }

    // 2. Well-known cloud sync root folder names (Dropbox, OneDrive, Google Drive, iCloud Drive,
    //    Box, pCloud, MEGA, Nextcloud/ownCloud, Nutstore/坚果云, etc.)
    for c in &comps {
        if c == "icloud drive" {
            return Some("icloud");
        }
        if c == "dropbox" || c.starts_with("dropbox (") {
            return Some("dropbox");
        }
        if c == "onedrive" || c.starts_with("onedrive - ") {
            return Some("onedrive");
        }
        if c == "google drive" {
            return Some("google_drive");
        }
        if c == "box sync" || c == "box drive" {
            return Some("box");
        }
        if c == "pcloud drive" || c == "pcloud" {
            return Some("pcloud");
        }
        if c == "mega" || c == "megasync" || c == "mega drive" {
            return Some("mega");
        }
        if c == "nextcloud" || c.starts_with("nextcloud ") || c == "owncloud" {
            return Some("nextcloud");
        }
        if c == "nutstore" || c == "坚果云" {
            return Some("nutstore");
        }
    }

    // 3. Syncthing marker `.stfolder` in `path` or any ancestor directory
    let mut cur = Some(path);
    let mut depth = 0usize;
    while let Some(p) = cur {
        if depth >= 64 {
            break;
        }
        if p.join(".stfolder").exists() {
            return Some("syncthing");
        }
        cur = p.parent();
        depth += 1;
    }
    None
}

/// Detect the cloud sync provider hosting `path` (`"icloud"`, `"dropbox"`, `"onedrive"`,
/// `"google_drive"`, `"syncthing"`, `"box"`, `"pcloud"`, `"nutstore"`, `"cloud_storage"`), or `None`.
pub fn cloud_provider_for_path(path: &Path) -> Option<&'static str> {
    if let Some(p) = path_cloud_provider_heuristic(path) {
        return Some(p);
    }
    if let Ok(canon) = fs::canonicalize(path) {
        if canon != path {
            return path_cloud_provider_heuristic(&canon);
        }
    }
    None
}

/// Heuristic detection of whether `path` resides inside a cloud-synced directory
/// (iCloud Drive `~/Library/Mobile Documents`, macOS `~/Library/CloudStorage`,
/// Syncthing `.stfolder` ancestor, or Dropbox / OneDrive / Google Drive directories).
pub fn is_cloud_synced_path(path: &Path) -> bool {
    cloud_provider_for_path(path).is_some()
}

/// Known remote/network filesystem type names reported by BSD/macOS `statfs.f_fstypename`.
pub const NETWORK_FS_TYPES: &[&str] = &[
    "smbfs",
    "nfs",
    "afpfs",
    "webdav",
    "cifs",
    "ftp",
    "sshfs",
    "acfs",
    "osxfuse_sshfs",
    "macfuse_sshfs",
];

fn nearest_existing_ancestor(path: &Path) -> Option<PathBuf> {
    let mut cur = Some(path);
    while let Some(p) = cur {
        if p.exists() {
            return Some(p.to_path_buf());
        }
        cur = p.parent();
    }
    None
}

/// Detect whether `path` resides on a remote/network filesystem mount (e.g. SMB, NFS,
/// AFP, WebDAV, CIFS, SSHFS), returning the lowercase filesystem name when remote.
pub fn network_fs_type_for_path(path: &Path) -> Option<String> {
    let raw = path.to_string_lossy();
    if raw.starts_with("\\\\") || raw.starts_with("//") {
        return Some("unc".to_string());
    }

    #[cfg(target_os = "macos")]
    {
        use std::ffi::{CStr, CString};
        use std::os::unix::ffi::OsStrExt;

        let anchor = nearest_existing_ancestor(path)?;
        let c_path = CString::new(anchor.as_os_str().as_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(c_path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        let fs_name = unsafe {
            CStr::from_ptr(st.f_fstypename.as_ptr())
                .to_string_lossy()
                .trim()
                .to_ascii_lowercase()
        };
        if NETWORK_FS_TYPES.contains(&fs_name.as_str()) {
            return Some(fs_name);
        }
        if (st.f_flags & (libc::MNT_LOCAL as u32)) == 0 {
            return Some(if fs_name.is_empty() {
                "remote".to_string()
            } else {
                fs_name
            });
        }
        None
    }

    #[cfg(target_os = "linux")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;

        let anchor = nearest_existing_ancestor(path)?;
        let c_path = CString::new(anchor.as_os_str().as_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(c_path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        let magic = st.f_type as u64;
        return match magic {
            0x6969 => Some("nfs".to_string()),
            0x517B => Some("smbfs".to_string()),
            0xFE534D42 => Some("smb2".to_string()),
            0xFF534D42 => Some("cifs".to_string()),
            _ => None,
        };
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

/// Return a human-readable rejection reason if `path` is unsafe for `STATE_DIR`
/// (SQLite WAL catalogs, mmap vector indexes, POSIX flock locks, and derived caches),
/// i.e. it resides on a cloud-synced directory or a remote/network filesystem mount.
pub fn unsafe_local_state_dir_reason(path: &Path) -> Option<String> {
    if let Some(provider) = cloud_provider_for_path(path) {
        return Some(format!("cloud-synced directory ({provider})"));
    }
    if let Some(fs_type) = network_fs_type_for_path(path) {
        return Some(format!("network volume ({fs_type})"));
    }
    None
}

/// Expand `~` and validate a `TROVE_STATE_DIR` override path.
/// Returns `None` (with a one-shot stderr warning) if empty or pointing to a cloud-synced
/// directory or network volume so callers safely fall back to the local default `STATE_DIR`.
pub fn resolve_safe_state_dir_override(raw: &str) -> Option<PathBuf> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let candidate = if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            PathBuf::from(home).join(rest)
        } else {
            PathBuf::from(trimmed)
        }
    } else if trimmed == "~" {
        if let Ok(home) = std::env::var("HOME") {
            PathBuf::from(home)
        } else {
            PathBuf::from(trimmed)
        }
    } else {
        PathBuf::from(trimmed)
    };

    if let Some(reason) = unsafe_local_state_dir_reason(&candidate) {
        static WARNED: OnceLock<Mutex<HashSet<PathBuf>>> = OnceLock::new();
        let set = WARNED.get_or_init(|| Mutex::new(HashSet::new()));
        let first_time = set
            .lock()
            .map(|mut g| g.insert(candidate.clone()))
            .unwrap_or(true);
        if first_time {
            eprintln!(
                "[trove] Refusing unsafe TROVE_STATE_DIR on {} ({}); falling back to local state dir.",
                reason,
                candidate.display()
            );
        }
        return None;
    }
    Some(candidate)
}

pub(crate) fn path_dev_ino(path: &Path) -> (Option<i64>, Option<i64>) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        match fs::metadata(path) {
            Ok(md) => (Some(md.dev() as i64), Some(md.ino() as i64)),
            Err(_) => (None, None),
        }
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        (None, None)
    }
}

pub(crate) fn stat_db_file_info(db_path: &Path) -> (Option<i64>, Option<i64>, Option<i64>) {
    let Ok(md) = fs::symlink_metadata(db_path) else {
        return (None, None, None);
    };
    let mtime_ms = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64), mtime_ms)
    }
    #[cfg(not(unix))]
    {
        (None, None, mtime_ms)
    }
}

/// Read SQLite's persistent 4-byte `file_change_counter` at offset 24..28 of the DB header.
/// Skips cloud-evicted (`SF_DATALESS` / `.icloud`) files without triggering download.
pub(crate) fn read_sqlite_change_counter(db_path: &Path) -> Option<u32> {
    if is_cloud_evicted_path(db_path) {
        return None;
    }
    use std::io::Read;
    let mut f = fs::File::open(db_path).ok()?;
    let mut hdr = [0u8; 28];
    f.read_exact(&mut hdr).ok()?;
    if &hdr[0..16] != b"SQLite format 3\0" {
        return None;
    }
    Some(u32::from_be_bytes([hdr[24], hdr[25], hdr[26], hdr[27]]))
}

pub(crate) fn query_data_version(conn: &Connection) -> i64 {
    conn.query_row("PRAGMA data_version", [], |r| r.get::<_, i64>(0))
        .unwrap_or(0)
}

pub(crate) fn parse_last_writer_from_meta(
    meta: &HashMap<String, String>,
) -> (Option<String>, Option<String>, Option<i64>) {
    let dev = meta
        .get("last_writer_device_id")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let host = meta
        .get("last_writer_host")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let ts = meta
        .get("last_writer_ts_ms")
        .and_then(|s| s.trim().parse::<i64>().ok());
    (dev, host, ts)
}

impl Store {
    /// Run `PRAGMA wal_checkpoint(TRUNCATE | PASSIVE)` to fold WAL frames into the main DB.
    pub fn checkpoint(&self, truncate: bool) -> StoreResult<CheckpointStats> {
        self.ensure_not_conflicted()?;
        let sql = if truncate {
            "PRAGMA wal_checkpoint(TRUNCATE)"
        } else {
            "PRAGMA wal_checkpoint(PASSIVE)"
        };
        let stats = self.conn.query_row(sql, [], |row| {
            Ok(CheckpointStats {
                busy: row.get(0)?,
                log_frames: row.get(1)?,
                checkpointed_frames: row.get(2)?,
            })
        })?;
        Ok(stats)
    }

    /// Toggle Sync-Safe Mode (`DELETE` single-file journal for iCloud / Syncthing) vs `WAL`.
    /// Always enforces `fullfsync=OFF; checkpoint_fullfsync=OFF;`.
    pub fn set_sync_safe_mode(&mut self, enabled: bool) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val = if enabled { "1" } else { "0" };
        if enabled {
            // 1. Fold all WAL frames into catalog.sqlite and truncate the WAL file.
            let _ = self.checkpoint(true);
            // 2. Switch to DELETE journal mode (still fullfsync=OFF; checkpoint_fullfsync=OFF;).
            self.conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            // 3. Persist setting in library_meta (DELETE rollback journal disappears on commit).
            self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![val],
            )?;
            // 4. Clean up any residual 0-byte -wal or -shm files left over from prior WAL mode.
            let mode_now: String = self
                .conn
                .query_row("PRAGMA journal_mode", [], |r| r.get(0))
                .unwrap_or_default();
            if mode_now.eq_ignore_ascii_case("delete") {
                let mut wal_os = self.db_path.as_os_str().to_os_string();
                wal_os.push("-wal");
                let wal_p = PathBuf::from(wal_os);
                if wal_p.metadata().map(|m| m.len() == 0).unwrap_or(false) {
                    let _ = fs::remove_file(&wal_p);
                }
                let mut shm_os = self.db_path.as_os_str().to_os_string();
                shm_os.push("-shm");
                let shm_p = PathBuf::from(shm_os);
                if shm_p.exists() {
                    let _ = fs::remove_file(&shm_p);
                }
            }
        } else {
            self.conn.execute_batch(INIT_PRAGMAS_WAL)?;
            self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![val],
            )?;
            self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('sync_safe_mode_explicit', '1')
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [],
            )?;
        }
        self.sync_safe_mode = enabled;
        self.refresh_file_fingerprint();
        Ok(())
    }

    /// Return current XMP sidecar sync mode (`Off`, `Read`, or `ReadWrite`).
    pub fn xmp_mode(&self) -> XmpMode {
        self.xmp_mode
    }

    /// Persist XMP sidecar sync mode (`'off'` | `'read'` | `'readwrite'`) to
    /// `in_place_roots.xmp_mode` (all roots) and `library_meta['xmp_mode']`.
    pub fn set_xmp_mode(&mut self, mode: XmpMode) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val = mode.as_str();
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute("UPDATE in_place_roots SET xmp_mode = ?1", params![val])?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('xmp_mode', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![val],
        )?;
        tx.commit()?;
        self.xmp_mode = mode;
        self.refresh_file_fingerprint();
        Ok(())
    }

    /// Returns `true` when the store is online, not suspended, not forward-compat read-only,
    /// not network-mount read-only, and free of cloud-sync conflict locks.
    pub fn is_writable(&self) -> bool {
        !self.offline
            && !self.suspended
            && !self.forward_compat_readonly
            && !self.network_mount_readonly
            && self.sync_conflict_files.is_empty()
    }

    /// Returns `true` when the library was created by a newer schema version (`> SCHEMA_VERSION`)
    /// with `min_reader_schema <= SCHEMA_VERSION` and was downgraded to read-only preview mode.
    pub fn is_forward_compat_readonly(&self) -> bool {
        self.forward_compat_readonly
    }

    /// Returns `true` when a Managed `.trovelib` resides on a network mount (or has
    /// `library_meta['net_profile'] == 'on'`) and was forced into strict read-only protection.
    pub fn is_network_mount_readonly(&self) -> bool {
        self.network_mount_readonly
    }

    /// Observe profile updates by other writers without opening a second SQLite handle.
    /// Only reuse the connection while the path still names the catalog we opened.
    pub fn managed_network_readonly_now(&self) -> bool {
        if self.network_mount_readonly || managed_on_network(&self.root_dir, &self.db_path) {
            return true;
        }
        let (dev, ino, _) = stat_db_file_info(&self.db_path);
        if self.suspended || ino.is_none() || (dev, ino) != (self.last_seen_dev, self.last_seen_ino) {
            return peek_net_profile_readonly(&self.db_path) == NetProfile::On;
        }
        !is_file_dataless(&self.db_path) && load_net_profile_from_conn(&self.conn) == NetProfile::On
    }

    /// Return the current user-tunable network profile (`auto | on | off`).
    pub fn net_profile(&self) -> NetProfile {
        self.net_profile
    }

    /// Persist `library_meta['net_profile']` (`"auto" | "on" | "off"`).
    ///
    /// For Managed `.trovelib` libraries, setting `NetProfile::On` immediately locks the open
    /// connection to `network_mount_readonly = true` + `PRAGMA query_only = ON` so subsequent
    /// writes are refused without needing a reopen.
    pub fn set_net_profile(&mut self, profile: NetProfile) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val = profile.as_str();
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![NET_PROFILE_META_KEY, val],
        )?;
        tx.commit()?;
        self.net_profile = profile;
        if self.mode == StoreMode::Managed && profile == NetProfile::On {
            self.network_mount_readonly = true;
            let _ = self.conn.execute_batch(READONLY_CONFLICT_PRAGMAS);
        }
        self.refresh_file_fingerprint();
        Ok(())
    }

    /// Returns `true` when the SQLite OS file descriptor is currently closed for cloud coordination.
    pub fn is_suspended(&self) -> bool {
        self.suspended
    }

    /// Return the current SQLite `PRAGMA data_version` (or last captured version while suspended).
    pub fn data_version(&self) -> i64 {
        if self.suspended {
            self.last_seen_data_version
        } else {
            query_data_version(&self.conn)
        }
    }

    /// Register runtime device identity in memory (zero DB writes; persisted to `library_meta`
    /// only when an actual write transaction commits).
    pub fn set_device_info(&mut self, device_id: Option<String>, host_name: Option<String>) {
        self.device_id = device_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        self.device_host = host_name
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
    }

    pub fn device_info(&self) -> (Option<&str>, Option<&str>) {
        (self.device_id.as_deref(), self.device_host.as_deref())
    }

    pub fn last_writer_info(&self) -> (Option<String>, Option<String>, Option<i64>) {
        (
            self.last_writer_device.clone(),
            self.last_writer_host.clone(),
            self.last_writer_ts_ms,
        )
    }

    pub(crate) fn refresh_file_fingerprint(&mut self) {
        if self.suspended {
            return;
        }
        let (dev, ino, mtime_ms) = stat_db_file_info(&self.db_path);
        self.last_seen_dev = dev;
        self.last_seen_ino = ino;
        self.last_seen_mtime_ms = mtime_ms;
        self.last_seen_change_counter = read_sqlite_change_counter(&self.db_path);
        self.last_seen_data_version = query_data_version(&self.conn);
    }

    /// Record `last_writer_device_id`, `last_writer_host`, `last_writer_ts_ms` inside an open
    /// write transaction when runtime device info has been registered. No-op when unset.
    pub(crate) fn record_last_writer_in_tx(
        tx: &rusqlite::Transaction<'_>,
        device_id: Option<&str>,
        device_host: Option<&str>,
        ts_ms: i64,
    ) -> StoreResult<()> {
        if device_id.is_none() && device_host.is_none() {
            return Ok(());
        }
        let mut stmt = tx.prepare_cached(
            "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        )?;
        if let Some(dev) = device_id {
            stmt.execute(params!["last_writer_device_id", dev])?;
        }
        if let Some(host) = device_host {
            stmt.execute(params!["last_writer_host", host])?;
        }
        stmt.execute(params!["last_writer_ts_ms", ts_ms.to_string()])?;
        Ok(())
    }

    /// Update in-memory file fingerprint and cached last-writer fields after a local write commits.
    pub(crate) fn note_local_write_committed(&mut self, ts_ms: i64) {
        if self.device_id.is_some() || self.device_host.is_some() {
            if let Some(ref d) = self.device_id {
                self.last_writer_device = Some(d.clone());
            }
            if let Some(ref h) = self.device_host {
                self.last_writer_host = Some(h.clone());
            }
            self.last_writer_ts_ms = Some(ts_ms);
        }
        self.refresh_file_fingerprint();
    }

    /// Best-effort write of `last_writer_*` metadata after a standalone statement mutation
    /// (no-op on disk when device info is unset; always refreshes local file fingerprint).
    pub(crate) fn record_last_writer_best_effort(&mut self, ts_ms: i64) {
        if !self.suspended && self.is_writable() && (self.device_id.is_some() || self.device_host.is_some()) {
            if let Some(ref dev) = self.device_id {
                let _ = self.conn.execute(
                    "INSERT INTO library_meta (key, value) VALUES ('last_writer_device_id', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    params![dev],
                );
            }
            if let Some(ref host) = self.device_host {
                let _ = self.conn.execute(
                    "INSERT INTO library_meta (key, value) VALUES ('last_writer_host', ?1)
                     ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    params![host],
                );
            }
            let _ = self.conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('last_writer_ts_ms', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![ts_ms.to_string()],
            );
        }
        self.note_local_write_committed(ts_ms);
    }

    fn conflict_scan_dirs(&self) -> Vec<PathBuf> {
        if self.mode == StoreMode::InPlace {
            // In-Place iron law: NEVER scan or mutate files inside `self.root_dir`;
            // only scan the out-of-library `STATE_DIR/inplace/<id>/` catalog directory.
            return self
                .db_path
                .parent()
                .map(|p| vec![p.to_path_buf()])
                .unwrap_or_default();
        }
        let mut dirs = Vec::with_capacity(2);
        dirs.push(self.root_dir.clone());
        if let Some(p) = self.db_path.parent() {
            if p != self.root_dir.as_path() {
                dirs.push(p.to_path_buf());
            }
        }
        dirs
    }

    /// Suspend SQLite file access cleanly for cloud coordination (`NSFilePresenter` relinquish):
    /// checkpoints WAL if active, captures `(dev, ino, mtime_ms, data_version, file_change_counter)`,
    /// and swaps `self.conn` with an in-memory dummy connection so the OS fd on `catalog.sqlite` is
    /// released immediately while the in-memory `Library` remains readable.
    pub fn suspend(&mut self) -> StoreResult<SuspendSnapshot> {
        if self.suspended {
            if let Some(ref snap) = self.suspend_snapshot {
                return Ok(snap.clone());
            }
        }
        if !self.sync_safe_mode
            && !self.offline
            && !self.forward_compat_readonly
            && !self.network_mount_readonly
            && self.sync_conflict_files.is_empty()
        {
            let _ = self.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        let (dev, ino, mtime_ms) = stat_db_file_info(&self.db_path);
        let cc = read_sqlite_change_counter(&self.db_path);
        let dv = query_data_version(&self.conn);
        let snap = SuspendSnapshot {
            db_path: self.db_path.to_string_lossy().into_owned(),
            dev,
            ino,
            mtime_ms,
            data_version: dv,
            file_change_counter: cc,
        };
        let dummy = Connection::open_in_memory()?;
        let old_conn = std::mem::replace(&mut self.conn, dummy);
        drop(old_conn);
        self.suspended = true;
        self.last_seen_dev = dev;
        self.last_seen_ino = ino;
        self.last_seen_mtime_ms = mtime_ms;
        self.last_seen_change_counter = cc;
        self.last_seen_data_version = dv;
        self.suspend_snapshot = Some(snap.clone());
        Ok(snap)
    }

    /// Reopen `catalog.sqlite` after suspension (or external change), respecting `sync_safe_mode`,
    /// re-scanning cloud conflict copies, and reporting whether the underlying inode or DB content changed.
    pub fn resume(&mut self) -> StoreResult<ResumeOutcome> {
        if !self.db_path.is_file() {
            return Err(StoreError::NotFound(format!(
                "catalog database unavailable for resume: {}",
                self.db_path.display()
            )));
        }
        if is_cloud_evicted_path(&self.db_path) {
            return Err(StoreError::Io(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                format!(
                    "catalog database is cloud-evicted (dataless), hydrate before resume: {}",
                    self.db_path.display()
                ),
            )));
        }
        let prev_dev = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.dev)
            .unwrap_or(self.last_seen_dev);
        let prev_ino = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.ino)
            .unwrap_or(self.last_seen_ino);
        let prev_mtime = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.mtime_ms)
            .unwrap_or(self.last_seen_mtime_ms);
        let prev_cc = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.file_change_counter)
            .unwrap_or(self.last_seen_change_counter);
        let prev_dv = self
            .suspend_snapshot
            .as_ref()
            .map(|s| s.data_version)
            .unwrap_or(self.last_seen_data_version);

        // Close any still-open handle first so we see a fresh file descriptor if replaced.
        if !self.suspended {
            let dummy = Connection::open_in_memory()?;
            let old_conn = std::mem::replace(&mut self.conn, dummy);
            drop(old_conn);
            self.suspended = true;
        }

        // Capture on-disk identity BEFORE reopening so our own connection pragmas never skew detection.
        let (new_dev, new_ino, new_mtime) = stat_db_file_info(&self.db_path);
        let new_cc = read_sqlite_change_counter(&self.db_path);

        let scan_dirs = self.conflict_scan_dirs();
        let scan_refs: Vec<&Path> = scan_dirs.iter().map(PathBuf::as_path).collect();
        let conflicts = scan_sync_conflicts_in_dirs(&scan_refs);

        let managed_net_ro = self.mode == StoreMode::Managed
            && (self.network_mount_readonly
                || is_network_mount(&self.root_dir)
                || is_network_mount(&self.db_path)
                || peek_net_profile_readonly(&self.db_path) == NetProfile::On);

        let (conn, forward_compat_readonly, network_mount_readonly) = if managed_net_ro {
            let (c, fc) = open_connection_network_readonly_with_hint(&self.db_path, None)?;
            (c, fc || self.forward_compat_readonly, true)
        } else if !conflicts.is_empty() || self.forward_compat_readonly {
            let (c, fc) = open_connection_conflict_readonly_with_hint(&self.db_path, None)?;
            (c, fc || self.forward_compat_readonly, false)
        } else {
            let c = Connection::open_with_flags(&self.db_path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            c.execute_batch(COMMON_SAFE_PRAGMAS)?;
            let outcome = check_or_migrate_schema_with_hint(&c, Some(&self.db_path), None, None)?;
            let fc = matches!(outcome, SchemaCheckOutcome::ForwardCompatReadOnly { .. });
            (c, fc, false)
        };

        let meta = load_meta_map(&conn)?;
        let sync_safe = meta
            .get("sync_safe_mode")
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        if conflicts.is_empty() && !forward_compat_readonly && !network_mount_readonly {
            if sync_safe {
                conn.execute_batch(SYNC_SAFE_PRAGMAS)?;
            } else {
                conn.execute_batch(INIT_PRAGMAS_WAL)?;
            }
        }
        self.forward_compat_readonly = forward_compat_readonly;
        self.network_mount_readonly = network_mount_readonly;
        self.net_profile = load_net_profile_from_meta(&meta);
        let xmp_mode = load_store_xmp_mode(&conn, self.mode, &meta);
        let fts_enabled = detect_fts_table(&conn);
        let (lw_dev, lw_host, lw_ts) = parse_last_writer_from_meta(&meta);
        let new_dv = query_data_version(&conn);

        let inode_changed =
            (prev_ino.is_some() && new_ino != prev_ino) || (prev_dev.is_some() && new_dev != prev_dev);
        let cc_changed = prev_cc.is_some() && new_cc.is_some() && new_cc != prev_cc;
        let mtime_changed = prev_mtime.is_some() && new_mtime != prev_mtime;
        // Note: `PRAGMA data_version` resets to 1 on a newly opened connection; rely on
        // persistent SQLite `file_change_counter` + `mtime_ms` (and inode) across reopen!
        let data_version_changed =
            cc_changed || mtime_changed || (new_dv > 1 && new_dv != prev_dv);

        self.conn = conn;
        self.sync_safe_mode = sync_safe;
        self.sync_conflict_files = conflicts.clone();
        self.xmp_mode = xmp_mode;
        self.fts_enabled = fts_enabled;
        self.last_writer_device = lw_dev;
        self.last_writer_host = lw_host;
        self.last_writer_ts_ms = lw_ts;
        self.suspended = false;
        self.suspend_snapshot = None;
        self.refresh_file_fingerprint();

        Ok(ResumeOutcome {
            resumed: true,
            inode_changed,
            data_version_changed,
            has_sync_conflict: !conflicts.is_empty(),
            conflict_files: conflicts,
            data_version: new_dv,
        })
    }

    /// Check whether `catalog.sqlite` was replaced (new inode) or externally modified
    /// (`PRAGMA data_version` / SQLite `file_change_counter` / `mtime_ms`) without reopening.
    pub fn check_external_change(&self) -> StoreResult<ExternalChangeStatus> {
        let (cur_dev, cur_ino, cur_mtime) = stat_db_file_info(&self.db_path);
        let cur_cc = read_sqlite_change_counter(&self.db_path);
        let cur_dv = if self.suspended {
            self.last_seen_data_version
        } else {
            query_data_version(&self.conn)
        };
        let inode_changed = (self.last_seen_ino.is_some() && cur_ino != self.last_seen_ino)
            || (self.last_seen_dev.is_some() && cur_dev != self.last_seen_dev);
        let dv_changed = (!self.suspended && cur_dv != self.last_seen_data_version)
            || (self.last_seen_change_counter.is_some()
                && cur_cc.is_some()
                && cur_cc != self.last_seen_change_counter)
            || (self.last_seen_mtime_ms.is_some() && cur_mtime != self.last_seen_mtime_ms);
        Ok(ExternalChangeStatus {
            changed: inode_changed || dv_changed,
            inode_changed,
            data_version_changed: dv_changed,
            suspended: self.suspended,
            data_version: cur_dv,
            ino: cur_ino,
            mtime_ms: cur_mtime,
        })
    }
}

#[cfg(test)]
mod state_dir_guard_tests {
    use super::*;

    #[test]
    fn local_state_dir_guard_accepts_local_and_rejects_cloud_or_unc() {
        let local = std::env::temp_dir().join("trove-state-guard-local-test");
        assert_eq!(
            unsafe_local_state_dir_reason(&local),
            None,
            "local temp dir must be accepted for STATE_DIR"
        );
        assert_eq!(
            resolve_safe_state_dir_override(&local.to_string_lossy()),
            Some(local)
        );

        let cloud_icloud = PathBuf::from("/Users/test/Library/Mobile Documents/com~apple~CloudDocs/TroveState");
        assert!(
            unsafe_local_state_dir_reason(&cloud_icloud)
                .as_deref()
                .unwrap_or("")
                .contains("icloud"),
            "iCloud Mobile Documents path must be rejected"
        );
        assert_eq!(
            resolve_safe_state_dir_override(&cloud_icloud.to_string_lossy()),
            None
        );

        let unc = Path::new("//nas.local/share/trove-state");
        assert!(
            unsafe_local_state_dir_reason(unc)
                .as_deref()
                .unwrap_or("")
                .contains("unc"),
            "UNC path must be rejected"
        );
        assert_eq!(resolve_safe_state_dir_override("//nas.local/share/trove-state"), None);
    }

    #[test]
    fn sanitize_mount_from_and_network_identity_are_deterministic_and_strip_credentials() {
        assert_eq!(sanitize_mount_from("//user:pass@nas/s"), "//nas/s");
        assert_eq!(sanitize_mount_from("//nas/s"), "//nas/s");
        assert_eq!(sanitize_mount_from("//user:pass@NAS.LOCAL/s/"), "//nas.local/s");
        assert_eq!(sanitize_mount_from("//alice:p@ssword@NAS.LOCAL/s///"), "//nas.local/s");
        assert_eq!(
            sanitize_mount_from("https://admin:s3cr3t@DAV.Example.COM:5006/share/"),
            "https://dav.example.com:5006/share"
        );
        assert_eq!(sanitize_mount_from("user@NAS.LOCAL:/volume1/media/"), "nas.local:/volume1/media");
        assert_eq!(sanitize_mount_from("/dev/disk3s1s1"), "/dev/disk3s1s1");
        assert_eq!(sanitize_mount_from("/"), "/");

        let with_creds = VolumeMountInfo {
            is_local: false,
            is_network: true,
            fs_type: "smbfs".to_string(),
            mount_point: PathBuf::from("/Volumes/Share"),
            mount_from_sanitized: sanitize_mount_from("//user:pass@NAS/s/"),
        };
        let without_creds = VolumeMountInfo {
            is_local: false,
            is_network: true,
            fs_type: "SMBFS".to_string(),
            mount_point: PathBuf::from("/Volumes/Share-1"),
            mount_from_sanitized: sanitize_mount_from("//nas/s"),
        };
        let id_a = network_volume_identity(&with_creds).expect("network identity");
        let id_b = network_volume_identity(&without_creds).expect("network identity");
        assert_eq!(id_a, id_b, "identity must be identical regardless of credentials/case/slash");
        assert!(id_a.starts_with("netvol:smbfs:"), "unexpected prefix: {id_a}");
        assert_eq!(
            id_a.len(),
            "netvol:smbfs:".len() + 16,
            "expected 16 hex chars: {id_a}"
        );
        assert!(!id_a.contains("user") && !id_a.contains("pass"));

        // Even if caller passes an unsanitized mount_from directly into VolumeMountInfo,
        // `network_volume_identity` sanitizes defensively.
        let raw_unsanitized = VolumeMountInfo {
            is_local: false,
            is_network: true,
            fs_type: "smbfs".to_string(),
            mount_point: PathBuf::from("/Volumes/Share"),
            mount_from_sanitized: "//secretuser:secretpass@nas/s/".to_string(),
        };
        assert_eq!(network_volume_identity(&raw_unsanitized), Some(id_a));

        // Local volumes never emit a netvol:* identity.
        let local_info = VolumeMountInfo {
            is_local: true,
            is_network: false,
            fs_type: "apfs".to_string(),
            mount_point: PathBuf::from("/"),
            mount_from_sanitized: "/dev/disk3s1s1".to_string(),
        };
        assert_eq!(network_volume_identity(&local_info), None);
    }

    #[test]
    fn volume_mount_info_classifies_local_temp_dir() {
        let tmp = std::env::temp_dir();
        let info = volume_mount_info(&tmp).expect("temp_dir must have VolumeMountInfo");
        assert!(info.is_local, "temp_dir should be local: {info:?}");
        assert!(!info.is_network, "temp_dir should not be network: {info:?}");
        assert!(!info.fs_type.is_empty());
        assert!(!is_network_mount(&tmp));
    }

    #[test]
    fn managed_network_guardrail_refuses_create_and_opens_strictly_readonly_with_net_profile_on() {
        let nanos = std::time::SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "trove_netvol_guardrail_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&root).unwrap();

        // 1. Creation guardrail refuses network mounts & NetProfile::On with bilingual message.
        let fake_smb = VolumeMountInfo {
            is_local: false,
            is_network: true,
            fs_type: "smbfs".to_string(),
            mount_point: PathBuf::from("/Volumes/NAS"),
            mount_from_sanitized: "//nas/media".to_string(),
        };
        let err_smb = validate_managed_create_mount_info(
            Some(&fake_smb),
            NetProfile::Auto,
            Path::new("/Volumes/NAS/Demo.trovelib"),
        )
        .unwrap_err();
        let msg = err_smb.to_string();
        assert!(msg.contains("smbfs") && msg.contains("In-Place"), "msg={msg}");

        let err_prof = validate_managed_create_mount_info(
            None,
            NetProfile::On,
            &root.join("Forced.trovelib"),
        )
        .unwrap_err();
        assert!(err_prof.to_string().contains("In-Place"));

        // 2. Create a local Managed .trovelib, set net_profile=on, verify immediate & reopened RO.
        let lib_path = root.join("GuardTest.trovelib");
        let mut store = Store::create_managed(&lib_path, "GuardTest").unwrap();
        assert!(store.is_writable());
        assert!(!store.is_network_mount_readonly());
        assert_eq!(store.net_profile(), NetProfile::Auto);

        store.set_net_profile(NetProfile::On).unwrap();
        assert_eq!(store.net_profile(), NetProfile::On);
        assert!(store.is_network_mount_readonly());
        assert!(!store.is_writable());
        assert!(
            store.set_sync_safe_mode(true).is_err(),
            "writes must be refused once network_mount_readonly is active"
        );
        drop(store);

        // Capture catalog bytes before reopening to verify zero disk writes on open_managed,
        // and chmod 0444 (read-only) to prove open_managed + resume NEVER touch SQLITE_OPEN_READ_WRITE
        // or create WAL/SHM files when `net_profile = on`.
        let db_path = lib_path.join("catalog.sqlite");
        let before_bytes = fs::read(&db_path).unwrap();
        let before_cc = read_sqlite_change_counter(&db_path);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&db_path, fs::Permissions::from_mode(0o444)).unwrap();
            fs::set_permissions(&lib_path, fs::Permissions::from_mode(0o555)).unwrap();
        }

        // Probe must report writable=false and is_network_mount=true for net_profile=on.
        let probe = crate::probe_library(&lib_path, None);
        assert!(probe.is_network_mount);
        assert!(!probe.writable);
        assert!(probe.mount_fs_type.is_some());

        // Reopen via Store::open_managed on 0444/0555 -> strictly read-only, PRAGMA query_only=ON, zero writes.
        let mut ro_store = Store::open_managed(&lib_path).unwrap();
        assert!(ro_store.is_network_mount_readonly());
        assert!(!ro_store.is_writable());
        assert_eq!(ro_store.net_profile(), NetProfile::On);
        let qonly: i64 = ro_store
            .conn
            .query_row("PRAGMA query_only", [], |r| r.get(0))
            .unwrap();
        assert_eq!(qonly, 1, "PRAGMA query_only must be ON");
        assert!(ro_store.set_sync_safe_mode(true).is_err());

        // Suspend + resume on 0444/0555 MUST preserve network_mount_readonly and never reopen RW.
        let _snap = ro_store.suspend().unwrap();
        let resumed = ro_store.resume().unwrap();
        assert!(resumed.resumed);
        assert!(ro_store.is_network_mount_readonly());
        assert!(!ro_store.is_writable());
        let qonly2: i64 = ro_store
            .conn
            .query_row("PRAGMA query_only", [], |r| r.get(0))
            .unwrap();
        assert_eq!(qonly2, 1, "PRAGMA query_only must stay ON after resume");
        drop(ro_store);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&lib_path, fs::Permissions::from_mode(0o755)).unwrap();
            fs::set_permissions(&db_path, fs::Permissions::from_mode(0o644)).unwrap();
        }
        assert_eq!(read_sqlite_change_counter(&db_path), before_cc);
        assert_eq!(fs::read(&db_path).unwrap(), before_bytes);
        let _ = fs::remove_dir_all(&root);
    }
}
