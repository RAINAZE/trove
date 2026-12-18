//! First-class MCP 2.5 write tools (`item_update`, `moodboard_create`, `moodboard_update`,
//! `stack_create`, `stack_update`, `stack_dissolve`, `video_bookmarks_mutate`,
//! `export_to_root`, `import_from_root`, `collect_url`).
//! Every write tool enforces `--allow-write`, `NO_MCP` fail-closed isolation,
//! In-Place physical-folder guards, and `dry_run=true` default preview.

use rusqlite::OptionalExtension;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::asset::clean_name;
use trove_core::library::load_item_raw;
use trove_core::platform::{is_junk_name, same_path};
use trove_core::LibraryMode;
use trove_store::{MoodboardNodeRow, MoodboardRow, StackRow, WorkflowMutation};
use trove_write::export::{
    execute_export_transform, normalize_color_profile, normalize_format, preflight_export_dataless,
    preview_export_transform, validate_options_v2,
};
use trove_write::files::import_files_with_lib;
use trove_write::guard::{acquire_write_lock_for_lib, ensure_writable_for_lib};
use trove_write::item_update::{apply as apply_legacy_item_update, build_changes};
use trove_write::store_ops::update_items_from_spec_managed;

use crate::privacy::check_visible_item;
use crate::roots::{
    is_blocked_executable_ext, parse_http_url_parts, resolve_export_dir_in_roots,
    validate_collect_url, validate_import_file_in_roots, validate_path_in_roots,
};
use crate::semantic_client::{
    call_loopback_collect, parse_loopback_gui_url, read_discovery, CollectBridgeOutcome,
};
use crate::tools_read::{
    arg_bool, arg_opt_str, merged_str_list_arg, normalize_video_bookmark_entries,
    parse_str_list_arg, parse_triage_value, triage_label,
};
use crate::{gen_workflow_id, now_ms, Session};

pub(crate) fn ensure_write_enabled(sess: &Session) -> Result<(), String> {
    if !sess.allow_write {
        return Err("写操作未启用：服务端要用 --allow-write 启动才能写库（当前只读）".into());
    }
    Ok(())
}

fn dedup_str_list(items: Vec<String>, case_insensitive: bool) -> Vec<String> {
    let mut seen = HashSet::with_capacity(items.len());
    let mut out = Vec::with_capacity(items.len());
    for s in items {
        let key = if case_insensitive {
            s.to_lowercase()
        } else {
            s.clone()
        };
        if seen.insert(key) {
            out.push(s);
        }
    }
    out
}

pub(crate) fn tool_item_update(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;

    // Flatten optional nested `patch` object (top-level keys override `patch` if duplicated).
    let mut eff = Map::new();
    if let Some(patch_obj) = args.get("patch").and_then(|v| v.as_object()) {
        for (k, v) in patch_obj {
            eff.insert(k.clone(), v.clone());
        }
    }
    for (k, v) in args {
        if k != "patch" {
            eff.insert(k.clone(), v.clone());
        }
    }

    let dry_run = arg_bool(&eff, &["dry_run"], true);
    let force = arg_bool(&eff, &["force"], false);
    let jdir_opt = arg_opt_str(&eff, &["journal_dir", "journalDir"]).map(PathBuf::from);

    // 1. Collect target item IDs (`id`, `iid`, and `ids`, deduplicated preserving order)
    let mut raw_ids = Vec::new();
    for key in ["id", "iid"] {
        if let Some(one) = arg_opt_str(&eff, &[key]) {
            raw_ids.push(one.to_string());
        }
    }
    raw_ids.extend(parse_str_list_arg(eff.get("ids")));
    let target_ids = dedup_str_list(raw_ids, false);
    if target_ids.is_empty() {
        return Err("item_update 缺少目标条目 id / iid 或 ids".into());
    }

    // 2. Parse & pre-validate mutation fields
    let want_name: Option<String> = eff
        .get("name")
        .filter(|v| !v.is_null())
        .map(|nv| {
            let raw_s = nv.as_str().ok_or_else(|| "name 必须是字符串".to_string())?;
            clean_name(raw_s)
        })
        .transpose()?;

    let want_star: Option<i64> = eff
        .get("star")
        .filter(|v| !v.is_null())
        .map(|sv| {
            let v = sv
                .as_i64()
                .or_else(|| sv.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
                .ok_or_else(|| "star 必须是整数 0..=5".to_string())?;
            if !(0..=5).contains(&v) {
                return Err("star 必须在 0..=5 之间".to_string());
            }
            Ok(v)
        })
        .transpose()?;

    let want_triage: Option<u8> = eff
        .get("triage")
        .filter(|v| !v.is_null())
        .map(parse_triage_value)
        .transpose()?;

    let parse_nullable_str = |key: &str, label: &str| -> Result<Option<String>, String> {
        match eff.get(key) {
            None => Ok(None),
            Some(v) if v.is_null() => Ok(Some(String::new())),
            Some(v) => v
                .as_str()
                .map(|s| Some(s.to_string()))
                .ok_or_else(|| format!("{label} 只能是字符串或 null")),
        }
    };
    let want_ann = parse_nullable_str("annotation", "annotation")?;
    let want_url = parse_nullable_str("url", "url")?;

    let want_deleted: Option<bool> = eff
        .get("is_deleted")
        .or_else(|| eff.get("isDeleted"))
        .filter(|v| !v.is_null())
        .map(|v| {
            v.as_bool()
                .ok_or_else(|| "is_deleted 必须是布尔值".to_string())
        })
        .transpose()?;

    let replace_tags = eff
        .get("tags")
        .filter(|v| !v.is_null())
        .map(|tv| dedup_str_list(parse_str_list_arg(Some(tv)), true));
    let add_tags = merged_str_list_arg(&eff, "tags_add", "addTags");
    let remove_tags = merged_str_list_arg(&eff, "tags_remove", "removeTags");
    let has_tag_op = replace_tags.is_some() || !add_tags.is_empty() || !remove_tags.is_empty();

    let replace_folders = eff
        .get("folders")
        .filter(|v| !v.is_null())
        .map(|fv| dedup_str_list(parse_str_list_arg(Some(fv)), false));
    let add_folders = merged_str_list_arg(&eff, "folders_add", "addFolders");
    let remove_folders = merged_str_list_arg(&eff, "folders_remove", "removeFolders");
    let has_folder_op =
        replace_folders.is_some() || !add_folders.is_empty() || !remove_folders.is_empty();

    if want_name.is_none()
        && want_star.is_none()
        && want_triage.is_none()
        && want_ann.is_none()
        && want_url.is_none()
        && want_deleted.is_none()
        && !has_tag_op
        && !has_folder_op
    {
        return Err(
            "item_update 至少需要提供一个修改字段（star/annotation/url/tags_add/tags_remove/folders_add/folders_remove/name/triage/is_deleted）"
                .into(),
        );
    }

    // 3. Enforce fail-closed MCP privacy checks & In-Place fs-folder guard BEFORE dry_run or write
    let (mode, diffs, would_change_lines, normalized_spec) = {
        let lib = sess.lib_mut()?;
        if want_triage.is_some() && lib.mode == LibraryMode::EagleLegacy {
            return Err("triage 审片状态仅支持原生 .trovelib / In-Place 库".into());
        }

        for iid in &target_ids {
            let _ = check_visible_item(lib, iid)?;
        }

        // Refuse assigning into or referencing ANY missing or mcp_visible=0 folder (zero oracle).
        for fid in replace_folders
            .iter()
            .flatten()
            .chain(add_folders.iter())
            .chain(remove_folders.iter())
        {
            if !lib.folder_nodes.contains_key(fid) || !lib.is_folder_mcp_visible(fid) {
                return Err(format!("文件夹不存在：{fid}"));
            }
        }

        // In-Place physical folder safety check (mirrors store_ops.rs even in dry_run=true).
        let fs_folders_map: HashMap<&str, &str> = if lib.mode == LibraryMode::InPlace
            && (replace_folders.is_some() || !add_folders.is_empty())
        {
            lib.flat_folders
                .iter()
                .filter(|f| f.source == "fs")
                .map(|f| (f.id.as_str(), f.name.as_str()))
                .collect()
        } else {
            HashMap::new()
        };
        for fid in &add_folders {
            if let Some(&fname) = fs_folders_map.get(fid.as_str()) {
                return Err(format!(
                    "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                ));
            }
        }

        // Build normalized spec map for execution
        let mut spec = Map::new();
        if let Some(ref nn) = want_name {
            spec.insert("name".into(), json!(nn));
        }
        if let Some(s) = want_star {
            spec.insert("star".into(), json!(s));
        }
        if let Some(t) = want_triage {
            spec.insert("triage".into(), json!(t as i64));
        }
        if let Some(ref a) = want_ann {
            spec.insert(
                "annotation".into(),
                if a.is_empty() { Value::Null } else { json!(a) },
            );
        }
        if let Some(ref u) = want_url {
            spec.insert("url".into(), if u.is_empty() { Value::Null } else { json!(u) });
        }
        if let Some(d) = want_deleted {
            spec.insert("isDeleted".into(), json!(d));
        }
        if let Some(ref rt) = replace_tags {
            spec.insert("tags".into(), json!(rt));
        } else {
            if !add_tags.is_empty() {
                spec.insert("tags_add".into(), json!(add_tags));
            }
            if !remove_tags.is_empty() {
                spec.insert("tags_remove".into(), json!(remove_tags));
            }
        }
        if let Some(ref rf) = replace_folders {
            spec.insert("folders".into(), json!(rf));
        } else {
            if !add_folders.is_empty() {
                spec.insert("folders_add".into(), json!(add_folders));
            }
            if !remove_folders.is_empty() {
                spec.insert("folders_remove".into(), json!(remove_folders));
            }
        }

        // Compute deterministic per-item diff preview
        let mut diffs: Vec<Value> = Vec::new();
        let mut lines: Vec<String> = Vec::new();
        for iid in &target_ids {
            let rec = &lib.records[*lib.id_to_idx.get(iid).unwrap()];
            let mut ch = Map::new();
            let mut notes: Vec<String> = Vec::new();

            if let Some(ref nn) = want_name {
                if rec.name != *nn {
                    ch.insert("name".into(), json!({"from": rec.name, "to": nn}));
                    notes.push(format!("name: {} → {nn}", rec.name));
                }
            }
            if let Some(s) = want_star {
                let cur = rec.star.unwrap_or(0);
                if cur != s {
                    ch.insert("star".into(), json!({"from": cur, "to": s}));
                    notes.push(format!("star: ★{cur} → ★{s}"));
                }
            }
            if let Some(t) = want_triage {
                if rec.triage != t {
                    ch.insert(
                        "triage".into(),
                        json!({"from": triage_label(rec.triage), "to": triage_label(t)}),
                    );
                    notes.push(format!(
                        "triage: {} → {}",
                        triage_label(rec.triage),
                        triage_label(t)
                    ));
                }
            }
            if let Some(ref a) = want_ann {
                if rec.annotation.as_str() != a.as_str() {
                    ch.insert(
                        "annotation".into(),
                        json!({"from": rec.annotation.as_str(), "to": a}),
                    );
                    notes.push("更新备注".into());
                }
            }
            if let Some(ref u) = want_url {
                if rec.url.as_str() != u.as_str() {
                    ch.insert("url".into(), json!({"from": rec.url.as_str(), "to": u}));
                    notes.push("更新 URL".into());
                }
            }
            if let Some(d) = want_deleted {
                if rec.is_deleted != d {
                    ch.insert("isDeleted".into(), json!({"from": rec.is_deleted, "to": d}));
                    notes.push(if d { "移入回收站".into() } else { "从回收站还原".into() });
                }
            }
            if let Some(ref rt) = replace_tags {
                if rec.tags != *rt {
                    ch.insert("tags".into(), json!({"from": rec.tags, "to": rt}));
                    notes.push(format!("tags → {}", rt.len()));
                }
            } else if !add_tags.is_empty() || !remove_tags.is_empty() {
                let mut next = rec.tags.clone();
                for rem in &remove_tags {
                    let rl = rem.to_lowercase();
                    next.retain(|x| x.trim().to_lowercase() != rl);
                }
                for add in &add_tags {
                    let al = add.to_lowercase();
                    if !next.iter().any(|x| x.trim().to_lowercase() == al) {
                        next.push(add.clone());
                    }
                }
                if next != rec.tags {
                    ch.insert("tags".into(), json!({"from": rec.tags, "to": next}));
                    notes.push(format!("tags: {} → {}", rec.tags.len(), next.len()));
                }
            }
            if let Some(ref rf) = replace_folders {
                for fid in rf {
                    if let Some(&fname) = fs_folders_map.get(fid.as_str()) {
                        if !rec.folders.iter().any(|c| c == fid) {
                            return Err(format!(
                                "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                            ));
                        }
                    }
                }
                if rec.folders != *rf {
                    ch.insert("folders".into(), json!({"from": rec.folders, "to": rf}));
                    notes.push(format!("folders → {}", rf.len()));
                }
            } else if !add_folders.is_empty() || !remove_folders.is_empty() {
                let mut next = rec.folders.clone();
                for rem in &remove_folders {
                    next.retain(|x| x != rem);
                }
                for add in &add_folders {
                    if !next.contains(add) {
                        next.push(add.clone());
                    }
                }
                if next != rec.folders {
                    ch.insert("folders".into(), json!({"from": rec.folders, "to": next}));
                    notes.push(format!("folders: {} → {}", rec.folders.len(), next.len()));
                }
            }

            if !ch.is_empty() {
                lines.push(format!("{} ({}): {}", rec.id, rec.name, notes.join(", ")));
                diffs.push(json!({
                    "id": rec.id,
                    "name": rec.name,
                    "changes": ch,
                    "notes": notes,
                }));
            }
        }
        (lib.mode, diffs, lines, spec)
    };

    if dry_run {
        return Ok(json!({
            "action": "item.update",
            "dry_run": true,
            "needs_write": true,
            "targetCount": target_ids.len(),
            "changeCount": diffs.len(),
            "would_change": would_change_lines,
            "items": diffs,
        }));
    }
    if diffs.is_empty() {
        return Ok(json!({
            "action": "item.update",
            "dry_run": false,
            "updated": 0,
            "ids": [],
            "would_change": [],
            "items": [],
            "notes": ["所有字段与当前值一致，无实际写入"],
        }));
    }

    // 4. Commit atomically with SQLite Undo/Redo (ManagedV1 / InPlace) or SHA-256 Journal (EagleLegacy)
    if mode != LibraryMode::EagleLegacy {
        let label = format!("MCP 更新资产 ({})", diffs.len());
        let (_, res) = update_items_from_spec_managed(
            &sess.path,
            sess.lib.as_deref(),
            &target_ids,
            &normalized_spec,
            Some(&label),
            force,
        )
        .map_err(|e| e.to_string())?;
        let mut out = res.as_object().cloned().unwrap_or_default();
        out.insert("action".into(), json!("item.update"));
        out.insert("dry_run".into(), json!(false));
        out.insert("undoSupported".into(), json!(true));
        out.insert("redoSupported".into(), json!(true));
        out.insert("undoMode".into(), json!("sqlite_tx"));
        out.insert("items".into(), Value::Array(diffs));
        let out_val = Value::Object(out);
        sess.after_self_write(&out_val)?;
        return Ok(out_val);
    }

    let mut planned = Vec::with_capacity(target_ids.len());
    for iid in &target_ids {
        if let Some(raw) = load_item_raw(&sess.path, iid) {
            let (ch, _) = build_changes(&raw, &normalized_spec).map_err(|e| e.to_string())?;
            if !ch.is_empty() {
                planned.push((iid.clone(), ch));
            }
        }
    }
    if planned.is_empty() {
        return Ok(json!({
            "action": "item.update",
            "dry_run": false,
            "updated": 0,
            "ids": [],
            "items": [],
        }));
    }
    let res = apply_legacy_item_update(
        &sess.path,
        &planned,
        "mcp-item-update",
        jdir_opt.as_deref(),
        force,
        true,
    )
    .map_err(|e| e.to_string())?;
    sess.forget();
    let mut out = res.as_object().cloned().unwrap_or_default();
    out.insert("action".into(), json!("item.update"));
    out.insert("dry_run".into(), json!(false));
    out.insert("undoSupported".into(), json!(true));
    out.insert("redoSupported".into(), json!(false));
    out.insert("undoMode".into(), json!("sha256_journal"));
    out.insert("items".into(), Value::Array(diffs));
    Ok(Value::Object(out))
}

pub(crate) fn run_moodboard_create(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let name = arg_opt_str(args, &["name"])
        .ok_or("moodboard_create：name 不能为空")?
        .to_string();
    let dry = arg_bool(args, &["dry_run"], true);
    let lib = sess.lib_mut()?;
    if lib.mode == LibraryMode::EagleLegacy {
        return Err("moodboard_create 仅支持原生 .trovelib / 原位库".into());
    }

    let board_id = gen_workflow_id("mb");
    let mut nodes: Vec<MoodboardNodeRow> = Vec::new();
    let mut seen_node_items: Vec<String> = Vec::new();

    if let Some(raw_nodes) = args.get("nodes").and_then(|v| v.as_array()) {
        for (idx, nv) in raw_nodes.iter().enumerate() {
            let no = nv
                .as_object()
                .ok_or("moodboard_create：nodes 元素必须是对象")?;
            let kind = no
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("asset")
                .to_string();
            let aid = arg_opt_str(no, &["item_id", "itemId", "asset_id", "assetId"])
                .unwrap_or("")
                .to_string();
            if !aid.is_empty() || kind == "asset" {
                let _ = check_visible_item(lib, &aid)?;
                seen_node_items.push(aid.clone());
            }
            nodes.push(MoodboardNodeRow {
                id: format!("{board_id}_n_{idx}"),
                board_id: board_id.clone(),
                asset_id: aid,
                x: no
                    .get("x")
                    .and_then(|v| v.as_f64())
                    .unwrap_or((idx % 4) as f64 * 320.0),
                y: no
                    .get("y")
                    .and_then(|v| v.as_f64())
                    .unwrap_or((idx / 4) as f64 * 260.0),
                w: no.get("w").and_then(|v| v.as_f64()).unwrap_or(280.0).max(40.0),
                h: no.get("h").and_then(|v| v.as_f64()).unwrap_or(220.0).max(40.0),
                z_index: no
                    .get("z_index")
                    .or_else(|| no.get("zIndex"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(idx as i64),
                note: no
                    .get("note")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                rotation: no.get("rotation").and_then(|v| v.as_f64()).unwrap_or(0.0),
                locked: arg_bool(no, &["locked"], false),
                kind,
                meta_json: None,
            });
        }
    } else if let Some(item_ids) = args.get("item_ids").and_then(|v| v.as_array()) {
        for (idx, iv) in item_ids.iter().enumerate() {
            let aid = iv.as_str().map(str::trim).unwrap_or("");
            let (_, rec) = check_visible_item(lib, aid)?;
            let aspect = match (rec.width, rec.height) {
                (Some(w), Some(h)) if w > 0.0 && h > 0.0 => (w / h).clamp(0.4, 2.5),
                _ => 4.0 / 3.0,
            };
            seen_node_items.push(aid.to_string());
            nodes.push(MoodboardNodeRow {
                id: format!("{board_id}_n_{idx}"),
                board_id: board_id.clone(),
                asset_id: aid.to_string(),
                x: (idx % 4) as f64 * 320.0,
                y: (idx / 4) as f64 * 320.0,
                w: 280.0,
                h: (280.0 / aspect).clamp(120.0, 420.0),
                z_index: idx as i64,
                note: String::new(),
                rotation: 0.0,
                locked: false,
                kind: "asset".into(),
                meta_json: None,
            });
        }
    }

    if dry {
        return Ok(json!({
            "action": "moodboard.create",
            "dry_run": true,
            "needs_write": true,
            "would_change": [format!("新建情绪板「{name}」，包含 {} 个节点", nodes.len())],
            "nodeCount": nodes.len(),
            "itemIds": seen_node_items,
        }));
    }

    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    let node_count = nodes.len();
    let board = MoodboardRow {
        id: board_id.clone(),
        name: name.clone(),
        canvas_state_json: None,
        updated_at_ms: now_ms(),
        nodes,
    };
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertMoodboard(board),
                &format!("MCP 创建情绪板「{name}」"),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "moodboard.create",
        "dry_run": false,
        "id": board_id,
        "name": name,
        "nodeCount": node_count,
        "itemIds": seen_node_items,
    });
    sess.after_self_write(&out)?;
    Ok(out)
}

pub(crate) fn run_stack_create(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let dedup_ids = dedup_str_list(parse_str_list_arg(args.get("ids")), false);
    if dedup_ids.len() < 2 {
        return Err("stack_create：ids 至少需要 2 个不重复条目 ID".into());
    }
    let dry = arg_bool(args, &["dry_run"], true);
    let lib = sess.lib_mut()?;
    if lib.mode == LibraryMode::EagleLegacy {
        return Err("stack_create 仅支持原生 .trovelib / 原位库".into());
    }

    for id in &dedup_ids {
        let _ = check_visible_item(lib, id)?;
    }
    let lead_id = match arg_opt_str(args, &["lead_id", "leadId"]) {
        Some(lid) => {
            let _ = check_visible_item(lib, lid)?;
            if !dedup_ids.iter().any(|x| x == lid) {
                return Err(format!("lead_id 必须包含在 ids 中：{lid}"));
            }
            lid.to_string()
        }
        None => dedup_ids[0].clone(),
    };
    let name = arg_opt_str(args, &["name"])
        .map(str::to_string)
        .unwrap_or_else(|| format!("Stack ({} items)", dedup_ids.len()));

    if dry {
        return Ok(json!({
            "action": "stack.create",
            "dry_run": true,
            "needs_write": true,
            "would_change": [format!("新建叠放组「{name}」（{} 项，封面 {lead_id}）", dedup_ids.len())],
            "leadId": lead_id,
            "ids": dedup_ids,
        }));
    }

    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    let stack_id = gen_workflow_id("stk");
    let row = StackRow {
        id: stack_id.clone(),
        name: name.clone(),
        lead_asset_id: lead_id.clone(),
        created_at_ms: now_ms(),
        member_ids: dedup_ids.clone(),
    };
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertStack(row),
                &format!("MCP 创建叠放组「{name}」"),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "stack.create",
        "dry_run": false,
        "id": stack_id,
        "name": name,
        "leadId": lead_id,
        "ids": dedup_ids,
    });
    sess.after_self_write(&out)?;
    Ok(out)
}

// ============================================================================
// MCP 2.5 Workflow Mutations: `moodboard_update`, `stack_update`,
// `stack_dissolve`, `video_bookmarks_mutate`
// ============================================================================

fn parse_moodboard_node_obj(
    lib: &trove_core::Library,
    board_id: &str,
    default_idx: usize,
    nv: &Value,
) -> Result<(MoodboardNodeRow, Option<String>), String> {
    let no = nv
        .as_object()
        .ok_or("moodboard 节点数组元素必须是 JSON 对象")?;
    let kind = no
        .get("kind")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("asset")
        .to_string();
    let aid = arg_opt_str(no, &["item_id", "itemId", "asset_id", "assetId"])
        .unwrap_or("")
        .to_string();
    let seen = if !aid.is_empty() || kind == "asset" {
        let _ = check_visible_item(lib, &aid)?;
        Some(aid.clone())
    } else {
        None
    };
    let nid = arg_opt_str(no, &["id", "node_id", "nodeId"])
        .map(str::to_string)
        .unwrap_or_else(|| format!("{board_id}_n_{default_idx}_{:x}", now_ms() & 0xFFFF));
    let meta_json = no
        .get("meta")
        .filter(|v| !v.is_null())
        .and_then(|v| serde_json::to_string(v).ok())
        .or_else(|| {
            no.get("meta_json")
                .or_else(|| no.get("metaJson"))
                .and_then(|v| v.as_str())
                .map(str::to_string)
        });
    Ok((
        MoodboardNodeRow {
            id: nid,
            board_id: board_id.to_string(),
            asset_id: aid,
            x: no
                .get("x")
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite())
                .unwrap_or((default_idx % 4) as f64 * 320.0),
            y: no
                .get("y")
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite())
                .unwrap_or((default_idx / 4) as f64 * 260.0),
            w: no
                .get("w")
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite())
                .unwrap_or(280.0)
                .max(40.0),
            h: no
                .get("h")
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite())
                .unwrap_or(220.0)
                .max(40.0),
            z_index: no
                .get("z_index")
                .or_else(|| no.get("zIndex"))
                .and_then(|v| v.as_i64())
                .unwrap_or(default_idx as i64),
            note: no
                .get("note")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            rotation: no
                .get("rotation")
                .and_then(|v| v.as_f64())
                .filter(|v| v.is_finite())
                .unwrap_or(0.0),
            locked: arg_bool(no, &["locked"], false),
            kind,
            meta_json,
        },
        seen,
    ))
}

fn load_moodboard_raw_from_store(
    store: &trove_store::Store,
    board_id: &str,
) -> Result<Option<MoodboardRow>, String> {
    let conn = store.conn();
    let header: Option<(String, Option<String>, i64)> = conn
        .query_row(
            "SELECT name, canvas_state_json, updated_at_ms FROM moodboards WHERE id = ?1",
            rusqlite::params![board_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(|e| format!("读取情绪板失败：{e}"))?;
    let Some((name, canvas_state_json, updated_at_ms)) = header else {
        return Ok(None);
    };
    let mut nodes = Vec::new();
    let mut stmt = conn
        .prepare_cached(
            "SELECT id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind, meta_json \
             FROM moodboard_nodes WHERE board_id = ?1 ORDER BY z_index ASC, id ASC",
        )
        .map_err(|e| format!("读取情绪板节点失败：{e}"))?;
    let mut rows = stmt
        .query(rusqlite::params![board_id])
        .map_err(|e| format!("读取情绪板节点失败：{e}"))?;
    while let Some(r) = rows.next().map_err(|e| format!("遍历情绪板节点失败：{e}"))? {
        nodes.push(MoodboardNodeRow {
            id: r.get(0).unwrap_or_default(),
            board_id: r.get(1).unwrap_or_default(),
            asset_id: r.get(2).unwrap_or_default(),
            x: r.get(3).unwrap_or(0.0),
            y: r.get(4).unwrap_or(0.0),
            w: r.get(5).unwrap_or(280.0),
            h: r.get(6).unwrap_or(220.0),
            z_index: r.get(7).unwrap_or(0),
            note: r.get(8).unwrap_or_default(),
            rotation: r.get(9).unwrap_or(0.0),
            locked: r.get::<_, i64>(10).unwrap_or(0) != 0,
            kind: r.get::<_, String>(11).unwrap_or_else(|_| "asset".into()),
            meta_json: r.get(12).ok().flatten(),
        });
    }
    Ok(Some(MoodboardRow {
        id: board_id.to_string(),
        name,
        canvas_state_json,
        updated_at_ms,
        nodes,
    }))
}

pub(crate) fn run_moodboard_update(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let board_id = arg_opt_str(args, &["id", "board_id", "boardId"])
        .ok_or("moodboard_update：缺少情绪板 id / board_id")?
        .to_string();
    let dry = arg_bool(args, &["dry_run"], true);

    let (next_board, visible_count, visible_item_ids, added_count, removed_count, notes) = {
        let lib = sess.lib_mut()?;
        if lib.mode == LibraryMode::EagleLegacy {
            return Err("moodboard_update 仅支持原生 .trovelib / 原位库".into());
        }
        let existing = {
            let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            load_moodboard_raw_from_store(&store, &board_id)?
        }
        .ok_or_else(|| format!("情绪板不存在：{board_id}"))?;

        // Partition into MCP-visible nodes vs hidden NO_MCP nodes.
        // Hidden nodes are preserved intact on disk and NEVER exposed or removable via MCP.
        let mut hidden_nodes: Vec<MoodboardNodeRow> = Vec::new();
        let mut visible_nodes: Vec<MoodboardNodeRow> = Vec::new();
        for n in existing.nodes {
            let is_hidden = !n.asset_id.trim().is_empty()
                && lib
                    .id_to_idx
                    .get(n.asset_id.trim())
                    .is_some_and(|&i| lib.is_rec_mcp_hidden(&lib.records[i]));
            if is_hidden {
                hidden_nodes.push(n);
            } else {
                visible_nodes.push(n);
            }
        }

        let new_name = arg_opt_str(args, &["name"])
            .map(str::to_string)
            .unwrap_or_else(|| existing.name.clone());
        let new_canvas = if let Some(cs) = args
            .get("canvas_state")
            .or_else(|| args.get("canvasState"))
        {
            if cs.is_null() {
                None
            } else {
                Some(serde_json::to_string(cs).map_err(|e| format!("canvas_state 序列化失败：{e}"))?)
            }
        } else {
            existing.canvas_state_json.clone()
        };

        let remove_node_ids: HashSet<String> =
            merged_str_list_arg(args, "remove_node_ids", "removeNodeIds")
                .into_iter()
                .collect();
        let remove_item_ids = dedup_str_list(
            merged_str_list_arg(args, "remove_item_ids", "removeItemIds"),
            false,
        );
        for aid in &remove_item_ids {
            // Zero existence oracle: reject NO_MCP or missing item IDs uniformly.
            let _ = check_visible_item(lib, aid)?;
        }
        let remove_item_set: HashSet<String> = remove_item_ids.into_iter().collect();

        let add_item_ids = dedup_str_list(
            merged_str_list_arg(args, "add_item_ids", "addItemIds"),
            false,
        );
        let add_nodes_arr = args
            .get("add_nodes")
            .or_else(|| args.get("addNodes"))
            .and_then(|v| v.as_array());
        let replace_nodes_arr = args.get("nodes").and_then(|v| v.as_array());

        let mut added_count = 0usize;
        let mut removed_count = 0usize;
        let mut change_notes: Vec<String> = Vec::new();

        if new_name != existing.name {
            change_notes.push(format!("重命名情绪板：「{}」→「{new_name}」", existing.name));
        }

        if let Some(raw_nodes) = replace_nodes_arr {
            removed_count = visible_nodes.len();
            visible_nodes.clear();
            for (idx, nv) in raw_nodes.iter().enumerate() {
                let (row, _) = parse_moodboard_node_obj(lib, &board_id, idx, nv)?;
                visible_nodes.push(row);
                added_count += 1;
            }
            change_notes.push(format!("替换可见节点为 {} 个", visible_nodes.len()));
        } else {
            if !remove_node_ids.is_empty() || !remove_item_set.is_empty() {
                let before = visible_nodes.len();
                visible_nodes.retain(|n| {
                    !remove_node_ids.contains(&n.id) && !remove_item_set.contains(&n.asset_id)
                });
                removed_count = before.saturating_sub(visible_nodes.len());
                if removed_count > 0 {
                    change_notes.push(format!("移除 {removed_count} 个可见节点"));
                }
            }

            let mut next_z = visible_nodes
                .iter()
                .map(|n| n.z_index)
                .max()
                .unwrap_or(-1)
                + 1;
            if let Some(add_nodes) = add_nodes_arr {
                for nv in add_nodes {
                    let idx = visible_nodes.len();
                    let (mut row, _) = parse_moodboard_node_obj(lib, &board_id, idx, nv)?;
                    if nv.get("z_index").is_none() && nv.get("zIndex").is_none() {
                        row.z_index = next_z;
                    }
                    next_z = next_z.max(row.z_index) + 1;
                    visible_nodes.push(row);
                    added_count += 1;
                }
            }
            for aid in &add_item_ids {
                let (_, rec) = check_visible_item(lib, aid)?;
                let idx = visible_nodes.len();
                let aspect = match (rec.width, rec.height) {
                    (Some(w), Some(h)) if w > 0.0 && h > 0.0 => (w / h).clamp(0.4, 2.5),
                    _ => 4.0 / 3.0,
                };
                visible_nodes.push(MoodboardNodeRow {
                    id: format!("{board_id}_n_{idx}_{:x}", now_ms() & 0xFFFF),
                    board_id: board_id.clone(),
                    asset_id: aid.clone(),
                    x: (idx % 4) as f64 * 320.0,
                    y: (idx / 4) as f64 * 320.0,
                    w: 280.0,
                    h: (280.0 / aspect).clamp(120.0, 420.0),
                    z_index: next_z,
                    note: String::new(),
                    rotation: 0.0,
                    locked: false,
                    kind: "asset".into(),
                    meta_json: None,
                });
                next_z += 1;
                added_count += 1;
            }
            if added_count > 0 {
                change_notes.push(format!("追加 {added_count} 个可见节点"));
            }
        }

        if args.contains_key("canvas_state") || args.contains_key("canvasState") {
            change_notes.push("更新画布视图状态".into());
        }
        if change_notes.is_empty() {
            return Err("moodboard_update 至少需要提供 name / add_item_ids / add_nodes / remove_node_ids / remove_item_ids / nodes / canvas_state 之一".into());
        }

        let vis_count = visible_nodes.len();
        let vis_item_ids: Vec<String> = visible_nodes
            .iter()
            .filter(|n| !n.asset_id.is_empty())
            .map(|n| n.asset_id.clone())
            .collect();

        let mut all_nodes = visible_nodes;
        all_nodes.extend(hidden_nodes);
        let board = MoodboardRow {
            id: board_id.clone(),
            name: new_name,
            canvas_state_json: new_canvas,
            updated_at_ms: now_ms(),
            nodes: all_nodes,
        };
        (
            board,
            vis_count,
            vis_item_ids,
            added_count,
            removed_count,
            change_notes,
        )
    };

    if dry {
        return Ok(json!({
            "action": "moodboard.update",
            "dry_run": true,
            "needs_write": true,
            "id": next_board.id,
            "name": next_board.name,
            "visibleNodeCount": visible_count,
            "addedCount": added_count,
            "removedCount": removed_count,
            "itemIds": visible_item_ids,
            "would_change": notes,
        }));
    }

    let lib = sess.lib_mut()?;
    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertMoodboard(next_board.clone()),
                &format!("MCP 更新情绪板「{}」", next_board.name),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "moodboard.update",
        "dry_run": false,
        "id": next_board.id,
        "name": next_board.name,
        "visibleNodeCount": visible_count,
        "addedCount": added_count,
        "removedCount": removed_count,
        "itemIds": visible_item_ids,
        "undoSupported": true,
    });
    sess.after_self_write(&out)?;
    Ok(out)
}

fn load_stack_raw_from_store(
    store: &trove_store::Store,
    stack_id: &str,
) -> Result<Option<StackRow>, String> {
    let conn = store.conn();
    let header: Option<(String, String, i64)> = conn
        .query_row(
            "SELECT name, lead_asset_id, created_at_ms FROM stacks WHERE id = ?1",
            rusqlite::params![stack_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(|e| format!("读取叠放组失败：{e}"))?;
    let Some((name, lead_asset_id, created_at_ms)) = header else {
        return Ok(None);
    };
    let mut member_ids = Vec::new();
    let mut stmt = conn
        .prepare_cached("SELECT asset_id FROM stack_members WHERE stack_id = ?1 ORDER BY position ASC")
        .map_err(|e| format!("读取叠放组成员失败：{e}"))?;
    let mut rows = stmt
        .query(rusqlite::params![stack_id])
        .map_err(|e| format!("读取叠放组成员失败：{e}"))?;
    while let Some(r) = rows.next().map_err(|e| format!("遍历叠放组成员失败：{e}"))? {
        if let Ok(aid) = r.get::<_, String>(0) {
            member_ids.push(aid);
        }
    }
    Ok(Some(StackRow {
        id: stack_id.to_string(),
        name,
        lead_asset_id,
        created_at_ms,
        member_ids,
    }))
}

pub(crate) fn run_stack_update(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let stack_id = arg_opt_str(args, &["id", "stack_id", "stackId"])
        .ok_or("stack_update：缺少叠放组 id / stack_id")?
        .to_string();
    let dry = arg_bool(args, &["dry_run"], true);

    let (next_stack, would_change) = {
        let lib = sess.lib_mut()?;
        if lib.mode == LibraryMode::EagleLegacy {
            return Err("stack_update 仅支持原生 .trovelib / 原位库".into());
        }
        let existing = {
            let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            load_stack_raw_from_store(&store, &stack_id)?
        }
        .ok_or_else(|| format!("叠放组不存在：{stack_id}"))?;

        let mut visible_members = Vec::new();
        let mut has_hidden_member = false;
        for mid in &existing.member_ids {
            let hidden = lib
                .id_to_idx
                .get(mid)
                .is_some_and(|&i| lib.is_rec_mcp_hidden(&lib.records[i]));
            if hidden {
                has_hidden_member = true;
            } else {
                visible_members.push(mid.clone());
            }
        }
        // Zero existence oracle when stack contains only hidden items.
        if visible_members.is_empty() {
            return Err(format!("叠放组不存在：{stack_id}"));
        }
        // Fail-closed privacy isolation: refuse mutating mixed stacks containing NO_MCP assets.
        if has_hidden_member {
            return Err(
                "MCP 安全隔离：该叠放组包含受隐私保护的资产，拒绝在 MCP 上下文修改".into(),
            );
        }

        let replace_ids = args
            .get("ids")
            .filter(|v| !v.is_null())
            .map(|v| dedup_str_list(parse_str_list_arg(Some(v)), false));
        let add_ids = dedup_str_list(merged_str_list_arg(args, "add_ids", "addIds"), false);
        let remove_ids =
            dedup_str_list(merged_str_list_arg(args, "remove_ids", "removeIds"), false);
        let want_name = arg_opt_str(args, &["name"]).map(str::to_string);
        let want_lead = arg_opt_str(args, &["lead_id", "leadId"]).map(str::to_string);

        if replace_ids.is_none()
            && add_ids.is_empty()
            && remove_ids.is_empty()
            && want_name.is_none()
            && want_lead.is_none()
        {
            return Err(
                "stack_update 至少需要提供 name / lead_id / ids / add_ids / remove_ids 之一"
                    .into(),
            );
        }

        for id in replace_ids
            .iter()
            .flatten()
            .chain(add_ids.iter())
            .chain(remove_ids.iter())
            .chain(want_lead.iter())
        {
            let _ = check_visible_item(lib, id)?;
        }

        let mut next_members = if let Some(rids) = replace_ids {
            rids
        } else {
            let rem_set: HashSet<&str> = remove_ids.iter().map(String::as_str).collect();
            let mut next: Vec<String> = existing
                .member_ids
                .iter()
                .filter(|m| !rem_set.contains(m.as_str()))
                .cloned()
                .collect();
            for aid in add_ids {
                if !next.contains(&aid) {
                    next.push(aid);
                }
            }
            next
        };
        next_members = dedup_str_list(next_members, false);
        if next_members.len() < 2 {
            return Err(format!(
                "stack_update：叠放组至少需要 2 个成员（更新后仅剩 {} 个；如需解散请调用 stack_dissolve）",
                next_members.len()
            ));
        }

        let next_lead = match want_lead {
            Some(lid) => {
                if !next_members.iter().any(|m| m == &lid) {
                    return Err(format!("lead_id 必须包含在更新后的成员列表中：{lid}"));
                }
                lid
            }
            None => {
                if next_members.iter().any(|m| m == &existing.lead_asset_id) {
                    existing.lead_asset_id.clone()
                } else {
                    next_members[0].clone()
                }
            }
        };
        let next_name = want_name.unwrap_or_else(|| existing.name.clone());

        let mut notes = Vec::new();
        if next_name != existing.name {
            notes.push(format!("重命名叠放组：「{}」→「{next_name}」", existing.name));
        }
        if next_lead != existing.lead_asset_id {
            notes.push(format!("切换封面主图：{} → {next_lead}", existing.lead_asset_id));
        }
        if next_members != existing.member_ids {
            notes.push(format!(
                "更新成员：{} 项 → {} 项",
                existing.member_ids.len(),
                next_members.len()
            ));
        }
        if notes.is_empty() {
            notes.push("叠放组无变化".into());
        }

        (
            StackRow {
                id: existing.id,
                name: next_name,
                lead_asset_id: next_lead,
                created_at_ms: existing.created_at_ms,
                member_ids: next_members,
            },
            notes,
        )
    };

    if dry {
        return Ok(json!({
            "action": "stack.update",
            "dry_run": true,
            "needs_write": true,
            "id": next_stack.id,
            "name": next_stack.name,
            "leadId": next_stack.lead_asset_id,
            "ids": next_stack.member_ids,
            "memberCount": next_stack.member_ids.len(),
            "would_change": would_change,
        }));
    }

    let lib = sess.lib_mut()?;
    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertStack(next_stack.clone()),
                &format!("MCP 更新叠放组「{}」", next_stack.name),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "stack.update",
        "dry_run": false,
        "id": next_stack.id,
        "name": next_stack.name,
        "leadId": next_stack.lead_asset_id,
        "ids": next_stack.member_ids,
        "memberCount": next_stack.member_ids.len(),
        "undoSupported": true,
    });
    sess.after_self_write(&out)?;
    Ok(out)
}

pub(crate) fn run_stack_dissolve(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let stack_id = arg_opt_str(args, &["id", "stack_id", "stackId"])
        .ok_or("stack_dissolve：缺少叠放组 id / stack_id")?
        .to_string();
    let dry = arg_bool(args, &["dry_run"], true);

    let (stack_name, member_ids) = {
        let lib = sess.lib_mut()?;
        if lib.mode == LibraryMode::EagleLegacy {
            return Err("stack_dissolve 仅支持原生 .trovelib / 原位库".into());
        }
        let existing = {
            let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            load_stack_raw_from_store(&store, &stack_id)?
        }
        .ok_or_else(|| format!("叠放组不存在：{stack_id}"))?;

        let mut visible_members = Vec::new();
        let mut has_hidden_member = false;
        for mid in &existing.member_ids {
            let hidden = lib
                .id_to_idx
                .get(mid)
                .is_some_and(|&i| lib.is_rec_mcp_hidden(&lib.records[i]));
            if hidden {
                has_hidden_member = true;
            } else {
                visible_members.push(mid.clone());
            }
        }
        if visible_members.is_empty() {
            return Err(format!("叠放组不存在：{stack_id}"));
        }
        if has_hidden_member {
            return Err(
                "MCP 安全隔离：该叠放组包含受隐私保护的资产，拒绝在 MCP 上下文解散".into(),
            );
        }
        (existing.name, visible_members)
    };

    if dry {
        return Ok(json!({
            "action": "stack.dissolve",
            "dry_run": true,
            "needs_write": true,
            "id": stack_id,
            "name": stack_name,
            "memberIds": member_ids,
            "would_change": [format!("解散叠放组「{stack_name}」（释放 {} 个成员，不动原文件）", member_ids.len())],
        }));
    }

    let lib = sess.lib_mut()?;
    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::DissolveStack {
                    stack_id: stack_id.clone(),
                },
                &format!("MCP 解散叠放组「{stack_name}」"),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "stack.dissolve",
        "dry_run": false,
        "dissolved": true,
        "id": stack_id,
        "name": stack_name,
        "ids": member_ids,
        "undoSupported": true,
    });
    sess.after_self_write(&out)?;
    Ok(out)
}

fn parse_incoming_bookmark(raw: &Value, seq: usize) -> Result<Value, String> {
    let obj = raw
        .as_object()
        .ok_or("video_bookmarks_mutate：书签元素必须是 JSON 对象")?;
    let ts = obj
        .get("timestampSeconds")
        .or_else(|| obj.get("ts"))
        .or_else(|| obj.get("time"))
        .and_then(|v| v.as_f64())
        .filter(|v| v.is_finite() && *v >= 0.0)
        .ok_or("书签缺少合法的非负时间戳 ts / timestampSeconds")?;
    let end_ts = match obj
        .get("endTimestampSeconds")
        .or_else(|| obj.get("endTs"))
        .or_else(|| obj.get("end_ts"))
        .filter(|v| !v.is_null())
    {
        None => None,
        Some(v) => {
            let et = v
                .as_f64()
                .filter(|x| x.is_finite() && *x > ts + 0.02)
                .ok_or("书签 endTs / endTimestampSeconds 必须大于起始时间戳 ts")?;
            Some(et)
        }
    };
    let id = arg_opt_str(obj, &["id"])
        .map(str::to_string)
        .unwrap_or_else(|| format!("{}_{seq}", gen_workflow_id("bm")));
    let label = obj
        .get("label")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let note = obj
        .get("note")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let color = obj
        .get("color")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("amber")
        .to_string();
    let mut norm = json!({
        "id": id,
        "ts": ts,
        "timestampSeconds": ts,
        "label": label,
        "note": note,
        "color": color,
    });
    if let Some(et) = end_ts {
        let m = norm.as_object_mut().unwrap();
        m.insert("endTs".into(), json!(et));
        m.insert("endTimestampSeconds".into(), json!(et));
    }
    Ok(norm)
}

pub(crate) fn run_video_bookmarks_mutate(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let iid = arg_opt_str(args, &["id", "asset_id", "assetId"])
        .ok_or("video_bookmarks_mutate：缺少条目 id / asset_id")?
        .to_string();
    let dry = arg_bool(args, &["dry_run"], true);

    let mode = match arg_opt_str(args, &["mode"]) {
        Some(m) => match m.to_ascii_lowercase().as_str() {
            "add" => "add",
            "remove" => "remove",
            "replace" => "replace",
            "clear" => "clear",
            other => {
                return Err(format!(
                    "video_bookmarks_mutate.mode 仅支持 add / remove / replace / clear（收到 {other:?}）"
                ));
            }
        },
        None => {
            if args.get("bookmark").is_some() {
                "add"
            } else if args.get("remove_ids").is_some() || args.get("removeIds").is_some() {
                "remove"
            } else if args.get("bookmarks").is_some() {
                "replace"
            } else {
                return Err(
                    "video_bookmarks_mutate 需要提供 mode 或 bookmark / bookmarks / remove_ids"
                        .into(),
                );
            }
        }
    };

    let (asset_id, asset_name, prev_count, next_bookmarks, summary_line) = {
        let lib = sess.lib_mut()?;
        if lib.mode == LibraryMode::EagleLegacy {
            return Err("video_bookmarks_mutate 仅支持原生 .trovelib / 原位库".into());
        }
        let (_, rec) = check_visible_item(lib, &iid)?;
        let existing_raw = {
            let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            store
                .load_video_bookmarks_for_asset(&rec.id)
                .map_err(|e| e.to_string())?
        };
        let mut current = normalize_video_bookmark_entries(existing_raw);
        let prev_count = current.len();

        let next = match mode {
            "clear" => Vec::new(),
            "replace" => {
                let raw_arr = args
                    .get("bookmarks")
                    .and_then(|v| v.as_array())
                    .ok_or("mode=replace 需要提供 bookmarks 数组")?;
                let mut parsed = Vec::with_capacity(raw_arr.len());
                for (i, item) in raw_arr.iter().enumerate() {
                    parsed.push(parse_incoming_bookmark(item, i)?);
                }
                normalize_video_bookmark_entries(Some(Value::Array(parsed)))
            }
            "add" => {
                let mut incoming = Vec::new();
                if let Some(one) = args.get("bookmark").filter(|v| !v.is_null()) {
                    incoming.push(parse_incoming_bookmark(one, 0)?);
                }
                if let Some(arr) = args.get("bookmarks").and_then(|v| v.as_array()) {
                    for (i, item) in arr.iter().enumerate() {
                        incoming.push(parse_incoming_bookmark(item, i + 1)?);
                    }
                }
                if incoming.is_empty() {
                    return Err("mode=add 需要提供 bookmark 或 bookmarks".into());
                }
                for item in incoming {
                    let item_id = item.get("id").and_then(|v| v.as_str()).unwrap_or("");
                    current.retain(|e| e.get("id").and_then(|v| v.as_str()) != Some(item_id));
                    current.push(item);
                }
                normalize_video_bookmark_entries(Some(Value::Array(current)))
            }
            "remove" => {
                let rem: HashSet<String> = merged_str_list_arg(args, "remove_ids", "removeIds")
                    .into_iter()
                    .collect();
                if rem.is_empty() {
                    return Err("mode=remove 需要提供非空的 remove_ids".into());
                }
                current.retain(|e| {
                    e.get("id")
                        .and_then(|v| v.as_str())
                        .is_none_or(|bid| !rem.contains(bid))
                });
                current
            }
            _ => unreachable!(),
        };

        let line = format!(
            "条目 {}「{}」视频书签（{mode}）：{} 条 → {} 条",
            rec.id,
            rec.name,
            prev_count,
            next.len()
        );
        (rec.id.clone(), rec.name.clone(), prev_count, next, line)
    };

    if dry {
        return Ok(json!({
            "action": "video_bookmarks.mutate",
            "dry_run": true,
            "needs_write": true,
            "id": asset_id,
            "name": asset_name,
            "mode": mode,
            "previousCount": prev_count,
            "nextCount": next_bookmarks.len(),
            "bookmarks": next_bookmarks,
            "would_change": [summary_line],
        }));
    }

    let lib = sess.lib_mut()?;
    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let payload = json!({
            "assetId": asset_id,
            "bookmarks": next_bookmarks,
            "label": "MCP 更新视频书签",
        });
        let payload_str = serde_json::to_string(&payload).map_err(|e| e.to_string())?;
        store
            .workflow_mutate_json("video_bookmarks.set", &payload_str)
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "video_bookmarks.mutate",
        "dry_run": false,
        "id": asset_id,
        "name": asset_name,
        "mode": mode,
        "previousCount": prev_count,
        "count": next_bookmarks.len(),
        "bookmarks": next_bookmarks,
    });
    sess.after_self_write(&out)?;
    Ok(out)
}

// ============================================================================
// MCP 2.5 Controlled Host Delivery & Ingest: `export_to_root`,
// `import_from_root`, and `collect_url` (Scheme A: Zero `ureq`)
// ============================================================================

pub(crate) fn tool_export_to_root(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let dry = arg_bool(args, &["dry_run"], true);
    let ids = dedup_str_list(parse_str_list_arg(args.get("ids")), false);
    if ids.is_empty() {
        return Err("export_to_root：ids 不能为空".into());
    }

    let out_dir_opt = arg_opt_str(args, &["out_dir", "outDir"]);
    let root_opt = arg_opt_str(args, &["root"]);
    let sub_dir_opt = arg_opt_str(args, &["sub_dir", "subDir"]);
    let format_raw = arg_opt_str(args, &["format"]).unwrap_or("original");
    let format = normalize_format(format_raw).map_err(|e| e.to_string())?;
    let max_size_raw = args
        .get("max_size")
        .or_else(|| args.get("maxSize"))
        .and_then(|v| v.as_i64());
    let quality_raw = args.get("quality").and_then(|v| v.as_i64());
    let preserve_folders = arg_bool(args, &["preserve_folders", "preserveFolders"], false);
    let strip_metadata = arg_bool(args, &["strip_metadata", "stripMetadata"], false);
    let color_profile_raw = arg_opt_str(args, &["color_profile", "colorProfile"]).unwrap_or("preserve");
    let color_profile = normalize_color_profile(color_profile_raw).map_err(|e| e.to_string())?;
    let filename_template = arg_opt_str(args, &["filename_template", "filenameTemplate"])
        .map(str::to_string);

    let allowed_roots = sess.effective_allowed_roots();
    let state_dir = sess.effective_state_dir();
    let lib_path = sess.path.clone();

    let (resolved_out_dir, matched_root) = resolve_export_dir_in_roots(
        out_dir_opt,
        root_opt,
        sub_dir_opt,
        &allowed_roots,
        &lib_path,
        &state_dir,
    )?;

    // Validate EVERY item ID against NO_MCP zero-oracle barrier & executable blacklist BEFORE any I/O.
    let (dataless_items, dataless_bytes, preview_lines, will_create_dir) = {
        let lib = sess.lib_mut()?;
        for iid in &ids {
            let (_, rec) = check_visible_item(lib, iid)?;
            if format == "original" && is_blocked_executable_ext(&rec.ext_lower) {
                return Err(format!(
                    "安全拒绝：禁止通过 export_to_root 导出可执行/安装包文件（{}: .{}）",
                    rec.id,
                    rec.ext_lower.as_str()
                ));
            }
        }
        let (dl_items, dl_bytes) = preflight_export_dataless(lib, &ids, true);
        let will_create = !resolved_out_dir.exists();
        // Use existing dir (or matched_root if out_dir doesn't exist yet on dry_run) to run preview.
        let preview_base = if resolved_out_dir.is_dir() {
            resolved_out_dir.as_path()
        } else {
            matched_root.as_path()
        };
        let preview_opts = validate_options_v2(
            &lib.path,
            &preview_base.to_string_lossy(),
            ids.clone(),
            &format,
            max_size_raw,
            quality_raw,
            preserve_folders,
            false,
            strip_metadata,
            Some(&color_profile),
            true,
            filename_template.clone(),
        )
        .map_err(|e| e.to_string())?;
        let mut lines = preview_export_transform(&lib.path, Some(lib), &preview_opts, true)
            .map_err(|e| e.to_string())?;
        if will_create {
            lines.insert(
                0,
                format!("将创建白名单内目标子目录：{}", resolved_out_dir.display()),
            );
        }
        (dl_items, dl_bytes, lines, will_create)
    };

    if dry {
        return Ok(json!({
            "action": "export_to_root",
            "dry_run": true,
            "needs_write": true,
            "outDir": resolved_out_dir.to_string_lossy(),
            "matchedRoot": matched_root.to_string_lossy(),
            "willCreateDir": will_create_dir,
            "format": format,
            "itemCount": ids.len(),
            "datalessCount": dataless_items.len(),
            "datalessBytes": dataless_bytes,
            "datalessItems": dataless_items,
            "would_change": preview_lines,
        }));
    }

    // Create target directory inside allowed root if needed, then re-verify containment (anti-TOCTOU).
    if !resolved_out_dir.exists() {
        fs::create_dir_all(&resolved_out_dir)
            .map_err(|e| format!("无法创建目标导出目录 `{}`：{e}", resolved_out_dir.display()))?;
    }
    let (final_out_dir, final_root) =
        validate_path_in_roots(&resolved_out_dir, &allowed_roots, &lib_path, &state_dir)?;

    let lib = sess.lib_mut()?;
    let opts = validate_options_v2(
        &lib.path,
        &final_out_dir.to_string_lossy(),
        ids,
        &format,
        max_size_raw,
        quality_raw,
        preserve_folders,
        true,
        strip_metadata,
        Some(&color_profile),
        true,
        filename_template,
    )
    .map_err(|e| e.to_string())?;

    let mut res = execute_export_transform(&lib.path, Some(lib), &opts, true)
        .map_err(|e| e.to_string())?;
    if let Some(obj) = res.as_object_mut() {
        obj.insert("action".into(), json!("export_to_root"));
        obj.insert("dry_run".into(), json!(false));
        obj.insert("outDir".into(), json!(final_out_dir.to_string_lossy()));
        obj.insert("matchedRoot".into(), json!(final_root.to_string_lossy()));
    }
    Ok(res)
}

const MAX_IMPORT_FROM_ROOT_FILES: usize = 200;
const MAX_IMPORT_DIR_DEPTH: usize = 16;

fn collect_dir_files_checked(
    dir: &Path,
    recursive: bool,
    depth: usize,
    allowed_roots: &[PathBuf],
    lib_path: &Path,
    state_dir: &Path,
    accepted: &mut Vec<String>,
    rejected: &mut Vec<Value>,
) {
    if depth > MAX_IMPORT_DIR_DEPTH || accepted.len() >= MAX_IMPORT_FROM_ROOT_FILES {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
    entries.sort();
    for entry_path in entries {
        if accepted.len() >= MAX_IMPORT_FROM_ROOT_FILES {
            break;
        }
        let fname = entry_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        if fname.is_empty() || is_junk_name(fname) {
            continue;
        }
        let Ok(sym_md) = fs::symlink_metadata(&entry_path) else {
            continue;
        };
        if sym_md.file_type().is_symlink() {
            // Check whether symlink target escapes allowed roots before following.
            if let Err(reason) =
                validate_path_in_roots(&entry_path, allowed_roots, lib_path, state_dir)
            {
                rejected.push(json!({
                    "path": entry_path.to_string_lossy(),
                    "reason": reason,
                }));
                continue;
            }
        }
        if entry_path.is_dir() {
            if recursive {
                if validate_path_in_roots(&entry_path, allowed_roots, lib_path, state_dir).is_ok() {
                    collect_dir_files_checked(
                        &entry_path,
                        true,
                        depth + 1,
                        allowed_roots,
                        lib_path,
                        state_dir,
                        accepted,
                        rejected,
                    );
                }
            }
            continue;
        }
        match validate_import_file_in_roots(&entry_path, allowed_roots, lib_path, state_dir) {
            Ok(valid) => accepted.push(valid.to_string_lossy().into_owned()),
            Err(reason) => rejected.push(json!({
                "path": entry_path.to_string_lossy(),
                "reason": reason,
            })),
        }
    }
}

pub(crate) fn tool_import_from_root(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let dry = arg_bool(args, &["dry_run"], true);
    let recursive = arg_bool(args, &["recursive"], false);
    let folder_id = arg_opt_str(args, &["folder_id", "folderId"]).map(str::to_string);
    let tags = dedup_str_list(parse_str_list_arg(args.get("tags")), true);

    let mut raw_paths = Vec::new();
    if let Some(single) = arg_opt_str(args, &["path"]) {
        raw_paths.push(single.to_string());
    }
    raw_paths.extend(parse_str_list_arg(args.get("paths")));
    let raw_paths = dedup_str_list(raw_paths, false);
    if raw_paths.is_empty() {
        return Err("import_from_root：需要提供 path 或 paths".into());
    }

    let allowed_roots = sess.effective_allowed_roots();
    let state_dir = sess.effective_state_dir();
    let lib_path = sess.path.clone();

    // Validate folder_id against NO_MCP zero-oracle visibility BEFORE touching filesystem.
    {
        let lib = sess.lib_mut()?;
        if let Some(ref fid) = folder_id {
            if !lib.folder_nodes.contains_key(fid) || !lib.is_folder_mcp_visible(fid) {
                return Err(format!("文件夹不存在：{fid}"));
            }
        }
    }

    let mut accepted: Vec<String> = Vec::new();
    let mut rejected: Vec<Value> = Vec::new();

    for raw in &raw_paths {
        let p = Path::new(raw);
        // Fail-closed immediately on any explicitly requested path outside roots / symlink escape / forbidden dir.
        let (resolved, _) = validate_path_in_roots(p, &allowed_roots, &lib_path, &state_dir)?;
        if resolved.is_dir() {
            collect_dir_files_checked(
                &resolved,
                recursive,
                0,
                &allowed_roots,
                &lib_path,
                &state_dir,
                &mut accepted,
                &mut rejected,
            );
        } else {
            // Explicit file path: fail-closed immediately on cloud-evicted or executable files.
            let valid = validate_import_file_in_roots(p, &allowed_roots, &lib_path, &state_dir)?;
            if accepted.len() < MAX_IMPORT_FROM_ROOT_FILES {
                accepted.push(valid.to_string_lossy().into_owned());
            }
        }
    }
    accepted = dedup_str_list(accepted, false);

    if dry {
        let mut would_change: Vec<String> = accepted
            .iter()
            .take(50)
            .map(|p| format!("导入白名单文件：{p}"))
            .collect();
        if accepted.len() > 50 {
            would_change.push(format!("…（其余 {} 个文件）", accepted.len() - 50));
        }
        return Ok(json!({
            "action": "import_from_root",
            "dry_run": true,
            "needs_write": true,
            "acceptedCount": accepted.len(),
            "rejectedCount": rejected.len(),
            "accepted": accepted,
            "rejected": rejected,
            "folderId": folder_id,
            "tags": tags,
            "would_change": would_change,
        }));
    }

    if accepted.is_empty() {
        return Ok(json!({
            "action": "import_from_root",
            "dry_run": false,
            "imported": 0,
            "ids": [],
            "rejectedCount": rejected.len(),
            "rejected": rejected,
            "notes": ["没有通过安全校验的可导入文件"],
        }));
    }

    let tags_opt = (!tags.is_empty()).then_some(tags.as_slice());
    let mut res = import_files_with_lib(
        &lib_path,
        sess.lib.as_deref(),
        &accepted,
        folder_id.as_deref(),
        tags_opt,
        None,
        false,
        false, // NEVER delete/move user host files during MCP import
        false,
        None,
    )
    .map_err(|e| e.to_string())?;
    if let Some(obj) = res.as_object_mut() {
        obj.insert("action".into(), json!("import_from_root"));
        obj.insert("dry_run".into(), json!(false));
        obj.insert("rejectedCount".into(), json!(rejected.len()));
        obj.insert("rejected".into(), Value::Array(rejected));
    }
    sess.after_self_write(&res)?;
    Ok(res)
}

pub(crate) fn tool_collect_url(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let dry = arg_bool(args, &["dry_run"], true);
    let folder_id = arg_opt_str(args, &["folder_id", "folderId"]).map(str::to_string);
    let top_tags = dedup_str_list(parse_str_list_arg(args.get("tags")), true);

    let mut collect_items: Vec<Value> = Vec::new();
    if let Some(one_url) = arg_opt_str(args, &["url"]) {
        let mut item = Map::new();
        item.insert("url".into(), json!(one_url));
        if let Some(t) = arg_opt_str(args, &["title"]) {
            item.insert("title".into(), json!(t));
        }
        if let Some(pu) = arg_opt_str(args, &["page_url", "pageUrl"]) {
            item.insert("pageUrl".into(), json!(pu));
        }
        if let Some(rf) = arg_opt_str(args, &["referer"]) {
            item.insert("referer".into(), json!(rf));
        }
        if let Some(ann) = arg_opt_str(args, &["annotation", "note"]) {
            item.insert("annotation".into(), json!(ann));
        }
        collect_items.push(Value::Object(item));
    }
    for u in parse_str_list_arg(args.get("urls")) {
        collect_items.push(json!({"url": u}));
    }
    if let Some(arr) = args.get("items").and_then(|v| v.as_array()) {
        for entry in arr {
            if let Some(s) = entry.as_str() {
                collect_items.push(json!({"url": s}));
            } else if let Some(obj) = entry.as_object() {
                collect_items.push(Value::Object(obj.clone()));
            } else {
                return Err("collect_url.items 元素必须是 URL 字符串或对象".into());
            }
        }
    }

    if collect_items.is_empty() {
        return Err("collect_url：需要提供 url、urls 或 items".into());
    }
    if collect_items.len() > 50 {
        return Err("collect_url：单次最多采集 50 个 URL".into());
    }

    // 1. Guard folder_id against NO_MCP privacy boundary (zero existence oracle).
    {
        let lib = sess.lib_mut()?;
        if let Some(ref fid) = folder_id {
            if !lib.folder_nodes.contains_key(fid) || !lib.is_folder_mcp_visible(fid) {
                return Err(format!("文件夹不存在：{fid}"));
            }
        }
    }

    // 2. Validate every URL (strict http(s) + SSRF public IP + 184-ext & executable blacklist).
    let mut normalized_items: Vec<Value> = Vec::with_capacity(collect_items.len());
    let mut preview_lines: Vec<String> = Vec::with_capacity(collect_items.len());
    for entry in &collect_items {
        let raw_url = entry
            .get("url")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or("collect_url 项缺少 url 字段")?;
        let valid_url = validate_collect_url(raw_url, !dry)?;

        // Also validate optional `pageUrl` / `referer` schemes so non-http(s) URIs never pass through.
        let mut out_item = Map::new();
        out_item.insert("url".into(), json!(valid_url));
        if let Some(t) = entry
            .get("title")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            out_item.insert("title".into(), json!(t));
        }
        if let Some(pu) = entry
            .get("pageUrl")
            .or_else(|| entry.get("page_url"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let _ = parse_http_url_parts(pu)?;
            out_item.insert("pageUrl".into(), json!(pu));
        }
        if let Some(rf) = entry
            .get("referer")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let _ = parse_http_url_parts(rf)?;
            out_item.insert("referer".into(), json!(rf));
        }
        if let Some(ann) = entry
            .get("annotation")
            .or_else(|| entry.get("note"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            out_item.insert("annotation".into(), json!(ann));
        }
        let item_tags = dedup_str_list(parse_str_list_arg(entry.get("tags")), true);
        if !item_tags.is_empty() {
            out_item.insert("tags".into(), json!(item_tags));
        }
        preview_lines.push(format!("采集远程 URL：{valid_url}"));
        normalized_items.push(Value::Object(out_item));
    }

    if dry {
        return Ok(json!({
            "action": "collect_url",
            "dry_run": true,
            "needs_write": true,
            "itemCount": normalized_items.len(),
            "folderId": folder_id,
            "tags": top_tags,
            "items": normalized_items,
            "would_change": preview_lines,
        }));
    }

    // 3. Resolve live loopback `TroveNative.app` bridge (Scheme A: zero `ureq`, reuses `trove-ingest`
    //    14-site enlargement rules + 184-ext SSoT + IP-pinned fetcher inside TroveNative.app).
    let state_dir = sess.effective_state_dir();
    let bridge_target: Option<(String, u16, Option<String>)> = if let Some(ref url) = sess.gui_url
    {
        let (h, p) = parse_loopback_gui_url(url)?;
        Some((h, p, sess.gui_token.clone()))
    } else if let Some(disc) = read_discovery(&state_dir) {
        if let Some(ref gui_lib) = disc.library_path {
            if !gui_lib.trim().is_empty() && !same_path(Path::new(gui_lib), &sess.path) {
                return Ok(json!({
                    "ok": false,
                    "action": "collect_url",
                    "dry_run": false,
                    "code": "library_mismatch",
                    "message": format!(
                        "运行中的 TroveNative.app 当前打开的资源库（{gui_lib}）与本 MCP 会话（{}）不一致，已阻止跨库采集。",
                        sess.path.display()
                    ),
                    "hint": "请先调用 switch_library(running=true) 同步到运行中的资源库，或在 TroveNative.app 切换到同一库。",
                }));
            }
        }
        let eff_token = sess.gui_token.clone().or(disc.token);
        Some((disc.host, disc.port, eff_token))
    } else {
        None
    };

    let Some((host, port, token)) = bridge_target else {
        return Ok(json!({
            "ok": false,
            "action": "collect_url",
            "dry_run": false,
            "code": "gui_not_running",
            "message": "collect_url 需要运行中的 TroveNative.app 本机采集引擎（未找到 STATE_DIR/ingest-runtime.json）。",
            "hint": "请启动 TroveNative.app 并打开同一资源库后重试；或将文件下载至 MCP roots 允许目录后调用 import_from_root。",
        }));
    };

    let mut req_body = json!({
        "items": normalized_items,
        "tags": top_tags,
    });
    if let Some(ref fid) = folder_id {
        req_body
            .as_object_mut()
            .unwrap()
            .insert("folderId".into(), json!(fid));
    }

    match call_loopback_collect(&host, port, token.as_deref(), &req_body) {
        CollectBridgeOutcome::Ok(data) => {
            sess.after_self_write(&data)?;
            let mut out = data.as_object().cloned().unwrap_or_default();
            out.insert("ok".into(), json!(true));
            out.insert("action".into(), json!("collect_url"));
            out.insert("dry_run".into(), json!(false));
            out.insert("bridge".into(), json!("trove_native_loopback"));
            Ok(Value::Object(out))
        }
        CollectBridgeOutcome::Unavailable {
            code,
            message,
            hint,
        } => Ok(json!({
            "ok": false,
            "action": "collect_url",
            "dry_run": false,
            "code": code,
            "message": message,
            "hint": hint,
        })),
    }
}
