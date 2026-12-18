//! Condition DSL property definitions, method lists, labels, defaults, and metadata.

use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::LazyLock;
use trove_types::shape_label;

pub const MAX_CONDITIONS: usize = 30;
pub const MAX_RULES: usize = 30;
pub const MAX_ABS_NUMBER: f64 = 1e15;

pub const STRING_METHODS: &[&str] = &[
    "equal",
    "startWith",
    "endWith",
    "contain",
    "uncontain",
    "empty",
    "not-empty",
    "regex",
];
pub const NUMERIC_METHODS: &[&str] = &["=", ">=", "<=", ">", "<", "between"];
pub const DATE_METHODS: &[&str] = &["on", "before", "after", "between", "within"];
pub const SET_METHODS: &[&str] = &["union", "intersection", "equal", "identity", "empty", "not-empty"];
pub const RATING_METHODS: &[&str] = &["equal", "unequal", "contain"];
pub const ENUM_EQ_METHODS: &[&str] = &["equal", "unequal"];
pub const COLOR_METHODS: &[&str] = &["similar", "accuracy", "grayscale"];
pub const FONT_METHODS: &[&str] = &["activate", "deactivate"];

pub fn is_no_value_method(m: &str) -> bool {
    matches!(m, "empty" | "not-empty" | "grayscale" | "activate" | "deactivate")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PropKind {
    String,
    Number,
    Date,
    Set,
    Enum,
    Color,
}

impl PropKind {
    pub fn as_str(self) -> &'static str {
        match self {
            PropKind::String => "string",
            PropKind::Number => "number",
            PropKind::Date => "date",
            PropKind::Set => "set",
            PropKind::Enum => "enum",
            PropKind::Color => "color",
        }
    }
}

pub struct PropDef {
    pub name: &'static str,
    pub label: &'static str,
    pub kind: PropKind,
    pub methods: &'static [&'static str],
    pub value_type: Option<&'static str>,
    pub field: Option<&'static str>,
    pub options: &'static [&'static str],
    pub unit: &'static [&'static str],
    pub unit_default: Option<&'static str>,
    pub unsupported: bool,
    pub has_custom_extra: bool,
}

impl PropDef {
    const fn base(
        name: &'static str,
        label: &'static str,
        kind: PropKind,
        methods: &'static [&'static str],
        value_type: Option<&'static str>,
        field: Option<&'static str>,
    ) -> Self {
        Self {
            name,
            label,
            kind,
            methods,
            value_type,
            field,
            options: &[],
            unit: &[],
            unit_default: None,
            unsupported: false,
            has_custom_extra: false,
        }
    }

    const fn str_p(name: &'static str, label: &'static str, field: Option<&'static str>) -> Self {
        Self::base(name, label, PropKind::String, STRING_METHODS, Some("string"), field)
    }

    const fn num_p(name: &'static str, label: &'static str, field: &'static str) -> Self {
        Self::base(name, label, PropKind::Number, NUMERIC_METHODS, Some("number_pair"), Some(field))
    }

    const fn date_p(name: &'static str, label: &'static str, field: &'static str) -> Self {
        Self::base(name, label, PropKind::Date, DATE_METHODS, Some("number_pair"), Some(field))
    }

    const fn set_p(name: &'static str, label: &'static str, field: &'static str) -> Self {
        Self::base(name, label, PropKind::Set, SET_METHODS, Some("string_array"), Some(field))
    }

    const fn enum_p(
        name: &'static str,
        label: &'static str,
        field: Option<&'static str>,
        options: &'static [&'static str],
    ) -> Self {
        let mut d = Self::base(name, label, PropKind::Enum, ENUM_EQ_METHODS, Some("string"), field);
        d.options = options;
        d
    }

    const fn with_options(mut self, options: &'static [&'static str]) -> Self {
        self.options = options;
        self
    }

    const fn with_unit(mut self, unit: &'static [&'static str], default: &'static str) -> Self {
        self.unit = unit;
        self.unit_default = Some(default);
        self
    }

    const fn with_methods(mut self, methods: &'static [&'static str]) -> Self {
        self.methods = methods;
        self
    }

    #[allow(dead_code)]
    const fn unsupported(mut self) -> Self {
        self.unsupported = true;
        self
    }

    const fn custom_extra(mut self) -> Self {
        self.has_custom_extra = true;
        self
    }
}

pub const PROPERTY_ORDER: &[PropDef] = &[
    PropDef::str_p("name", "标题", Some("name")),
    PropDef::str_p("url", "链接", Some("url")),
    PropDef::str_p("annotation", "注释", Some("annotation")),
    PropDef::str_p("folderName", "文件夹名", None),
    PropDef::str_p("comments", "评论", Some("comments")),
    PropDef::str_p("camera", "相机", Some("_exif_camera")),
    PropDef::str_p("lens", "镜头", Some("_exif_lens")),
    PropDef::str_p("colorSpace", "色彩空间", Some("_exif_colorSpace")),
    PropDef::str_p("prompt", "AI 提示词", Some("_ai_prompt")),
    PropDef::str_p("model", "AI 模型", Some("_ai_model")),
    PropDef::str_p("generator", "AI 生成器", Some("_ai_generator")),
    PropDef::str_p("sampler", "采样器", Some("_ai_sampler")),
    PropDef::str_p("seed", "随机种子", Some("_ai_seed")),
    PropDef::set_p("lora", "LoRA", "_ai_loras"),
    PropDef::num_p("width", "宽度", "width"),
    PropDef::num_p("height", "高度", "height"),
    PropDef::num_p("fileSize", "文件大小", "size").with_unit(&["kb", "mb"], "mb"),
    PropDef::num_p("duration", "时长", "duration").with_unit(&["s", "m", "h"], "s"),
    PropDef::num_p("bpm", "BPM", "bpm"),
    PropDef::num_p("iso", "ISO", "_exif_iso"),
    PropDef::num_p("aperture", "光圈", "_exif_aperture"),
    PropDef::num_p("focalLength", "焦距", "_exif_focalLength"),
    PropDef::num_p("shutter", "快门", "_exif_shutter"),
    PropDef::num_p("steps", "AI 步数", "_ai_steps"),
    PropDef::num_p("cfgScale", "CFG", "_ai_cfg"),
    PropDef::date_p("createTime", "创建日期", "btime"),
    PropDef::date_p("btime", "添加日期", "btime"),
    PropDef::date_p("mtime", "修改日期", "mtime"),
    PropDef::date_p("timestamp", "时间戳", "mtime"),
    PropDef::date_p("takenAt", "拍摄日期", "_exif_takenAt"),
    PropDef::set_p("tags", "标签", "tags"),
    PropDef::set_p("folders", "文件夹", "folders"),
    PropDef::set_p("person", "人物", "_people"),
    PropDef::enum_p(
        "type",
        "类型",
        Some("ext"),
        &[
            "video", "audio", "font", "image", "office", "raw", "design", "3d", "other", "url",
            "jpg", "jpeg", "png", "gif", "svg", "psd", "ai", "pdf", "bmp", "ico", "tif", "webp",
            "avif", "heic", "jxl", "glb", "usdz",
        ],
    ),
    PropDef::enum_p("triage", "审片状态", Some("_triage"), &["none", "pick", "reject"]),
    PropDef::enum_p("hasGps", "含 GPS 定位", Some("_exif_hasGps"), &["true", "false"]),
    PropDef::enum_p("isMissing", "文件缺失", Some("_isMissing"), &["true", "false"]),
    PropDef::enum_p("aiPrivacy", "AI 索引权限", Some("_aiPrivacy"), &["allowed", "blocked"]),
    PropDef::enum_p("rating", "评分", Some("star"), &["none", "1", "2", "3", "4", "5"])
        .with_methods(RATING_METHODS),
    PropDef::enum_p(
        "shape",
        "形状",
        None,
        &["landscape", "portrait", "square", "panoramic-landscape", "panoramic-portrait", "custom"],
    )
    .custom_extra(),
    PropDef::base("color", "颜色", PropKind::Color, COLOR_METHODS, Some("string"), Some("palettes")),
    PropDef::base("fontActivated", "字体已激活", PropKind::Enum, FONT_METHODS, None, Some("_fontActivated")),
    // === v0.9.0 Phase 0 Orthogonal 3D Taxonomy & Compound Condition Fields ===
    PropDef::enum_p(
        "domain",
        "资产域",
        Some("_domain"),
        &[
            "visual_2d", "motion_video", "audio_sound", "spatial_3d", "creative_ai", "typography",
            "text_code", "web_archive", "unknown",
        ],
    ),
    PropDef::enum_p("representation", "资产形态", Some("_representation"), &["atomic", "compound", "virtual", "reference"]),
    PropDef::enum_p("subtype", "资产子类", Some("_subtype"), &[]),
    PropDef::set_p("traits", "能力特征", "_traits"),
    PropDef::enum_p(
        "compoundKind",
        "复合类型",
        Some("_compoundKind"),
        &[
            "none", "raw_jpg_pair", "image_sequence", "pbr_material_set", "font_family",
            "live_photo", "project_preview_pair", "audio_stems", "icon_pack", "sprite_sheet",
            "model_3d_bundle", "mockup_pack", "web_archive_pair", "archive_container",
            "rig_2d_bundle", "custom_bundle",
        ],
    ),
    PropDef::num_p("memberCount", "成员数量", "_memberCount"),
    // === v0.9.0 Phase 1 Font Condition Fields ===
    PropDef::str_p("fontFamily", "字体家族", Some("_font_family")),
    PropDef::enum_p("fontStyle", "字体风格", Some("_font_style"), &["sans", "serif", "mono", "display", "handwriting"]),
    PropDef::str_p("fontLicense", "字体授权", Some("_font_license")),
    PropDef::enum_p("fontCjk", "CJK 覆盖", Some("_font_cjk"), &["any", "sc", "tc", "jp", "kr", "none"]),
    // === v0.9.0 Phase 2 Audio Condition Fields ===
    PropDef::str_p("audioKey", "音乐调性", Some("_audio_key")),
    PropDef::num_p("audioLufs", "响度 (LUFS)", "_audio_lufs"),
    PropDef::str_p("audioUcs", "UCS 分类", Some("_audio_ucs")),
    // === v0.9.0 Phase 3 & 4 Spatial / AIGC / Code / Document Condition Fields ===
    PropDef::num_p("meshTriangles", "三角面数", "_mesh_triangles"),
    PropDef::set_p("pbrSlots", "PBR 通道", "_pbr_slots").with_options(&[
        "albedo", "normal", "roughness", "metallic", "ao", "height", "emissive", "opacity",
    ]),
    PropDef::str_p("aigcArch", "AI 模型架构", Some("_aigc_arch")),
    PropDef::str_p("codeLang", "编程语言", Some("_code_lang")),
    PropDef::num_p("pageCount", "页数", "_page_count"),
    // === v0.9.1 Video Management Mode & Watch Footprint Condition Fields ===
    PropDef::num_p("fps", "帧率 (FPS)", "_video_fps"),
    PropDef::str_p("videoCodec", "视频编码", Some("_video_codec")),
    PropDef::enum_p(
        "aspectRatio",
        "画面比例",
        Some("_aspect_ratio"),
        &["16:9", "9:16", "2.39:1", "1:1", "4:3", "3:4", "4:5", "21:9", "other"],
    ),
    PropDef::enum_p("resolutionTier", "分辨率档位", Some("_resolution_tier"), &["8k", "6k", "4k", "2k", "1080p", "720p", "sd"]),
    PropDef::num_p("videoBitrate", "视频码率", "_video_bitrate").with_unit(&["mbps", "kbps"], "mbps"),
    PropDef::enum_p("hasAudio", "包含音轨", Some("_has_audio"), &["true", "false"]),
    PropDef::str_p("logProfile", "Log 色彩曲线", Some("_video_log_profile")),
    PropDef::num_p("videoBookmarks", "视频标记数", "_video_bookmarks"),
    PropDef::num_p("playCount", "观看次数", "_play_count"),
    PropDef::num_p("lastViewedDays", "距上次观看天数", "_last_viewed_days"),
    // === v0.9.5 Vision Quality, VLM Enrichment, Lineage, Revisions & C2PA Condition Fields (+12 -> 82) ===
    PropDef::num_p("aestheticScore", "美学评分", "_qual_aesthetic"),
    PropDef::num_p("sharpScore", "清晰度", "_qual_sharp"),
    PropDef::num_p("blurScore", "模糊度", "_qual_blur"),
    PropDef::enum_p("eyesClosed", "闭眼检测", Some("_qual_eyes_closed"), &["true", "false"]),
    PropDef::enum_p("isUtility", "工具/废片", Some("_qual_is_utility"), &["true", "false"]),
    PropDef::str_p("vlmCaption", "AI 描述", Some("_vlm_caption")),
    PropDef::str_p("vlmStyle", "AI 风格", Some("_vlm_style")),
    PropDef::str_p("vlmLighting", "AI 光影", Some("_vlm_lighting")),
    PropDef::str_p("vlmMood", "AI 氛围", Some("_vlm_mood")),
    PropDef::set_p("linkKind", "关联类型", "_link_kinds").with_options(&[
        "prompt_output",
        "workflow_output",
        "model_sample",
        "book_excerpt",
        "lut_reference",
        "derived_from",
        "related",
    ]),
    PropDef::num_p("revisionCount", "版本数量", "_rev_count"),
    PropDef::enum_p(
        "c2paSource",
        "C2PA 来源",
        Some("_c2pa_source"),
        &["none", "camera", "ai_generated", "edited", "unknown"],
    ),
    // === Photographic Tone & Continuous OKLCH Optics Fields (+8 -> 90) ===
    PropDef::enum_p(
        "toneClass",
        "摄影影调",
        Some("_tone_class"),
        &[
            "high-short",
            "high-mid",
            "high-long",
            "mid-short",
            "mid-mid",
            "mid-long",
            "low-short",
            "low-mid",
            "low-long",
            "full-bimodal",
        ],
    ),
    PropDef::num_p("toneKey", "影调明暗 (Key %)", "_tone_key"),
    PropDef::num_p("toneContrast", "影调反差 (ΔL %)", "_tone_contrast"),
    PropDef::num_p("colorHue", "OKLCH 色相 (°)", "_color_hue"),
    PropDef::num_p("colorChroma", "OKLCH 彩度 (%)", "_color_chroma"),
    PropDef::num_p("colorTemp", "色温冷暖 (-100..100)", "_color_temp"),
    PropDef::enum_p(
        "splitTone",
        "分离色调",
        Some("_split_tone"),
        &["none", "teal-orange", "cool-shadow", "warm-highlight", "duotone"],
    ),
    PropDef::enum_p("blackLifted", "胶片抬黑", Some("_tone_black_lifted"), &["true", "false"]),
];

static PROP_MAP: LazyLock<HashMap<&'static str, &'static PropDef>> = LazyLock::new(|| {
    PROPERTY_ORDER.iter().map(|p| (p.name, p)).collect()
});

pub fn canon_prop(prop: &str) -> &str {
    if prop == "ext" { "type" } else { prop }
}

pub fn prop_def(prop: &str) -> Option<&'static PropDef> {
    PROP_MAP.get(canon_prop(prop)).copied()
}

pub fn method_label(method: &str) -> &'static str {
    match method {
        "equal" => "等于",
        "unequal" => "不等于",
        "startWith" => "开头是",
        "endWith" => "结尾是",
        "contain" => "包含",
        "uncontain" => "不包含",
        "empty" => "为空",
        "not-empty" => "不为空",
        "regex" => "匹配正则",
        "=" => "=",
        ">=" => "≥",
        "<=" => "≤",
        ">" => ">",
        "<" => "<",
        "between" => "介于",
        "on" => "当天",
        "before" => "早于",
        "after" => "晚于",
        "within" => "最近",
        "union" => "有任意",
        "intersection" => "全包含",
        "identity" => "完全不含",
        "similar" => "接近",
        "accuracy" => "精确接近",
        "grayscale" => "是灰度",
        "activate" => "已激活",
        "deactivate" => "未激活",
        _ => "",
    }
}

pub fn option_label(prop: &str, value: &str) -> String {
    let mapped = match prop {
        "type" => match value {
            "video" => Some("视频"),
            "audio" => Some("音频"),
            "font" => Some("字体"),
            "image" => Some("图片"),
            "office" => Some("办公文档"),
            "raw" => Some("相机原始"),
            "other" => Some("其他"),
            "url" => Some("网页"),
            "jpg" => Some("JPG"),
            "jpeg" => Some("JPEG"),
            "png" => Some("PNG"),
            "gif" => Some("GIF"),
            "svg" => Some("SVG"),
            "psd" => Some("PSD"),
            "ai" => Some("AI"),
            "pdf" => Some("PDF"),
            "bmp" => Some("BMP"),
            "ico" => Some("ICO"),
            "tif" => Some("TIFF"),
            "webp" => Some("WebP"),
            "avif" => Some("AVIF"),
            _ => None,
        },
        "rating" => match value {
            "none" => Some("未评分"),
            "1" => Some("★1"),
            "2" => Some("★2"),
            "3" => Some("★3"),
            "4" => Some("★4"),
            "5" => Some("★5"),
            _ => None,
        },
        "shape" => match value {
            "custom" => Some("自定义比例"),
            "landscape" | "portrait" | "square" | "panoramic-landscape" | "panoramic-portrait" => {
                Some(shape_label(value))
            }
            _ => None,
        },
        "fontStyle" => match value {
            "sans" => Some("无衬线"),
            "serif" => Some("衬线"),
            "mono" => Some("等宽"),
            "display" => Some("展示 / 艺术"),
            "handwriting" => Some("手写"),
            _ => None,
        },
        "fontCjk" => match value {
            "any" => Some("任意 CJK"),
            "sc" => Some("简体中文"),
            "tc" => Some("繁体中文"),
            "jp" => Some("日文"),
            "kr" => Some("韩文"),
            "none" => Some("无 CJK"),
            _ => None,
        },
        "aspectRatio" => (value == "other").then_some("其他比例"),
        "resolutionTier" => match value {
            "8k" => Some("8K"),
            "6k" => Some("6K"),
            "4k" => Some("4K"),
            "2k" => Some("2K"),
            "1080p" => Some("1080p"),
            "720p" => Some("720p"),
            "sd" => Some("标清 SD"),
            _ => None,
        },
        "hasAudio" => match value {
            "true" => Some("有音轨"),
            "false" => Some("静音 / 无音轨"),
            _ => None,
        },
        "eyesClosed" => match value {
            "true" => Some("闭眼"),
            "false" => Some("未闭眼"),
            _ => None,
        },
        "isUtility" => match value {
            "true" => Some("工具 / 废片"),
            "false" => Some("创意素材"),
            _ => None,
        },
        "toneClass" => match value {
            "high-short" => Some("高短调"),
            "high-mid" => Some("高中调"),
            "high-long" => Some("高长调"),
            "mid-short" => Some("中短调"),
            "mid-mid" => Some("中中调"),
            "mid-long" => Some("中长调"),
            "low-short" => Some("低短调"),
            "low-mid" => Some("低中调"),
            "low-long" => Some("低长调"),
            "full-bimodal" => Some("全长调 / 双峰"),
            _ => None,
        },
        "splitTone" => match value {
            "none" => Some("无分离"),
            "teal-orange" => Some("青橙电影"),
            "cool-shadow" => Some("冷暗部"),
            "warm-highlight" => Some("暖高光"),
            "duotone" => Some("双色调"),
            _ => None,
        },
        "blackLifted" => match value {
            "true" => Some("胶片抬黑"),
            "false" => Some("实黑 / 未抬黑"),
            _ => None,
        },
        "linkKind" => match value {
            "prompt_output" => Some("提示词产出"),
            "workflow_output" => Some("工作流产出"),
            "model_sample" => Some("模型样例"),
            "book_excerpt" => Some("书籍摘录"),
            "lut_reference" => Some("LUT 参考"),
            "derived_from" => Some("衍生来源"),
            "related" => Some("相关资产"),
            _ => None,
        },
        "c2paSource" => match value {
            "none" => Some("无 C2PA"),
            "camera" => Some("相机实拍"),
            "ai_generated" => Some("AI 生成"),
            "edited" => Some("后期编辑"),
            "unknown" => Some("未知来源"),
            _ => None,
        },
        _ => None,
    };
    mapped.map(str::to_string).unwrap_or_else(|| value.to_string())
}

pub fn default_rule(prop_in: &str) -> Value {
    let prop = canon_prop(prop_in);
    let d = prop_def(prop).unwrap_or_else(|| prop_def("name").unwrap());
    match prop {
        "width" | "height" => json!({"property": prop, "method": ">", "value": [480, 0]}),
        "fileSize" => json!({"property": prop, "method": ">", "value": [1, 0], "unit": "mb"}),
        "duration" => json!({"property": prop, "method": "<=", "value": [30, 0], "unit": "s"}),
        "bpm" => json!({"property": prop, "method": ">=", "value": [120, 0]}),
        "audioKey" => json!({"property": prop, "method": "equal", "value": "8A"}),
        "audioLufs" => json!({"property": prop, "method": ">=", "value": [-14, 0]}),
        "audioUcs" | "aigcArch" | "logProfile" => json!({"property": prop, "method": "contain", "value": ""}),
        "meshTriangles" => json!({"property": prop, "method": ">=", "value": [10000, 0]}),
        "pbrSlots" => json!({"property": prop, "method": "intersection", "value": ["normal"]}),
        "codeLang" => json!({"property": prop, "method": "equal", "value": "rust"}),
        "pageCount" => json!({"property": prop, "method": ">=", "value": [10, 0]}),
        "fps" => json!({"property": prop, "method": ">=", "value": [60, 0]}),
        "videoCodec" => json!({"property": prop, "method": "contain", "value": "prores"}),
        "aspectRatio" => json!({"property": prop, "method": "equal", "value": "16:9"}),
        "resolutionTier" => json!({"property": prop, "method": "equal", "value": "4k"}),
        "videoBitrate" => json!({"property": prop, "method": ">=", "value": [50, 0], "unit": "mbps"}),
        "hasAudio" => json!({"property": prop, "method": "equal", "value": "true"}),
        "videoBookmarks" | "playCount" | "revisionCount" => {
            json!({"property": prop, "method": ">=", "value": [1, 0]})
        }
        "lastViewedDays" => json!({"property": prop, "method": ">=", "value": [30, 0]}),
        "aestheticScore" => json!({"property": prop, "method": ">=", "value": [0.7, 0]}),
        "sharpScore" => json!({"property": prop, "method": ">=", "value": [0.6, 0]}),
        "blurScore" => json!({"property": prop, "method": "<=", "value": [0.3, 0]}),
        "eyesClosed" | "isUtility" => json!({"property": prop, "method": "equal", "value": "true"}),
        "vlmCaption" | "vlmStyle" | "vlmLighting" | "vlmMood" => {
            json!({"property": prop, "method": "contain", "value": ""})
        }
        "linkKind" => json!({"property": prop, "method": "union", "value": ["model_sample"]}),
        "c2paSource" => json!({"property": prop, "method": "equal", "value": "camera"}),
        "toneClass" => json!({"property": prop, "method": "equal", "value": "low-short"}),
        "toneKey" => json!({"property": prop, "method": "between", "value": [0, 35]}),
        "toneContrast" => json!({"property": prop, "method": "between", "value": [0, 38]}),
        "colorHue" => json!({"property": prop, "method": "between", "value": [200, 260]}),
        "colorChroma" => json!({"property": prop, "method": "between", "value": [8, 28]}),
        "colorTemp" => json!({"property": prop, "method": "<=", "value": [-15, 0]}),
        "splitTone" => json!({"property": prop, "method": "equal", "value": "teal-orange"}),
        "blackLifted" => json!({"property": prop, "method": "equal", "value": "true"}),
        "iso" => json!({"property": prop, "method": ">", "value": [100, 0]}),
        "aperture" => json!({"property": prop, "method": ">", "value": [3.5, 0]}),
        "focalLength" => json!({"property": prop, "method": ">", "value": [20.0, 0]}),
        "shutter" => json!({"property": prop, "method": ">", "value": [0.01, 0]}),
        "color" => json!({"property": prop, "method": "similar", "value": "#0087EF"}),
        "shape" => json!({"property": prop, "method": "equal", "value": "landscape"}),
        "rating" => json!({"property": prop, "method": "equal", "value": "5"}),
        "type" => json!({"property": prop, "method": "equal", "value": "video"}),
        "fontActivated" => json!({"property": prop, "method": "activate"}),
        "fontStyle" => json!({"property": prop, "method": "equal", "value": "sans"}),
        "fontCjk" => json!({"property": prop, "method": "equal", "value": "any"}),
        _ => match d.kind {
            PropKind::Date => json!({"property": prop, "method": "within", "value": [30]}),
            PropKind::Set => json!({"property": prop, "method": "intersection", "value": []}),
            PropKind::Number => json!({"property": prop, "method": ">", "value": [0, 0]}),
            PropKind::Enum => json!({
                "property": prop,
                "method": d.methods.first().copied().unwrap_or("equal"),
                "value": d.options.first().copied().unwrap_or(""),
            }),
            _ => json!({"property": prop, "method": "contain", "value": ""}),
        },
    }
}

pub fn fields_meta() -> Vec<Value> {
    PROPERTY_ORDER
        .iter()
        .map(|d| {
            let no_val: Vec<&str> = d.methods.iter().copied().filter(|m| is_no_value_method(m)).collect();
            let opt_labels: serde_json::Map<String, Value> = d
                .options
                .iter()
                .map(|&o| (o.to_string(), Value::String(option_label(d.name, o))))
                .collect();
            let method_labels: serde_json::Map<String, Value> = d
                .methods
                .iter()
                .map(|&m| {
                    let lbl = method_label(m);
                    (m.to_string(), Value::String(if lbl.is_empty() { m } else { lbl }.to_string()))
                })
                .collect();
            json!({
                "property": d.name,
                "label": d.label,
                "kind": d.kind.as_str(),
                "methods": d.methods,
                "valueType": d.value_type,
                "options": d.options,
                "unit": d.unit,
                "unitDefault": d.unit_default,
                "unsupported": d.unsupported,
                "noValueMethods": no_val,
                "default": default_rule(d.name),
                "optionLabels": opt_labels,
                "methodLabels": method_labels,
            })
        })
        .collect()
}
