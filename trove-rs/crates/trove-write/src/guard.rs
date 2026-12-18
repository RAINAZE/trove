//! Write-safety guard (`ensure_writable` / Eagle API + macOS Darwin `libproc` vnode probe),
//! cross-process exclusive `flock` write locks (`STATE_DIR/locks/<lib_key>.lock`), and
//! canonical library path boundary checks (`in_lib`, `rel_in_root`).

use serde_json::Value;
use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::{Condvar, LazyLock, Mutex};
use std::thread::ThreadId;
use std::time::{Duration, Instant};
use trove_core::platform::{
    canonicalize_best_effort, path_is_inside, same_path, stable_library_key_in, state_dir_default,
};
use trove_core::{detect_library_mode, Library, LibraryMode};

use crate::atomic::{WResult, WriteError};

/// Default timeout waiting for another process/thread holding the library write lock.
pub const DEFAULT_LOCK_TIMEOUT: Duration = Duration::from_secs(10);

fn is_dir_writable_now(dir: &Path) -> bool {
    let Ok(md) = fs::metadata(dir) else {
        return false;
    };
    if !md.is_dir() || md.permissions().readonly() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        if let Ok(c) = CString::new(dir.as_os_str().as_bytes()) {
            let rc = unsafe { libc::access(c.as_ptr(), libc::W_OK) };
            if rc != 0 {
                return false;
            }
        }
    }
    true
}

fn probe_inplace_identity(state_dir: &Path, lib: &Path) -> Option<(String, Option<PathBuf>)> {
    let probe = trove_store::probe_library(lib, Some(state_dir));
    if probe.library_kind == trove_store::LibraryKind::InPlace {
        let lid = probe.library_id?;
        let cat = probe.catalog_path.map(PathBuf::from);
        Some((lid, cat))
    } else {
        None
    }
}

fn managed_library_id_from_manifest(lib: &Path) -> Option<String> {
    let mp = lib.join("manifest.json");
    let raw = fs::read_to_string(&mp).ok()?;
    let val: Value = serde_json::from_str(&raw).ok()?;
    val.get("library_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-'))
        .map(str::to_string)
}

// --------------------------------------------------------------------------
// Cross-Process Exclusive Write Lock (`STATE_DIR/locks/<lib_key>.lock`)
// --------------------------------------------------------------------------

static INPROC_LOCKS: LazyLock<(Mutex<HashMap<PathBuf, (ThreadId, usize)>>, Condvar)> =
    LazyLock::new(|| (Mutex::new(HashMap::new()), Condvar::new()));

pub fn library_lock_path_in(state_dir: &Path, lib: &Path) -> PathBuf {
    let key = match detect_library_mode(lib) {
        Some(LibraryMode::ManagedV1) => managed_library_id_from_manifest(lib)
            .unwrap_or_else(|| stable_library_key_in(state_dir, lib)),
        Some(LibraryMode::EagleLegacy) => stable_library_key_in(state_dir, lib),
        Some(LibraryMode::InPlace) | None => probe_inplace_identity(state_dir, lib)
            .map(|(lid, _)| lid)
            .unwrap_or_else(|| stable_library_key_in(state_dir, lib)),
    };
    canonicalize_best_effort(state_dir)
        .join("locks")
        .join(format!("{key}.lock"))
}

pub fn library_lock_path(lib: &Path) -> PathBuf {
    let sdir = state_dir_default(None);
    library_lock_path_in(&sdir, lib)
}

/// RAII guard for both in-process (re-entrant per thread) and cross-process (`flock`)
/// exclusive write locking on a library. Never creates any file inside `.library`.
pub struct LibraryWriteLock {
    lock_path: PathBuf,
    file: Option<File>,
}

impl Drop for LibraryWriteLock {
    fn drop(&mut self) {
        let (mtx, cvar) = &*INPROC_LOCKS;
        // Release OS flock & close handle BEFORE notifying other threads in this process.
        if let Some(f) = self.file.take() {
            #[cfg(unix)]
            {
                use std::os::unix::io::AsRawFd;
                unsafe {
                    libc::flock(f.as_raw_fd(), libc::LOCK_UN);
                }
            }
            drop(f);
            let mut map = mtx.lock().unwrap_or_else(|e| e.into_inner());
            map.remove(&self.lock_path);
            cvar.notify_all();
        } else {
            // Re-entrant nested lock on the same thread: just decrement refcount.
            let mut map = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((_, count)) = map.get_mut(&self.lock_path) {
                if *count > 1 {
                    *count -= 1;
                } else {
                    map.remove(&self.lock_path);
                    cvar.notify_all();
                }
            }
        }
    }
}

struct InprocClaimRollback<'a> {
    lock_path: &'a PathBuf,
    armed: bool,
}

impl Drop for InprocClaimRollback<'_> {
    fn drop(&mut self) {
        if self.armed {
            let (mtx, cvar) = &*INPROC_LOCKS;
            let mut map = mtx.lock().unwrap_or_else(|e| e.into_inner());
            map.remove(self.lock_path);
            cvar.notify_all();
        }
    }
}

pub fn acquire_write_lock_in(
    state_dir: &Path,
    lib: &Path,
    timeout: Duration,
) -> WResult<LibraryWriteLock> {
    let lock_path = library_lock_path_in(state_dir, lib);
    acquire_lock_at_path(lock_path, timeout)
}

fn acquire_lock_at_path(lock_path: PathBuf, timeout: Duration) -> WResult<LibraryWriteLock> {
    let tid = std::thread::current().id();
    let deadline = Instant::now() + timeout;
    let (mtx, cvar) = &*INPROC_LOCKS;

    // 1) In-process thread synchronization + same-thread re-entrancy.
    {
        let mut map = mtx.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            match map.get_mut(&lock_path) {
                Some((owner, count)) if *owner == tid => {
                    *count += 1;
                    return Ok(LibraryWriteLock {
                        lock_path,
                        file: None,
                    });
                }
                Some(_) => {
                    let now = Instant::now();
                    if now >= deadline {
                        return Err(WriteError::Refused(
                            "拒绝写入：当前库已有写事务正在执行，等待写锁超时，请稍后重试".into(),
                        ));
                    }
                    let rem = deadline.saturating_duration_since(now);
                    let (next_map, _) = cvar
                        .wait_timeout(map, rem)
                        .unwrap_or_else(|e| e.into_inner());
                    map = next_map;
                }
                None => {
                    map.insert(lock_path.clone(), (tid, 1));
                    break;
                }
            }
        }
    }

    // Ensure we release the in-process slot if opening or OS flock fails/panics.
    let mut rollback = InprocClaimRollback {
        lock_path: &lock_path,
        armed: true,
    };

    if let Some(parent) = lock_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| WriteError::Io(format!("mkdir lock dir {}: {e}", parent.display())))?;
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .open(&lock_path)
        .map_err(|e| WriteError::Io(format!("open lock {}: {e}", lock_path.display())))?;

    // 2) Cross-process exclusive flock with short exponential backoff & timeout.
    #[cfg(unix)]
    {
        use std::os::unix::io::AsRawFd;
        let fd = file.as_raw_fd();
        let mut backoff_ms = 5u64;
        loop {
            let rc = unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) };
            if rc == 0 {
                break;
            }
            let err = std::io::Error::last_os_error();
            if err.kind() == ErrorKind::Interrupted {
                continue;
            }
            if err.kind() == ErrorKind::WouldBlock {
                let now = Instant::now();
                if now >= deadline {
                    return Err(WriteError::Refused(
                        "拒绝写入：另一个 Trove 进程正在写入当前库，等待写锁超时，请稍后重试".into(),
                    ));
                }
                let rem = deadline.saturating_duration_since(now);
                std::thread::sleep(Duration::from_millis(backoff_ms).min(rem));
                backoff_ms = (backoff_ms * 2).min(50);
                continue;
            }
            return Err(WriteError::Io(format!(
                "flock {} failed: {err}",
                lock_path.display()
            )));
        }
    }

    rollback.armed = false;
    drop(rollback);
    Ok(LibraryWriteLock {
        lock_path,
        file: Some(file),
    })
}

pub fn acquire_write_lock_timeout(lib: &Path, timeout: Duration) -> WResult<LibraryWriteLock> {
    let sdir = state_dir_default(None);
    acquire_write_lock_in(&sdir, lib, timeout)
}

pub fn acquire_write_lock(lib: &Path) -> WResult<LibraryWriteLock> {
    acquire_write_lock_timeout(lib, DEFAULT_LOCK_TIMEOUT)
}

/// Acquire the cross-process `flock` write lock using `loaded_lib`'s authoritative
/// `state_dir` and `library_id` when available (required for `InPlace` libraries with custom `STATE_DIR`).
pub fn acquire_write_lock_for_lib(
    lib: &Path,
    loaded_lib: Option<&Library>,
) -> WResult<LibraryWriteLock> {
    if let Some(l) = loaded_lib {
        if l.mode != LibraryMode::EagleLegacy {
            if let Some(ref lid) = l.library_id {
                let sdir = l
                    .state_dir
                    .clone()
                    .unwrap_or_else(|| state_dir_default(None));
                let lock_path = canonicalize_best_effort(&sdir)
                    .join("locks")
                    .join(format!("{lid}.lock"));
                return acquire_lock_at_path(lock_path, DEFAULT_LOCK_TIMEOUT);
            }
        }
    }
    acquire_write_lock(lib)
}

// --------------------------------------------------------------------------
// Eagle API (41595) & macOS Darwin `libproc` Target-Library Probe
// --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PortState {
    Open(SocketAddr),
    Closed,
    Unknown,
}

fn eagle_port_state() -> PortState {
    let addrs = ["127.0.0.1:41595", "[::1]:41595"];
    let mut unknown = false;
    for a in addrs {
        if let Ok(sa) = a.parse::<SocketAddr>() {
            match TcpStream::connect_timeout(&sa, Duration::from_millis(50)) {
                Ok(_) => return PortState::Open(sa),
                Err(e)
                    if matches!(
                        e.kind(),
                        ErrorKind::ConnectionRefused
                            | ErrorKind::ConnectionReset
                            | ErrorKind::ConnectionAborted
                    ) =>
                {
                    continue;
                }
                Err(_) => {
                    unknown = true;
                }
            }
        }
    }
    if unknown {
        PortState::Unknown
    } else {
        PortState::Closed
    }
}

fn fetch_eagle_lib_endpoint(addr: SocketAddr, endpoint: &str) -> Option<String> {
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(200)).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(200)));
    let req = format!("GET {endpoint} HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut buf = String::new();
    stream.read_to_string(&mut buf).ok()?;
    let body = buf.split("\r\n\r\n").nth(1)?;
    let v: Value = serde_json::from_str(body).ok()?;
    v.get("data")
        .and_then(|d| {
            d.get("path")
                .and_then(|p| p.as_str())
                .or_else(|| d.get("library").and_then(|l| l.get("path")).and_then(|p| p.as_str()))
        })
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn query_eagle_open_library_on(addr: SocketAddr) -> Option<String> {
    fetch_eagle_lib_endpoint(addr, "/api/v2/library/info")
        .or_else(|| fetch_eagle_lib_endpoint(addr, "/api/library/info"))
}

/// Fast non-blocking check for Eagle HTTP API (`41595`) matching Python `ew.eagle_open_library()`.
pub fn eagle_open_library() -> Option<String> {
    match eagle_port_state() {
        PortState::Open(addr) => query_eagle_open_library_on(addr),
        _ => None,
    }
}

#[cfg(target_os = "macos")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum PidProbe {
    Holding(String),
    NotHolding,
    Uninspectable,
}

#[cfg(target_os = "macos")]
mod darwin_proc {
    use super::PidProbe;
    use std::ffi::c_void;
    use std::path::Path;
    use trove_core::platform::{
        is_case_insensitive_fs, norm_path_str, vnode_path_is_inside_norm,
    };

    const PROC_PIDLISTFDS: libc::c_int = 1;
    const PROC_PIDVNODEPATHINFO: libc::c_int = 9;
    const PROC_PIDFDVNODEPATHINFO: libc::c_int = 2;
    const PROX_FDTYPE_VNODE: u32 = 1;

    // Verified against macOS SDK <sys/proc_info.h>:
    // sizeof(struct proc_fdinfo) == 8
    // sizeof(struct vnode_fdinfowithpath) == 1200, offsetof(pvip.vip_path) == 176, MAXPATHLEN == 1024
    // sizeof(struct proc_vnodepathinfo) == 2352, offsetof(pvi_cdir.vip_path) == 152, MAXPATHLEN == 1024
    const VNODE_FDINFO_SIZE: usize = 1200;
    const VNODE_FDINFO_PATH_OFF: usize = 176;
    const PROC_VNODEPATHINFO_SIZE: usize = 2352;
    const PROC_CDIR_PATH_OFF: usize = 152;
    const MAXPATHLEN: usize = 1024;

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct ProcFdInfo {
        proc_fd: i32,
        proc_fdtype: u32,
    }

    #[repr(C, align(8))]
    struct VnodeFdBuf([u8; VNODE_FDINFO_SIZE]);

    #[repr(C, align(8))]
    struct ProcVnodeBuf([u8; PROC_VNODEPATHINFO_SIZE]);

    extern "C" {
        fn proc_listallpids(buffer: *mut c_void, buffersize: libc::c_int) -> libc::c_int;
        fn proc_name(pid: libc::c_int, buffer: *mut c_void, buffersize: u32) -> libc::c_int;
        fn proc_pidinfo(
            pid: libc::c_int,
            flavor: libc::c_int,
            arg: u64,
            buffer: *mut c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
        fn proc_pidfdinfo(
            pid: libc::c_int,
            fd: libc::c_int,
            flavor: libc::c_int,
            buffer: *mut c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
    }

    fn extract_c_str(slice: &[u8]) -> Option<String> {
        let end = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
        if end == 0 {
            return None;
        }
        Some(String::from_utf8_lossy(&slice[..end]).into_owned())
    }

    fn vnode_path_matches_lib(raw: &str, lib_norm: &str, lib_prefix: &str, case_insensitive: bool) -> bool {
        vnode_path_is_inside_norm(raw, lib_norm, lib_prefix, case_insensitive)
    }

    /// Inspect a single PID's current working directory and open vnode file descriptors
    /// via `PROC_PIDVNODEPATHINFO`, `PROC_PIDLISTFDS`, and `PROC_PIDFDVNODEPATHINFO`.
    pub(crate) fn pid_holds_library(
        pid: libc::c_int,
        lib_norm: &str,
        lib_prefix: &str,
        case_insensitive: bool,
    ) -> PidProbe {
        // 1) Check CWD vnode path
        let mut cwd_buf = ProcVnodeBuf([0u8; PROC_VNODEPATHINFO_SIZE]);
        let cwd_got = unsafe {
            proc_pidinfo(
                pid,
                PROC_PIDVNODEPATHINFO,
                0,
                cwd_buf.0.as_mut_ptr() as *mut c_void,
                PROC_VNODEPATHINFO_SIZE as libc::c_int,
            )
        };
        if cwd_got >= (PROC_CDIR_PATH_OFF + 1) as libc::c_int {
            if let Some(p) = extract_c_str(&cwd_buf.0[PROC_CDIR_PATH_OFF..PROC_CDIR_PATH_OFF + MAXPATHLEN]) {
                if vnode_path_matches_lib(&p, lib_norm, lib_prefix, case_insensitive) {
                    return PidProbe::Holding(p);
                }
            }
        }

        // 2) Enumerate open FDs via PROC_PIDLISTFDS
        let est_bytes = unsafe { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
        if est_bytes < 0 {
            let errno = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            return if errno == libc::ESRCH {
                PidProbe::NotHolding
            } else {
                PidProbe::Uninspectable
            };
        }
        if est_bytes == 0 {
            return PidProbe::NotHolding;
        }
        let est_count = (est_bytes as usize) / std::mem::size_of::<ProcFdInfo>();
        let mut fds = vec![ProcFdInfo::default(); est_count.saturating_add(64)];
        let buf_bytes = (fds.len() * std::mem::size_of::<ProcFdInfo>())
            .min(libc::c_int::MAX as usize) as libc::c_int;
        let got_bytes = unsafe {
            proc_pidinfo(
                pid,
                PROC_PIDLISTFDS,
                0,
                fds.as_mut_ptr() as *mut c_void,
                buf_bytes,
            )
        };
        if got_bytes < 0 {
            let errno = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            return if errno == libc::ESRCH {
                PidProbe::NotHolding
            } else {
                PidProbe::Uninspectable
            };
        }
        let n_fds = ((got_bytes as usize) / std::mem::size_of::<ProcFdInfo>()).min(fds.len());
        let mut fd_buf = VnodeFdBuf([0u8; VNODE_FDINFO_SIZE]);
        for info in &fds[..n_fds] {
            if info.proc_fdtype != PROX_FDTYPE_VNODE {
                continue;
            }
            fd_buf.0[VNODE_FDINFO_PATH_OFF] = 0;
            let got = unsafe {
                proc_pidfdinfo(
                    pid,
                    info.proc_fd,
                    PROC_PIDFDVNODEPATHINFO,
                    fd_buf.0.as_mut_ptr() as *mut c_void,
                    VNODE_FDINFO_SIZE as libc::c_int,
                )
            };
            if got >= (VNODE_FDINFO_PATH_OFF + 1) as libc::c_int {
                if let Some(p) = extract_c_str(&fd_buf.0[VNODE_FDINFO_PATH_OFF..VNODE_FDINFO_SIZE]) {
                    if vnode_path_matches_lib(&p, lib_norm, lib_prefix, case_insensitive) {
                        return PidProbe::Holding(p);
                    }
                }
            }
        }
        PidProbe::NotHolding
    }

    /// Scan running Eagle processes and verify whether any of them actually holds an open
    /// vnode or cwd inside `lib`. Opening an unrelated library returns `NotHolding`.
    pub(crate) fn eagle_holds_library(lib: &Path) -> PidProbe {
        let est = unsafe { proc_listallpids(std::ptr::null_mut(), 0) };
        if est <= 0 {
            return PidProbe::Uninspectable;
        }
        let cap = (est as usize).saturating_add(128);
        let mut pids = vec![0 as libc::c_int; cap];
        let byte_len = (pids.len() * std::mem::size_of::<libc::c_int>())
            .min(libc::c_int::MAX as usize) as libc::c_int;
        let got = unsafe { proc_listallpids(pids.as_mut_ptr() as *mut c_void, byte_len) };
        if got <= 0 {
            return PidProbe::Uninspectable;
        }
        let count = (got as usize).min(pids.len());
        let mut eagle_pids = Vec::new();
        let mut name_buf = [0u8; 64];
        for &pid in &pids[..count] {
            if pid <= 0 {
                continue;
            }
            let n = unsafe {
                proc_name(
                    pid,
                    name_buf.as_mut_ptr() as *mut c_void,
                    name_buf.len() as u32,
                )
            };
            if n > 0 {
                let slice = &name_buf[..(n as usize).min(name_buf.len())];
                let end = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
                if matches!(
                    &slice[..end],
                    b"Eagle" | b"Eagle Helper" | b"Eagle Helper (Renderer)"
                ) {
                    eagle_pids.push(pid);
                }
            }
        }
        if eagle_pids.is_empty() {
            return PidProbe::NotHolding;
        }

        let lib_norm = norm_path_str(lib);
        let lib_prefix = if lib_norm == "/" {
            "/".to_string()
        } else {
            format!("{lib_norm}/")
        };
        let case_insensitive = is_case_insensitive_fs(lib);
        let mut any_uninspectable = false;
        for pid in eagle_pids {
            match pid_holds_library(pid, &lib_norm, &lib_prefix, case_insensitive) {
                PidProbe::Holding(p) => return PidProbe::Holding(p),
                PidProbe::Uninspectable => any_uninspectable = true,
                PidProbe::NotHolding => {}
            }
        }
        if any_uninspectable {
            PidProbe::Uninspectable
        } else {
            PidProbe::NotHolding
        }
    }
}

fn ensure_inplace_writable(root: &Path, catalog: Option<&Path>) -> WResult<()> {
    if !is_dir_writable_now(root) {
        return Err(WriteError::Refused(format!(
            "拒绝写入：原位根目录离线或为只读权限：{}", root.display()
        )));
    }
    if let Some(db) = catalog {
        if trove_store::is_network_mount_or_ancestor(db) {
            return Err(WriteError::Refused(format!(
                "拒绝写入：原位 catalog.sqlite 位于网络挂载卷，请将 STATE_DIR 保持在本地磁盘（Refused: In-Place catalog.sqlite must reside on local storage）: {}",
                db.display()
            )));
        }
        if fs::metadata(db).is_ok_and(|m| m.permissions().readonly()) {
            return Err(WriteError::Refused(format!(
                "拒绝写入：原位 catalog.sqlite 为只读权限：{}", db.display()
            )));
        }
    }
    Ok(())
}

fn ensure_managed_writable(lib: &Path, network_readonly: bool) -> WResult<()> {
    if network_readonly {
        return Err(WriteError::Refused(format!(
            "拒绝写入：.trovelib 资源库位于网络挂载卷（SMB/NFS/WebDAV），请改用原位挂载（In-Place）或移至本地磁盘（Refused: .trovelib on network mount is read-only; use In-Place mount or move to a local disk）: {}",
            lib.display()
        )));
    }
    let db = lib.join("catalog.sqlite");
    if fs::metadata(&db).is_ok_and(|m| m.permissions().readonly()) {
        return Err(WriteError::Refused(format!(
            "拒绝写入：catalog.sqlite 为只读权限：{}", db.display()
        )));
    }
    Ok(())
}

/// Open handles carry the actual catalog location, including custom In-Place state directories.
pub fn ensure_writable_for_lib(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<()> {
    let Some(l) = loaded_lib else { return ensure_writable(lib, force) };
    match l.mode {
        LibraryMode::InPlace => {
            if l.is_offline_readonly {
                return Err(WriteError::Refused(format!(
                    "拒绝写入：原位根目录离线或不可访问（当前为只读预览态）：{}", l.path.display()
                )));
            }
            ensure_inplace_writable(&l.path, l.catalog_path.as_deref())
        }
        LibraryMode::ManagedV1 => {
            if detect_library_mode(&l.path) != Some(LibraryMode::ManagedV1) {
                return Err(WriteError::Refused(format!(
                    "无效的 .trovelib 资源库（缺 manifest.json 或 catalog.sqlite）：{}", l.path.display()
                )));
            }
            let read_only = match &l.store {
                Some(mtx) => mtx.lock().unwrap_or_else(|e| e.into_inner()).managed_network_readonly_now(),
                None => trove_store::is_managed_network_readonly_path(&l.path),
            };
            ensure_managed_writable(&l.path, read_only)
        }
        LibraryMode::EagleLegacy => ensure_writable(&l.path, force),
    }
}

/// Path-only callers discover the library mode once before checking it.
pub fn ensure_writable(lib: &Path, force: bool) -> WResult<()> {
    match detect_library_mode(lib) {
        Some(LibraryMode::ManagedV1) => {
            return ensure_managed_writable(lib, trove_store::is_managed_network_readonly_path(lib));
        }
        Some(LibraryMode::EagleLegacy) => {}
        mode => {
            let registered = probe_inplace_identity(&state_dir_default(None), lib);
            if mode != Some(LibraryMode::InPlace) && registered.is_none() {
                return Err(WriteError::Refused(format!(
                    "这不像一个有效的资源库（缺 manifest.json+catalog.sqlite 或 metadata.json+images/）：{}",
                    lib.display()
                )));
            }
            let db = registered.and_then(|(_, db)| db);
            return ensure_inplace_writable(lib, db.as_deref());
        }
    }

    if !force {
        match eagle_port_state() {
            PortState::Open(addr) => {
                if let Some(open_path) = query_eagle_open_library_on(addr) {
                    if same_path(Path::new(&open_path), lib) {
                        return Err(WriteError::Refused(format!(
                            "拒绝写入：Eagle 正在运行且打开了目标库 ({open_path})；请先在 Eagle 退出或切换库，或显式传 force=True"
                        )));
                    }
                } else {
                    #[cfg(target_os = "macos")]
                    match darwin_proc::eagle_holds_library(lib) {
                        PidProbe::Holding(p) => {
                            return Err(WriteError::Refused(format!(
                                "拒绝写入：检测到 Eagle 进程正在占用目标库 ({p})；请先在 Eagle 退出或切换库，或显式传 force=True"
                            )));
                        }
                        PidProbe::Uninspectable => {
                            return Err(WriteError::Refused(
                                "拒绝写入：检测到 Eagle API (41595) 正在运行且无法探测 Eagle 占用路径，按 fail-closed 策略拒写".into(),
                            ));
                        }
                        PidProbe::NotHolding => {}
                    }
                    #[cfg(not(target_os = "macos"))]
                    return Err(WriteError::Refused(
                        "拒绝写入：检测到 Eagle API (41595) 正在运行但无法确认当前打开的库，按 fail-closed 策略拒写".into(),
                    ));
                }
            }
            PortState::Unknown | PortState::Closed => {
                #[cfg(target_os = "macos")]
                match darwin_proc::eagle_holds_library(lib) {
                    PidProbe::Holding(p) => {
                        return Err(WriteError::Refused(format!(
                            "拒绝写入：检测到 Eagle 进程正在占用目标库 ({p})；请先在 Eagle 退出或切换库，或显式传 force=True"
                        )));
                    }
                    PidProbe::Uninspectable => {
                        return Err(WriteError::Refused(
                            "拒绝写入：检测到 Eagle 进程正在运行但无法探测其占用路径，按 fail-closed 策略拒写；请先退出 Eagle 或显式传 force=True".into(),
                        ));
                    }
                    PidProbe::NotHolding => {}
                }
            }
        }
    }
    if !lib.join("metadata.json").is_file() || !lib.join("images").is_dir() {
        return Err(WriteError::Refused(format!(
            "这不像一个 Eagle 库（缺 metadata.json 或 images/）：{}",
            lib.display()
        )));
    }
    Ok(())
}

pub fn in_lib(lib: &Path, rel: &str) -> WResult<PathBuf> {
    if rel.is_empty() || Path::new(rel).is_absolute() {
        return Err(WriteError::UndoRefused(format!("非法库内路径：{rel}")));
    }
    let root = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    let cand = root.join(rel);
    if !path_is_inside(&cand, &root) {
        return Err(WriteError::UndoRefused(format!("越出库目录边界：{rel}")));
    }
    Ok(cand)
}

pub fn rel_in_root(p: &Path, root: &Path) -> WResult<String> {
    let abs_root = canonicalize_best_effort(root);
    let abs_p = canonicalize_best_effort(p);
    let rel = abs_p
        .strip_prefix(&abs_root)
        .or_else(|_| p.strip_prefix(root))
        .map_err(|_| WriteError::UndoRefused(format!("路径不在库内：{}", p.display())))?;
    Ok(rel.to_string_lossy().replace('\\', "/"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_base(name: &str) -> PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let d = std::env::temp_dir().join(format!("trove_guard_{name}_{}_{nanos}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn write_lock_reentrant_and_cross_process_flock_contention() {
        let base = temp_base("flock");
        let state_dir = base.join("state");
        let lib = base.join("Demo.library");
        fs::create_dir_all(lib.join("images")).unwrap();
        fs::write(lib.join("metadata.json"), "{}").unwrap();

        // 1) Same-thread re-entrancy must succeed without deadlocking.
        {
            let _g1 = acquire_write_lock_in(&state_dir, &lib, Duration::from_millis(500)).unwrap();
            let _g2 = acquire_write_lock_in(&state_dir, &lib, Duration::from_millis(500)).unwrap();
            // Lock file must live in STATE_DIR/locks/, never inside .library.
            assert!(library_lock_path_in(&state_dir, &lib).is_file());
            assert_eq!(fs::read_dir(&lib).unwrap().count(), 2);
        }

        // 2) Cross-process contention simulation via independent OS flock on the same lock path.
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            let lp = library_lock_path_in(&state_dir, &lib);
            let ext_file = OpenOptions::new().read(true).write(true).create(true).open(&lp).unwrap();
            let rc = unsafe { libc::flock(ext_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            assert_eq!(rc, 0, "external flock should succeed");

            let t0 = Instant::now();
            let res = acquire_write_lock_in(&state_dir, &lib, Duration::from_millis(120));
            assert!(res.is_err(), "expected timeout while external flock is held");
            assert!(t0.elapsed() >= Duration::from_millis(100));

            unsafe { libc::flock(ext_file.as_raw_fd(), libc::LOCK_UN) };
            drop(ext_file);

            let _ok = acquire_write_lock_in(&state_dir, &lib, Duration::from_millis(500))
                .expect("should acquire once external flock is released");
        }

        // 3) Cross-thread contention waits and succeeds after holder drops.
        {
            let s1 = state_dir.clone();
            let l1 = lib.clone();
            let guard = acquire_write_lock_in(&state_dir, &lib, Duration::from_millis(500)).unwrap();
            let h = std::thread::spawn(move || {
                acquire_write_lock_in(&s1, &l1, Duration::from_secs(2)).is_ok()
            });
            std::thread::sleep(Duration::from_millis(60));
            drop(guard);
            assert!(h.join().unwrap());
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn darwin_libproc_detects_target_library_and_allows_other_library() {
        use trove_core::platform::{is_case_insensitive_fs, norm_path_str};
        let base = temp_base("libproc");
        let lib_a = base.join("LibA.library");
        let lib_b = base.join("LibB.library");
        fs::create_dir_all(lib_a.join("images")).unwrap();
        fs::create_dir_all(lib_b.join("images")).unwrap();
        let meta_a = lib_a.join("metadata.json");
        fs::write(&meta_a, "{}").unwrap();
        fs::write(lib_b.join("metadata.json"), "{}").unwrap();

        let my_pid = std::process::id() as libc::c_int;
        let norm_a = norm_path_str(&lib_a);
        let pref_a = format!("{norm_a}/");
        let ci_a = is_case_insensitive_fs(&lib_a);
        let norm_b = norm_path_str(&lib_b);
        let pref_b = format!("{norm_b}/");
        let ci_b = is_case_insensitive_fs(&lib_b);

        // Open a file inside LibA: self PID holds LibA, NOT LibB.
        let held = File::open(&meta_a).unwrap();
        assert!(matches!(
            darwin_proc::pid_holds_library(my_pid, &norm_a, &pref_a, ci_a),
            PidProbe::Holding(_)
        ));
        assert_eq!(
            darwin_proc::pid_holds_library(my_pid, &norm_b, &pref_b, ci_b),
            PidProbe::NotHolding
        );

        // Close file -> no longer holding LibA.
        drop(held);
        assert_eq!(
            darwin_proc::pid_holds_library(my_pid, &norm_a, &pref_a, ci_a),
            PidProbe::NotHolding
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn guard_refuses_managed_on_network_profile_and_allows_inplace_with_local_state_dir() {
        let base = temp_base("netvol_guard");
        let managed_dir = base.join("NetManaged.trovelib");
        let mut st = trove_store::Store::create_managed(&managed_dir, "NetManaged").unwrap();
        // Before setting net_profile=on, local ManagedV1 is writable.
        ensure_writable(&managed_dir, false).expect("local managed lib must be writable");

        let existing = Library::open(&managed_dir, None).unwrap();
        ensure_writable_for_lib(&managed_dir, Some(&existing), false).unwrap();
        // An open handle must see a change committed through a separate connection.
        st.set_net_profile(trove_store::NetProfile::On).unwrap();
        assert!(ensure_writable_for_lib(&managed_dir, Some(&existing), false).is_err());
        drop(existing);
        drop(st);

        let err = ensure_writable(&managed_dir, false)
            .expect_err("ManagedV1 with net_profile=on must be refused by ensure_writable");
        assert!(
            err.to_string().contains("In-Place") || err.to_string().contains("网络挂载卷"),
            "unexpected error: {err}"
        );

        let loaded_managed = trove_core::Library::open(&managed_dir, None).unwrap();
        let err_loaded = ensure_writable_for_lib(&managed_dir, Some(&loaded_managed), false)
            .expect_err("ensure_writable_for_lib must refuse ManagedV1 with network_mount_readonly");
        assert!(
            err_loaded.to_string().contains("In-Place")
                || err_loaded.to_string().contains("网络挂载卷"),
            "unexpected error: {err_loaded}"
        );
        drop(loaded_managed);

        // In-Place library with local STATE_DIR catalog MUST remain writable even with net_profile=on.
        let inplace_root = base.join("NasPhotos");
        let state_dir = base.join("local_state");
        fs::create_dir_all(&inplace_root).unwrap();
        fs::create_dir_all(&state_dir).unwrap();
        let ip_opts = trove_store::InPlaceOpenOptions {
            name: Some("NasPhotos".to_string()),
            ..Default::default()
        };
        let ip_lib =
            trove_core::Library::open_inplace(&inplace_root, &state_dir, &ip_opts).unwrap();
        {
            let mtx = ip_lib.store.as_ref().expect("InPlace store");
            let mut st = mtx.lock().unwrap();
            st.set_net_profile(trove_store::NetProfile::On)
                .expect("InPlace with local STATE_DIR catalog must allow setting net_profile=on");
            assert!(st.is_writable());
            assert!(!st.is_network_mount_readonly());
        }
        ensure_writable_for_lib(&inplace_root, Some(&ip_lib), false)
            .expect("InPlace with local STATE_DIR catalog must be writable even under net_profile=on");
        drop(ip_lib);

        let _ = fs::remove_dir_all(&base);
    }
}
