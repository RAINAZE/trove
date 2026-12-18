//! Static `OnceLock`-cached action catalog and parameter schema validator.

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::OnceLock;

use crate::atomic::{WResult, WriteError};

#[derive(Clone)]
pub(crate) struct ParamSpec {
    pub name: &'static str,
    pub typ: &'static str,
    pub required: bool,
    pub default: Value,
    pub doc: &'static str,
}

fn p(name: &'static str, typ: &'static str, required: bool, default: Value, doc: &'static str) -> ParamSpec {
    ParamSpec { name, typ, required, default, doc }
}

fn w_params() -> Vec<ParamSpec> {
    vec![
        p("journal_dir", "path|None", false, Value::Null, "撤销日志目录；省略时用 <库父目录>/m2-journal"),
        p("force", "bool", false, json!(false), "True 时跳过「Eagle 正开着这个库」写前守卫"),
        p("emulate_backup", "bool", false, json!(true), "写库前留一份库根 metadata.json 快照"),
    ]
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ActionEffect {
    NoWriteRequired,
    ExternalWrite,
    LibraryWrite,
}

impl ActionDef {
    pub(crate) fn needs_write(&self) -> bool {
        self.effect != ActionEffect::NoWriteRequired
    }
}

/// Unknown actions keep the exclusive path until validation rejects them.
pub fn action_mutates_library(name: &str) -> bool {
    find_action(name).is_none_or(|def| def.effect == ActionEffect::LibraryWrite)
}

pub(crate) struct ActionDef {
    pub name: &'static str,
    pub doc: &'static str,
    pub category: &'static str,
    effect: ActionEffect,
    pub returns: &'static str,
    pub params: Vec<ParamSpec>,
}

static CATALOG: OnceLock<Vec<ActionDef>> = OnceLock::new();

pub(crate) fn action_catalog() -> &'static [ActionDef] {
    CATALOG.get_or_init(|| {
        let mut w_cand = vec![p("candidates", "list[str]|None", false, Value::Null, "候选条目 id")];
        w_cand.extend(w_params());

        vec![
            ActionDef {
                name: "folder.create",
                doc: "在库根或某个文件夹下新建文件夹。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("name", "str", true, Value::Null, "新文件夹名"),
                    p("parent_id", "str|None", false, Value::Null, "父文件夹 id"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "folder.rename",
                doc: "给文件夹改名。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("fid", "str", true, Value::Null, "文件夹 id"),
                    p("name", "str", true, Value::Null, "新名字"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "folder.delete",
                doc: "删除文件夹。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("fid", "str", true, Value::Null, "文件夹 id"),
                    p("recursive", "bool", false, json!(false), "True = 连子孙文件夹一起删"),
                    p("strip_ids", "list[str]|None", false, Value::Null, "候选条目 id"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "folder.move",
                doc: "移动文件夹。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("fid", "str", true, Value::Null, "文件夹 id"),
                    p("parent_id", "str|None", false, Value::Null, "目标父文件夹 id"),
                    p("index", "int|None", false, Value::Null, "插入位置"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "folder.sort",
                doc: "按给定 id 顺序重排文件夹。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("parent_id", "str|None", false, Value::Null, "父文件夹 id"),
                    p("order", "list[str]", true, Value::Null, "目标顺序"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "folder.set_order_by",
                doc: "设置文件夹自动排序方式。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("fid", "str", true, Value::Null, "文件夹 id"),
                    p("order_by", "str", false, json!("BTIME"), "排序字段"),
                    p("sort_increase", "bool", false, json!(true), "True = 升序"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "folder.set_privacy",
                doc: "设置文件夹级 AI 索引 / MCP 可见性 / 云端 AI 隐私边界（向下继承，fail-closed）。",
                category: "folder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("fid", "str", true, Value::Null, "文件夹 id"),
                    p("ai_indexing_allowed", "bool|None", false, Value::Null, "允许本地 AI 语义/人脸/OCR 索引"),
                    p("mcp_visible", "bool|None", false, Value::Null, "对 MCP Agent 可见"),
                    p("cloud_ai_allowed", "bool|None", false, Value::Null, "允许云端 AI 访问"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "smartfolder.create",
                doc: "新建智能文件夹。",
                category: "smartfolder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("name", "str", true, Value::Null, "智能文件夹名"),
                    p("conditions", "list", true, Value::Null, "条件树"),
                    p("icon", "str", false, json!(""), "图标名"),
                    p("icon_color", "str", false, json!(""), "图标颜色"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "smartfolder.update",
                doc: "更新智能文件夹。",
                category: "smartfolder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("sfid", "str", true, Value::Null, "智能文件夹 id"),
                    p("patch", "dict", true, Value::Null, "更新字段"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "smartfolder.delete",
                doc: "删除智能文件夹。",
                category: "smartfolder",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![p("sfid", "str", true, Value::Null, "智能文件夹 id")], w_params()].concat(),
            },
            ActionDef {
                name: "tag.set",
                doc: "覆盖条目标签。",
                category: "tag",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("iid", "str", true, Value::Null, "条目 id"),
                    p("tags", "list[str]", true, Value::Null, "新标签列表"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "tag.rename",
                doc: "全库重命名标签。",
                category: "tag",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("old", "str", true, Value::Null, "旧标签名"),
                    p("new", "str", true, Value::Null, "新标签名"),
                ], w_cand.clone()].concat(),
            },
            ActionDef {
                name: "tag.merge",
                doc: "合并一个或多个源标签到目标标签。",
                category: "tag",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("src", "str|None", false, Value::Null, "单个源标签名（与 sources 二选一）"),
                    p("sources", "list[str]|None", false, Value::Null, "多个源标签名数组（单次原子合并）"),
                    p("dst", "str", true, Value::Null, "目标标签名"),
                ], w_cand.clone()].concat(),
            },
            ActionDef {
                name: "tag.delete",
                doc: "全库删除标签。",
                category: "tag",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![p("name", "str", true, Value::Null, "标签名")], w_cand].concat(),
            },
            ActionDef {
                name: "taggroup.create",
                doc: "新建标签分组（支持 .trovelib / In-Place / EagleLegacy 三模）。",
                category: "taggroup",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("name", "str", true, Value::Null, "分组名（最多 60 字）"),
                    p("tags", "list[str]|None", false, json!([]), "包含的标签名数组"),
                    p("color", "str|None", false, json!(""), "颜色（如 #ff5500 或预设色名）"),
                    p("description", "str|None", false, json!(""), "分组说明"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "taggroup.update",
                doc: "更新标签分组的名称、颜色、说明或成员标签（支持扁平字段或 patch 对象）。",
                category: "taggroup",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("id", "str", true, Value::Null, "标签分组 id"),
                    p("patch", "dict|None", false, Value::Null, "可选更新字段对象 {name?, color?, tags?, description?}"),
                    p("name", "str|None", false, Value::Null, "新分组名"),
                    p("tags", "list[str]|None", false, Value::Null, "新标签名数组"),
                    p("color", "str|None", false, Value::Null, "新颜色（空字符串表示清除）"),
                    p("description", "str|None", false, Value::Null, "新说明（空字符串表示清除）"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "taggroup.delete",
                doc: "删除标签分组（不删除条目上的标签本身）。",
                category: "taggroup",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("id", "str", true, Value::Null, "标签分组 id"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "import.files",
                doc: "导入外部文件到库。",
                category: "import",
                effect: ActionEffect::LibraryWrite,
                returns: "{imported, ids, skipped, journal, folder, notes}",
                params: [vec![
                    p("paths", "list[str]", true, Value::Null, "外部文件路径列表"),
                    p("folder_id", "str|None", false, Value::Null, "目标文件夹"),
                    p("tags", "list[str]|None", false, Value::Null, "标签"),
                    p("move", "bool", false, json!(false), "搬移而不是复制"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "import.tree",
                doc: "导入目录树并保留目录结构。",
                category: "import",
                effect: ActionEffect::LibraryWrite,
                returns: "{imported, ids, skipped, folders, dirs, tree, folder, notes}",
                params: [vec![
                    p("root", "str", true, Value::Null, "源目录"),
                    p("folder_id", "str|None", false, Value::Null, "父文件夹"),
                    p("tags", "list[str]|None", false, Value::Null, "标签"),
                    p("move", "bool", false, json!(false), "搬移而不是复制"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "rename.item",
                doc: "重命名单条条目（In-Place 默认仅改显示标题，传 rename_disk=true 才改磁盘文件名）。",
                category: "files",
                effect: ActionEffect::LibraryWrite,
                returns: "{id, old, new, journal, touched}",
                params: [vec![
                    p("iid", "str", true, Value::Null, "条目 id"),
                    p("new_name", "str", true, Value::Null, "新名字"),
                    p("rename_disk", "bool", false, json!(false), "In-Place 模式下 True 才原子重命名磁盘文件（默认 False 仅改显示标题）"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "rename.batch",
                doc: "批量重命名条目（支持显式 pairs 或模板 {name}/{date}/{camera}/{w}/{h}/{folder}/{seq} + 大小写转换；In-Place 默认仅改显示标题，传 rename_disk=true 才改磁盘文件名）。",
                category: "files",
                effect: ActionEffect::LibraryWrite,
                returns: "{renamed, failed, touched, items, journal}",
                params: vec![
                    p("pairs", "list[list]|None", false, Value::Null, "[(iid, new_name), ...]（与 template+ids 二选一）"),
                    p("ids", "list[str]|None", false, Value::Null, "模板重命名的目标条目 id 列表"),
                    p("template", "str|None", false, Value::Null, "文件名模板，支持 {name}/{date}/{camera}/{w}/{h}/{folder}/{seq}/{ext}，{n} 与 {seq} 等价"),
                    p("prefix", "str", false, json!(""), "名称前缀，支持元数据变量"),
                    p("suffix", "str", false, json!(""), "名称后缀，支持元数据变量"),
                    p("base_names", "list[str]|None", false, Value::Null, "按 ids 顺序提供查找替换后的名称，先加前后缀再代入 {name}"),
                    p("case", "str", false, json!("preserve"), "大小写模式：preserve / lower / upper / title"),
                    p("seq_start", "int", false, json!(1), "模板 {seq} 起始编号"),
                    p("seq_pad", "int", false, json!(3), "模板 {seq} 零填充位数"),
                    p("rename_disk", "bool", false, json!(false), "In-Place 模式下 True 才原子重命名磁盘文件（默认 False 仅改显示标题）"),
                    p("journal_dir", "path|None", false, Value::Null, "撤销日志目录"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "trash.move",
                doc: "将条目移至回收站（In-Place 模式下仅从 Trove 索引隐藏 is_deleted=1，不碰磁盘文件，支持撤销）。",
                category: "trash",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, ids, journal, touched}",
                params: [vec![
                    p("ids", "list[str]", true, Value::Null, "条目 id 列表"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "trash.restore",
                doc: "从回收站或原位已隐藏列表恢复条目。",
                category: "trash",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, ids, journal, touched}",
                params: [vec![
                    p("ids", "list[str]", true, Value::Null, "条目 id 列表"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "trash.remove_catalog",
                doc: "仅从 SQLite 目录移除已移至系统废纸篓的条目记录（不动磁盘文件）。",
                category: "trash",
                effect: ActionEffect::LibraryWrite,
                returns: "{removed, ids, history}",
                params: [vec![
                    p("ids", "list[str]", true, Value::Null, "条目 id 列表"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "trash.empty",
                doc: "清空回收站到库外隔离区（In-Place 模式禁止）。",
                category: "trash",
                effect: ActionEffect::LibraryWrite,
                returns: "{removed, ids, quarantine, journal, manifest, notes}",
                params: vec![
                    p("ids", "list[str]|None", false, Value::Null, "条目 id"),
                    p("journal_dir", "path|None", false, Value::Null, "撤销日志目录"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "trash.list",
                doc: "列出回收站条目。",
                category: "trash",
                effect: ActionEffect::NoWriteRequired,
                returns: "{items, count}",
                params: vec![],
            },
            ActionDef {
                name: "undo",
                doc: "撤销最近一份尚未消费的日志。",
                category: "undo",
                effect: ActionEffect::LibraryWrite,
                returns: "{journal, restored, removed, moved_back, unadopted, unrenamed, rmdirs, op, time}",
                params: vec![
                    p("journal_path", "path|None", false, Value::Null, "指定日志"),
                    p("journal_dir", "path|None", false, Value::Null, "日志目录"),
                ],
            },
            ActionDef {
                name: "condition.filter",
                doc: "按条件树筛选条目（只读）。",
                category: "query",
                effect: ActionEffect::NoWriteRequired,
                returns: "{total, count, ids, items, notes}",
                params: vec![
                    p("conditions", "list", true, Value::Null, "条件树"),
                    p("folder", "str|None", false, Value::Null, "限定文件夹"),
                    p("tag", "str|None", false, Value::Null, "限定标签"),
                    p("ext", "str|None", false, Value::Null, "限定扩展名"),
                    p("q", "str|None", false, Value::Null, "自由词"),
                    p("sort", "str", false, json!("btime_desc"), "排序"),
                    p("offset", "int", false, json!(0), "跳过前 N 条"),
                    p("limit", "int", false, json!(0), "最多返回几条"),
                    p("include_deleted", "bool", false, json!(false), "包含回收站"),
                ],
            },
            ActionDef {
                name: "folder.list",
                doc: "列出全部文件夹。",
                category: "query",
                effect: ActionEffect::NoWriteRequired,
                returns: "{folders, count}",
                params: vec![],
            },
            ActionDef {
                name: "tag.list",
                doc: "列出全部标签与计数。",
                category: "query",
                effect: ActionEffect::NoWriteRequired,
                returns: "{tags, count}",
                params: vec![],
            },
            ActionDef {
                name: "dup.find",
                doc: "扫描内容重复（exact）或视觉相似（similar，64-bit dHash）的条目组。",
                category: "query",
                effect: ActionEffect::NoWriteRequired,
                returns: "{mode, groups, dup_items, wasted, scanned, hashed, min_size}",
                params: vec![
                    p("mode", "str", false, json!("exact"), "查重模式：exact（精确字节）| similar（dHash 视觉相似）"),
                    p("threshold", "int", false, json!(3), "similar 模式汉明距离阈值（0..=7，默认 3）"),
                    p("min_size", "int", false, json!(1024), "最小字节数"),
                    p("max_items", "int|None", false, Value::Null, "exact 模式跳过超过条数的 size 组"),
                ],
            },
            ActionDef {
                name: "dup.merge",
                doc: "把重复条目合并进保留项（可选是否合并标签/文件夹，其余移入回收站）。",
                category: "files",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, journal, touched, notes, ids, result}",
                params: [vec![
                    p("keep", "str", true, Value::Null, "保留条目 id"),
                    p("ids", "list[str]", true, Value::Null, "待合并条目 id"),
                    p("merge_tags", "bool", false, json!(true), "True = 将重复项标签并入保留项"),
                    p("merge_folders", "bool", false, json!(true), "True = 将重复项文件夹归属并入保留项"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "export.transform",
                doc: "把选中条目导出到库外目录（支持 original 复制及 jpeg/png/webp/heic/heic10/avif/heics 16-bit/float 真保真转码、HDR Gain Map 保留、GIF/APNG/HEICS 多帧动图保留、max_size 等比缩放、quality、元数据剥离、色彩空间转换、原格式缩放、文件名模板与保留文件夹层级，禁止覆盖同名文件）。",
                category: "files",
                effect: ActionEffect::ExternalWrite,
                returns: "{exported, failed, skipped, bytes, out_dir, files, items, errors, notes}",
                params: vec![
                    p("out_dir", "path", true, Value::Null, "库外目标目录"),
                    p("ids", "list[str]", true, Value::Null, "要导出的条目 id"),
                    p("format", "str", false, json!("original"), "original / jpeg / png / webp / heic / heic10 / avif / heics"),
                    p("max_size", "int|None", false, Value::Null, "最长边像素上限（等比不放大）"),
                    p("quality", "int|None", false, Value::Null, "JPEG / HEIC / WebP 质量（1..=100）"),
                    p("preserve_folders", "bool", false, json!(false), "True = 按库内文件夹层级创建子目录导出"),
                    p("strip_metadata", "bool", false, json!(false), "True = 剥离 GPS/EXIF/AI Prompt 隐私元数据"),
                    p("color_profile", "str", false, json!("preserve"), "输出色彩配置：preserve / srgb / p3"),
                    p("keep_original_format_on_resize", "bool", false, json!(true), "True = 缩放时保持原图格式（jpeg/png/heic/webp）"),
                    p("filename_template", "str|None", false, Value::Null, "导出文件名模板，如 {name}_{date}_{camera}_{seq}"),
                    p("sequence", "list[int]|None", false, Value::Null, "与 ids 逐项对应的原始序号（从 1 开始，供部分重试使用）"),
                    p("force", "bool", false, json!(false), "True = 显式确认写库外文件"),
                    p("journal_dir", "path|None", false, Value::Null, "撤销日志目录"),
                    p("emulate_backup", "bool", false, json!(true), "兼容参数"),
                ],
            },
            ActionDef {
                name: "missing.relink",
                doc: "重新定位缺失原文件的条目到新的库内或原位路径（清 is_missing 并更新文件指纹）。",
                category: "files",
                effect: ActionEffect::LibraryWrite,
                returns: "{id, path, updated, history}",
                params: [vec![
                    p("iid", "str", true, Value::Null, "缺失条目 id"),
                    p("path", "path", true, Value::Null, "新的绝对或库内相对路径"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "snapshot.create",
                doc: "使用 SQLite VACUUM INTO 在库外创建一致性热快照（省略 path 时自动写入 STATE_DIR/snapshots/<library_id>/）。",
                category: "files",
                effect: ActionEffect::ExternalWrite,
                returns: "{path, name, bytes, libraryId, mode}",
                params: vec![
                    p("path", "path|None", false, Value::Null, "库外目标 .sqlite 快照路径（可选，默认写入 STATE_DIR/snapshots）"),
                    p("journal_dir", "path|None", false, Value::Null, "兼容参数"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "snapshot.list",
                doc: "列出 STATE_DIR/snapshots/<library_id>/（或指定目录）下的历史 SQLite 快照。",
                category: "files",
                effect: ActionEffect::NoWriteRequired,
                returns: "{dir, libraryId, snapshots, count}",
                params: vec![
                    p("dir", "path|None", false, Value::Null, "可选快照目录路径"),
                ],
            },
            ActionDef {
                name: "snapshot.restore",
                doc: "从历史 SQLite 快照安全恢复目录数据库（恢复前强制校验完整性并自动创建回退热备）。",
                category: "files",
                effect: ActionEffect::LibraryWrite,
                returns: "{restoredFrom, backupPath, assetCount, libraryId}",
                params: vec![
                    p("path", "path", true, Value::Null, "待恢复的 .sqlite 快照绝对路径"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "item.update",
                doc: "更新单条素材元数据（标题/星级/审片状态/备注/链接/标签/文件夹/回收站；原位模式自动拒绝向物理目录添加虚映射）。",
                category: "item",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, ids, touched, skipped, journal, history}",
                params: [vec![
                    p("iid", "str", true, Value::Null, "条目 id"),
                    p("patch", "dict|None", false, Value::Null, "可选更新字段对象"),
                    p("name", "str|None", false, Value::Null, "显示标题"),
                    p("star", "int|None", false, Value::Null, "星级 0..5"),
                    p("triage", "int|None", false, Value::Null, "审片状态 0=未定 1=Pick 2=Reject"),
                    p("annotation", "str|None", false, Value::Null, "备注"),
                    p("url", "str|None", false, Value::Null, "来源链接"),
                    p("tags", "list[str]|None", false, Value::Null, "全量覆盖标签"),
                    p("tags_add", "list[str]|None", false, Value::Null, "追加标签"),
                    p("tags_remove", "list[str]|None", false, Value::Null, "移除标签"),
                    p("folders", "list[str]|None", false, Value::Null, "全量覆盖文件夹"),
                    p("folders_add", "list[str]|None", false, Value::Null, "追加文件夹（原位模式禁止物理目录）"),
                    p("folders_remove", "list[str]|None", false, Value::Null, "移除文件夹"),
                    p("is_deleted", "bool|None", false, Value::Null, "回收站/隐藏状态"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "item.batch_update",
                doc: "单事务批量更新多条素材元数据（原位模式自动拒绝向物理目录添加虚映射）。",
                category: "item",
                effect: ActionEffect::LibraryWrite,
                returns: "{updated, ids, touched, skipped, journal, history}",
                params: [vec![
                    p("ids", "list[str]", true, Value::Null, "条目 id 列表"),
                    p("patch", "dict|None", false, Value::Null, "可选更新字段对象"),
                    p("name", "str|None", false, Value::Null, "显示标题"),
                    p("star", "int|None", false, Value::Null, "星级 0..5"),
                    p("triage", "int|None", false, Value::Null, "审片状态 0=未定 1=Pick 2=Reject"),
                    p("annotation", "str|None", false, Value::Null, "备注"),
                    p("url", "str|None", false, Value::Null, "来源链接"),
                    p("tags", "list[str]|None", false, Value::Null, "全量覆盖标签"),
                    p("tags_add", "list[str]|None", false, Value::Null, "追加标签"),
                    p("tags_remove", "list[str]|None", false, Value::Null, "移除标签"),
                    p("folders", "list[str]|None", false, Value::Null, "全量覆盖文件夹"),
                    p("folders_add", "list[str]|None", false, Value::Null, "追加文件夹（原位模式禁止物理目录）"),
                    p("folders_remove", "list[str]|None", false, Value::Null, "移除文件夹"),
                    p("is_deleted", "bool|None", false, Value::Null, "回收站/隐藏状态"),
                ], w_params()].concat(),
            },
            ActionDef {
                name: "redo",
                doc: "重做最近一次已撤销的原生事务操作（仅 .trovelib / 原位库）。",
                category: "undo",
                effect: ActionEffect::LibraryWrite,
                returns: "{performed, op, label, restored, ids, history}",
                params: vec![
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "library.health_check",
                doc: "执行数据库完整性、外键约束、缺失资产、托管孤儿文件、云同步冲突及可选增量 SHA-256 位翻转（bit-rot）体检（只读）。",
                category: "maintenance",
                effect: ActionEffect::NoWriteRequired,
                returns: "{ok, quickCheckOk, foreignKeyViolations, schemaVersion, assetCount, missingAssets, orphanMediaCount, syncConflictFiles, bitRot?}",
                params: vec![
                    p("verify_sha256", "bool", false, json!(false), "开启增量 SHA-256 静默位翻转（bit-rot）校验，自动跳过云端占位文件"),
                    p("sample_limit", "int", false, json!(null), "本次抽检资产数量上限（留空或 0 表示全量校验）"),
                    p("after_asset_id", "str", false, json!(null), "增量巡检游标（从该资产 ID 之后继续）"),
                    p("max_bytes", "int", false, json!(null), "本次字节预算上限（可选）"),
                ],
            },
            ActionDef {
                name: "library.compact",
                doc: "裁剪撤销历史并执行 PRAGMA optimize + WAL TRUNCATE + VACUUM 紧缩目录库。",
                category: "maintenance",
                effect: ActionEffect::LibraryWrite,
                returns: "{beforeBytes, afterBytes, freedBytes, prunedUndoEntries}",
                params: vec![
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "xmp.sync",
                doc: "按指定方向批量同步 Adobe XMP Sidecar（import / export / both）。",
                category: "maintenance",
                effect: ActionEffect::LibraryWrite,
                returns: "{direction, scanned, imported, exported, touchedAssetIds, errors}",
                params: vec![
                    p("direction", "str", false, json!("both"), "同步方向：import / export / both"),
                    p("ids", "list[str]|None", false, Value::Null, "可选限定条目 id 列表"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "conflict.inspect",
                doc: "检测云同步冲突副本并对冲突 SQLite 执行三方语义差异对比（只读）。",
                category: "maintenance",
                effect: ActionEffect::NoWriteRequired,
                returns: "{hasConflict, conflictFiles, sqliteDiffs}",
                params: vec![],
            },
            ActionDef {
                name: "conflict.resolve",
                doc: "安全化解云同步冲突（keep_primary / keep_conflict / merge_latest），所有被替代文件自动归档至库外备份目录。",
                category: "maintenance",
                effect: ActionEffect::LibraryWrite,
                returns: "{strategy, archivedFiles, archiveDir, mergedInserted, mergedUpdated, remainingConflicts}",
                params: vec![
                    p("strategy", "str", true, Value::Null, "化解策略：keep_primary / keep_conflict / merge_latest"),
                    p("conflict_file", "str|None", false, Value::Null, "keep_conflict 时可选指定冲突文件相对路径"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            // === v0.9.0 Phase 0 Virtual Asset, Compound Bundle, Traits & Cross-Asset Link Actions ===
            ActionDef {
                name: "virtual.create",
                doc: "新建轻量内联虚拟资产（色板/渐变/缓动曲线/Design Tokens/Prompt 模板/短文案/代码片段/可视化书签），存于 SQLite 零目录污染。",
                category: "virtual",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, id, payloadKind, seq, touchedAssetIds, history}",
                params: vec![
                    p("payload_kind", "str", true, Value::Null, "虚拟载荷类型（palette/gradient/easing_curve/design_tokens/prompt_template/markdown_note/code_snippet/web_bookmark/cloud_ref/comfy_workflow/archive_manifest）"),
                    p("name", "str", false, json!(""), "资产标题"),
                    p("domain", "str|None", false, Value::Null, "可选覆盖资产域（如 text_code / creative_ai / web_archive）"),
                    p("body_text", "str", false, json!(""), "正文文本内容（<= 2 MiB）"),
                    p("body_json", "str|dict|None", false, Value::Null, "结构化 JSON 载荷"),
                    p("url", "str|None", false, Value::Null, "关联链接（书签/引用）"),
                    p("annotation", "str|None", false, Value::Null, "注释说明"),
                    p("code_lang", "str|None", false, Value::Null, "代码语言标识"),
                    p("thumb_rel_path", "str|None", false, Value::Null, "封面相对路径（支持 state_attachments/ 前缀）"),
                    p("tags", "list[str]|None", false, Value::Null, "初始标签列表"),
                    p("folders", "list[str]|None", false, Value::Null, "初始文件夹 id 列表"),
                    p("star", "int|None", false, Value::Null, "初始星级 0..5"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "virtual.update",
                doc: "更新已有轻量内联虚拟资产的标题、正文或结构化 JSON 载荷（支持真撤销/重做）。",
                category: "virtual",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, id, seq, touchedAssetIds, history}",
                params: vec![
                    p("iid", "str", true, Value::Null, "虚拟资产 id"),
                    p("name", "str|None", false, Value::Null, "新标题"),
                    p("body_text", "str|None", false, Value::Null, "新正文内容（<= 2 MiB）"),
                    p("body_json", "str|dict|None", false, Value::Null, "新结构化 JSON 载荷"),
                    p("preview_text", "str|None", false, Value::Null, "可选自定义卡片摘要"),
                    p("url", "str|None", false, Value::Null, "新链接"),
                    p("annotation", "str|None", false, Value::Null, "新注释"),
                    p("code_lang", "str|None", false, Value::Null, "新代码语言标识"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "virtual.materialize",
                doc: "将虚拟资产按开放标准文件（.prompt.md/.md/.<lang>/.tokens.json/.webloc+.url/.workflow.json）反锁死物化到库外目录。",
                category: "virtual",
                effect: ActionEffect::NoWriteRequired,
                returns: "{action, id, payloadKind, files}",
                params: vec![
                    p("iid", "str", true, Value::Null, "虚拟资产 id"),
                    p("out_dir", "str", true, Value::Null, "库外绝对输出目录"),
                ],
            },
            ActionDef {
                name: "compound.group",
                doc: "将多条原子资产手动合并为 1 个复合资产包（锁定 bundle_policy=1 与 COMPOUND_LOCKED，支持真撤销）。",
                category: "compound",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, primaryId, compoundKind, seq, touchedAssetIds, history}",
                params: vec![
                    p("primary_id", "str|None", false, Value::Null, "作为主资产保留的条目 id（缺省取 ids[0]）"),
                    p("member_ids", "list[str]|None", false, Value::Null, "要合入的成员条目 id 列表"),
                    p("ids", "list[str]|None", false, Value::Null, "待合并条目 id 列表（与 primary_id+member_ids 兼容）"),
                    p("compound_kind", "str", false, json!("custom_bundle"), "复合资产类型（raw_jpg_pair/image_sequence/pbr_material_set/font_family/custom_bundle 等）"),
                    p("roles", "dict|None", false, Value::Null, "可选 {asset_id: role} 角色映射"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "compound.dissolve",
                doc: "拆散复合资产为独立原子资产，清除 COMPOUND_LOCKED、标记 split_exempt 并写入拆散豁免表防止自动重合并。",
                category: "compound",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, id, restoredIds, seq, touchedAssetIds, history}",
                params: vec![
                    p("iid", "str", true, Value::Null, "复合资产主条目 id"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "compound.set_primary",
                doc: "切换复合资产包的主展示成员（保留资产 id、标签、文件夹与星级，支持真撤销）。",
                category: "compound",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, id, member, seq, touchedAssetIds, history}",
                params: vec![
                    p("iid", "str", true, Value::Null, "复合资产主条目 id"),
                    p("member", "str", true, Value::Null, "目标成员 id 或相对路径"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "compound.edit_members",
                doc: "增删复合资产成员或修改成员角色（自动锁定复合策略，删主自动提拔，支持真撤销）。",
                category: "compound",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, id, seq, touchedAssetIds, history}",
                params: vec![
                    p("iid", "str", true, Value::Null, "复合资产主条目 id"),
                    p("add_ids", "list[str]|None", false, Value::Null, "新增成员条目 id 列表"),
                    p("remove_ids", "list[str]|None", false, Value::Null, "移除成员 id 或相对路径列表"),
                    p("roles", "dict|None", false, Value::Null, "更新 {member_id_or_path: role} 映射"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "compound.reconcile",
                doc: "对指定目录或全库显式触发复合资产安全重对账（P1–P7 规则；严守 bundle_suppressions 拆散豁免与 bundle_policy 锁定/豁免策略；原位库 100% 零目录污染）。",
                category: "compound",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, rootIds, dirsScanned, bundlesFormed, membersAbsorbed, primariesPromoted, touchedAssetIds, history}",
                params: vec![
                    p("root_id", "str|None", false, Value::Null, "可选：限定对账的库根 ID（缺省为全库非虚拟根）"),
                    p("dirs", "list[str]|None", false, Value::Null, "可选：限定对账的相对目录列表（空串表示根目录；缺省扫描全部候选目录）"),
                    p("dir", "str|None", false, Value::Null, "可选：单个相对目录别名（与 dirs 兼容）"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "asset.set_traits",
                doc: "批量增删资产能力特征位（AssetTraits，如 pixel_art / tileable / cmyk_print 等，支持真撤销）。",
                category: "item",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, addMask, removeMask, seq, touchedAssetIds, history}",
                params: vec![
                    p("ids", "list[str]|None", false, Value::Null, "目标条目 id 列表"),
                    p("iid", "str|None", false, Value::Null, "单条目 id（可选替代 ids）"),
                    p("add_traits", "list[str]|str|int|None", false, Value::Null, "要添加的特征名称列表或位掩码"),
                    p("remove_traits", "list[str]|str|int|None", false, Value::Null, "要移除的特征名称列表或位掩码"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            ActionDef {
                name: "asset.link",
                doc: "建立或解除跨资产双向关联（Prompt↔成图、Workflow↔成图、LoRA↔样例图、画册摘页↔原书等）。",
                category: "item",
                effect: ActionEffect::LibraryWrite,
                returns: "{action, srcId, dstId, linkKind, removed, seq, touchedAssetIds, history}",
                params: vec![
                    p("src_id", "str", true, Value::Null, "源资产 id"),
                    p("dst_id", "str", true, Value::Null, "目标资产 id"),
                    p("link_kind", "str", false, json!("related"), "关联类型（prompt_output/workflow_output/model_sample/book_excerpt/lut_reference/derived_from/related）"),
                    p("meta_json", "str|dict|None", false, Value::Null, "可选关联元数据"),
                    p("remove", "bool", false, json!(false), "true 为解除该关联"),
                    p("force", "bool", false, json!(false), "跳过占用守卫"),
                ],
            },
            // === v0.9.0 Phase 4 Safe Archive Inspection & External Extraction Actions ===
            ActionDef {
                name: "archive.list",
                doc: "只读扫描 ZIP/CBZ/EPUB 归档中央目录，返回条目树、扩展名分布、体积统计与内嵌预览路径（零磁盘写入，四级 zip-slip/symlink 熔断）。",
                category: "archive",
                effect: ActionEffect::NoWriteRequired,
                returns: "{action, id, entryCount, fileCount, dirCount, totalUncompressedBytes, totalCompressedBytes, previewEntry, isAppPackage, truncated, extHistogram, entries, treeEntries}",
                params: vec![
                    p("id", "str|None", false, Value::Null, "归档资产 id"),
                    p("iid", "str|None", false, Value::Null, "归档资产 id（兼容别名）"),
                    p("max_entries", "int", false, json!(500), "返回条目树上限（1..=5000，默认 500）"),
                ],
            },
            ActionDef {
                name: "archive.extract_entry",
                doc: "将归档内单个条目安全流式提取到库外已有目录（四级 zip-slip/符号链接/100x 炸弹/256 MiB 上限熔断；默认冲突自动重命名不静默覆盖；严禁写入任一原位或托管库目录内；MCP 上下文禁止）。",
                category: "archive",
                effect: ActionEffect::NoWriteRequired,
                returns: "{action, id, entryPath, extractedPath, bytes, crc32, renamed}",
                params: vec![
                    p("id", "str|None", false, Value::Null, "归档资产 id"),
                    p("iid", "str|None", false, Value::Null, "归档资产 id（兼容别名）"),
                    p("entry_path", "str|None", false, Value::Null, "归档内相对条目路径"),
                    p("entry", "str|None", false, Value::Null, "归档内相对条目路径（兼容别名）"),
                    p("dest_dir", "path|None", false, Value::Null, "库外已存在的绝对提取目录"),
                    p("out_dir", "path|None", false, Value::Null, "库外提取目录（兼容别名）"),
                    p("max_bytes", "int|None", false, Value::Null, "可选单条目字节上限（<= 256 MiB）"),
                    p("overwrite", "bool", false, json!(false), "同名目标已存在时是否覆盖（默认 false 自动重命名）"),
                ],
            },
        ]
    })
}

pub(crate) fn find_action(name: &str) -> Option<&'static ActionDef> {
    action_catalog().iter().find(|a| a.name == name)
}

/// Returns `true` iff `action` exists in the catalog and declares a parameter named `param`.
pub fn action_accepts_param(action: &str, param: &str) -> bool {
    find_action(action).is_some_and(|def| def.params.iter().any(|p| p.name == param))
}

pub fn list_actions() -> Vec<Value> {
    action_catalog()
        .iter()
        .map(|a| {
            let mut pmap = Map::new();
            for ps in &a.params {
                pmap.insert(
                    ps.name.into(),
                    json!({
                        "type": ps.typ,
                        "required": ps.required,
                        "default": ps.default,
                        "doc": ps.doc,
                    }),
                );
            }
            json!({
                "name": a.name,
                "doc": a.doc,
                "params": pmap,
                "needs_write": a.needs_write(),
                "dry_run": true,
                "category": a.category,
                "returns": a.returns,
            })
        })
        .collect()
}

fn type_ok(spec_type: &str, v: &Value) -> bool {
    for part in spec_type.split('|') {
        let pt = part.trim();
        if pt.starts_with("list") {
            let Some(arr) = v.as_array() else { continue };
            let inner = if let Some(idx) = pt.find('[') {
                &pt[idx + 1..pt.len() - 1]
            } else {
                ""
            };
            if inner.is_empty() || arr.iter().all(|x| type_ok(inner, x)) {
                return true;
            }
            continue;
        }
        let ok = match pt {
            "str" | "path" => v.is_string(),
            "bool" => v.is_boolean(),
            "int" => v.is_i64() || v.is_u64(),
            "float" => v.is_number(),
            "dict" => v.is_object(),
            _ => false,
        };
        if ok {
            return true;
        }
    }
    false
}

fn alias_to_canon(key: &str, valid_keys: &HashSet<&str>) -> Option<&'static str> {
    match key {
        "aiIndexingAllowed" => Some("ai_indexing_allowed"),
        "mcpVisible" => Some("mcp_visible"),
        "cloudAiAllowed" => Some("cloud_ai_allowed"),
        "renameDisk" | "renameDiskFile" => Some("rename_disk"),
        "dstPath" | "dst_path" | "newPath" | "new_path" => Some("path"),
        "assetId" | "itemId" => Some("iid"),
        "id" => {
            if valid_keys.contains("sfid") {
                Some("sfid")
            } else if valid_keys.contains("fid") {
                Some("fid")
            } else if valid_keys.contains("iid") {
                Some("iid")
            } else {
                None
            }
        }
        "gid" | "groupId" | "group_id" => Some("id"),
        "sfId" | "smartFolderId" | "smart_folder_id" => Some("sfid"),
        "folderId" => {
            if valid_keys.contains("fid") {
                Some("fid")
            } else {
                Some("folder_id")
            }
        }
        "parentId" => Some("parent_id"),
        "newName" => Some("new_name"),
        "orderBy" => Some("order_by"),
        "sortIncrease" | "increasing" => Some("sort_increase"),
        "orderedIds" | "ordered_ids" => Some("order"),
        "iconColor" => Some("icon_color"),
        "mergeTags" => Some("merge_tags"),
        "mergeFolders" => Some("merge_folders"),
        "target" => Some("dst"),
        "from" => Some("old"),
        "to" => Some("new"),
        "journalDir" => Some("journal_dir"),
        "journalPath" => Some("journal_path"),
        "includeDeleted" => Some("include_deleted"),
        "minSize" => Some("min_size"),
        "maxItems" => Some("max_items"),
        "outDir" => Some("out_dir"),
        "maxSize" => Some("max_size"),
        "preserveFolders" => Some("preserve_folders"),
        "stripMetadata" => Some("strip_metadata"),
        "colorProfile" => Some("color_profile"),
        "keepOriginalFormatOnResize" | "keepOriginalFormat" => Some("keep_original_format_on_resize"),
        "filenameTemplate" => Some("filename_template"),
        "seqStart" => Some("seq_start"),
        "seqPad" => Some("seq_pad"),
        "caseMode" | "case_mode" => Some("case"),
        "addTags" => Some("tags_add"),
        "removeTags" => Some("tags_remove"),
        "addFolders" => Some("folders_add"),
        "removeFolders" => Some("folders_remove"),
        "isDeleted" => Some("is_deleted"),
        "conflictFile" | "conflictPath" | "conflict_path" => Some("conflict_file"),
        "stripIds" => Some("strip_ids"),
        "emulateBackup" => Some("emulate_backup"),
        "payloadKind" => Some("payload_kind"),
        "bodyText" => Some("body_text"),
        "bodyJson" => Some("body_json"),
        "previewText" => Some("preview_text"),
        "codeLang" => Some("code_lang"),
        "thumbRelPath" => Some("thumb_rel_path"),
        "primaryId" => Some("primary_id"),
        "memberIds" => Some("member_ids"),
        "compoundKind" => Some("compound_kind"),
        "member_id" | "memberId" | "rel_path" | "relPath" => Some("member"),
        "addIds" => Some("add_ids"),
        "removeIds" => Some("remove_ids"),
        "addTraits" => Some("add_traits"),
        "removeTraits" => Some("remove_traits"),
        "srcId" => Some("src_id"),
        "dstId" => Some("dst_id"),
        "linkKind" => Some("link_kind"),
        "metaJson" => Some("meta_json"),
        "rootId" => Some("root_id"),
        "dirRel" | "dir_rel" => Some("dir"),
        "dirRels" | "dir_rels" => Some("dirs"),
        _ => None,
    }
}

pub(crate) fn fill_and_check(def: &ActionDef, params: &Map<String, Value>) -> WResult<Map<String, Value>> {
    let valid_keys: HashSet<&str> = def.params.iter().map(|p| p.name).collect();
    let mut normalized = Map::with_capacity(params.len());
    for (k, v) in params {
        if valid_keys.contains(k.as_str()) {
            normalized.insert(k.clone(), v.clone());
        } else if let Some(canon) = alias_to_canon(k, &valid_keys).filter(|c| valid_keys.contains(c)) {
            normalized.entry(canon.to_string()).or_insert_with(|| v.clone());
        } else {
            normalized.insert(k.clone(), v.clone());
        }
    }
    let unknown: Vec<&String> = normalized
        .keys()
        .filter(|k| !valid_keys.contains(k.as_str()))
        .collect();
    if !unknown.is_empty() {
        return Err(WriteError::BadRequest(format!(
            "{}：未知参数 {:?}",
            def.name, unknown
        )));
    }
    let miss: Vec<&str> = def
        .params
        .iter()
        .filter(|ps| ps.required && normalized.get(ps.name).is_none_or(Value::is_null))
        .map(|ps| ps.name)
        .collect();
    if !miss.is_empty() {
        return Err(WriteError::BadRequest(format!(
            "{}：缺少必填参数 {:?}",
            def.name, miss
        )));
    }
    for ps in &def.params {
        if let Some(v) = normalized.get(ps.name).filter(|v| !v.is_null()) {
            if !type_ok(ps.typ, v) {
                return Err(WriteError::BadRequest(format!(
                    "{}：参数类型不对 {}={v}（应为 {}）",
                    def.name, ps.name, ps.typ
                )));
            }
        }
    }
    let mut kw = Map::new();
    for ps in &def.params {
        let v = normalized
            .get(ps.name)
            .cloned()
            .unwrap_or_else(|| ps.default.clone());
        kw.insert(ps.name.into(), v);
    }
    Ok(kw)
}

pub(crate) fn jdir_opt(kw: &Map<String, Value>) -> Option<PathBuf> {
    kw.get("journal_dir")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
}

pub(crate) fn str_list_opt(kw: &Map<String, Value>, key: &str) -> Option<Vec<String>> {
    kw.get(key)
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn external_outputs_require_write_permission_but_not_a_library_mutation() {
        for name in ["snapshot.create", "export.transform"] {
            assert!(find_action(name).unwrap().needs_write());
            assert!(!action_mutates_library(name));
        }
        assert!(action_mutates_library("folder.create"));
        assert!(!action_mutates_library("folder.list"));
        assert!(action_mutates_library("unknown.action"));
    }
}
