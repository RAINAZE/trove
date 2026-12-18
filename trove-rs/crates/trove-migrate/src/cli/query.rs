//! Query & introspection CLI subcommands: `search`, `list`, `info`, `semantic`.

use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use trove_core::platform::state_dir_default;
use trove_core::query::QueryParams;
use trove_core::Library;
use trove_store::probe_library;

use super::{
    canonical_asset_uri_for, effective_library_id, format_asset_json, format_items_with_mode,
    looks_like_known_library, lookup_asset_sha256, post_loopback_json, query_library_privacy_safe,
    read_ids_spec, resolve_gui_endpoint, resolve_library_path, split_flag, take_val, CliOutput,
    ListOutputFormat, CLI_JSON_SCHEMA_VERSION,
};

// ============================================================================
// Subcommand: search
// ============================================================================

pub(super) fn cmd_search(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove search [LIB] [QUERY] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --q <QUERY>          Full-text / operator search expression (tag:, ext:, star:, camera:, etc.)\n",
        "  --folder <ID>        Filter by folder ID (includes descendants)\n",
        "  --tag <TAG>          Filter by tag\n",
        "  --ext <EXT>          Filter by extension (e.g. png, jpg, mp4)\n",
        "  --sort <SORT>        Sort key (default: btime_desc; e.g. mtime_desc, name_asc, star_desc, size_desc)\n",
        "  --limit <N>          Maximum rows returned (default: 50)\n",
        "  --offset <N>         Pagination offset (default: 0)\n",
        "  --untagged           Only untagged items\n",
        "  --unfiled            Only items with no folders\n",
        "  --deleted            Only trashed items\n",
        "  --include-deleted    Include trashed items\n",
        "  --missing            Only items with missing source files\n",
        "  --privacy-safe       Enforce Private Vault isolation (default: ON, fail-closed)\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries & auto-discovery)\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut q: Option<String> = None;
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut ext: Option<String> = None;
    let mut sort = "btime_desc".to_string();
    let mut limit: usize = 50;
    let mut offset: usize = 0;
    let mut untagged = false;
    let mut unfiled = false;
    let mut deleted_only = false;
    let mut include_deleted = false;
    let mut missing = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;
    let mut out_fmt = ListOutputFormat::Table;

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
            "--q" | "-q" => match take_val(args, &mut i, inline, "--q") {
                Ok(v) => q = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => tag = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ext" => match take_val(args, &mut i, inline, "--ext") {
                Ok(v) => ext = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--sort" => match take_val(args, &mut i, inline, "--sort") {
                Ok(v) => sort = v,
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => limit = n,
                    Err(_) => return CliOutput::err(2, format!("invalid --limit '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--offset" => match take_val(args, &mut i, inline, "--offset") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => offset = n,
                    Err(_) => return CliOutput::err(2, format!("invalid --offset '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--format" | "-f" => match take_val(args, &mut i, inline, "--format") {
                Ok(v) => match ListOutputFormat::parse(&v) {
                    Ok(f) => {
                        out_fmt = f;
                        if f == ListOutputFormat::Json {
                            as_json = true;
                        }
                    }
                    Err(e) => return CliOutput::err(2, e, as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "-0" => out_fmt = ListOutputFormat::Null,
            "--untagged" => untagged = true,
            "--unfiled" => unfiled = true,
            "--deleted" => deleted_only = true,
            "--include-deleted" => include_deleted = true,
            "--missing" => missing = true,
            "--privacy-safe" => {} // Fail-closed default ON
            "--json" => {
                as_json = true;
                out_fmt = ListOutputFormat::Json;
            }
            other if !other.starts_with('-') => {
                positionals.push(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    match positionals.as_slice() {
        [] => {}
        [p0] => {
            if lib_path.is_none() {
                let p = Path::new(p0);
                if looks_like_known_library(p, &eff_state)
                    || q.is_some()
                    || p0.ends_with(".trovelib")
                    || p0.ends_with(".library")
                {
                    lib_path = Some(PathBuf::from(p0));
                } else {
                    q = Some(p0.clone());
                }
            } else if q.is_none() {
                q = Some(p0.clone());
            } else {
                return CliOutput::err(2, format!("unexpected argument '{p0}'\n\n{usage}"), as_json);
            }
        }
        [p0, p1] if lib_path.is_none() && q.is_none() => {
            lib_path = Some(PathBuf::from(p0));
            q = Some(p1.clone());
        }
        _ => {
            return CliOutput::err(
                2,
                format!("too many positional arguments\n\n{usage}"),
                as_json,
            );
        }
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    let qp = QueryParams {
        folder: folder.as_deref(),
        tag: tag.as_deref(),
        ext: ext.as_deref(),
        q: q.as_deref(),
        sort: &sort,
        offset,
        limit: Some(limit),
        include_deleted,
        deleted_only,
        untagged,
        unfiled,
        ids: None,
        missing,
        conditions: None,
        need_bytes: true,
        mcp_context: false,
        count_only: false,
    };

    let (items, total, total_bytes) = query_library_privacy_safe(&lib, &qp);
    if let Some(formatted) = format_items_with_mode(&lib, &items, out_fmt) {
        return formatted;
    }
    if as_json {
        let rows: Vec<Value> = items.iter().map(|r| format_asset_json(&lib, r)).collect();
        let out = json!({
            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
            "ok": true,
            "privacySafe": true,
            "total": total,
            "returned": rows.len(),
            "offset": offset,
            "totalBytes": total_bytes,
            "items": rows,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        let mut lines = Vec::with_capacity(items.len() + 1);
        lines.push(format!(
            "Found {total} items (showing {}..{} of {total}, {total_bytes} bytes):",
            offset.min(total),
            (offset + items.len()).min(total)
        ));
        for r in &items {
            let p_str = r
                .original
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|| "-".to_string());
            lines.push(format!(
                "{}\t{}\t{}\t★{}\t[{}]\t{}",
                r.id,
                r.name,
                r.ext,
                r.star.unwrap_or(0),
                r.tags.join(","),
                p_str
            ));
        }
        CliOutput::ok(lines.join("\n"))
    }
}

// ============================================================================
// Subcommand: list (Private Vault isolated by default)
// ============================================================================

pub(super) fn cmd_list(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove list [LIB] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --folders            List visible folders instead of assets (Private Vault folders excluded)\n",
        "  --tags               List tags used by visible assets (Private Vault assets excluded)\n",
        "  --folder <ID>        Filter assets by folder ID (includes descendants)\n",
        "  --tag <TAG>          Filter assets by tag\n",
        "  --ext <EXT>          Filter assets by extension\n",
        "  --sort <SORT>        Sort key (default: btime_desc)\n",
        "  --limit <N>          Maximum rows returned (default: 50)\n",
        "  --offset <N>         Pagination offset (default: 0)\n",
        "  --untagged           Only untagged items\n",
        "  --unfiled            Only items with no folders\n",
        "  --deleted            Only trashed items\n",
        "  --include-deleted    Include trashed items\n",
        "  --missing            Only items with missing source files\n",
        "  --privacy-safe       Enforce Private Vault isolation (default: ON, fail-closed)\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut list_folders = false;
    let mut list_tags = false;
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut ext: Option<String> = None;
    let mut sort = "btime_desc".to_string();
    let mut limit: usize = 50;
    let mut offset: usize = 0;
    let mut untagged = false;
    let mut unfiled = false;
    let mut deleted_only = false;
    let mut include_deleted = false;
    let mut missing = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;
    let mut out_fmt = ListOutputFormat::Table;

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
            "--folders" => list_folders = true,
            "--tags" => list_tags = true,
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => tag = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ext" => match take_val(args, &mut i, inline, "--ext") {
                Ok(v) => ext = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--sort" => match take_val(args, &mut i, inline, "--sort") {
                Ok(v) => sort = v,
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => limit = n,
                    Err(_) => return CliOutput::err(2, format!("invalid --limit '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--offset" => match take_val(args, &mut i, inline, "--offset") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => offset = n,
                    Err(_) => return CliOutput::err(2, format!("invalid --offset '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--format" | "-f" => match take_val(args, &mut i, inline, "--format") {
                Ok(v) => match ListOutputFormat::parse(&v) {
                    Ok(f) => {
                        out_fmt = f;
                        if f == ListOutputFormat::Json {
                            as_json = true;
                        }
                    }
                    Err(e) => return CliOutput::err(2, e, as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "-0" => out_fmt = ListOutputFormat::Null,
            "--untagged" => untagged = true,
            "--unfiled" => unfiled = true,
            "--deleted" => deleted_only = true,
            "--include-deleted" => include_deleted = true,
            "--missing" => missing = true,
            "--privacy-safe" => {}
            "--json" => {
                as_json = true;
                out_fmt = ListOutputFormat::Json;
            }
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
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    if list_folders {
        let mut folders: Vec<Value> = Vec::new();
        let mut lines: Vec<String> = Vec::new();
        for f in &lib.flat_folders {
            if lib.is_folder_in_vault(&f.id) {
                continue;
            }
            let visible_count = lib
                .records
                .iter()
                .filter(|r| {
                    !r.is_deleted
                        && !lib.is_item_in_vault(r)
                        && r.folders.iter().any(|fid| fid == &f.id)
                })
                .count();
            folders.push(json!({
                "id": f.id,
                "name": f.name,
                "depth": f.depth,
                "source": f.source,
                "count": visible_count,
            }));
            lines.push(format!("{}\t{}\tdepth={}\t({})", f.id, f.name, f.depth, visible_count));
        }
        if as_json {
            let out = json!({
                "ok": true,
                "privacySafe": true,
                "total": folders.len(),
                "folders": folders,
            });
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            lines.insert(0, format!("Folders ({}):", folders.len()));
            return CliOutput::ok(lines.join("\n"));
        }
    }

    if list_tags {
        let mut tag_counts: std::collections::BTreeMap<String, usize> =
            std::collections::BTreeMap::new();
        for r in &lib.records {
            if r.is_deleted || lib.is_item_in_vault(r) {
                continue;
            }
            for t in &r.tags {
                *tag_counts.entry(t.clone()).or_insert(0) += 1;
            }
        }
        let rows: Vec<Value> = tag_counts
            .iter()
            .map(|(name, cnt)| json!({"name": name, "count": cnt}))
            .collect();
        if as_json {
            let out = json!({
                "ok": true,
                "privacySafe": true,
                "total": rows.len(),
                "tags": rows,
            });
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            let mut lines = Vec::with_capacity(tag_counts.len() + 1);
            lines.push(format!("Tags ({}):", tag_counts.len()));
            for (name, cnt) in tag_counts {
                lines.push(format!("{name}\t{cnt}"));
            }
            return CliOutput::ok(lines.join("\n"));
        }
    }

    let qp = QueryParams {
        folder: folder.as_deref(),
        tag: tag.as_deref(),
        ext: ext.as_deref(),
        q: None,
        sort: &sort,
        offset,
        limit: Some(limit),
        include_deleted,
        deleted_only,
        untagged,
        unfiled,
        ids: None,
        missing,
        conditions: None,
        need_bytes: true,
        mcp_context: false,
        count_only: false,
    };
    let (items, total, total_bytes) = query_library_privacy_safe(&lib, &qp);
    if let Some(formatted) = format_items_with_mode(&lib, &items, out_fmt) {
        return formatted;
    }
    if as_json {
        let rows: Vec<Value> = items.iter().map(|r| format_asset_json(&lib, r)).collect();
        let out = json!({
            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
            "ok": true,
            "privacySafe": true,
            "total": total,
            "returned": rows.len(),
            "offset": offset,
            "totalBytes": total_bytes,
            "items": rows,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        let mut lines = Vec::with_capacity(items.len() + 1);
        lines.push(format!(
            "Listed {total} items (showing {}..{} of {total}, {total_bytes} bytes):",
            offset.min(total),
            (offset + items.len()).min(total)
        ));
        for r in &items {
            let p_str = r
                .original
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|| "-".to_string());
            lines.push(format!(
                "{}\t{}\t{}\t★{}\t[{}]\t{}",
                r.id,
                r.name,
                r.ext,
                r.star.unwrap_or(0),
                r.tags.join(","),
                p_str
            ));
        }
        CliOutput::ok(lines.join("\n"))
    }
}

// ============================================================================
// Subcommand: info (Private Vault isolated by default)
// ============================================================================

pub(super) fn cmd_info(args: &[String], stdin_override: Option<&str>) -> CliOutput {
    let usage = concat!(
        "Usage: trove info [LIB] [TARGET_ID] [OPTIONS]\n",
        "\n",
        "Inspect library summary (when TARGET_ID is omitted), or metadata of a specific asset/folder ID.\n",
        "Private Vault folders and descendant assets are isolated fail-closed.\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --id <ID>            Explicit asset or folder ID to inspect\n",
        "  --ids <CSV|->        Inspect multiple asset IDs (pass `-` to read from stdin)\n",
        "  --privacy-safe       Enforce Private Vault isolation (default: ON, fail-closed)\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut target_id: Option<String> = None;
    let mut batch_ids: Vec<String> = Vec::new();
    let mut positionals: Vec<String> = Vec::new();
    let mut state_dir: Option<PathBuf> = None;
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
            "--id" => match take_val(args, &mut i, inline, "--id") {
                Ok(v) => target_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ids" => match take_val(args, &mut i, inline, "--ids") {
                Ok(v) => batch_ids.extend(read_ids_spec(&v, stdin_override)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') => positionals.push(other.to_string()),
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    match positionals.as_slice() {
        [] => {}
        [p0] => {
            if lib_path.is_none()
                && (looks_like_known_library(Path::new(p0), &eff_state)
                    || target_id.is_some()
                    || p0.ends_with(".trovelib")
                    || p0.ends_with(".library"))
            {
                lib_path = Some(PathBuf::from(p0));
            } else if target_id.is_none() {
                target_id = Some(p0.clone());
            } else {
                return CliOutput::err(2, format!("unexpected argument '{p0}'\n\n{usage}"), as_json);
            }
        }
        [p0, p1] if lib_path.is_none() && target_id.is_none() => {
            lib_path = Some(PathBuf::from(p0));
            target_id = Some(p1.clone());
        }
        _ => {
            return CliOutput::err(2, format!("too many positional arguments\n\n{usage}"), as_json);
        }
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    if !batch_ids.is_empty() {
        let mut items: Vec<Value> = Vec::new();
        let mut missing_ids: Vec<String> = Vec::new();
        let mut lines: Vec<String> = Vec::new();
        for tid in &batch_ids {
            if let Some(rec) = lib.id_to_idx.get(tid).and_then(|&idx| lib.records.get(idx)) {
                if lib.is_item_in_vault(rec) {
                    missing_ids.push(tid.clone());
                    continue;
                }
                items.push(format_asset_json(&lib, rec));
                lines.push(format!(
                    "{}\t{}\t{}\t★{}\t[{}]",
                    rec.id,
                    rec.name,
                    rec.ext,
                    rec.star.unwrap_or(0),
                    rec.tags.join(",")
                ));
            } else {
                missing_ids.push(tid.clone());
            }
        }
        if as_json {
            let out = json!({
                "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                "ok": true,
                "privacySafe": true,
                "kind": "assets",
                "returned": items.len(),
                "missingIds": missing_ids,
                "items": items,
            });
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            return CliOutput::ok(lines.join("\n"));
        }
    }

    if let Some(tid) = target_id {
        if let Some(rec) = lib.id_to_idx.get(&tid).and_then(|&idx| lib.records.get(idx)) {
            if lib.is_item_in_vault(rec) {
                return CliOutput::err(
                    1,
                    format!("item not found (or protected by Private Vault): {tid}"),
                    as_json,
                );
            }
            if as_json {
                let out = json!({
                    "ok": true,
                    "privacySafe": true,
                    "kind": "asset",
                    "item": format_asset_json(&lib, rec),
                });
                return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
            } else {
                let p_str = rec
                    .original
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "-".to_string());
                return CliOutput::ok(format!(
                    "Asset {} ({}.{}, {} bytes, star={}, tags=[{}], path={})",
                    rec.id,
                    rec.name,
                    rec.ext,
                    rec.size.unwrap_or(0),
                    rec.star.unwrap_or(0),
                    rec.tags.join(","),
                    p_str
                ));
            }
        }
        if let Some(f) = lib.flat_folders.iter().find(|f| f.id == tid) {
            if lib.is_folder_in_vault(&f.id) {
                return CliOutput::err(
                    1,
                    format!("folder not found (or protected by Private Vault): {tid}"),
                    as_json,
                );
            }
            let visible_count = lib
                .records
                .iter()
                .filter(|r| {
                    !r.is_deleted
                        && !lib.is_item_in_vault(r)
                        && r.folders.iter().any(|fid| fid == &f.id)
                })
                .count();
            if as_json {
                let out = json!({
                    "ok": true,
                    "privacySafe": true,
                    "kind": "folder",
                    "folder": {
                        "id": f.id,
                        "name": f.name,
                        "depth": f.depth,
                        "source": f.source,
                        "count": visible_count,
                    },
                });
                return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
            } else {
                return CliOutput::ok(format!(
                    "Folder {} ({}, depth={}, items={})",
                    f.id, f.name, f.depth, visible_count
                ));
            }
        }
        return CliOutput::err(
            1,
            format!("item or folder not found (or protected by Private Vault): {tid}"),
            as_json,
        );
    }

    // Library summary (strictly excluding Private Vault items and folders)
    let probed = probe_library(&lib_p, Some(&eff_state));
    let mut active_items = 0usize;
    let mut trashed_items = 0usize;
    let mut total_bytes = 0u64;
    let mut visible_tags: std::collections::HashSet<&str> = std::collections::HashSet::new();
    for r in &lib.records {
        if lib.is_item_in_vault(r) {
            continue;
        }
        if r.is_deleted {
            trashed_items += 1;
        } else {
            active_items += 1;
            total_bytes = total_bytes.saturating_add(r.size.unwrap_or(0).max(0) as u64);
            for t in &r.tags {
                visible_tags.insert(t.as_str());
            }
        }
    }
    let visible_folder_count = lib
        .flat_folders
        .iter()
        .filter(|f| !lib.is_folder_in_vault(&f.id))
        .count();

    if as_json {
        let out = json!({
            "ok": true,
            "privacySafe": true,
            "vaultIsolated": true,
            "kind": probed.library_kind.as_str(),
            "libraryId": probed.library_id,
            "path": lib_p.to_string_lossy(),
            "activeItems": active_items,
            "trashedItems": trashed_items,
            "folderCount": visible_folder_count,
            "tagCount": visible_tags.len(),
            "totalBytes": total_bytes,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        CliOutput::ok(format!(
            "Library '{}' [{}]: {} active items ({} trashed, {} bytes), {} folders, {} tags (privacy-safe: ON)",
            lib_p.display(),
            probed.library_kind.as_str(),
            active_items,
            trashed_items,
            total_bytes,
            visible_folder_count,
            visible_tags.len()
        ))
    }
}


// ============================================================================
// Subcommand: semantic
// ============================================================================

pub(super) fn cmd_semantic(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove semantic <QUERY> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library for metadata enrichment & lexical fallback (auto-discovered if omitted)\n",
        "  --negative <TEXT>    Negative visual/semantic prompt to suppress\n",
        "  --limit <N>          Maximum results (default: 24)\n",
        "  --gui-url <URL>      Override loopback GUI endpoint (http://127.0.0.1:<port>)\n",
        "  --token <TOKEN>      Override X-Trove-Token for loopback GUI endpoint\n",
        "  --no-fallback        Fail instead of falling back to local lexical search when GUI/ANE is offline\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut query: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut negative: Option<String> = None;
    let mut limit: usize = 24;
    let mut gui_url: Option<String> = None;
    let mut token: Option<String> = None;
    let mut no_fallback = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;
    let mut out_fmt = ListOutputFormat::Table;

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
            "--q" | "-q" => match take_val(args, &mut i, inline, "--q") {
                Ok(v) => query = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--negative" | "--neg" => match take_val(args, &mut i, inline, flag) {
                Ok(v) => negative = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => limit = n.clamp(1, 500),
                    Err(_) => return CliOutput::err(2, format!("invalid --limit '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--gui-url" => match take_val(args, &mut i, inline, "--gui-url") {
                Ok(v) => gui_url = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--token" => match take_val(args, &mut i, inline, "--token") {
                Ok(v) => token = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--format" | "-f" => match take_val(args, &mut i, inline, "--format") {
                Ok(v) => match ListOutputFormat::parse(&v) {
                    Ok(f) => {
                        out_fmt = f;
                        if f == ListOutputFormat::Json {
                            as_json = true;
                        }
                    }
                    Err(e) => return CliOutput::err(2, e, as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "-0" => out_fmt = ListOutputFormat::Null,
            "--no-fallback" => no_fallback = true,
            "--privacy-safe" => {}
            "--json" => {
                as_json = true;
                out_fmt = ListOutputFormat::Json;
            }
            other if !other.starts_with('-') => {
                if let Some(existing) = query.as_mut() {
                    existing.push(' ');
                    existing.push_str(other);
                } else {
                    query = Some(other.to_string());
                }
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(q_str) = query.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) else {
        return CliOutput::err(2, format!("missing <QUERY>\n\n{usage}"), as_json);
    };

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));

    // Try live GUI ANE semantic endpoint first
    let fallback_reason: String = match resolve_gui_endpoint(
        gui_url.as_deref(),
        token.as_deref(),
        &eff_state,
    ) {
        Ok((host, port, tok)) => {
            let payload = json!({
                "query": q_str,
                "negativeQuery": negative.as_deref().map(str::trim).filter(|s| !s.is_empty()),
                "limit": limit,
            });
            match post_loopback_json(
                &host,
                port,
                "/api/ai/semantic-search",
                tok.as_deref(),
                &payload,
            ) {
                Ok((200, parsed)) => {
                    let data = parsed.get("data").unwrap_or(&parsed);
                    if data.get("ok").and_then(Value::as_bool) != Some(false) {
                        let raw_items = data
                            .get("items")
                            .and_then(Value::as_array)
                            .or_else(|| parsed.as_array())
                            .cloned()
                            .unwrap_or_default();
                        let lib_opt = resolve_library_path(lib_path.clone(), state_dir.as_deref())
                            .ok()
                            .and_then(|p| Library::open_auto(&p, state_dir.as_deref(), None).ok());

                        let mut enriched: Vec<Value> = Vec::with_capacity(raw_items.len());
                        let mut lines: Vec<String> = Vec::with_capacity(raw_items.len() + 1);
                        let model = data
                            .get("model")
                            .and_then(Value::as_str)
                            .map(str::to_string);
                        let indexed_count = data.get("indexedCount").and_then(Value::as_u64);
                        lines.push(format!(
                            "Semantic ANE results for '{}' ({} hits, model={}):",
                            q_str,
                            raw_items.len(),
                            model.as_deref().unwrap_or("ane")
                        ));
                        for ent in &raw_items {
                            let Some(id) = ent.get("id").and_then(Value::as_str) else {
                                continue;
                            };
                            let score = ent.get("score").and_then(Value::as_f64).unwrap_or(0.0);
                            if let Some(rec) = lib_opt
                                .as_ref()
                                .and_then(|l| l.id_to_idx.get(id).and_then(|&idx| l.records.get(idx)))
                            {
                                if lib_opt
                                    .as_ref()
                                    .map(|l| l.is_item_in_vault(rec))
                                    .unwrap_or(false)
                                {
                                    continue;
                                }
                                let p_str = rec
                                    .original
                                    .as_ref()
                                    .map(|p| p.to_string_lossy().into_owned());
                                let l_ref = lib_opt.as_ref().unwrap();
                                let lid = effective_library_id(l_ref, state_dir.as_deref());
                                let sha = lookup_asset_sha256(l_ref, id);
                                let uri = canonical_asset_uri_for(
                                    l_ref,
                                    state_dir.as_deref(),
                                    id,
                                    sha.as_deref(),
                                );
                                enriched.push(json!({
                                    "id": id,
                                    "libraryId": lid,
                                    "score": score,
                                    "name": rec.name,
                                    "ext": rec.ext,
                                    "tags": rec.tags,
                                    "sha256": sha,
                                    "canonicalUri": uri,
                                    "path": p_str,
                                }));
                                lines.push(format!(
                                    "{:.4}\t{}\t{}\t{}\t{}",
                                    score,
                                    id,
                                    rec.name,
                                    rec.ext,
                                    p_str.as_deref().unwrap_or("-")
                                ));
                            } else {
                                enriched.push(json!({"id": id, "score": score}));
                                lines.push(format!("{:.4}\t{}", score, id));
                            }
                        }
                        if let Some(hdr) = lines.first_mut() {
                            *hdr = format!(
                                "Semantic ANE results for '{}' ({} hits, model={}):",
                                q_str,
                                enriched.len(),
                                model.as_deref().unwrap_or("ane")
                            );
                        }
                        match out_fmt {
                            ListOutputFormat::Ndjson => {
                                let out_lines: Vec<String> = enriched
                                    .iter()
                                    .map(|v| {
                                        let mut row = v.clone();
                                        if let Some(m) = row.as_object_mut() {
                                            m.insert(
                                                "schemaVersion".into(),
                                                json!(CLI_JSON_SCHEMA_VERSION),
                                            );
                                        }
                                        serde_json::to_string(&row).unwrap_or_default()
                                    })
                                    .collect();
                                return CliOutput::ok(out_lines.join("\n"));
                            }
                            ListOutputFormat::Ids => {
                                let out_lines: Vec<String> = enriched
                                    .iter()
                                    .filter_map(|v| v["id"].as_str().map(str::to_string))
                                    .collect();
                                return CliOutput::ok(out_lines.join("\n"));
                            }
                            ListOutputFormat::Paths => {
                                let out_lines: Vec<String> = enriched
                                    .iter()
                                    .filter_map(|v| v["path"].as_str().map(str::to_string))
                                    .collect();
                                return CliOutput::ok(out_lines.join("\n"));
                            }
                            ListOutputFormat::Uris => {
                                let out_lines: Vec<String> = enriched
                                    .iter()
                                    .filter_map(|v| {
                                        v["canonicalUri"]
                                            .as_str()
                                            .or_else(|| v["id"].as_str())
                                            .map(str::to_string)
                                    })
                                    .collect();
                                return CliOutput::ok(out_lines.join("\n"));
                            }
                            ListOutputFormat::Null => {
                                let out_paths: Vec<String> = enriched
                                    .iter()
                                    .filter_map(|v| v["path"].as_str().map(str::to_string))
                                    .collect();
                                let mut s = out_paths.join("\0");
                                if !s.is_empty() {
                                    s.push('\0');
                                }
                                return CliOutput::ok(s);
                            }
                            ListOutputFormat::Json | ListOutputFormat::Table => {}
                        }
                        if as_json {
                            let out = json!({
                                "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                                "ok": true,
                                "mode": "semantic_ane",
                                "query": q_str,
                                "negativeQuery": negative,
                                "model": model,
                                "indexedCount": indexed_count,
                                "total": enriched.len(),
                                "items": enriched,
                            });
                            return CliOutput::ok(
                                serde_json::to_string_pretty(&out).unwrap_or_default(),
                            );
                        } else {
                            return CliOutput::ok(lines.join("\n"));
                        }
                    } else {
                        data.get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("semantic search returned ok=false")
                            .to_string()
                    }
                }
                Ok((code, parsed)) => parsed
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("GUI semantic endpoint returned HTTP {code}")),
                Err(e) => e,
            }
        }
        Err(e) => e,
    };

    if no_fallback {
        return CliOutput::err(
            1,
            format!("semantic search unavailable (and --no-fallback set): {fallback_reason}"),
            as_json,
        );
    }

    // Graceful local lexical fallback
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => {
            return CliOutput::err(
                1,
                format!("semantic search unavailable ({fallback_reason}) and library auto-discovery failed: {e}"),
                as_json,
            )
        }
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };
    let qp = QueryParams {
        folder: None,
        tag: None,
        ext: None,
        q: Some(&q_str),
        sort: "btime_desc",
        offset: 0,
        limit: Some(limit),
        include_deleted: false,
        deleted_only: false,
        untagged: false,
        unfiled: false,
        ids: None,
        missing: false,
        conditions: None,
        need_bytes: false,
        mcp_context: false,
        count_only: false,
    };
    let (items, total, _) = query_library_privacy_safe(&lib, &qp);
    if let Some(formatted) = format_items_with_mode(&lib, &items, out_fmt) {
        return formatted;
    }
    if as_json {
        let rows: Vec<Value> = items.iter().map(|r| format_asset_json(&lib, r)).collect();
        let out = json!({
            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
            "ok": true,
            "mode": "lexical_fallback",
            "fallbackReason": fallback_reason,
            "query": q_str,
            "total": total,
            "returned": rows.len(),
            "items": rows,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        let mut lines = Vec::with_capacity(items.len() + 1);
        lines.push(format!(
            "Semantic ANE unavailable ({fallback_reason}); lexical fallback found {total} item(s):"
        ));
        for r in &items {
            lines.push(format!(
                "{}\t{}\t{}\t[{}]",
                r.id,
                r.name,
                r.ext,
                r.tags.join(",")
            ));
        }
        CliOutput::ok(lines.join("\n"))
    }
}

