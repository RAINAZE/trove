//! MCP 2.5 Resources (`resources/list`, `resources/templates/list`, `resources/read`),
//! Curation Prompts (`prompts/list`, `prompts/get`), and `completion/complete` argument completions.

use rusqlite::OptionalExtension;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use trove_conditions::spec::PROPERTY_ORDER;

use crate::privacy::check_visible_item;
use crate::thumb::{load_item_thumbnail_base64, DEFAULT_THUMB_MAX_PX};
use crate::tools_read::{
    build_library_summary_value, load_full_ai_meta_json, load_mcp_safe_moodboards,
    load_mcp_safe_prompts, load_video_bookmarks_for_visible_item, tool_compound_members,
};
use crate::Session;

const MAX_RESOURCE_FULL_TEXT_CHARS: usize = 150_000;
const MAX_COMPLETION_VALUES: usize = 100;

fn json_resource_content(uri: &str, body: &Value) -> Value {
    let text = serde_json::to_string_pretty(body).unwrap_or_else(|_| "{}".into());
    json!({
        "contents": [{
            "uri": uri,
            "mimeType": "application/json",
            "text": text,
        }]
    })
}

pub(crate) fn build_resources_list() -> Value {
    json!([
        {
            "uri": "trove://library/summary",
            "name": "Trove 资源库摘要",
            "description": "当前资源库概况（条目统计、文件夹、标签、格式分布，遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uri": "trove://moodboards",
            "name": "Trove 情绪板列表",
            "description": "当前资源库的全部情绪板及可见节点（自动剔除 NO_MCP 资产）",
            "mimeType": "application/json",
        },
        {
            "uri": "trove://prompts",
            "name": "Trove Prompt 模板清单",
            "description": "当前资源库中全部 MCP 可见的轻量 Prompt 模板虚拟资产（自动剔除 NO_MCP）",
            "mimeType": "application/json",
        },
        {
            "uri": "trove://proposals",
            "name": "Trove Agent 提案与软租约队列",
            "description": "库外 agent-sandbox 中的待审/已审 Agent 提案及 120s 人类优先软租约状态（零污染主库）",
            "mimeType": "application/json",
        },
        {
            "uri": "trove://trails",
            "name": "Trove 视觉轨迹清单",
            "description": "当前资源库的全部可分支视觉探索轨迹摘要（自动过滤 NO_MCP）",
            "mimeType": "application/json",
        }
    ])
}

pub(crate) fn build_resource_templates_list() -> Value {
    json!([
        {
            "uriTemplate": "trove://item/{id}/thumb",
            "name": "资产缩略图（Base64 Blob）",
            "description": "读取指定资产的 <=512px 缩略图二进制 Base64 载荷（遵守 NO_MCP 隔离）",
            "mimeType": "image/jpeg",
        },
        {
            "uriTemplate": "trove://item/{id}/workflow_json",
            "name": "AIGC 工作流 JSON（ComfyUI / A1111）",
            "description": "读取指定资产的完整 ComfyUI 节点图 / AIGC 生成工作流 JSON（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/payload",
            "name": "轻量虚拟资产载荷（Prompt / Snippet / Bookmark / Palette）",
            "description": "读取指定轻量虚拟资产的完整 bodyText / bodyJson 载荷（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/members",
            "name": "复合资产成员清单（RAW+JPG / 序列 / PBR / 字体家族）",
            "description": "读取指定复合资产包的全部成员角色与路径信息（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/transcript",
            "name": "音视频转写与字幕分段（Transcript / Subtitles）",
            "description": "读取指定资产的带时间戳转写文本或字幕分段（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/text",
            "name": "资产全文 / OCR / 转写聚合（Full Text）",
            "description": "读取指定资产的 OCR、文档/代码/网页正文、转写字幕与虚拟载荷全文聚合（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/bookmarks",
            "name": "视频时间戳书签（Video Bookmarks）",
            "description": "读取指定视频/音频资产的全部时间戳书签与注释（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/c2pa",
            "name": "C2PA 2.2 来源凭证与四态信任结果",
            "description": "读取指定资产的 C2PA 四态信任状态、硬绑定哈希与签发链（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/revisions",
            "name": "APFS CoW 历史版本链（Revisions）",
            "description": "读取指定资产的全部历史版本快照清单（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/links",
            "name": "库内资产血缘连线（Asset Links）",
            "description": "读取指定资产的库内双向衍生/关联连线（双向过滤 NO_MCP）",
            "mimeType": "application/json",
        },
        {
            "uriTemplate": "trove://item/{id}/refs",
            "name": "外部反链与跨模态摘录（Used In / Appearances）",
            "description": "读取指定资产在 Obsidian/Figma/Blender/情绪板/轨迹中的全部引用去向（遵守 NO_MCP 隔离）",
            "mimeType": "application/json",
        }
    ])
}

pub(crate) fn read_resource(sess: &mut Session, uri: &str) -> Result<Value, (i64, String)> {
    let trimmed = uri.trim();
    match trimmed {
        "trove://library/summary" => {
            let mut summary = {
                let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
                build_library_summary_value(lib)
            };
            if let Some(obj) = summary.as_object_mut() {
                obj.insert("rev".into(), json!(sess.local_rev));
            }
            return Ok(json_resource_content(trimmed, &summary));
        }
        "trove://moodboards" => {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            return Ok(json_resource_content(trimmed, &load_mcp_safe_moodboards(lib)));
        }
        "trove://prompts" => {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            return Ok(json_resource_content(trimmed, &load_mcp_safe_prompts(lib)));
        }
        "trove://proposals" => {
            let state_dir = sess.effective_state_dir();
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let lib_id = crate::sandbox::resolve_sandbox_library_id(lib, &state_dir);
            let sandbox = crate::sandbox::AgentSandbox::open(&state_dir, &lib_id)
                .map_err(|e| (-32603, e))?;
            let proposals = sandbox.list_proposals(None, 100).map_err(|e| (-32603, e))?;
            let pending = sandbox.pending_count().map_err(|e| (-32603, e))?;
            let leases = sandbox.list_active_leases().map_err(|e| (-32603, e))?;
            let body = json!({
                "libraryId": lib_id,
                "writeMode": sess.write_mode.as_str(),
                "pendingCount": pending,
                "proposals": proposals,
                "leases": leases,
            });
            return Ok(json_resource_content(trimmed, &body));
        }
        "trove://trails" => {
            let body = crate::mcp3::tool_trails_query(sess, &Map::new())
                .map_err(|e| (-32603, e))?;
            return Ok(json_resource_content(trimmed, &body));
        }
        _ => {}
    }

    if let Some(rest) = trimmed.strip_prefix("trove://item/") {
        if let Some(iid) = rest.strip_suffix("/c2pa") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let c2pa = lib
                .store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|g| g.load_c2pa_for_asset(&rec.id).ok())
                .unwrap_or_else(|| json!({"hasC2pa": false, "trustStatus": "none"}));
            let body = json!({
                "id": rec.id,
                "name": rec.name,
                "c2pa": c2pa,
            });
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/revisions") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let body = lib
                .store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|g| g.list_revisions(&rec.id).ok())
                .and_then(|r| serde_json::to_value(&r).ok())
                .unwrap_or_else(|| json!({"assetId": rec.id, "revisions": []}));
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/links") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let is_vis = |id: &str| {
                lib.id_to_idx
                    .get(id)
                    .is_some_and(|&i| !lib.is_rec_mcp_hidden(&lib.records[i]))
            };
            let links: Vec<Value> = lib
                .store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|g| g.load_asset_links(&rec.id).ok())
                .unwrap_or_default()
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
            let body = json!({
                "id": rec.id,
                "count": links.len(),
                "links": links,
            });
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/refs") {
            let mut m = Map::new();
            m.insert("id".into(), Value::String(iid.to_string()));
            let body = crate::mcp3::tool_asset_refs(sess, &m).map_err(|e| (-32002, e))?;
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/payload") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let pay = lib
                .store
                .as_ref()
                .and_then(|mtx| mtx.lock().ok())
                .and_then(|guard| guard.load_asset_payload(&rec.id).ok().flatten());
            let body = match pay {
                Some(p) => json!({
                    "id": rec.id,
                    "name": rec.name,
                    "hasPayload": true,
                    "payloadKind": p.payload_kind,
                    "schemaVersion": p.schema_version,
                    "mime": p.mime,
                    "bodyText": p.body_text,
                    "bodyJson": p.body_json,
                    "previewText": p.preview_text,
                    "updatedAtMs": p.updated_at_ms,
                }),
                None => json!({"id": rec.id, "hasPayload": false, "payload": Value::Null}),
            };
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/members") {
            let mut m = Map::new();
            m.insert("id".into(), Value::String(iid.to_string()));
            let body = tool_compound_members(sess, &m).map_err(|e| (-32002, e))?;
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/transcript") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let mut segments: Vec<Value> = Vec::new();
            if let Some(ref mtx) = lib.store {
                if let Ok(guard) = mtx.lock() {
                    if let Ok(chunks) = guard.load_asset_text_chunks(&rec.id, None) {
                        for ch in chunks {
                            if matches!(ch.source_kind.as_str(), "transcript" | "subtitle") {
                                segments.push(json!({
                                    "sourceKind": ch.source_kind,
                                    "chunkIndex": ch.chunk_index,
                                    "tsStartSec": ch.ts_start_sec,
                                    "tsEndSec": ch.ts_end_sec,
                                    "lang": ch.lang,
                                    "text": ch.text,
                                }));
                            }
                        }
                    }
                }
            }
            let body = json!({
                "id": rec.id,
                "name": rec.name,
                "segmentCount": segments.len(),
                "segments": segments,
            });
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/text") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let mut ocr_text: Option<String> = lib
                .get_ocr_by_idx(rec.order_pos)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let mut ocr_lang: Option<String> = None;
            let mut chunks_json: Vec<Value> = Vec::new();
            let mut payload_text: Option<String> = None;
            let mut parts: Vec<String> = Vec::new();

            if let Some(ref mtx) = lib.store {
                if let Ok(guard) = mtx.lock() {
                    if let Ok(Some((txt, lang))) = guard
                        .conn()
                        .query_row(
                            "SELECT text, lang FROM asset_ocr WHERE asset_id = ?1",
                            rusqlite::params![&rec.id],
                            |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)),
                        )
                        .optional()
                    {
                        let t = txt.trim();
                        if !t.is_empty() {
                            ocr_text = Some(t.to_string());
                        }
                        ocr_lang = lang;
                    }
                    if let Ok(chunks) = guard.load_asset_text_chunks(&rec.id, None) {
                        for ch in chunks {
                            if !ch.text.trim().is_empty() {
                                parts.push(ch.text.clone());
                            }
                            chunks_json.push(json!({
                                "sourceKind": ch.source_kind,
                                "chunkIndex": ch.chunk_index,
                                "tsStartSec": ch.ts_start_sec,
                                "tsEndSec": ch.ts_end_sec,
                                "lang": ch.lang,
                                "text": ch.text,
                            }));
                        }
                    }
                    if let Ok(Some(pay)) = guard.load_asset_payload(&rec.id) {
                        let bt = pay.body_text.trim();
                        if !bt.is_empty() {
                            payload_text = Some(bt.to_string());
                        }
                    }
                }
            }
            if let Some(ref pt) = payload_text {
                parts.push(pt.clone());
            }
            if let Some(ref ot) = ocr_text {
                parts.push(ot.clone());
            }
            let joined = parts.join("\n\n");
            let truncated = joined.chars().count() > MAX_RESOURCE_FULL_TEXT_CHARS;
            let full_text: String = if truncated {
                joined.chars().take(MAX_RESOURCE_FULL_TEXT_CHARS).collect()
            } else {
                joined
            };
            let body = json!({
                "id": rec.id,
                "name": rec.name,
                "hasText": !full_text.is_empty(),
                "truncated": truncated,
                "ocrText": ocr_text,
                "ocrLang": ocr_lang,
                "payloadText": payload_text,
                "chunkCount": chunks_json.len(),
                "chunks": chunks_json,
                "fullText": full_text,
            });
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/bookmarks") {
            let state_dir = sess.effective_state_dir();
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let body = load_video_bookmarks_for_visible_item(lib, &state_dir, rec);
            return Ok(json_resource_content(trimmed, &body));
        }
        if let Some(iid) = rest.strip_suffix("/thumb") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let th = load_item_thumbnail_base64(rec, DEFAULT_THUMB_MAX_PX)
                .map_err(|e| (-32603, e))?;
            return Ok(json!({
                "contents": [{
                    "uri": trimmed,
                    "mimeType": th.mime_type,
                    "blob": th.base64_data,
                }]
            }));
        }
        if let Some(iid) = rest.strip_suffix("/workflow_json") {
            let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
            let (_, rec) = check_visible_item(lib, iid).map_err(|e| (-32002, e))?;
            let body = match load_full_ai_meta_json(lib, iid, rec) {
                Some(ref ai) => {
                    if let Some(wf) = ai.get("workflow").filter(|v| !v.is_null()) {
                        json!({
                            "id": iid,
                            "hasWorkflow": true,
                            "generator": ai.get("generator"),
                            "modelName": ai.get("modelName"),
                            "loras": ai.get("loras"),
                            "prompt": ai.get("prompt"),
                            "workflow": wf,
                        })
                    } else if let Some(wf_raw) = ai
                        .get("workflowJson")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                    {
                        json!({
                            "id": iid,
                            "hasWorkflow": true,
                            "generator": ai.get("generator"),
                            "loras": ai.get("loras"),
                            "workflowJson": wf_raw,
                        })
                    } else {
                        json!({"id": iid, "hasWorkflow": false, "aiMeta": ai})
                    }
                }
                None => json!({"id": iid, "hasWorkflow": false, "workflow": Value::Null}),
            };
            return Ok(json_resource_content(trimmed, &body));
        }
    }
    Err((-32002, format!("未知资源 URI：{trimmed}")))
}

pub(crate) fn build_prompts_list() -> Value {
    json!([
        {
            "name": "curate_review",
            "title": "审片精选（Curate Review）",
            "description": "按文件夹或全库批量审片：看图打分（star 0..5）、标记 Pick/Reject（triage），并在 dry_run 预览确认后再批量落库。",
            "arguments": [
                {"name": "folder", "description": "可选：限定审片的文件夹 ID 或名称", "required": false},
                {"name": "goal", "description": "可选：筛选主题或审美标准（如“人像主选”“海报留白构图”）", "required": false},
                {"name": "limit", "description": "可选：单批审片条数（默认 30）", "required": false},
            ],
        },
        {
            "name": "aigc_audit",
            "title": "AIGC 配方整理（AIGC Audit）",
            "description": "梳理库内 AI 生成图（ComfyUI / A1111 / Midjourney / Forge），提取模型、LoRA 与 workflow_json，规范标签并归组叠放。",
            "arguments": [
                {"name": "generator", "description": "可选：生成器名称过滤（如 ComfyUI / Midjourney）", "required": false},
                {"name": "model", "description": "可选：底模或 LoRA 关键词", "required": false},
            ],
        },
        {
            "name": "organize_inbox",
            "title": "智能分类建议（Organize Inbox）",
            "description": "扫描未归档（unfiled）与未打标（untagged）素材，结合现有文件夹树与标签体系给出分门别类的整理方案并先 dry_run 预览。",
            "arguments": [
                {"name": "limit", "description": "可选：扫描待整理素材数量（默认 50）", "required": false},
                {"name": "strategy", "description": "可选：整理策略（如“按项目/按色调/按媒介类型”）", "required": false},
            ],
        }
    ])
}

pub(crate) fn get_prompt(name: &str, args: &Map<String, Value>) -> Result<Value, (i64, String)> {
    let arg_str = |k: &str, default: &str| -> String {
        args.get(k)
            .and_then(|v| match v {
                Value::String(s) => Some(s.trim().to_string()),
                Value::Number(n) => Some(n.to_string()),
                _ => None,
            })
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| default.to_string())
    };
    let prompt_resp = |desc: &str, text: String| {
        Ok(json!({
            "description": desc,
            "messages": [{"role": "user", "content": {"type": "text", "text": text}}],
        }))
    };
    match name {
        "curate_review" => {
            let folder = arg_str("folder", "全库");
            let goal = arg_str("goal", "画质清晰、构图平衡、无闭眼或严重模糊的精选作品");
            let limit = arg_str("limit", "30");
            prompt_resp(
                "审片精选（Curate Review）策展工作流提示词",
                format!(
                    "请担任专业摄影与视觉审片策展助手，对 Trove 资源库中范围【{folder}】的最多 {limit} 条素材进行审片精选。\n\
                     审片目标：{goal}。\n\
                     执行步骤：\n\
                     1. 先读取 `trove://library/summary` 与 `search_items` 获取候选列表（注意遵守 NO_MCP 隔离）。\n\
                     2. 对关键候选调用 `item_get`（传 `include_thumbnail: true`）或 `item_thumbnail` 直接看图评估。\n\
                     3. 如发现近似连拍，可先调用 `duplicates`（`mode: \"similar\"`）并用 `stack_create`（`dry_run: true`）建议建叠放组。\n\
                     4. 给出每条素材的推荐星级（`star`: 0..5）与审片标记（`triage`: 1=Pick, 2=Reject），如需写库必须先用 `item_batch_update`（`dry_run: true`）向用户展示预览并等待确认。"
                ),
            )
        }
        "aigc_audit" => {
            let generator = arg_str("generator", "全部生成器");
            let model = arg_str("model", "不限");
            prompt_resp(
                "AIGC 配方整理（AIGC Audit）策展工作流提示词",
                format!(
                    "请担任 AIGC 资产审计与配方整理顾问，梳理 Trove 资源库中生成器【{generator}】、模型/LoRA【{model}】相关的生成作品。\n\
                     执行步骤：\n\
                     1. 使用 `search_items` 或 `semantic_search` 检索含 AI Prompt / 生成元数据的素材。\n\
                     2. 调用 `item_get` 与读取资源 `trove://item/{{id}}/workflow_json` 获取完整 ComfyUI 节点图、底模哈希与 `loras` 列表。\n\
                     3. 汇总高频模型、LoRA、采样器与种子分布，识别同配方不同种子的衍生图组。\n\
                     4. 输出结构化标签补全建议与情绪板/叠放整理方案；所有写操作（`item_batch_update`、`stack_create`、`moodboard_create`）一律先以 `dry_run: true` 预览。"
                ),
            )
        }
        "organize_inbox" => {
            let limit = arg_str("limit", "50");
            let strategy = arg_str("strategy", "复用现有文件夹树与高频标签，辅以 OKLab 主色与语义聚合");
            prompt_resp(
                "智能分类建议（Organize Inbox）整理工作流提示词",
                format!(
                    "请担任数字资产管理（DAM）整理顾问，为 Trove 资源库中待整理的收件箱素材制定分类建议（单批上限 {limit} 条）。\n\
                     整理策略：{strategy}。\n\
                     执行步骤：\n\
                     1. 调用 `list_folders` 和 `list_tags` 了解当前库的分类体系与标签词表。\n\
                     2. 调用 `search_items`（`unfiled: true` 或 `untagged: true`，`limit: {limit}`）拉取待整理素材。\n\
                     3. 必要时调用 `item_thumbnail` 看图、调用 `color_similar` 或 `semantic_search` 寻找相似归属参照。\n\
                     4. 给出按目标文件夹与推荐标签分组的整理清单；如用户同意执行，先用 `item_batch_update`（`dry_run: true`）预览变更，确认后再提交。"
                ),
            )
        }
        _ => Err((-32602, format!("未知提示词模板：{name:?}"))),
    }
}

/// Filter and rank completion candidates (prefix match first, then substring match),
/// preserving original priority order within each bucket, capped at `MAX_COMPLETION_VALUES`.
fn rank_completions(candidates: Vec<String>, prefix: &str) -> (Vec<String>, usize, bool) {
    let q = prefix.trim().to_lowercase();
    let mut seen = HashSet::with_capacity(candidates.len());
    let mut prefix_hits = Vec::new();
    let mut sub_hits = Vec::new();

    for c in candidates {
        let trimmed = c.trim();
        if trimmed.is_empty() {
            continue;
        }
        let low = trimmed.to_lowercase();
        if !seen.insert(low.clone()) {
            continue;
        }
        if q.is_empty() || low.starts_with(&q) {
            prefix_hits.push(trimmed.to_string());
        } else if low.contains(&q) {
            sub_hits.push(trimmed.to_string());
        }
    }
    prefix_hits.extend(sub_hits);
    let total = prefix_hits.len();
    let has_more = total > MAX_COMPLETION_VALUES;
    prefix_hits.truncate(MAX_COMPLETION_VALUES);
    (prefix_hits, total, has_more)
}

/// MCP 2.5 `completion/complete` handler (tags, folders, condition fields, visible item IDs,
/// domains, formats, extensions, AIGC generators/models — strictly NO_MCP filtered).
pub(crate) fn complete_argument(
    sess: &mut Session,
    params: &Map<String, Value>,
) -> Result<Value, (i64, String)> {
    let ref_obj = params
        .get("ref")
        .and_then(|v| v.as_object())
        .ok_or_else(|| (-32602, "completion/complete 缺少 ref 对象".to_string()))?;
    let ref_type = ref_obj
        .get("type")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| (-32602, "completion/complete 缺少 ref.type".to_string()))?;
    if !matches!(ref_type, "ref/prompt" | "ref/resource" | "ref/tool") {
        return Err((-32602, format!("不支持的 ref.type：{ref_type:?}")));
    }

    let arg_obj = params
        .get("argument")
        .and_then(|v| v.as_object())
        .ok_or_else(|| (-32602, "completion/complete 缺少 argument 对象".to_string()))?;
    let arg_name = arg_obj
        .get("name")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| (-32602, "completion/complete 缺少 argument.name".to_string()))?;
    let arg_val = arg_obj
        .get("value")
        .and_then(|v| v.as_str())
        .unwrap_or("");

    let lib = sess.lib_mut().map_err(|e| (-32603, e))?;
    let arg_low = arg_name.to_ascii_lowercase();

    let candidates: Vec<String> = match arg_low.as_str() {
        "tag" | "tags" => {
            let (tags_all, _) = lib.mcp_tags_summary();
            tags_all
                .into_iter()
                .filter_map(|v| v.get("name").and_then(|n| n.as_str()).map(str::to_string))
                .collect()
        }
        "folder" | "folders" | "folder_id" | "folderid" => {
            let mut out = Vec::new();
            for f in lib.mcp_visible_flat_folders() {
                if arg_low == "folder_id" || arg_low == "folderid" {
                    out.push(f.id);
                } else {
                    out.push(f.name);
                    out.push(f.id);
                }
            }
            out
        }
        "field" | "fields" | "property" | "prop" | "condition_field" => PROPERTY_ORDER
            .iter()
            .filter(|p| !p.unsupported)
            .map(|p| p.name.to_string())
            .collect(),
        "id" | "item_id" | "itemid" | "asset_id" | "assetid" => {
            let mut vis: Vec<(i64, String)> = lib
                .records
                .iter()
                .filter(|r| !lib.is_rec_mcp_hidden(r) && !r.is_deleted)
                .map(|r| (r.btime.unwrap_or(0), r.id.clone()))
                .collect();
            vis.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
            vis.into_iter().map(|(_, id)| id).collect()
        }
        "ext" => {
            let mut exts: Vec<(String, usize)> = lib.mcp_exts_counts().into_iter().collect();
            exts.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            exts.into_iter().map(|(e, _)| e).collect()
        }
        "domain" => vec![
            "visual_2d",
            "motion_video",
            "audio_sound",
            "spatial_3d",
            "creative_ai",
            "typography",
            "text_code",
            "web_archive",
        ]
        .into_iter()
        .map(str::to_string)
        .collect(),
        "representation" => vec!["atomic", "compound", "virtual", "reference"]
            .into_iter()
            .map(str::to_string)
            .collect(),
        "sort" => vec![
            "btime_desc",
            "btime_asc",
            "mtime_desc",
            "mtime_asc",
            "name_asc",
            "name_desc",
            "size_desc",
            "size_asc",
            "star_desc",
            "star_asc",
            "ext_asc",
            "ext_desc",
        ]
        .into_iter()
        .map(str::to_string)
        .collect(),
        "triage" => vec!["pick", "reject", "none", "all"]
            .into_iter()
            .map(str::to_string)
            .collect(),
        "format" => vec![
            "original", "jpeg", "png", "webp", "heic", "heic10", "avif", "heics", "dtcg",
        ]
        .into_iter()
        .map(str::to_string)
        .collect(),
        "generator" => {
            let mut gens = Vec::new();
            for rec in &lib.records {
                if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                    continue;
                }
                if let Some(ref ai) = rec.ai_meta {
                    if let Some(ref g) = ai.generator {
                        if !g.trim().is_empty() {
                            gens.push(g.trim().to_string());
                        }
                    }
                }
            }
            gens
        }
        "model" => {
            let mut models = Vec::new();
            for rec in &lib.records {
                if lib.is_rec_mcp_hidden(rec) || rec.is_deleted {
                    continue;
                }
                if let Some(ref ai) = rec.ai_meta {
                    if let Some(ref m) = ai.model_name {
                        if !m.trim().is_empty() {
                            models.push(m.trim().to_string());
                        }
                    }
                    for lora in &ai.loras {
                        if !lora.trim().is_empty() {
                            models.push(lora.trim().to_string());
                        }
                    }
                }
            }
            models
        }
        _ => Vec::new(),
    };

    let (values, total, has_more) = rank_completions(candidates, arg_val);
    Ok(json!({
        "completion": {
            "values": values,
            "total": total,
            "hasMore": has_more,
        }
    }))
}
