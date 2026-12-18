//! M2 + M3 C-ABI exports (63 -> 67 total):
//! `.trovelib` creation, library probing, true Redo, history state introspection,
//! WAL checkpointing, async Eagle `.library` -> `.trovelib` migration handle,
//! and M3 In-Place open / reconcile + SQLite v7 workflow read/mutate APIs.

mod lifecycle;
mod workflow_get;
mod workflow_mutate;

pub(crate) use lifecycle::history_state_for_lib;
pub use lifecycle::{
    trove_lib_checkpoint, trove_lib_create_managed_json, trove_lib_history_state_json,
    trove_lib_open_inplace, trove_lib_probe_json, trove_lib_reconcile_paths_json,
    trove_migrate_cancel, trove_migrate_eagle_start, trove_migrate_free,
    trove_migrate_poll_json, trove_redo_json, TroveMigrateJob,
};
pub use workflow_get::trove_lib_workflow_get_json;
pub use workflow_mutate::trove_lib_workflow_mutate_json;
