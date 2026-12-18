//! Unified v0.8.0 C-ABI exports (75 -> 77 total):
//! - `trove_mcp_run_stdio`: runs the unified Rust MCP 2.0 server in-process inside
//!   `TroveNative.app --mcp` (supporting both stdio and optional `--http` transport) with zero
//!   extra binary bloat.
//! - `trove_ingest_set_semantic_bridge`: registers or clears a thread-safe Swift ANE SigLIP 2
//!   callback invoked by `POST /api/ai/semantic-search` (with Rust-side `mcp_context = true`
//!   privacy filtering before returning results).

use std::ffi::{c_void, CStr};
use std::os::raw::c_char;

use crate::ffi_guard;
use crate::ingest_ffi::TroveIngestRuntime;

/// Callback signature invoked on a Rust HTTP worker thread to query Swift's local ANE SigLIP 2
/// engine. Must return a `malloc`/`strdup`-allocated UTF-8 JSON C string (freed by Rust via
/// `libc::free`) or `NULL`.
pub type TroveSemanticBridgeCallback = Option<
    extern "C" fn(user_data: *mut c_void, request_json_utf8: *const c_char) -> *mut c_char,
>;

/// Run the Trove MCP 2.0 JSON-RPC server in-process using C `argc`/`argv`.
/// Returns `0` on clean EOF / `--version` or non-zero exit code on invalid arguments/library.
#[no_mangle]
pub extern "C" fn trove_mcp_run_stdio(argc: i32, argv: *const *const c_char) -> i32 {
    ffi_guard(2, || {
        if argc <= 0 || argv.is_null() {
            return trove_mcp::run_mcp_stdio_from_args(&[]);
        }
        let n = (argc as usize).min(4096);
        let mut args = Vec::with_capacity(n);
        for idx in 0..n {
            let p = unsafe { *argv.add(idx) };
            if p.is_null() {
                args.push(String::new());
            } else {
                let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
                args.push(s);
            }
        }
        trove_mcp::run_mcp_stdio_from_args(&args)
    })
}

/// Register (or clear when `cb == NULL`) the local AI semantic search bridge callback on `rt`.
/// Passing `NULL` acquires a write lock so any in-flight callback finishes before this returns.
#[no_mangle]
pub extern "C" fn trove_ingest_set_semantic_bridge(
    rt: *mut TroveIngestRuntime,
    cb: TroveSemanticBridgeCallback,
    user_data: *mut c_void,
) -> bool {
    ffi_guard(false, || {
        if rt.is_null() {
            return false;
        }
        let runtime = unsafe { &*rt };
        runtime.set_semantic_bridge(cb, user_data);
        true
    })
}

/// Run the unified `trove` CLI in-process using standard C `argc`/`argv` (`argv[0]` = program name,
/// skipped; `argv[1..argc]` forwarded to `trove_migrate::cli::cli_run`), enabling thin CLI launchers
/// to dynamically share `libtrove_ffi.dylib` (Plan C, C-ABI slot #78/78).
#[no_mangle]
pub extern "C" fn trove_cli_run(argc: i32, argv: *const *const c_char) -> i32 {
    ffi_guard(2, || {
        if argc <= 1 || argv.is_null() {
            return trove_migrate::cli::cli_run(&[]);
        }
        let n = (argc as usize).min(4096);
        let mut args = Vec::with_capacity(n.saturating_sub(1));
        for idx in 1..n {
            let p = unsafe { *argv.add(idx) };
            if p.is_null() {
                args.push(String::new());
            } else {
                let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
                args.push(s);
            }
        }
        trove_migrate::cli::cli_run(&args)
    })
}
