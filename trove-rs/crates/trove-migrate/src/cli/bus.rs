//! IPC bus, GUI loopback, launcher & collector CLI subcommands: `collect`, `open`, `mcp`/`serve`, `events`.

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;
use trove_core::platform::state_dir_default;
use trove_core::Library;
use trove_store::{probe_library, VirtualAssetCreate};

use super::{
    effective_library_id, looks_like_known_library, open_store_auto, post_loopback_json,
    read_runtime_discovery, resolve_gui_endpoint, resolve_library_path, split_csv, split_flag,
    take_val, url_encode_component, CliOutput, CLI_JSON_SCHEMA_VERSION, EXIT_RUNTIME, EXIT_USAGE,
};

// ============================================================================
// Subcommand: collect
// ============================================================================

fn validate_http_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    let lower = trimmed.to_ascii_lowercase();
    let rest = if lower.starts_with("https://") {
        &trimmed[8..]
    } else if lower.starts_with("http://") {
        &trimmed[7..]
    } else {
        return Err(format!("collect only accepts http:// or https:// URLs (got {raw:?})"));
    };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("").trim();
    if host.is_empty() || host.contains(char::is_whitespace) {
        return Err(format!("invalid URL host: {raw:?}"));
    }
    Ok(trimmed.to_string())
}

fn default_title_for_url(url: &str) -> String {
    let without_scheme = url
        .split_once("://")
        .map(|(_, r)| r)
        .unwrap_or(url);
    let trimmed = without_scheme.trim_end_matches('/');
    let seg = trimmed
        .rsplit('/')
        .next()
        .unwrap_or(trimmed)
        .split(['?', '#'])
        .next()
        .unwrap_or(trimmed);
    if !seg.is_empty() {
        seg.to_string()
    } else {
        trimmed.to_string()
    }
}

pub(super) fn cmd_collect(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove collect <URL> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (used for offline --bookmark fallback; auto-discovered if omitted)\n",
        "  --name <TITLE>       Optional title / display name\n",
        "  --folder <ID>        Target folder ID\n",
        "  --tags <t1,t2,...>   Comma-separated tags\n",
        "  --note <TEXT>        Optional annotation / note\n",
        "  --bookmark           Save as lightweight virtual web bookmark (supports offline store fallback)\n",
        "  --gui-url <URL>      Override loopback GUI endpoint (http://127.0.0.1:<port>)\n",
        "  --token <TOKEN>      Override X-Trove-Token for loopback GUI endpoint\n",
        "  --dry-run            Validate URL & endpoint without writing\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut url: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut title: Option<String> = None;
    let mut folder_id: Option<String> = None;
    let mut tags: Vec<String> = Vec::new();
    let mut note: Option<String> = None;
    let mut bookmark = false;
    let mut gui_url: Option<String> = None;
    let mut token: Option<String> = None;
    let mut dry_run = false;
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
            "--name" | "--title" => match take_val(args, &mut i, inline, flag) {
                Ok(v) => title = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tags" => match take_val(args, &mut i, inline, "--tags") {
                Ok(v) => tags.extend(split_csv(&v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--note" | "--annotation" => match take_val(args, &mut i, inline, flag) {
                Ok(v) => note = Some(v),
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
            "--bookmark" => bookmark = true,
            "--dry-run" => dry_run = true,
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') && url.is_none() => {
                url = Some(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(raw_url) = url else {
        return CliOutput::err(2, format!("missing <URL>\n\n{usage}"), as_json);
    };
    let clean_url = match validate_http_url(&raw_url) {
        Ok(u) => u,
        Err(e) => return CliOutput::err(2, e, as_json),
    };
    let eff_title = title
        .clone()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| default_title_for_url(&clean_url));

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let endpoint = resolve_gui_endpoint(gui_url.as_deref(), token.as_deref(), &eff_state);

    if dry_run {
        let preview = json!({
            "ok": true,
            "dryRun": true,
            "url": clean_url,
            "title": eff_title,
            "bookmark": bookmark,
            "folderId": folder_id,
            "tags": tags,
            "annotation": note,
            "guiEndpoint": endpoint.as_ref().ok().map(|(h, p, _)| format!("http://{h}:{p}")),
            "offlineFallbackAvailable": bookmark,
        });
        return if as_json {
            CliOutput::ok(serde_json::to_string_pretty(&preview).unwrap_or_default())
        } else {
            CliOutput::ok(format!(
                "[dry-run] Would collect '{}' ({})",
                clean_url,
                if bookmark { "web_bookmark" } else { "media_url" }
            ))
        };
    }

    let mut gui_err: Option<String> = None;
    if let Ok((host, port, tok)) = endpoint {
        let (api_path, body) = if bookmark {
            (
                "/api/collect/asset",
                json!({
                    "kind": "web_bookmark",
                    "title": eff_title,
                    "url": clean_url,
                    "annotation": note,
                    "folderId": folder_id,
                    "tags": tags,
                }),
            )
        } else {
            (
                "/api/collect",
                json!({
                    "items": [{
                        "url": clean_url,
                        "title": title,
                        "tags": tags,
                        "annotation": note,
                    }],
                    "folderId": folder_id,
                    "tags": tags,
                }),
            )
        };
        match post_loopback_json(&host, port, api_path, tok.as_deref(), &body) {
            Ok((code, resp)) if (200..300).contains(&code) => {
                if as_json {
                    let out = json!({
                        "ok": true,
                        "mode": "gui_loopback",
                        "endpoint": format!("http://{host}:{port}{api_path}"),
                        "result": resp.get("data").unwrap_or(&resp),
                    });
                    return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
                } else {
                    let data = resp.get("data").unwrap_or(&resp);
                    let id = data
                        .get("id")
                        .or_else(|| data.pointer("/ids/0"))
                        .and_then(Value::as_str)
                        .unwrap_or("-");
                    return CliOutput::ok(format!("Collected '{}' via Trove GUI (id={id})", clean_url));
                }
            }
            Ok((code, resp)) => {
                let msg = resp
                    .get("message")
                    .or_else(|| resp.get("error"))
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("Trove GUI returned HTTP {code}"));
                return CliOutput::err(1, format!("collect failed: {msg}"), as_json);
            }
            Err(e) => {
                gui_err = Some(e);
            }
        }
    } else if let Err(e) = endpoint {
        gui_err = Some(e);
    }

    if !bookmark {
        return CliOutput::err(
            1,
            format!(
                "collect requires running Trove.app local capture endpoint ({}); pass --bookmark to save an offline virtual bookmark directly to the catalog",
                gui_err.unwrap_or_else(|| "endpoint unavailable".into())
            ),
            as_json,
        );
    }

    // Offline virtual bookmark fallback directly into the catalog
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(1, format!("offline bookmark fallback failed: {e}"), as_json),
    };
    let probed = probe_library(&lib_p, Some(&eff_state));
    if probed.has_sync_conflict {
        return CliOutput::err(
            1,
            "collect refused: cloud sync conflict detected (library is read-only)",
            as_json,
        );
    }
    let _write_lock = match trove_write::guard::acquire_write_lock_in(
        &eff_state,
        &lib_p,
        trove_write::guard::DEFAULT_LOCK_TIMEOUT,
    ) {
        Ok(lock) => lock,
        Err(e) => return CliOutput::err(1, format!("collect refused: {e}"), as_json),
    };
    let mut store = match open_store_auto(&lib_p, state_dir.as_deref()) {
        Ok(s) => s,
        Err(e) => return CliOutput::err(1, e, as_json),
    };
    if !store.is_writable() {
        return CliOutput::err(1, "collect refused: library is read-only or conflicted", as_json);
    }
    let req = VirtualAssetCreate {
        id: None,
        payload_kind: "web_bookmark".to_string(),
        name: eff_title.clone(),
        ext: Some("url".to_string()),
        mime: Some("text/uri-list".to_string()),
        schema_version: Some(1),
        body_text: clean_url.clone(),
        body_json: Some(json!({"url": clean_url, "title": eff_title}).to_string()),
        preview_text: Some(clean_url.clone()),
        url: Some(clean_url.clone()),
        annotation: note.clone(),
        tags: tags.clone(),
        folder_ids: folder_id.into_iter().collect(),
        ..Default::default()
    };
    match store.create_virtual_asset(req, "CLI 离线收藏书签") {
        Ok((created_id, _rep)) => {
            if as_json {
                let out = json!({
                    "ok": true,
                    "mode": "offline_bookmark",
                    "id": created_id,
                    "name": eff_title,
                    "url": clean_url,
                    "library": lib_p.to_string_lossy(),
                });
                CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Saved offline web bookmark '{}' (id={}) into '{}'",
                    eff_title,
                    created_id,
                    lib_p.display()
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("offline bookmark failed: {e}"), as_json),
    }
}


// ============================================================================
// Subcommand: open
// ============================================================================

pub(super) fn cmd_open(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove open [TARGET] [OPTIONS]\n",
        "\n",
        "Targets:\n",
        "  (omitted)            Open the active/specified library in Trove.app\n",
        "  trove://...          Open a trove:// deep link directly\n",
        "  <ASSET_ID>           Open an asset in Lightbox (or reveal original file with --reveal)\n",
        "  --folder <ID>        Open a folder scope (trove://scope/folder/<id>)\n",
        "  --tag <NAME>         Open a tag scope (trove://scope/tag/<name>)\n",
        "  --scope <NAME>       Open a built-in scope (all|inbox|unfiled|untagged|missing|trash|...)\n",
        "  --settings[=<TAB>]   Open Settings window (trove://settings[/<tab>])\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --reveal             Reveal library or asset file in Finder (`open -R`)\n",
        "  --dry-run            Print resolved deep link or path without launching\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut target: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut scope: Option<String> = None;
    let mut settings_tab: Option<String> = None;
    let mut reveal = false;
    let mut dry_run = false;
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
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => tag = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--scope" => match take_val(args, &mut i, inline, "--scope") {
                Ok(v) => scope = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--settings" => {
                settings_tab = Some(inline.unwrap_or("").trim().to_string());
            }
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--reveal" | "-R" => reveal = true,
            "--dry-run" => dry_run = true,
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') && target.is_none() => {
                target = Some(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));

    // Resolve either a Finder path (`reveal = true`) or a `trove://` deep link.
    let (launch_mode, resolved_target, resolved_path): (&str, String, Option<String>) =
        if let Some(raw_t) = target.as_deref().filter(|s| s.starts_with("trove://")) {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with a trove:// URL", as_json);
            }
            ("deeplink", raw_t.to_string(), None)
        } else if let Some(tab) = settings_tab {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --settings", as_json);
            }
            let url = if tab.is_empty() {
                "trove://settings".to_string()
            } else {
                format!("trove://settings/{}", url_encode_component(&tab))
            };
            ("deeplink", url, None)
        } else if let Some(fid) = folder {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --folder", as_json);
            }
            if let Ok(lib_p) = resolve_library_path(lib_path, state_dir.as_deref()) {
                if let Ok(lib) = Library::open_auto(&lib_p, state_dir.as_deref(), None) {
                    if lib.is_folder_in_vault(&fid) {
                        return CliOutput::err(
                            1,
                            format!("folder not found (or protected by Private Vault): {fid}"),
                            as_json,
                        );
                    }
                }
            }
            (
                "deeplink",
                format!("trove://scope/folder/{}", url_encode_component(&fid)),
                None,
            )
        } else if let Some(tname) = tag {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --tag", as_json);
            }
            (
                "deeplink",
                format!("trove://scope/tag/{}", url_encode_component(&tname)),
                None,
            )
        } else if let Some(sc) = scope {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --scope", as_json);
            }
            (
                "deeplink",
                format!("trove://scope/{}", url_encode_component(&sc)),
                None,
            )
        } else if let Some(t) = target {
            if lib_path.is_none() && looks_like_known_library(Path::new(&t), &eff_state) {
                let abs = std::fs::canonicalize(&t).unwrap_or_else(|_| PathBuf::from(&t));
                let s = abs.to_string_lossy().into_owned();
                if reveal {
                    ("reveal", s.clone(), Some(s))
                } else {
                    (
                        "deeplink",
                        format!("trove://open?path={}", url_encode_component(&s)),
                        Some(s),
                    )
                }
            } else if reveal {
                let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
                    Ok(p) => p,
                    Err(e) => return CliOutput::err(2, e, as_json),
                };
                let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
                    Ok(l) => l,
                    Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
                };
                let Some(rec) = lib.id_to_idx.get(&t).and_then(|&idx| lib.records.get(idx)) else {
                    return CliOutput::err(1, format!("asset not found: {t}"), as_json);
                };
                if lib.is_item_in_vault(rec) {
                    return CliOutput::err(
                        1,
                        format!("asset not found (or protected by Private Vault): {t}"),
                        as_json,
                    );
                }
                let Some(orig) = rec.original.as_ref().filter(|p| p.exists()) else {
                    return CliOutput::err(
                        1,
                        format!("asset '{t}' has no local original file to reveal"),
                        as_json,
                    );
                };
                let s = orig.to_string_lossy().into_owned();
                ("reveal", s.clone(), Some(s))
            } else {
                // Check if target matches a folder ID in the active library; otherwise open as item
                let mut url = format!("trove://item/{}", url_encode_component(&t));
                let mut item_path = None;
                if let Ok(lib_p) = resolve_library_path(lib_path, state_dir.as_deref()) {
                    if let Ok(lib) = Library::open_auto(&lib_p, state_dir.as_deref(), None) {
                        if let Some(rec) = lib.id_to_idx.get(&t).and_then(|&idx| lib.records.get(idx)) {
                            if lib.is_item_in_vault(rec) {
                                return CliOutput::err(
                                    1,
                                    format!("asset not found (or protected by Private Vault): {t}"),
                                    as_json,
                                );
                            }
                            item_path = rec
                                .original
                                .as_ref()
                                .map(|p| p.to_string_lossy().into_owned());
                        } else if lib.flat_folders.iter().any(|f| f.id == t) {
                            if lib.is_folder_in_vault(&t) {
                                return CliOutput::err(
                                    1,
                                    format!("folder not found (or protected by Private Vault): {t}"),
                                    as_json,
                                );
                            }
                            url = format!("trove://scope/folder/{}", url_encode_component(&t));
                        }
                    }
                }
                ("deeplink", url, item_path)
            }
        } else {
            let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
                Ok(p) => p,
                Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
            };
            let abs = std::fs::canonicalize(&lib_p).unwrap_or(lib_p);
            let s = abs.to_string_lossy().into_owned();
            if reveal {
                ("reveal", s.clone(), Some(s))
            } else {
                (
                    "deeplink",
                    format!("trove://open?path={}", url_encode_component(&s)),
                    Some(s),
                )
            }
        };

    if dry_run {
        if as_json {
            let out = json!({
                "ok": true,
                "dryRun": true,
                "mode": launch_mode,
                "target": resolved_target,
                "path": resolved_path,
            });
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            return CliOutput::ok(resolved_target);
        }
    }

    let mut cmd = Command::new("open");
    if launch_mode == "reveal" {
        cmd.arg("-R");
    }
    cmd.arg(&resolved_target);
    match cmd.status() {
        Ok(st) if st.success() => {
            if as_json {
                let out = json!({
                    "ok": true,
                    "mode": launch_mode,
                    "target": resolved_target,
                    "path": resolved_path,
                });
                CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
            } else {
                CliOutput::ok(format!("Opened ({launch_mode}): {resolved_target}"))
            }
        }
        Ok(st) => CliOutput::err(
            1,
            format!("`open` exited with status {:?} for '{}'", st.code(), resolved_target),
            as_json,
        ),
        Err(e) => CliOutput::err(1, format!("failed executing `open`: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: mcp / serve (exec sibling binaries)
// ============================================================================

fn resolve_sibling_bin(name: &str) -> PathBuf {
    if let Ok(cur) = std::env::current_exe() {
        if let Some(dir) = cur.parent() {
            let cand = dir.join(name);
            if cand.is_file() {
                return cand;
            }
            #[cfg(windows)]
            {
                let cand_exe = dir.join(format!("{name}.exe"));
                if cand_exe.is_file() {
                    return cand_exe;
                }
            }
        }
    }
    PathBuf::from(name)
}

pub(super) fn exec_sibling(bin_name: &str, args: &[String]) -> CliOutput {
    let bin = resolve_sibling_bin(bin_name);
    match Command::new(&bin).args(args).status() {
        Ok(st) => CliOutput {
            exit_code: st.code().unwrap_or(1) as u8,
            stdout: String::new(),
            stderr: String::new(),
        },
        Err(e) => CliOutput::err(
            1,
            format!(
                "failed launching '{}' ({}): {e}",
                bin_name,
                bin.display()
            ),
            false,
        ),
    }
}


// ============================================================================
// Subcommand: events (UDS `trove-bus.sock` NDJSON stream with catalog fallback)
// ============================================================================

pub(super) fn cmd_events(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove events [OPTIONS]\n",
        "\n",
        "Emit NDJSON library events from STATE_DIR/trove-bus.sock (live local bus)\n",
        "with automatic offline fallback to the library catalog undo_log.\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Fallback library path when live bus is offline\n",
        "  --since <SEQ>        Only emit events strictly newer than SEQ (default: 0)\n",
        "  --limit <N>          Maximum events to return (default: 50)\n",
        "  --follow             Stream live NDJSON events over trove-bus.sock until EOF/limit\n",
        "  --socket <PATH>      Override Unix Domain Socket path (default: STATE_DIR/trove-bus.sock)\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --privacy-safe       Enforce Private Vault isolation (default: ON, fail-closed)\n",
        "  --json               Wrap batch output in a single JSON envelope (schemaVersion=1)"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut socket_override: Option<PathBuf> = None;
    let mut since: u64 = 0;
    let mut limit: usize = 50;
    let mut follow = false;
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
            "--since" => match take_val(args, &mut i, inline, "--since") {
                Ok(v) => match v.parse::<u64>() {
                    Ok(n) => since = n,
                    Err(_) => {
                        return CliOutput::err(EXIT_USAGE, format!("invalid --since '{v}'"), as_json)
                    }
                },
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => limit = n.clamp(1, 1000),
                    Err(_) => {
                        return CliOutput::err(EXIT_USAGE, format!("invalid --limit '{v}'"), as_json)
                    }
                },
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--socket" => match take_val(args, &mut i, inline, "--socket") {
                Ok(v) => socket_override = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--follow" | "-f" => follow = true,
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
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

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));

    // 1. Try connecting to live Unix Domain Socket `STATE_DIR/trove-bus.sock`
    #[cfg(unix)]
    {
        let disc_sock = read_runtime_discovery(&eff_state)
            .and_then(|d| d.socket_path)
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from);
        let sock_path = socket_override
            .clone()
            .or(disc_sock)
            .unwrap_or_else(|| eff_state.join("trove-bus.sock"));

        if sock_path.exists() {
            if let Ok(mut stream) = std::os::unix::net::UnixStream::connect(&sock_path) {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(if follow { 5 } else { 3 })));
                let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
                let req = if follow {
                    json!({
                        "cmd": "subscribe",
                        "since": since,
                        "follow": true,
                        "maxEvents": limit,
                    })
                } else {
                    json!({
                        "cmd": "events",
                        "since": since,
                        "follow": false,
                        "limit": limit,
                    })
                };
                let mut line = serde_json::to_string(&req).unwrap_or_else(|_| "{}".into());
                line.push('\n');
                if stream.write_all(line.as_bytes()).is_ok() && stream.flush().is_ok() {
                    let mut reader = BufReader::new(stream);
                    let mut events: Vec<Value> = Vec::new();
                    let mut ndjson_lines: Vec<String> = Vec::new();
                    for _ in 0..limit.saturating_add(4) {
                        let mut buf = String::new();
                        match reader.read_line(&mut buf) {
                            Ok(0) | Err(_) => break,
                            Ok(_) => {
                                let t = buf.trim();
                                if t.is_empty() {
                                    continue;
                                }
                                if let Ok(v) = serde_json::from_str::<Value>(t) {
                                    if let Some(arr) = v.get("events").and_then(Value::as_array) {
                                        for ev in arr.iter().take(limit) {
                                            let mut e = ev.clone();
                                            if let Some(m) = e.as_object_mut() {
                                                m.insert("schemaVersion".into(), json!(CLI_JSON_SCHEMA_VERSION));
                                                m.insert("source".into(), json!("uds_bus"));
                                            }
                                            ndjson_lines.push(serde_json::to_string(&e).unwrap_or_default());
                                            events.push(e);
                                        }
                                        if !follow {
                                            break;
                                        }
                                    } else if let Some(ev) = v.get("event") {
                                        let mut e = ev.clone();
                                        if let Some(m) = e.as_object_mut() {
                                            m.insert("schemaVersion".into(), json!(CLI_JSON_SCHEMA_VERSION));
                                            m.insert("source".into(), json!("uds_bus"));
                                        }
                                        ndjson_lines.push(serde_json::to_string(&e).unwrap_or_default());
                                        events.push(e);
                                        if events.len() >= limit {
                                            break;
                                        }
                                    } else if v.get("ok") == Some(&Value::Bool(true)) && !follow {
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    if as_json {
                        let out = json!({
                            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                            "ok": true,
                            "source": "uds_bus",
                            "socketPath": sock_path.to_string_lossy(),
                            "since": since,
                            "count": events.len(),
                            "events": events,
                        });
                        return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
                    } else {
                        return CliOutput::ok(ndjson_lines.join("\n"));
                    }
                }
            }
        }
    }

    // 2. Offline fallback: read privacy-safe library catalog `undo_log` events (`seq > since`)
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => {
            return CliOutput::err(
                EXIT_RUNTIME,
                format!("live trove-bus.sock unavailable and library auto-discovery failed: {e}"),
                as_json,
            )
        }
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => {
            return CliOutput::err(EXIT_RUNTIME, format!("failed opening library: {e}"), as_json)
        }
    };
    let lib_id = effective_library_id(&lib, state_dir.as_deref());
    let mut events: Vec<Value> = Vec::new();
    let mut ndjson_lines: Vec<String> = Vec::new();
    if let Some(ref mtx) = lib.store {
        let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(mut stmt) = guard.conn().prepare(
            "SELECT seq, created_at_ms, op, label FROM undo_log WHERE seq > ?1 ORDER BY seq ASC LIMIT ?2",
        ) {
            if let Ok(rows) = stmt.query_map(
                rusqlite::params![since as i64, limit as i64],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                    ))
                },
            ) {
                for (seq, ts_ms, op, label) in rows.flatten() {
                    let ev = json!({
                        "schemaVersion": CLI_JSON_SCHEMA_VERSION,
                        "source": "catalog_undo_log",
                        "seq": seq,
                        "tsMs": ts_ms,
                        "kind": op,
                        "libraryId": lib_id,
                        "label": label,
                    });
                    ndjson_lines.push(serde_json::to_string(&ev).unwrap_or_default());
                    events.push(ev);
                }
            }
        };
    }

    if as_json {
        let out = json!({
            "schemaVersion": CLI_JSON_SCHEMA_VERSION,
            "ok": true,
            "source": "catalog_undo_log",
            "libraryId": lib_id,
            "since": since,
            "count": events.len(),
            "events": events,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        CliOutput::ok(ndjson_lines.join("\n"))
    }
}

