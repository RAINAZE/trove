//! Asset transfer, migration, packaging & projection CLI subcommands: `import`, `export`, `migrate`, `pack`, `unpack`, `mount`.

use serde_json::json;
use std::path::{Path, PathBuf};
use trove_core::platform::state_dir_default;
use trove_core::query::QueryParams;
use trove_core::Library;
use trove_write::export::{
    execute_export_transform, normalize_color_profile, normalize_format, preview_export_transform,
    validate_out_dir, ExportOptions,
};
use trove_write::files::{import_files_with_lib, import_tree_with_lib};

use crate::mount::{mount_library_projection, MountError, MountMode, MountOptions};
use crate::{
    export_library_to_bagit, export_library_to_directory, export_trovelib_to_eagle,
    inspect_trovepack, pack_trovelib_to_trovepack, run_migrate_cli, unpack_trovepack_to_trovelib,
    BagItExportOptions, DirExportOptions, EagleExportOptions, FileCopyMode, TrovePackOptions,
    TroveUnpackOptions,
};

use super::{
    extract_count_field, looks_like_known_library, query_library_privacy_safe, read_ids_spec,
    resolve_library_path, split_csv, split_flag, take_val, CliOutput, EXIT_CONFLICT, EXIT_DATALESS,
    EXIT_PRIVACY_DENIED, EXIT_RUNTIME, EXIT_USAGE,
};

// ============================================================================
// Subcommand: import
// ============================================================================

pub(super) fn cmd_import(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove import [LIB] <PATH>... [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --folder <ID>        Target folder ID\n",
        "  --tags <t1,t2,...>   Comma-separated tags to attach\n",
        "  --move               Move source files instead of copying\n",
        "  --tree               Import a directory recursively preserving subfolder hierarchy\n",
        "  --force              Bypass Eagle 41595/vnode write-guard (opt-in override)\n",
        "  --dry-run            Preview import without modifying the library\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut folder_id: Option<String> = None;
    let mut tags: Vec<String> = Vec::new();
    let mut move_src = false;
    let mut tree_mode = false;
    let mut force = false;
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
                Ok(v) => folder_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tags" => match take_val(args, &mut i, inline, "--tags") {
                Ok(v) => tags.extend(split_csv(&v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--move" => move_src = true,
            "--tree" => tree_mode = true,
            "--force" => force = true,
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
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
    let sources: Vec<String> = if lib_path.is_none() {
        if let Some(first) = positionals.first() {
            if looks_like_known_library(Path::new(first), &eff_state)
                || first.ends_with(".trovelib")
                || first.ends_with(".library")
            {
                lib_path = Some(PathBuf::from(first));
                positionals[1..].to_vec()
            } else {
                positionals
            }
        } else {
            Vec::new()
        }
    } else {
        positionals
    };

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };
    if sources.is_empty() {
        return CliOutput::err(2, format!("missing source file/directory path(s)\n\n{usage}"), as_json);
    }

    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    if dry_run {
        let missing: Vec<&String> = sources.iter().filter(|p| !Path::new(p).exists()).collect();
        if !missing.is_empty() {
            return CliOutput::err(
                1,
                format!("source path(s) do not exist: {:?}", missing),
                as_json,
            );
        }
        let preview = json!({
            "ok": true,
            "dryRun": true,
            "library": lib_p.to_string_lossy(),
            "tree": tree_mode,
            "move": move_src,
            "folder": folder_id,
            "tags": tags,
            "paths": sources,
        });
        return if as_json {
            CliOutput::ok(serde_json::to_string_pretty(&preview).unwrap_or_default())
        } else {
            CliOutput::ok(format!(
                "[dry-run] Would import {} source path(s) into '{}'",
                sources.len(),
                lib_p.display()
            ))
        };
    }

    let tags_slice: Option<&[String]> = if tags.is_empty() { None } else { Some(&tags) };
    let result = if tree_mode {
        if sources.len() != 1 {
            return CliOutput::err(
                2,
                "--tree requires exactly one source directory path",
                as_json,
            );
        }
        import_tree_with_lib(
            &lib_p,
            Some(&lib),
            Path::new(&sources[0]),
            folder_id.as_deref(),
            tags_slice,
            None,
            force,
            move_src,
            false,
        )
    } else {
        import_files_with_lib(
            &lib_p,
            Some(&lib),
            &sources,
            folder_id.as_deref(),
            tags_slice,
            None,
            force,
            move_src,
            false,
            None,
        )
    };

    match result {
        Ok(val) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&val).unwrap_or_default())
            } else {
                let imported = extract_count_field(&val, "imported");
                CliOutput::ok(format!("Imported {imported} item(s) into '{}'", lib_p.display()))
            }
        }
        Err(e) => CliOutput::err(1, format!("import failed: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: export
// ============================================================================

pub(super) fn cmd_export(args: &[String], stdin_override: Option<&str>) -> CliOutput {
    let usage = concat!(
        "Usage: trove export [LIB] --out <DIR> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>               Target library (auto-discovered if omitted)\n",
        "  --out <DIR>                Destination directory (must lie outside the library)\n",
        "  --format <FMT>             original (default) | jpeg | png | webp | heic | heic10 | avif | heics | dtcg | dir | eagle | bagit\n",
        "                             ('dir' exports .trovelib, In-Place, or Eagle .library to folder tree + .xmp;\n",
        "                              'eagle' exports .trovelib to Eagle .library;\n",
        "                              'bagit' exports RFC 8493 BagIt archive + PREMIS + offline index.html)\n",
        "  --ids <id1,id2,...>        Explicit comma-separated item IDs to export\n",
        "  --folder <ID>              Export items matching folder ID\n",
        "  --tag <TAG>                Export items matching tag\n",
        "  --q <QUERY>                Export items matching search query\n",
        "  --all                      Export all active items\n",
        "  --max-size <PX>            Max longest edge in pixels (aspect-preserving downscale)\n",
        "  --quality <1..100>         Encoder quality for lossy formats\n",
        "  --preserve-folders         Mirror folder hierarchy in output directory\n",
        "  --strip-metadata           Strip EXIF/GPS/AI metadata during image transcode\n",
        "  --color-profile <PROF>     preserve (default) | srgb | p3\n",
        "  --template <FMT>           Filename template ({name}, {date}, {camera}, {seq}, {w}, {h}, {id})\n",
        "  --no-xmp                   Disable .xmp sidecar generation for `--format dir`\n",
        "  --include-deleted          Include trashed items (for `--format dir|bagit`)\n",
        "  --include-vault            Include Private Vault assets (opt-in for `--format bagit` only)\n",
        "  --no-revisions             Exclude revision chains from `--format bagit`\n",
        "  --org <NAME>               Source-Organization tag in `bag-info.txt` (for `--format bagit`)\n",
        "  --mode <MODE>              File placement mode for dir/eagle/bagit export: clonefile|hardlink|copy\n",
        "  --dry-run                  Preview export without writing files\n",
        "  --state-dir <PATH>         Override STATE_DIR\n",
        "  --json                     Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut out_dir: Option<PathBuf> = None;
    let mut format = "original".to_string();
    let mut ids: Vec<String> = Vec::new();
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut q: Option<String> = None;
    let mut export_all = false;
    let mut max_size: Option<u32> = None;
    let mut quality: Option<u8> = None;
    let mut preserve_folders = false;
    let mut strip_metadata = false;
    let mut color_profile = "preserve".to_string();
    let mut template: Option<String> = None;
    let mut write_xmp = true;
    let mut include_deleted = false;
    let mut include_vault = false;
    let mut include_revisions = true;
    let mut source_org: Option<String> = None;
    let mut file_mode_explicit: Option<FileCopyMode> = None;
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
            "--out" | "-o" => match take_val(args, &mut i, inline, "--out") {
                Ok(v) => out_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--format" | "-f" => match take_val(args, &mut i, inline, "--format") {
                Ok(v) => format = v.to_ascii_lowercase(),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ids" => match take_val(args, &mut i, inline, "--ids") {
                Ok(v) => ids.extend(read_ids_spec(&v, stdin_override)),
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
            "--q" => match take_val(args, &mut i, inline, "--q") {
                Ok(v) => q = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--max-size" => match take_val(args, &mut i, inline, "--max-size") {
                Ok(v) => match v.parse::<u32>() {
                    Ok(n) => max_size = Some(n),
                    Err(_) => return CliOutput::err(2, format!("invalid --max-size '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--quality" => match take_val(args, &mut i, inline, "--quality") {
                Ok(v) => match v.parse::<u8>() {
                    Ok(n) => quality = Some(n),
                    Err(_) => return CliOutput::err(2, format!("invalid --quality '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--color-profile" => match take_val(args, &mut i, inline, "--color-profile") {
                Ok(v) => color_profile = v,
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--template" => match take_val(args, &mut i, inline, "--template") {
                Ok(v) => template = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--mode" => match take_val(args, &mut i, inline, "--mode") {
                Ok(v) => match FileCopyMode::parse(&v) {
                    Some(m) => file_mode_explicit = Some(m),
                    None => return CliOutput::err(2, format!("invalid --mode '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--org" | "--source-org" => match take_val(args, &mut i, inline, "--org") {
                Ok(v) => source_org = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--all" => export_all = true,
            "--preserve-folders" => preserve_folders = true,
            "--strip-metadata" => strip_metadata = true,
            "--no-xmp" => write_xmp = false,
            "--include-deleted" => include_deleted = true,
            "--include-vault" => include_vault = true,
            "--no-revisions" => include_revisions = false,
            "--dry-run" => dry_run = true,
            "--privacy-safe" => {}
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(out_p) = out_dir else {
        return CliOutput::err(2, format!("--out is required\n\n{usage}"), as_json);
    };
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    // Anti-lock-in whole-library exports: `--format dir`, `--format eagle`, and `--format bagit`
    let file_mode = file_mode_explicit.unwrap_or(FileCopyMode::CloneFile);
    if format == "bagit" || format == "bag" {
        let opts = BagItExportOptions {
            file_mode: file_mode_explicit.unwrap_or(FileCopyMode::HardLink),
            include_vault,
            include_deleted,
            include_revisions,
            source_organization: source_org,
            dry_run,
        };
        return match export_library_to_bagit(&lib_p, &out_p, opts, state_dir.as_deref()) {
            Ok(rep) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "Exported RFC 8493 BagIt '{}' -> '{}' ({} assets, {} revisions, Payload-Oxum {}, vault_excluded={}) in {} ms",
                        rep.src_path,
                        rep.dst_path,
                        rep.exported_assets,
                        rep.exported_revisions,
                        rep.payload_oxum,
                        rep.vault_excluded,
                        rep.elapsed_ms
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("BagIt export failed: {e}"), as_json),
        };
    }

    if format == "dir" || format == "directory" {
        let opts = DirExportOptions {
            file_mode,
            write_xmp_sidecars: write_xmp,
            include_deleted,
            dry_run,
            exclude_vault: true,
        };
        return match export_library_to_directory(&lib_p, &out_p, opts, state_dir.as_deref()) {
            Ok(rep) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "Exported directory '{}' -> '{}' ({} items, {} xmp sidecars, {} missing) in {} ms",
                        rep.src_path,
                        rep.dst_path,
                        rep.exported_items,
                        rep.xmp_written,
                        rep.missing_files,
                        rep.elapsed_ms
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("directory export failed: {e}"), as_json),
        };
    }

    if format == "eagle" || format == "eagle-library" {
        let opts = EagleExportOptions {
            file_mode,
            dry_run,
            exclude_vault: true,
        };
        return match export_trovelib_to_eagle(&lib_p, &out_p, opts) {
            Ok(rep) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "Exported Eagle .library '{}' -> '{}' ({} items, {} folders, {} tags) in {} ms",
                        rep.src_path,
                        rep.dst_path,
                        rep.exported_items,
                        rep.folders_exported,
                        rep.tags_exported,
                        rep.elapsed_ms
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("Eagle export failed: {e}"), as_json),
        };
    }

    // Standard per-asset transcode/resize export
    let norm_fmt = match normalize_format(&format) {
        Ok(f) => f,
        Err(e) => return CliOutput::err(2, e.to_string(), as_json),
    };
    let norm_prof = match normalize_color_profile(&color_profile) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, e.to_string(), as_json),
    };

    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    if ids.is_empty() {
        if export_all || folder.is_some() || tag.is_some() || q.is_some() {
            let qp = QueryParams {
                folder: folder.as_deref(),
                tag: tag.as_deref(),
                ext: None,
                q: q.as_deref(),
                sort: "btime_desc",
                offset: 0,
                limit: None,
                include_deleted,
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
            let (rows, _, _) = query_library_privacy_safe(&lib, &qp);
            ids = rows.into_iter().map(|r| r.id.clone()).collect();
        } else {
            return CliOutput::err(
                2,
                "specify items to export via --ids, --folder, --tag, --q, or --all (or use --format dir|eagle|bagit)",
                as_json,
            );
        }
    } else if !lib.effective_vault_folder_ids.is_empty() {
        // Fail-closed: strip any explicitly requested IDs that reside inside Private Vault
        ids.retain(|id| {
            lib.id_to_idx
                .get(id)
                .and_then(|&idx| lib.records.get(idx))
                .map(|r| !lib.is_item_in_vault(r))
                .unwrap_or(false)
        });
    }

    if ids.is_empty() {
        return CliOutput::err(
            1,
            "no items matched export selection (Private Vault assets are excluded)",
            as_json,
        );
    }

    let abs_out = if out_p.is_absolute() {
        out_p
    } else {
        std::env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(&out_p)
    };
    if trove_core::platform::same_path(&lib_p, &abs_out)
        || trove_core::platform::path_is_inside(&abs_out, &lib_p)
    {
        return CliOutput::err(2, "export.transform：out_dir 不能落在库目录内", as_json);
    }
    if !dry_run && !abs_out.exists() {
        if let Err(e) = std::fs::create_dir_all(&abs_out) {
            return CliOutput::err(1, format!("failed creating --out directory: {e}"), as_json);
        }
    }
    let validated_out = if dry_run && !abs_out.exists() {
        abs_out
    } else {
        match validate_out_dir(&lib_p, &abs_out.to_string_lossy()) {
            Ok(p) => p,
            Err(e) => return CliOutput::err(2, e.to_string(), as_json),
        }
    };

    let opts = ExportOptions {
        out_dir: validated_out,
        ids,
        format: norm_fmt,
        max_size,
        quality,
        preserve_folders,
        force: !dry_run,
        strip_metadata,
        color_profile: norm_prof,
        keep_original_format_on_resize: true,
        filename_template: template,
        sequence: None,
    };

    if dry_run {
        match preview_export_transform(&lib_p, Some(&lib), &opts, false) {
            Ok(lines) => {
                if as_json {
                    CliOutput::ok(
                        serde_json::to_string_pretty(&json!({
                            "ok": true,
                            "dryRun": true,
                            "preview": lines,
                        }))
                        .unwrap_or_default(),
                    )
                } else {
                    CliOutput::ok(lines.join("\n"))
                }
            }
            Err(e) => CliOutput::err(1, format!("export preview failed: {e}"), as_json),
        }
    } else {
        match execute_export_transform(&lib_p, Some(&lib), &opts, false) {
            Ok(val) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&val).unwrap_or_default())
                } else {
                    let count = extract_count_field(&val, "exported");
                    CliOutput::ok(format!("Exported {count} asset(s) to '{}'", opts.out_dir.display()))
                }
            }
            Err(e) => CliOutput::err(1, format!("export failed: {e}"), as_json),
        }
    }
}

// ============================================================================
// Subcommand: migrate
// ============================================================================

pub(super) fn cmd_migrate(args: &[String]) -> CliOutput {
    let out = run_migrate_cli(args, "trove migrate");
    CliOutput {
        exit_code: out.exit_code,
        stdout: out.stdout,
        stderr: out.stderr,
    }
}

// ============================================================================
// Subcommand: pack / unpack
// ============================================================================

pub(super) fn cmd_pack(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove pack --from <SRC.trovelib> --to <OUT.trovepack> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --from <PATH>        Source .trovelib package\n",
        "  --to <PATH>          Destination .trovepack archive file\n",
        "  --ids <id1,id2,...>  Pack only specified item IDs\n",
        "  --folder <ID>        Pack only items inside folder subtree\n",
        "  --compress-media     DEFLATE-compress media payloads (default: store media uncompressed)\n",
        "  --dry-run            Inspect pack counts without writing archive\n",
        "  --json               Emit JSON output"
    );

    let mut from: Option<PathBuf> = None;
    let mut to: Option<PathBuf> = None;
    let mut opts = TrovePackOptions {
        exclude_vault: true,
        ..Default::default()
    };
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--from" => match take_val(args, &mut i, inline, "--from") {
                Ok(v) => from = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--to" => match take_val(args, &mut i, inline, "--to") {
                Ok(v) => to = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ids" => match take_val(args, &mut i, inline, "--ids") {
                Ok(v) => {
                    let parsed = split_csv(&v);
                    opts.item_ids.get_or_insert_with(Vec::new).extend(parsed);
                }
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => opts.folder_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--compress-media" => opts.compress_media = true,
            "--dry-run" => opts.dry_run = true,
            "--privacy-safe" => opts.exclude_vault = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && from.is_none() => {
                from = Some(PathBuf::from(other));
            }
            other if !other.starts_with('-') && to.is_none() => {
                to = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let (Some(src), Some(dst)) = (from, to) else {
        return CliOutput::err(2, format!("both --from and --to are required\n\n{usage}"), as_json);
    };

    match pack_trovelib_to_trovepack(&src, &dst, opts) {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Packed '{}' -> '{}' ({} items, {} entries, {} bytes archive) in {} ms",
                    rep.src_path,
                    rep.dst_path,
                    rep.item_count,
                    rep.entry_count,
                    rep.archive_bytes,
                    rep.elapsed_ms
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("pack failed: {e}"), as_json),
    }
}

pub(super) fn cmd_unpack(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove unpack --from <IN.trovepack> [--to <DST.trovelib>] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --from <PATH>        Source .trovepack archive\n",
        "  --to <PATH>          Destination .trovelib package (required unless --inspect)\n",
        "  --merge              Merge unpacked assets into an existing .trovelib\n",
        "  --inspect            Only inspect trovepack.json manifest without extracting\n",
        "  --dry-run            Validate archive and SHA-256 without writing destination\n",
        "  --json               Emit JSON output"
    );

    let mut from: Option<PathBuf> = None;
    let mut to: Option<PathBuf> = None;
    let mut opts = TroveUnpackOptions::default();
    let mut inspect_only = false;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--from" => match take_val(args, &mut i, inline, "--from") {
                Ok(v) => from = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--to" => match take_val(args, &mut i, inline, "--to") {
                Ok(v) => to = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--merge" => opts.merge_into_existing = true,
            "--inspect" => inspect_only = true,
            "--dry-run" => opts.dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && from.is_none() => {
                from = Some(PathBuf::from(other));
            }
            other if !other.starts_with('-') && to.is_none() => {
                to = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(src) = from else {
        return CliOutput::err(2, format!("--from is required\n\n{usage}"), as_json);
    };

    if inspect_only {
        return match inspect_trovepack(&src) {
            Ok(m) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&m).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "TrovePack '{}' (library={}, id={}, items={}, folders={}, files={}, sha256_verified={})",
                        src.display(),
                        m.library_name,
                        m.library_id,
                        m.item_count,
                        m.folder_count,
                        m.files_extracted,
                        m.sha256_verified
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("inspect failed: {e}"), as_json),
        };
    }

    let Some(dst) = to else {
        return CliOutput::err(2, format!("--to is required (or pass --inspect)\n\n{usage}"), as_json);
    };

    match unpack_trovepack_to_trovelib(&src, &dst, opts) {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Unpacked '{}' -> '{}' ({} items, {} files extracted, {} SHA-256 verified) in {} ms",
                    rep.src_path,
                    rep.dst_path,
                    rep.item_count,
                    rep.files_extracted,
                    rep.sha256_verified,
                    rep.elapsed_ms
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("unpack failed: {e}"), as_json),
    }
}


// ============================================================================
// Subcommand: mount (`trove mount <folder-or-query> <dest-dir>`)
// ============================================================================

pub(super) fn cmd_mount(args: &[String], stdin_override: Option<&str>) -> CliOutput {
    let usage = concat!(
        "Usage: trove mount <FOLDER_OR_QUERY> <DEST_DIR> [OPTIONS]\n",
        "\n",
        "Project matching visible assets into <DEST_DIR> using zero-space APFS clonefile(2)\n",
        "plus `.trove-mount-manifest.json` SHA-256 verification. Source library is NEVER modified.\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --mode <MODE>        clonefile (default) | hardlink | symlink | copy\n",
        "  --ids <CSV|->        Mount explicit asset IDs (pass `-` to read from stdin)\n",
        "  --tag <TAG>          Additional tag filter\n",
        "  --ext <EXT>          Additional extension filter\n",
        "  --limit <N>          Maximum files to project\n",
        "  --preserve-folders   Preserve folder hierarchy inside <DEST_DIR>\n",
        "  --verify-sha256      Always hash projected files into manifest\n",
        "  --fail-on-dataless   Abort with exit code 5 if any matched file is SF_DATALESS\n",
        "  --dry-run            Preview projection without writing files\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --privacy-safe       Enforce Private Vault isolation (default: ON, fail-closed)\n",
        "  --json               Emit JSON output (schemaVersion=1)"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut opts = MountOptions::default();
    let mut positionals: Vec<String> = Vec::new();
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
            "--mode" => match take_val(args, &mut i, inline, "--mode") {
                Ok(v) => match MountMode::parse(&v) {
                    Ok(m) => opts.mode = m,
                    Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
                },
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--ids" => match take_val(args, &mut i, inline, "--ids") {
                Ok(v) => opts.explicit_ids.extend(read_ids_spec(&v, stdin_override)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => opts.tag = Some(v),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--ext" => match take_val(args, &mut i, inline, "--ext") {
                Ok(v) => opts.ext = Some(v),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => opts.limit = Some(n),
                    Err(_) => {
                        return CliOutput::err(EXIT_USAGE, format!("invalid --limit '{v}'"), as_json)
                    }
                },
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(EXIT_USAGE, e, as_json),
            },
            "--preserve-folders" => opts.preserve_folders = true,
            "--verify-sha256" => opts.verify_sha256 = true,
            "--fail-on-dataless" => opts.fail_on_dataless = true,
            "--dry-run" => opts.dry_run = true,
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

    let dest_dir = match positionals.as_slice() {
        [dest] if !opts.explicit_ids.is_empty() => PathBuf::from(dest),
        [selector, dest] => {
            opts.selector = selector.clone();
            PathBuf::from(dest)
        }
        _ => {
            return CliOutput::err(
                EXIT_USAGE,
                format!("mount requires <FOLDER_OR_QUERY> <DEST_DIR> (or --ids ... <DEST_DIR>)\n\n{usage}"),
                as_json,
            )
        }
    };

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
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

    match mount_library_projection(&lib, &eff_state, &dest_dir, &opts) {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Mounted {} asset(s) -> '{}' (mode={}, cloned={}, hardlinked={}, symlinked={}, copied={}, dataless={}, manifest={})",
                    rep.mounted_count,
                    rep.dest_dir,
                    rep.mode,
                    rep.cloned_count,
                    rep.hardlinked_count,
                    rep.symlinked_count,
                    rep.copied_count,
                    rep.dataless_count,
                    rep.manifest_path
                ))
            }
        }
        Err(MountError::InvalidArgs(m)) => CliOutput::err(EXIT_USAGE, m, as_json),
        Err(MountError::Conflict(m)) => CliOutput::err(EXIT_CONFLICT, m, as_json),
        Err(MountError::PrivacyDenied(m)) => CliOutput::err(EXIT_PRIVACY_DENIED, m, as_json),
        Err(MountError::Dataless(ids)) => {
            CliOutput::err(EXIT_DATALESS, MountError::Dataless(ids).to_string(), as_json)
        }
        Err(MountError::Io(m)) => CliOutput::err(EXIT_RUNTIME, m, as_json),
    }
}

