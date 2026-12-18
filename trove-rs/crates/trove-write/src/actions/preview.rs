//! Dry-run previewer (`preview_action` & `preview_rename_batch`) for all domain actions.

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use trove_conditions::{count_rules, describe_conditions, validate_conditions};
use trove_core::library::{load_item_raw, resolve_child};
use trove_core::platform::same_path;
use trove_core::{valid_id, Library, QueryParams};

use crate::actions::catalog::{jdir_opt, str_list_opt, ActionDef};
use crate::atomic::{jload, WResult, WriteError};
use crate::files::{list_trash, merge_plan_ex, plan_rename};
use crate::folder::{folder_scope_ids, FOLDER_ORDER_BY};
use crate::journal::latest_journal;
use crate::smartfolder::validate_conditions_or_err;

fn find_folder_name(lib: &Path, loaded_lib: Option<&Library>, fid: &str) -> Option<String> {
    if let Some(l) = loaded_lib {
        return l
            .folder_nodes
            .get(fid)
            .and_then(|n| n.get("name"))
            .and_then(|v| v.as_str())
            .map(str::to_string);
    }
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        let meta = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
            s.load_meta_snapshot().map_err(crate::store_ops::map_store_err)
        })
        .ok()?;
        return meta
            .folders
            .into_iter()
            .find(|f| f.id == fid)
            .map(|f| f.name);
    }
    let meta = jload(&lib.join("metadata.json")).ok()?;
    fn walk<'a>(nodes: &'a [Value], fid: &str) -> Option<&'a Value> {
        for n in nodes {
            if n.get("id").and_then(|v| v.as_str()) == Some(fid) {
                return Some(n);
            }
            if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
                if let Some(f) = walk(ch, fid) {
                    return Some(f);
                }
            }
        }
        None
    }
    let folders = meta.get("folders")?.as_array()?;
    walk(folders, fid)?
        .get("name")
        .and_then(|v| v.as_str())
        .map(str::to_string)
}

fn is_fs_folder(lib: &Path, loaded_lib: Option<&Library>, fid: &str) -> bool {
    if let Some(l) = loaded_lib {
        return l
            .flat_folders
            .iter()
            .find(|f| f.id == fid)
            .is_some_and(|f| f.source == "fs");
    }
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        return crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
            let meta = s.load_meta_snapshot().map_err(crate::store_ops::map_store_err)?;
            Ok(meta
                .folders
                .iter()
                .find(|f| f.id == fid)
                .is_some_and(|f| f.source == "fs"))
        })
        .unwrap_or(false);
    }
    false
}

fn folder_scope_ids_with_lib(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    recursive: bool,
) -> WResult<Vec<String>> {
    if let Some(l) = loaded_lib {
        if !l.folder_nodes.contains_key(fid) {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        }
        if !recursive {
            return Ok(vec![fid.to_string()]);
        }
        let mut out: Vec<String> = l.descendants(fid).into_iter().collect();
        out.sort();
        return Ok(out);
    }
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        let meta = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
            s.load_meta_snapshot().map_err(crate::store_ops::map_store_err)
        })?;
        if !meta.folders.iter().any(|f| f.id == fid) {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        }
        if !recursive {
            return Ok(vec![fid.to_string()]);
        }
        let mut out = vec![fid.to_string()];
        let mut stack = vec![fid.to_string()];
        while let Some(cur) = stack.pop() {
            for f in &meta.folders {
                if f.parent_id.as_deref() == Some(cur.as_str()) && !out.contains(&f.id) {
                    out.push(f.id.clone());
                    stack.push(f.id.clone());
                }
            }
        }
        out.sort();
        return Ok(out);
    }
    folder_scope_ids(lib, fid, recursive)
}

fn smartfolder_exists(lib: &Path, loaded_lib: Option<&Library>, sfid: &str) -> WResult<bool> {
    if let Some(l) = loaded_lib {
        return Ok(l
            .smart_folders
            .iter()
            .any(|s| s.get("id").and_then(|v| v.as_str()) == Some(sfid)));
    }
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        let meta = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
            s.load_meta_snapshot().map_err(crate::store_ops::map_store_err)
        })?;
        return Ok(meta.smart_folders.iter().any(|s| s.id == sfid));
    }
    let meta = jload(&lib.join("metadata.json"))?;
    Ok(meta
        .get("smartFolders")
        .and_then(|v| v.as_array())
        .and_then(|a| a.iter().find(|s| s.get("id").and_then(|v| v.as_str()) == Some(sfid)))
        .is_some())
}

fn taggroup_exists(lib: &Path, loaded_lib: Option<&Library>, gid: &str) -> WResult<bool> {
    if let Some(l) = loaded_lib {
        return Ok(l
            .tag_groups
            .iter()
            .any(|g| g.get("id").and_then(|v| v.as_str()) == Some(gid)));
    }
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        let meta = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
            s.load_meta_snapshot().map_err(crate::store_ops::map_store_err)
        })?;
        return Ok(meta.tag_groups.iter().any(|g| g.id == gid));
    }
    let meta = jload(&lib.join("metadata.json"))?;
    Ok(meta
        .get("tagsGroups")
        .and_then(|v| v.as_array())
        .and_then(|a| a.iter().find(|g| g.get("id").and_then(|v| v.as_str()) == Some(gid)))
        .is_some())
}

pub(crate) fn collect_merge_sources(kw: &Map<String, Value>) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    if let Some(src) = kw.get("src").and_then(|v| v.as_str()).map(str::trim) {
        if !src.is_empty() && seen.insert(src.to_lowercase()) {
            out.push(src.to_string());
        }
    }
    if let Some(arr) = str_list_opt(kw, "sources") {
        for raw in arr {
            let s = raw.trim();
            if !s.is_empty() && seen.insert(s.to_lowercase()) {
                out.push(s.to_string());
            }
        }
    }
    out
}

pub(crate) fn collect_taggroup_patch(kw: &Map<String, Value>) -> Map<String, Value> {
    let mut out = kw
        .get("patch")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    for k in ["name", "tags", "color", "description"] {
        if let Some(v) = kw.get(k).filter(|v| !v.is_null()) {
            out.insert(k.to_string(), v.clone());
        }
    }
    out
}

pub(crate) fn collect_rename_pairs(kw: &Map<String, Value>) -> Vec<(String, String)> {
    kw.get("pairs")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|row| {
                    if let Some(arr) = row.as_array() {
                        Some((
                            arr.first()?.as_str()?.to_string(),
                            arr.get(1)?.as_str()?.to_string(),
                        ))
                    } else if let Some(obj) = row.as_object() {
                        let id = obj
                            .get("id")
                            .or_else(|| obj.get("iid"))
                            .and_then(|v| v.as_str())?;
                        let nn = obj
                            .get("new")
                            .or_else(|| obj.get("new_name"))
                            .or_else(|| obj.get("newName"))
                            .and_then(|v| v.as_str())?;
                        Some((id.to_string(), nn.to_string()))
                    } else {
                        None
                    }
                })
                .collect()
        })
        .unwrap_or_default()
}

pub(crate) fn collect_item_update_spec(kw: &Map<String, Value>) -> Map<String, Value> {
    let mut out = kw
        .get("patch")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    for k in [
        "name",
        "star",
        "triage",
        "annotation",
        "url",
        "tags",
        "tags_add",
        "tags_remove",
        "folders",
        "folders_add",
        "folders_remove",
        "is_deleted",
    ] {
        if let Some(v) = kw.get(k).filter(|v| !v.is_null()) {
            out.insert(k.to_string(), v.clone());
        }
    }
    out
}

fn sanitize_rename_token(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.trim().chars() {
        if matches!(ch, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') || ch.is_control() {
            out.push('_');
        } else {
            out.push(ch);
        }
    }
    out.trim_matches('_').to_string()
}

fn format_date_yyyymmdd(ms: i64) -> String {
    if ms <= 0 {
        return "00000000".into();
    }
    use chrono::{DateTime, Local};
    DateTime::from_timestamp_millis(ms)
        .map(|dt| dt.with_timezone(&Local).format("%Y%m%d").to_string())
        .unwrap_or_else(|| "00000000".into())
}

fn apply_case_transform(s: &str, mode: &str) -> String {
    match mode.trim().to_ascii_lowercase().as_str() {
        "lower" | "lowercase" => s.to_lowercase(),
        "upper" | "uppercase" => s.to_uppercase(),
        "title" | "titlecase" => {
            let mut out = String::with_capacity(s.len());
            let mut cap_next = true;
            for ch in s.chars() {
                if !ch.is_alphanumeric() {
                    out.push(ch);
                    cap_next = true;
                } else if cap_next {
                    for u in ch.to_uppercase() {
                        out.push(u);
                    }
                    cap_next = false;
                } else {
                    for l in ch.to_lowercase() {
                        out.push(l);
                    }
                }
            }
            out
        }
        _ => s.to_string(),
    }
}

/// Resolve `rename.batch` pairs from either explicit `pairs` OR `template` + `ids` (supporting
/// `{name}`, `{date}`, `{camera}`, `{w}`, `{h}`, `{folder}`, `{seq}`, `{ext}` + `case`).
pub(crate) fn resolve_rename_batch_pairs(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Vec<(String, String)>> {
    let explicit = collect_rename_pairs(kw);
    if !explicit.is_empty() {
        return Ok(explicit);
    }
    let Some(tmpl) = kw
        .get("template")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return Ok(Vec::new());
    };
    let ids = str_list_opt(kw, "ids").unwrap_or_default();
    if ids.is_empty() {
        return Err(WriteError::BadRequest(
            "rename.batch：使用 template 时必须提供 ids".into(),
        ));
    }
    let bases = str_list_opt(kw, "base_names");
    if bases.as_ref().is_some_and(|names| names.len() != ids.len()) {
        return Err(WriteError::BadRequest("rename.batch：base_names 和 ids 的长度必须一致".into()));
    }
    let prefix = kw.get("prefix").and_then(Value::as_str).unwrap_or("");
    let suffix = kw.get("suffix").and_then(Value::as_str).unwrap_or("");
    let case_mode = kw.get("case").and_then(|v| v.as_str()).unwrap_or("preserve");
    let seq_start = kw.get("seq_start").and_then(|v| v.as_i64()).unwrap_or(1).max(0) as usize;
    let seq_pad = kw.get("seq_pad").and_then(|v| v.as_i64()).unwrap_or(3).clamp(1, 8) as usize;

    let owned_lib;
    let library = match loaded_lib {
        Some(l) => l,
        None => {
            owned_lib = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
            &owned_lib
        }
    };

    let mut pairs = Vec::with_capacity(ids.len());
    for (i, iid) in ids.into_iter().enumerate() {
        // The storage preview reports unknown ids in place, preserving sequence positions.
        let Some(&idx) = library.id_to_idx.get(&iid) else {
            pairs.push((iid.clone(), iid));
            continue;
        };
        let rec = &library.records[idx];
        let seq = format!("{:0width$}", seq_start.saturating_add(i), width = seq_pad);
        let base = bases.as_ref().map_or(&rec.name, |names| &names[i]);
        // Only interpret tokens from the user's template, never from an inserted
        // filename, camera model or folder name.
        let expand = |text: &str, name: &str| {
            let mut out = String::with_capacity(text.len() + name.len());
            for part in text.split_inclusive('}') {
                let Some((head, token)) = part.strip_suffix('}').and_then(|s| s.rsplit_once('{')) else {
                    out.push_str(part);
                    continue;
                };
                out.push_str(head);
                match token {
                    "name" => out.push_str(name),
                    "n" | "seq" => out.push_str(&seq),
                    "ext" => out.push_str(&rec.ext),
                    "w" => out.push_str(&(rec.width.unwrap_or_default().round() as u32).to_string()),
                    "h" => out.push_str(&(rec.height.unwrap_or_default().round() as u32).to_string()),
                    "date" => {
                        let ts = rec.exif.as_ref().and_then(|e| e.taken_at_ms).or(rec.btime).unwrap_or(rec.mtime);
                        out.push_str(&format_date_yyyymmdd(ts));
                    }
                    "camera" | "folder" => {
                        let (value, default) = if token == "camera" {
                            (rec.exif.as_ref().and_then(|e| e.camera.as_deref()), "unknown")
                        } else {
                            (rec.folders.first()
                                .and_then(|id| library.folder_nodes.get(id))
                                .and_then(|node| node.get("name"))
                                .and_then(Value::as_str), "root")
                        };
                        let cleaned = sanitize_rename_token(value.unwrap_or(""));
                        out.push_str(if cleaned.is_empty() { default } else { &cleaned });
                    }
                    _ => {
                        out.push_str(&part[head.len()..]);
                    }
                }
            }
            out
        };
        let name = if prefix.is_empty() && suffix.is_empty() {
            std::borrow::Cow::Borrowed(base)
        } else {
            std::borrow::Cow::Owned(format!("{}{}{}", expand(prefix, base), base, expand(suffix, base)))
        };
        let rendered = expand(tmpl, &name);
        pairs.push((iid, apply_case_transform(rendered.trim(), case_mode)));
    }
    Ok(pairs)
}

/// Compute per-item `rename.batch` dry-run preview across `.trovelib`, `InPlace`, and `EagleLegacy`.
pub(crate) fn preview_rename_batch(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<(Vec<String>, Value)> {
    let pairs = resolve_rename_batch_pairs(lib, loaded_lib, kw)?;
    let rename_disk = kw
        .get("rename_disk")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        return crate::store_ops::preview_rename_batch_store(lib, loaded_lib, &pairs, rename_disk);
    }

    let mut items_out: Vec<Value> = Vec::with_capacity(pairs.len());
    let mut failed: Vec<Value> = Vec::new();
    let mut lines: Vec<String> = Vec::new();
    let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
    let mut valid_cnt = 0usize;

    for (iid, raw_nn) in &pairs {
        let raw_opt = if valid_id(iid) {
            load_item_raw(lib, iid)
        } else {
            None
        };
        let old = raw_opt
            .as_ref()
            .and_then(|r| r.get("name"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let ext = raw_opt
            .as_ref()
            .and_then(|r| r.get("ext"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_lowercase();

        if !seen_iids.insert(iid.clone()) {
            let reason = "重复的条目 id".to_string();
            failed.push(json!({"id": iid, "reason": reason}));
            items_out.push(json!({
                "id": iid,
                "old": old,
                "new": raw_nn,
                "ext": ext,
                "ok": false,
                "changed": false,
                "reason": reason,
            }));
            continue;
        }
        let nn = match trove_core::asset::clean_name_with_code(raw_nn) {
            Ok(v) => v,
            Err((code, e)) => {
                failed.push(json!({"id": iid, "reason": e}));
                items_out.push(json!({
                    "id": iid,
                    "old": old,
                    "new": raw_nn,
                    "ext": ext,
                    "ok": false,
                    "changed": false,
                    "reasonCode": code, "reason": e,
                }));
                continue;
            }
        };
        if raw_opt.is_none() {
            let reason = format!("条目不存在：{iid}");
            failed.push(json!({"id": iid, "reason": reason}));
            items_out.push(json!({
                "id": iid,
                "old": "",
                "new": nn,
                "ext": "",
                "ok": false,
                "changed": false,
                "reason": reason,
            }));
            continue;
        }
        if nn == old {
            let reason = "新旧名字相同，不需要改名".to_string();
            failed.push(json!({"id": iid, "reason": reason}));
            items_out.push(json!({
                "id": iid,
                "old": old,
                "new": nn,
                "ext": ext,
                "ok": false,
                "changed": false,
                "unchanged": true,
                "reason": reason,
            }));
            continue;
        }
        let dir = lib.join("images").join(format!("{iid}.info"));
        let old_orig = if ext.is_empty() {
            None
        } else {
            resolve_child(&dir, &format!("{old}.{ext}"), None)
        };
        let Some(old_file) = old_orig else {
            let reason = format!("条目在库里没有原文件（只有元数据时不能改名）：{iid}");
            failed.push(json!({"id": iid, "reason": reason}));
            items_out.push(json!({
                "id": iid,
                "old": old,
                "new": nn,
                "ext": ext,
                "ok": false,
                "changed": true,
                "reason": reason,
            }));
            continue;
        };
        let disk_ext = old_file
            .extension()
            .and_then(|s| s.to_str())
            .map(|s| format!(".{s}"))
            .unwrap_or_default();
        let new_file = dir.join(format!("{nn}{disk_ext}"));
        if new_file.exists() && !same_path(&new_file, &old_file) {
            let reason = format!("目标文件名已存在：{}", new_file.display());
            failed.push(json!({"id": iid, "reason": reason}));
            items_out.push(json!({
                "id": iid,
                "old": old,
                "new": nn,
                "ext": ext,
                "ok": false,
                "changed": true,
                "reasonCode": "disk_collision", "reason": reason,
            }));
            continue;
        }
        valid_cnt += 1;
        if lines.len() < 20 {
            lines.push(format!("{iid}: 《{old}》→《{nn}》"));
        }
        items_out.push(json!({
            "id": iid,
            "old": old,
            "new": nn,
            "ext": ext,
            "ok": true,
            "changed": true,
            "reason": Value::Null,
        }));
    }

    lines.insert(
        0,
        format!(
            "批量重命名预览：有效 {valid_cnt} 条，跳过/冲突 {} 条",
            failed.len()
        ),
    );
    let extra = json!({
        "renamed": valid_cnt,
        "valid": valid_cnt,
        "renameDisk": false,
        "items": items_out,
        "failed": failed,
    });
    Ok((lines, extra))
}

pub(crate) fn preview_action(
    def: &ActionDef,
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
    mcp_context: bool,
) -> WResult<Vec<String>> {
    let is_store = crate::store_ops::is_store_backed(lib, loaded_lib);
    let is_inplace = loaded_lib.is_some_and(|l| l.mode == trove_core::LibraryMode::InPlace)
        || (is_store
            && crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
                Ok(s.mode() == trove_store::StoreMode::InPlace)
            })
            .unwrap_or(false));
    match def.name {
        "folder.create" => {
            let name = kw["name"].as_str().unwrap_or("").trim();
            if name.is_empty() {
                return Err(WriteError::BadRequest("文件夹名不能为空".into()));
            }
            let target_desc = if is_store {
                "catalog.sqlite：folders 表 +1 个节点"
            } else {
                "库根 metadata.json：folders 树 +1 个节点"
            };
            if let Some(pid) = kw["parent_id"].as_str().filter(|s| !s.is_empty()) {
                let pname = find_folder_name(lib, loaded_lib, pid)
                    .ok_or_else(|| WriteError::BadRequest(format!("父文件夹不存在：{pid}")))?;
                Ok(vec![
                    format!("在文件夹《{pname}》({pid}) 下新建子文件夹《{name}》"),
                    target_desc.into(),
                ])
            } else {
                Ok(vec![
                    format!("在库根新建文件夹《{name}》"),
                    target_desc.into(),
                ])
            }
        }
        "folder.rename" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let name = kw["name"].as_str().unwrap_or("").trim();
            if name.is_empty() {
                return Err(WriteError::BadRequest("文件夹名不能为空".into()));
            }
            let old = find_folder_name(lib, loaded_lib, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            if is_fs_folder(lib, loaded_lib, fid) {
                return Err(WriteError::Refused(format!(
                    "原位模式下禁止对物理磁盘目录执行 folder.rename（{fid}）"
                )));
            }
            Ok(vec![format!("文件夹 {fid} 改名：《{old}》→《{name}》")])
        }
        "folder.delete" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let rec = kw["recursive"].as_bool().unwrap_or(false);
            let ids = folder_scope_ids_with_lib(lib, loaded_lib, fid, rec)?;
            for sid in &ids {
                if is_fs_folder(lib, loaded_lib, sid) {
                    return Err(WriteError::Refused(format!(
                        "原位模式下禁止对物理磁盘目录执行 folder.delete（{sid}）"
                    )));
                }
            }
            let name = find_folder_name(lib, loaded_lib, fid).unwrap_or_default();
            Ok(vec![
                format!("删除文件夹《{name}》({fid})"),
                format!("波及 {} 个文件夹节点（recursive={rec}）", ids.len()),
            ])
        }
        "folder.move" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let pid = kw["parent_id"].as_str().filter(|s| !s.is_empty());
            let name = find_folder_name(lib, loaded_lib, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            if is_fs_folder(lib, loaded_lib, fid) {
                return Err(WriteError::Refused(format!(
                    "原位模式下禁止对物理磁盘目录执行 folder.move（{fid}）"
                )));
            }
            let scope = folder_scope_ids_with_lib(lib, loaded_lib, fid, true)?;
            if let Some(p) = pid {
                if scope.iter().any(|s| s == p) {
                    return Err(WriteError::BadRequest("不能把文件夹移动到它自己或它的子文件夹里".into()));
                }
                if find_folder_name(lib, loaded_lib, p).is_none() {
                    return Err(WriteError::BadRequest(format!("目标文件夹不存在：{p}")));
                }
            }
            Ok(vec![format!("把文件夹《{name}》({fid}) 移到 {}", pid.unwrap_or("库根"))])
        }
        "folder.sort" => {
            if let Some(pid) = kw["parent_id"].as_str().filter(|s| !s.is_empty()) {
                if find_folder_name(lib, loaded_lib, pid).is_none() {
                    return Err(WriteError::BadRequest(format!("父文件夹不存在：{pid}")));
                }
            }
            Ok(vec!["重排文件夹顺序".into()])
        }
        "folder.set_order_by" => {
            let fid = kw["fid"].as_str().unwrap_or("");
            let ob = kw["order_by"].as_str().unwrap_or("BTIME");
            if !FOLDER_ORDER_BY.contains(&ob) {
                return Err(WriteError::BadRequest(format!("orderBy 只能是 {:?}", FOLDER_ORDER_BY)));
            }
            if find_folder_name(lib, loaded_lib, fid).is_none() {
                return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
            }
            Ok(vec![format!("设置文件夹 {fid} 自动排序：{ob}")])
        }
        "folder.set_privacy" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "folder.set_privacy 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let fid = kw["fid"].as_str().unwrap_or("");
            let name = find_folder_name(lib, loaded_lib, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            Ok(vec![format!(
                "更新文件夹《{name}》({fid}) 隐私边界（ai={:?}, mcp={:?}, cloud={:?}）",
                kw.get("ai_indexing_allowed").and_then(|v| v.as_bool()),
                kw.get("mcp_visible").and_then(|v| v.as_bool()),
                kw.get("cloud_ai_allowed").and_then(|v| v.as_bool()),
            )])
        }
        "smartfolder.create" => {
            let name = kw["name"].as_str().unwrap_or("").trim();
            if name.is_empty() {
                return Err(WriteError::BadRequest("智能文件夹名不能为空".into()));
            }
            let conds = &kw["conditions"];
            if conds.as_array().is_some_and(|a| a.is_empty()) || conds.is_null() {
                return Err(WriteError::BadRequest("至少要有一个条件".into()));
            }
            validate_conditions_or_err(conds, "智能文件夹")?;
            Ok(vec![
                format!("新建智能文件夹《{name}》"),
                format!("条件树：{}（{} 条叶子规则，DSL 校验已通过）", describe_conditions(conds), count_rules(conds)),
            ])
        }
        "smartfolder.update" => {
            let sfid = kw["sfid"].as_str().unwrap_or("");
            let patch = &kw["patch"];
            if let Some(c) = patch.get("conditions").filter(|v| !v.is_null()) {
                validate_conditions_or_err(c, "智能文件夹")?;
            }
            if !smartfolder_exists(lib, loaded_lib, sfid)? {
                return Err(WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")));
            }
            Ok(vec![format!("更新智能文件夹 {sfid}")])
        }
        "smartfolder.delete" => {
            let sfid = kw["sfid"].as_str().unwrap_or("");
            if !smartfolder_exists(lib, loaded_lib, sfid)? {
                return Err(WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")));
            }
            Ok(vec![format!("删除智能文件夹 {sfid}")])
        }
        "tag.set" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            let exists = if let Some(l) = loaded_lib {
                l.id_to_idx.contains_key(iid)
            } else if is_store {
                let (present, _) = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
                    s.load_asset_deltas_by_ids(&[iid.to_string()])
                        .map_err(crate::store_ops::map_store_err)
                })?;
                !present.is_empty()
            } else {
                load_item_raw(lib, iid).is_some()
            };
            if !exists {
                return Err(WriteError::BadRequest(format!("条目不存在：{iid}")));
            }
            Ok(vec![format!("覆盖条目 {iid} 的 tags")])
        }
        "tag.rename" => {
            let old = kw["old"].as_str().unwrap_or("").trim();
            let new = kw["new"].as_str().unwrap_or("").trim();
            if old.is_empty() || new.is_empty() {
                return Err(WriteError::BadRequest("标签名不能为空".into()));
            }
            if old == new {
                return Err(WriteError::BadRequest("新旧标签名相同".into()));
            }
            Ok(vec![format!("标签《{old}》→《{new}》")])
        }
        "tag.merge" => {
            let sources = collect_merge_sources(kw);
            let dst = kw["dst"].as_str().unwrap_or("").trim();
            if sources.is_empty() || dst.is_empty() {
                return Err(WriteError::BadRequest("标签名不能为空".into()));
            }
            if sources.len() == 1 && sources[0].to_lowercase() == dst.to_lowercase() {
                return Err(WriteError::BadRequest("两个标签相同".into()));
            }
            Ok(vec![format!("标签《{}》并入《{dst}》", sources.join("、"))])
        }
        "tag.delete" => {
            let name = kw["name"].as_str().unwrap_or("").trim();
            if name.is_empty() {
                return Err(WriteError::BadRequest("标签名不能为空".into()));
            }
            Ok(vec![format!("删除标签《{name}》")])
        }
        "taggroup.create" => {
            let nm = crate::taggroup::clean_name(kw["name"].as_str().unwrap_or(""))?;
            let tags = crate::taggroup::clean_tags(kw.get("tags"))?;
            Ok(vec![format!("新建标签分组《{nm}》（{} 个标签）", tags.len())])
        }
        "taggroup.update" => {
            let gid = kw["id"].as_str().unwrap_or("").trim();
            if gid.is_empty() {
                return Err(WriteError::BadRequest("缺少分组 id".into()));
            }
            let patch = collect_taggroup_patch(kw);
            if let Some(nv) = patch.get("name").filter(|v| !v.is_null()) {
                let _ = crate::taggroup::clean_name(nv.as_str().unwrap_or(""))?;
            }
            if let Some(tv) = patch.get("tags").filter(|v| !v.is_null()) {
                let _ = crate::taggroup::clean_tags(Some(tv))?;
            }
            if !taggroup_exists(lib, loaded_lib, gid)? {
                return Err(WriteError::BadRequest(format!("分组不存在：{gid}")));
            }
            Ok(vec![format!("更新标签分组 {gid}")])
        }
        "taggroup.delete" => {
            let gid = kw["id"].as_str().unwrap_or("").trim();
            if gid.is_empty() {
                return Err(WriteError::BadRequest("缺少分组 id".into()));
            }
            if !taggroup_exists(lib, loaded_lib, gid)? {
                return Err(WriteError::BadRequest(format!("分组不存在：{gid}")));
            }
            Ok(vec![format!("删除标签分组 {gid}")])
        }
        "import.files" => {
            let paths = str_list_opt(kw, "paths").unwrap_or_default();
            if paths.is_empty() {
                return Err(WriteError::BadRequest("至少要给一个文件路径".into()));
            }
            Ok(vec![format!("导入 {} 个文件", paths.len())])
        }
        "import.tree" => {
            if is_inplace {
                return Err(WriteError::Refused(
                    "原位模式不支持 import.tree 托管复制".into(),
                ));
            }
            let root = kw["root"].as_str().unwrap_or("");
            if root.is_empty() {
                return Err(WriteError::BadRequest("root 不能为空".into()));
            }
            if !Path::new(root).is_dir() {
                return Err(WriteError::BadRequest(format!("不是目录：{root}")));
            }
            Ok(vec![format!("导入目录树 {root}")])
        }
        "rename.item" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            let nn = kw["new_name"].as_str().unwrap_or("");
            let rename_disk = kw.get("rename_disk").and_then(|v| v.as_bool()).unwrap_or(false);
            if is_store {
                let clean = trove_core::asset::clean_name(nn).map_err(WriteError::BadRequest)?;
                let old = if let Some(l) = loaded_lib {
                    l.id_to_idx
                        .get(iid)
                        .map(|&idx| l.records[idx].name.clone())
                        .ok_or_else(|| WriteError::BadRequest(format!("条目不存在：{iid}")))?
                } else {
                    let (present, _) = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
                        s.load_asset_deltas_by_ids(&[iid.to_string()])
                            .map_err(crate::store_ops::map_store_err)
                    })?;
                    present
                        .into_iter()
                        .next()
                        .map(|p| p.asset.name)
                        .ok_or_else(|| WriteError::BadRequest(format!("条目不存在：{iid}")))?
                };
                if clean == old && !(is_inplace && rename_disk) {
                    return Err(WriteError::BadRequest("新旧名字相同，不需要改名".into()));
                }
                let mode_note = if is_inplace && !rename_disk {
                    "（仅改显示标题，不改磁盘文件名）"
                } else if is_inplace && rename_disk {
                    "（同步重命名磁盘文件）"
                } else {
                    ""
                };
                return Ok(vec![format!("条目 {iid} 改名：《{old}》→《{clean}》{mode_note}")]);
            }
            let (_raw, old, new_n, _, _, _) = plan_rename(lib, iid, nn)?;
            Ok(vec![format!("条目 {iid} 改名：《{old}》→《{new_n}》")])
        }
        "rename.batch" => Ok(vec!["批量重命名预览".into()]),
        "trash.move" => {
            let ids = str_list_opt(kw, "ids").unwrap_or_default();
            if ids.is_empty() {
                return Err(WriteError::BadRequest("trash.move：ids 不能为空".into()));
            }
            if is_inplace {
                Ok(vec![format!("从 Trove 原位索引隐藏 {} 条（不触碰磁盘原文件）", ids.len())])
            } else {
                Ok(vec![format!("移入回收站 {} 条", ids.len())])
            }
        }
        "trash.restore" => {
            let ids = str_list_opt(kw, "ids").unwrap_or_default();
            if ids.is_empty() {
                return Err(WriteError::BadRequest("trash.restore：ids 不能为空".into()));
            }
            Ok(vec![format!("从回收站恢复 {} 条", ids.len())])
        }
        "trash.remove_catalog" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "trash.remove_catalog 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let ids = str_list_opt(kw, "ids").unwrap_or_default();
            if ids.is_empty() {
                return Err(WriteError::BadRequest("trash.remove_catalog：ids 不能为空".into()));
            }
            Ok(vec![format!("仅从 catalog.sqlite 移除 {} 条索引记录（不删除磁盘文件）", ids.len())])
        }
        "trash.empty" => {
            if is_inplace {
                return Err(WriteError::Refused(
                    "原位模式禁止执行 trash.empty：物理文件只能由原生层调系统废纸篓后经 trash.remove_catalog 移除索引记录".into(),
                ));
            }
            let count = if let Some(l) = loaded_lib {
                if mcp_context {
                    l.deleted_set_idx
                        .iter()
                        .filter(|&&i| !l.is_rec_mcp_hidden(&l.records[i]))
                        .count()
                } else {
                    l.deleted_set_idx.len()
                }
            } else {
                list_trash(lib).len()
            };
            Ok(vec![format!("清空回收站（{count} 条）")])
        }
        "missing.relink" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "missing.relink 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let iid = kw["iid"].as_str().unwrap_or("").trim();
            let path = kw["path"].as_str().unwrap_or("").trim();
            if iid.is_empty() || path.is_empty() {
                return Err(WriteError::BadRequest("missing.relink：iid 与 path 不能为空".into()));
            }
            Ok(vec![format!("重定位缺失条目 {iid} → {path}")])
        }
        "snapshot.create" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "snapshot.create 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let raw = kw["path"].as_str().unwrap_or("").trim();
            if raw.is_empty() {
                return Ok(vec!["创建 SQLite VACUUM INTO 快照 → STATE_DIR/snapshots/<library_id>/".into()]);
            }
            let p = Path::new(raw);
            if !p.is_absolute() {
                return Err(WriteError::BadRequest(format!(
                    "snapshot.create：path 必须是库外绝对路径（收到 {raw:?}）"
                )));
            }
            if trove_core::platform::path_is_inside(p, lib) {
                return Err(WriteError::BadRequest("snapshot.create：快照不能写入库目录内".into()));
            }
            Ok(vec![format!("创建 SQLite VACUUM INTO 快照 → {}", p.display())])
        }
        "snapshot.list" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "snapshot.list 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            Ok(vec!["列出历史 SQLite 快照（只读）".into()])
        }
        "snapshot.restore" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "snapshot.restore 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let raw = kw["path"].as_str().unwrap_or("").trim();
            let p = Path::new(raw);
            if raw.is_empty() || !p.is_absolute() || !p.is_file() {
                return Err(WriteError::BadRequest(format!(
                    "snapshot.restore：快照文件不存在或不是绝对路径（{raw}）"
                )));
            }
            Ok(vec![
                format!("校验并从快照恢复目录库：{}", p.display()),
                "恢复前自动在 STATE_DIR/backups/ 创建当前库热备".into(),
            ])
        }
        "item.update" => {
            let iid = kw["iid"].as_str().unwrap_or("").trim();
            if iid.is_empty() {
                return Err(WriteError::BadRequest("item.update：iid 不能为空".into()));
            }
            let spec = collect_item_update_spec(kw);
            if is_inplace {
                for fid in spec
                    .get("folders_add")
                    .or_else(|| spec.get("addFolders"))
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str())
                {
                    if is_fs_folder(lib, loaded_lib, fid) {
                        return Err(WriteError::Refused(format!(
                            "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fid}）添加虚拟归属映射"
                        )));
                    }
                }
            }
            Ok(vec![format!("更新条目 {iid}（{} 个字段）", spec.len())])
        }
        "item.batch_update" => {
            let ids = str_list_opt(kw, "ids").unwrap_or_default();
            if ids.is_empty() {
                return Err(WriteError::BadRequest("item.batch_update：ids 不能为空".into()));
            }
            let spec = collect_item_update_spec(kw);
            if is_inplace {
                for fid in spec
                    .get("folders_add")
                    .or_else(|| spec.get("addFolders"))
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str())
                {
                    if is_fs_folder(lib, loaded_lib, fid) {
                        return Err(WriteError::Refused(format!(
                            "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fid}）添加虚拟归属映射"
                        )));
                    }
                }
            }
            Ok(vec![format!("批量更新 {} 条素材（{} 个字段）", ids.len(), spec.len())])
        }
        "redo" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "redo 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let hist = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
                s.history_state().map_err(crate::store_ops::map_store_err)
            })?;
            if !hist.can_redo {
                return Err(WriteError::NotFound("没有可重做的操作".into()));
            }
            Ok(vec![format!(
                "重做操作：{}",
                hist.redo_label.unwrap_or_else(|| "最近一步".into())
            )])
        }
        "library.health_check" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "library.health_check 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            Ok(vec!["执行 SQLite 完整性/外键/缺失文件/同步冲突体检（只读）".into()])
        }
        "library.compact" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "library.compact 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            Ok(vec!["裁剪撤销历史并执行 WAL TRUNCATE + VACUUM 紧缩".into()])
        }
        "xmp.sync" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "xmp.sync 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let dir = kw["direction"].as_str().unwrap_or("both");
            let cnt = str_list_opt(kw, "ids").map(|v| v.len());
            Ok(vec![format!(
                "批量同步 XMP Sidecar（direction={dir}, scope={}）",
                cnt.map(|n| format!("{n} 条")).unwrap_or_else(|| "全库".into())
            )])
        }
        "conflict.inspect" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "conflict.inspect 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            Ok(vec!["检测并三方对比云同步冲突副本（只读）".into()])
        }
        "conflict.resolve" => {
            if !is_store {
                return Err(WriteError::Refused(
                    "conflict.resolve 仅支持原生 .trovelib / 原位库".into(),
                ));
            }
            let strat = kw["strategy"].as_str().unwrap_or("");
            if !matches!(strat, "keep_primary" | "keep_conflict" | "merge_latest") {
                return Err(WriteError::BadRequest(format!(
                    "conflict.resolve：strategy 必须是 keep_primary / keep_conflict / merge_latest（收到 {strat:?}）"
                )));
            }
            Ok(vec![format!(
                "按策略 {strat} 化解云同步冲突（被替代文件自动归档至库外备份）"
            )])
        }
        "undo" => {
            if is_store {
                let hist = crate::store_ops::with_managed_store(lib, loaded_lib, |s| {
                    s.history_state().map_err(crate::store_ops::map_store_err)
                })?;
                if !hist.can_undo {
                    return Err(WriteError::NotFound("找不到可撤销的日志".into()));
                }
                return Ok(vec![format!(
                    "撤销操作：{}",
                    hist.undo_label.unwrap_or_else(|| "最近一步".into())
                )]);
            }
            let jp = kw["journal_path"].as_str().filter(|s| !s.is_empty()).map(PathBuf::from);
            let default_jd = lib.parent().unwrap_or(lib).join("m2-journal");
            let jd = jdir_opt(kw).unwrap_or(default_jd);
            let target = match jp {
                Some(p) => p,
                None => latest_journal(&jd, Some(lib))
                    .ok_or_else(|| WriteError::NotFound("找不到可撤销的日志".into()))?,
            };
            if !target.exists() {
                return Err(WriteError::NotFound("找不到可撤销的日志".into()));
            }
            Ok(vec![format!("撤销日志 {}", target.file_name().unwrap().to_string_lossy())])
        }
        "condition.filter" => {
            let conds = &kw["conditions"];
            validate_conditions(conds).map_err(|e| WriteError::BadRequest(format!("conditions 非法：{e}")))?;
            let owned;
            let l = match loaded_lib {
                Some(existing) => existing,
                None => {
                    owned = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
                    &owned
                }
            };
            let (_rows, total) = l.query(&QueryParams {
                folder: kw["folder"].as_str(),
                tag: kw["tag"].as_str(),
                ext: kw["ext"].as_str(),
                q: kw["q"].as_str(),
                include_deleted: kw["include_deleted"].as_bool().unwrap_or(false),
                conditions: Some(conds),
                mcp_context,
                ..Default::default()
            });
            Ok(vec![format!("只读筛选命中 {total} 条")])
        }
        "dup.merge" => {
            let keep = kw["keep"].as_str().unwrap_or("");
            let ids = str_list_opt(kw, "ids").unwrap_or_default();
            let merge_tags = kw.get("merge_tags").and_then(|v| v.as_bool()).unwrap_or(true);
            let merge_folders = kw
                .get("merge_folders")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let plan = if is_store {
                crate::store_ops::merge_plan_managed_ex(
                    lib,
                    loaded_lib,
                    keep,
                    &ids,
                    merge_tags,
                    merge_folders,
                )?
            } else {
                merge_plan_ex(lib, keep, &ids, merge_tags, merge_folders)?
            };
            Ok(vec![format!(
                "保留 {}「{}」，合并 {} 条重复条目",
                plan["keep"], plan["keepName"], plan["ids"].as_array().map(|a| a.len()).unwrap_or(0)
            )])
        }
        "export.transform" => {
            let opts = crate::export::validate_options_v2(
                lib,
                kw["out_dir"].as_str().unwrap_or(""),
                str_list_opt(kw, "ids").unwrap_or_default(),
                kw["format"].as_str().unwrap_or("original"),
                kw["max_size"].as_i64(),
                kw["quality"].as_i64(),
                kw["preserve_folders"].as_bool().unwrap_or(false),
                kw["force"].as_bool().unwrap_or(false),
                kw.get("strip_metadata").and_then(|v| v.as_bool()).unwrap_or(false),
                kw.get("color_profile").and_then(|v| v.as_str()),
                kw.get("keep_original_format_on_resize")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true),
                kw.get("filename_template")
                    .and_then(|v| v.as_str())
                    .map(str::to_string),
            )?
            .with_sequence(kw.get("sequence"))?;
            crate::export::preview_export_transform(lib, loaded_lib, &opts, mcp_context)
        }
        "virtual.create" => {
            let kind = kw["payload_kind"].as_str().unwrap_or("");
            let name = kw["name"].as_str().unwrap_or("");
            Ok(vec![format!("新建虚拟资产（类型：{kind}，标题：《{name}》），存入 catalog.sqlite 零目录污染")])
        }
        "virtual.update" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            Ok(vec![format!("更新虚拟资产 {iid} 载荷与元数据（支持真撤销/重做）")])
        }
        "virtual.materialize" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            let out_dir = kw["out_dir"].as_str().unwrap_or("");
            let _ = crate::export::validate_out_dir(lib, out_dir)?;
            Ok(vec![format!("将虚拟资产 {iid} 反锁死导出为开放文件至库外目录 {out_dir}")])
        }
        "compound.group" => {
            let ids_all = str_list_opt(kw, "ids").unwrap_or_default();
            let mids = str_list_opt(kw, "member_ids").unwrap_or_default();
            let pid = kw["primary_id"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| ids_all.first().map(String::as_str))
                .or_else(|| mids.first().map(String::as_str))
                .unwrap_or("");
            let n = mids
                .iter()
                .chain(ids_all.iter())
                .filter(|id| id.as_str() != pid)
                .count();
            let ck = kw["compound_kind"].as_str().unwrap_or("custom_bundle");
            Ok(vec![format!("以 {pid} 为主资产合并 {n} 个成员为复合包（{ck}，锁定策略）")])
        }
        "compound.dissolve" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            Ok(vec![format!("拆散复合资产 {iid} 为独立原子资产并写入拆散豁免表")])
        }
        "compound.set_primary" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            let mem = kw["member"].as_str().unwrap_or("");
            Ok(vec![format!("将复合资产 {iid} 的主成员切换为 {mem}")])
        }
        "compound.edit_members" => {
            let iid = kw["iid"].as_str().unwrap_or("");
            Ok(vec![format!("编辑复合资产 {iid} 成员与角色映射")])
        }
        "compound.reconcile" => {
            let (lines, _) = crate::compound_ops::preview_compound_reconcile(lib, loaded_lib, kw)?;
            Ok(lines)
        }
        "asset.set_traits" => {
            let n = str_list_opt(kw, "ids").map_or(0, |v| v.len())
                + usize::from(kw["iid"].as_str().is_some_and(|s| !s.is_empty()));
            Ok(vec![format!("批量更新 {n} 条资产的能力特征位（AssetTraits）")])
        }
        "asset.link" => {
            let src = kw["src_id"].as_str().unwrap_or("");
            let dst = kw["dst_id"].as_str().unwrap_or("");
            let kind = kw["link_kind"].as_str().unwrap_or("related");
            let rem = kw["remove"].as_bool().unwrap_or(false);
            Ok(vec![format!(
                "{}资产关联：{src} -> {dst}（{kind}）",
                if rem { "解除" } else { "建立" }
            )])
        }
        "archive.list" => {
            let iid = kw
                .get("id")
                .or_else(|| kw.get("iid"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| WriteError::BadRequest("archive.list：缺少 id / iid".into()))?;
            Ok(vec![format!("只读扫描归档资产 {iid} 中央目录条目树（零磁盘写入）")])
        }
        "archive.extract_entry" => {
            let iid = kw
                .get("id")
                .or_else(|| kw.get("iid"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| WriteError::BadRequest("archive.extract_entry：缺少 id / iid".into()))?;
            let entry = kw
                .get("entry_path")
                .or_else(|| kw.get("entry"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| WriteError::BadRequest("archive.extract_entry：缺少 entry_path".into()))?;
            let dest_dir = kw
                .get("dest_dir")
                .or_else(|| kw.get("out_dir"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let _ = crate::export::validate_out_dir(lib, dest_dir)?;
            Ok(vec![format!("将归档 {iid} 的条目 {entry} 安全提取至库外目录 {dest_dir}")])
        }
        _ => Ok(Vec::new()),
    }
}
