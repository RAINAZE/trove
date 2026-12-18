//! Maintenance, governance, resolution & shell-integration CLI subcommands:
//! `health`, `compact`, `action`, `resolve`, `refs`, `completions`.

use serde_json::{json, Map, Value};
use std::path::PathBuf;
use trove_core::platform::state_dir_default;
use trove_core::Library;
use trove_store::{
    is_cloud_evicted_path, probe_library, AssetRefRow, BitRotCheckOptions, LibraryKind,
};
use trove_write::actions::catalog::list_actions;
use trove_write::actions::dispatch::run_action_with_lib;

use super::{
    canonical_asset_uri_for, effective_library_id, extract_id_from_uri_or_raw, format_asset_json,
    lookup_asset_sha256, open_store_auto, read_ids_spec, resolve_library_path, split_flag,
    take_val, CliOutput, CLI_JSON_SCHEMA_VERSION, EXIT_CONFLICT, EXIT_DATALESS, EXIT_OK,
    EXIT_PRIVACY_DENIED, EXIT_RUNTIME, EXIT_USAGE,
};

// ============================================================================
// Subcommand: health & compact
// ============================================================================

pub(super) fn cmd_health(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove health [LIB] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --verify-sha256      Run incremental SHA-256 bit-rot check on local CAS-hashed assets\n",
        "  --sample <N>         Maximum assets to verify per pass (implies --verify-sha256)\n",
        "  --after <ASSET_ID>   Resume bit-rot cursor strictly after this asset ID (implies --verify-sha256)\n",
        "  --max-bytes <N>      Byte budget cap for bit-rot pass (implies --verify-sha256)\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries & auto-discovery)\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut verify_sha256 = false;
    let mut sample_limit: Option<usize> = None;
    let mut after_asset_id: Option<String> = None;
    let mut max_bytes: Option<u64> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--verify-sha256" => verify_sha256 = true,
            "--sample" => match take_val(args, &mut i, inline, "--sample") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => {
                        sample_limit = Some(n);
                        verify_sha256 = true;
                    }
                    Err(_) => return CliOutput::err(2, format!("invalid --sample '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--after" => match take_val(args, &mut i, inline, "--after") {
                Ok(v) => {
                    after_asset_id = Some(v);
                    verify_sha256 = true;
                }
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--max-bytes" => match take_val(args, &mut i, inline, "--max-bytes") {
                Ok(v) => match v.parse::<u64>() {
                    Ok(n) => {
                        max_bytes = Some(n);
                        verify_sha256 = true;
                    }
                    Err(_) => return CliOutput::err(2, format!("invalid --max-bytes '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(&lib_p, Some(&eff_state));

    let bit_rot_opts = if verify_sha256 {
        Some(BitRotCheckOptions {
            verify_sha256: true,
            sample_limit,
            after_asset_id,
            max_bytes,
        })
    } else {
        None
    };

    match probed.library_kind {
        LibraryKind::TroveManaged | LibraryKind::InPlace => {
            let store = match open_store_auto(&lib_p, state_dir.as_deref()) {
                Ok(s) => s,
                Err(e) => return CliOutput::err(1, e, as_json),
            };
            match store.health_check_ex(bit_rot_opts.as_ref()) {
                Ok(rep) => {
                    let exit = if rep.ok { 0 } else { 1 };
                    if as_json {
                        CliOutput {
                            exit_code: exit,
                            stdout: serde_json::to_string_pretty(&rep).unwrap_or_default(),
                            stderr: String::new(),
                        }
                    } else {
                        let mut line = format!(
                            "Health [{}]: ok={}, schema=v{}, assets={}, missing={}, orphan_media={}, fk_violations={}, db={} bytes, freelist={} bytes, conflicts={}",
                            store.library_id(),
                            rep.ok,
                            rep.schema_version,
                            rep.asset_count,
                            rep.missing_assets,
                            rep.orphan_media_count,
                            rep.foreign_key_violations,
                            rep.db_size_bytes,
                            rep.freelist_bytes,
                            rep.sync_conflict_files.len()
                        );
                        if let Some(br) = rep.bit_rot.as_ref() {
                            line.push_str(&format!(
                                ", bit_rot=(checked={}, corrupted={}, skipped_cloud={}, skipped_no_hash={}, full_pass={}, next_cursor={})",
                                br.checked,
                                br.corrupted.len(),
                                br.skipped_cloud_evicted,
                                br.skipped_no_hash,
                                br.completed_full_pass,
                                br.next_cursor_asset_id.as_deref().unwrap_or("-")
                            ));
                        }
                        CliOutput {
                            exit_code: exit,
                            stdout: line,
                            stderr: String::new(),
                        }
                    }
                }
                Err(e) => CliOutput::err(1, format!("health check failed: {e}"), as_json),
            }
        }
        LibraryKind::EagleLegacy => {
            let lib = match Library::open(&lib_p, None) {
                Ok(l) => l,
                Err(e) => return CliOutput::err(1, format!("failed opening Eagle library: {e}"), as_json),
            };
            let missing_assets = lib
                .records
                .iter()
                .filter(|r| {
                    !r.is_deleted
                        && !r.is_virtual()
                        && r.original.as_ref().map(|p| !p.exists()).unwrap_or(true)
                })
                .count();
            let rep = json!({
                "ok": true,
                "kind": "eagle_legacy",
                "assetCount": lib.records.len(),
                "folderCount": lib.flat_folders.len(),
                "missingAssets": missing_assets,
            });
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Health [eagle_legacy]: ok=true, assets={}, folders={}, missing={}",
                    lib.records.len(),
                    lib.flat_folders.len(),
                    missing_assets
                ))
            }
        }
        LibraryKind::PlainDir => {
            CliOutput::err(1, format!("unrecognized library path: {}", lib_p.display()), as_json)
        }
    }
}

pub(super) fn cmd_compact(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove compact [LIB] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries & auto-discovery)\n",
        "  --dry-run            Inspect reclaimable freelist & undo size without compacting\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut dry_run = false;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    if dry_run {
        let store = match open_store_auto(&lib_p, state_dir.as_deref()) {
            Ok(s) => s,
            Err(e) => return CliOutput::err(1, e, as_json),
        };
        return match store.health_check() {
            Ok(h) => {
                let preview = json!({
                    "ok": true,
                    "dryRun": true,
                    "dbSizeBytes": h.db_size_bytes,
                    "freelistBytes": h.freelist_bytes,
                    "undoEntries": h.undo_entries,
                    "undoBytes": h.undo_bytes,
                });
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&preview).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "[dry-run] Catalog is {} bytes ({} freelist bytes, {} undo entries / {} bytes)",
                        h.db_size_bytes, h.freelist_bytes, h.undo_entries, h.undo_bytes
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("compact dry-run failed: {e}"), as_json),
        };
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(&lib_p, Some(&eff_state));
    if probed.has_sync_conflict {
        return CliOutput::err(
            1,
            "compact refused: cloud sync conflict detected (library is in read-only protection mode)",
            as_json,
        );
    }
    if probed.library_kind == LibraryKind::TroveManaged {
        if let Err(e) = trove_write::guard::ensure_writable(&lib_p, false) {
            return CliOutput::err(1, format!("compact refused: {e}"), as_json);
        }
    }
    let _write_lock = match trove_write::guard::acquire_write_lock_in(
        &eff_state,
        &lib_p,
        trove_write::guard::DEFAULT_LOCK_TIMEOUT,
    ) {
        Ok(lock) => lock,
        Err(e) => return CliOutput::err(1, format!("compact refused: {e}"), as_json),
    };

    let mut store = match open_store_auto(&lib_p, state_dir.as_deref()) {
        Ok(s) => s,
        Err(e) => return CliOutput::err(1, e, as_json),
    };
    if store.has_sync_conflict() {
        return CliOutput::err(
            1,
            format!(
                "compact refused: sync conflict files detected ({})",
                store.sync_conflict_files().join(", ")
            ),
            as_json,
        );
    }
    if !store.is_writable() {
        return CliOutput::err(
            1,
            "compact refused: library is read-only or offline",
            as_json,
        );
    }
    if std::fs::metadata(store.db_path())
        .map(|m| m.permissions().readonly())
        .unwrap_or(false)
    {
        return CliOutput::err(
            1,
            format!("compact refused: catalog database is read-only ({})", store.db_path().display()),
            as_json,
        );
    }

    match store.compact() {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Compacted '{}': {} -> {} bytes (freed {} bytes, pruned {} undo entries)",
                    lib_p.display(),
                    rep.before_bytes,
                    rep.after_bytes,
                    rep.freed_bytes,
                    rep.pruned_undo_entries
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("compact failed: {e}"), as_json),
    }
}


// ============================================================================
// Subcommand: action
// ============================================================================

fn parse_cli_param_value(raw: &str) -> Value {
    let t = raw.trim();
    if matches!(t, "true" | "false" | "null")
        || t.starts_with('[')
        || t.starts_with('{')
        || t.starts_with('"')
        || t.parse::<i64>().is_ok()
        || t.parse::<f64>().is_ok()
    {
        if let Ok(v) = serde_json::from_str::<Value>(t) {
            return v;
        }
    }
    Value::String(raw.to_string())
}

pub(super) fn cmd_action(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove action [LIB] <ACTION> [OPTIONS]\n",
        "       trove action --list [--json]\n",
        "\n",
        "Options:\n",
        "  --list               List all registered Trove domain actions\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --params <JSON>      JSON object of action parameters\n",
        "  --param <KEY=VAL>    Repeatable parameter entry (JSON literal or string)\n",
        "  --apply              Execute action (default is safe dry-run preview)\n",
        "  --force              Inject force=true into parameters\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut list_only = false;
    let mut lib_path: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut params_map: Map<String, Value> = Map::new();
    let mut apply = false;
    let mut force = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--list" => list_only = true,
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--params" => match take_val(args, &mut i, inline, "--params") {
                Ok(v) => match serde_json::from_str::<Value>(&v) {
                    Ok(Value::Object(map)) => {
                        for (k, val) in map {
                            params_map.insert(k, val);
                        }
                    }
                    Ok(_) => return CliOutput::err(2, "--params must be a JSON object", as_json),
                    Err(e) => return CliOutput::err(2, format!("invalid --params JSON: {e}"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--param" | "-p" => match take_val(args, &mut i, inline, "--param") {
                Ok(v) => match v.split_once('=') {
                    Some((k, val)) if !k.trim().is_empty() => {
                        params_map.insert(k.trim().to_string(), parse_cli_param_value(val));
                    }
                    _ => return CliOutput::err(2, format!("--param must be KEY=VALUE (got {v:?})"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--apply" => apply = true,
            "--force" => force = true,
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') => positionals.push(other.to_string()),
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    if list_only {
        let actions = list_actions();
        if as_json {
            let out = json!({"ok": true, "count": actions.len(), "actions": actions});
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            let mut lines = Vec::with_capacity(actions.len() + 1);
            lines.push(format!("Registered Trove actions ({}):", actions.len()));
            for a in &actions {
                let name = a.get("name").and_then(Value::as_str).unwrap_or("");
                let desc = a.get("description").and_then(Value::as_str).unwrap_or("");
                let mutates = a.get("mutates").and_then(Value::as_bool).unwrap_or(false);
                lines.push(format!(
                    "  {name:<26} [{}]  {desc}",
                    if mutates { "write" } else { "read " }
                ));
            }
            return CliOutput::ok(lines.join("\n"));
        }
    }

    let action_name: String = match positionals.as_slice() {
        [a] => a.clone(),
        [lib_pos, a] if lib_path.is_none() => {
            lib_path = Some(PathBuf::from(lib_pos));
            a.clone()
        }
        [] => return CliOutput::err(2, format!("missing <ACTION> (or pass --list)\n\n{usage}"), as_json),
        _ => return CliOutput::err(2, format!("too many positional arguments\n\n{usage}"), as_json),
    };

    if force {
        params_map.insert("force".to_string(), Value::Bool(true));
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    // Fail-closed Private Vault guard for CLI actions
    let act_lower = action_name.to_ascii_lowercase();
    if act_lower.starts_with("vault_folders.") || act_lower.starts_with("folder.password") {
        return CliOutput::err(
            1,
            format!("action '{action_name}' is blocked in privacy-safe CLI mode"),
            as_json,
        );
    }
    if !lib.effective_vault_folder_ids.is_empty() {
        let mut ref_ids: Vec<String> = Vec::new();
        for k in ["id", "assetId", "asset_id", "itemId", "item_id", "srcId", "dstId"] {
            if let Some(s) = params_map.get(k).and_then(Value::as_str) {
                ref_ids.push(s.to_string());
            }
        }
        for k in ["ids", "assetIds", "asset_ids", "itemIds", "item_ids"] {
            if let Some(arr) = params_map.get(k).and_then(Value::as_array) {
                for v in arr {
                    if let Some(s) = v.as_str() {
                        ref_ids.push(s.to_string());
                    }
                }
            }
        }
        for aid in &ref_ids {
            if let Some(rec) = lib.id_to_idx.get(aid).and_then(|&idx| lib.records.get(idx)) {
                if lib.is_item_in_vault(rec) {
                    return CliOutput::err(
                        1,
                        format!("refused action '{action_name}': asset is protected by Private Vault ({aid})"),
                        as_json,
                    );
                }
            }
            if lib.is_folder_in_vault(aid) {
                return CliOutput::err(
                    1,
                    format!("refused action '{action_name}': folder is protected by Private Vault ({aid})"),
                    as_json,
                );
            }
        }
        let mut ref_fids: Vec<String> = Vec::new();
        for k in ["folderId", "folder_id", "folder", "parentId", "parent_id", "targetFolderId"] {
            if let Some(s) = params_map.get(k).and_then(Value::as_str) {
                ref_fids.push(s.to_string());
            }
        }
        for k in ["folderIds", "folder_ids", "folders", "addFolders", "removeFolders"] {
            if let Some(arr) = params_map.get(k).and_then(Value::as_array) {
                for v in arr {
                    if let Some(s) = v.as_str() {
                        ref_fids.push(s.to_string());
                    }
                }
            }
        }
        for fid in &ref_fids {
            if lib.is_folder_in_vault(fid) {
                return CliOutput::err(
                    1,
                    format!("refused action '{action_name}': folder is protected by Private Vault ({fid})"),
                    as_json,
                );
            }
        }
    }

    let dry_run = !apply;
    match run_action_with_lib(&action_name, &lib_p, Some(&lib), Some(&params_map), dry_run) {
        Ok(val) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&val).unwrap_or_default())
            } else if dry_run {
                let preview = val
                    .get("preview")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(Value::as_str)
                            .collect::<Vec<_>>()
                            .join("\n")
                    })
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| serde_json::to_string_pretty(&val).unwrap_or_default());
                CliOutput::ok(format!(
                    "[dry-run] action '{action_name}' (pass --apply to commit):\n{preview}"
                ))
            } else {
                CliOutput::ok(format!(
                    "Executed action '{action_name}': {}",
                    serde_json::to_string(&val).unwrap_or_default()
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("action '{action_name}' failed: {e}"), as_json),
    }
}


// ============================================================================
// Subcommand: resolve (3-tier CAS self-healing trove://a/<lib>/<id> resolver)
// ============================================================================

#[derive(Debug, Default)]
struct ParsedTroveAssetRef {
    library_hint: Option<String>,
    asset_id: Option<String>,
    sha256: Option<String>,
    rev: Option<i64>,
    t: Option<String>,
    xywh: Option<String>,
    page: Option<i64>,
}

fn parse_trove_asset_ref(raw: &str) -> ParsedTroveAssetRef {
    let mut out = ParsedTroveAssetRef::default();
    let trimmed = raw.trim();
    if let Some(hex) = trimmed.strip_prefix("sha256:") {
        let h = hex.trim().to_ascii_lowercase();
        if !h.is_empty() {
            out.sha256 = Some(h);
        }
        return out;
    }
    let (base, query_opt) = match trimmed.split_once('?') {
        Some((b, q)) => (b, Some(q)),
        None => (trimmed, None),
    };
    if let Some(rest) = base.strip_prefix("trove://a/") {
        let mut segs = rest.split('/');
        if let Some(lib_seg) = segs.next().map(str::trim).filter(|s| !s.is_empty()) {
            out.library_hint = Some(lib_seg.to_string());
        }
        if let Some(id_seg) = segs.next().map(str::trim).filter(|s| !s.is_empty()) {
            out.asset_id = Some(id_seg.to_string());
        }
    } else if let Some(rest) = base.strip_prefix("trove://item/") {
        let id_seg = rest.trim().trim_matches('/');
        if !id_seg.is_empty() {
            out.asset_id = Some(id_seg.to_string());
        }
    } else if !base.is_empty() {
        out.asset_id = Some(base.to_string());
    }

    if let Some(q) = query_opt {
        for pair in q.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                let val = v.trim();
                if val.is_empty() {
                    continue;
                }
                match k.trim().to_ascii_lowercase().as_str() {
                    "sha256" => out.sha256 = Some(val.to_ascii_lowercase()),
                    "rev" | "revision" => out.rev = val.parse::<i64>().ok(),
                    "t" | "time" => out.t = Some(val.to_string()),
                    "xywh" => out.xywh = Some(val.to_string()),
                    "page" => out.page = val.parse::<i64>().ok(),
                    _ => {}
                }
            }
        }
    }
    out
}

fn find_asset_by_sha256_cas(lib: &Library, sha_query: &str) -> Option<String> {
    let q = sha_query.trim().to_ascii_lowercase();
    if q.len() < 8 || !q.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mtx = lib.store.as_ref()?;
    let guard = mtx.lock().ok()?;
    let like_pat = format!("{q}%");
    let mut stmt = guard
        .conn()
        .prepare(
            "SELECT id FROM assets
             WHERE is_deleted = 0 AND content_sha256 IS NOT NULL AND length(content_sha256) > 0
               AND LOWER(hex(content_sha256)) LIKE ?1
             ORDER BY mtime_ms DESC LIMIT 32",
        )
        .ok()?;
    let rows = stmt
        .query_map([like_pat], |r| r.get::<_, String>(0))
        .ok()?;
    for id in rows.flatten() {
        if let Some(&idx) = lib.id_to_idx.get(&id) {
            let rec = &lib.records[idx];
            if !rec.is_deleted && !lib.is_item_in_vault(rec) && !lib.is_rec_mcp_hidden(rec) {
                return Some(id);
            }
        }
    }
    None
}

pub(super) fn cmd_resolve(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove resolve <URI_OR_ID> [OPTIONS]\n",
        "\n",
        "3-tier CAS self-healing resolver for `trove://a/<lib>/<id>[?sha256=&rev=&t=&xywh=&page=]`.\n",
        "If the primary ID is missing or deleted and `sha256=` is present, automatically heals via\n",
        "content_sha256 CAS lookup. Private Vault assets are strictly isolated fail-closed.\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --format <FMT>       Output format: table | json | path | uri | openassetio (default: table)\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --privacy-safe       Enforce Private Vault isolation (default: ON, fail-closed)\n",
        "  --json               Emit JSON output (alias for --format json)"
    );

    let mut target: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut fmt = "table".to_string();
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--format" | "-f" => match take_val(args, &mut i, inline, "--format") {
                Ok(v) => {
                    fmt = v.to_ascii_lowercase();
                    if fmt == "json" || fmt == "openassetio" {
                        as_json = true;
                    }
                }
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--privacy-safe" => {}
            "--json" => {
                as_json = true;
                if fmt == "table" {
                    fmt = "json".to_string();
                }
            }
            other if !other.starts_with('-') && target.is_none() => {
                target = Some(other.to_string());
            }
            other => {
                return CliOutput::err(
                    EXIT_USAGE,
                    format!("unknown argument '{other}'\n\n{usage}"),
                    as_json,
                )
            }
        }
        i += 1;
    }

    let Some(raw_target) = target else {
        return CliOutput::err(EXIT_USAGE, format!("missing <URI_OR_ID>\n\n{usage}"), as_json);
    };
    if !matches!(
        fmt.as_str(),
        "table" | "json" | "path" | "uri" | "openassetio"
    ) {
        return CliOutput::err(
            EXIT_USAGE,
            format!("invalid --format '{fmt}' (expected table|json|path|uri|openassetio)"),
            as_json,
        );
    }

    let parsed = parse_trove_asset_ref(&raw_target);
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(EXIT_USAGE, format!("{e}\n\n{usage}"), as_json),
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => {
            return CliOutput::err(
                EXIT_RUNTIME,
                format!("failed opening library: {e}"),
                as_json,
            )
        }
    };

    // Tier 1: direct ID lookup (strict Private Vault / NO_MCP check)
    let mut resolved_id: Option<String> = None;
    let mut resolved_by = "id";
    let mut healed = false;

    if let Some(ref want_id) = parsed.asset_id {
        if let Some(&idx) = lib.id_to_idx.get(want_id) {
            let rec = &lib.records[idx];
            if lib.is_item_in_vault(rec) || lib.is_rec_mcp_hidden(rec) {
                return CliOutput::err(
                    EXIT_PRIVACY_DENIED,
                    format!("asset '{want_id}' is protected by Private Vault isolation"),
                    as_json,
                );
            }
            if !rec.is_deleted {
                resolved_id = Some(rec.id.clone());
            }
        }
    }

    // Tier 2: CAS SHA-256 self-healing lookup when primary ID is missing/deleted
    if resolved_id.is_none() {
        if let Some(ref sha) = parsed.sha256 {
            if let Some(healed_id) = find_asset_by_sha256_cas(&lib, sha) {
                resolved_id = Some(healed_id);
                resolved_by = "sha256_cas";
                healed = parsed.asset_id.is_some();
            }
        }
    }

    let Some(final_id) = resolved_id else {
        return CliOutput::err(
            EXIT_RUNTIME,
            format!("could not resolve '{raw_target}' (neither ID nor sha256 CAS matched a visible asset)"),
            as_json,
        );
    };

    let rec = &lib.records[lib.id_to_idx[&final_id]];
    let lib_id = effective_library_id(&lib, state_dir.as_deref());
    let sha = lookup_asset_sha256(&lib, &final_id);
    let mut canonical_uri = canonical_asset_uri_for(&lib, state_dir.as_deref(), &final_id, sha.as_deref());
    let mut extra_params: Vec<String> = Vec::new();
    if let Some(rv) = parsed.rev {
        extra_params.push(format!("rev={rv}"));
    }
    if let Some(ref t) = parsed.t {
        extra_params.push(format!("t={t}"));
    }
    if let Some(ref xywh) = parsed.xywh {
        extra_params.push(format!("xywh={xywh}"));
    }
    if let Some(pg) = parsed.page {
        extra_params.push(format!("page={pg}"));
    }
    if !extra_params.is_empty() {
        let sep = if canonical_uri.contains('?') { '&' } else { '?' };
        canonical_uri.push(sep);
        canonical_uri.push_str(&extra_params.join("&"));
    }

    // Tier 3: Optional revision lookup
    let mut revision_info = Value::Null;
    let mut resolved_path = rec.original.clone();
    if let Some(want_rev) = parsed.rev {
        if let Some(ref mtx) = lib.store {
            if let Ok(guard) = mtx.lock() {
                if let Ok(rev_list) = guard.list_revisions(&final_id) {
                    if let Some(rv) = rev_list
                        .revisions
                        .iter()
                        .find(|r| r.rev_num == want_rev)
                    {
                        if !rv.rel_path.trim().is_empty() {
                            let cand = lib.path.join(&rv.rel_path);
                            if cand.exists() {
                                resolved_path = Some(cand);
                            }
                        }
                        revision_info = serde_json::to_value(rv).unwrap_or(Value::Null);
                    }
                }
            }
        }
    }

    let is_dataless = resolved_path
        .as_deref()
        .is_some_and(is_cloud_evicted_path);
    let path_str = resolved_path
        .as_ref()
        .map(|p| p.to_string_lossy().into_owned());
    let exit_code = if is_dataless { EXIT_DATALESS } else { EXIT_OK };

    match fmt.as_str() {
        "path" => CliOutput {
            exit_code,
            stdout: path_str.unwrap_or_default(),
            stderr: String::new(),
        },
        "uri" => CliOutput {
            exit_code,
            stdout: canonical_uri,
            stderr: String::new(),
        },
        "openassetio" => {
            let mime = format!("application/octet-stream; ext={}", rec.ext);
            let out = json!({
                "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                "ok": !is_dataless,
                "entityReference": canonical_uri,
                "traits": {
                    "openassetio-mediacreation:content.LocatableContent": {
                        "location": path_str.as_deref().map(|p| format!("file://{p}")),
                        "isDataless": is_dataless,
                    },
                    "openassetio-mediacreation:content.MimeType": {
                        "mimeType": mime,
                    },
                    "trove:asset.Identity": {
                        "libraryId": lib_id,
                        "assetId": final_id,
                        "sha256": sha,
                        "healed": healed,
                        "resolvedBy": resolved_by,
                        "originalId": parsed.asset_id,
                    },
                    "trove:asset.Anchor": {
                        "rev": parsed.rev,
                        "t": parsed.t,
                        "xywh": parsed.xywh,
                        "page": parsed.page,
                    }
                },
                "revision": revision_info,
            });
            CliOutput {
                exit_code,
                stdout: serde_json::to_string_pretty(&out).unwrap_or_default(),
                stderr: String::new(),
            }
        }
        "json" => {
            let out = json!({
                "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                "ok": !is_dataless,
                "input": raw_target,
                "libraryId": lib_id,
                "libraryHint": parsed.library_hint,
                "originalId": parsed.asset_id,
                "resolvedId": final_id,
                "resolvedBy": resolved_by,
                "healed": healed,
                "canonicalUri": canonical_uri,
                "sha256": sha,
                "path": path_str,
                "isDataless": is_dataless,
                "anchor": {
                    "rev": parsed.rev,
                    "t": parsed.t,
                    "xywh": parsed.xywh,
                    "page": parsed.page,
                },
                "revision": revision_info,
                "item": format_asset_json(&lib, rec),
            });
            CliOutput {
                exit_code,
                stdout: serde_json::to_string_pretty(&out).unwrap_or_default(),
                stderr: String::new(),
            }
        }
        _ => {
            let mut line = format!(
                "{}\t{}\t{}\tresolved_by={}\thealed={}\tpath={}",
                final_id,
                canonical_uri,
                rec.name,
                resolved_by,
                healed,
                path_str.as_deref().unwrap_or("-")
            );
            if is_dataless {
                line.push_str("\t[SF_DATALESS]");
            }
            CliOutput {
                exit_code,
                stdout: line,
                stderr: String::new(),
            }
        }
    }
}


// ============================================================================
// Subcommand: refs (`trove refs <list|add|remove>`)
// ============================================================================

pub(super) fn cmd_refs(args: &[String], stdin_override: Option<&str>) -> CliOutput {
    let usage = concat!(
        "Usage:\n",
        "  trove refs list [ASSET_ID] [--uri <TARGET_URI>] [--ids <CSV|->] [--lib <LIB>] [--json]\n",
        "  trove refs add <ASSET_ID> --uri <TARGET_URI> [--kind <KIND>] [--title <TITLE>] [--note <NOTE>] [--id <REF_ID>] [--lib <LIB>] [--json]\n",
        "  trove refs remove <REF_ID> [--lib <LIB>] [--json]\n",
        "\n",
        "Manage external backlinks / Used-In references (`asset_refs`: Obsidian/Figma/Blender/Xcode).\n",
        "Private Vault assets are strictly isolated (exit code 4)."
    );

    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help") {
        return CliOutput::ok(usage);
    }
    let sub = args[0].as_str();
    let rest = &args[1..];

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut target_uri: Option<String> = None;
    let mut ref_kind = "custom".to_string();
    let mut title = String::new();
    let mut note = String::new();
    let mut explicit_ref_id: Option<String> = None;
    let mut batch_ids: Vec<String> = Vec::new();
    let mut positionals: Vec<String> = Vec::new();
    let mut as_json = false;

    let mut i = 0usize;
    while i < rest.len() {
        let raw = rest[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(rest, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--uri" | "--target-uri" => match take_val(rest, &mut i, inline, flag) {
                Ok(v) => target_uri = Some(v),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--kind" => match take_val(rest, &mut i, inline, "--kind") {
                Ok(v) => ref_kind = v,
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--title" => match take_val(rest, &mut i, inline, "--title") {
                Ok(v) => title = v,
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--note" => match take_val(rest, &mut i, inline, "--note") {
                Ok(v) => note = v,
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--id" | "--ref-id" => match take_val(rest, &mut i, inline, flag) {
                Ok(v) => explicit_ref_id = Some(v),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--ids" => match take_val(rest, &mut i, inline, "--ids") {
                Ok(v) => batch_ids.extend(read_ids_spec(&v, stdin_override)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--state-dir" => match take_val(rest, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') => positionals.push(other.to_string()),
            other => {
                return CliOutput::err(
                    EXIT_USAGE,
                    format!("unknown argument '{other}'\n\n{usage}"),
                    as_json,
                )
            }
        }
        i += 1;
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(EXIT_USAGE, format!("{e}\n\n{usage}"), as_json),
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => {
            return CliOutput::err(EXIT_RUNTIME, format!("failed opening library: {e}"), as_json)
        }
    };
    let Some(ref mtx) = lib.store else {
        return CliOutput::err(
            EXIT_CONFLICT,
            "refs requires a native .trovelib or In-Place library",
            as_json,
        );
    };

    match sub {
        "list" | "ls" => {
            let mut target_asset_ids: Vec<String> = batch_ids;
            if let Some(p0) = positionals.first() {
                if let Some(aid) = extract_id_from_uri_or_raw(p0) {
                    target_asset_ids.push(aid);
                }
            }
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let mut refs_out: Vec<AssetRefRow> = Vec::new();
            let mut appearances = Value::Null;

            if let Some(ref uri) = target_uri {
                match guard.load_asset_refs_by_uri(uri) {
                    Ok(rows) => {
                        for row in rows {
                            let visible = lib
                                .id_to_idx
                                .get(&row.asset_id)
                                .is_some_and(|&i| {
                                    let rec = &lib.records[i];
                                    !rec.is_deleted
                                        && !lib.is_item_in_vault(rec)
                                        && !lib.is_rec_mcp_hidden(rec)
                                });
                            if visible {
                                refs_out.push(row);
                            }
                        }
                    }
                    Err(e) => return CliOutput::err(EXIT_RUNTIME, e.to_string(), as_json),
                }
            } else if !target_asset_ids.is_empty() {
                for aid in &target_asset_ids {
                    let Some(&idx) = lib.id_to_idx.get(aid) else {
                        return CliOutput::err(
                            EXIT_RUNTIME,
                            format!("asset not found: {aid}"),
                            as_json,
                        );
                    };
                    let rec = &lib.records[idx];
                    if lib.is_item_in_vault(rec) || lib.is_rec_mcp_hidden(rec) {
                        return CliOutput::err(
                            EXIT_PRIVACY_DENIED,
                            format!("asset '{aid}' is protected by Private Vault isolation"),
                            as_json,
                        );
                    }
                    match guard.load_asset_refs(aid) {
                        Ok(rows) => refs_out.extend(rows),
                        Err(e) => return CliOutput::err(EXIT_RUNTIME, e.to_string(), as_json),
                    }
                    if target_asset_ids.len() == 1 {
                        if let Ok(app) = guard.load_asset_appearances(aid) {
                            appearances = serde_json::to_value(app).unwrap_or(Value::Null);
                        }
                    }
                }
            } else {
                // List all visible refs across library (bounded 500)
                if let Ok(mut stmt) = guard.conn().prepare(
                    "SELECT id, asset_id, ref_kind, target_uri, title, anchor_json, note, verified_at_ms, updated_at_ms
                     FROM asset_refs ORDER BY updated_at_ms DESC LIMIT 500",
                ) {
                    if let Ok(rows) = stmt.query_map([], |r| {
                        Ok(AssetRefRow {
                            id: r.get(0)?,
                            asset_id: r.get(1)?,
                            ref_kind: r.get(2)?,
                            target_uri: r.get(3)?,
                            title: r.get(4)?,
                            anchor_json: r.get(5)?,
                            note: r.get(6)?,
                            verified_at_ms: r.get(7)?,
                            updated_at_ms: r.get(8)?,
                        })
                    }) {
                        for row in rows.flatten() {
                            let visible = lib
                                .id_to_idx
                                .get(&row.asset_id)
                                .is_some_and(|&i| {
                                    let rec = &lib.records[i];
                                    !rec.is_deleted
                                        && !lib.is_item_in_vault(rec)
                                        && !lib.is_rec_mcp_hidden(rec)
                                });
                            if visible {
                                refs_out.push(row);
                            }
                        }
                    }
                }
            }

            if as_json {
                let out = json!({
                    "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                    "ok": true,
                    "count": refs_out.len(),
                    "refs": refs_out,
                    "appearances": appearances,
                });
                CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
            } else {
                let mut lines = Vec::with_capacity(refs_out.len() + 1);
                lines.push(format!("Refs ({}):", refs_out.len()));
                for r in &refs_out {
                    lines.push(format!(
                        "{}\t{}\t{}\t{}\t{}",
                        r.id, r.asset_id, r.ref_kind, r.target_uri, r.title
                    ));
                }
                CliOutput::ok(lines.join("\n"))
            }
        }
        "add" | "upsert" => {
            let Some(raw_aid) = positionals.first() else {
                return CliOutput::err(
                    EXIT_USAGE,
                    format!("refs add requires <ASSET_ID>\n\n{usage}"),
                    as_json,
                );
            };
            let Some(aid) = extract_id_from_uri_or_raw(raw_aid) else {
                return CliOutput::err(EXIT_USAGE, "invalid <ASSET_ID>", as_json);
            };
            let Some(uri) = target_uri.filter(|s| !s.trim().is_empty()) else {
                return CliOutput::err(
                    EXIT_USAGE,
                    format!("refs add requires --uri <TARGET_URI>\n\n{usage}"),
                    as_json,
                );
            };
            let Some(&idx) = lib.id_to_idx.get(&aid) else {
                return CliOutput::err(EXIT_RUNTIME, format!("asset not found: {aid}"), as_json);
            };
            let rec = &lib.records[idx];
            if lib.is_item_in_vault(rec) || lib.is_rec_mcp_hidden(rec) {
                return CliOutput::err(
                    EXIT_PRIVACY_DENIED,
                    format!("asset '{aid}' is protected by Private Vault isolation"),
                    as_json,
                );
            }
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if !guard.is_writable() {
                return CliOutput::err(
                    EXIT_CONFLICT,
                    "library is read-only or has a cloud sync conflict",
                    as_json,
                );
            }
            let ref_id = explicit_ref_id.unwrap_or_else(|| {
                let nanos = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                format!("ref_{:x}", nanos & 0xFFFF_FFFF_FFFF)
            });
            let row = AssetRefRow {
                id: ref_id,
                asset_id: aid,
                ref_kind,
                target_uri: uri,
                title,
                anchor_json: None,
                note,
                verified_at_ms: 0,
                updated_at_ms: 0,
            };
            match guard.upsert_asset_ref_ex(&row) {
                Ok(saved) => {
                    if as_json {
                        let out = json!({
                            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                            "ok": true,
                            "ref": saved,
                        });
                        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
                    } else {
                        CliOutput::ok(format!(
                            "Added ref {} ({} -> {})",
                            saved.id, saved.asset_id, saved.target_uri
                        ))
                    }
                }
                Err(e) => CliOutput::err(EXIT_RUNTIME, e.to_string(), as_json),
            }
        }
        "remove" | "rm" | "delete" => {
            let Some(ref_id) = positionals.first().or(explicit_ref_id.as_ref()) else {
                return CliOutput::err(
                    EXIT_USAGE,
                    format!("refs remove requires <REF_ID>\n\n{usage}"),
                    as_json,
                );
            };
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if !guard.is_writable() {
                return CliOutput::err(
                    EXIT_CONFLICT,
                    "library is read-only or has a cloud sync conflict",
                    as_json,
                );
            }
            // Verify target ref does not belong to a Private Vault asset
            if let Ok(owner_id) = guard.conn().query_row(
                "SELECT asset_id FROM asset_refs WHERE id = ?1",
                [ref_id.as_str()],
                |r| r.get::<_, String>(0),
            ) {
                if let Some(&idx) = lib.id_to_idx.get(&owner_id) {
                    let rec = &lib.records[idx];
                    if lib.is_item_in_vault(rec) || lib.is_rec_mcp_hidden(rec) {
                        return CliOutput::err(
                            EXIT_PRIVACY_DENIED,
                            "ref belongs to a Private Vault asset",
                            as_json,
                        );
                    }
                }
            }
            match guard.delete_asset_ref_ex(ref_id) {
                Ok((removed, asset_id)) => {
                    if as_json {
                        let out = json!({
                            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                            "ok": true,
                            "refId": ref_id,
                            "removed": removed,
                            "assetId": asset_id,
                        });
                        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
                    } else if removed {
                        CliOutput::ok(format!("Removed ref {ref_id}"))
                    } else {
                        CliOutput::ok(format!("Ref {ref_id} not found (already removed)"))
                    }
                }
                Err(e) => CliOutput::err(EXIT_RUNTIME, e.to_string(), as_json),
            }
        }
        other => CliOutput::err(
            EXIT_USAGE,
            format!("unknown refs subcommand '{other}' (expected list|add|remove)\n\n{usage}"),
            as_json,
        ),
    }
}


// ============================================================================
// Subcommand: completions (`trove completions <zsh|bash|fish>`)
// ============================================================================

pub(super) fn cmd_completions(args: &[String]) -> CliOutput {
    let usage = "Usage: trove completions <zsh|bash|fish>";
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help") {
        return CliOutput::ok(usage);
    }
    let shell = args[0].trim().to_ascii_lowercase();
    match shell.as_str() {
        "zsh" => CliOutput::ok(concat!(
            "#compdef trove\n",
            "_trove() {\n",
            "  local -a commands\n",
            "  commands=(\n",
            "    'list:List assets, folders, or tags'\n",
            "    'search:Query assets across library'\n",
            "    'info:Inspect library, asset, or folder metadata'\n",
            "    'semantic:Natural-language ANE semantic search'\n",
            "    'resolve:3-tier CAS self-healing trove://a/ URI resolver'\n",
            "    'events:Stream NDJSON events from trove-bus.sock'\n",
            "    'refs:Manage external Used-In backlinks (list|add|remove)'\n",
            "    'mount:Create APFS clonefile zero-space projection'\n",
            "    'completions:Generate shell completion script'\n",
            "    'collect:Collect web URL or bookmark'\n",
            "    'action:List or run Trove action'\n",
            "    'open:Open library, asset, or folder in GUI'\n",
            "    'import:Import files or trees'\n",
            "    'export:Export assets or full library'\n",
            "    'migrate:Migrate Eagle/In-Place/.eaglepack to .trovelib'\n",
            "    'pack:Pack .trovelib into .trovepack'\n",
            "    'unpack:Unpack and verify .trovepack'\n",
            "    'health:Run catalog & bit-rot integrity checks'\n",
            "    'compact:Prune undo log and VACUUM catalog'\n",
            "    'mcp:Start trove-mcp MCP 3.0 server'\n",
            "    'serve:Start trove-server HTTP server'\n",
            "  )\n",
            "  _arguments -C \\\n",
            "    '--privacy-safe[Enforce fail-closed Private Vault isolation]' \\\n",
            "    '--json[Emit JSON output (schemaVersion=1)]' \\\n",
            "    '--lib[Target library path]:dir:_directories' \\\n",
            "    '--format[Output format]:fmt:(table json ndjson ids paths uris null)' \\\n",
            "    '1: :->cmds' '*::arg:->args'\n",
            "  case $state in\n",
            "    cmds) _describe -t commands 'trove commands' commands ;;\n",
            "  esac\n",
            "}\n",
            "compdef _trove trove\n"
        )),
        "bash" => CliOutput::ok(concat!(
            "_trove_completions() {\n",
            "  local cur=\"${COMP_WORDS[COMP_CWORD]}\"\n",
            "  local cmds=\"list search info semantic resolve events refs mount completions collect action open import export migrate pack unpack health compact mcp serve\"\n",
            "  if [[ ${COMP_CWORD} -eq 1 ]]; then\n",
            "    COMPREPLY=( $(compgen -W \"${cmds}\" -- \"${cur}\") )\n",
            "    return 0\n",
            "  fi\n",
            "  case \"${COMP_WORDS[1]}\" in\n",
            "    refs) COMPREPLY=( $(compgen -W \"list add remove --uri --kind --title --note --lib --json --privacy-safe\" -- \"${cur}\") ) ;;\n",
            "    mount) COMPREPLY=( $(compgen -W \"--lib --mode --ids --tag --ext --preserve-folders --verify-sha256 --dry-run --json --privacy-safe\" -- \"${cur}\") ) ;;\n",
            "    resolve) COMPREPLY=( $(compgen -W \"--lib --format --state-dir --json --privacy-safe\" -- \"${cur}\") ) ;;\n",
            "    events) COMPREPLY=( $(compgen -W \"--lib --since --limit --follow --socket --state-dir --json --privacy-safe\" -- \"${cur}\") ) ;;\n",
            "    completions) COMPREPLY=( $(compgen -W \"zsh bash fish\" -- \"${cur}\") ) ;;\n",
            "    *) COMPREPLY=( $(compgen -W \"--lib --format --ids --json --privacy-safe --help\" -- \"${cur}\") ) ;;\n",
            "  esac\n",
            "}\n",
            "complete -F _trove_completions trove\n"
        )),
        "fish" => CliOutput::ok(concat!(
            "set -l trove_cmds list search info semantic resolve events refs mount completions collect action open import export migrate pack unpack health compact mcp serve\n",
            "complete -c trove -f -n \"not __fish_seen_subcommand_from $trove_cmds\" -a \"$trove_cmds\"\n",
            "complete -c trove -l privacy-safe -d 'Enforce Private Vault isolation (default ON)'\n",
            "complete -c trove -l json -d 'Emit JSON output (schemaVersion=1)'\n",
            "complete -c trove -l lib -r -d 'Target library path'\n",
            "complete -c trove -n '__fish_seen_subcommand_from refs' -a 'list add remove'\n",
            "complete -c trove -n '__fish_seen_subcommand_from completions' -a 'zsh bash fish'\n",
            "complete -c trove -n '__fish_seen_subcommand_from search list semantic' -l format -r -a 'table json ndjson ids paths uris null'\n"
        )),
        other => CliOutput::err(
            EXIT_USAGE,
            format!("unsupported shell '{other}' (expected zsh | bash | fish)\n\n{usage}"),
            false,
        ),
    }
}

