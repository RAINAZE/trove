import Foundation
import SwiftUI

// MARK: - Axis 1: User Mental Asset Domain (D1..=D8, SSoT: trove-types/src/taxonomy.rs)

/// Orthogonal Axis 1: User-facing asset domain (`0 = Unknown` lazy fallback; `1..=8 = D1..=D8`).
enum AssetDomain: UInt8, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case unknown = 0
    case visual2d = 1    // D1: 平面与静态视觉
    case motionVideo = 2 // D2: 动态与时序视觉
    case audioSound = 3  // D3: 声音与音乐
    case spatial3d = 4   // D4: 3D、材质与空间
    case creativeAi = 5  // D5: 创作工具、设计系统与 AI
    case typography = 6  // D6: 字体与排印
    case textCode = 7    // D7: 文字、文档与代码片段
    case webArchive = 8  // D8: 网页、引用与归档包

    var id: UInt8 { rawValue }

    /// The 8 visible user domains in canonical sidebar order (excludes `.unknown`).
    static let userFacingDomains: [AssetDomain] = [
        .visual2d,
        .motionVideo,
        .audioSound,
        .spatial3d,
        .creativeAi,
        .typography,
        .textCode,
        .webArchive,
    ]

    /// Canonical wire key matching Rust `AssetDomain::as_str()` & query DSL `domain:<key>`.
    var wireKey: String {
        switch self {
        case .unknown: return "unknown"
        case .visual2d: return "visual_2d"
        case .motionVideo: return "motion_video"
        case .audioSound: return "audio_sound"
        case .spatial3d: return "spatial_3d"
        case .creativeAi: return "creative_ai"
        case .typography: return "typography"
        case .textCode: return "text_code"
        case .webArchive: return "web_archive"
        }
    }

    init?(wireKey: String) {
        let norm = wireKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "visual_2d", "visual2d", "d1", "image", "visual": self = .visual2d
        case "motion_video", "motionvideo", "d2", "video", "motion": self = .motionVideo
        case "audio_sound", "audiosound", "d3", "audio", "sound": self = .audioSound
        case "spatial_3d", "spatial3d", "d4", "3d", "spatial": self = .spatial3d
        case "creative_ai", "creativeai", "d5", "tools", "ai", "creative": self = .creativeAi
        case "typography", "d6", "font", "fonts": self = .typography
        case "text_code", "textcode", "d7", "text", "doc", "code": self = .textCode
        case "web_archive", "webarchive", "d8", "web", "archive": self = .webArchive
        case "unknown", "other", "0": self = .unknown
        default:
            if let num = UInt8(norm), let d = AssetDomain(rawValue: num) {
                self = d
            } else {
                return nil
            }
        }
    }

    var displayName: String {
        switch self {
        case .unknown: return TroveL10n.t("domain.unknown", fallback: "其他")
        case .visual2d: return TroveL10n.t("domain.visual_2d", fallback: "平面视觉")
        case .motionVideo: return TroveL10n.t("domain.motion_video", fallback: "动态视频")
        case .audioSound: return TroveL10n.t("domain.audio_sound", fallback: "声音音乐")
        case .spatial3d: return TroveL10n.t("domain.spatial_3d", fallback: "3D 与材质")
        case .creativeAi: return TroveL10n.t("domain.creative_ai", fallback: "工具与 AI")
        case .typography: return TroveL10n.t("domain.typography", fallback: "字体排印")
        case .textCode: return TroveL10n.t("domain.text_code", fallback: "文字与代码")
        case .webArchive: return TroveL10n.t("domain.web_archive", fallback: "网页与归档")
        }
    }

    var sfSymbol: String {
        switch self {
        case .unknown: return "doc"
        case .visual2d: return "photo.on.rectangle.angled"
        case .motionVideo: return "film.stack"
        case .audioSound: return "waveform"
        case .spatial3d: return "cube.transparent"
        case .creativeAi: return "wand.and.stars"
        case .typography: return "textformat"
        case .textCode: return "doc.plaintext"
        case .webArchive: return "globe"
        }
    }

    var accentColor: Color {
        switch self {
        case .unknown: return .secondary
        case .visual2d: return .blue
        case .motionVideo: return .purple
        case .audioSound: return .pink
        case .spatial3d: return .cyan
        case .creativeAi: return .orange
        case .typography: return .indigo
        case .textCode: return .mint
        case .webArchive: return .teal
        }
    }
}

// MARK: - Axis 2: Storage Carrier Representation (2 bits)

/// Orthogonal Axis 2: Storage carrier morphology matching Rust `AssetRepresentation`.
enum AssetRepresentation: UInt8, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case atomic = 0    // 单文件
    case compound = 1  // 多文件复合包 (主文件 + asset_members)
    case virtual = 2   // 轻量内联资产 (asset_payloads)
    case reference = 3 // 外部引用 / 归档内条目

    var id: UInt8 { rawValue }

    var wireKey: String {
        switch self {
        case .atomic: return "atomic"
        case .compound: return "compound"
        case .virtual: return "virtual"
        case .reference: return "reference"
        }
    }

    init?(wireKey: String) {
        let norm = wireKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "atomic", "0": self = .atomic
        case "compound", "bundle", "1": self = .compound
        case "virtual", "inline", "2": self = .virtual
        case "reference", "ref", "3": self = .reference
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .atomic: return TroveL10n.t("representation.atomic", fallback: "单文件")
        case .compound: return TroveL10n.t("representation.compound", fallback: "复合包")
        case .virtual: return TroveL10n.t("representation.virtual", fallback: "轻量内联")
        case .reference: return TroveL10n.t("representation.reference", fallback: "外部引用")
        }
    }

    var sfSymbol: String {
        switch self {
        case .atomic: return "doc"
        case .compound: return "square.stack.3d.up"
        case .virtual: return "sparkles.rectangle.stack"
        case .reference: return "link"
        }
    }
}

// MARK: - Heterogeneous Wall Card Grammar (3 bits: 0..=7)

/// GPU wall card rendering grammar matching Rust `CardGrammar` (`bits 0..=3` of `grammar_compound`).
enum CardGrammar: UInt8, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case visualCanvas = 0
    case audioWaveform = 1
    case typoText = 2
    case codeSnippet = 3
    case swatchAtom = 4
    case fontSpecimen = 5
    case lutFilter = 6
    case archiveContainer = 7

    var id: UInt8 { rawValue }

    var wireKey: String {
        switch self {
        case .visualCanvas: return "visual_canvas"
        case .audioWaveform: return "audio_waveform"
        case .typoText: return "typo_text"
        case .codeSnippet: return "code_snippet"
        case .swatchAtom: return "swatch_atom"
        case .fontSpecimen: return "font_specimen"
        case .lutFilter: return "lut_filter"
        case .archiveContainer: return "archive_container"
        }
    }

    init?(wireKey: String) {
        let norm = wireKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "visual_canvas", "visual", "0": self = .visualCanvas
        case "audio_waveform", "audio", "1": self = .audioWaveform
        case "typo_text", "text", "2": self = .typoText
        case "code_snippet", "code", "3": self = .codeSnippet
        case "swatch_atom", "swatch", "4": self = .swatchAtom
        case "font_specimen", "font", "5": self = .fontSpecimen
        case "lut_filter", "lut", "6": self = .lutFilter
        case "archive_container", "archive", "7": self = .archiveContainer
        default: return nil
        }
    }

    /// True if this card grammar renders pure vector/text/swatch content without requiring a raster thumbnail.
    var isNonVisualGrammar: Bool {
        switch self {
        case .typoText, .codeSnippet, .swatchAtom:
            return true
        case .visualCanvas, .audioWaveform, .fontSpecimen, .lutFilter, .archiveContainer:
            return false
        }
    }
}

// MARK: - Compound Asset Kind (4 bits: 0..=15)

/// Multi-file compound bundle kind matching Rust `CompoundKind` (`bits 4..=7` of `grammar_compound`).
enum CompoundKind: UInt8, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case none = 0
    case rawJpgPair = 1
    case imageSequence = 2
    case pbrMaterialSet = 3
    case fontFamily = 4
    case livePhoto = 5
    case projectPreviewPair = 6
    case audioStems = 7
    case iconPack = 8
    case spriteSheet = 9
    case model3dBundle = 10
    case mockupPack = 11
    case webArchivePair = 12
    case archiveContainer = 13
    case rig2dBundle = 14
    case customBundle = 15

    var id: UInt8 { rawValue }

    var wireKey: String {
        switch self {
        case .none: return "none"
        case .rawJpgPair: return "raw_jpg_pair"
        case .imageSequence: return "image_sequence"
        case .pbrMaterialSet: return "pbr_material_set"
        case .fontFamily: return "font_family"
        case .livePhoto: return "live_photo"
        case .projectPreviewPair: return "project_preview_pair"
        case .audioStems: return "audio_stems"
        case .iconPack: return "icon_pack"
        case .spriteSheet: return "sprite_sheet"
        case .model3dBundle: return "model_3d_bundle"
        case .mockupPack: return "mockup_pack"
        case .webArchivePair: return "web_archive_pair"
        case .archiveContainer: return "archive_container"
        case .rig2dBundle: return "rig_2d_bundle"
        case .customBundle: return "custom_bundle"
        }
    }

    init?(wireKey: String) {
        let norm = wireKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "none", "", "0": self = .none
        case "raw_jpg_pair", "rawjpgpair", "1": self = .rawJpgPair
        case "image_sequence", "imagesequence", "2": self = .imageSequence
        case "pbr_material_set", "pbrmaterialset", "3": self = .pbrMaterialSet
        case "font_family", "fontfamily", "4": self = .fontFamily
        case "live_photo", "livephoto", "5": self = .livePhoto
        case "project_preview_pair", "projectpreviewpair", "6": self = .projectPreviewPair
        case "audio_stems", "audiostems", "7": self = .audioStems
        case "icon_pack", "iconpack", "8": self = .iconPack
        case "sprite_sheet", "spritesheet", "9": self = .spriteSheet
        case "model_3d_bundle", "model3dbundle", "10": self = .model3dBundle
        case "mockup_pack", "mockuppack", "11": self = .mockupPack
        case "web_archive_pair", "webarchivepair", "12": self = .webArchivePair
        case "archive_container", "archivecontainer", "13": self = .archiveContainer
        case "rig_2d_bundle", "rig2dbundle", "14": self = .rig2dBundle
        case "custom_bundle", "custombundle", "15": self = .customBundle
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .none: return ""
        case .rawJpgPair: return TroveL10n.t("compound.kind.raw_jpg", fallback: "RAW+JPG 成对")
        case .imageSequence: return TroveL10n.t("compound.kind.sequence", fallback: "图像序列")
        case .pbrMaterialSet: return TroveL10n.t("compound.kind.pbr", fallback: "PBR 材质套装")
        case .fontFamily: return TroveL10n.t("compound.kind.font_family", fallback: "字体家族")
        case .livePhoto: return TroveL10n.t("compound.kind.live_photo", fallback: "实况照片")
        case .projectPreviewPair: return TroveL10n.t("compound.kind.project_pair", fallback: "工程+预览")
        case .audioStems: return TroveL10n.t("compound.kind.audio_stems", fallback: "多轨 Stem")
        case .iconPack: return TroveL10n.t("compound.kind.icon_pack", fallback: "图标集")
        case .spriteSheet: return TroveL10n.t("compound.kind.sprite_sheet", fallback: "精灵图集")
        case .model3dBundle: return TroveL10n.t("compound.kind.model_3d", fallback: "3D 模型包")
        case .mockupPack: return TroveL10n.t("compound.kind.mockup_pack", fallback: "样机套装")
        case .webArchivePair: return TroveL10n.t("compound.kind.web_archive", fallback: "网页离线包")
        case .archiveContainer: return TroveL10n.t("compound.kind.archive", fallback: "归档包")
        case .rig2dBundle: return TroveL10n.t("compound.kind.rig_2d", fallback: "2D 骨骼包")
        case .customBundle: return TroveL10n.t("compound.kind.custom", fallback: "复合资产包")
        }
    }

    /// Compact top-right GPU badge string for the 500k Metal wall (distinct from bottom-right manual `⧉ N` stack pill).
    func badgeText(memberCount: Int?) -> String {
        let count = max(0, memberCount ?? 0)
        switch self {
        case .none: return ""
        case .rawJpgPair:
            return count > 2 ? "RAW+JPG·\(count)" : "RAW+JPG"
        case .imageSequence:
            return count > 0 ? "SEQ·\(count)f" : "SEQ"
        case .pbrMaterialSet:
            return count > 0 ? "PBR·\(count)" : "PBR"
        case .fontFamily:
            return count > 0 ? "FAM·\(count)" : "FAM"
        case .livePhoto:
            return "LIVE"
        case .projectPreviewPair:
            return count > 0 ? "SRC·\(count)" : "SRC+PNG"
        case .audioStems:
            return count > 0 ? "STEM·\(count)" : "STEM"
        case .iconPack:
            return count > 0 ? "ICON·\(count)" : "ICONS"
        case .spriteSheet:
            return count > 0 ? "SPR·\(count)" : "SPRITE"
        case .model3dBundle:
            return count > 0 ? "3D·\(count)" : "3D PACK"
        case .mockupPack:
            return count > 0 ? "MOCK·\(count)" : "MOCKUP"
        case .webArchivePair:
            return "WEB"
        case .archiveContainer:
            return count > 0 ? "ZIP·\(count)" : "ZIP"
        case .rig2dBundle:
            return count > 0 ? "RIG·\(count)" : "RIG"
        case .customBundle:
            return count > 0 ? "PACK·\(count)" : "PACK"
        }
    }
}

// MARK: - Axis 3: Orthogonal Capability & Trait Bitflags (64 bits, 1:1 with Rust taxonomy.rs)

/// 64-bit asset traits mask.
/// Bits `0..=6` preserve v0.8.0 `MEDIA_FLAG_*` exact bit positions;
/// Bits `0..=31` are mirrored in `TroveCardRectV4.media_flags` for zero-IPC hot-path wall rendering;
/// Bits `32..=63` carry full inspection, filtering, and security capabilities.
struct AssetTraits: OptionSet, Hashable, Codable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    init(low32: UInt32) {
        self.rawValue = UInt64(low32)
    }

    var low32: UInt32 {
        UInt32(truncatingIfNeeded: rawValue)
    }

    // --- Bits 0..=6 (immutable v0.8.0 MEDIA_FLAG_* parity) ---
    static let animated          = AssetTraits(rawValue: 1 << 0)
    static let hdr               = AssetTraits(rawValue: 1 << 1)
    static let wideGamut         = AssetTraits(rawValue: 1 << 2)
    static let cameraRaw         = AssetTraits(rawValue: 1 << 3)
    static let hasAlpha          = AssetTraits(rawValue: 1 << 4)
    static let hasGPS            = AssetTraits(rawValue: 1 << 5)
    static let hasAIMeta         = AssetTraits(rawValue: 1 << 6)

    // --- Bits 7..=31 (hot-path V4 render/badge subset) ---
    static let vector            = AssetTraits(rawValue: 1 << 7)
    static let pixelArt          = AssetTraits(rawValue: 1 << 8)
    static let tileable          = AssetTraits(rawValue: 1 << 9)
    static let multiArtboard     = AssetTraits(rawValue: 1 << 10)
    static let rawJpgPair        = AssetTraits(rawValue: 1 << 11)
    static let logColorSpace     = AssetTraits(rawValue: 1 << 12)
    static let vfxOverlay        = AssetTraits(rawValue: 1 << 13)
    static let interactiveMotion = AssetTraits(rawValue: 1 << 14)
    static let imageSequence     = AssetTraits(rawValue: 1 << 15)
    static let audioWaveform     = AssetTraits(rawValue: 1 << 16)
    static let audioStems        = AssetTraits(rawValue: 1 << 17)
    static let hasTranscript     = AssetTraits(rawValue: 1 << 18)
    static let scene3D           = AssetTraits(rawValue: 1 << 19)
    static let pbrMaterial       = AssetTraits(rawValue: 1 << 20)
    static let hdri360           = AssetTraits(rawValue: 1 << 21)
    static let lut3D             = AssetTraits(rawValue: 1 << 22)
    static let variableFont      = AssetTraits(rawValue: 1 << 23)
    static let fontFamily        = AssetTraits(rawValue: 1 << 24)
    static let promptTemplate    = AssetTraits(rawValue: 1 << 25)
    static let codeSnippet       = AssetTraits(rawValue: 1 << 26)
    static let ebookSpread       = AssetTraits(rawValue: 1 << 27)
    static let archiveInspectable = AssetTraits(rawValue: 1 << 28)
    static let webBookmark       = AssetTraits(rawValue: 1 << 29)
    static let isCompound        = AssetTraits(rawValue: 1 << 30)
    static let isVirtual         = AssetTraits(rawValue: 1 << 31)

    // --- Bits 32..=63 (extended capabilities, filters & safety guards) ---
    static let cmykPrint         = AssetTraits(rawValue: 1 << 32)
    static let multilayerExr     = AssetTraits(rawValue: 1 << 33)
    static let spriteSheet       = AssetTraits(rawValue: 1 << 34)
    static let hasTimelapse      = AssetTraits(rawValue: 1 << 35)
    static let hasC2PA           = AssetTraits(rawValue: 1 << 36)
    static let livePhoto         = AssetTraits(rawValue: 1 << 37)
    static let rigged2D          = AssetTraits(rawValue: 1 << 38)
    static let hasAudio          = AssetTraits(rawValue: 1 << 39)
    static let hasBpmKey         = AssetTraits(rawValue: 1 << 40)
    static let seamlessLoop      = AssetTraits(rawValue: 1 << 41)
    static let transcribable     = AssetTraits(rawValue: 1 << 42)
    static let midiOrSynth       = AssetTraits(rawValue: 1 << 43)
    static let rigged3D          = AssetTraits(rawValue: 1 << 44)
    static let gaussianSplat     = AssetTraits(rawValue: 1 << 45)
    static let spatialMvhevc     = AssetTraits(rawValue: 1 << 46)
    static let volumetricVdb     = AssetTraits(rawValue: 1 << 47)
    static let cadDccSource      = AssetTraits(rawValue: 1 << 48)
    static let brushPack         = AssetTraits(rawValue: 1 << 49)
    static let paletteSwatch     = AssetTraits(rawValue: 1 << 50)
    static let easingCurve       = AssetTraits(rawValue: 1 << 51)
    static let designTokens      = AssetTraits(rawValue: 1 << 52)
    static let shaderLive        = AssetTraits(rawValue: 1 << 53)
    static let aigcModel         = AssetTraits(rawValue: 1 << 54)
    static let workflowGraph     = AssetTraits(rawValue: 1 << 55)
    static let fontActivatable   = AssetTraits(rawValue: 1 << 56)
    static let fontCjk           = AssetTraits(rawValue: 1 << 57)
    static let fontCommercialOk  = AssetTraits(rawValue: 1 << 58)
    static let readableText      = AssetTraits(rawValue: 1 << 59)
    static let timedSubtitle     = AssetTraits(rawValue: 1 << 60)
    static let sandboxActive     = AssetTraits(rawValue: 1 << 61)
    static let compoundLocked    = AssetTraits(rawValue: 1 << 62)
    static let externalRef       = AssetTraits(rawValue: 1 << 63)

    /// Named wire-key table for DSL (`trait:<name>` / `has:<name>`) and JSON parsing.
    static let wireKeyMap: [String: AssetTraits] = [
        "animated": .animated,
        "hdr": .hdr,
        "wide_gamut": .wideGamut,
        "camera_raw": .cameraRaw,
        "raw": .cameraRaw,
        "has_alpha": .hasAlpha,
        "alpha": .hasAlpha,
        "has_gps": .hasGPS,
        "gps": .hasGPS,
        "has_ai_meta": .hasAIMeta,
        "ai_meta": .hasAIMeta,
        "vector": .vector,
        "pixel_art": .pixelArt,
        "tileable": .tileable,
        "multi_artboard": .multiArtboard,
        "raw_jpg_pair": .rawJpgPair,
        "log_color_space": .logColorSpace,
        "vfx_overlay": .vfxOverlay,
        "interactive_motion": .interactiveMotion,
        "image_sequence": .imageSequence,
        "audio_waveform": .audioWaveform,
        "audio_stems": .audioStems,
        "has_transcript": .hasTranscript,
        "scene_3d": .scene3D,
        "pbr_material": .pbrMaterial,
        "hdri_360": .hdri360,
        "lut_3d": .lut3D,
        "variable_font": .variableFont,
        "font_family": .fontFamily,
        "prompt_template": .promptTemplate,
        "code_snippet": .codeSnippet,
        "ebook_spread": .ebookSpread,
        "archive_inspectable": .archiveInspectable,
        "web_bookmark": .webBookmark,
        "is_compound": .isCompound,
        "compound": .isCompound,
        "is_virtual": .isVirtual,
        "virtual": .isVirtual,
        "cmyk_print": .cmykPrint,
        "multilayer_exr": .multilayerExr,
        "sprite_sheet": .spriteSheet,
        "has_timelapse": .hasTimelapse,
        "has_c2pa": .hasC2PA,
        "live_photo": .livePhoto,
        "rigged_2d": .rigged2D,
        "has_audio": .hasAudio,
        "has_bpm_key": .hasBpmKey,
        "seamless_loop": .seamlessLoop,
        "transcribable": .transcribable,
        "midi_or_synth": .midiOrSynth,
        "rigged_3d": .rigged3D,
        "gaussian_splat": .gaussianSplat,
        "spatial_mvhevc": .spatialMvhevc,
        "volumetric_vdb": .volumetricVdb,
        "cad_dcc_source": .cadDccSource,
        "brush_pack": .brushPack,
        "palette_swatch": .paletteSwatch,
        "easing_curve": .easingCurve,
        "design_tokens": .designTokens,
        "shader_live": .shaderLive,
        "aigc_model": .aigcModel,
        "workflow_graph": .workflowGraph,
        "font_activatable": .fontActivatable,
        "font_cjk": .fontCjk,
        "font_commercial_ok": .fontCommercialOk,
        "readable_text": .readableText,
        "timed_subtitle": .timedSubtitle,
        "sandbox_active": .sandboxActive,
        "compound_locked": .compoundLocked,
        "external_ref": .externalRef,
    ]

    static func parse(from any: Any?) -> AssetTraits {
        guard let any else { return [] }
        if let u = any as? UInt64 { return AssetTraits(rawValue: u) }
        if let i = any as? Int64 { return AssetTraits(rawValue: UInt64(bitPattern: i)) }
        if let i = any as? Int { return AssetTraits(rawValue: UInt64(bitPattern: Int64(i))) }
        if let n = any as? NSNumber { return AssetTraits(rawValue: n.uint64Value) }
        if let arr = any as? [String] {
            var out: AssetTraits = []
            for s in arr {
                if let t = wireKeyMap[s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] {
                    out.insert(t)
                }
            }
            return out
        }
        return []
    }
}

// MARK: - Domain Stats, Compound Members, Virtual Payloads, Links & Wall Meta Slab Models

struct DomainStat: Identifiable, Hashable, Sendable {
    var id: UInt8 { domain.rawValue }
    let domain: AssetDomain
    let count: Int

    var key: String { domain.wireKey }
    var label: String { domain.displayName }
    var sfSymbol: String { domain.sfSymbol }
}

struct AssetMemberRecord: Identifiable, Hashable, Sendable {
    let id: String
    let parentAssetId: String
    let relPath: String
    let role: String
    let isPrimary: Bool
    let sortOrder: Int
    let frameIndex: Int?
    let weightValue: Int?
    let subLabel: String
    let ext: String
    let sizeBytes: Int64
    let width: Double?
    let height: Double?
    let isMissing: Bool
    let resolvedPath: String?

    var displayFileName: String {
        if !subLabel.isEmpty { return subLabel }
        if !relPath.isEmpty {
            return URL(fileURLWithPath: relPath).lastPathComponent
        }
        return id
    }

    init?(dict: [String: Any]) {
        guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        self.parentAssetId = (dict["parentAssetId"] as? String) ?? (dict["parent_asset_id"] as? String) ?? ""
        self.relPath = (dict["relPath"] as? String) ?? (dict["rel_path"] as? String) ?? ""
        self.role = (dict["role"] as? String) ?? "member"
        if let b = dict["isPrimary"] as? Bool {
            self.isPrimary = b
        } else if let b = dict["is_primary"] as? Bool {
            self.isPrimary = b
        } else if let n = (dict["isPrimary"] as? NSNumber) ?? (dict["is_primary"] as? NSNumber) {
            self.isPrimary = n.intValue != 0
        } else {
            self.isPrimary = false
        }
        self.sortOrder = ((dict["sortOrder"] as? NSNumber) ?? (dict["sort_order"] as? NSNumber))?.intValue ?? 0
        self.frameIndex = ((dict["frameIndex"] as? NSNumber) ?? (dict["frame_index"] as? NSNumber))?.intValue
        self.weightValue = ((dict["weightValue"] as? NSNumber) ?? (dict["weight_value"] as? NSNumber))?.intValue
        self.subLabel = (dict["subLabel"] as? String) ?? (dict["sub_label"] as? String) ?? ""
        self.ext = (dict["ext"] as? String) ?? ""
        self.sizeBytes = ((dict["sizeBytes"] as? NSNumber) ?? (dict["size_bytes"] as? NSNumber))?.int64Value ?? 0
        self.width = (dict["width"] as? NSNumber)?.doubleValue
        self.height = (dict["height"] as? NSNumber)?.doubleValue
        if let b = dict["isMissing"] as? Bool {
            self.isMissing = b
        } else if let b = dict["is_missing"] as? Bool {
            self.isMissing = b
        } else if let n = (dict["isMissing"] as? NSNumber) ?? (dict["is_missing"] as? NSNumber) {
            self.isMissing = n.intValue != 0
        } else {
            self.isMissing = false
        }
        self.resolvedPath = (dict["path"] as? String) ?? (dict["resolvedPath"] as? String)
    }
}

enum VirtualPayloadKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case promptTemplate = "prompt_template"
    case markdownNote = "markdown_note"
    case codeSnippet = "code_snippet"
    case palette = "palette"
    case gradient = "gradient"
    case easingCurve = "easing_curve"
    case designTokens = "design_tokens"
    case webBookmark = "web_bookmark"
    case cloudRef = "cloud_ref"
    case comfyWorkflow = "comfy_workflow"
    case archiveManifest = "archive_manifest"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .promptTemplate: return TroveL10n.t("virtual.kind.prompt", fallback: "Prompt 模板")
        case .markdownNote: return TroveL10n.t("virtual.kind.note", fallback: "文字 / 文案卡片")
        case .codeSnippet: return TroveL10n.t("virtual.kind.code", fallback: "代码片段")
        case .palette: return TroveL10n.t("virtual.kind.palette", fallback: "色板")
        case .gradient: return TroveL10n.t("virtual.kind.gradient", fallback: "渐变")
        case .easingCurve: return TroveL10n.t("virtual.kind.easing", fallback: "缓动曲线")
        case .designTokens: return TroveL10n.t("virtual.kind.tokens", fallback: "Design Tokens")
        case .webBookmark: return TroveL10n.t("virtual.kind.bookmark", fallback: "网页书签")
        case .cloudRef: return TroveL10n.t("virtual.kind.cloud_ref", fallback: "外部引用")
        case .comfyWorkflow: return TroveL10n.t("virtual.kind.comfy", fallback: "ComfyUI 工作流")
        case .archiveManifest: return TroveL10n.t("virtual.kind.archive", fallback: "归档清单")
        }
    }

    var sfSymbol: String {
        switch self {
        case .promptTemplate: return "text.badge.star"
        case .markdownNote: return "doc.plaintext"
        case .codeSnippet: return "chevron.left.forwardslash.chevron.right"
        case .palette: return "paintpalette"
        case .gradient: return "circle.lefthalf.filled"
        case .easingCurve: return "point.topleft.down.to.point.bottomright.curvepath"
        case .designTokens: return "slider.horizontal.3"
        case .webBookmark: return "bookmark"
        case .cloudRef: return "icloud"
        case .comfyWorkflow: return "point.3.connected.trianglepath.dotted"
        case .archiveManifest: return "doc.zipper"
        }
    }

    var defaultDomain: AssetDomain {
        switch self {
        case .promptTemplate, .markdownNote, .codeSnippet:
            return .textCode
        case .palette, .gradient, .easingCurve, .designTokens, .comfyWorkflow:
            return .creativeAi
        case .webBookmark, .cloudRef, .archiveManifest:
            return .webArchive
        }
    }

    /// Kinds exposed in the sidebar `+ New Lightweight Asset` menu.
    static let creatableKinds: [VirtualPayloadKind] = [
        .promptTemplate,
        .palette,
        .easingCurve,
        .codeSnippet,
        .markdownNote,
        .webBookmark,
    ]
}

struct AssetPayloadRecord: Equatable, Hashable, Sendable {
    let payloadKind: String
    let schemaVersion: Int
    let mime: String
    let bodyText: String
    let bodyJson: String?
    let previewText: String
    let updatedAtMs: Int64

    var typedKind: VirtualPayloadKind? {
        VirtualPayloadKind(rawValue: payloadKind)
    }

    private static let promptVariableRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z0-9_\\-\\u4e00-\\u9fff]+)(?:\\s*:[^}]*)?\\s*\\}\\}"
    )

    /// Extracts `{{variable}}` placeholders from Prompt template body text.
    var promptVariables: [String] {
        guard payloadKind == VirtualPayloadKind.promptTemplate.rawValue, !bodyText.isEmpty else { return [] }
        guard let re = Self.promptVariableRegex else {
            return []
        }
        let ns = bodyText as NSString
        let matches = re.matches(in: bodyText, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [String] = []
        for m in matches where m.numberOfRanges > 1 {
            let name = ns.substring(with: m.range(at: 1))
            if seen.insert(name).inserted {
                out.append(name)
            }
        }
        return out
    }

    /// Extracts up to 8 hex colors (`#RRGGBB`) from swatch/gradient JSON or body text.
    var swatchHexColors: [String] {
        if let bodyJson, let data = bodyJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let arr = (obj["colors"] as? [String]) ?? (obj["swatches"] as? [String]) {
                let clean = arr.filter { $0.hasPrefix("#") && $0.count >= 4 }
                if !clean.isEmpty { return Array(clean.prefix(8)) }
            }
            if let stops = obj["stops"] as? [[String: Any]] {
                let cols = stops.compactMap { $0["color"] as? String }.filter { $0.hasPrefix("#") }
                if !cols.isEmpty { return Array(cols.prefix(8)) }
            }
        }
        guard let re = try? NSRegularExpression(pattern: "#[0-9A-Fa-f]{6}") else { return [] }
        let ns = bodyText as NSString
        return Array(re.matches(in: bodyText, range: NSRange(location: 0, length: ns.length))
            .prefix(8)
            .map { ns.substring(with: $0.range) })
    }

    /// Extracts cubic-bezier control points `[x1, y1, x2, y2]` if present in `bodyJson` or `bodyText`.
    var easingControlPoints: [Float]? {
        if let bodyJson, let data = bodyJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let pts = (obj["points"] as? [NSNumber]) ?? (obj["cubicBezier"] as? [NSNumber]) ?? (obj["curve"] as? [NSNumber]),
               pts.count == 4
            {
                return pts.map(\.floatValue)
            }
        }
        return nil
    }

    init?(dict: [String: Any]) {
        guard let kind = (dict["payloadKind"] as? String) ?? (dict["payload_kind"] as? String),
              !kind.isEmpty
        else { return nil }
        self.payloadKind = kind
        self.schemaVersion = ((dict["schemaVersion"] as? NSNumber) ?? (dict["schema_version"] as? NSNumber))?.intValue ?? 1
        self.mime = (dict["mime"] as? String) ?? "application/json"
        self.bodyText = (dict["bodyText"] as? String) ?? (dict["body_text"] as? String) ?? ""
        if let bj = (dict["bodyJson"] as? String) ?? (dict["body_json"] as? String) {
            self.bodyJson = bj
        } else if let obj = (dict["bodyJson"] ?? dict["body_json"]),
                  JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let s = String(data: data, encoding: .utf8)
        {
            self.bodyJson = s
        } else {
            self.bodyJson = nil
        }
        self.previewText = (dict["previewText"] as? String) ?? (dict["preview_text"] as? String) ?? ""
        self.updatedAtMs = ((dict["updatedAtMs"] as? NSNumber) ?? (dict["updated_at_ms"] as? NSNumber))?.int64Value ?? 0
    }
}

struct AssetLinkRecord: Identifiable, Hashable, Sendable {
    var id: String { "\(srcAssetId)->\(dstAssetId):\(linkKind)" }
    let srcAssetId: String
    let dstAssetId: String
    let linkKind: String
    let createdAtMs: Int64

    init?(dict: [String: Any]) {
        let src = (dict["srcAssetId"] as? String) ?? (dict["src_asset_id"] as? String) ?? ""
        let dst = (dict["dstAssetId"] as? String) ?? (dict["dst_asset_id"] as? String) ?? ""
        let kind = (dict["linkKind"] as? String) ?? (dict["link_kind"] as? String) ?? "related"
        guard !src.isEmpty || !dst.isEmpty else { return nil }
        self.srcAssetId = src
        self.dstAssetId = dst
        self.linkKind = kind
        self.createdAtMs = ((dict["createdAtMs"] as? NSNumber) ?? (dict["created_at_ms"] as? NSNumber))?.int64Value ?? 0
    }
}

struct AssetDomainMetaRecord: Equatable, Hashable, Sendable {
    let fontFamily: String?
    let fontSubfamily: String?
    let fontStyleCls: String?
    let fontLicense: String?
    let fontCjkMask: Int
    let audioBpm: Double?
    let audioKey: String?
    let audioLufs: Double?
    let audioUcsCat: String?
    let meshTriangles: Int?
    let meshMaterials: Int?
    let pbrSlotsMask: Int
    let aigcArch: String?
    let pageCount: Int?
    let codeLang: String?
    // Parsed `domainMeta.metaJson` raw + typed fields (Rust SSoT v0.9+)
    let metaJsonRaw: String?
    let videoCodec: String?
    let logProfile: String?
    let psdLayerCount: Int?
    let psdColorMode: String?
    let exrChannels: [String]
    let entryCount: Int?
    let fileCount: Int?
    let extCounts: [String: Int]
    let treeEntries: [String]
    let fontAxes: [String]
    let fontActivated: Bool?
    let hasC2PA: Bool

    /// Re-parses `metaJsonRaw` into a JSON dictionary for ad-hoc metadata lookup.
    var parsedMetaObject: [String: Any]? {
        guard let raw = metaJsonRaw, let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    init?(dict: [String: Any]) {
        func str(_ keys: [String], in source: [String: Any] = dict) -> String? {
            for k in keys {
                if let s = source[k] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return s
                }
            }
            return nil
        }
        func intVal(_ keys: [String], in source: [String: Any] = dict) -> Int? {
            for k in keys {
                if let n = source[k] as? NSNumber { return n.intValue }
            }
            return nil
        }
        func dblVal(_ keys: [String], in source: [String: Any] = dict) -> Double? {
            for k in keys {
                if let n = source[k] as? NSNumber { return n.doubleValue }
            }
            return nil
        }
        func boolVal(_ keys: [String], in source: [String: Any] = dict) -> Bool? {
            for k in keys {
                if let b = source[k] as? Bool { return b }
                if let n = source[k] as? NSNumber { return n.intValue != 0 }
            }
            return nil
        }

        self.fontFamily = str(["fontFamily", "font_family"])
        self.fontSubfamily = str(["fontSubfamily", "font_subfamily"])
        self.fontStyleCls = str(["fontStyleCls", "font_style_cls"])
        self.fontLicense = str(["fontLicense", "font_license"])
        self.fontCjkMask = intVal(["fontCjkMask", "font_cjk_mask"]) ?? 0
        self.audioBpm = dblVal(["audioBpm", "audio_bpm"])
        self.audioKey = str(["audioKey", "audio_key"])
        self.audioLufs = dblVal(["audioLufs", "audio_lufs"])
        self.audioUcsCat = str(["audioUcsCat", "audio_ucs_cat"])
        self.meshTriangles = intVal(["meshTriangles", "mesh_triangles"])
        self.meshMaterials = intVal(["meshMaterials", "mesh_materials"])
        self.pbrSlotsMask = intVal(["pbrSlotsMask", "pbr_slots_mask"]) ?? 0
        self.aigcArch = str(["aigcArch", "aigc_arch"])
        self.pageCount = intVal(["pageCount", "page_count"])
        self.codeLang = str(["codeLang", "code_lang"])

        // Parse `metaJson` / `meta_json` (either String JSON or nested dictionary)
        var rawMetaStr: String? = nil
        var metaObj: [String: Any] = [:]
        let rawMetaAny = dict["metaJson"] ?? dict["meta_json"]
        if let s = rawMetaAny as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                rawMetaStr = trimmed
                if let d = trimmed.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
                {
                    metaObj = parsed
                }
            }
        } else if let obj = rawMetaAny as? [String: Any], !obj.isEmpty {
            metaObj = obj
            if JSONSerialization.isValidJSONObject(obj),
               let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
               let s = String(data: d, encoding: .utf8)
            {
                rawMetaStr = s
            }
        }
        self.metaJsonRaw = rawMetaStr

        self.videoCodec = str(["videoCodec", "video_codec", "codec"], in: metaObj)
            ?? str(["videoCodec", "video_codec"])
        self.logProfile = str(["logProfile", "log_profile", "videoLogSpace", "video_log_space"], in: metaObj)
            ?? str(["logProfile", "log_profile"])
        self.psdLayerCount = intVal(["psdLayerCount", "psd_layer_count", "layerCount", "layer_count"], in: metaObj)
        self.psdColorMode = str(["psdColorMode", "psd_color_mode", "colorMode", "color_mode"], in: metaObj)

        if let arr = (metaObj["exrChannels"] as? [String]) ?? (metaObj["exr_channels"] as? [String]) {
            self.exrChannels = arr
        } else {
            self.exrChannels = []
        }

        self.entryCount = intVal(["entryCount", "entry_count", "entriesCount", "entries_count"], in: metaObj)
        self.fileCount = intVal(["fileCount", "file_count", "filesCount", "files_count"], in: metaObj)

        var parsedExtCounts: [String: Int] = [:]
        if let rawExtMap = (metaObj["extCounts"] as? [String: Any]) ?? (metaObj["ext_counts"] as? [String: Any]) {
            for (k, v) in rawExtMap {
                if let n = v as? NSNumber {
                    parsedExtCounts[k] = n.intValue
                }
            }
        }
        self.extCounts = parsedExtCounts

        if let rawTree = (metaObj["treeEntries"] as? [String]) ?? (metaObj["tree_entries"] as? [String]) {
            self.treeEntries = rawTree
        } else if let rawTreeObjs = (metaObj["treeEntries"] as? [[String: Any]]) ?? (metaObj["tree_entries"] as? [[String: Any]]) {
            self.treeEntries = rawTreeObjs.compactMap { ($0["name"] as? String) ?? ($0["path"] as? String) }
        } else {
            self.treeEntries = []
        }

        if let rawAxes = (metaObj["fontAxes"] as? [String]) ?? (metaObj["font_axes"] as? [String]) ?? (metaObj["axes"] as? [String]) {
            self.fontAxes = rawAxes
        } else if let axisObjs = (metaObj["fontAxes"] as? [[String: Any]]) ?? (metaObj["font_axes"] as? [[String: Any]]) {
            self.fontAxes = axisObjs.compactMap { ($0["tag"] as? String) ?? ($0["name"] as? String) }
        } else {
            self.fontAxes = []
        }

        self.fontActivated = boolVal(["fontActivated", "font_activated"], in: metaObj)
        self.hasC2PA = boolVal(["hasC2PA", "has_c2pa", "c2pa"], in: metaObj)
            ?? boolVal(["hasC2PA", "has_c2pa"])
            ?? false

        if fontFamily == nil && fontSubfamily == nil && fontStyleCls == nil && fontLicense == nil
            && audioBpm == nil && audioKey == nil && audioLufs == nil && audioUcsCat == nil
            && meshTriangles == nil && meshMaterials == nil && aigcArch == nil
            && pageCount == nil && codeLang == nil && fontCjkMask == 0 && pbrSlotsMask == 0
            && metaJsonRaw == nil && videoCodec == nil && logProfile == nil && !hasC2PA
        {
            return nil
        }
    }
}

// MARK: - Viewport Batch Card Meta Slab Model (`trove_items_card_meta_slab`)

/// Bitmask for `trove_items_card_meta_slab(..., fields_mask)`.
enum CardMetaSlabMask {
    static let compound: UInt32     = 1 << 0 // mc/ck/roles
    static let textSnippet: UInt32  = 1 << 1 // ex/lang/vars
    static let swatchCurve: UInt32  = 1 << 2 // sw/curve
    static let audioSummary: UInt32 = 1 << 3 // bpm/key/lufs/ucs/pk
    static let fontSummary: UInt32  = 1 << 4 // fam/fstyles/cjk/lic/axes
    static let archiveDoc: UInt32   = 1 << 5 // sub/pages
    static let videoSummary: UInt32 = 1 << 6 // fps/vc/log/ac/bc/vfr/br/tc/ha/alpha
    static let all: UInt32          = 0x7F
}

/// Decoded viewport card rich metadata from `trove_items_card_meta_slab`.
/// Pure raster visual cards have empty slices and decode to `nil` (zero heap overhead).
struct WallCardMeta: Equatable, Sendable {
    let memberCount: Int?
    let compoundKind: CompoundKind?
    let memberRoles: [String]
    let excerpt: String?
    let codeLang: String?
    let variableCount: Int?
    let swatches: [SIMD3<Float>] // up to 8 RGB colors in [0, 1]
    let curve: [Float]?          // [x1, y1, x2, y2] cubic-bezier control points
    let audioBpm: Float?
    let audioKey: String?
    let audioLufs: Double?
    let audioUcs: String?
    let audioPeaks: [UInt8]      // optional 64-bar peaks from writable DB
    let fontFamily: String?
    let fontStyleCount: Int?
    let fontCjkMask: Int?
    let fontLicense: String?
    let subtitle: String?
    let pageCount: Int?
    // Bit 6 (`videoSummary`) fields
    let videoFps: Double?
    let videoCodec: String?
    let videoLogProfile: String?
    let videoAudioChannels: Int?
    let videoBookmarkCount: Int?
    let videoIsVfr: Bool
    let videoBitrateKbps: Int?
    let videoStartTimecode: String?
    let videoHasAudio: Bool?
    let videoHasAlpha: Bool
    let videoPlayCount: Int?

    static func parse(jsonData: Data) -> WallCardMeta? {
        guard !jsonData.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              !obj.isEmpty
        else { return nil }

        let mc = (obj["mc"] as? NSNumber)?.intValue
        let ck: CompoundKind? = {
            if let n = obj["ck"] as? NSNumber {
                return CompoundKind(rawValue: n.uint8Value)
            }
            if let s = obj["ck"] as? String {
                return CompoundKind(wireKey: s)
            }
            return nil
        }()
        let roles = (obj["roles"] as? [String]) ?? []
        let ex = (obj["ex"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let lang = (obj["lang"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let vars: Int? = {
            if let n = obj["vars"] as? NSNumber { return n.intValue }
            if let arr = obj["vars"] as? [Any] { return arr.count }
            return nil
        }()

        var swCols: [SIMD3<Float>] = []
        if let hexArr = obj["sw"] as? [String] {
            for h in hexArr.prefix(8) {
                if let rgb = parseHexRGB(h) { swCols.append(rgb) }
            }
        } else if let rgbArr = obj["sw"] as? [[NSNumber]] {
            for trip in rgbArr.prefix(8) where trip.count >= 3 {
                swCols.append(SIMD3<Float>(
                    max(0, min(1, trip[0].floatValue / 255.0)),
                    max(0, min(1, trip[1].floatValue / 255.0)),
                    max(0, min(1, trip[2].floatValue / 255.0))
                ))
            }
        }

        let curvePts: [Float]? = {
            if let arr = obj["curve"] as? [NSNumber], arr.count == 4 {
                return arr.map(\.floatValue)
            }
            return nil
        }()

        let bpm = (obj["bpm"] as? NSNumber)?.floatValue
        let aKey = (obj["key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let lufs = (obj["lufs"] as? NSNumber)?.doubleValue
        let ucs = (obj["ucs"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var peaks: [UInt8] = []
        if let arr = obj["pk"] as? [NSNumber] {
            peaks = arr.prefix(64).map { UInt8(clamping: $0.intValue) }
        } else if let b64 = obj["pk"] as? String, let d = Data(base64Encoded: b64) {
            peaks = Array(d.prefix(64))
        }

        let fam = (obj["fam"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let fstyles = (obj["fstyles"] as? NSNumber)?.intValue
        let cjk = (obj["cjk"] as? NSNumber)?.intValue
        let lic = (obj["lic"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let sub = (obj["sub"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let pages = (obj["pages"] as? NSNumber)?.intValue

        let vFps = (obj["fps"] as? NSNumber)?.doubleValue
        let vCodec = (obj["vc"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let vLog = (obj["log"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let vAc = (obj["ac"] as? NSNumber)?.intValue
        let vBc = (obj["bc"] as? NSNumber)?.intValue
        let vVfr = (obj["vfr"] as? Bool) ?? ((obj["vfr"] as? NSNumber)?.boolValue ?? false)
        let vBr = (obj["br"] as? NSNumber)?.intValue
        let vTc = (obj["tc"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let vHa: Bool? = {
            if let b = obj["ha"] as? Bool { return b }
            if let n = obj["ha"] as? NSNumber { return n.boolValue }
            return nil
        }()
        let vAlpha = (obj["alpha"] as? Bool) ?? ((obj["alpha"] as? NSNumber)?.boolValue ?? false)
        let vPc = (obj["pc"] as? NSNumber)?.intValue

        return WallCardMeta(
            memberCount: mc,
            compoundKind: ck,
            memberRoles: roles,
            excerpt: ex,
            codeLang: lang,
            variableCount: vars,
            swatches: swCols,
            curve: curvePts,
            audioBpm: bpm,
            audioKey: aKey,
            audioLufs: lufs,
            audioUcs: ucs,
            audioPeaks: peaks,
            fontFamily: fam,
            fontStyleCount: fstyles,
            fontCjkMask: cjk,
            fontLicense: lic,
            subtitle: sub,
            pageCount: pages,
            videoFps: vFps,
            videoCodec: vCodec,
            videoLogProfile: vLog,
            videoAudioChannels: vAc,
            videoBookmarkCount: vBc,
            videoIsVfr: vVfr,
            videoBitrateKbps: vBr,
            videoStartTimecode: vTc,
            videoHasAudio: vHa,
            videoHasAlpha: vAlpha,
            videoPlayCount: vPc
        )
    }

    private static func parseHexRGB(_ raw: String) -> SIMD3<Float>? {
        let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if hex.count == 6, let v = UInt32(hex, radix: 16) {
            return SIMD3<Float>(
                Float((v >> 16) & 0xFF) / 255.0,
                Float((v >> 8) & 0xFF) / 255.0,
                Float(v & 0xFF) / 255.0
            )
        }
        if hex.count == 3, let v = UInt32(hex, radix: 16) {
            let r = Float(((v >> 8) & 0xF) * 17) / 255.0
            let g = Float(((v >> 4) & 0xF) * 17) / 255.0
            let b = Float((v & 0xF) * 17) / 255.0
            return SIMD3<Float>(r, g, b)
        }
        return nil
    }
}

// MARK: - Read-Only `.nfo` Sidecar Film Metadata (`detail["nfo"]`)

/// Read-only Kodi / Jellyfin / Emby `.nfo` sidecar metadata parsed by Rust (`trove-core/src/nfo_probe.rs`).
struct VideoNfoMeta: Equatable, Sendable {
    let title: String?
    let originalTitle: String?
    let year: Int?
    let studio: String?
    let director: String?
    let actors: [String]
    let genres: [String]
    let series: String?
    let plot: String?
    let rating: Double?

    var isEmpty: Bool {
        title == nil && originalTitle == nil && year == nil && studio == nil
            && director == nil && actors.isEmpty && genres.isEmpty
            && series == nil && plot == nil && rating == nil
    }

    init?(dict: [String: Any]) {
        func cleanString(_ keys: [String]) -> String? {
            for k in keys {
                if let s = dict[k] as? String {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        func cleanArray(_ keys: [String]) -> [String] {
            for k in keys {
                let rawList: [String]
                if let arr = dict[k] as? [String] {
                    rawList = arr
                } else if let arr = dict[k] as? [Any] {
                    rawList = arr.compactMap { $0 as? String }
                } else {
                    continue
                }
                var seen = Set<String>()
                var out: [String] = []
                for item in rawList {
                    let t = item.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty && seen.insert(t.lowercased()).inserted {
                        out.append(t)
                    }
                }
                if !out.isEmpty { return out }
            }
            return []
        }

        self.title = cleanString(["title"])
        self.originalTitle = cleanString(["originalTitle", "original_title"])
        if let n = dict["year"] as? NSNumber {
            let y = n.intValue
            self.year = (y >= 1880 && y <= 2200) ? y : nil
        } else if let s = dict["year"] as? String, let y = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)),
                  y >= 1880 && y <= 2200
        {
            self.year = y
        } else {
            self.year = nil
        }
        self.studio = cleanString(["studio"])
        self.director = cleanString(["director"])
        self.actors = cleanArray(["actors"])
        self.genres = cleanArray(["genres"])
        self.series = cleanString(["series", "set"])
        self.plot = cleanString(["plot", "outline"])
        if let n = dict["rating"] as? NSNumber {
            let r = n.doubleValue
            self.rating = (r.isFinite && r > 0) ? r : nil
        } else {
            self.rating = nil
        }
        if isEmpty { return nil }
    }

    static func parse(from detail: [String: Any]?) -> VideoNfoMeta? {
        guard let detail else { return nil }
        if let nfo = detail["nfo"] as? [String: Any] {
            return VideoNfoMeta(dict: nfo)
        }
        if let dm = detail["domainMeta"] as? [String: Any],
           let meta = dm["meta"] as? [String: Any],
           let nfo = meta["nfo"] as? [String: Any]
        {
            return VideoNfoMeta(dict: nfo)
        }
        return nil
    }
}

// MARK: - Immutable format metadata from trove-types

enum AssetTaxonomy {
    private struct Catalog {
        let lower: [String]
        let upper: [String]
        var domains: [String: AssetDomain] = [:]
        var groups: [String: Set<String>] = [:]
        var archival: [String: (risk: String, recommended: String?)] = [:]

        init() {
            let manifest = TroveLibraryHandle.taxonomyManifest()
            lower = manifest?["extTable"] as? [String] ?? []
            upper = lower.map { $0.uppercased() }
            for entry in manifest?["extClassifications"] as? [[String: Any]] ?? [] {
                guard let ext = entry["ext"] as? String,
                      let code = FFIJSON.uint8(entry, "domain"),
                      let group = entry["previewGroup"] as? String else { continue }
                domains[ext] = AssetDomain(rawValue: code)
                groups[group, default: []].insert(ext)
                if let rating = entry["obsolescenceRisk"] as? String {
                    archival[ext] = (rating, entry["recommendedArchivalFormat"] as? String)
                }
            }
        }
    }

    // Initialized once for all windows. No per-card FFI calls or locks.
    private static let catalog = Catalog()
    static let imageExts = catalog.groups["image"] ?? []
    static let rawExts = catalog.groups["raw"] ?? []
    static let designExts = catalog.groups["design"] ?? []
    static let videoContainerExts = catalog.groups["video"] ?? []
    static let videoExts = videoContainerExts.union(catalog.groups["interactive"] ?? [])
    static let audioExts = catalog.groups["audio"] ?? []
    static let model3dExts = catalog.groups["3d"] ?? []
    static let creativeToolExts = catalog.groups["creative"] ?? []
    static let fontExts = catalog.groups["font"] ?? []
    static let docExts = catalog.groups["doc"] ?? []
    static let codeExts = catalog.groups["code"] ?? []
    static let webArchiveExts = catalog.groups["web"] ?? []

    @inline(__always)
    static func uppercasedExt(forCode code: UInt16) -> String? {
        code > 0 && Int(code) < catalog.upper.count ? catalog.upper[Int(code)] : nil
    }

    @inline(__always)
    static func lowercasedExt(forCode code: UInt16) -> String? {
        code > 0 && Int(code) < catalog.lower.count ? catalog.lower[Int(code)] : nil
    }

    @inline(__always)
    static func normalizeExt(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    static func archivalGuidance(forExt ext: String) -> (risk: String, recommended: String?) {
        catalog.archival[normalizeExt(ext)] ?? ("unknown", nil)
    }

    static func domain(forExt ext: String) -> AssetDomain {
        catalog.domains[normalizeExt(ext)] ?? .unknown
    }

    static func sfSymbol(forExt ext: String) -> String {
        let norm = normalizeExt(ext)
        if videoExts.contains(norm) { return "film" }
        if audioExts.contains(norm) { return "waveform" }
        if model3dExts.contains(norm) { return "cube.transparent" }
        if fontExts.contains(norm) { return "textformat" }
        if designExts.contains(norm) { return "paintbrush" }
        if rawExts.contains(norm) { return "camera.aperture" }
        if codeExts.contains(norm) { return "chevron.left.forwardslash.chevron.right" }
        if docExts.contains(norm) { return "doc.text" }
        if creativeToolExts.contains(norm) { return "wand.and.stars" }
        if webArchiveExts.contains(norm) { return "globe" }
        return "photo"
    }
}
