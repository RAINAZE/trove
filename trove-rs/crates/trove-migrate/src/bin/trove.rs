//! Thin `trove` CLI binary delegating to the shared `trove_migrate::cli` runner
//! (also exported via C-ABI `#78 trove_cli_run` in `libtrove_ffi.dylib`).

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = trove_migrate::cli::cli_run(&args);
    ExitCode::from(code.clamp(0, 255) as u8)
}
