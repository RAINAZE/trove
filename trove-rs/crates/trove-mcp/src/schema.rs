//! Declarative MCP 2.0 tool schema builders and cached derived-action lookup.
//!
//! Compact property constructors minimize static `serde_json::json!` codegen in
//! `libtrove_ffi.a` (`opt-level = "z"`), and `OnceLock` eliminates rebuilding
//! catalog `Value` descriptors on every derived write-tool call.

use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::OnceLock;
use trove_core::phash::{
    DEFAULT_THRESHOLD as PHASH_DEFAULT_THRESHOLD, MAX_THRESHOLD as PHASH_MAX_THRESHOLD,
};
use trove_write::actions::list_actions;

use crate::contact_sheet::{DEFAULT_CELL_SIZE, MAX_CELL_SIZE, MIN_CELL_SIZE};
use crate::privacy::is_mcp_restricted_action;
use crate::thumb::{DEFAULT_THUMB_MAX_PX, MAX_THUMB_PX};
use crate::{
    Toolset, DEFAULT_COLOR_SIMILAR_DIST, DEFAULT_SEMANTIC_LIMIT, MAX_LIMIT, MAX_SEMANTIC_LIMIT,
};

fn p_obj(ty: Option<&str>, desc: &str) -> Map<String, Value> {
    let mut m = Map::new();
    if let Some(t) = ty {
        m.insert("type".into(), Value::String(t.into()));
    }
    if !desc.is_empty() {
        m.insert("description".into(), Value::String(desc.into()));
    }
    m
}

fn p_str(desc: &str) -> Value {
    Value::Object(p_obj(Some("string"), desc))
}

fn p_str_enum(vals: &[&str], def: Option<&str>, desc: &str) -> Value {
    let mut m = p_obj(Some("string"), desc);
    m.insert("enum".into(), json!(vals));
    if let Some(d) = def {
        m.insert("default".into(), Value::String(d.into()));
    }
    Value::Object(m)
}

fn p_int(desc: &str) -> Value {
    Value::Object(p_obj(Some("integer"), desc))
}

fn p_int_spec(min: Option<i64>, max: Option<i64>, def: Option<i64>, desc: &str) -> Value {
    let mut m = p_obj(Some("integer"), desc);
    if let Some(v) = min {
        m.insert("minimum".into(), json!(v));
    }
    if let Some(v) = max {
        m.insert("maximum".into(), json!(v));
    }
    if let Some(v) = def {
        m.insert("default".into(), json!(v));
    }
    Value::Object(m)
}

fn p_num(desc: &str) -> Value {
    Value::Object(p_obj(Some("number"), desc))
}

fn p_num_spec(min: Option<f64>, max: Option<f64>, def: Option<f64>, desc: &str) -> Value {
    let mut m = p_obj(Some("number"), desc);
    if let Some(v) = min {
        m.insert("minimum".into(), json!(v));
    }
    if let Some(v) = max {
        m.insert("maximum".into(), json!(v));
    }
    if let Some(v) = def {
        m.insert("default".into(), json!(v));
    }
    Value::Object(m)
}

fn p_bool(def: Option<bool>, desc: &str) -> Value {
    let mut m = p_obj(Some("boolean"), desc);
    if let Some(v) = def {
        m.insert("default".into(), Value::Bool(v));
    }
    Value::Object(m)
}

fn p_arr(item_ty: Option<&str>, desc: &str) -> Value {
    let mut m = p_obj(Some("array"), desc);
    if let Some(it) = item_ty {
        m.insert("items".into(), json!({"type": it}));
    }
    Value::Object(m)
}

fn p_map(desc: &str) -> Value {
    Value::Object(p_obj(Some("object"), desc))
}

fn p_str_or_null(desc: &str) -> Value {
    let mut m = p_obj(None, desc);
    m.insert("type".into(), json!(["string", "null"]));
    Value::Object(m)
}

fn p_any(desc: &str) -> Value {
    Value::Object(p_obj(None, desc))
}

fn schema_props(entries: &[(&str, Value)], required: &[&str]) -> Value {
    let mut props = Map::with_capacity(entries.len());
    for (k, v) in entries {
        props.insert((*k).to_string(), v.clone());
    }
    json!({
        "type": "object",
        "properties": Value::Object(props),
        "required": required,
        "additionalProperties": false,
    })
}

fn tool_annotations(
    read_only: bool,
    destructive: bool,
    idempotent: bool,
    open_world: bool,
) -> Value {
    json!({
        "readOnlyHint": read_only,
        "destructiveHint": destructive,
        "idempotentHint": idempotent,
        "openWorldHint": open_world,
    })
}

fn tool_def(name: &str, desc: &str, input_schema: Value, annotations: Value) -> Value {
    let mut obj = json!({
        "name": name,
        "description": desc,
        "inputSchema": input_schema,
        "annotations": annotations,
    });
    if let Some(os) = crate::mcp3::output_schema_for_tool(name) {
        obj.as_object_mut()
            .unwrap()
            .insert("outputSchema".into(), os);
    }
    obj
}

fn annotations_for_action(action_name: &str, needs_write: bool) -> Value {
    if !needs_write {
        return tool_annotations(true, false, true, false);
    }
    let destructive = matches!(
        action_name,
        "folder.delete"
            | "tag.delete"
            | "smartfolder.delete"
            | "taggroup.delete"
            | "trash.move"
            | "trash.empty"
            | "dup.merge"
            | "snapshot.restore"
            | "conflict.resolve"
    );
    let idempotent = matches!(
        action_name,
        "folder.rename"
            | "folder.sort"
            | "folder.set_order_by"
            | "tag.set"
            | "taggroup.update"
            | "smartfolder.update"
            | "trash.restore"
            | "item.update"
            | "item.batch_update"
            | "missing.relink"
            | "xmp.sync"
    );
    tool_annotations(false, destructive, idempotent, false)
}

pub(crate) fn derived_name(action_name: &str) -> String {
    action_name.replace('.', "_")
}

/// Process-wide cached lookup table (`derived_mcp_name -> catalog ActionDef JSON`).
/// Avoids rebuilding all action `Value` descriptors on every derived RW tool call.
pub(crate) fn cached_derived_action(mcp_tool_name: &str) -> Option<&'static Value> {
    static BY_MCP: OnceLock<HashMap<String, Value>> = OnceLock::new();
    let map = BY_MCP.get_or_init(|| {
        let mut m = HashMap::new();
        for a in list_actions() {
            if let Some(n) = a.get("name").and_then(|v| v.as_str()) {
                m.insert(derived_name(n), a);
            }
        }
        m
    });
    map.get(mcp_tool_name)
}

fn json_type(type_str: &str) -> Map<String, Value> {
    let t = type_str.replace("|None", "");
    match t.trim() {
        "str" | "path" => p_obj(Some("string"), ""),
        "int" => p_obj(Some("integer"), ""),
        "float" => p_obj(Some("number"), ""),
        "bool" => p_obj(Some("boolean"), ""),
        "dict" => p_obj(Some("object"), ""),
        "list" | "list[list]" => p_obj(Some("array"), ""),
        "list[str]" => {
            let mut m = p_obj(Some("array"), "");
            m.insert("items".into(), json!({"type": "string"}));
            m
        }
        _ => Map::new(),
    }
}

fn action_schema(a: &Value) -> Value {
    let mut props = Map::new();
    let mut required = Vec::new();
    if let Some(pobj) = a.get("params").and_then(|v| v.as_object()) {
        for (k, spec) in pobj {
            let mut p = json_type(spec.get("type").and_then(|v| v.as_str()).unwrap_or(""));
            let doc = spec.get("doc").and_then(|v| v.as_str()).unwrap_or("");
            let full_doc = if let Some(def) = spec.get("default").filter(|v| !v.is_null()) {
                format!("{doc}（默认 {def}）").trim().to_string()
            } else {
                doc.to_string()
            };
            if !full_doc.is_empty() {
                p.insert("description".into(), json!(full_doc));
            }
            props.insert(k.clone(), Value::Object(p));
            if spec.get("required").and_then(|v| v.as_bool()).unwrap_or(false) {
                required.push(k.clone());
            }
        }
    }
    let needs_write = a.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false);
    if needs_write {
        props.insert(
            "dry_run".into(),
            p_bool(
                None,
                "True（默认）= 只预览 would_change，不写库；要真正写必须显式传 false",
            ),
        );
        props.insert(
            "if_match_rev".into(),
            p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写"),
        );
    }
    let mut out = json!({
        "type": "object",
        "properties": props,
        "required": required,
        "additionalProperties": false,
    });
    if let Some(ret) = a.get("returns").filter(|v| !v.is_null()) {
        out.as_object_mut()
            .unwrap()
            .insert("x-returns".into(), ret.clone());
    }
    out
}

pub fn build_tools(allow_write: bool) -> Vec<Value> {
    build_tools_for_toolset(allow_write, Toolset::Full)
}

fn tool_in_toolset(name: &str, toolset: Toolset) -> bool {
    match toolset {
        Toolset::Full => true,
        Toolset::Core => matches!(
            name,
            "list_libraries"
                | "switch_library"
                | "library_info"
                | "search_items"
                | "semantic_search"
                | "recipe_search"
                | "item_get"
                | "item_thumbnail"
                | "item_contact_sheet"
                | "item_reveal_in_gui"
                | "list_folders"
                | "list_tags"
                | "item_update"
                | "proposal_create"
                | "proposal_list"
                | "export_to_root"
                | "import_from_root"
                | "collect_url"
        ),
        Toolset::Curate => {
            tool_in_toolset(name, Toolset::Core)
                || matches!(
                    name,
                    "stats"
                        | "library_health_check"
                        | "ocr_search"
                        | "text_search"
                        | "color_similar"
                        | "people_list"
                        | "workflow_query"
                        | "duplicates"
                        | "prompt_render"
                        | "compound_members"
                        | "archive_inspect"
                        | "cluster_graph"
                        | "asset_refs"
                        | "asset_lineage_graph"
                        | "trails_query"
                        | "proposal_get"
                        | "proposal_cancel"
                        | "lease_acquire"
                        | "lease_renew"
                        | "lease_release"
                        | "lease_list"
                        | "job_status"
                        | "job_cancel"
                        | "export_bagit"
                        | "item_batch_update"
                        | "moodboard_create"
                        | "moodboard_update"
                        | "stack_create"
                        | "stack_update"
                        | "stack_dissolve"
                        | "video_bookmarks_get"
                        | "video_bookmarks_mutate"
                        | "folder_create"
                        | "tag_set"
                        | "trash_move"
                        | "trash_restore"
                        | "undo"
                        | "redo"
                )
        }
    }
}

pub fn build_tools_for_toolset(allow_write: bool, toolset: Toolset) -> Vec<Value> {
    let ro = tool_annotations(true, false, true, false);
    let empty_schema = schema_props(&[], &[]);
    let mut tools = vec![
        tool_def(
            "list_libraries",
            "发现当前 MCP 会话绑定库、运行中的 TroveNative.app 活跃库、最近打开库与已注册原位库及其状态（零隐私资产泄露）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "switch_library",
            "安全热切换当前 MCP 会话绑定的资源库（支持按 path / library_id 或 running=true 自动切到 GUI 活跃库），彻底根治多库 library_mismatch 并重新加载目标库 Private Vault / NO_MCP 隔离策略。",
            schema_props(
                &[
                    ("path", p_str("可选：目标 .trovelib / In-Place / Eagle .library 资源库绝对路径")),
                    ("library_id", p_str("可选：按 list_libraries 返回的 libraryId 切换")),
                    ("libraryId", p_str("library_id 的 camelCase 别名")),
                    ("running", p_bool(Some(false), "true = 自动切换到当前运行中 TroveNative.app 打开的资源库")),
                    ("inplace", p_bool(Some(false), "true = 允许将普通目录作为原位库打开")),
                ],
                &[],
            ),
            tool_annotations(true, false, true, false),
        ),
        tool_def(
            "library_info",
            "Trove 资源库概况：名称、路径、存储模式、条目数/存活数、文件夹数、智能文件夹、标签分组、标签与扩展名分布、缺失文件数（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "stats",
            "资源库统计面板：条目/回收站/无缩略图/调色板异常/有原文件/标签数/损坏条目（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "library_health_check",
            "执行资源库只读健康体检：SQLite quick_check 完整性、外键检查、schema 版本、缺失资产、云同步冲突检测（零隐私文件名泄露）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "search_items",
            "按查询语法、文件夹、标签、扩展名、人物或条件树搜索条目，返回 brief 行（含 id/name/尺寸/标签/审片状态/路径，严格过滤 mcp_visible=0）。",
            schema_props(
                &[
                    ("q", p_str("查询串（支持关键词、OCR、正文、AI Prompt、domain:/rep:/trait:/has:/compound:/font:/bpm:/tag:/ext:/person:/camera:/prompt:/star>= 等 DSL v3 语法）")),
                    ("domain", p_str("可选：按资产域筛选（visual_2d/motion_video/audio_sound/spatial_3d/creative_ai/typography/text_code/web_archive）")),
                    ("representation", p_str("可选：按存储形态筛选（atomic/compound/virtual/reference）")),
                    ("folder", p_str("文件夹 id 或可见显示名称")),
                    ("tag", p_str("")),
                    ("ext", p_str("")),
                    ("person", p_str("按人物姓名或 ID 筛选（隐私目录条目自动排除）")),
                    ("sort", p_str("")),
                    ("offset", p_int("")),
                    ("limit", p_int("")),
                    ("ids", p_arr(Some("string"), "")),
                    ("includeDeleted", p_bool(None, "")),
                    ("deletedOnly", p_bool(None, "")),
                    ("untagged", p_bool(None, "")),
                    ("unfiled", p_bool(None, "")),
                    ("missing", p_bool(None, "")),
                    ("conditions", p_arr(None, "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "item_get",
            "单条目完整信息：brief 字段 + 调色板 + 原始 metadata + 完整 AIGC 元数据（含 workflowJson 与 loras）；可选 include_thumbnail=true 附带 <=512px 多模态图像块。",
            schema_props(
                &[
                    ("id", p_str("条目 ID")),
                    ("include_thumbnail", p_bool(None, "是否随响应附带 <=512px Base64 缩略图（type: image）供视觉 Agent 直接看图")),
                    ("thumbnail_max_px", p_int_spec(Some(32), Some(MAX_THUMB_PX as i64), Some(DEFAULT_THUMB_MAX_PX as i64), "缩略图最长边像素（32..=512，默认 512）")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "item_thumbnail",
            "获取单条目的 <=512px 多模态 Base64 缩略图（type: image）供视觉 Agent 直接看图，严格遵守 NO_MCP 隔离。",
            schema_props(
                &[
                    ("id", p_str("条目 ID")),
                    ("max_px", p_int_spec(Some(32), Some(MAX_THUMB_PX as i64), Some(DEFAULT_THUMB_MAX_PX as i64), "缩略图最长边像素（32..=512，默认 512）")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "item_contact_sheet",
            "将 1..=16 个 MCP 可见资产拼接成带 #1..#N 角标的 4×4 缩略图拼板（支持 selection_mode=\"dpp_convex_hull\" 对最多 200 条候选或 folder/tag/q 范围自动执行 Cholesky DPP 16-图凸包精选），单次看图提速 10×；严格执行 NO_MCP 零泄漏过滤。",
            schema_props(
                &[
                    ("ids", p_arr(Some("string"), "要拼板的条目 ID 列表（ordered 模式 1..=16；dpp_convex_hull 模式支持最多 200 条候选）")),
                    ("selection_mode", p_str_enum(&["ordered", "dpp_convex_hull"], Some("ordered"), "选图策略：ordered（按序）或 dpp_convex_hull（Cholesky DPP 16-图视觉凸包代表选图）")),
                    ("selectionMode", p_str("selection_mode 的 camelCase 别名")),
                    ("max_tiles", p_int_spec(Some(1), Some(16), Some(16), "最大格子数（1..=16，默认 16）")),
                    ("maxTiles", p_int_spec(Some(1), Some(16), None, "max_tiles 的 camelCase 别名")),
                    ("folder", p_str("可选：省略 ids 时从该文件夹按 DPP 凸包精选 16 图")),
                    ("tag", p_str("可选：省略 ids 时按标签范围精选")),
                    ("q", p_str("可选：省略 ids 时按查询词范围精选")),
                    ("columns", p_int_spec(Some(1), Some(4), None, "可选列数（1..=4，默认按数量自适应，10..=16 项为 4 列）")),
                    ("cell_size", p_int_spec(Some(MIN_CELL_SIZE as i64), Some(MAX_CELL_SIZE as i64), Some(DEFAULT_CELL_SIZE as i64), "单个格子的边长像素（64..=384，默认 256）")),
                    ("cellSize", p_int_spec(Some(MIN_CELL_SIZE as i64), Some(MAX_CELL_SIZE as i64), None, "cell_size 的 camelCase 别名")),
                    ("format", p_str_enum(&["jpeg", "png"], Some("jpeg"), "拼板输出格式：jpeg（默认，体积小）或 png")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "item_reveal_in_gui",
            "经 NO_MCP 隔离校验后，通过本地 URL Scheme（trove://item/<id>）在运行中的 TroveNative.app 窗口高亮并定位该资产，绝不泄露私密资产。",
            schema_props(
                &[
                    ("id", p_str("要高亮定位的条目 ID")),
                    ("dry_run", p_bool(Some(false), "true = 仅校验可见性并返回 trove:// URL，不唤起本机 GUI（默认 false）")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "ocr_search",
            "直接查询本地 OCR 索引（catalog.sqlite asset_ocr / 内存投影），支持多词元与文件夹/标签/扩展名过滤，无需 GUI 运行，严格遵守 MCP 隐私隔离。",
            schema_props(
                &[
                    ("q", p_str("OCR 关键词（空格分隔多词元，全部命中才返回）")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("可选：限定标签名")),
                    ("ext", p_str("可选：限定扩展名")),
                    ("includeDeleted", p_bool(None, "是否包含回收站（默认 false）")),
                    ("offset", p_int("分页偏移（默认 0）")),
                    ("limit", p_int("最多返回条数（默认 50，上限 500）")),
                ],
                &["q"],
            ),
            ro.clone(),
        ),
        tool_def(
            "workflow_query",
            "按审片状态（triage: pick/reject/none/all）与叠放组（stacks）检索工作流数据，严格过滤 mcp_visible=0 资产与叠放组。",
            schema_props(
                &[
                    ("triage", p_str_enum(&["pick", "reject", "none", "all"], None, "可选：按审片状态筛选（pick=精选 / reject=淘汰 / none=未标记 / all=全部）")),
                    ("stacks", p_bool(Some(true), "是否返回叠放组列表（默认 true）")),
                    ("stackId", p_str("可选：按指定叠放组 ID 筛选")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("可选：限定标签名")),
                    ("includeDeleted", p_bool(None, "是否包含回收站（默认 false）")),
                    ("offset", p_int("分页偏移（默认 0）")),
                    ("limit", p_int("最多返回条数（默认 120，上限 500）")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "semantic_search",
            "统一三层跨模态语义检索：支持直连只读本地 VecIndex/Swift 向量 + RRF + DPP（vector / similar_to_id）、视觉配方 mode=\"recipe\"（正负权重）、SNN+Leiden 聚类 mode=\"cluster\"、视频关键帧 scope=\"keyframes\"、实时 loopback 桥接当前语义模型 及 FTS5/OCR 词法回退；全程强制 NO_MCP 双重零泄漏隔离。",
            schema_props(
                &[
                    ("mode", p_str_enum(&["auto", "recipe", "cluster"], Some("auto"), "可选模式：auto（默认）/ recipe（正负权视觉配方）/ cluster（语义聚类）")),
                    ("scope", p_str_enum(&["assets", "keyframes"], Some("assets"), "检索范围：assets（默认）或 keyframes（视频关键帧镜头）")),
                    ("q", p_str("自然语言查询或词法混合查询（与 query 等价）")),
                    ("query", p_str("q 的别名：自然语言视觉描述（支持中英文）")),
                    ("negative_query", p_str("可选：负向排除词（用于实时 GUI 语义桥接）")),
                    ("negativeQuery", p_str("negative_query 的 camelCase 别名")),
                    ("vector", p_arr(Some("number"), "可选浮点查询向量（直连本地 VecIndex / 向量索引）")),
                    ("similar_to_id", p_str("可选参照条目 ID：复用该条目向量查找语义最相似资产")),
                    ("positive_ids", p_arr(Some("string"), "mode=recipe 时的正向参考条目 ID 列表")),
                    ("negative_ids", p_arr(Some("string"), "mode=recipe 时的负向概念排除条目 ID 列表")),
                    ("dpp_mode", p_str_enum(&["diversify", "warburg", "convex_hull"], None, "可选 Cholesky DPP 多样性重排模式")),
                    ("folder", p_str("限定文件夹 id 或名字")),
                    ("tag", p_str("限定标签")),
                    ("ext", p_str("限定扩展名")),
                    ("limit", p_int_spec(Some(1), Some(MAX_SEMANTIC_LIMIT as i64), Some(DEFAULT_SEMANTIC_LIMIT as i64), "")),
                    ("min_score", p_num("最低相似度/RRF 分数阈值")),
                    ("rrf_k", p_num_spec(None, None, Some(60.0), "")),
                    ("vec_weight", p_num_spec(None, None, Some(1.0), "")),
                    ("fts_weight", p_num_spec(None, None, Some(1.0), "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "color_similar",
            "基于感知均匀 OKLab/OKLCH 色彩空间按目标色（#RRGGBB/#RGB/[r,g,b]）或参照条目 ID 检索主色/调色板最接近的素材（兼支持别名 color_search），严格过滤 NO_MCP。",
            schema_props(
                &[
                    ("color", p_any("目标颜色：HEX 字符串如 \"#FF5500\" / \"#F50\" 或 [r,g,b] 数组")),
                    ("hex", p_str("color 的 HEX 字符串别名")),
                    ("item_id", p_str("可选参照条目 ID（取其主色作为目标色）")),
                    ("max_distance", p_num_spec(Some(0.0), Some(2.0), Some(DEFAULT_COLOR_SIMILAR_DIST), "OKLab 欧氏距离上限（默认 0.25，越小越严格）")),
                    ("tolerance", p_num_spec(Some(0.0), Some(2.0), None, "max_distance 的别名（0.0..=2.0）")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("")),
                    ("ext", p_str("")),
                    ("includeDeleted", p_bool(None, "是否包含回收站（默认 false）")),
                    ("offset", p_int("分页偏移（默认 0）")),
                    ("limit", p_int_spec(Some(1), Some(MAX_LIMIT as i64), Some(40), "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "people_list",
            "读取资源库人物表（people / asset_people 及 Eagle 内存覆盖层）与可见资产出现统计（兼支持别名 list_people），严格剔除 NO_MCP 受保护资产与仅存在于私密目录中的人物。",
            schema_props(
                &[
                    ("q", p_str("可选：按人物名称或 ID 子串过滤")),
                    ("include_hidden", p_bool(Some(false), "是否包含用户标记隐藏的人物（仍严格遵守 NO_MCP）")),
                    ("includeHidden", p_bool(None, "include_hidden 的 camelCase 别名")),
                    ("includeDeleted", p_bool(Some(false), "是否计入回收站中的可见资产（默认 false）")),
                    ("person_id", p_str("可选：指定人物 ID，附带其 MCP 可见的条目 ID 列表")),
                    ("limit", p_int_spec(Some(1), Some(MAX_LIMIT as i64), Some(100), "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "list_folders",
            "文件夹：扁平清单（含层级路径与计数）、树、智能文件夹（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "list_tags",
            "标签清单与全库标签计数（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "duplicates",
            "重复文件与视觉相似图片分组（exact 按大小+前缀+SHA-1 精确查重；similar 按 64-bit dHash 感知哈希汉明距离近似查重，严格遵守 MCP 隐私隔离）。",
            schema_props(
                &[
                    ("mode", p_str_enum(&["exact", "similar"], Some("exact"), "查重模式：exact（精确字节哈希）或 similar（64-bit dHash 视觉近似）")),
                    ("threshold", p_int_spec(Some(0), Some(PHASH_MAX_THRESHOLD as i64), Some(PHASH_DEFAULT_THRESHOLD as i64), "similar 模式的汉明距离阈值（0..=7，默认 3；越小越严格）")),
                    ("minSize", p_int("参与查重的最小文件字节数（exact 默认 1024，similar 默认 0）")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "prompt_render",
            "读取轻量 Prompt 模板虚拟资产并按 vars 填充 {{var}} 占位符（只读，严格遵守 NO_MCP 隔离，零存在性预言机）。",
            schema_props(
                &[
                    ("id", p_str("Prompt 模板虚拟资产 ID")),
                    ("vars", p_map("可选变量键值映射，用于替换模板中的 {{var}}")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "text_search",
            "跨文本正文（asset_text_content：文档/代码/音频转写/字幕/归档目录）、轻量虚拟资产正文与 OCR 索引的统一全文检索（严格过滤 NO_MCP，返回时间戳与摘要片段）。",
            schema_props(
                &[
                    ("q", p_str("搜索关键词（支持中英文与短词）")),
                    ("source_kind", p_str("可选来源限定：document / code / transcript / subtitle / archive_names / payload / ocr")),
                    ("domain", p_str("可选资产域筛选")),
                    ("folder", p_str("可选文件夹 ID 或名称")),
                    ("tag", p_str("可选标签名")),
                    ("includeDeleted", p_bool(Some(false), "")),
                    ("offset", p_int_spec(None, None, Some(0), "")),
                    ("limit", p_int_spec(None, Some(MAX_LIMIT as i64), Some(50), "")),
                ],
                &["q"],
            ),
            ro.clone(),
        ),
        tool_def(
            "compound_members",
            "读取复合资产包（RAW+JPG / 图像序列 / PBR 材质集 / 字体家族等）的全部成员列表与角色信息（只读，严格遵守 NO_MCP 隔离）。",
            schema_props(&[("id", p_str("复合资产主条目 ID"))], &["id"]),
            ro.clone(),
        ),
        tool_def(
            "archive_inspect",
            "只读检视归档包（ZIP/7z/RAR 等）已索引的目录清单与条目列表，绝不向磁盘解压任何文件（严格遵守 NO_MCP 隔离）。",
            schema_props(
                &[
                    ("id", p_str("归档资产条目 ID")),
                    ("q", p_str("可选：按归档内路径关键词过滤")),
                    ("limit", p_int_spec(None, Some(1000), Some(200), "")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "recipe_search",
            "正负权重视觉配方检索（VecIndex v2 正交 QR 零空间概念擦除 + 多模态 MaxSim 防均值坍缩 + 可选 Cholesky DPP），严格遵守 NO_MCP 隔离。",
            schema_props(
                &[
                    ("positive_ids", p_arr(Some("string"), "正向参考条目 ID 列表（权重 +1.0）")),
                    ("negative_ids", p_arr(Some("string"), "负向排除条目 ID 列表（权重 -1.0）")),
                    ("terms", p_arr(Some("object"), "自定义带权配方项 [{id, weight}]")),
                    ("recipe_mode", p_str_enum(&["orthogonal", "linear"], Some("linear"), "配方合成模式：orthogonal（QR 正交消去）或 linear")),
                    ("dpp_mode", p_str_enum(&["diversify", "warburg", "convex_hull"], None, "可选 Cholesky DPP 重排模式")),
                    ("exclude_seeds", p_bool(Some(true), "是否排除种子条目本身（默认 true）")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("可选：限定标签")),
                    ("ext", p_str("可选：限定扩展名")),
                    ("limit", p_int_spec(Some(1), Some(200), Some(30), "返回上限（默认 30）")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "cluster_graph",
            "基于纯 Rust VecIndex v2 的确定性 SNN + 加权 Leiden 图聚类（自动按视觉/语义主题分簇并返回代表中心项），严格过滤 NO_MCP。",
            schema_props(
                &[
                    ("ids", p_arr(Some("string"), "可选：限定聚类的条目 ID 集合（省略则聚类当前可见范围）")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("可选：限定标签")),
                    ("ext", p_str("可选：限定扩展名")),
                    ("knn_k", p_int_spec(Some(2), Some(64), Some(16), "kNN 邻居数（2..=64，默认 16）")),
                    ("min_cosine", p_num_spec(Some(0.0), Some(0.99), Some(0.55), "连边最小余弦相似度（默认 0.55）")),
                    ("resolution", p_num_spec(Some(0.1), Some(10.0), Some(1.0), "Leiden 模块度分辨率 gamma（默认 1.0）")),
                    ("max_clusters", p_int_spec(Some(1), Some(512), Some(64), "最大输出簇数（默认 64）")),
                    ("min_cluster_size", p_int_spec(Some(2), Some(100), Some(2), "最小簇成员数（默认 2）")),
                    ("use_snn", p_bool(Some(true), "是否启用 SNN 互近邻去 hubness（默认 true）")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "asset_refs",
            "查询指定资产的外部反链（asset_refs：Obsidian/Figma/Blender/Xcode）与全库出现位置（appearances：情绪板/轨迹/连线），或按 target_uri 反查引用资产，严格遵守 NO_MCP 隔离。",
            schema_props(
                &[
                    ("id", p_str("可选：资产条目 ID")),
                    ("target_uri", p_str("可选：按外部文档 URI 反查引用它的可见资产")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "asset_lineage_graph",
            "从指定资产出发执行 1..=3 跳双向谱系遍历（asset_links + asset_refs + 版本链计数），严格双向过滤 NO_MCP 节点与边。",
            schema_props(
                &[
                    ("id", p_str("起始种子资产 ID")),
                    ("depth", p_int_spec(Some(1), Some(3), Some(2), "遍历跳数（1..=3，默认 2）")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "trails_query",
            "读取当前资源库的可分支视觉探索轨迹（visual_trails 摘要列表，或传 trail_id 读取完整 trail_steps 树，自动剔除 NO_MCP 节点）。",
            schema_props(
                &[
                    ("trail_id", p_str("可选：指定轨迹 ID 返回完整分支步骤详情")),
                    ("id", p_str("trail_id 的别名")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "proposal_list",
            "查看库外 agent-sandbox 中的 Agent 提案队列（pending / approved / rejected / cancelled），零污染主库。",
            schema_props(
                &[
                    ("status", p_str_enum(&["all", "pending", "approved", "rejected", "cancelled"], Some("all"), "按状态过滤")),
                    ("limit", p_int_spec(Some(1), Some(200), Some(50), "返回上限")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "proposal_get",
            "读取单条 Agent 提案的完整操作列表与 Before/After 视觉 Diff 详情。",
            schema_props(&[("proposal_id", p_str("提案 ID"))], &["proposal_id"]),
            ro.clone(),
        ),
        tool_def(
            "lease_list",
            "查看库外 agent-sandbox 当前活跃的 120s 人类优先策展软租约列表。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "job_status",
            "查询异步长任务（progressToken / async:true）的执行进度与结果。",
            schema_props(&[("job_id", p_str("可选：任务 ID；省略则列出最近任务"))], &[]),
            ro.clone(),
        ),
        tool_def(
            "job_cancel",
            "通过原子取消标志立即取消正在运行的异步任务。",
            schema_props(&[("job_id", p_str("要取消的异步任务 ID"))], &["job_id"]),
            tool_annotations(false, false, true, false),
        ),
        tool_def(
            "actions",
            "领域 action 注册表（与 CLI / HTTP 同一份定义，已过滤 MCP 受限管理动作）。",
            empty_schema,
            ro,
        ),
    ];

    if allow_write {
        let rw_non_dest = tool_annotations(false, false, false, false);
        tools.push(tool_def(
            "item_update",
            "[action item.update · 写库操作] 通用安全资产元数据更新（支持 id/iid/ids/patch、star/annotation/url/tags/tags_add/tags_remove/folders/folders_add/folders_remove/name/triage/is_deleted）。默认 dry_run=true 预览变更，传 false 落盘并写入 SQLite 真 Undo/Redo 或 SHA-256 撤销日志；严格拒绝修改 mcp_visible=0 资产、归入 mcp_visible=0 文件夹及原位物理目录虚映射。",
            schema_props(
                &[
                    ("id", p_str("单个目标条目 ID（与 iid / ids 任选其一）")),
                    ("iid", p_str("id 的兼容别名")),
                    ("ids", p_arr(Some("string"), "批量目标条目 ID 列表")),
                    ("patch", p_map("可选：嵌套更新字段对象")),
                    ("name", p_str("新显示标题（In-Place 仅改显示标题 alias，不动磁盘文件）")),
                    ("star", p_int_spec(Some(0), Some(5), None, "星级评分 0..=5")),
                    ("triage", p_any("审片状态：\"pick\" | \"reject\" | \"none\" 或整数 0..=2（仅原生 .trovelib / In-Place）")),
                    ("annotation", p_str_or_null("备注文本（null 或空串清除）")),
                    ("url", p_str_or_null("来源 URL（null 或空串清除）")),
                    ("is_deleted", p_bool(None, "回收站/隐藏状态")),
                    ("isDeleted", p_bool(None, "is_deleted 的 camelCase 别名")),
                    ("tags", p_arr(Some("string"), "全量替换标签列表")),
                    ("tags_add", p_arr(Some("string"), "增量添加标签")),
                    ("tags_remove", p_arr(Some("string"), "增量移除标签")),
                    ("addTags", p_arr(Some("string"), "tags_add 别名")),
                    ("removeTags", p_arr(Some("string"), "tags_remove 别名")),
                    ("folders", p_arr(Some("string"), "全量替换文件夹 ID 列表（拒绝隐藏文件夹与原位物理目录）")),
                    ("folders_add", p_arr(Some("string"), "增量归入文件夹 ID 列表（拒绝隐藏文件夹与原位物理目录）")),
                    ("folders_remove", p_arr(Some("string"), "增量移出文件夹 ID 列表")),
                    ("addFolders", p_arr(Some("string"), "folders_add 别名")),
                    ("removeFolders", p_arr(Some("string"), "folders_remove 别名")),
                    ("dry_run", p_bool(Some(true), "true（默认）= 仅预览 would_change 不落盘；false = 真实提交并记录可撤销历史")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                    ("ifMatchRev", p_int("if_match_rev 的 camelCase 别名")),
                    ("journal_dir", p_str("可选：Eagle Legacy 模式撤销日志目录")),
                    ("force", p_bool(Some(false), "跳过 Eagle 占用守卫（默认 false）")),
                ],
                &[],
            ),
            annotations_for_action("item.update", true),
        ));

        for a in list_actions() {
            if !a.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false) {
                continue;
            }
            let aname = a["name"].as_str().unwrap_or("");
            if is_mcp_restricted_action(aname) || aname == "item.update" {
                continue;
            }
            let doc = a["doc"].as_str().unwrap_or("");
            tools.push(tool_def(
                &derived_name(aname),
                &format!("[action {aname} · 写库操作] {doc}默认 dry_run=true，传 false 才落盘。"),
                action_schema(&a),
                annotations_for_action(aname, true),
            ));
        }

        tools.push(tool_def(
            "moodboard_create",
            "[原生工作流 · 写库操作] 创建情绪板并自动排布节点（仅 .trovelib / 原位库；严格遵守 NO_MCP，默认 dry_run=true）。",
            schema_props(
                &[
                    ("name", p_str("情绪板名称")),
                    ("item_ids", p_arr(Some("string"), "可选：要自动网格排布的条目 ID 列表")),
                    ("nodes", p_arr(Some("object"), "可选：显式节点数组 [{item_id, x, y, w, h, note, kind}]")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &["name"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "moodboard_update",
            "[原生工作流 · 写库操作] 更新已有情绪板（改名、追加/移除可见节点或替换可见节点布局，自动无损保留私密 NO_MCP 节点，支持 SQLite Undo/Redo，默认 dry_run=true）。",
            schema_props(
                &[
                    ("id", p_str("情绪板 ID（与 board_id 任选其一）")),
                    ("board_id", p_str("id 的别名")),
                    ("name", p_str("可选：新情绪板名称")),
                    ("add_item_ids", p_arr(Some("string"), "可选：追加自动排布的条目 ID 列表")),
                    ("addItemIds", p_arr(Some("string"), "add_item_ids 的 camelCase 别名")),
                    ("add_nodes", p_arr(Some("object"), "可选：追加显式节点数组 [{item_id, x, y, w, h, note, kind}]")),
                    ("addNodes", p_arr(Some("object"), "add_nodes 的 camelCase 别名")),
                    ("remove_node_ids", p_arr(Some("string"), "可选：按节点 ID 移除节点")),
                    ("removeNodeIds", p_arr(Some("string"), "remove_node_ids 的 camelCase 别名")),
                    ("remove_item_ids", p_arr(Some("string"), "可选：按条目 ID 移除节点")),
                    ("removeItemIds", p_arr(Some("string"), "remove_item_ids 的 camelCase 别名")),
                    ("nodes", p_arr(Some("object"), "可选：全量替换可见节点数组")),
                    ("canvas_state", p_map("可选：画布状态 JSON 对象")),
                    ("canvasState", p_map("canvas_state 的 camelCase 别名")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &[],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "stack_create",
            "[原生工作流 · 写库操作] 将 2 个以上素材归入同一叠放组（仅 .trovelib / 原位库；严格遵守 NO_MCP，默认 dry_run=true）。",
            schema_props(
                &[
                    ("ids", p_arr(Some("string"), "成员条目 ID 列表（至少 2 条）")),
                    ("name", p_str("可选叠放组名称")),
                    ("lead_id", p_str("可选封面主图条目 ID（默认取 ids[0]）")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &["ids"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "stack_update",
            "[原生工作流 · 写库操作] 更新已有叠放组（改名、更换封面主图、增删或替换成员；严格遵守 NO_MCP 与最少 2 项成员约束，默认 dry_run=true）。",
            schema_props(
                &[
                    ("id", p_str("叠放组 ID（与 stack_id 任选其一）")),
                    ("stack_id", p_str("id 的别名")),
                    ("name", p_str("可选：新叠放组名称")),
                    ("lead_id", p_str("可选：新封面主图条目 ID")),
                    ("leadId", p_str("lead_id 的 camelCase 别名")),
                    ("ids", p_arr(Some("string"), "可选：全量替换成员 ID 列表（至少 2 条）")),
                    ("add_ids", p_arr(Some("string"), "可选：追加成员 ID 列表")),
                    ("addIds", p_arr(Some("string"), "add_ids 的 camelCase 别名")),
                    ("remove_ids", p_arr(Some("string"), "可选：移出成员 ID 列表")),
                    ("removeIds", p_arr(Some("string"), "remove_ids 的 camelCase 别名")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &[],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "stack_dissolve",
            "[原生工作流 · 写库操作] 解散指定叠放组（不动成员原文件，支持 SQLite Undo/Redo；严禁解散含 NO_MCP 资产的叠放组，默认 dry_run=true）。",
            schema_props(
                &[
                    ("id", p_str("叠放组 ID（与 stack_id 任选其一）")),
                    ("stack_id", p_str("id 的别名")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &[],
            ),
            tool_annotations(false, true, true, false),
        ));
        tools.push(tool_def(
            "video_bookmarks_get",
            "读取指定视频/音频条目的时间戳书签列表（严格遵守 NO_MCP 隔离，零存在性预言机）。",
            schema_props(
                &[
                    ("id", p_str("条目 ID（与 asset_id / assetId 任选其一）")),
                    ("asset_id", p_str("id 的别名")),
                    ("assetId", p_str("id 的 camelCase 别名")),
                ],
                &[],
            ),
            tool_annotations(true, false, true, false),
        ));
        tools.push(tool_def(
            "video_bookmarks_mutate",
            "[原生工作流 · 写库操作] 新增、移除、清空或全量替换视频时间戳书签（仅 .trovelib / 原位库；严格遵守 NO_MCP，默认 dry_run=true）。",
            schema_props(
                &[
                    ("id", p_str("条目 ID（与 asset_id / assetId 任选其一）")),
                    ("asset_id", p_str("id 的别名")),
                    ("assetId", p_str("id 的 camelCase 别名")),
                    ("mode", p_str_enum(&["add", "remove", "replace", "clear"], None, "操作模式：add（追加）/ remove（按 id 移除）/ replace（全量替换）/ clear（清空）")),
                    ("bookmark", p_map("mode=add 时的单个书签对象 {ts/timestampSeconds, endTs?, label?, note?, color?, id?}")),
                    ("bookmarks", p_arr(Some("object"), "mode=add 或 replace 时的书签数组")),
                    ("remove_ids", p_arr(Some("string"), "mode=remove 时要删除的书签 ID 列表")),
                    ("removeIds", p_arr(Some("string"), "remove_ids 的 camelCase 别名")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &[],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "export_to_root",
            "[受控交付 · 写盘操作] 将 MCP 可见资产安全导出到客户端 MCP `roots/list` 或 `--allow-root` 白名单目录（支持 Export 2.0：original/jpeg/png/webp/heic/heic10/avif/heics、缩放、元数据剥离与色域转换）；强制 realpath + path_is_inside 防 symlink 逃逸、严禁写库内/系统目录、严验 NO_MCP 与云端未下载占位，默认 dry_run=true。",
            schema_props(
                &[
                    ("ids", p_arr(Some("string"), "要导出的条目 ID 列表")),
                    ("out_dir", p_str("目标导出目录绝对路径（必须落在已授权 roots / --allow-root 内）")),
                    ("outDir", p_str("out_dir 的 camelCase 别名")),
                    ("root", p_str("可选：指定白名单根目录（可配合 sub_dir 使用）")),
                    ("sub_dir", p_str("可选：相对目标子目录（禁止 .. 与绝对路径）")),
                    ("subDir", p_str("sub_dir 的 camelCase 别名")),
                    ("format", p_str_enum(&["original", "jpeg", "png", "webp", "heic", "heic10", "avif", "heics", "dtcg"], Some("original"), "导出格式（支持 Export 2.0：original/jpeg/png/webp/heic/heic10/avif/heics 及 W3C DTCG dtcg）")),
                    ("max_size", p_int_spec(Some(1), Some(65535), None, "可选最长边像素上限（等比缩小不放大）")),
                    ("maxSize", p_int_spec(Some(1), Some(65535), None, "max_size 的 camelCase 别名")),
                    ("quality", p_int_spec(Some(1), Some(100), None, "有损压缩质量（1..=100）")),
                    ("preserve_folders", p_bool(Some(false), "是否按库内文件夹层级创建子目录（默认 false）")),
                    ("preserveFolders", p_bool(None, "preserve_folders 的 camelCase 别名")),
                    ("strip_metadata", p_bool(Some(false), "是否剥离 EXIF/GPS/AI 元数据（默认 false）")),
                    ("stripMetadata", p_bool(None, "strip_metadata 的 camelCase 别名")),
                    ("color_profile", p_str_enum(&["preserve", "srgb", "p3"], Some("preserve"), "输出色域（preserve / srgb / p3）")),
                    ("colorProfile", p_str("color_profile 的 camelCase 别名")),
                    ("filename_template", p_str("可选文件名模板（支持 {name}/{date}/{camera}/{seq}/{w}/{h}/{id}）")),
                    ("filenameTemplate", p_str("filename_template 的 camelCase 别名")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览导出清单与云端预检，不写盘；传 false 才执行")),
                ],
                &["ids"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "export_bagit",
            "[OAIS 长期保存 · 写盘操作] 按 RFC 8493 标准将当前库导出为脱机可验证的 BagIt 逃生舱（含 SHA-256 manifest、JSONL 元数据与单文件离线 index.html）至白名单 roots 目录；强制排除 Private Vault，默认 dry_run=true。",
            schema_props(
                &[
                    ("out_dir", p_str("目标 BagIt 目录绝对路径（必须落在已授权 roots / --allow-root 内）")),
                    ("outDir", p_str("out_dir 的 camelCase 别名")),
                    ("root", p_str("可选：指定白名单根目录（可配合 sub_dir 使用）")),
                    ("sub_dir", p_str("可选：相对目标子目录")),
                    ("subDir", p_str("sub_dir 的 camelCase 别名")),
                    ("file_mode", p_str_enum(&["clonefile", "hardlink", "copy"], Some("clonefile"), "载荷放置策略：clonefile / hardlink / copy")),
                    ("include_revisions", p_bool(Some(true), "是否附带历史版本链（默认 true）")),
                    ("source_organization", p_str("可选：bag-info.txt Source-Organization 机构标识")),
                    ("async", p_bool(Some(false), "true = 后台异步执行并返回 jobId（可配合 progressToken 与 job_cancel）")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览 BagIt 导出统计，不写盘；传 false 才执行")),
                ],
                &[],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "proposal_create",
            "[OCap 沙盒提案] 将批量打标、归类、改名、情绪板排板或叠放操作写入库外 STATE_DIR/agent-sandbox/ 待审队列（绝不直改主库，等待人类在 GUI 视觉 Diff 面板一键批准并合成单条可 ⌘Z 撤销事务）。",
            schema_props(
                &[
                    ("summary", p_str("提案摘要标题")),
                    ("rationale", p_str("可选：策展理由或依据")),
                    ("agent_label", p_str("可选：发起代理名称")),
                    ("ops", p_arr(Some("object"), "结构化操作数组 [{kind: item_update|moodboard_create|stack_create|folder_create, params: {...}}]")),
                ],
                &["ops"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "proposal_cancel",
            "[OCap 沙盒提案] 撤回一条尚未审批（pending）的 Agent 提案。",
            schema_props(
                &[
                    ("proposal_id", p_str("提案 ID")),
                    ("reason", p_str("可选：撤回原因")),
                ],
                &["proposal_id"],
            ),
            tool_annotations(false, false, true, false),
        ));
        tools.push(tool_def(
            "lease_acquire",
            "[多 Agent 协同] 申请 120s 人类优先合作式软租约（如 folder:<id> / moodboard:<id>），防止多 Agent 同时策展冲突；人类 GUI 编辑随时无阻塞优先并自动作废冲突租约。",
            schema_props(
                &[
                    ("resource_key", p_str("租约资源键（如 folder:<id> 或 moodboard:<id>）")),
                    ("reason", p_str("可选：策展目的说明")),
                    ("ttl_seconds", p_int_spec(Some(5), Some(300), Some(120), "租约时长（秒，默认 120）")),
                ],
                &["resource_key"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "lease_renew",
            "[多 Agent 协同] 续期当前会话持有的合作式软租约（若已被人类编辑抢占则返回失效提示）。",
            schema_props(
                &[
                    ("resource_key", p_str("租约资源键")),
                    ("ttl_seconds", p_int_spec(Some(5), Some(300), Some(120), "续期时长（秒，默认 120）")),
                ],
                &["resource_key"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "lease_release",
            "[多 Agent 协同] 主动释放当前会话持有的合作式软租约。",
            schema_props(&[("resource_key", p_str("租约资源键"))], &["resource_key"]),
            tool_annotations(false, false, true, false),
        ));
        tools.push(tool_def(
            "import_from_root",
            "[受控回流 · 写库操作] 从客户端 MCP `roots/list` 或 `--allow-root` 白名单目录安全导入文件到当前库（绝不删除源文件）；强制 realpath + path_is_inside 防 symlink 逃逸、拒绝系统/库内路径、云端未下载文件与可执行/脚本黑名单、严格校验目标文件夹 NO_MCP 可见性，默认 dry_run=true。",
            schema_props(
                &[
                    ("paths", p_arr(Some("string"), "要导入的文件或目录绝对路径列表（必须落在已授权 roots / --allow-root 内）")),
                    ("path", p_str("单个文件或目录绝对路径（与 paths 任选其一）")),
                    ("recursive", p_bool(Some(false), "传入目录时是否递归扫描子目录（默认 false）")),
                    ("folder_id", p_str("可选：导入到的目标 MCP 可见文件夹 ID")),
                    ("folderId", p_str("folder_id 的 camelCase 别名")),
                    ("tags", p_arr(Some("string"), "可选：附带标签列表")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只预览校验通过与被拒文件列表，不写库；传 false 才导入")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &[],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "collect_url",
            "[受控采集 · 写库操作] 采集远程 http(s) 创意资产 URL 入库：本地严格校验 http(s) 协议、SSRF 公网 IP、184 项创意扩展名与可执行黑名单及目标文件夹 NO_MCP 可见性；dry_run=false 时通过本机 loopback 桥接运行中的 TroveNative.app 复用 21 站原图改写规则与 IP 钉扎下载（零 ureq 依赖），默认 dry_run=true。",
            schema_props(
                &[
                    ("url", p_str("单个远程 http(s) 资源 URL")),
                    ("urls", p_arr(Some("string"), "批量远程 http(s) 资源 URL 列表")),
                    ("items", p_arr(Some("object"), "结构化采集项列表 [{url, title?, pageUrl?, tags?, referer?, annotation?}]")),
                    ("title", p_str("可选：单条 url 的显示标题")),
                    ("page_url", p_str("可选：来源页面 URL")),
                    ("pageUrl", p_str("page_url 的 camelCase 别名")),
                    ("referer", p_str("可选：自定义 Referer（仅 http(s)）")),
                    ("annotation", p_str("可选：采集备注")),
                    ("folder_id", p_str("可选：目标 MCP 可见文件夹 ID")),
                    ("folderId", p_str("folder_id 的 camelCase 别名")),
                    ("tags", p_arr(Some("string"), "可选：附带标签列表")),
                    ("dry_run", p_bool(Some(true), "True（默认）= 只做安全校验与预览，不发外网请求不写库；传 false 才执行采集")),
                    ("if_match_rev", p_int("可选乐观并发版本锁（来自 library_info.rev）；不匹配时返回 409 Conflict 拒绝覆写")),
                ],
                &[],
            ),
            tool_annotations(false, false, false, true),
        ));
    }
    if toolset != Toolset::Full {
        tools.retain(|t| {
            t.get("name")
                .and_then(|v| v.as_str())
                .is_some_and(|n| tool_in_toolset(n, toolset))
        });
    }
    tools
}
