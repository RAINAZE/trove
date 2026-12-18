//! Unified domain action registry (`list_actions`), schema validator, dry-run previewer,
//! and executor (`run_action` / `run_action_with_lib`) — aligned with `src/eagle_action_*.py`.

pub mod catalog;
pub mod dispatch;
pub mod preview;

pub use catalog::{action_mutates_library, list_actions};
pub use dispatch::{run_action, run_action_with_lib, run_action_with_lib_ex};
