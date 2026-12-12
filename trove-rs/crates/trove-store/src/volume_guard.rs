//! Local high-speed storage guard for SQLite catalogs, vector indexes, and thumbnail caches.
//!
//! Enforces the architectural rule that `STATE_DIR` (SQLite WAL databases, `VecIndex` mmap files,
//! L0/L1 thumbnail caches, and lock files) must reside on a local filesystem — never on an SMB/NFS/
//! WebDAV network mount or cloud-synced directory where POSIX locking or sync conflicts can corrupt
//! databases or stall the UI on network drops.

use crate::{cloud_provider_for_path, StoreError, StoreResult};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// Classification of the backing volume hosting a filesystem path.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum VolumeLocality {
    /// Local high-speed storage (APFS / HFS+ / ext4 / NTFS local drive).
    Local,
    /// Network filesystem mount (SMB, NFS, AFP, WebDAV, CIFS, SSHFS, UNC share, etc.).
    NetworkMount { fs_type: String },
    /// Cloud-synced folder (iCloud Drive, Dropbox, OneDrive, Google Drive, Syncthing, etc.).
    CloudSynced { provider: String },
}

impl VolumeLocality {
    pub fn is_safe_for_local_state(&self) -> bool {
        matches!(self, Self::Local)
    }

    pub fn is_network_mount(&self) -> bool {
        matches!(self, Self::NetworkMount { .. })
    }
}

/// Known remote/network filesystem type names reported by macOS/BSD `statfs.f_fstypename`.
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

/// Detect whether `path` resides on a network filesystem mount, returning the lowercase filesystem
/// type name (e.g. `"smbfs"`, `"nfs"`, `"webdav"`, `"unc"`) when remote.
pub fn network_fs_type_for_path(path: &Path) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::{CStr, CString};
        use std::os::unix::ffi::OsStrExt;

        let anchor = nearest_existing_ancestor(path)?;
        let c_path = CString::new(anchor.as_os_str().as_bytes()).ok()?;
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::statfs(c_path.as_ptr(), &mut st) };
        if rc != 0 {
            return None;
        }
        let fs_name = unsafe {
            CStr::from_ptr(st.f_fstypename.as_ptr())
                .to_string_lossy()
                .trim()
                .to_ascii_lowercase()
        };
        if NETWORK_FS_TYPES.iter().any(|t| *t == fs_name) {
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
        let rc = unsafe { libc::statfs(c_path.as_ptr(), &mut st) };
        if rc != 0 {
            return None;
        }
        // Standard Linux statfs magic numbers for SMB/CIFS/NFS/9P.
        let magic = st.f_type as u64;
        return match magic {
            0x517B => Some("smbfs".to_string()),
            0xFF534D42 | 0xFE534D42 => Some("cifs".to_string()),
            0x6969 => Some("nfs".to_string()),
            0x01021997 => Some("9p".to_string()),
            _ => None,
        };
    }

    #[cfg(target_os = "windows")]
    {
        let s = path.to_string_lossy();
        if s.starts_with(r"\\") || s.starts_with("//") {
            return Some("unc".to_string());
        }
        None
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = path;
        None
    }
}

/// Classify whether `path` is backed by local high-speed storage, a network mount, or a
/// cloud-synced directory.
pub fn classify_volume_locality(path: &Path) -> VolumeLocality {
    if let Some(fs_type) = network_fs_type_for_path(path) {
        return VolumeLocality::NetworkMount { fs_type };
    }
    if let Some(provider) = cloud_provider_for_path(path) {
        return VolumeLocality::CloudSynced {
            provider: provider.to_string(),
        };
    }
    VolumeLocality::Local
}

/// Convenience helper returning `true` when `path` resides on a remote network mount (SMB/NFS/etc.).
pub fn is_network_volume(path: &Path) -> bool {
    network_fs_type_for_path(path).is_some()
}

/// Enforce that a directory designated for SQLite catalogs, `VecIndex` mmap stores, or thumbnail
/// caches (`STATE_DIR`) resides on local non-cloud storage.
pub fn ensure_local_state_dir(path: &Path) -> StoreResult<()> {
    match classify_volume_locality(path) {
        VolumeLocality::Local => Ok(()),
        VolumeLocality::NetworkMount { fs_type } => Err(StoreError::InvalidArgument(format!(
            "STATE_DIR 不允许配置在网络卷（{fs_type}）上：{}。请将索引与缓存保持在本机高速盘，仅以冷源方式挂载 NAS/网络目录。",
            path.display()
        ))),
        VolumeLocality::CloudSynced { provider } => Err(StoreError::InvalidArgument(format!(
            "STATE_DIR 不允许配置在云同步目录（{provider}）中：{}。SQLite 与本地缓存必须落盘在本机非同步目录。",
            path.display()
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_temp_dir_is_classified_as_local_and_allowed() {
        let tmp = std::env::temp_dir().join("trove_volume_guard_local_test");
        assert_eq!(classify_volume_locality(&tmp), VolumeLocality::Local);
        assert!(ensure_local_state_dir(&tmp).is_ok());
    }

    #[test]
    fn cloud_synced_path_is_rejected_for_state_dir() {
        let icloud_like = PathBuf::from(
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/TroveState",
        );
        let loc = classify_volume_locality(&icloud_like);
        assert!(
            matches!(loc, VolumeLocality::CloudSynced { ref provider } if provider == "icloud"),
            "expected CloudSynced(icloud), got {loc:?}"
        );
        assert!(ensure_local_state_dir(&icloud_like).is_err());

        let cloud_storage = PathBuf::from("/Users/test/Library/CloudStorage/GoogleDrive-me/Trove");
        assert!(matches!(
            classify_volume_locality(&cloud_storage),
            VolumeLocality::CloudSynced { .. }
        ));
        assert!(ensure_local_state_dir(&cloud_storage).is_err());
    }

    #[test]
    fn locality_safety_helper_matches_variants() {
        assert!(VolumeLocality::Local.is_safe_for_local_state());
        assert!(
            !VolumeLocality::NetworkMount {
                fs_type: "smbfs".to_string()
            }
            .is_safe_for_local_state()
        );
        assert!(
            !VolumeLocality::CloudSynced {
                provider: "icloud".to_string()
            }
            .is_safe_for_local_state()
        );
    }
}
