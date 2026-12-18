import Foundation

struct SmartFolderItem: Identifiable {
    let id: String
    let name: String
    let icon: String?
    let iconColor: String?
    let count: Int?
    let conditions: [[String: Any]]

    var conditionGroups: [SmartFolderConditionGroup] {
        conditions.compactMap(SmartFolderConditionGroup.init(dict:))
    }

    init?(dict: [String: Any]) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let name = FFIJSON.str(dict, "name") else { return nil }
        self.id = id
        self.name = name
        self.icon = FFIJSON.nonEmptyStr(dict, "icon")
        self.iconColor = FFIJSON.nonEmptyStr(dict, "iconColor", "icon_color")
        self.count = FFIJSON.int(dict, "count")
        if let arr = FFIJSON.dictArray(dict, "conditions") {
            self.conditions = arr
        } else if let obj = FFIJSON.dict(dict, "conditions") {
            self.conditions = [obj]
        } else if let str = FFIJSON.str(dict, "conditions", "conditions_json"),
                  let data = str.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data)
        {
            if let arr = parsed as? [[String: Any]] {
                self.conditions = arr
            } else if let obj = parsed as? [String: Any] {
                self.conditions = [obj]
            } else {
                self.conditions = []
            }
        } else {
            self.conditions = []
        }
    }
}

struct SmartFolderConditionRule: Identifiable, Hashable, Sendable {
    var id: UUID
    var property: String
    var method: String
    var stringValue: String
    var listValues: [String]
    var numberValue: Double
    var numberValueMax: Double
    var unit: String?

    init(
        id: UUID = UUID(),
        property: String,
        method: String,
        stringValue: String = "",
        listValues: [String] = [],
        numberValue: Double = 0,
        numberValueMax: Double = 0,
        unit: String? = nil
    ) {
        self.id = id
        self.property = property == "ext" ? "type" : property
        self.method = method
        self.stringValue = stringValue
        self.listValues = listValues
        self.numberValue = numberValue
        self.numberValueMax = numberValueMax
        self.unit = unit
    }

    static var propertyGroups: [(title: String, properties: [String])] {
        [
            (TroveL10n.t("models.s2.cond.group.basic", fallback: "基础与分类"), [
                "tags", "folders", "folderName", "type", "rating", "name", "annotation", "comments", "url",
                "domain", "representation", "subtype", "traits", "compoundKind", "memberCount",
                "triage", "isMissing", "aiPrivacy", "person",
            ]),
            (TroveL10n.t("models.s2.cond.group.dimensions", fallback: "尺寸、色彩与日期"), [
                "width", "height", "fileSize", "shape", "color",
                "toneClass", "toneKey", "toneContrast", "colorHue", "colorChroma", "colorTemp",
                "splitTone", "blackLifted",
                "btime", "mtime", "takenAt",
            ]),
            (TroveL10n.t("models.v095.cond.group.ai_quality_vlm", fallback: "AI 画质与 VLM 语义"), [
                "aestheticScore", "sharpScore", "blurScore", "eyesClosed", "isUtility",
                "vlmCaption", "vlmStyle", "vlmLighting", "vlmMood",
            ]),
            (TroveL10n.t("models.v095.cond.group.provenance", fallback: "版本链、血缘与凭证 (C2PA)"), [
                "linkKind", "revisionCount", "c2paSource",
            ]),
            (TroveL10n.t("models.s2.cond.group.exif", fallback: "摄影与 EXIF"), [
                "camera", "lens", "colorSpace", "iso", "aperture", "focalLength", "shutter", "hasGps",
            ]),
            (TroveL10n.t("models.s2.cond.group.video", fallback: "视频与观看足迹"), [
                "duration", "fps", "videoCodec", "aspectRatio", "resolutionTier", "videoBitrate",
                "hasAudio", "logProfile", "videoBookmarks", "playCount", "lastViewedDays",
            ]),
            (TroveL10n.t("models.s2.cond.group.aigc", fallback: "AIGC 生成参数"), [
                "prompt", "model", "generator", "sampler", "seed", "lora", "steps", "cfgScale", "aigcArch",
            ]),
            (TroveL10n.t("models.s2.cond.group.typography", fallback: "字体排版"), [
                "fontFamily", "fontStyle", "fontLicense", "fontCjk", "fontActivated",
            ]),
            (TroveL10n.t("models.s2.cond.group.audio", fallback: "音频与音效"), [
                "bpm", "audioKey", "audioLufs", "audioUcs",
            ]),
            (TroveL10n.t("models.s2.cond.group.3d_code_docs", fallback: "3D、代码与文档"), [
                "meshTriangles", "pbrSlots", "codeLang", "pageCount",
            ]),
        ]
    }

    static let supportedProperties: [String] = propertyGroups.flatMap(\.properties)

    static var traitOptions: [(value: String, label: String)] {
        [
            ("animated", TroveL10n.t("models.s2.trait.animated", fallback: "动图 / 动画")),
            ("hdr", TroveL10n.t("models.s2.trait.hdr", fallback: "HDR 高动态")),
            ("wide_gamut", TroveL10n.t("models.s2.trait.wide_gamut", fallback: "广色域")),
            ("camera_raw", TroveL10n.t("models.s2.trait.camera_raw", fallback: "相机 RAW")),
            ("has_alpha", TroveL10n.t("models.s2.trait.has_alpha", fallback: "含透明通道")),
            ("has_gps", TroveL10n.t("models.s2.trait.has_gps", fallback: "含 GPS 定位")),
            ("has_ai_meta", TroveL10n.t("models.s2.trait.has_ai_meta", fallback: "含 AIGC 元数据")),
            ("vector", TroveL10n.t("models.s2.trait.vector", fallback: "矢量图形")),
            ("pixel_art", TroveL10n.t("models.s2.trait.pixel_art", fallback: "像素画")),
            ("tileable", TroveL10n.t("models.s2.trait.tileable", fallback: "无缝贴图")),
            ("multi_artboard", TroveL10n.t("models.s2.trait.multi_artboard", fallback: "多画板")),
            ("raw_jpg_pair", TroveL10n.t("models.s2.trait.raw_jpg_pair", fallback: "RAW+JPG 成对")),
            ("log_color_space", TroveL10n.t("models.s2.trait.log_color_space", fallback: "Log 色彩曲线")),
            ("vfx_overlay", TroveL10n.t("models.s2.trait.vfx_overlay", fallback: "VFX 叠加层")),
            ("interactive_motion", TroveL10n.t("models.s2.trait.interactive_motion", fallback: "交互动效 (Lottie/Rive)")),
            ("image_sequence", TroveL10n.t("models.s2.trait.image_sequence", fallback: "序列帧")),
            ("audio_waveform", TroveL10n.t("models.s2.trait.audio_waveform", fallback: "音频波形")),
            ("audio_stems", TroveL10n.t("models.s2.trait.audio_stems", fallback: "音频分轨")),
            ("has_transcript", TroveL10n.t("models.s2.trait.has_transcript", fallback: "含字幕/转写")),
            ("scene_3d", TroveL10n.t("models.s2.trait.scene_3d", fallback: "3D 场景/模型")),
            ("pbr_material", TroveL10n.t("models.s2.trait.pbr_material", fallback: "PBR 材质套组")),
            ("hdri_360", "360° HDRI"),
            ("lut_3d", "3D LUT"),
            ("variable_font", TroveL10n.t("models.s2.trait.variable_font", fallback: "可变字体")),
            ("font_cjk", TroveL10n.t("models.s2.trait.font_cjk", fallback: "支持 CJK 字符")),
            ("prompt_template", TroveL10n.t("models.s2.trait.prompt_template", fallback: "提示词模板")),
            ("code_snippet", TroveL10n.t("models.s2.trait.code_snippet", fallback: "代码片段")),
            ("ebook_spread", TroveL10n.t("models.s2.trait.ebook_spread", fallback: "电子书 / 漫画")),
            ("archive_inspectable", TroveL10n.t("models.s2.trait.archive_inspectable", fallback: "可透视归档")),
            ("web_bookmark", TroveL10n.t("models.s2.trait.web_bookmark", fallback: "网页书签")),
            ("live_photo", TroveL10n.t("models.s2.trait.live_photo", fallback: "实况照片")),
            ("is_compound", TroveL10n.t("models.s2.trait.is_compound", fallback: "复合资产")),
            ("is_virtual", TroveL10n.t("models.s2.trait.is_virtual", fallback: "虚拟资产")),
        ]
    }

    static let pbrSlotOptions: [(value: String, label: String)] = [
        ("albedo", "Albedo / BaseColor"),
        ("normal", "Normal"),
        ("roughness", "Roughness"),
        ("metallic", "Metallic"),
        ("ao", "Ambient Occlusion (AO)"),
        ("height", "Height / Displacement"),
        ("emissive", "Emissive"),
        ("opacity", "Opacity"),
    ]

    static var linkKindOptions: [(value: String, label: String)] {
        [
            ("prompt_output", TroveL10n.t("models.v095.link.prompt_output", fallback: "提示词产出 (prompt_output)")),
            ("workflow_output", TroveL10n.t("models.v095.link.workflow_output", fallback: "工作流产出 (workflow_output)")),
            ("model_sample", TroveL10n.t("models.v095.link.model_sample", fallback: "模型示例图 (model_sample)")),
            ("book_excerpt", TroveL10n.t("models.v095.link.book_excerpt", fallback: "画册摘页 (book_excerpt)")),
            ("lut_reference", TroveL10n.t("models.v095.link.lut_reference", fallback: "LUT 调色参考 (lut_reference)")),
            ("derived_from", TroveL10n.t("models.v095.link.derived_from", fallback: "衍生来源 (derived_from)")),
            ("related", TroveL10n.t("models.v095.link.related", fallback: "关联参考 (related)")),
        ]
    }

    static func enumOptions(for prop: String) -> [(value: String, label: String)]? {
        switch canonicalProperty(prop) {
        case "eyesClosed":
            return [
                ("true", TroveL10n.t("models.v095.enum.eyes_closed.true", fallback: "闭眼")),
                ("false", TroveL10n.t("models.v095.enum.eyes_closed.false", fallback: "睁眼 / 正常")),
            ]
        case "isUtility":
            return [
                ("true", TroveL10n.t("models.v095.enum.is_utility.true", fallback: "功能性杂图 / 截屏")),
                ("false", TroveL10n.t("models.v095.enum.is_utility.false", fallback: "非杂图 / 创作素材")),
            ]
        case "c2paSource":
            return [
                ("none", TroveL10n.t("models.v095.enum.c2pa.none", fallback: "无 C2PA 凭证")),
                ("camera", TroveL10n.t("models.v095.enum.c2pa.camera", fallback: "相机实拍 (Camera)")),
                ("ai_generated", TroveL10n.t("models.v095.enum.c2pa.ai_generated", fallback: "AI 生成 (AI Generated)")),
                ("edited", TroveL10n.t("models.v095.enum.c2pa.edited", fallback: "后期编辑 (Edited)")),
                ("unknown", TroveL10n.t("models.v095.enum.c2pa.unknown", fallback: "其他签名来源 (Unknown)")),
            ]
        case "toneClass":
            return [
                ("high-short", TroveL10n.t("tone.cell.high_short", fallback: "高短调")),
                ("high-mid", TroveL10n.t("tone.cell.high_mid", fallback: "高中调")),
                ("high-long", TroveL10n.t("tone.cell.high_long", fallback: "高长调")),
                ("mid-short", TroveL10n.t("tone.cell.mid_short", fallback: "中短调")),
                ("mid-mid", TroveL10n.t("tone.cell.mid_mid", fallback: "中中调")),
                ("mid-long", TroveL10n.t("tone.cell.mid_long", fallback: "中长调")),
                ("low-short", TroveL10n.t("tone.cell.low_short", fallback: "低短调")),
                ("low-mid", TroveL10n.t("tone.cell.low_mid", fallback: "低中调")),
                ("low-long", TroveL10n.t("tone.cell.low_long", fallback: "低长调")),
                ("full-bimodal", TroveL10n.t("tone.special.bimodal", fallback: "全长调 / 双峰")),
            ]
        case "splitTone":
            return [
                ("none", TroveL10n.t("tone.split.none", fallback: "无分离")),
                ("teal-orange", TroveL10n.t("tone.split.teal_orange", fallback: "青橙电影")),
                ("cool-shadow", TroveL10n.t("tone.split.cool_shadow", fallback: "冷暗部")),
                ("warm-highlight", TroveL10n.t("tone.split.warm_highlight", fallback: "暖高光")),
                ("duotone", TroveL10n.t("tone.split.duotone", fallback: "双色调")),
            ]
        case "blackLifted":
            return [
                ("true", TroveL10n.t("tone.special.black_lifted", fallback: "胶片抬黑")),
                ("false", TroveL10n.t("tone.special.black_solid", fallback: "实黑 / 未抬黑")),
            ]
        case "triage":
            return [
                ("none", TroveL10n.t("models.s2.enum.triage.none", fallback: "未标记")),
                ("pick", TroveL10n.t("models.s2.enum.triage.pick", fallback: "精选 (Pick)")),
                ("reject", TroveL10n.t("models.s2.enum.triage.reject", fallback: "淘汰 (Reject)")),
            ]
        case "hasGps":
            return [
                ("true", TroveL10n.t("models.s2.enum.gps.true", fallback: "包含 GPS")),
                ("false", TroveL10n.t("models.s2.enum.gps.false", fallback: "不含 GPS")),
            ]
        case "isMissing":
            return [
                ("true", TroveL10n.t("models.s2.enum.missing.true", fallback: "原文件缺失")),
                ("false", TroveL10n.t("models.s2.enum.missing.false", fallback: "原文件正常")),
            ]
        case "aiPrivacy":
            return [
                ("allowed", TroveL10n.t("models.s2.enum.ai_privacy.allowed", fallback: "允许 AI 索引")),
                ("blocked", TroveL10n.t("models.s2.enum.ai_privacy.blocked", fallback: "禁止 AI 索引")),
            ]
        case "hasAudio":
            return [
                ("true", TroveL10n.t("models.s2.enum.audio.true", fallback: "包含音轨")),
                ("false", TroveL10n.t("models.s2.enum.audio.false", fallback: "无音轨")),
            ]
        case "fontStyle":
            return [
                ("sans", TroveL10n.t("models.s2.enum.font_style.sans", fallback: "无衬线 (Sans)")),
                ("serif", TroveL10n.t("models.s2.enum.font_style.serif", fallback: "衬线 (Serif)")),
                ("mono", TroveL10n.t("models.s2.enum.font_style.mono", fallback: "等宽 (Mono)")),
                ("display", TroveL10n.t("models.s2.enum.font_style.display", fallback: "展示 / 标题 (Display)")),
                ("handwriting", TroveL10n.t("models.s2.enum.font_style.handwriting", fallback: "手写 / 书法")),
            ]
        case "fontCjk":
            return [
                ("any", TroveL10n.t("models.s2.enum.font_cjk.any", fallback: "任意 CJK")),
                ("sc", TroveL10n.t("models.s2.enum.font_cjk.sc", fallback: "简体中文 (SC)")),
                ("tc", TroveL10n.t("models.s2.enum.font_cjk.tc", fallback: "繁体中文 (TC)")),
                ("jp", TroveL10n.t("models.s2.enum.font_cjk.jp", fallback: "日文 (JP)")),
                ("kr", TroveL10n.t("models.s2.enum.font_cjk.kr", fallback: "韩文 (KR)")),
                ("none", TroveL10n.t("models.s2.enum.font_cjk.none", fallback: "不含 CJK")),
            ]
        case "aspectRatio":
            return [
                ("16:9", TroveL10n.t("models.s2.enum.aspect.16_9", fallback: "16:9 横屏")),
                ("9:16", TroveL10n.t("models.s2.enum.aspect.9_16", fallback: "9:16 竖屏")),
                ("2.39:1", TroveL10n.t("models.s2.enum.aspect.239_1", fallback: "2.39:1 宽银幕")),
                ("21:9", TroveL10n.t("models.s2.enum.aspect.21_9", fallback: "21:9 超宽")),
                ("1:1", TroveL10n.t("models.s2.enum.aspect.1_1", fallback: "1:1 方形")),
                ("4:3", TroveL10n.t("models.s2.enum.aspect.4_3", fallback: "4:3 传统")),
                ("3:4", TroveL10n.t("models.s2.enum.aspect.3_4", fallback: "3:4 竖版")),
                ("4:5", TroveL10n.t("models.s2.enum.aspect.4_5", fallback: "4:5 社媒竖版")),
                ("other", TroveL10n.t("models.s2.enum.aspect.other", fallback: "其他比例")),
            ]
        case "resolutionTier":
            return [
                ("8k", "8K"),
                ("6k", "6K"),
                ("4k", "4K"),
                ("2k", "2K"),
                ("1080p", "1080p"),
                ("720p", "720p"),
                ("sd", TroveL10n.t("models.s2.enum.res.sd", fallback: "标清 (SD)")),
            ]
        default:
            return nil
        }
    }

    static func canonicalProperty(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "ext" ? "type" : trimmed
    }

    static func isNoValueMethod(_ method: String) -> Bool {
        method == "empty" || method == "not-empty" || method == "grayscale"
            || method == "activate" || method == "deactivate"
    }

    static func isSetProperty(_ prop: String) -> Bool {
        switch canonicalProperty(prop) {
        case "tags", "folders", "person", "traits", "lora", "pbrSlots", "linkKind":
            return true
        default:
            return false
        }
    }

    static func isNumericProperty(_ prop: String) -> Bool {
        switch canonicalProperty(prop) {
        case "width", "height", "fileSize", "duration", "iso", "aperture", "focalLength", "shutter",
             "memberCount", "bpm", "steps", "cfgScale", "audioLufs", "meshTriangles", "pageCount",
             "fps", "videoBitrate", "videoBookmarks", "playCount", "lastViewedDays",
             "aestheticScore", "sharpScore", "blurScore", "revisionCount",
             "toneKey", "toneContrast", "colorHue", "colorChroma", "colorTemp":
            return true
        default:
            return false
        }
    }

    static func isDateProperty(_ prop: String) -> Bool {
        switch canonicalProperty(prop) {
        case "btime", "mtime", "createTime", "timestamp", "takenAt":
            return true
        default:
            return false
        }
    }

    static func methods(for prop: String) -> [String] {
        let p = canonicalProperty(prop)
        if isSetProperty(p) {
            return ["intersection", "union", "equal", "identity", "empty", "not-empty"]
        }
        if isNumericProperty(p) {
            return [">=", "<=", "=", ">", "<", "between"]
        }
        if isDateProperty(p) {
            return ["within", "on", "before", "after", "between"]
        }
        switch p {
        case "rating":
            return ["contain", "equal", "unequal"]
        case "fontActivated":
            return ["activate", "deactivate"]
        case "type", "shape", "domain", "representation", "compoundKind", "subtype",
             "triage", "hasGps", "isMissing", "aiPrivacy", "fontStyle", "fontCjk",
             "aspectRatio", "resolutionTier", "hasAudio",
             "eyesClosed", "isUtility", "c2paSource",
             "toneClass", "splitTone", "blackLifted":
            return ["equal", "unequal"]
        case "color":
            return ["similar", "accuracy", "grayscale"]
        default:
            return ["contain", "uncontain", "equal", "startWith", "endWith", "empty", "not-empty", "regex"]
        }
    }

    static func propertyLabel(_ prop: String) -> String {
        switch canonicalProperty(prop) {
        case "tags": return TroveL10n.t("model.cond.prop.tags", fallback: "标签")
        case "domain": return TroveL10n.t("groupby.domain", fallback: "资产域")
        case "representation": return TroveL10n.t("groupby.representation", fallback: "载体形态")
        case "subtype": return TroveL10n.t("models.s2.prop.subtype", fallback: "资产子类")
        case "traits": return TroveL10n.t("filter.traits", fallback: "特征标志")
        case "compoundKind": return TroveL10n.t("compound.label", fallback: "复合资产类型")
        case "memberCount": return TroveL10n.t("compound.member_count", fallback: "成员数量")
        case "type": return TroveL10n.t("model.cond.prop.type", fallback: "类型 / 扩展名")
        case "rating": return TroveL10n.t("model.sort.star", fallback: "评分")
        case "folders": return TroveL10n.t("model.cond.prop.folders", fallback: "文件夹")
        case "folderName": return TroveL10n.t("model.cond.prop.folder_name", fallback: "文件夹名")
        case "name": return TroveL10n.t("model.sort.name", fallback: "名称")
        case "annotation": return TroveL10n.t("model.cond.prop.annotation", fallback: "注释")
        case "comments": return TroveL10n.t("models.v095.prop.comments", fallback: "评论与时间标记")
        case "url": return TroveL10n.t("model.cond.prop.url", fallback: "来源链接")
        // v0.9.5 AI Quality, VLM & Provenance
        case "aestheticScore": return TroveL10n.t("models.v095.prop.aesthetic_score", fallback: "美学评分")
        case "sharpScore": return TroveL10n.t("models.v095.prop.sharp_score", fallback: "锐度评分")
        case "blurScore": return TroveL10n.t("models.v095.prop.blur_score", fallback: "模糊度")
        case "eyesClosed": return TroveL10n.t("models.v095.prop.eyes_closed", fallback: "闭眼检测")
        case "isUtility": return TroveL10n.t("models.v095.prop.is_utility", fallback: "功能性杂图")
        case "vlmCaption": return TroveL10n.t("models.v095.prop.vlm_caption", fallback: "VLM 画面描述")
        case "vlmStyle": return TroveL10n.t("models.v095.prop.vlm_style", fallback: "VLM 视觉风格")
        case "vlmLighting": return TroveL10n.t("models.v095.prop.vlm_lighting", fallback: "VLM 布光方式")
        case "vlmMood": return TroveL10n.t("models.v095.prop.vlm_mood", fallback: "VLM 氛围情绪")
        case "linkKind": return TroveL10n.t("models.v095.prop.link_kind", fallback: "关联血缘类型")
        case "revisionCount": return TroveL10n.t("models.v095.prop.revision_count", fallback: "历史版本数")
        case "c2paSource": return TroveL10n.t("models.v095.prop.c2pa_source", fallback: "C2PA 内容来源")
        case "camera": return TroveL10n.t("model.cond.prop.camera", fallback: "相机")
        case "lens": return TroveL10n.t("models.s2.prop.lens", fallback: "镜头")
        case "colorSpace": return TroveL10n.t("models.s2.prop.color_space", fallback: "色彩空间")
        case "iso": return "ISO"
        case "aperture": return TroveL10n.t("model.cond.prop.aperture", fallback: "光圈")
        case "focalLength": return TroveL10n.t("model.cond.prop.focal", fallback: "焦距")
        case "shutter": return TroveL10n.t("model.cond.prop.shutter", fallback: "快门")
        case "hasGps": return TroveL10n.t("models.s2.prop.has_gps", fallback: "含 GPS 定位")
        case "width": return TroveL10n.t("model.cond.prop.width", fallback: "宽度")
        case "height": return TroveL10n.t("model.cond.prop.height", fallback: "高度")
        case "fileSize": return TroveL10n.t("model.sort.size", fallback: "文件大小")
        case "duration": return TroveL10n.t("model.sort.duration", fallback: "时长")
        case "btime", "createTime": return TroveL10n.t("model.cond.prop.btime", fallback: "导入日期")
        case "mtime", "timestamp": return TroveL10n.t("model.cond.prop.mtime", fallback: "修改日期")
        case "takenAt": return TroveL10n.t("models.s2.prop.taken_at", fallback: "拍摄日期")
        case "shape": return TroveL10n.t("model.cond.prop.shape", fallback: "比例版式")
        case "color": return TroveL10n.t("model.cond.prop.color", fallback: "色彩")
        case "toneClass": return TroveL10n.t("tone.cond.prop.tone_class", fallback: "摄影影调")
        case "toneKey": return TroveL10n.t("tone.cond.prop.tone_key", fallback: "影调明暗 (Key %)")
        case "toneContrast": return TroveL10n.t("tone.cond.prop.tone_contrast", fallback: "影调反差 (ΔL %)")
        case "colorHue": return TroveL10n.t("tone.cond.prop.color_hue", fallback: "OKLCH 色相 (°)")
        case "colorChroma": return TroveL10n.t("tone.cond.prop.color_chroma", fallback: "OKLCH 彩度 (%)")
        case "colorTemp": return TroveL10n.t("tone.cond.prop.color_temp", fallback: "色温冷暖")
        case "splitTone": return TroveL10n.t("tone.cond.prop.split_tone", fallback: "分离色调")
        case "blackLifted": return TroveL10n.t("tone.cond.prop.black_lifted", fallback: "胶片抬黑")
        case "person": return TroveL10n.t("scope.people", fallback: "人物")
        case "triage": return TroveL10n.t("models.s2.prop.triage", fallback: "审片状态")
        case "isMissing": return TroveL10n.t("models.s2.prop.is_missing", fallback: "原文件缺失")
        case "aiPrivacy": return TroveL10n.t("models.s2.prop.ai_privacy", fallback: "AI 索引权限")
        // Video & Watch
        case "fps": return TroveL10n.t("models.s2.prop.fps", fallback: "帧率 (FPS)")
        case "videoCodec": return TroveL10n.t("models.s2.prop.video_codec", fallback: "视频编码")
        case "aspectRatio": return TroveL10n.t("models.s2.prop.aspect_ratio", fallback: "画面比例")
        case "resolutionTier": return TroveL10n.t("models.s2.prop.resolution_tier", fallback: "分辨率档位")
        case "videoBitrate": return TroveL10n.t("models.s2.prop.video_bitrate", fallback: "视频码率")
        case "hasAudio": return TroveL10n.t("models.s2.prop.has_audio", fallback: "包含音轨")
        case "logProfile": return TroveL10n.t("models.s2.prop.log_profile", fallback: "Log 色彩曲线")
        case "videoBookmarks": return TroveL10n.t("models.s2.prop.video_bookmarks", fallback: "视频标记数")
        case "playCount": return TroveL10n.t("models.s2.prop.play_count", fallback: "观看次数")
        case "lastViewedDays": return TroveL10n.t("models.s2.prop.last_viewed_days", fallback: "距上次观看天数")
        // AIGC
        case "prompt": return TroveL10n.t("models.s2.prop.prompt", fallback: "AI 提示词")
        case "model": return TroveL10n.t("models.s2.prop.model", fallback: "AI 模型")
        case "generator": return TroveL10n.t("models.s2.prop.generator", fallback: "AI 生成器")
        case "sampler": return TroveL10n.t("models.s2.prop.sampler", fallback: "采样器")
        case "seed": return TroveL10n.t("models.s2.prop.seed", fallback: "随机种子")
        case "lora": return "LoRA"
        case "steps": return TroveL10n.t("models.s2.prop.steps", fallback: "AI 步数")
        case "cfgScale": return TroveL10n.t("models.s2.prop.cfg_scale", fallback: "CFG 强度")
        case "aigcArch": return TroveL10n.t("models.s2.prop.aigc_arch", fallback: "AI 模型架构")
        // Typography
        case "fontFamily": return TroveL10n.t("models.s2.prop.font_family", fallback: "字体家族")
        case "fontStyle": return TroveL10n.t("models.s2.prop.font_style", fallback: "字体风格")
        case "fontLicense": return TroveL10n.t("models.s2.prop.font_license", fallback: "字体授权")
        case "fontCjk": return TroveL10n.t("models.s2.prop.font_cjk", fallback: "CJK 覆盖")
        case "fontActivated": return TroveL10n.t("models.s2.prop.font_activated", fallback: "字体激活状态")
        // Audio
        case "bpm": return TroveL10n.t("models.s2.prop.bpm", fallback: "BPM 速度")
        case "audioKey": return TroveL10n.t("models.s2.prop.audio_key", fallback: "音乐调性")
        case "audioLufs": return TroveL10n.t("models.s2.prop.audio_lufs", fallback: "响度 (LUFS)")
        case "audioUcs": return TroveL10n.t("models.s2.prop.audio_ucs", fallback: "UCS 音效分类")
        // 3D / Code / Docs
        case "meshTriangles": return TroveL10n.t("models.s2.prop.mesh_triangles", fallback: "三角面数")
        case "pbrSlots": return TroveL10n.t("models.s2.prop.pbr_slots", fallback: "PBR 通道")
        case "codeLang": return TroveL10n.t("models.s2.prop.code_lang", fallback: "编程语言")
        case "pageCount": return TroveL10n.t("models.s2.prop.page_count", fallback: "文档页数")
        default: return prop
        }
    }

    static func methodLabel(_ method: String) -> String {
        switch method {
        case "equal": return TroveL10n.t("model.cond.op.equal", fallback: "等于")
        case "unequal": return TroveL10n.t("model.cond.op.unequal", fallback: "不等于")
        case "startWith": return TroveL10n.t("model.cond.op.start_with", fallback: "开头是")
        case "endWith": return TroveL10n.t("model.cond.op.end_with", fallback: "结尾是")
        case "contain": return TroveL10n.t("model.cond.op.contain", fallback: "包含 / ≥")
        case "uncontain": return TroveL10n.t("model.cond.op.uncontain", fallback: "不包含")
        case "empty": return TroveL10n.t("model.cond.op.empty", fallback: "为空")
        case "not-empty": return TroveL10n.t("model.cond.op.not_empty", fallback: "不为空")
        case "regex": return TroveL10n.t("model.cond.op.regex", fallback: "正则匹配")
        case "=": return "="
        case ">=": return "≥"
        case "<=": return "≤"
        case ">": return ">"
        case "<": return "<"
        case "between": return TroveL10n.t("model.cond.op.between", fallback: "介于")
        case "on": return TroveL10n.t("model.cond.op.on", fallback: "当天")
        case "before": return TroveL10n.t("model.cond.op.before", fallback: "早于")
        case "after": return TroveL10n.t("model.cond.op.after", fallback: "晚于")
        case "within": return TroveL10n.t("model.cond.op.within", fallback: "最近(天)")
        case "union": return TroveL10n.t("model.cond.op.union", fallback: "包含任一")
        case "intersection": return TroveL10n.t("model.cond.op.intersection", fallback: "全部包含")
        case "identity": return TroveL10n.t("model.cond.op.identity", fallback: "完全不含")
        case "similar": return TroveL10n.t("model.cond.op.similar", fallback: "相近色")
        case "accuracy": return TroveL10n.t("model.cond.op.accuracy", fallback: "精确相近色")
        case "grayscale": return TroveL10n.t("model.color.gray", fallback: "黑白灰")
        case "activate": return TroveL10n.t("models.s2.op.activate", fallback: "已激活")
        case "deactivate": return TroveL10n.t("models.s2.op.deactivate", fallback: "未激活")
        default: return method
        }
    }

    static func defaultRule(for prop: String) -> SmartFolderConditionRule {
        let p = canonicalProperty(prop)
        switch p {
        case "tags":
            return SmartFolderConditionRule(property: "tags", method: "intersection", listValues: [])
        case "folders":
            return SmartFolderConditionRule(property: "folders", method: "union", listValues: [])
        case "person":
            return SmartFolderConditionRule(property: "person", method: "union", listValues: [])
        case "traits":
            return SmartFolderConditionRule(property: "traits", method: "intersection", listValues: ["hdr"])
        case "pbrSlots":
            return SmartFolderConditionRule(property: "pbrSlots", method: "intersection", listValues: ["albedo", "normal"])
        case "linkKind":
            return SmartFolderConditionRule(property: "linkKind", method: "union", listValues: ["model_sample"])
        case "lora":
            return SmartFolderConditionRule(property: "lora", method: "union", listValues: [])
        case "type":
            return SmartFolderConditionRule(property: "type", method: "equal", stringValue: "png")
        case "domain":
            return SmartFolderConditionRule(property: "domain", method: "equal", stringValue: "visual_2d")
        case "representation":
            return SmartFolderConditionRule(property: "representation", method: "equal", stringValue: "atomic")
        case "compoundKind":
            return SmartFolderConditionRule(property: "compoundKind", method: "equal", stringValue: "raw_jpg_pair")
        case "subtype":
            return SmartFolderConditionRule(property: "subtype", method: "equal", stringValue: "")
        case "rating":
            return SmartFolderConditionRule(property: "rating", method: "contain", stringValue: "4")
        case "shape":
            return SmartFolderConditionRule(property: "shape", method: "equal", stringValue: "landscape")
        case "color":
            return SmartFolderConditionRule(property: "color", method: "similar", stringValue: "#007AFF")
        case "fontActivated":
            return SmartFolderConditionRule(property: "fontActivated", method: "activate")
        case "triage":
            return SmartFolderConditionRule(property: "triage", method: "equal", stringValue: "pick")
        case "hasGps", "isMissing", "hasAudio", "eyesClosed", "isUtility":
            return SmartFolderConditionRule(property: p, method: "equal", stringValue: "true")
        case "c2paSource":
            return SmartFolderConditionRule(property: "c2paSource", method: "equal", stringValue: "camera")
        case "toneClass":
            return SmartFolderConditionRule(property: "toneClass", method: "equal", stringValue: "low-short")
        case "toneKey":
            return SmartFolderConditionRule(property: "toneKey", method: "between", numberValue: 0, numberValueMax: 35)
        case "toneContrast":
            return SmartFolderConditionRule(property: "toneContrast", method: "between", numberValue: 0, numberValueMax: 38)
        case "colorHue":
            return SmartFolderConditionRule(property: "colorHue", method: "between", numberValue: 200, numberValueMax: 260)
        case "colorChroma":
            return SmartFolderConditionRule(property: "colorChroma", method: "between", numberValue: 8, numberValueMax: 28)
        case "colorTemp":
            return SmartFolderConditionRule(property: "colorTemp", method: "<=", numberValue: -15)
        case "splitTone":
            return SmartFolderConditionRule(property: "splitTone", method: "equal", stringValue: "teal-orange")
        case "blackLifted":
            return SmartFolderConditionRule(property: "blackLifted", method: "equal", stringValue: "true")
        case "aestheticScore":
            return SmartFolderConditionRule(property: "aestheticScore", method: ">=", numberValue: 0.7)
        case "sharpScore":
            return SmartFolderConditionRule(property: "sharpScore", method: ">=", numberValue: 0.7)
        case "blurScore":
            return SmartFolderConditionRule(property: "blurScore", method: "<=", numberValue: 0.3)
        case "revisionCount":
            return SmartFolderConditionRule(property: "revisionCount", method: ">=", numberValue: 1)
        case "aiPrivacy":
            return SmartFolderConditionRule(property: "aiPrivacy", method: "equal", stringValue: "blocked")
        case "fontStyle":
            return SmartFolderConditionRule(property: "fontStyle", method: "equal", stringValue: "sans")
        case "fontCjk":
            return SmartFolderConditionRule(property: "fontCjk", method: "equal", stringValue: "sc")
        case "aspectRatio":
            return SmartFolderConditionRule(property: "aspectRatio", method: "equal", stringValue: "16:9")
        case "resolutionTier":
            return SmartFolderConditionRule(property: "resolutionTier", method: "equal", stringValue: "4k")
        case "width":
            return SmartFolderConditionRule(property: "width", method: ">=", numberValue: 1920)
        case "height":
            return SmartFolderConditionRule(property: "height", method: ">=", numberValue: 1080)
        case "fileSize":
            return SmartFolderConditionRule(property: "fileSize", method: ">=", numberValue: 1, unit: "mb")
        case "duration":
            return SmartFolderConditionRule(property: "duration", method: "<=", numberValue: 30, unit: "s")
        case "videoBitrate":
            return SmartFolderConditionRule(property: "videoBitrate", method: ">=", numberValue: 10, unit: "mbps")
        case "fps":
            return SmartFolderConditionRule(property: "fps", method: ">=", numberValue: 60)
        case "bpm":
            return SmartFolderConditionRule(property: "bpm", method: ">=", numberValue: 120)
        case "audioLufs":
            return SmartFolderConditionRule(property: "audioLufs", method: ">=", numberValue: -14)
        case "meshTriangles":
            return SmartFolderConditionRule(property: "meshTriangles", method: "<=", numberValue: 50000)
        case "pageCount":
            return SmartFolderConditionRule(property: "pageCount", method: ">=", numberValue: 10)
        case "memberCount":
            return SmartFolderConditionRule(property: "memberCount", method: ">=", numberValue: 2)
        case "steps":
            return SmartFolderConditionRule(property: "steps", method: ">=", numberValue: 20)
        case "cfgScale":
            return SmartFolderConditionRule(property: "cfgScale", method: ">=", numberValue: 7)
        case "videoBookmarks", "playCount":
            return SmartFolderConditionRule(property: p, method: ">=", numberValue: 1)
        case "lastViewedDays":
            return SmartFolderConditionRule(property: "lastViewedDays", method: "<=", numberValue: 30)
        case "iso":
            return SmartFolderConditionRule(property: "iso", method: ">=", numberValue: 400)
        case "aperture":
            return SmartFolderConditionRule(property: "aperture", method: "<=", numberValue: 2.8)
        case "focalLength":
            return SmartFolderConditionRule(property: "focalLength", method: ">=", numberValue: 35)
        case "shutter":
            return SmartFolderConditionRule(property: "shutter", method: "<=", numberValue: 0.01)
        case "btime", "mtime", "createTime", "timestamp", "takenAt":
            return SmartFolderConditionRule(property: p, method: "within", numberValue: 30)
        default:
            return SmartFolderConditionRule(property: p, method: "contain", stringValue: "")
        }
    }

    init?(dict: [String: Any]) {
        guard let rawProp = dict["property"] as? String, !rawProp.isEmpty else { return nil }
        let prop = Self.canonicalProperty(rawProp)
        let method = (dict["method"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.methods(for: prop).first
            ?? "contain"
        self.id = UUID()
        self.property = prop
        self.method = method
        self.stringValue = ""
        self.listValues = []
        self.numberValue = 0
        self.numberValueMax = 0
        self.unit = (dict["unit"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        if let val = dict["value"] {
            if let s = val as? String {
                self.stringValue = s
                if Self.isSetProperty(prop), !s.isEmpty {
                    self.listValues = [s]
                }
            } else if let arr = val as? [String] {
                self.listValues = arr
                self.stringValue = arr.joined(separator: ", ")
            } else if let num = val as? NSNumber, !(val is Bool) {
                self.numberValue = num.doubleValue
                self.stringValue = num.stringValue
            } else if let anyArr = val as? [Any] {
                let strs = anyArr.compactMap { $0 as? String }
                if !strs.isEmpty && Self.isSetProperty(prop) {
                    self.listValues = strs
                    self.stringValue = strs.joined(separator: ", ")
                } else {
                    let nums = anyArr.compactMap { elem -> Double? in
                        if elem is Bool { return nil }
                        return (elem as? NSNumber)?.doubleValue
                    }
                    if let first = nums.first {
                        self.numberValue = first
                    }
                    if nums.count >= 2 {
                        self.numberValueMax = nums[1]
                    }
                }
            }
        }
    }

    func toJSONObject() -> [String: Any] {
        let prop = Self.canonicalProperty(property)
        var obj: [String: Any] = [
            "property": prop,
            "method": method,
        ]
        if Self.isNoValueMethod(method) {
            return obj
        }
        if Self.isSetProperty(prop) {
            let vals: [String]
            if !listValues.isEmpty {
                vals = listValues.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else {
                vals = TroveFormat.parseTags(stringValue)
            }
            obj["value"] = vals
        } else if Self.isNumericProperty(prop) {
            obj["value"] = [numberValue, numberValueMax]
            if prop == "fileSize" {
                let u = (unit == "kb" || unit == "mb") ? unit! : "mb"
                obj["unit"] = u
            } else if prop == "duration" {
                let u = (unit == "s" || unit == "m" || unit == "h") ? unit! : "s"
                obj["unit"] = u
            } else if prop == "videoBitrate" {
                let u = (unit == "mbps" || unit == "kbps") ? unit! : "mbps"
                obj["unit"] = u
            }
        } else if Self.isDateProperty(prop) {
            if method == "within" {
                obj["value"] = [max(1, Int(numberValue.rounded()))]
            } else {
                obj["value"] = [numberValue, numberValueMax]
            }
        } else if prop == "type" {
            let clean = stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            obj["value"] = clean
        } else if prop == "rating" {
            let clean = stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            obj["value"] = (clean.isEmpty || clean == "0") ? "none" : clean
        } else {
            obj["value"] = stringValue
        }
        return obj
    }
}

struct SmartFolderConditionGroup: Identifiable, Hashable, Sendable {
    var id: UUID
    var match: String
    var rules: [SmartFolderConditionRule]
    var negated: Bool

    init(
        id: UUID = UUID(),
        match: String = "AND",
        rules: [SmartFolderConditionRule] = [],
        negated: Bool = false
    ) {
        self.id = id
        self.match = (match.uppercased() == "OR") ? "OR" : "AND"
        self.rules = rules
        self.negated = negated
    }

    init?(dict: [String: Any]) {
        guard let rawRules = dict["rules"] as? [[String: Any]] else { return nil }
        let parsedRules = rawRules.compactMap(SmartFolderConditionRule.init(dict:))
        guard !parsedRules.isEmpty else { return nil }
        let rawMatch = (dict["match"] as? String)?.uppercased() ?? "AND"
        let rawBool = (dict["boolean"] as? String)?.uppercased()
        self.id = UUID()
        self.match = (rawMatch == "OR") ? "OR" : "AND"
        self.rules = parsedRules
        self.negated = (rawBool == "FALSE")
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "match": (match.uppercased() == "OR") ? "OR" : "AND",
            "rules": rules.map { $0.toJSONObject() },
        ]
        if negated {
            obj["boolean"] = "FALSE"
        }
        return obj
    }
}
