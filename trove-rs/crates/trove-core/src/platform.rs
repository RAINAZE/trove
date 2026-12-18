//! Platform compatibility, path normalization (macOS NFC/NFD + APFS/NTFS case-insensitivity),
//! Finder reveal, and Eagle process detection — aligned with `src/eagle_platform.py`.

use rand::Rng;
use serde::{Deserialize, Serialize};
use sha1::{Digest, Sha1};
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::sync::{LazyLock, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

pub use trove_store::{
    cloud_provider_for_path, icloud_placeholder_path_for, is_cloud_evicted_path, is_file_dataless,
    parse_icloud_placeholder_name, MACOS_SF_DATALESS,
};

#[cfg(unix)]
use std::os::unix::fs::MetadataExt;

static CASE_INSENSITIVE_DEV_CACHE: LazyLock<Mutex<HashMap<u64, bool>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static REGISTRY_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct RegCacheKey {
    state_dir: PathBuf,
    norm_path: String,
    dev_ino: Option<(u64, u64)>,
}

#[derive(Debug, Clone)]
struct RegCacheVal {
    reg_mtime_ns: Option<i128>,
    reg_size: Option<u64>,
    identity: LibraryIdentity,
}

static REGISTRY_MEM_CACHE: LazyLock<Mutex<HashMap<RegCacheKey, RegCacheVal>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub fn is_junk_name(name: &str) -> bool {
    name == ".DS_Store" || name.starts_with("._") || name == "Thumbs.db" || name == "desktop.ini"
}

pub fn name_variants(name: &str) -> Vec<String> {
    if name.is_empty() || name.is_ascii() {
        return Vec::new();
    }
    let nfc: String = name.nfc().collect();
    let nfd: String = name.nfd().collect();
    let mut out = Vec::new();
    if nfc != name {
        out.push(nfc.clone());
    }
    if nfd != name && nfd != nfc {
        out.push(nfd);
    }
    out
}

/// Probe whether the filesystem hosting `path` is case-insensitive, cached by `st_dev`.
pub fn is_case_insensitive_fs(path: &Path) -> bool {
    #[cfg(target_os = "windows")]
    {
        let _ = path;
        return true;
    }
    #[cfg(not(target_os = "windows"))]
    {
        let mut cur = Some(path);
        let mut resolved = None;
        while let Some(p) = cur {
            if p.exists() {
                resolved = Some(p.to_path_buf());
                break;
            }
            cur = p.parent();
        }
        let Some(anchor) = resolved else {
            return cfg!(target_os = "macos");
        };
        #[cfg(unix)]
        {
            let Ok(meta) = fs::symlink_metadata(&anchor) else {
                return cfg!(target_os = "macos");
            };
            let dev = meta.dev();
            if let Ok(guard) = CASE_INSENSITIVE_DEV_CACHE.lock() {
                if let Some(&cached) = guard.get(&dev) {
                    return cached;
                }
            }
            // Look for an entry with alphabetic chars whose swapped-case name probes identity.
            let mut detected = None;
            let candidates = std::iter::once(anchor.clone())
                .chain(fs::read_dir(&anchor).ok().into_iter().flatten().filter_map(|e| e.ok().map(|x| x.path())));
            for cand in candidates.take(64) {
                let Some(fname) = cand.file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                if !fname.bytes().any(|b| b.is_ascii_alphabetic()) {
                    continue;
                }
                let swapped: String = fname
                    .chars()
                    .map(|c| {
                        if c.is_ascii_lowercase() {
                            c.to_ascii_uppercase()
                        } else if c.is_ascii_uppercase() {
                            c.to_ascii_lowercase()
                        } else {
                            c
                        }
                    })
                    .collect();
                if swapped == fname {
                    continue;
                }
                if let Some(parent) = cand.parent() {
                    let probe = parent.join(swapped);
                    let same = match (fs::symlink_metadata(&cand), fs::symlink_metadata(&probe)) {
                        (Ok(a), Ok(b)) => a.dev() == b.dev() && a.ino() == b.ino(),
                        _ => false,
                    };
                    detected = Some(same);
                    break;
                }
            }
            let res = detected.unwrap_or(cfg!(target_os = "macos"));
            if let Ok(mut guard) = CASE_INSENSITIVE_DEV_CACHE.lock() {
                guard.insert(dev, res);
            }
            res
        }
        #[cfg(not(unix))]
        {
            cfg!(target_os = "macos")
        }
    }
}

pub fn lexical_clean(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push(comp);
                }
            }
            _ => out.push(comp),
        }
    }
    out
}

/// Best-effort canonicalization that resolves symlinks in the deepest existing ancestor
/// (including dangling symlinks so they cannot bypass `path_is_inside`) even when trailing
/// segments do not yet exist, after lexically cleaning `.` and `..`.
pub fn canonicalize_best_effort(path: &Path) -> PathBuf {
    const MAX_SYMLINK_HOPS: usize = 40;
    let mut current = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map(|c| c.join(path))
            .unwrap_or_else(|_| path.to_path_buf())
    };
    for _ in 0..MAX_SYMLINK_HOPS {
        let cleaned = lexical_clean(&current);
        if let Ok(canon) = fs::canonicalize(&cleaned) {
            return canon;
        }
        let mut suffix: Vec<std::ffi::OsString> = Vec::new();
        let mut cur = cleaned.as_path();
        let mut followed_dangling = false;
        loop {
            match fs::symlink_metadata(cur) {
                Ok(md) if md.file_type().is_symlink() => {
                    if let Ok(target) = fs::read_link(cur) {
                        let mut next = if target.is_absolute() {
                            target
                        } else {
                            cur.parent().unwrap_or_else(|| Path::new("/")).join(target)
                        };
                        for seg in suffix.drain(..).rev() {
                            next.push(seg);
                        }
                        current = next;
                        followed_dangling = true;
                        break;
                    }
                }
                Ok(_) => break,
                Err(_) => {}
            }
            if let Some(name) = cur.file_name() {
                suffix.push(name.to_os_string());
            } else {
                break;
            }
            if let Some(p) = cur.parent() {
                cur = p;
            } else {
                break;
            }
        }
        if followed_dangling {
            continue;
        }
        let mut base = fs::canonicalize(cur).unwrap_or_else(|_| cur.to_path_buf());
        for seg in suffix.into_iter().rev() {
            base.push(seg);
        }
        return base;
    }
    lexical_clean(&current)
}

pub fn norm_path_str(path: &Path) -> String {
    let resolved = canonicalize_best_effort(path);
    let s = resolved.to_string_lossy();
    let nfc: String = if s.is_ascii() { s.into_owned() } else { s.nfc().collect() };
    let nfc = nfc.trim_end_matches('/').to_string();
    let nfc = if nfc.is_empty() { "/".to_string() } else { nfc };
    if is_case_insensitive_fs(&resolved) {
        nfc.to_lowercase()
    } else {
        nfc
    }
}

pub fn same_path(a: &Path, b: &Path) -> bool {
    norm_path_str(a) == norm_path_str(b)
}

pub fn path_is_inside(child: &Path, root: &Path) -> bool {
    let c = norm_path_str(child);
    let r = norm_path_str(root);
    if c == r {
        return true;
    }
    if r == "/" {
        return c.starts_with('/');
    }
    c.starts_with(&format!("{r}/"))
}

/// Fast NFC + optional case-folding check for a canonical kernel vnode path (e.g. macOS
/// `PROC_PIDFDVNODEPATHINFO`) against a pre-normalized `(lib_norm, lib_prefix)` pair.
pub fn vnode_path_is_inside_norm(
    raw_vnode_path: &str,
    lib_norm: &str,
    lib_prefix: &str,
    case_insensitive: bool,
) -> bool {
    if !raw_vnode_path.starts_with('/') {
        return false;
    }
    let nfc: String = if raw_vnode_path.is_ascii() {
        raw_vnode_path.to_string()
    } else {
        raw_vnode_path.nfc().collect()
    };
    let trimmed = nfc.trim_end_matches('/');
    if trimmed.is_empty() {
        return lib_norm == "/";
    }
    if case_insensitive {
        let low = trimmed.to_lowercase();
        low == lib_norm || low.starts_with(lib_prefix)
    } else {
        trimmed == lib_norm || trimmed.starts_with(lib_prefix)
    }
}

/// Historical 40-char SHA-1 hex key derived strictly from the normalized library path.
pub fn legacy_library_key(lib_path: &Path, length: usize) -> String {
    let n = norm_path_str(lib_path);
    let mut h = Sha1::new();
    h.update(n.as_bytes());
    let hex = format!("{:x}", h.finalize());
    hex[..length.min(hex.len())].to_string()
}

pub fn library_key(lib_path: &Path, length: usize) -> String {
    legacy_library_key(lib_path, length)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LibraryIdentity {
    /// Stable portable key (`lib_<16 lowercase hex>`) persisted in `STATE_DIR/library_registry.json`.
    pub library_key: String,
    /// Legacy 40-char lowercase hex SHA-1 of `norm_path_str(lib_path)`.
    pub legacy_library_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RegistryEntry {
    library_key: String,
    #[serde(default)]
    legacy_library_key: String,
    path: String,
    norm_path: String,
    #[serde(default)]
    dev: Option<u64>,
    #[serde(default)]
    ino: Option<u64>,
    #[serde(default)]
    created_at_ms: i64,
    #[serde(default)]
    updated_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    temp_missing_since_ms: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LibraryRegistry {
    #[serde(default = "default_registry_version")]
    version: u32,
    #[serde(default)]
    libraries: Vec<RegistryEntry>,
}

fn default_registry_version() -> u32 {
    1
}

impl Default for LibraryRegistry {
    fn default() -> Self {
        Self {
            version: 1,
            libraries: Vec::new(),
        }
    }
}

fn now_ms_utc() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn stat_mtime_size(path: &Path) -> (Option<i128>, Option<u64>) {
    match fs::metadata(path) {
        Ok(md) => {
            let mt = md
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos() as i128);
            (mt, Some(md.len()))
        }
        Err(_) => (None, None),
    }
}

fn file_dev_ino(path: &Path) -> Option<(u64, u64)> {
    #[cfg(unix)]
    {
        fs::metadata(path).ok().map(|m| (m.dev(), m.ino()))
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

struct RegistryFileLock {
    #[cfg(unix)]
    file: Option<fs::File>,
}

impl RegistryFileLock {
    fn acquire(state_dir: &Path) -> Self {
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            let lock_dir = state_dir.join("locks");
            if fs::create_dir_all(&lock_dir).is_err() {
                return Self { file: None };
            }
            let lock_path = lock_dir.join("library_registry.lock");
            let Ok(f) = OpenOptions::new().read(true).write(true).create(true).open(&lock_path) else {
                return Self { file: None };
            };
            let fd = f.as_raw_fd();
            // Brief blocking flock with EINTR retry.
            loop {
                let rc = unsafe { libc::flock(fd, libc::LOCK_EX) };
                if rc == 0 {
                    return Self { file: Some(f) };
                }
                if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                    return Self { file: None };
                }
            }
        }
        #[cfg(not(unix))]
        {
            let _ = state_dir;
            Self {}
        }
    }
}

impl Drop for RegistryFileLock {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(ref f) = self.file {
            use std::os::unix::io::AsRawFd;
            unsafe {
                libc::flock(f.as_raw_fd(), libc::LOCK_UN);
            }
        }
    }
}

fn is_ephemeral_temp_path(path: &str) -> bool {
    let low = path.to_ascii_lowercase();
    low.starts_with("/tmp/")
        || low.starts_with("/private/tmp/")
        || low.starts_with("/var/folders/")
        || low.starts_with("/private/var/folders/")
        || low.contains("/bench_tmp/")
}

// Between a rename and the next open, other handles can update the same registry.
// Start the grace period when the old path disappears, even for long-lived libraries.
const TEMP_RENAME_GRACE_MS: i64 = 60_000;

fn prune_missing_temp_libraries(reg: &mut LibraryRegistry, current_key: &str, now: i64) -> bool {
    let mut changed = false;
    reg.libraries.retain_mut(|entry| {
        if entry.library_key == current_key
            || !(is_ephemeral_temp_path(&entry.path) || is_ephemeral_temp_path(&entry.norm_path))
            || Path::new(&entry.path).try_exists().unwrap_or(true)
        {
            changed |= entry.temp_missing_since_ms.take().is_some();
            return true;
        }
        let since = entry.temp_missing_since_ms.get_or_insert_with(|| {
            changed = true;
            now
        });
        let expired = now.saturating_sub(*since) >= TEMP_RENAME_GRACE_MS;
        changed |= expired;
        !expired
    });
    changed
}

fn write_registry_atomic(reg_path: &Path, reg: &LibraryRegistry) -> bool {
    let Some(parent) = reg_path.parent() else {
        return false;
    };
    if fs::create_dir_all(parent).is_err() {
        return false;
    }
    let Ok(bytes) = serde_json::to_vec(reg) else {
        return false;
    };
    let pid = std::process::id();
    let rnd: u32 = rand::thread_rng().gen();
    let tmp = parent.join(format!(".library_registry.json.tmp-{pid}-{rnd:08x}"));
    let write_ok = (|| -> std::io::Result<()> {
        let mut f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(&bytes)?;
        f.write_all(b"\n")?;
        f.flush()?;
        Ok(())
    })()
    .is_ok();
    if !write_ok {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    if fs::rename(&tmp, reg_path).is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    true
}

/// Resolve (and persist when the library directory exists) a portable, rename/move-stable
/// `LibraryIdentity` stored in `<state_dir>/library_registry.json` without touching `.library`.
pub fn resolve_library_identity_in(state_dir: &Path, lib_path: &Path) -> LibraryIdentity {
    let canon = canonicalize_best_effort(lib_path);
    let norm = norm_path_str(&canon);
    let legacy = legacy_library_key(&canon, 40);
    let dev_ino = file_dev_ino(&canon);
    let exists = canon.exists();

    if !exists {
        return LibraryIdentity {
            library_key: format!("lib_{}", &legacy[..16]),
            legacy_library_key: legacy,
        };
    }

    let state_canon = canonicalize_best_effort(state_dir);
    let reg_path = state_canon.join("library_registry.json");
    let cache_key = RegCacheKey {
        state_dir: state_canon.clone(),
        norm_path: norm.clone(),
        dev_ino,
    };

    {
        let (mt, sz) = stat_mtime_size(&reg_path);
        if let Ok(cache) = REGISTRY_MEM_CACHE.lock() {
            if let Some(hit) = cache.get(&cache_key) {
                if hit.reg_mtime_ns == mt && hit.reg_size == sz {
                    return hit.identity.clone();
                }
            }
        }
    }

    let _inproc = REGISTRY_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _flock = RegistryFileLock::acquire(&state_canon);

    let mut reg: LibraryRegistry = fs::read_to_string(&reg_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    reg.version = 1;

    let path_str = canon.to_string_lossy().into_owned();
    let now = now_ms_utc();

    // 1) Primary match by Unix (st_dev, st_ino) -> survives rename & same-volume move.
    let matched_idx = dev_ino
        .and_then(|(d, i)| {
            reg.libraries
                .iter()
                .position(|e| e.dev == Some(d) && e.ino == Some(i))
        })
        // 2) Fallback match by normalized path -> survives restore/recreate at same path or non-Unix.
        .or_else(|| reg.libraries.iter().position(|e| e.norm_path == norm));

    let mut dirty = false;
    let key = if let Some(idx) = matched_idx {
        let entry = &mut reg.libraries[idx];
        let want_dev = dev_ino.map(|x| x.0);
        let want_ino = dev_ino.map(|x| x.1);
        if entry.path != path_str
            || entry.norm_path != norm
            || entry.dev != want_dev
            || entry.ino != want_ino
            || entry.temp_missing_since_ms.is_some()
            || entry.legacy_library_key.is_empty()
        {
            entry.path = path_str;
            entry.norm_path = norm;
            entry.dev = want_dev;
            entry.ino = want_ino;
            if entry.legacy_library_key.is_empty() {
                entry.legacy_library_key = legacy.clone();
            }
            entry.updated_at_ms = now;
            dirty = true;
        }
        entry.library_key.clone()
    } else {
        let mut cand = format!("lib_{}", &legacy[..16]);
        let mut rng = rand::thread_rng();
        while reg.libraries.iter().any(|e| e.library_key == cand) {
            let v: u64 = rng.gen();
            cand = format!("lib_{v:016x}");
        }
        reg.libraries.push(RegistryEntry {
            library_key: cand.clone(),
            legacy_library_key: legacy.clone(),
            path: path_str,
            norm_path: norm,
            dev: dev_ino.map(|x| x.0),
            ino: dev_ino.map(|x| x.1),
            created_at_ms: now,
            updated_at_ms: now,
            temp_missing_since_ms: None,
        });
        dirty = true;
        cand
    };

    if dirty || reg.libraries.len() > 64 {
        dirty |= prune_missing_temp_libraries(&mut reg, &key, now);
    }

    if dirty {
        let _ = write_registry_atomic(&reg_path, &reg);
    }

    let identity = LibraryIdentity {
        library_key: key,
        legacy_library_key: legacy,
    };
    let (mt, sz) = stat_mtime_size(&reg_path);
    if let Ok(mut cache) = REGISTRY_MEM_CACHE.lock() {
        if cache.len() > 256 {
            cache.clear();
        }
        cache.insert(
            cache_key,
            RegCacheVal {
                reg_mtime_ns: mt,
                reg_size: sz,
                identity: identity.clone(),
            },
        );
    }
    identity
}

pub fn resolve_library_identity(lib_path: &Path) -> LibraryIdentity {
    let sdir = state_dir_default(None);
    resolve_library_identity_in(&sdir, lib_path)
}

pub fn stable_library_key_in(state_dir: &Path, lib_path: &Path) -> String {
    resolve_library_identity_in(state_dir, lib_path).library_key
}

pub fn stable_library_key(lib_path: &Path) -> String {
    resolve_library_identity(lib_path).library_key
}

pub fn reveal_in_file_manager(path: &Path) -> Result<(), String> {
    let target = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    #[cfg(target_os = "macos")]
    {
        let status = Command::new("open")
            .arg("-R")
            .arg(&target)
            .status()
            .map_err(|e| format!("failed to launch open -R: {e}"))?;
        if status.success() {
            Ok(())
        } else {
            Err(format!("open -R exited with status {status}"))
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(format!("unsupported platform for reveal: {}", target.display()))
    }
}

pub fn state_dir_default(repo_root: Option<&Path>) -> PathBuf {
    if let Ok(env_dir) = std::env::var("TROVE_STATE_DIR") {
        if let Some(safe) = trove_store::resolve_safe_state_dir_override(&env_dir) {
            return safe;
        }
    }
    if let Some(root) = repo_root {
        return root.join("work");
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join("Library/Application Support/Trove");
        }
    }
    PathBuf::from("work")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stable_library_key_survives_rename_and_move_without_touching_library() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!("trove_reg_test_{}_{nanos}", std::process::id()));
        let state_dir = base.join("state");
        let lib_a = base.join("Alpha.library");
        let lib_b = base.join("nested").join("BetaRenamed.library");
        let lib_c = base.join("Alpha.library"); // brand-new dir created at old path after move

        fs::create_dir_all(lib_a.join("images")).unwrap();
        fs::write(lib_a.join("metadata.json"), "{}").unwrap();

        let id1 = resolve_library_identity_in(&state_dir, &lib_a);
        assert!(id1.library_key.starts_with("lib_"));
        assert_eq!(id1.library_key.len(), 20);
        assert_eq!(id1.legacy_library_key.len(), 40);
        assert!(state_dir.join("library_registry.json").is_file());
        // Must never write private files into the library directory
        assert_eq!(fs::read_dir(&lib_a).unwrap().count(), 2);

        // Move & rename on same volume -> library_key stays identical!
        fs::create_dir_all(lib_b.parent().unwrap()).unwrap();
        fs::rename(&lib_a, &lib_b).unwrap();
        // Another handle may register a different library before the moved one is reopened.
        let other = base.join("Other.library");
        fs::create_dir(&other).unwrap();
        assert_ne!(stable_library_key_in(&state_dir, &other), id1.library_key);
        let id2 = resolve_library_identity_in(&state_dir, &lib_b);
        assert_eq!(id2.library_key, id1.library_key);
        assert_ne!(id2.legacy_library_key, id1.legacy_library_key);
        let bytes = fs::read(state_dir.join("library_registry.json")).unwrap();
        let registry: LibraryRegistry = serde_json::from_slice(&bytes).unwrap();
        assert!(registry
            .libraries
            .iter()
            .all(|e| e.temp_missing_since_ms.is_none()));

        // Creating a brand-new library at the old path gets a distinct key (no collision!)
        fs::create_dir_all(lib_c.join("images")).unwrap();
        fs::write(lib_c.join("metadata.json"), "{}").unwrap();
        let id3 = resolve_library_identity_in(&state_dir, &lib_c);
        assert_ne!(id3.library_key, id1.library_key);
        assert!(id3.library_key.starts_with("lib_"));
        assert_eq!(id3.library_key.len(), 20);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn missing_temp_entries_expire_after_the_rename_window() {
        let now = now_ms_utc();
        let missing = format!("/tmp/trove_missing_{}_{now}.library", std::process::id());
        let mut registry: LibraryRegistry = serde_json::from_value(serde_json::json!({
            "libraries": [
                {"library_key": "temporary", "path": missing, "norm_path": ""},
                {"library_key": "persistent", "path": "/Volumes/offline/Photos.library", "norm_path": ""}
            ]
        }))
        .unwrap();
        assert!(prune_missing_temp_libraries(&mut registry, "other", now));
        assert!(!prune_missing_temp_libraries(
            &mut registry,
            "other",
            now + 1
        ));
        assert_eq!(registry.libraries.len(), 2);
        assert!(prune_missing_temp_libraries(
            &mut registry,
            "other",
            now + TEMP_RENAME_GRACE_MS
        ));
        assert_eq!(registry.libraries.len(), 1);
        assert_eq!(registry.libraries[0].library_key, "persistent");
    }

    #[test]
    fn icloud_dataless_placeholder_and_provider_primitives() {
        assert_eq!(parse_icloud_placeholder_name(".photo.jpg.icloud"), Some("photo.jpg"));
        assert_eq!(
            parse_icloud_placeholder_name(".My Shot (2).HEIC.icloud"),
            Some("My Shot (2).HEIC")
        );
        assert_eq!(parse_icloud_placeholder_name(".icloud"), None);
        assert_eq!(parse_icloud_placeholder_name("..icloud"), None);
        assert_eq!(parse_icloud_placeholder_name("...icloud"), None);
        assert_eq!(parse_icloud_placeholder_name("photo.jpg.icloud"), None);
        assert_eq!(parse_icloud_placeholder_name("photo.jpg"), None);
        assert_eq!(parse_icloud_placeholder_name(".a/b.jpg.icloud"), None);

        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!("trove_icloud_prim_{}_{nanos}", std::process::id()));
        fs::create_dir_all(&base).unwrap();

        let local = base.join("local.png");
        fs::write(&local, b"png").unwrap();
        assert!(!is_file_dataless(&local));
        assert!(!is_cloud_evicted_path(&local));

        // Sibling .icloud placeholder without materialized file -> evicted!
        let evicted = base.join("evicted.heic");
        let placeholder = base.join(".evicted.heic.icloud");
        fs::write(&placeholder, b"bplist").unwrap();
        assert!(is_cloud_evicted_path(&evicted));
        assert!(is_cloud_evicted_path(&placeholder));
        assert!(!is_cloud_evicted_path(&base.join("truly_missing.heic")));

        assert_eq!(
            cloud_provider_for_path(Path::new("/Users/u/Library/Mobile Documents/com~apple~CloudDocs/A.trovelib")),
            Some("icloud")
        );
        assert_eq!(
            cloud_provider_for_path(Path::new("/Users/u/Library/CloudStorage/Dropbox/A.trovelib")),
            Some("dropbox")
        );
        assert_eq!(
            cloud_provider_for_path(Path::new("/Users/u/Pictures/Local.trovelib")),
            None
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn canonicalize_best_effort_blocks_dangling_symlink_escape() {
        use std::os::unix::fs::symlink;
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!("trove_sym_esc_{}_{nanos}", std::process::id()));
        let lib_root = base.join("lib");
        let outside = base.join("outside");
        fs::create_dir_all(&lib_root).unwrap();
        fs::create_dir_all(&outside).unwrap();

        // 1. Dangling absolute symlink pointing outside lib_root
        let abs_escape = lib_root.join("dangling_abs");
        symlink(outside.join("future_secret.txt"), &abs_escape).unwrap();
        assert!(
            !path_is_inside(&abs_escape, &lib_root),
            "dangling absolute symlink escaping lib_root must be rejected"
        );

        // 2. Dangling relative symlink pointing outside lib_root
        let rel_escape = lib_root.join("dangling_rel");
        symlink(Path::new("../outside/future_rel.txt"), &rel_escape).unwrap();
        assert!(
            !path_is_inside(&rel_escape, &lib_root),
            "dangling relative symlink escaping lib_root must be rejected"
        );

        // 3. Nested path through a dangling dir symlink
        let dir_escape = lib_root.join("dangling_dir");
        symlink(outside.join("nonexistent_dir"), &dir_escape).unwrap();
        assert!(
            !path_is_inside(&dir_escape.join("sub/file.png"), &lib_root),
            "path under dangling dir symlink escaping lib_root must be rejected"
        );

        // 4. Dangling symlink staying inside lib_root is allowed
        let inside_link = lib_root.join("dangling_inside");
        symlink(lib_root.join("ok_future.png"), &inside_link).unwrap();
        assert!(path_is_inside(&inside_link, &lib_root));

        // 5. Symlink loop terminates cleanly without infinite recursion
        let loop_a = lib_root.join("loop_a");
        let loop_b = lib_root.join("loop_b");
        symlink(&loop_b, &loop_a).unwrap();
        symlink(&loop_a, &loop_b).unwrap();
        let _ = canonicalize_best_effort(&loop_a);

        let _ = fs::remove_dir_all(&base);
    }
}
