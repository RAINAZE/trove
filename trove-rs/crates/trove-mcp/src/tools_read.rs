//! Read-only MCP 2.0 tool implementations (`library_info`, `search_items`, `item_get`,
//! `item_thumbnail`, `ocr_search`, `text_search`, `prompt_render`, `compound_members`,
//! `archive_inspect`, `workflow_query`, `color_similar`, `people_list`, `list_folders`,
//! `list_tags`, `duplicates`, `library_health_check`, `actions`).

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use trove_conditions::validate_conditions;
use trove_core::dup::{find_duplicates_ex, find_similar_duplicates_ex};
use trove_core::extract_prompt_vars;
use trove_core::library::load_item_raw;
use trove_core::phash::{
    DEFAULT_THRESHOLD as PHASH_DEFAULT_THRESHOLD, MAX_THRESHOLD as PHASH_MAX_THRESHOLD,
};
use trove_core::platform::{
    legacy_library_key, norm_path_str, same_path, stable_library_key_in,
};
use trove_core::query::split_query;
use trove_core::{is_valid_library_dir, ItemRecord, Library, LibraryMode, QueryParams};
use trove_store::{probe_library, LibraryKind};
use trove_types::{
    color_bucket_of_rgb, hex_to_rgb, oklab_dist_sq, oklab_to_oklch, rgb_to_oklab,
    traits_to_names, value_to_rgb, AssetRepresentation, CompoundKind, ASSET_DOMAIN_COUNT,
    ASSET_REPRESENTATION_COUNT, TAXONOMY_VERSION,
};
use trove_write::actions::list_actions;

use crate::contact_sheet::{render_contact_sheet, DEFAULT_CELL_SIZE, MAX_CONTACT_SHEET_ITEMS};
use crate::privacy::{
    check_visible_item, filter_mcp_visible_corrupt, is_mcp_restricted_action,
    is_smart_folder_mcp_visible, resolve_mcp_visible_person_item_ids, McpItemFilter,
};
use crate::roots::forbidden_host_path_reason;
use crate::semantic_client::read_discovery;
use crate::thumb::{load_item_thumbnail_base64, DEFAULT_THUMB_MAX_PX};
use crate::{
    Session, ToolOutput, DEFAULT_COLOR_SEARCH_TOLERANCE, DEFAULT_COLOR_SIMILAR_DIST, DEFAULT_LIMIT,
    DEFAULT_SEARCH_TOOL_LIMIT, MAX_GROUPS, MAX_GROUP_ITEMS, MAX_LIMIT, MAX_OCR_TEXT_CHARS,
    MAX_TAG_ROWS,
};

// ============================================================================
// Shared Argument & Formatting Helpers
// ============================================================================

pub(crate) fn arg_opt_str<'a>(args: &'a Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|k| args.get(*k))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

pub(crate) fn arg_bool(args: &Map<String, Value>, keys: &[&str], default: bool) -> bool {
    keys.iter()
        .find_map(|k| args.get(*k))
        .and_then(|v| v.as_bool())
        .unwrap_or(default)
}

pub(crate) fn arg_usize_clamped(
    args: &Map<String, Value>,
    key: &str,
    min: usize,
    max: usize,
    default: usize,
) -> usize {
    args.get(key)
        .and_then(|v| v.as_i64())
        .map(|v| (v.max(min as i64) as usize).min(max))
        .unwrap_or(default)
}

pub(crate) fn arg_u64(args: &Map<String, Value>, keys: &[&str], default: u64) -> u64 {
    keys.iter()
        .find_map(|k| args.get(*k))
        .and_then(|v| v.as_u64())
        .unwrap_or(default)
}

pub(crate) fn triage_label(code: u8) -> &'static str {
    match code {
        1 => "pick",
        2 => "reject",
        _ => "none",
    }
}

pub(crate) fn parse_triage_value(v: &Value) -> Result<u8, String> {
    if let Some(n) = v.as_i64() {
        return match n {
            0..=2 => Ok(n as u8),
            _ => Err(format!(
                "triage 必须是 0..=2 或 \"none\"/\"pick\"/\"reject\"（收到 {n}）"
            )),
        };
    }
    if let Some(s) = v.as_str() {
        return match s.trim().to_ascii_lowercase().as_str() {
            "none" | "unflagged" | "0" => Ok(0),
            "pick" | "picked" | "1" => Ok(1),
            "reject" | "rejected" | "2" => Ok(2),
            other => Err(format!(
                "triage 仅支持 \"pick\" | \"reject\" | \"none\" 或 0..=2（收到 {other:?}）"
            )),
        };
    }
    Err("triage 必须是字符串（\"pick\"/\"reject\"/\"none\"）或整数 0..=2".into())
}

pub(crate) fn parse_str_list_arg(v: Option<&Value>) -> Vec<String> {
    match v {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::String(s)) => {
            let t = s.trim();
            if t.is_empty() {
                Vec::new()
            } else {
                vec![t.to_string()]
            }
        }
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| {
                x.as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
            })
            .collect(),
        _ => Vec::new(),
    }
}

pub(crate) fn merged_str_list_arg(args: &Map<String, Value>, k1: &str, k2: &str) -> Vec<String> {
    let mut out = parse_str_list_arg(args.get(k1));
    out.extend(parse_str_list_arg(args.get(k2)));
    out
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut chars = s.chars();
    let taken: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{taken}…")
    } else {
        taken
    }
}

fn make_ocr_snippet(text: &str, first_term_lower: &str, window_chars: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= window_chars {
        return text.to_string();
    }
    let lowered_chars: Vec<char> = text.to_lowercase().chars().collect();
    let needle: Vec<char> = first_term_lower.chars().collect();
    let hit_char_pos = if !needle.is_empty() && lowered_chars.len() >= needle.len() {
        lowered_chars
            .windows(needle.len())
            .position(|w| w == needle.as_slice())
            .unwrap_or(0)
    } else {
        0
    };
    let start = hit_char_pos.saturating_sub(window_chars / 2);
    let end = (start + window_chars).min(chars.len());
    let adj_start = end.saturating_sub(window_chars);
    let body: String = chars[adj_start..end].iter().collect();
    let prefix = if adj_start > 0 { "…" } else { "" };
    let suffix = if end < chars.len() { "…" } else { "" };
    format!("{prefix}{body}{suffix}")
}

fn rgb_hex_upper(rgb: [u8; 3]) -> String {
    format!("#{:02X}{:02X}{:02X}", rgb[0], rgb[1], rgb[2])
}

fn rgb_hex_lower(rgb: [u8; 3]) -> String {
    format!("#{:02x}{:02x}{:02x}", rgb[0], rgb[1], rgb[2])
}

/// Parse a prompt placeholder body (`var` or `var:default`) into `(var_name, Option<default_val>)`.
fn parse_mcp_prompt_placeholder(raw: &str) -> Option<(&str, Option<&str>)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (name_raw, default_opt) = match trimmed.split_once(':') {
        Some((n, d)) => {
            let def = d.trim();
            (n.trim(), (!def.is_empty()).then_some(def))
        }
        None => (trimmed, None),
    };
    if name_raw.is_empty()
        || name_raw.len() > 64
        || !name_raw
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '.'))
    {
        return None;
    }
    Some((name_raw, default_opt))
}

fn load_ocr_map(lib: &Library) -> HashMap<String, String> {
    let mut ocr_map: HashMap<String, String> = lib
        .iter_ocr()
        .map(|(aid, txt)| (aid.to_string(), txt.to_string()))
        .collect();
    if let Some(ref mtx) = lib.store {
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let _ = store.stream_asset_ocr(|aid, txt| {
            ocr_map.insert(aid.to_string(), txt.to_string());
        });
    }
    ocr_map
}

// ============================================================================
// Shared Library / Metadata Builders (also used by `resources.rs`)
// ============================================================================

pub(crate) fn build_library_summary_value(lib: &Library) -> Value {
    let (total_items, alive_count, missing_count) = lib.mcp_item_counts();
    let visible_folders = lib.mcp_visible_flat_folders();
    let (tags_all, tag_counts_map) = lib.mcp_tags_summary();
    let visible_tag_lowers: HashSet<String> = tag_counts_map
        .keys()
        .map(|s| s.trim().to_lowercase())
        .collect();
    let tags_top: Vec<Value> = tags_all.iter().take(200).cloned().collect();
    let exts_map = lib.mcp_exts_counts();
    let mut exts_vec: Vec<(&String, &usize)> = exts_map.iter().collect();
    exts_vec.sort_by(|a, b| b.1.cmp(a.1).then_with(|| a.0.cmp(b.0)));
    let exts_top: Vec<Value> = exts_vec
        .into_iter()
        .take(40)
        .map(|(e, c)| json!({"ext": e, "count": c}))
        .collect();
    let filtered_tag_groups: Vec<Value> = lib
        .tag_groups
        .iter()
        .map(|g| {
            let mut cloned = g.clone();
            if let Some(arr) = cloned.get_mut("tags").and_then(|v| v.as_array_mut()) {
                arr.retain(|t| {
                    t.as_str()
                        .is_some_and(|s| visible_tag_lowers.contains(&s.trim().to_lowercase()))
                });
            }
            cloned
        })
        .collect();
    let sfs: Vec<Value> = lib
        .smart_folders
        .iter()
        .filter(|s| is_smart_folder_mcp_visible(lib, s))
        .map(|s| json!({"id": s.get("id"), "name": s.get("name")}))
        .collect();
    let visible_corrupt = filter_mcp_visible_corrupt(lib, &lib.corrupt);

    let mut dom_counts = [0usize; ASSET_DOMAIN_COUNT];
    let mut rep_counts = [0usize; ASSET_REPRESENTATION_COUNT];
    for rec in &lib.records {
        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
            continue;
        }
        let (dom, repr, _, _, _) = rec.effective_taxonomy();
        dom_counts[(dom as usize).min(ASSET_DOMAIN_COUNT - 1)] += 1;
        rep_counts[(repr as usize).min(ASSET_REPRESENTATION_COUNT - 1)] += 1;
    }
    let (domain_counts, representation_counts) =
        Library::domain_rep_counts_json(&dom_counts, &rep_counts);

    json!({
        "name": lib.name,
        "path": lib.path.to_string_lossy(),
        "libraryKind": lib.mode.wire_kind(),
        "libraryId": lib.library_id,
        "offlineReadOnly": lib.is_offline_readonly,
        "applicationVersion": lib.app_version,
        "compatNotes": lib.compat_notes.iter().take(5).cloned().collect::<Vec<_>>(),
        "itemCount": total_items,
        "aliveCount": alive_count,
        "folderCount": visible_folders.len(),
        "smartFolders": sfs,
        "tagGroups": filtered_tag_groups,
        "tagTotal": tag_counts_map.len(),
        "tags": tags_top,
        "exts": exts_top,
        "missingCount": missing_count,
        "corrupt": visible_corrupt.iter().take(5).cloned().collect::<Vec<_>>(),
        "taxonomyVersion": TAXONOMY_VERSION,
        "domainCounts": domain_counts,
        "representationCounts": representation_counts,
    })
}

#[allow(clippy::too_many_arguments)]
fn ai_meta_to_json(
    generator: Option<&str>,
    prompt: &str,
    negative_prompt: &str,
    model_name: Option<&str>,
    model_hash: Option<&str>,
    sampler: Option<&str>,
    scheduler: Option<&str>,
    seed: Option<&str>,
    steps: Option<i64>,
    cfg_scale: Option<f64>,
    loras: &[String],
    workflow_json: Option<&str>,
    raw_params_text: Option<&str>,
) -> Value {
    let workflow_parsed = workflow_json.and_then(|s| serde_json::from_str::<Value>(s).ok());
    json!({
        "generator": generator,
        "prompt": prompt,
        "negativePrompt": negative_prompt,
        "modelName": model_name,
        "modelHash": model_hash,
        "sampler": sampler,
        "scheduler": scheduler,
        "seed": seed,
        "steps": steps,
        "cfgScale": cfg_scale,
        "loras": loras,
        "workflowJson": workflow_json,
        "workflow": workflow_parsed,
        "rawParamsText": raw_params_text,
    })
}

pub(crate) fn load_full_ai_meta_json(lib: &Library, iid: &str, rec: &ItemRecord) -> Option<Value> {
    if let Some(ref mtx) = lib.store {
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(Some(row)) = store.load_asset_ai_meta_full(iid) {
            let loras: Vec<String> = row
                .loras_json
                .as_deref()
                .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok())
                .unwrap_or_default();
            return Some(ai_meta_to_json(
                row.generator.as_deref(),
                &row.prompt,
                &row.negative_prompt,
                row.model_name.as_deref(),
                row.model_hash.as_deref(),
                row.sampler.as_deref(),
                row.scheduler.as_deref(),
                row.seed.as_deref(),
                row.steps,
                row.cfg_scale,
                &loras,
                row.workflow_json.as_deref(),
                row.raw_params_text.as_deref(),
            ));
        }
    }
    if let Some(ref ai) = rec.ai_meta {
        return Some(ai_meta_to_json(
            ai.generator.as_deref(),
            &ai.prompt,
            &ai.negative_prompt,
            ai.model_name.as_deref(),
            ai.model_hash.as_deref(),
            ai.sampler.as_deref(),
            ai.scheduler.as_deref(),
            ai.seed.as_deref(),
            ai.steps.map(i64::from),
            ai.cfg_scale,
            &ai.loras,
            None,
            None,
        ));
    }
    if let Some(ref orig) = rec.original {
        if orig.is_file() {
            if let Some(ai) = trove_core::meta_probe::probe_file(orig).ai {
                return Some(ai_meta_to_json(
                    ai.generator.as_deref(),
                    &ai.prompt,
                    &ai.negative_prompt,
                    ai.model_name.as_deref(),
                    ai.model_hash.as_deref(),
                    ai.sampler.as_deref(),
                    ai.scheduler.as_deref(),
                    ai.seed.as_deref(),
                    ai.steps.map(i64::from),
                    ai.cfg_scale,
                    &ai.loras,
                    ai.workflow_json.as_deref(),
                    ai.raw_params_text.as_deref(),
                ));
            }
        }
    }
    None
}

pub(crate) fn load_mcp_safe_moodboards(lib: &Library) -> Value {
    let Some(ref mtx) = lib.store else {
        return json!({
            "moodboards": [],
            "count": 0,
            "note": "情绪板仅在原生 .trovelib / 原位库可用",
        });
    };
    let raw = {
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .workflow_get_json("moodboards")
            .unwrap_or_else(|_| json!([]))
    };
    let boards_arr = raw
        .get("moodboards")
        .and_then(|v| v.as_array())
        .or_else(|| raw.as_array())
        .cloned()
        .unwrap_or_default();

    // Filter out any node referencing a NO_MCP item so zero secret asset IDs or notes leak.
    let mut safe_boards = Vec::with_capacity(boards_arr.len());
    for mut board in boards_arr {
        if let Some(items) = board
            .as_object_mut()
            .and_then(|o| o.get_mut("items"))
            .and_then(|v| v.as_array_mut())
        {
            items.retain(|node| {
                let kind = node.get("kind").and_then(|v| v.as_str()).unwrap_or("asset");
                let aid = node
                    .get("assetId")
                    .or_else(|| node.get("itemId"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                if aid.is_empty() && kind != "asset" {
                    return true;
                }
                lib.id_to_idx
                    .get(aid)
                    .is_some_and(|&idx| !lib.is_rec_mcp_hidden(&lib.records[idx]))
            });
        }
        safe_boards.push(board);
    }
    json!({
        "moodboards": safe_boards,
        "count": safe_boards.len(),
    })
}

pub(crate) fn load_mcp_safe_prompts(lib: &Library) -> Value {
    let Some(ref mtx) = lib.store else {
        return json!({"prompts": [], "count": 0});
    };
    let mut loaded: Vec<(String, String, String, i64)> = Vec::new();
    {
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(mut stmt) = store.conn().prepare(
            "SELECT asset_id, body_text, preview_text, updated_at_ms \
             FROM asset_payloads WHERE payload_kind = 'prompt_template' ORDER BY updated_at_ms DESC",
        ) {
            if let Ok(mut rows) = stmt.query([]) {
                while let Ok(Some(r)) = rows.next() {
                    if let (Ok(aid), Ok(bt), Ok(pt), Ok(ts)) = (
                        r.get::<_, String>(0),
                        r.get::<_, String>(1),
                        r.get::<_, String>(2),
                        r.get::<_, i64>(3),
                    ) {
                        loaded.push((aid, bt, pt, ts));
                    }
                }
            }
        };
    }

    let mut rows_out = Vec::new();
    for (aid, body_text, preview_text, updated_at_ms) in loaded {
        let Some(&idx) = lib.id_to_idx.get(&aid) else {
            continue;
        };
        let rec = &lib.records[idx];
        // HARD MCP PRIVACY BARRIER
        if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
            continue;
        }
        rows_out.push(json!({
            "id": rec.id,
            "name": rec.name,
            "tags": rec.tags,
            "variables": extract_prompt_vars(&body_text),
            "previewText": if preview_text.is_empty() { truncate_chars(&body_text, 240) } else { preview_text },
            "updatedAtMs": updated_at_ms,
        }));
    }
    json!({
        "prompts": rows_out,
        "count": rows_out.len(),
    })
}

// ============================================================================
// Read-Only Tools
// ============================================================================

pub(crate) fn tool_prompt_render(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let iid = arg_opt_str(args, &["id"]).unwrap_or("");
    let vars_map = args
        .get("vars")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let lib = sess.lib_mut()?;
    let (_, rec) = check_visible_item(lib, iid)?;
    let payload = lib
        .store
        .as_ref()
        .and_then(|mtx| mtx.lock().ok())
        .and_then(|guard| guard.load_asset_payload(&rec.id).ok().flatten())
        .ok_or_else(|| format!("条目 {iid} 不包含内联 Prompt 模板载荷"))?;

    let variables = extract_prompt_vars(&payload.body_text);
    let mut rendered = String::with_capacity(payload.body_text.len() + 64);
    let mut substituted: Vec<String> = Vec::new();
    let mut missing_vars: Vec<String> = Vec::new();
    let mut rest = payload.body_text.as_str();
    while let Some(start) = rest.find("{{") {
        rendered.push_str(&rest[..start]);
        let after = &rest[start + 2..];
        let Some(end) = after.find("}}") else {
            rendered.push_str("{{");
            rest = after;
            break;
        };
        let raw_inner = after[..end].trim();
        let (var_name, default_opt) =
            parse_mcp_prompt_placeholder(raw_inner).unwrap_or((raw_inner, None));
        let provided_opt = vars_map
            .get(var_name)
            .or_else(|| vars_map.get(raw_inner))
            .map(|val| match val {
                Value::String(s) => s.clone(),
                Value::Null => String::new(),
                other => other.to_string(),
            });
        let push_unique = |vec: &mut Vec<String>, name: &str| {
            if !name.is_empty() && !vec.iter().any(|s| s == name) {
                vec.push(name.to_string());
            }
        };
        match (provided_opt.as_deref(), default_opt) {
            (Some(val_str), _) if !val_str.is_empty() => {
                rendered.push_str(val_str);
                push_unique(&mut substituted, var_name);
            }
            (_, Some(def)) => {
                rendered.push_str(def);
                push_unique(&mut substituted, var_name);
            }
            (Some(empty_explicit), None) => {
                rendered.push_str(empty_explicit);
                push_unique(&mut substituted, var_name);
            }
            (None, None) => {
                rendered.push_str("{{");
                rendered.push_str(&after[..end]);
                rendered.push_str("}}");
                push_unique(&mut missing_vars, var_name);
            }
        }
        rest = &after[end + 2..];
    }
    rendered.push_str(rest);

    Ok(json!({
        "id": rec.id,
        "name": rec.name,
        "payloadKind": payload.payload_kind,
        "rendered": rendered,
        "variables": variables,
        "substituted": substituted,
        "missingVars": missing_vars,
    }))
}

pub(crate) fn tool_text_search(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let q_raw = arg_opt_str(args, &["q"]).ok_or("text_search 需要非空的 q 关键词")?;
    let terms: Vec<String> = split_query(q_raw)
        .into_iter()
        .map(|t| t.trim().to_lowercase())
        .filter(|t| !t.is_empty())
        .collect();
    if terms.is_empty() {
        return Err("text_search 需要非空的 q 关键词".into());
    }
    let source_filter =
        arg_opt_str(args, &["source_kind", "sourceKind"]).map(str::to_ascii_lowercase);
    let lim = arg_usize_clamped(args, "limit", 0, MAX_LIMIT, DEFAULT_SEARCH_TOOL_LIMIT);
    let off = arg_usize_clamped(args, "offset", 0, usize::MAX, 0);

    let lib = sess.lib_mut()?;
    let filter = McpItemFilter::from_args(lib, args);
    if filter.is_empty_folder_scope() {
        return Ok(json!({
            "query": q_raw, "total": 0, "offset": off, "limit": lim, "returned": 0, "matches": [],
        }));
    }

    struct TextHit {
        exact: bool,
        count: usize,
        btime: i64,
        asset_id: String,
        name: String,
        domain: &'static str,
        representation: &'static str,
        source_kind: String,
        chunk_index: i64,
        ts_start_sec: Option<f64>,
        ts_end_sec: Option<f64>,
        lang: Option<String>,
        snippet: String,
    }

    let full_low = q_raw.to_lowercase();
    let mut hits: Vec<TextHit> = Vec::new();
    let mut maybe_push = |aid: &str,
                          source_kind: String,
                          chunk_index: i64,
                          ts_start_sec: Option<f64>,
                          ts_end_sec: Option<f64>,
                          lang: Option<String>,
                          txt: &str| {
        let Some(&idx) = lib.id_to_idx.get(aid) else {
            return;
        };
        let rec = &lib.records[idx];
        if !filter.matches(lib, rec) {
            return;
        }
        let low = txt.to_lowercase();
        if !terms.iter().all(|t| low.contains(t.as_str())) {
            return;
        }
        let exact = low.contains(&full_low);
        let count: usize = terms.iter().map(|t| low.matches(t.as_str()).count()).sum();
        let (dom, repr, _, _, _) = rec.effective_taxonomy();
        hits.push(TextHit {
            exact,
            count,
            btime: rec.btime.unwrap_or(0),
            asset_id: rec.id.clone(),
            name: rec.name.clone(),
            domain: dom.key(),
            representation: repr.key(),
            source_kind,
            chunk_index,
            ts_start_sec,
            ts_end_sec,
            lang,
            snippet: make_ocr_snippet(txt, &terms[0], 240),
        });
    };

    // Materialize one source at a time. Release the catalog lock before applying
    // the session's visibility rules, scoring snippets or reading in-memory overlays.
    use trove_store::TextSource;
    let source = source_filter.as_deref();
    if let Some(mtx) = &lib.store {
        let candidates = |source| {
            mtx.lock().unwrap_or_else(|e| e.into_inner())
                .text_candidates(source, &terms)
                .map_err(|e| e.to_string())
        };
        if source.is_none_or(|s| s != "ocr" && s != "payload" && !s.starts_with("payload:")) {
            for row in candidates(TextSource::Content(source))? {
                maybe_push(&row.asset_id, row.kind, row.chunk, row.start, row.end, row.lang, &row.text);
            }
        }
        if source.is_none_or(|s| s == "payload" || s.starts_with("payload:")) {
            let kind = source.and_then(|s| s.strip_prefix("payload:")).map(str::trim)
                .filter(|s| !s.is_empty());
            for row in candidates(TextSource::Payload(kind))? {
                maybe_push(&row.asset_id, format!("payload:{}", row.kind), 0, None, None, None, &row.text);
            }
        }
        if source.is_none_or(|s| s == "ocr") {
            let mut seen = HashSet::new();
            for row in candidates(TextSource::Ocr)? {
                maybe_push(&row.asset_id, row.kind, 0, None, None, None, &row.text);
                seen.insert(row.asset_id);
            }
            for (id, text) in lib.iter_ocr() {
                if !seen.contains(id) {
                    maybe_push(id, "ocr".into(), 0, None, None, None, text);
                }
            }
        }
    } else if source.is_none_or(|s| s == "ocr") {
        for (id, text) in load_ocr_map(lib) {
            maybe_push(&id, "ocr".into(), 0, None, None, None, &text);
        }
    }

    hits.sort_by(|a, b| {
        b.exact
            .cmp(&a.exact)
            .then_with(|| b.count.cmp(&a.count))
            .then_with(|| b.btime.cmp(&a.btime))
            .then_with(|| a.asset_id.cmp(&b.asset_id))
            .then_with(|| a.chunk_index.cmp(&b.chunk_index))
    });

    let total = hits.len();
    let matches: Vec<Value> = hits
        .into_iter()
        .skip(off)
        .take(lim)
        .map(|h| {
            json!({
                "id": h.asset_id,
                "name": h.name,
                "domain": h.domain,
                "representation": h.representation,
                "sourceKind": h.source_kind,
                "chunkIndex": h.chunk_index,
                "tsStartSec": h.ts_start_sec,
                "tsEndSec": h.ts_end_sec,
                "lang": h.lang,
                "snippet": h.snippet,
            })
        })
        .collect();

    Ok(json!({
        "query": q_raw,
        "total": total,
        "offset": off,
        "limit": lim,
        "returned": matches.len(),
        "matches": matches,
    }))
}

pub(crate) fn tool_compound_members(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let iid = arg_opt_str(args, &["id"]).unwrap_or("");
    let lib = sess.lib_mut()?;
    let (_, rec) = check_visible_item(lib, iid)?;
    let (_dom, repr, _sub, _gram, ckind) = rec.effective_taxonomy();
    let members = lib
        .store
        .as_ref()
        .and_then(|mtx| mtx.lock().ok())
        .and_then(|guard| guard.load_asset_members(&rec.id).ok())
        .unwrap_or_default();
    let mem_json: Vec<Value> = members
        .into_iter()
        .map(|m| {
            json!({
                "id": m.id,
                "parentAssetId": m.parent_asset_id,
                "relPath": m.rel_path,
                "role": m.role,
                "isPrimary": m.is_primary,
                "sortOrder": m.sort_order,
                "frameIndex": m.frame_index,
                "weightValue": m.weight_value,
                "subLabel": m.sub_label,
                "ext": m.ext,
                "sizeBytes": m.size_bytes,
                "width": m.width,
                "height": m.height,
                "isMissing": m.is_missing,
            })
        })
        .collect();
    Ok(json!({
        "id": rec.id,
        "name": rec.name,
        "representation": repr.key(),
        "compoundKind": ckind.key(),
        "compoundCount": rec.compound_count.max(mem_json.len() as u16),
        "bundlePolicy": rec.bundle_policy,
        "members": mem_json,
    }))
}

pub(crate) fn tool_archive_inspect(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let iid = arg_opt_str(args, &["id"]).unwrap_or("");
    let q_low = arg_opt_str(args, &["q"]).map(str::to_lowercase);
    let limit = arg_usize_clamped(args, "limit", 1, 1000, 200);
    let lib = sess.lib_mut()?;
    let (_, rec) = check_visible_item(lib, iid)?;

    let mut manifest: Option<Value> = None;
    let mut entries: Vec<Value> = Vec::new();
    let mut live_summary: Option<Value> = None;

    // 1. Live read-only ZIP Central Directory scan (4-tier fail-closed guard; 0 bytes written).
    if let Some(ref orig) = rec.original {
        if orig.is_file() {
            match trove_core::zip_probe::ZipArchiveIndex::open(orig) {
                Ok(idx) => {
                    let meta = idx.build_archive_probe_meta(limit.clamp(500, 2000));
                    for node in &meta.tree_entries {
                        entries.push(json!({
                            "path": node.path,
                            "size": node.size,
                            "compressedSize": node.compressed_size,
                            "isDir": node.is_dir,
                        }));
                    }
                    live_summary = serde_json::to_value(&meta).ok();
                }
                Err(
                    e @ (trove_core::zip_probe::ZipProbeError::UnsafePath(_)
                    | trove_core::zip_probe::ZipProbeError::UnsafeSymlink(_)
                    | trove_core::zip_probe::ZipProbeError::TooManyEntries { .. }
                    | trove_core::zip_probe::ZipProbeError::CentralDirectoryTooLarge { .. }),
                ) => {
                    return Err(format!("archive_inspect 安全拦截：{e}"));
                }
                Err(_) => {}
            }
        }
    }

    // 2. Fallback to persisted `archive_manifest` virtual payload or `archive_names` text chunks.
    if entries.is_empty() {
        if let Some(ref mtx) = lib.store {
            if let Ok(guard) = mtx.lock() {
                if let Ok(Some(p)) = guard.load_asset_payload(&rec.id) {
                    if p.payload_kind == "archive_manifest" {
                        if let Some(v) = p
                            .body_json
                            .as_deref()
                            .and_then(|bj| serde_json::from_str::<Value>(bj).ok())
                        {
                            if let Some(arr) = v.get("entries").and_then(|x| x.as_array()) {
                                entries = arr.clone();
                            }
                            manifest = Some(v);
                        }
                    }
                }
                if entries.is_empty() {
                    if let Ok(chunks) = guard.load_asset_text_chunks(&rec.id, Some("archive_names")) {
                        for ch in chunks {
                            for line in ch.text.lines() {
                                let t = line.trim();
                                if !t.is_empty() {
                                    entries.push(json!({"path": t}));
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let total_entries = entries.len();
    if let Some(ref ql) = q_low {
        entries.retain(|e| {
            e.get("path")
                .or_else(|| e.get("name"))
                .and_then(|v| v.as_str())
                .or_else(|| e.as_str())
                .is_some_and(|s| s.to_lowercase().contains(ql.as_str()))
        });
    }
    let matched_entries = entries.len();
    entries.truncate(limit);

    Ok(json!({
        "id": rec.id,
        "name": rec.name,
        "ext": rec.ext.as_str(),
        "readOnly": true,
        "totalEntries": total_entries,
        "matchedEntries": matched_entries,
        "returned": entries.len(),
        "entries": entries,
        "manifest": manifest,
        "summary": live_summary,
    }))
}

pub(crate) fn tool_ocr_search(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let q_raw = arg_opt_str(args, &["q"]).ok_or("ocr_search 需要非空的 q 关键词")?;
    let terms: Vec<String> = split_query(q_raw)
        .into_iter()
        .map(|t| t.trim().to_lowercase())
        .filter(|t| !t.is_empty())
        .collect();
    if terms.is_empty() {
        return Err("ocr_search 需要非空的 q 关键词".into());
    }
    let lim = arg_usize_clamped(args, "limit", 0, MAX_LIMIT, DEFAULT_SEARCH_TOOL_LIMIT);
    let off = arg_usize_clamped(args, "offset", 0, usize::MAX, 0);

    let lib = sess.lib_mut()?;
    let filter = McpItemFilter::from_args(lib, args);
    if filter.is_empty_folder_scope() {
        return Ok(json!({
            "query": q_raw, "total": 0, "offset": off, "limit": lim, "returned": 0, "items": [],
        }));
    }

    let full_q_low = q_raw.to_lowercase();
    let mut hits: Vec<(bool, usize, i64, &ItemRecord, String)> = Vec::new();
    for (aid, text) in load_ocr_map(lib) {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Some(&idx) = lib.id_to_idx.get(&aid) else {
            continue;
        };
        let rec = &lib.records[idx];
        if !filter.matches(lib, rec) {
            continue;
        }
        let text_low = trimmed.to_lowercase();
        if !terms.iter().all(|t| text_low.contains(t.as_str())) {
            continue;
        }
        let exact_phrase = text_low.contains(&full_q_low);
        let occurrences: usize = terms
            .iter()
            .map(|t| text_low.matches(t.as_str()).count())
            .sum();
        hits.push((
            exact_phrase,
            occurrences,
            rec.btime.unwrap_or(0),
            rec,
            trimmed.to_string(),
        ));
    }

    hits.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then_with(|| b.1.cmp(&a.1))
            .then_with(|| b.2.cmp(&a.2))
            .then_with(|| a.3.id.cmp(&b.3.id))
    });

    let total = hits.len();
    let page_items: Vec<Value> = hits
        .into_iter()
        .skip(off)
        .take(lim)
        .map(|(_, _, _, rec, txt)| {
            json!({
                "id": rec.id,
                "name": rec.name,
                "ext": rec.ext.as_str(),
                "snippet": make_ocr_snippet(&txt, &terms[0], 240),
                "ocrText": truncate_chars(&txt, MAX_OCR_TEXT_CHARS),
                "item": rec.brief_value(),
            })
        })
        .collect();

    Ok(json!({
        "query": q_raw,
        "total": total,
        "offset": off,
        "limit": lim,
        "returned": page_items.len(),
        "items": page_items,
    }))
}

/// Unified OKLab/OKLCH perceptual color search serving both `color_similar` and `color_search`.
pub(crate) fn run_color_query(
    lib: &Library,
    args: &Map<String, Value>,
    as_search_alias: bool,
) -> Result<Value, String> {
    let exclude_id = arg_opt_str(args, &["item_id", "itemId"]);
    let target_rgb: [u8; 3] = if let Some(item_id) = exclude_id {
        let (_, rec) = check_visible_item(lib, item_id)?;
        rec.first_palette_color
            .or_else(|| rec.palettes.first().map(|p| p.0))
            .ok_or_else(|| format!("条目 {item_id} 没有提取调色板颜色"))?
    } else if let Some(cval) = args.get("color").or_else(|| args.get("hex")) {
        if let Some(s) = cval.as_str() {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                return Err("color_similar 需要目标颜色 color（如 #FF5500）或 item_id".into());
            }
            hex_to_rgb(trimmed)
                .ok_or_else(|| format!("无效的颜色格式：{trimmed:?}，请使用 #RRGGBB、#RGB 或 [r,g,b]"))?
        } else {
            value_to_rgb(cval)
                .ok_or_else(|| "color 必须是 #RRGGBB 字符串或 [r,g,b] 数组".to_string())?
        }
    } else {
        return Err("color_similar 需要提供 color 或 item_id".into());
    };

    let default_dist = if as_search_alias {
        DEFAULT_COLOR_SEARCH_TOLERANCE
    } else {
        DEFAULT_COLOR_SIMILAR_DIST
    };
    let max_dist_f64 = args
        .get("max_distance")
        .or_else(|| args.get("maxDistance"))
        .or_else(|| args.get("tolerance"))
        .and_then(|v| v.as_f64())
        .unwrap_or(default_dist);
    if !max_dist_f64.is_finite() || !(0.0..=2.0).contains(&max_dist_f64) {
        return Err(format!(
            "tolerance/max_distance 必须是 0.0..=2.0 范围内的有效数字（收到 {max_dist_f64}）"
        ));
    }
    let max_dist = max_dist_f64 as f32;
    let max_dist_sq = max_dist * max_dist;
    let default_lim = if as_search_alias {
        DEFAULT_SEARCH_TOOL_LIMIT
    } else {
        40
    };
    let lim = arg_usize_clamped(args, "limit", 0, MAX_LIMIT, default_lim);
    let off = arg_usize_clamped(args, "offset", 0, usize::MAX, 0);

    let target_lab = rgb_to_oklab(target_rgb);
    let target_lch = oklab_to_oklch(target_lab);
    let color_envelope = |total: usize, items: Vec<Value>| {
        json!({
            "color": rgb_hex_upper(target_rgb),
            "targetRgb": target_rgb,
            "targetHex": rgb_hex_lower(target_rgb),
            "colorBucket": color_bucket_of_rgb(Some(target_rgb)),
            "oklch": {"l": target_lch[0], "c": target_lch[1], "h": target_lch[2]},
            "tolerance": max_dist_f64,
            "maxDistance": max_dist,
            "total": total,
            "offset": off,
            "limit": lim,
            "returned": items.len(),
            "items": items,
        })
    };

    let filter = McpItemFilter::from_args(lib, args);
    if filter.is_empty_folder_scope() {
        return Ok(color_envelope(0, Vec::new()));
    }

    let mut hits: Vec<(f32, f32, [u8; 3], &ItemRecord)> = Vec::new();
    for rec in &lib.records {
        if exclude_id == Some(rec.id.as_str()) || !filter.matches(lib, rec) {
            continue;
        }
        let mut best: Option<(f32, f32, [u8; 3])> = None;
        if let Some(dom) = rec.first_palette_color {
            let dsq = oklab_dist_sq(rgb_to_oklab(dom), target_lab);
            if dsq <= max_dist_sq {
                best = Some((dsq, dsq, dom));
            }
        }
        for &(rgb, ratio_x100) in rec.palettes.iter() {
            let dsq = oklab_dist_sq(rgb_to_oklab(rgb), target_lab);
            if dsq <= max_dist_sq {
                let weight_penalty = (1.0 - (ratio_x100.min(10_000) as f32 / 10_000.0)) * 0.0005;
                let adj = dsq + weight_penalty;
                if best.is_none_or(|(cur_adj, _, _)| adj < cur_adj) {
                    best = Some((adj, dsq, rgb));
                }
            }
        }
        if let Some((adj_sq, raw_sq, matched_rgb)) = best {
            hits.push((raw_sq.sqrt(), adj_sq, matched_rgb, rec));
        }
    }

    hits.sort_by(|a, b| {
        a.0.total_cmp(&b.0)
            .then_with(|| a.1.total_cmp(&b.1))
            .then_with(|| b.3.btime.unwrap_or(0).cmp(&a.3.btime.unwrap_or(0)))
            .then_with(|| a.3.id.cmp(&b.3.id))
    });

    let total = hits.len();
    let items: Vec<Value> = hits
        .into_iter()
        .skip(off)
        .take(lim)
        .map(|(dist, _, matched_rgb, rec)| {
            let dist_rounded = ((dist as f64) * 10_000.0).round() / 10_000.0;
            let dominant_hex = rec.first_palette_color.map(rgb_hex_upper);
            let mut b = rec.brief_value();
            if let Some(o) = b.as_object_mut() {
                o.insert("distance".into(), json!(dist_rounded));
                o.insert("colorDistance".into(), json!(dist_rounded));
                o.insert("matchedColor".into(), json!(rgb_hex_upper(matched_rgb)));
                o.insert("matchedHex".into(), json!(rgb_hex_lower(matched_rgb)));
                o.insert("matchedRgb".into(), json!(matched_rgb));
                o.insert("dominantColor".into(), json!(dominant_hex));
            }
            b
        })
        .collect();

    Ok(color_envelope(total, items))
}

/// Unified people listing engine serving both `people_list` and `list_people`.
pub(crate) fn run_people_query(lib: &Library, args: &Map<String, Value>) -> Result<Value, String> {
    let q_low = arg_opt_str(args, &["q"]).map(str::to_lowercase);
    let include_hidden = arg_bool(args, &["include_hidden", "includeHidden"], false);
    let include_deleted = arg_bool(args, &["includeDeleted", "include_deleted"], false);
    let filter_person_id = arg_opt_str(args, &["person_id", "personId"]);
    let limit = arg_usize_clamped(args, "limit", 1, MAX_LIMIT, 100);

    struct PersonSummary {
        id: String,
        name: String,
        seq: i64,
        favorite: bool,
        hidden: bool,
        visible_idxs: Vec<usize>,
    }

    let mut summaries: Vec<PersonSummary> = Vec::new();
    if let Some(ref mtx) = lib.store {
        let (people_rows, by_person): (
            Vec<(String, String, i64, bool, bool)>,
            HashMap<String, Vec<String>>,
        ) = {
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let conn = store.conn();
            let mut prows = Vec::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT id, name, seq, favorite, hidden FROM people ORDER BY favorite DESC, seq ASC, id ASC",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        prows.push((
                            r.get::<_, String>(0).unwrap_or_default(),
                            r.get::<_, String>(1).unwrap_or_default(),
                            r.get::<_, i64>(2).unwrap_or(0),
                            r.get::<_, i64>(3).unwrap_or(0) != 0,
                            r.get::<_, i64>(4).unwrap_or(0) != 0,
                        ));
                    }
                }
            }
            let mut ap: HashMap<String, Vec<String>> = HashMap::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT asset_id, person_id FROM asset_people ORDER BY asset_id, person_id",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        if let (Ok(aid), Ok(pid)) = (r.get::<_, String>(0), r.get::<_, String>(1)) {
                            ap.entry(pid).or_default().push(aid);
                        }
                    }
                }
            }
            (prows, ap)
        };

        for (pid, name, seq, favorite, hidden) in people_rows {
            if (hidden && !include_hidden) || filter_person_id.is_some_and(|w| pid != w) {
                continue;
            }
            let mut vis = Vec::new();
            let mut seen = HashSet::new();
            if let Some(aids) = by_person.get(&pid) {
                for aid in aids {
                    if let Some(&idx) = lib.id_to_idx.get(aid) {
                        let rec = &lib.records[idx];
                        if !lib.is_rec_mcp_hidden(rec)
                            && (!rec.is_deleted || include_deleted)
                            && seen.insert(idx)
                        {
                            vis.push(idx);
                        }
                    }
                }
            }
            // ZERO-LEAK RULE: omit any person with zero MCP-visible assets.
            if vis.is_empty() {
                continue;
            }
            if let Some(ref ql) = q_low {
                if !name.to_lowercase().contains(ql.as_str())
                    && !pid.to_lowercase().contains(ql.as_str())
                {
                    continue;
                }
            }
            summaries.push(PersonSummary {
                id: pid,
                name,
                seq,
                favorite,
                hidden,
                visible_idxs: vis,
            });
        }
    } else {
        // Fallback for EagleLegacy in-memory people overlays.
        let mut by_name: HashMap<String, (String, Vec<usize>)> = HashMap::new();
        for (idx, rec) in lib.records.iter().enumerate() {
            if lib.is_rec_mcp_hidden(rec) || (rec.is_deleted && !include_deleted) {
                continue;
            }
            for pname in &rec.people {
                let trimmed = pname.trim();
                if trimmed.is_empty() || filter_person_id.is_some_and(|w| trimmed != w) {
                    continue;
                }
                let low = trimmed.to_lowercase();
                if q_low.as_deref().is_some_and(|ql| !low.contains(ql)) {
                    continue;
                }
                by_name
                    .entry(low)
                    .or_insert_with(|| (trimmed.to_string(), Vec::new()))
                    .1
                    .push(idx);
            }
        }
        for (seq_i, (_, (name, vis))) in by_name.into_iter().filter(|(_, (_, v))| !v.is_empty()).enumerate() {
            summaries.push(PersonSummary {
                id: name.clone(),
                name,
                seq: seq_i as i64 + 1,
                favorite: false,
                hidden: false,
                visible_idxs: vis,
            });
        }
    }

    for p in &mut summaries {
        p.visible_idxs.sort_by(|&a, &b| {
            let (ra, rb) = (&lib.records[a], &lib.records[b]);
            rb.star
                .unwrap_or(0)
                .cmp(&ra.star.unwrap_or(0))
                .then_with(|| rb.btime.unwrap_or(0).cmp(&ra.btime.unwrap_or(0)))
                .then_with(|| ra.id.cmp(&rb.id))
        });
    }
    summaries.sort_by(|a, b| {
        b.favorite
            .cmp(&a.favorite)
            .then_with(|| b.visible_idxs.len().cmp(&a.visible_idxs.len()))
            .then_with(|| a.seq.cmp(&b.seq))
            .then_with(|| a.name.cmp(&b.name))
    });

    let total = summaries.len();
    let people_json: Vec<Value> = summaries
        .into_iter()
        .take(limit)
        .map(|p| {
            let count = p.visible_idxs.len();
            let rep_id = lib.records[p.visible_idxs[0]].id.clone();
            let samples: Vec<String> = p
                .visible_idxs
                .iter()
                .take(5)
                .map(|&i| lib.records[i].id.clone())
                .collect();
            let mut obj = json!({
                "id": p.id,
                "name": p.name,
                "seq": p.seq,
                "favorite": p.favorite,
                "hidden": p.hidden,
                "assetCount": count,
                "visibleAssetCount": count,
                "count": count,
                "representativeItemId": rep_id,
                "sampleItemIds": samples,
            });
            if filter_person_id.is_some() {
                let all_ids: Vec<String> = p
                    .visible_idxs
                    .iter()
                    .take(200)
                    .map(|&i| lib.records[i].id.clone())
                    .collect();
                obj.as_object_mut()
                    .unwrap()
                    .insert("itemIds".into(), json!(all_ids));
            }
            obj
        })
        .collect();

    Ok(json!({
        "total": total,
        "returned": people_json.len(),
        "people": people_json,
    }))
}

pub(crate) fn tool_workflow_query(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let triage_filter = match arg_opt_str(args, &["triage"]) {
        None => None,
        Some(s) => match s.to_ascii_lowercase().as_str() {
            "pick" => Some("pick"),
            "reject" => Some("reject"),
            "none" => Some("none"),
            "all" => Some("all"),
            other => {
                return Err(format!(
                    "workflow_query.triage 仅支持 pick / reject / none / all（收到 {other:?}）"
                ));
            }
        },
    };
    let include_stacks = arg_bool(args, &["stacks"], true);
    let stack_id_filter = arg_opt_str(args, &["stackId", "stack_id"]).map(str::to_string);
    let lim = arg_usize_clamped(args, "limit", 0, MAX_LIMIT, DEFAULT_LIMIT);
    let off = arg_usize_clamped(args, "offset", 0, usize::MAX, 0);

    let lib = sess.lib_mut()?;
    let filter = McpItemFilter::from_args(lib, args);
    if filter.is_empty_folder_scope() {
        return Ok(json!({
            "triageFilter": triage_filter,
            "triageCounts": {"pick": 0, "reject": 0, "none": 0},
            "total": 0, "offset": off, "limit": lim, "returned": 0,
            "items": [], "stackCount": 0, "stacks": [],
        }));
    }

    let (mut pick_cnt, mut reject_cnt, mut none_cnt) = (0usize, 0usize, 0usize);
    let mut matched_recs: Vec<&ItemRecord> = Vec::new();
    for rec in &lib.records {
        if !filter.matches(lib, rec) {
            continue;
        }
        match rec.triage {
            1 => pick_cnt += 1,
            2 => reject_cnt += 1,
            _ => none_cnt += 1,
        }
        let include_item = match triage_filter {
            Some("pick") => rec.triage == 1,
            Some("reject") => rec.triage == 2,
            Some("none") => rec.triage == 0,
            Some("all") => true,
            None => rec.triage == 1 || rec.triage == 2,
            _ => false,
        };
        if include_item {
            matched_recs.push(rec);
        }
    }

    matched_recs.sort_by(|a, b| {
        a.triage
            .cmp(&b.triage)
            .then_with(|| b.btime.unwrap_or(0).cmp(&a.btime.unwrap_or(0)))
            .then_with(|| a.id.cmp(&b.id))
    });

    let total_items = matched_recs.len();
    let page_items: Vec<Value> = matched_recs
        .into_iter()
        .skip(off)
        .take(lim)
        .map(|rec| {
            let mut v = rec.brief_value();
            if let Some(obj) = v.as_object_mut() {
                obj.insert("triage".into(), json!(triage_label(rec.triage)));
            }
            v
        })
        .collect();

    let mut visible_stacks: Vec<Value> = Vec::new();
    if include_stacks {
        if let Some(ref mtx) = lib.store {
            let raw_stacks = {
                let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                store
                    .workflow_get_json("stacks")
                    .ok()
                    .and_then(|v| v.get("stacks").and_then(|s| s.as_array()).cloned())
                    .unwrap_or_default()
            };
            for st in raw_stacks {
                let sid = st.get("id").and_then(|v| v.as_str()).unwrap_or("");
                if stack_id_filter.as_deref().is_some_and(|w| sid != w) {
                    continue;
                }
                let vis_mids: Vec<String> = st
                    .get("memberIds")
                    .and_then(|v| v.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|x| x.as_str())
                    .filter(|aid| {
                        lib.id_to_idx
                            .get(*aid)
                            .is_some_and(|&idx| filter.matches(lib, &lib.records[idx]))
                    })
                    .map(str::to_string)
                    .collect();
                // ZERO-LEAK RULE: drop stack completely if 0 visible members remain.
                if vis_mids.is_empty() {
                    continue;
                }
                let raw_lead = st
                    .get("leadItemId")
                    .or_else(|| st.get("leadAssetId"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let safe_lead = if vis_mids.iter().any(|id| id == raw_lead) {
                    raw_lead.to_string()
                } else {
                    vis_mids[0].clone()
                };
                visible_stacks.push(json!({
                    "id": sid,
                    "name": st.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                    "leadItemId": safe_lead,
                    "memberCount": vis_mids.len(),
                    "memberIds": vis_mids,
                    "createdAtMs": st.get("createdAtMs").and_then(|v| v.as_i64()).unwrap_or(0),
                }));
            }
        }
    }

    Ok(json!({
        "triageFilter": triage_filter,
        "triageCounts": {"pick": pick_cnt, "reject": reject_cnt, "none": none_cnt},
        "total": total_items,
        "offset": off,
        "limit": lim,
        "returned": page_items.len(),
        "items": page_items,
        "stackCount": visible_stacks.len(),
        "stacks": visible_stacks,
    }))
}

pub(crate) fn run_library_health_check(lib: &Library) -> Result<Value, String> {
    if let Some(ref mtx) = lib.store {
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let rep = store.health_check().map_err(|e| e.to_string())?;
        let (vis_total, vis_alive, vis_missing) = lib.mcp_item_counts();
        // Redact orphanMediaSample paths to guarantee zero leakage of NO_MCP asset filenames.
        return Ok(json!({
            "ok": rep.ok,
            "libraryKind": lib.mode.wire_kind(),
            "schemaVersion": rep.schema_version,
            "quickCheckOk": rep.quick_check_ok,
            "quickCheckMessages": rep.quick_check_messages,
            "foreignKeyViolations": rep.foreign_key_violations,
            "visibleItemCount": vis_total,
            "visibleAliveCount": vis_alive,
            "visibleMissingCount": vis_missing,
            "orphanMediaCount": rep.orphan_media_count,
            "undoEntries": rep.undo_entries,
            "undoBytes": rep.undo_bytes,
            "dbSizeBytes": rep.db_size_bytes,
            "freelistBytes": rep.freelist_bytes,
            "ftsEnabled": rep.fts_enabled,
            "syncSafeMode": rep.sync_safe_mode,
            "hasSyncConflict": !rep.sync_conflict_files.is_empty(),
            "syncConflictCount": rep.sync_conflict_files.len(),
        }));
    }
    let st = lib.mcp_summary_stats();
    let visible_corrupt = filter_mcp_visible_corrupt(lib, &lib.corrupt);
    Ok(json!({
        "ok": visible_corrupt.is_empty(),
        "libraryKind": lib.mode.wire_kind(),
        "visibleItemCount": st.items,
        "visibleDeletedCount": st.deleted,
        "corruptCount": visible_corrupt.len(),
    }))
}

pub(crate) fn tool_search_items(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let lib = sess.lib_mut()?;
    let lim = arg_usize_clamped(args, "limit", 0, MAX_LIMIT, DEFAULT_LIMIT);
    let off = arg_usize_clamped(args, "offset", 0, usize::MAX, 0);
    let include_deleted = arg_bool(args, &["includeDeleted"], false);
    let deleted_only = arg_bool(args, &["deletedOnly"], false);
    let empty_page = || {
        Ok(ToolOutput::json(json!({
            "total": 0, "offset": off, "limit": lim, "returned": 0, "items": [],
        })))
    };

    let mut ids_vec: Option<Vec<String>> = args
        .get("ids")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect());

    if let Some(person_q) = arg_opt_str(args, &["person"]) {
        let p_ids =
            resolve_mcp_visible_person_item_ids(lib, person_q, include_deleted || deleted_only);
        if p_ids.is_empty() {
            return empty_page();
        }
        ids_vec = Some(match ids_vec {
            Some(prev) => prev.into_iter().filter(|id| p_ids.contains(id)).collect(),
            None => p_ids.into_iter().collect(),
        });
        if ids_vec.as_ref().is_some_and(Vec::is_empty) {
            return empty_page();
        }
    }

    let resolved_folder_id: Option<String> = match arg_opt_str(args, &["folder"]) {
        None => None,
        Some(raw_f) => {
            if lib.folder_nodes.contains_key(raw_f) {
                Some(raw_f.to_string())
            } else {
                let low = raw_f.to_lowercase();
                match lib
                    .mcp_visible_flat_folders()
                    .into_iter()
                    .find(|f| f.name.to_lowercase() == low)
                {
                    Some(f) => Some(f.id),
                    None => return empty_page(),
                }
            }
        }
    };

    let conds = args.get("conditions").filter(|v| !v.is_null());
    if let Some(c) = conds {
        validate_conditions(c).map_err(|e| format!("conditions 非法：{e}"))?;
    }
    let mut composed_q = arg_opt_str(args, &["q"]).unwrap_or("").to_string();
    for (key, prefix) in [("domain", "domain:"), ("representation", "rep:")] {
        if let Some(val) = arg_opt_str(args, &[key]) {
            if !composed_q.is_empty() {
                composed_q.push(' ');
            }
            composed_q.push_str(prefix);
            composed_q.push_str(val);
        }
    }
    let (rows, total) = lib.query(&QueryParams {
        folder: resolved_folder_id.as_deref(),
        tag: args.get("tag").and_then(|v| v.as_str()),
        ext: args.get("ext").and_then(|v| v.as_str()),
        q: (!composed_q.is_empty()).then_some(composed_q.as_str()),
        sort: args
            .get("sort")
            .and_then(|v| v.as_str())
            .unwrap_or("btime_desc"),
        offset: off,
        limit: Some(lim),
        include_deleted,
        deleted_only,
        untagged: arg_bool(args, &["untagged"], false),
        unfiled: arg_bool(args, &["unfiled"], false),
        missing: arg_bool(args, &["missing"], false),
        ids: ids_vec.as_deref(),
        conditions: conds,
        mcp_context: true,
        ..Default::default()
    });
    let items: Vec<Value> = rows
        .into_iter()
        .map(|r| {
            let mut v = r.brief_value();
            if let Some(o) = v.as_object_mut() {
                let (dom, repr, _sub, _gram, ckind) = r.effective_taxonomy();
                o.insert("domain".into(), json!(dom.key()));
                o.insert("representation".into(), json!(repr.key()));
                o.insert("compoundKind".into(), json!(ckind.key()));
                o.insert("compoundCount".into(), json!(r.compound_count));
                o.insert("traitNames".into(), json!(traits_to_names(r.effective_traits())));
            }
            v
        })
        .collect();
    Ok(ToolOutput::json(json!({
        "total": total,
        "offset": off,
        "limit": lim,
        "returned": items.len(),
        "items": items,
    })))
}

pub(crate) fn tool_item_get(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let iid = args.get("id").and_then(|v| v.as_str()).unwrap_or("");
    let include_thumb = arg_bool(args, &["include_thumbnail", "includeThumbnail"], false);
    let thumb_max_px = arg_u64(
        args,
        &["thumbnail_max_px", "thumbnailMaxPx"],
        DEFAULT_THUMB_MAX_PX as u64,
    ) as u32;

    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let (_, rec) = check_visible_item(lib, iid)?;
    let mut brief = rec.brief_value();
    let raw = if lib.mode == LibraryMode::EagleLegacy {
        load_item_raw(&lib.path, iid).unwrap_or_else(|| json!({}))
    } else {
        rec.to_raw_meta_value()
    };
    let full_ai = load_full_ai_meta_json(lib, iid, rec);
    if let Some(obj) = brief.as_object_mut() {
        let (dom, repr, subtype, grammar, ckind) = rec.effective_taxonomy();
        let traits = rec.effective_traits();
        obj.insert(
            "palettes".into(),
            raw.get("palettes").cloned().unwrap_or_else(|| json!([])),
        );
        obj.insert("meta".into(), raw);
        obj.insert("domain".into(), json!(dom.key()));
        obj.insert("domainCode".into(), json!(dom as u8));
        obj.insert("representation".into(), json!(repr.key()));
        obj.insert("representationCode".into(), json!(repr as u8));
        obj.insert("subtype".into(), json!(subtype.key()));
        obj.insert("cardGrammar".into(), json!(grammar.key()));
        obj.insert("compoundKind".into(), json!(ckind.key()));
        obj.insert("compoundCount".into(), json!(rec.compound_count));
        obj.insert("bundlePolicy".into(), json!(rec.bundle_policy));
        obj.insert("traitsBits".into(), json!(traits));
        obj.insert("traitNames".into(), json!(traits_to_names(traits)));
        if let Some(ai_val) = full_ai {
            obj.insert("aiMeta".into(), ai_val);
        }
        if let Some(ref mtx) = lib.store {
            if let Ok(guard) = mtx.lock() {
                if rec.compound_count > 0 || repr == AssetRepresentation::Compound {
                    if let Ok(members) = guard.load_asset_members(&rec.id) {
                        if !members.is_empty() {
                            let mem_json: Vec<Value> = members
                                .into_iter()
                                .map(|m| {
                                    json!({
                                        "id": m.id,
                                        "relPath": m.rel_path,
                                        "role": m.role,
                                        "isPrimary": m.is_primary,
                                        "sortOrder": m.sort_order,
                                        "frameIndex": m.frame_index,
                                        "weightValue": m.weight_value,
                                        "subLabel": m.sub_label,
                                        "ext": m.ext,
                                        "sizeBytes": m.size_bytes,
                                        "isMissing": m.is_missing,
                                    })
                                })
                                .collect();
                            obj.insert("members".into(), Value::Array(mem_json));
                        }
                    }
                }
                if repr == AssetRepresentation::Virtual
                    || repr == AssetRepresentation::Reference
                    || ckind == CompoundKind::ArchiveContainer
                {
                    if let Ok(Some(p)) = guard.load_asset_payload(&rec.id) {
                        obj.insert(
                            "payload".into(),
                            json!({
                                "payloadKind": p.payload_kind,
                                "schemaVersion": p.schema_version,
                                "mime": p.mime,
                                "bodyText": p.body_text,
                                "bodyJson": p.body_json,
                                "previewText": p.preview_text,
                                "updatedAtMs": p.updated_at_ms,
                            }),
                        );
                    }
                }
                if let Ok(Some(dm)) = guard.load_asset_domain_meta(&rec.id) {
                    obj.insert(
                        "domainMeta".into(),
                        json!({
                            "fontFamily": dm.font_family,
                            "fontSubfamily": dm.font_subfamily,
                            "fontStyleCls": dm.font_style_cls,
                            "fontLicense": dm.font_license,
                            "fontCjkMask": dm.font_cjk_mask,
                            "audioBpm": dm.audio_bpm,
                            "audioKey": dm.audio_key,
                            "audioLufs": dm.audio_lufs,
                            "audioUcsCat": dm.audio_ucs_cat,
                            "meshTriangles": dm.mesh_triangles,
                            "meshMaterials": dm.mesh_materials,
                            "pbrSlotsMask": dm.pbr_slots_mask,
                            "aigcArch": dm.aigc_arch,
                            "pageCount": dm.page_count,
                            "codeLang": dm.code_lang,
                        }),
                    );
                }
                // Bidirectional NO_MCP link privacy barrier: hide ANY link whose src OR dst is NO_MCP!
                if let Ok(links) = guard.load_asset_links(&rec.id) {
                    let is_vis = |id: &str| {
                        lib.id_to_idx
                            .get(id)
                            .is_some_and(|&i| !lib.is_rec_mcp_hidden(&lib.records[i]))
                    };
                    let safe_links: Vec<Value> = links
                        .into_iter()
                        .filter(|lk| is_vis(&lk.src_asset_id) && is_vis(&lk.dst_asset_id))
                        .map(|lk| {
                            json!({
                                "srcAssetId": lk.src_asset_id,
                                "dstAssetId": lk.dst_asset_id,
                                "linkKind": lk.link_kind,
                                "createdAtMs": lk.created_at_ms,
                            })
                        })
                        .collect();
                    if !safe_links.is_empty() {
                        obj.insert("links".into(), Value::Array(safe_links));
                    }
                }
            }
        }
        crate::mcp3::enrich_item_get_v10(lib, &state_dir, rec, obj);
    }
    if include_thumb {
        match load_item_thumbnail_base64(rec, thumb_max_px) {
            Ok(th) => {
                if let Some(obj) = brief.as_object_mut() {
                    obj.insert(
                        "thumbnail".into(),
                        json!({
                            "mimeType": th.mime_type,
                            "width": th.width,
                            "height": th.height,
                            "bytes": th.byte_len,
                        }),
                    );
                }
                return Ok(ToolOutput::with_image(brief, th.mime_type, th.base64_data));
            }
            Err(e) => {
                if let Some(obj) = brief.as_object_mut() {
                    obj.insert("thumbnailError".into(), json!(e));
                }
            }
        }
    }
    Ok(ToolOutput::json(brief))
}

pub(crate) fn tool_item_thumbnail(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let iid = args.get("id").and_then(|v| v.as_str()).unwrap_or("");
    let max_px = arg_u64(args, &["max_px", "maxPx"], DEFAULT_THUMB_MAX_PX as u64) as u32;
    let lib = sess.lib_mut()?;
    let (_, rec) = check_visible_item(lib, iid)?;
    let th = load_item_thumbnail_base64(rec, max_px)?;
    let info = json!({
        "id": rec.id,
        "name": rec.name,
        "ext": rec.ext.as_str(),
        "mimeType": th.mime_type,
        "width": th.width,
        "height": th.height,
        "bytes": th.byte_len,
    });
    Ok(ToolOutput::with_image(info, th.mime_type, th.base64_data))
}

pub(crate) fn tool_list_folders(sess: &mut Session) -> Result<ToolOutput, String> {
    let lib = sess.lib_mut()?;
    let sfs: Vec<Value> = lib
        .smart_folders
        .iter()
        .filter(|s| is_smart_folder_mcp_visible(lib, s))
        .map(|s| {
            json!({
                "id": s.get("id"),
                "name": s.get("name"),
                "icon": s.get("icon").and_then(|v| v.as_str()).unwrap_or(""),
                "conditions": s.get("conditions").cloned().unwrap_or_else(|| json!([])),
            })
        })
        .collect();
    Ok(ToolOutput::json(json!({
        "flat": lib.mcp_visible_flat_folders(),
        "tree": lib.mcp_visible_folders_tree(),
        "smartFolders": sfs,
    })))
}

pub(crate) fn tool_list_tags(sess: &mut Session) -> Result<ToolOutput, String> {
    let lib = sess.lib_mut()?;
    let (tags, counts_map) = lib.mcp_tags_summary();
    let counts: Vec<Value> = tags.iter().take(MAX_TAG_ROWS).cloned().collect();
    Ok(ToolOutput::json(json!({
        "tags": tags,
        "counts": counts,
        "total": counts_map.len(),
    })))
}

fn clip_duplicate_groups(rep: &mut Value, mode: &str, group_array_keys: &[&str]) {
    if let Some(obj) = rep.as_object_mut() {
        obj.insert("mode".into(), json!(mode));
        let g_arr = obj
            .get("groups")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        obj.insert("groupTotal".into(), json!(g_arr.len()));
        let clipped: Vec<Value> = g_arr
            .into_iter()
            .take(MAX_GROUPS)
            .map(|mut g| {
                if let Some(go) = g.as_object_mut() {
                    for k in group_array_keys {
                        if let Some(arr) = go.get_mut(*k).and_then(|v| v.as_array_mut()) {
                            arr.truncate(MAX_GROUP_ITEMS);
                        }
                    }
                }
                g
            })
            .collect();
        obj.insert("groups".into(), Value::Array(clipped));
    }
}

pub(crate) fn tool_duplicates(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let mode = arg_opt_str(args, &["mode"])
        .unwrap_or("exact")
        .to_lowercase();
    let state_dir_opt = sess.state_dir.clone();
    match mode.as_str() {
        "similar" => {
            let threshold_raw = args
                .get("threshold")
                .and_then(|v| v.as_i64())
                .unwrap_or(PHASH_DEFAULT_THRESHOLD as i64);
            if threshold_raw < 0 || threshold_raw > PHASH_MAX_THRESHOLD as i64 {
                return Err(format!(
                    "threshold 必须是 0..={} 的整数（收到 {threshold_raw}）",
                    PHASH_MAX_THRESHOLD
                ));
            }
            let min_size = arg_u64(args, &["minSize", "min_size"], 0);
            let lib = sess.lib_mut()?;
            let mut rep = serde_json::to_value(find_similar_duplicates_ex(
                lib,
                threshold_raw as u32,
                min_size,
                state_dir_opt.as_deref(),
                true,
            ))
            .unwrap();
            clip_duplicate_groups(
                &mut rep,
                "similar",
                &["items", "ids", "names", "paths", "sizes"],
            );
            Ok(ToolOutput::json(rep))
        }
        "exact" => {
            let min_size = arg_u64(args, &["minSize", "min_size"], 1024);
            let lib = sess.lib_mut()?;
            let mut rep =
                serde_json::to_value(find_duplicates_ex(lib, min_size, None, true)).unwrap();
            clip_duplicate_groups(&mut rep, "exact", &["items"]);
            Ok(ToolOutput::json(rep))
        }
        _ => Err(format!(
            "duplicates 仅支持 mode=exact 或 mode=similar（收到 {mode:?}）"
        )),
    }
}

pub(crate) fn tool_actions(sess: &Session) -> ToolOutput {
    let acts: Vec<Value> = list_actions()
        .into_iter()
        .filter(|a| {
            a.get("name")
                .and_then(|v| v.as_str())
                .is_none_or(|n| !is_mcp_restricted_action(n))
        })
        .collect();
    let mut notes = vec!["只读 action 由专用只读工具承担，不重复暴露".to_string()];
    if !sess.allow_write {
        notes.push("写操作未启用：启动 MCP 时加 --allow-write 才会出现写工具".into());
    }
    ToolOutput::json(json!({
        "actions": acts,
        "count": acts.len(),
        "writeEnabled": sess.allow_write,
        "notes": notes,
    }))
}

// ============================================================================
// MCP 2.5 Read-Only Tools: Multi-Library Discovery & Switching, Contact Sheet,
// GUI Reveal, and Video Bookmarks Reader
// ============================================================================

#[derive(Debug, Clone)]
struct DiscoveredLibrary {
    path: PathBuf,
    norm_key: String,
    name: Option<String>,
    library_id: Option<String>,
    library_kind: &'static str,
    exists: bool,
    writable: bool,
    has_sync_conflict: bool,
    cloud_provider: Option<String>,
    is_current: bool,
    is_running_in_gui: bool,
    is_pinned: bool,
    last_opened: Option<f64>,
    visible_item_count: Option<usize>,
    sources: Vec<&'static str>,
}

fn wire_kind_for_probe(kind: LibraryKind) -> &'static str {
    match kind {
        LibraryKind::TroveManaged => "trove_managed",
        LibraryKind::InPlace => "in_place",
        LibraryKind::EagleLegacy => "eagle_legacy",
        _ => "unknown",
    }
}

fn discover_known_libraries(sess: &Session) -> (Value, Vec<DiscoveredLibrary>) {
    let state_dir = sess.effective_state_dir();
    let discovery = read_discovery(&state_dir);
    let running_gui_path: Option<PathBuf> = discovery
        .as_ref()
        .and_then(|d| d.library_path.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);

    let mut entries: Vec<DiscoveredLibrary> = Vec::new();
    let mut by_key: HashMap<String, usize> = HashMap::new();

    let mut upsert = |raw_path: PathBuf,
                      source: &'static str,
                      hint_name: Option<String>,
                      hint_id: Option<String>,
                      pinned: bool,
                      last_opened: Option<f64>| {
        if raw_path.as_os_str().is_empty() {
            return;
        }
        let canon = fs::canonicalize(&raw_path).unwrap_or(raw_path);
        let nk = norm_path_str(&canon);
        if let Some(&idx) = by_key.get(&nk) {
            let e = &mut entries[idx];
            if !e.sources.contains(&source) {
                e.sources.push(source);
            }
            if e.name.is_none() {
                e.name = hint_name;
            }
            if e.library_id.is_none() {
                e.library_id = hint_id;
            }
            if pinned {
                e.is_pinned = true;
            }
            if let Some(lo) = last_opened {
                e.last_opened = Some(e.last_opened.map_or(lo, |cur| cur.max(lo)));
            }
            return;
        }

        let probe = probe_library(&canon, Some(&state_dir));
        let is_current = same_path(&canon, &sess.path);
        let is_running_in_gui = running_gui_path
            .as_ref()
            .is_some_and(|gp| same_path(&canon, gp));
        let name = probe
            .name
            .filter(|s| !s.trim().is_empty())
            .or(hint_name)
            .or_else(|| {
                canon
                    .file_name()
                    .and_then(|s| s.to_str())
                    .map(|s| s.to_string())
            });
        let visible_item_count = if is_current {
            sess.lib.as_ref().map(|l| l.mcp_item_counts().1)
        } else {
            None
        };
        let idx = entries.len();
        by_key.insert(nk.clone(), idx);
        entries.push(DiscoveredLibrary {
            path: canon,
            norm_key: nk,
            name,
            library_id: probe.library_id.or(hint_id),
            library_kind: wire_kind_for_probe(probe.library_kind),
            exists: probe.exists,
            writable: probe.writable,
            has_sync_conflict: probe.has_sync_conflict,
            cloud_provider: probe.cloud_provider,
            is_current,
            is_running_in_gui,
            is_pinned: pinned,
            last_opened,
            visible_item_count,
            sources: vec![source],
        });
    };

    // 1. Current active MCP session library
    upsert(sess.path.clone(), "current", None, None, false, None);

    // 2. Running TroveNative.app active library (`STATE_DIR/ingest-runtime.json`)
    if let Some(ref gp) = running_gui_path {
        upsert(gp.clone(), "running_gui", None, None, false, None);
    }

    // 3. Recent libraries (`STATE_DIR/recent-libraries.json`)
    if let Ok(raw) = fs::read(state_dir.join("recent-libraries.json")) {
        if let Ok(Value::Array(arr)) = serde_json::from_slice::<Value>(&raw) {
            for item in arr {
                let Some(p) = item
                    .get("path")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let name = item
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let lid = item
                    .get("libraryId")
                    .or_else(|| item.get("library_id"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let pinned = item
                    .get("isPinned")
                    .or_else(|| item.get("pinned"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let last_opened = item.get("lastOpened").and_then(|v| v.as_f64());
                upsert(PathBuf::from(p), "recent", name, lid, pinned, last_opened);
            }
        }
    }

    // 4. Registered In-Place roots (`STATE_DIR/inplace_registry.json`)
    if let Ok(raw) = fs::read(state_dir.join("inplace_registry.json")) {
        if let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(&raw) {
            if let Some(roots) = obj.get("roots").and_then(|v| v.as_array()) {
                for r in roots {
                    let p_opt = r
                        .get("abs_path")
                        .or_else(|| r.get("absPath"))
                        .or_else(|| r.get("norm_path"))
                        .or_else(|| r.get("normPath"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let Some(p) = p_opt else {
                        continue;
                    };
                    let lid = r
                        .get("library_id")
                        .or_else(|| r.get("libraryId"))
                        .and_then(|v| v.as_str())
                        .map(str::to_string);
                    let name = r
                        .get("name")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                    let ts_sec = r
                        .get("updated_at_ms")
                        .or_else(|| r.get("updatedAtMs"))
                        .and_then(|v| v.as_i64())
                        .filter(|&v| v > 0)
                        .map(|ms| ms as f64 / 1000.0);
                    upsert(PathBuf::from(p), "inplace_registry", name, lid, false, ts_sec);
                }
            }
        }
    }

    // 5. Stable library registry (`STATE_DIR/library_registry.json`)
    if let Ok(raw) = fs::read(state_dir.join("library_registry.json")) {
        if let Ok(parsed) = serde_json::from_slice::<Value>(&raw) {
            let arr = parsed
                .get("entries")
                .and_then(|v| v.as_array())
                .or_else(|| parsed.as_array());
            if let Some(list) = arr {
                for r in list {
                    let Some(p) = r
                        .get("path")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        continue;
                    };
                    let ts_sec = r
                        .get("updated_at_ms")
                        .and_then(|v| v.as_i64())
                        .filter(|&v| v > 0)
                        .map(|ms| ms as f64 / 1000.0);
                    upsert(PathBuf::from(p), "library_registry", None, None, false, ts_sec);
                }
            }
        }
    }

    // 6. Remembered last library (`STATE_DIR/library.txt`)
    if let Ok(txt) = fs::read_to_string(state_dir.join("library.txt")) {
        let p = txt.trim();
        if !p.is_empty() {
            upsert(PathBuf::from(p), "remembered", None, None, false, None);
        }
    }

    entries.sort_by(|a, b| {
        b.is_current
            .cmp(&a.is_current)
            .then_with(|| b.is_running_in_gui.cmp(&a.is_running_in_gui))
            .then_with(|| b.is_pinned.cmp(&a.is_pinned))
            .then_with(|| {
                b.last_opened
                    .unwrap_or(0.0)
                    .total_cmp(&a.last_opened.unwrap_or(0.0))
            })
            .then_with(|| a.norm_key.cmp(&b.norm_key))
    });

    let running_gui_info = match (&discovery, &running_gui_path) {
        (Some(d), gp) => json!({
            "running": true,
            "pid": d.pid,
            "host": d.host,
            "port": d.port,
            "authRequired": d.auth_required,
            "libraryPath": gp.as_ref().map(|p| p.to_string_lossy().into_owned()),
            "matchesCurrent": gp.as_ref().is_some_and(|p| same_path(p, &sess.path)),
        }),
        (None, _) => json!({
            "running": false,
            "libraryPath": Value::Null,
            "matchesCurrent": false,
        }),
    };

    (running_gui_info, entries)
}

pub(crate) fn tool_list_libraries(sess: &Session) -> Result<ToolOutput, String> {
    let (running_gui, discovered) = discover_known_libraries(sess);
    let libs_json: Vec<Value> = discovered
        .into_iter()
        .map(|d| {
            let mut obj = json!({
                "path": d.path.to_string_lossy(),
                "name": d.name,
                "libraryId": d.library_id,
                "libraryKind": d.library_kind,
                "exists": d.exists,
                "writable": d.writable,
                "hasSyncConflict": d.has_sync_conflict,
                "cloudProvider": d.cloud_provider,
                "isCurrent": d.is_current,
                "isRunningInGui": d.is_running_in_gui,
                "isPinned": d.is_pinned,
                "lastOpened": d.last_opened,
                "sources": d.sources,
            });
            if let Some(vis_cnt) = d.visible_item_count {
                obj.as_object_mut()
                    .unwrap()
                    .insert("visibleAliveCount".into(), json!(vis_cnt));
            }
            obj
        })
        .collect();

    Ok(ToolOutput::json(json!({
        "currentPath": sess.path.to_string_lossy(),
        "currentMode": sess.library_mode_label(),
        "runningGui": running_gui,
        "count": libs_json.len(),
        "libraries": libs_json,
    })))
}

pub(crate) fn tool_switch_library(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let want_path = arg_opt_str(args, &["path"]).map(PathBuf::from);
    let want_lib_id = arg_opt_str(args, &["library_id", "libraryId"]);
    let want_running = arg_bool(args, &["running"], false);
    let want_inplace = arg_bool(args, &["inplace"], false);

    let state_dir = sess.effective_state_dir();
    let target_raw: PathBuf = if let Some(p) = want_path {
        p
    } else if let Some(lid) = want_lib_id {
        let (_, discovered) = discover_known_libraries(sess);
        discovered
            .into_iter()
            .find(|d| d.library_id.as_deref() == Some(lid))
            .map(|d| d.path)
            .ok_or_else(|| format!("未找到 library_id 为 {lid:?} 的已知资源库（请先调用 list_libraries 查看）"))?
    } else if want_running {
        read_discovery(&state_dir)
            .and_then(|d| d.library_path)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .ok_or_else(|| "未检测到运行中的 TroveNative.app 活跃库（STATE_DIR/ingest-runtime.json 缺失）".to_string())?
    } else {
        return Err("switch_library 需要提供 path、library_id 或 running=true".into());
    };

    if !target_raw.is_absolute() {
        return Err(format!(
            "switch_library：资源库路径必须是绝对路径（收到 {:?}）",
            target_raw
        ));
    }
    if !target_raw.is_dir() {
        return Err(format!("switch_library：资源库目录不存在：{}", target_raw.display()));
    }

    let resolved = fs::canonicalize(&target_raw).unwrap_or(target_raw);
    let probed = probe_library(&resolved, Some(&state_dir));
    let probed_inplace = probed.library_kind == LibraryKind::InPlace;
    let is_valid = is_valid_library_dir(&resolved) || probed_inplace;

    if !is_valid {
        if !want_inplace {
            return Err(format!(
                "switch_library：不是有效的 Trove/Eagle/原位资源库（若需以原位模式打开普通目录，请显式传 inplace=true）：{}",
                resolved.display()
            ));
        }
        // Guard plain-directory inplace switching against mounting sensitive system/STATE_DIR trees.
        let dummy_lib = Path::new("/__trove_nonexistent_sentinel__");
        if let Some(reason) = forbidden_host_path_reason(&resolved, dummy_lib, &state_dir) {
            return Err(reason);
        }
    }

    let previous_path = sess.path.to_string_lossy().into_owned();
    let use_inplace = probed_inplace || (want_inplace && !is_valid_library_dir(&resolved));
    sess.switch_library(resolved.clone(), use_inplace)?;

    let mut summary = build_library_summary_value(sess.lib_mut()?);
    let rev = sess.local_rev;
    if let Some(obj) = summary.as_object_mut() {
        obj.insert("rev".into(), json!(rev));
    }
    let matches_running_gui = read_discovery(&state_dir)
        .and_then(|d| d.library_path)
        .filter(|s| !s.trim().is_empty())
        .is_some_and(|gp| same_path(Path::new(&gp), &sess.path));

    Ok(ToolOutput::json(json!({
        "switched": true,
        "previousPath": previous_path,
        "path": sess.path.to_string_lossy(),
        "mode": sess.library_mode_label(),
        "rev": rev,
        "name": summary.get("name").cloned().unwrap_or(Value::Null),
        "libraryKind": summary.get("libraryKind").cloned().unwrap_or(Value::Null),
        "libraryId": summary.get("libraryId").cloned().unwrap_or(Value::Null),
        "itemCount": summary.get("itemCount").cloned().unwrap_or(json!(0)),
        "aliveCount": summary.get("aliveCount").cloned().unwrap_or(json!(0)),
        "matchesRunningGui": matches_running_gui,
        "summary": summary,
    })))
}

pub(crate) fn tool_item_contact_sheet(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let raw_ids = parse_str_list_arg(args.get("ids"));
    let mut seen = HashSet::with_capacity(raw_ids.len());
    let mut unique_ids = Vec::with_capacity(raw_ids.len());
    for id in raw_ids {
        if seen.insert(id.clone()) {
            unique_ids.push(id);
        }
    }

    let sel_mode_raw = arg_opt_str(args, &["selection_mode", "selectionMode"])
        .unwrap_or("ordered")
        .to_ascii_lowercase();
    let use_dpp_hull = matches!(
        sel_mode_raw.as_str(),
        "dpp_convex_hull" | "convex_hull" | "dpp" | "hull"
    );
    let max_tiles = arg_u64(args, &["max_tiles", "maxTiles"], MAX_CONTACT_SHEET_ITEMS as u64)
        .clamp(1, MAX_CONTACT_SHEET_ITEMS as u64) as usize;

    let cols_opt = args
        .get("columns")
        .and_then(|v| v.as_i64())
        .map(|c| c.clamp(1, 4) as u32);
    let cell_size = arg_u64(args, &["cell_size", "cellSize"], DEFAULT_CELL_SIZE as u64) as u32;
    let fmt = arg_opt_str(args, &["format"])
        .unwrap_or("jpeg")
        .to_ascii_lowercase();
    let prefer_png = match fmt.as_str() {
        "jpeg" | "jpg" => false,
        "png" => true,
        other => {
            return Err(format!(
                "item_contact_sheet.format 仅支持 jpeg 或 png（收到 {other:?}）"
            ));
        }
    };

    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;

    let candidate_recs: Vec<&ItemRecord> = if !unique_ids.is_empty() {
        let cap = if use_dpp_hull { 200 } else { MAX_CONTACT_SHEET_ITEMS };
        if unique_ids.len() > cap {
            return Err(format!(
                "item_contact_sheet 需要 1..={cap} 个不重复条目 ID（收到 {}；超 16 项请传 selection_mode=\"dpp_convex_hull\"）",
                unique_ids.len()
            ));
        }
        let mut out = Vec::with_capacity(unique_ids.len());
        for iid in &unique_ids {
            // Strict NO_MCP zero-oracle barrier: identical error for missing & hidden items.
            let (_, rec) = check_visible_item(lib, iid)?;
            out.push(rec);
        }
        out
    } else if use_dpp_hull
        || arg_opt_str(args, &["folder", "tag", "q", "query"]).is_some()
    {
        let folder_raw = arg_opt_str(args, &["folder"]);
        let folder_id = if let Some(fr) = folder_raw {
            if lib.folder_nodes.contains_key(fr) {
                if !lib.is_folder_mcp_visible(fr) {
                    return Err("目标文件夹不可见或无匹配素材".into());
                }
                Some(fr.to_string())
            } else {
                let low = fr.to_lowercase();
                lib.mcp_visible_flat_folders()
                    .into_iter()
                    .find(|f| f.name.to_lowercase() == low)
                    .map(|f| f.id)
            }
        } else {
            None
        };
        let (rows, _) = lib.query(&QueryParams {
            folder: folder_id.as_deref(),
            tag: arg_opt_str(args, &["tag"]),
            q: arg_opt_str(args, &["q", "query"]),
            limit: Some(200),
            include_deleted: false,
            mcp_context: true,
            ..Default::default()
        });
        rows.into_iter()
            .filter(|r| !lib.is_rec_mcp_hidden(r) && !r.is_deleted)
            .collect()
    } else {
        return Err(format!(
            "item_contact_sheet 需要 1..={MAX_CONTACT_SHEET_ITEMS} 个不重复条目 ID（收到 0）"
        ));
    };

    if candidate_recs.is_empty() {
        return Err("item_contact_sheet 没有可拼板的可见条目".into());
    }

    let candidate_count = candidate_recs.len();
    let (recs, effective_sel_mode): (Vec<&ItemRecord>, &str) =
        if use_dpp_hull || candidate_recs.len() > max_tiles {
            let (idxs, mode_label) = crate::mcp3::select_dpp_convex_hull_indices(
                lib,
                &state_dir,
                &candidate_recs,
                max_tiles,
            );
            (idxs.into_iter().map(|i| candidate_recs[i]).collect(), mode_label)
        } else {
            (candidate_recs, "ordered")
        };

    let sheet = render_contact_sheet(&recs, cols_opt, cell_size, prefer_png)?;
    let mapping: Vec<Value> = sheet
        .tiles
        .iter()
        .zip(recs.iter())
        .map(|(tile, rec)| {
            json!({
                "index": tile.index,
                "label": tile.label,
                "id": rec.id,
                "name": rec.name,
                "ext": rec.ext.as_str(),
                "star": rec.star.unwrap_or(0),
                "triage": triage_label(rec.triage),
                "width": rec.width,
                "height": rec.height,
                "hasImage": tile.has_image,
            })
        })
        .collect();

    let payload = json!({
        "count": mapping.len(),
        "candidateCount": candidate_count,
        "selectionMode": effective_sel_mode,
        "columns": sheet.columns,
        "rows": sheet.rows,
        "cellSize": sheet.cell_size,
        "width": sheet.width,
        "height": sheet.height,
        "mimeType": sheet.mime_type,
        "bytes": sheet.byte_len,
        "mapping": mapping,
    });
    Ok(ToolOutput::with_image(payload, sheet.mime_type, sheet.base64_data))
}

pub(crate) fn tool_item_reveal_in_gui(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    let iid = arg_opt_str(args, &["id"]).unwrap_or("");
    let dry_run = arg_bool(args, &["dry_run"], false);
    let hook = sess.reveal_hook;

    let (id_owned, name_owned) = {
        let lib = sess.lib_mut()?;
        // Strict NO_MCP barrier BEFORE ever touching GUI / URL launcher (zero existence oracle).
        let (_, rec) = check_visible_item(lib, iid)?;
        (rec.id.clone(), rec.name.clone())
    };

    let url = format!("trove://item/{id_owned}");
    if dry_run {
        return Ok(ToolOutput::json(json!({
            "revealed": false,
            "dry_run": true,
            "id": id_owned,
            "name": name_owned,
            "url": url,
        })));
    }

    if let Some(cb) = hook {
        cb(&url)?;
    } else {
        #[cfg(target_os = "macos")]
        {
            let status = Command::new("/usr/bin/open")
                .arg(&url)
                .status()
                .map_err(|e| format!("无法调用本机 open 唤起 GUI：{e}"))?;
            if !status.success() {
                return Err(format!(
                    "唤起 TroveNative GUI 高亮失败（退出码 {:?}），请确认 TroveNative.app 已安装并注册 trove:// 协议",
                    status.code()
                ));
            }
        }
        #[cfg(not(target_os = "macos"))]
        {
            return Err("item_reveal_in_gui 仅在 macOS 本地桌面环境支持唤起 TroveNative.app".into());
        }
    }

    Ok(ToolOutput::json(json!({
        "revealed": true,
        "dry_run": false,
        "id": id_owned,
        "name": name_owned,
        "url": url,
    })))
}

/// Normalize persisted video bookmark JSON entries into a consistent shape aligned with
/// Swift `ExtendedMetadataStore` (`id`, `ts`, `timestampSeconds`, optional `endTs`/`endTimestampSeconds`,
/// `label`, `note`, `color`).
pub(crate) fn normalize_video_bookmark_entries(raw: Option<Value>) -> Vec<Value> {
    let Some(val) = raw else {
        return Vec::new();
    };
    let arr = val
        .as_array()
        .or_else(|| val.get("bookmarks").and_then(|v| v.as_array()))
        .cloned()
        .unwrap_or_default();
    let mut out: Vec<(f64, Value)> = Vec::with_capacity(arr.len());
    for (idx, entry) in arr.into_iter().enumerate() {
        let Some(obj) = entry.as_object() else {
            continue;
        };
        let ts = obj
            .get("timestampSeconds")
            .or_else(|| obj.get("ts"))
            .or_else(|| obj.get("time"))
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite() && *v >= 0.0)
            .unwrap_or(0.0);
        let end_ts = obj
            .get("endTimestampSeconds")
            .or_else(|| obj.get("endTs"))
            .or_else(|| obj.get("end_ts"))
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite() && *v > ts + 0.02);
        let bid = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("bm_{idx}"));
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
            .unwrap_or("amber")
            .to_string();
        let mut norm = json!({
            "id": bid,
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
        out.push((ts, norm));
    }
    out.sort_by(|a, b| a.0.total_cmp(&b.0));
    out.into_iter().map(|(_, v)| v).collect()
}

/// Load normalized video bookmarks for a ALREADY-VERIFIED MCP-visible item.
pub(crate) fn load_video_bookmarks_for_visible_item(
    lib: &Library,
    state_dir: &Path,
    rec: &ItemRecord,
) -> Value {
    let raw = if let Some(ref mtx) = lib.store {
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .load_video_bookmarks_for_asset(&rec.id)
            .ok()
            .flatten()
    } else {
        // Legacy `.library`: check out-of-library `STATE_DIR/video_bookmarks/<key>.json`
        let bm_dir = state_dir.join("video_bookmarks");
        let stable_k = stable_library_key_in(state_dir, &lib.path);
        let legacy_k = legacy_library_key(&lib.path, 16);
        let mut found = None;
        for key in [stable_k, legacy_k] {
            let p = bm_dir.join(format!("{key}.json"));
            if let Ok(bytes) = fs::read(&p) {
                if let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&bytes) {
                    if let Some(v) = map.get(&rec.id) {
                        found = Some(v.clone());
                        break;
                    }
                }
            }
        }
        found
    };
    let bookmarks = normalize_video_bookmark_entries(raw);
    json!({
        "id": rec.id,
        "name": rec.name,
        "count": bookmarks.len(),
        "bookmarks": bookmarks,
    })
}

pub(crate) fn tool_video_bookmarks_get(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    let iid = arg_opt_str(args, &["id", "asset_id", "assetId"]).unwrap_or("");
    let state_dir = sess.effective_state_dir();
    let lib = sess.lib_mut()?;
    let (_, rec) = check_visible_item(lib, iid)?;
    Ok(load_video_bookmarks_for_visible_item(lib, &state_dir, rec))
}
