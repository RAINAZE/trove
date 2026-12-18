//! Orthogonal 3D Asset Taxonomy SSoT (`AssetDomain` x `AssetRepresentation` x `AssetTraits`),
//! plus `CardGrammar`, `CompoundKind`, `AssetSubtype`, executable blacklist, and wire packing.
//!
//! Single source of truth mirrored into Swift (`Core/AssetTaxonomy.swift`).

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const TAXONOMY_VERSION: u32 = 3;

/// Axis 1: User-facing asset domain (D1..=D8; 0 = Unknown for unprobed legacy rows).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum AssetDomain {
    #[default]
    Unknown = 0,
    Visual2d = 1,    // D1: 平面与静态视觉
    MotionVideo = 2, // D2: 动态与时序视觉
    AudioSound = 3,  // D3: 声音与音乐
    Spatial3d = 4,   // D4: 3D、材质与空间
    CreativeAi = 5,  // D5: 创作工具、设计系统与 AI
    Typography = 6,  // D6: 字体与排印
    TextCode = 7,    // D7: 文字、文档与代码片段
    WebArchive = 8,  // D8: 网页、引用与归档包
}

pub const ASSET_DOMAIN_COUNT: usize = 9;

pub const ASSET_DOMAIN_ORDER: [AssetDomain; ASSET_DOMAIN_COUNT] = [
    AssetDomain::Unknown,
    AssetDomain::Visual2d,
    AssetDomain::MotionVideo,
    AssetDomain::AudioSound,
    AssetDomain::Spatial3d,
    AssetDomain::CreativeAi,
    AssetDomain::Typography,
    AssetDomain::TextCode,
    AssetDomain::WebArchive,
];

impl AssetDomain {
    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::Visual2d,
            2 => Self::MotionVideo,
            3 => Self::AudioSound,
            4 => Self::Spatial3d,
            5 => Self::CreativeAi,
            6 => Self::Typography,
            7 => Self::TextCode,
            8 => Self::WebArchive,
            _ => Self::Unknown,
        }
    }

    #[inline]
    pub const fn key(self) -> &'static str {
        match self {
            Self::Unknown => "unknown",
            Self::Visual2d => "visual_2d",
            Self::MotionVideo => "motion_video",
            Self::AudioSound => "audio_sound",
            Self::Spatial3d => "spatial_3d",
            Self::CreativeAi => "creative_ai",
            Self::Typography => "typography",
            Self::TextCode => "text_code",
            Self::WebArchive => "web_archive",
        }
    }

    #[inline]
    pub const fn label_zh(self) -> &'static str {
        match self {
            Self::Unknown => "未分类",
            Self::Visual2d => "平面视觉",
            Self::MotionVideo => "动态视频",
            Self::AudioSound => "声音音乐",
            Self::Spatial3d => "3D 空间",
            Self::CreativeAi => "工具与 AI",
            Self::Typography => "字体排印",
            Self::TextCode => "文字与代码",
            Self::WebArchive => "网页与归档",
        }
    }

    #[inline]
    pub const fn label_en(self) -> &'static str {
        match self {
            Self::Unknown => "Unknown",
            Self::Visual2d => "Visual & Design",
            Self::MotionVideo => "Motion & Video",
            Self::AudioSound => "Audio & Sound",
            Self::Spatial3d => "3D & Spatial",
            Self::CreativeAi => "Tools & AI",
            Self::Typography => "Typography",
            Self::TextCode => "Text & Code",
            Self::WebArchive => "Web & Archive",
        }
    }

    pub fn from_key(s: &str) -> Option<Self> {
        let low = s.trim().to_ascii_lowercase();
        match low.as_str() {
            "0" | "unknown" => Some(Self::Unknown),
            "1" | "d1" | "visual" | "visual2d" | "visual_2d" | "2d" | "image" | "design" => {
                Some(Self::Visual2d)
            }
            "2" | "d2" | "motion" | "video" | "motionvideo" | "motion_video" => {
                Some(Self::MotionVideo)
            }
            "3" | "d3" | "audio" | "sound" | "audiosound" | "audio_sound" | "music" => {
                Some(Self::AudioSound)
            }
            "4" | "d4" | "3d" | "spatial" | "spatial3d" | "spatial_3d" | "model3d" => {
                Some(Self::Spatial3d)
            }
            "5" | "d5" | "ai" | "tools" | "creative" | "creativeai" | "creative_ai" | "aigc" => {
                Some(Self::CreativeAi)
            }
            "6" | "d6" | "font" | "fonts" | "typo" | "typography" => Some(Self::Typography),
            "7" | "d7" | "text" | "doc" | "docs" | "code" | "textcode" | "text_code" | "prompt" => {
                Some(Self::TextCode)
            }
            "8" | "d8" | "web" | "archive" | "webarchive" | "web_archive" | "bookmark" => {
                Some(Self::WebArchive)
            }
            _ => None,
        }
    }
}

/// Axis 2: Storage carrier / representation (2 bits: 0..=3).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum AssetRepresentation {
    #[default]
    Atomic = 0,    // Single file
    Compound = 1,  // Multi-file bundle (primary + asset_members)
    Virtual = 2,   // Inline first-class asset (asset_payloads)
    Reference = 3, // External reference / archive entry
}

pub const ASSET_REPRESENTATION_COUNT: usize = 4;

impl AssetRepresentation {
    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::Compound,
            2 => Self::Virtual,
            3 => Self::Reference,
            _ => Self::Atomic,
        }
    }

    #[inline]
    pub const fn key(self) -> &'static str {
        match self {
            Self::Atomic => "atomic",
            Self::Compound => "compound",
            Self::Virtual => "virtual",
            Self::Reference => "reference",
        }
    }

    #[inline]
    pub const fn label_zh(self) -> &'static str {
        match self {
            Self::Atomic => "单文件",
            Self::Compound => "复合包",
            Self::Virtual => "轻量虚拟",
            Self::Reference => "外部引用",
        }
    }

    pub fn from_key(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "0" | "atomic" | "file" | "single" => Some(Self::Atomic),
            "1" | "compound" | "bundle" | "pack" => Some(Self::Compound),
            "2" | "virtual" | "inline" => Some(Self::Virtual),
            "3" | "reference" | "ref" | "external" => Some(Self::Reference),
            _ => None,
        }
    }
}

/// Wall heterogeneous card rendering grammar (3 bits: 0..=7).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum CardGrammar {
    #[default]
    VisualCanvas = 0,
    AudioWaveform = 1,
    TypoText = 2,
    CodeSnippet = 3,
    SwatchAtom = 4,
    FontSpecimen = 5,
    LutFilter = 6,
    ArchiveContainer = 7,
}

impl CardGrammar {
    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::AudioWaveform,
            2 => Self::TypoText,
            3 => Self::CodeSnippet,
            4 => Self::SwatchAtom,
            5 => Self::FontSpecimen,
            6 => Self::LutFilter,
            7 => Self::ArchiveContainer,
            _ => Self::VisualCanvas,
        }
    }

    #[inline]
    pub const fn key(self) -> &'static str {
        match self {
            Self::VisualCanvas => "visual_canvas",
            Self::AudioWaveform => "audio_waveform",
            Self::TypoText => "typo_text",
            Self::CodeSnippet => "code_snippet",
            Self::SwatchAtom => "swatch_atom",
            Self::FontSpecimen => "font_specimen",
            Self::LutFilter => "lut_filter",
            Self::ArchiveContainer => "archive_container",
        }
    }
}

/// Compound asset bundle classification (4 bits: 0..=15).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum CompoundKind {
    #[default]
    None = 0,
    RawJpgPair = 1,
    ImageSequence = 2,
    PbrMaterialSet = 3,
    FontFamily = 4,
    LivePhoto = 5,
    ProjectPreviewPair = 6,
    AudioStems = 7,
    IconPack = 8,
    SpriteSheet = 9,
    Model3DBundle = 10,
    MockupPack = 11,
    WebArchivePair = 12,
    ArchiveContainer = 13,
    Rig2DBundle = 14,
    CustomBundle = 15,
}

impl CompoundKind {
    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::RawJpgPair,
            2 => Self::ImageSequence,
            3 => Self::PbrMaterialSet,
            4 => Self::FontFamily,
            5 => Self::LivePhoto,
            6 => Self::ProjectPreviewPair,
            7 => Self::AudioStems,
            8 => Self::IconPack,
            9 => Self::SpriteSheet,
            10 => Self::Model3DBundle,
            11 => Self::MockupPack,
            12 => Self::WebArchivePair,
            13 => Self::ArchiveContainer,
            14 => Self::Rig2DBundle,
            15 => Self::CustomBundle,
            _ => Self::None,
        }
    }

    #[inline]
    pub const fn key(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::RawJpgPair => "raw_jpg_pair",
            Self::ImageSequence => "image_sequence",
            Self::PbrMaterialSet => "pbr_material_set",
            Self::FontFamily => "font_family",
            Self::LivePhoto => "live_photo",
            Self::ProjectPreviewPair => "project_preview_pair",
            Self::AudioStems => "audio_stems",
            Self::IconPack => "icon_pack",
            Self::SpriteSheet => "sprite_sheet",
            Self::Model3DBundle => "model_3d_bundle",
            Self::MockupPack => "mockup_pack",
            Self::WebArchivePair => "web_archive_pair",
            Self::ArchiveContainer => "archive_container",
            Self::Rig2DBundle => "rig_2d_bundle",
            Self::CustomBundle => "custom_bundle",
        }
    }

    pub fn from_key(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "0" | "none" => Some(Self::None),
            "1" | "raw_jpg_pair" | "raw_jpg" | "rawjpg" => Some(Self::RawJpgPair),
            "2" | "image_sequence" | "sequence" | "seq" => Some(Self::ImageSequence),
            "3" | "pbr_material_set" | "pbr" | "pbr_set" => Some(Self::PbrMaterialSet),
            "4" | "font_family" | "fontfamily" => Some(Self::FontFamily),
            "5" | "live_photo" | "livephoto" => Some(Self::LivePhoto),
            "6" | "project_preview_pair" | "project_pair" => Some(Self::ProjectPreviewPair),
            "7" | "audio_stems" | "stems" => Some(Self::AudioStems),
            "8" | "icon_pack" | "icons" => Some(Self::IconPack),
            "9" | "sprite_sheet" | "spritesheet" | "atlas" => Some(Self::SpriteSheet),
            "10" | "model_3d_bundle" | "model3d" | "3d_bundle" => Some(Self::Model3DBundle),
            "11" | "mockup_pack" | "mockup" => Some(Self::MockupPack),
            "12" | "web_archive_pair" | "web_pair" => Some(Self::WebArchivePair),
            "13" | "archive_container" | "archive" => Some(Self::ArchiveContainer),
            "14" | "rig_2d_bundle" | "rig2d" => Some(Self::Rig2DBundle),
            "15" | "custom_bundle" | "custom" => Some(Self::CustomBundle),
            _ => None,
        }
    }
}

/// Fine-grained asset subtype (0..=48).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum AssetSubtype {
    #[default]
    Unknown = 0,
    // D1 Visual2d (1..=11)
    RasterImage = 1,
    CameraRaw = 2,
    VectorSvg = 3,
    DesignSource = 4,
    PixelArt = 5,
    SeamlessTexture = 6,
    SpriteAtlas = 7,
    ExrMultilayer = 8,
    IconAsset = 9,
    IllustrationSource = 10,
    PrintLayout = 11,
    // D2 MotionVideo (12..=17)
    VideoClip = 12,
    AnimatedImage = 13,
    LivePhoto = 14,
    ImageSequence = 15,
    InteractiveMotion = 16,
    VfxOverlay = 17,
    // D3 AudioSound (18..=22)
    AudioTrack = 18,
    SoundEffect = 19,
    MusicLoop = 20,
    AudioStem = 21,
    MidiSequence = 22,
    // D4 Spatial3d (23..=29)
    MeshModel = 23,
    DccScene = 24,
    PbrMaterial = 25,
    HdriEnv = 26,
    GaussianSplat = 27,
    VolumetricVdb = 28,
    SpatialMedia = 29,
    // D5 CreativeAi (30..=37)
    Lut3d = 30,
    BrushPack = 31,
    PaletteSwatch = 32,
    EasingCurve = 33,
    DesignTokens = 34,
    ShaderCode = 35,
    AigcModel = 36,
    WorkflowGraph = 37,
    // D6 Typography (38..=40)
    FontFile = 38,
    VariableFont = 39,
    FontCollection = 40,
    // D7 TextCode (41..=45)
    DocumentPdf = 41,
    EbookComic = 42,
    PromptTemplate = 43,
    MarkdownNote = 44,
    CodeSnippet = 45,
    // D8 WebArchive (46..=48)
    WebBookmark = 46,
    WebArchive = 47,
    ArchivePackage = 48,
}

const SUBTYPE_TABLE: [(AssetSubtype, &str); 49] = [
    (AssetSubtype::Unknown, "unknown"),
    (AssetSubtype::RasterImage, "raster_image"),
    (AssetSubtype::CameraRaw, "camera_raw"),
    (AssetSubtype::VectorSvg, "vector_svg"),
    (AssetSubtype::DesignSource, "design_source"),
    (AssetSubtype::PixelArt, "pixel_art"),
    (AssetSubtype::SeamlessTexture, "seamless_texture"),
    (AssetSubtype::SpriteAtlas, "sprite_atlas"),
    (AssetSubtype::ExrMultilayer, "exr_multilayer"),
    (AssetSubtype::IconAsset, "icon_asset"),
    (AssetSubtype::IllustrationSource, "illustration_source"),
    (AssetSubtype::PrintLayout, "print_layout"),
    (AssetSubtype::VideoClip, "video_clip"),
    (AssetSubtype::AnimatedImage, "animated_image"),
    (AssetSubtype::LivePhoto, "live_photo"),
    (AssetSubtype::ImageSequence, "image_sequence"),
    (AssetSubtype::InteractiveMotion, "interactive_motion"),
    (AssetSubtype::VfxOverlay, "vfx_overlay"),
    (AssetSubtype::AudioTrack, "audio_track"),
    (AssetSubtype::SoundEffect, "sound_effect"),
    (AssetSubtype::MusicLoop, "music_loop"),
    (AssetSubtype::AudioStem, "audio_stem"),
    (AssetSubtype::MidiSequence, "midi_sequence"),
    (AssetSubtype::MeshModel, "mesh_model"),
    (AssetSubtype::DccScene, "dcc_scene"),
    (AssetSubtype::PbrMaterial, "pbr_material"),
    (AssetSubtype::HdriEnv, "hdri_env"),
    (AssetSubtype::GaussianSplat, "gaussian_splat"),
    (AssetSubtype::VolumetricVdb, "volumetric_vdb"),
    (AssetSubtype::SpatialMedia, "spatial_media"),
    (AssetSubtype::Lut3d, "lut_3d"),
    (AssetSubtype::BrushPack, "brush_pack"),
    (AssetSubtype::PaletteSwatch, "palette_swatch"),
    (AssetSubtype::EasingCurve, "easing_curve"),
    (AssetSubtype::DesignTokens, "design_tokens"),
    (AssetSubtype::ShaderCode, "shader_code"),
    (AssetSubtype::AigcModel, "aigc_model"),
    (AssetSubtype::WorkflowGraph, "workflow_graph"),
    (AssetSubtype::FontFile, "font_file"),
    (AssetSubtype::VariableFont, "variable_font"),
    (AssetSubtype::FontCollection, "font_collection"),
    (AssetSubtype::DocumentPdf, "document_pdf"),
    (AssetSubtype::EbookComic, "ebook_comic"),
    (AssetSubtype::PromptTemplate, "prompt_template"),
    (AssetSubtype::MarkdownNote, "markdown_note"),
    (AssetSubtype::CodeSnippet, "code_snippet"),
    (AssetSubtype::WebBookmark, "web_bookmark"),
    (AssetSubtype::WebArchive, "web_archive"),
    (AssetSubtype::ArchivePackage, "archive_package"),
];

impl AssetSubtype {
    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        if (v as usize) < SUBTYPE_TABLE.len() {
            SUBTYPE_TABLE[v as usize].0
        } else {
            Self::Unknown
        }
    }

    #[inline]
    pub const fn key(self) -> &'static str {
        SUBTYPE_TABLE[self as usize].1
    }

    pub fn from_key(s: &str) -> Option<Self> {
        let trimmed = s.trim();
        SUBTYPE_TABLE
            .iter()
            .find(|&&(_, k)| k.eq_ignore_ascii_case(trimmed))
            .map(|&(st, _)| st)
    }
}

/// Axis 3: Orthogonal capability/feature bitmask (`u64`).
/// Bits `0..=6` match v0.8.0 `MEDIA_FLAG_*` byte-for-byte.
/// Bits `0..=31` map 1:1 to `TroveCardRectV4.media_flags` (`u32`).
pub mod trait_bits {
    // Legacy MEDIA_FLAG_* (0..=6) — FROZEN
    pub const ANIMATED: u64 = 1 << 0;
    pub const HDR: u64 = 1 << 1;
    pub const WIDE_GAMUT: u64 = 1 << 2;
    pub const CAMERA_RAW: u64 = 1 << 3;
    pub const HAS_ALPHA: u64 = 1 << 4;
    pub const HAS_GPS: u64 = 1 << 5;
    pub const HAS_AI_META: u64 = 1 << 6;

    // Hot-path rendering / badge traits (7..=31) -> fit in TroveCardRectV4.media_flags
    pub const VECTOR: u64 = 1 << 7;
    pub const PIXEL_ART: u64 = 1 << 8;
    pub const TILEABLE: u64 = 1 << 9;
    pub const MULTI_ARTBOARD: u64 = 1 << 10;
    pub const RAW_JPG_PAIR: u64 = 1 << 11;
    pub const LOG_COLOR_SPACE: u64 = 1 << 12;
    pub const VFX_OVERLAY: u64 = 1 << 13;
    pub const INTERACTIVE_MOTION: u64 = 1 << 14;
    pub const IMAGE_SEQUENCE: u64 = 1 << 15;
    pub const AUDIO_WAVEFORM: u64 = 1 << 16;
    pub const AUDIO_STEMS: u64 = 1 << 17;
    pub const HAS_TRANSCRIPT: u64 = 1 << 18;
    pub const SCENE_3D: u64 = 1 << 19;
    pub const PBR_MATERIAL: u64 = 1 << 20;
    pub const HDRI_360: u64 = 1 << 21;
    pub const LUT_3D: u64 = 1 << 22;
    pub const VARIABLE_FONT: u64 = 1 << 23;
    pub const FONT_FAMILY: u64 = 1 << 24;
    pub const PROMPT_TEMPLATE: u64 = 1 << 25;
    pub const CODE_SNIPPET: u64 = 1 << 26;
    pub const EBOOK_SPREAD: u64 = 1 << 27;
    pub const ARCHIVE_INSPECTABLE: u64 = 1 << 28;
    pub const WEB_BOOKMARK: u64 = 1 << 29;
    pub const IS_COMPOUND: u64 = 1 << 30;
    pub const IS_VIRTUAL: u64 = 1 << 31;

    // Extended capability / query / safety traits (32..=63)
    pub const CMYK_PRINT: u64 = 1 << 32;
    pub const MULTILAYER_EXR: u64 = 1 << 33;
    pub const SPRITE_SHEET: u64 = 1 << 34;
    pub const HAS_TIMELAPSE: u64 = 1 << 35;
    pub const HAS_C2PA: u64 = 1 << 36;
    pub const LIVE_PHOTO: u64 = 1 << 37;
    pub const RIGGED_2D: u64 = 1 << 38;
    pub const HAS_AUDIO: u64 = 1 << 39;
    pub const HAS_BPM_KEY: u64 = 1 << 40;
    pub const SEAMLESS_LOOP: u64 = 1 << 41;
    pub const TRANSCRIBABLE: u64 = 1 << 42;
    pub const MIDI_OR_SYNTH: u64 = 1 << 43;
    pub const RIGGED_3D: u64 = 1 << 44;
    pub const GAUSSIAN_SPLAT: u64 = 1 << 45;
    pub const SPATIAL_MVHEVC: u64 = 1 << 46;
    pub const VOLUMETRIC_VDB: u64 = 1 << 47;
    pub const CAD_DCC_SOURCE: u64 = 1 << 48;
    pub const BRUSH_PACK: u64 = 1 << 49;
    pub const PALETTE_SWATCH: u64 = 1 << 50;
    pub const EASING_CURVE: u64 = 1 << 51;
    pub const DESIGN_TOKENS: u64 = 1 << 52;
    pub const SHADER_LIVE: u64 = 1 << 53;
    pub const AIGC_MODEL: u64 = 1 << 54;
    pub const WORKFLOW_GRAPH: u64 = 1 << 55;
    pub const FONT_ACTIVATABLE: u64 = 1 << 56;
    pub const FONT_CJK: u64 = 1 << 57;
    pub const FONT_COMMERCIAL_OK: u64 = 1 << 58;
    pub const READABLE_TEXT: u64 = 1 << 59;
    pub const TIMED_SUBTITLE: u64 = 1 << 60;
    pub const SANDBOX_ACTIVE: u64 = 1 << 61;
    pub const COMPOUND_LOCKED: u64 = 1 << 62;
    pub const EXTERNAL_REF: u64 = 1 << 63;
}

/// All 64 named trait bits `(bit_index, canonical_key)`.
pub const TRAIT_NAMES: &[(u8, &str)] = &[
    (0, "animated"),
    (1, "hdr"),
    (2, "wide_gamut"),
    (3, "camera_raw"),
    (4, "has_alpha"),
    (5, "has_gps"),
    (6, "has_ai_meta"),
    (7, "vector"),
    (8, "pixel_art"),
    (9, "tileable"),
    (10, "multi_artboard"),
    (11, "raw_jpg_pair"),
    (12, "log_color_space"),
    (13, "vfx_overlay"),
    (14, "interactive_motion"),
    (15, "image_sequence"),
    (16, "audio_waveform"),
    (17, "audio_stems"),
    (18, "has_transcript"),
    (19, "scene_3d"),
    (20, "pbr_material"),
    (21, "hdri_360"),
    (22, "lut_3d"),
    (23, "variable_font"),
    (24, "font_family"),
    (25, "prompt_template"),
    (26, "code_snippet"),
    (27, "ebook_spread"),
    (28, "archive_inspectable"),
    (29, "web_bookmark"),
    (30, "is_compound"),
    (31, "is_virtual"),
    (32, "cmyk_print"),
    (33, "multilayer_exr"),
    (34, "sprite_sheet"),
    (35, "has_timelapse"),
    (36, "has_c2pa"),
    (37, "live_photo"),
    (38, "rigged_2d"),
    (39, "has_audio"),
    (40, "has_bpm_key"),
    (41, "seamless_loop"),
    (42, "transcribable"),
    (43, "midi_or_synth"),
    (44, "rigged_3d"),
    (45, "gaussian_splat"),
    (46, "spatial_mvhevc"),
    (47, "volumetric_vdb"),
    (48, "cad_dcc_source"),
    (49, "brush_pack"),
    (50, "palette_swatch"),
    (51, "easing_curve"),
    (52, "design_tokens"),
    (53, "shader_live"),
    (54, "aigc_model"),
    (55, "workflow_graph"),
    (56, "font_activatable"),
    (57, "font_cjk"),
    (58, "font_commercial_ok"),
    (59, "readable_text"),
    (60, "timed_subtitle"),
    (61, "sandbox_active"),
    (62, "compound_locked"),
    (63, "external_ref"),
];

/// Look up a single trait bitmask by canonical key or common DSL alias.
pub fn trait_bit_from_name(name: &str) -> Option<u64> {
    let low = name.trim().to_ascii_lowercase();
    for &(bit, key) in TRAIT_NAMES {
        if key == low {
            return Some(1u64 << bit);
        }
    }
    match low.as_str() {
        "anim" => Some(trait_bits::ANIMATED),
        "raw" => Some(trait_bits::CAMERA_RAW),
        "alpha" => Some(trait_bits::HAS_ALPHA),
        "gps" => Some(trait_bits::HAS_GPS),
        "ai" | "ai_meta" => Some(trait_bits::HAS_AI_META),
        "pixel" | "pixelart" => Some(trait_bits::PIXEL_ART),
        "seamless" => Some(trait_bits::TILEABLE),
        "artboard" | "artboards" => Some(trait_bits::MULTI_ARTBOARD),
        "log" => Some(trait_bits::LOG_COLOR_SPACE),
        "vfx" => Some(trait_bits::VFX_OVERLAY),
        "lottie" | "rive" => Some(trait_bits::INTERACTIVE_MOTION),
        "seq" | "sequence" => Some(trait_bits::IMAGE_SEQUENCE),
        "waveform" => Some(trait_bits::AUDIO_WAVEFORM),
        "stems" => Some(trait_bits::AUDIO_STEMS),
        "transcript" => Some(trait_bits::HAS_TRANSCRIPT),
        "3d" => Some(trait_bits::SCENE_3D),
        "pbr" => Some(trait_bits::PBR_MATERIAL),
        "hdri" => Some(trait_bits::HDRI_360),
        "lut" => Some(trait_bits::LUT_3D),
        "variable" | "varfont" => Some(trait_bits::VARIABLE_FONT),
        "prompt" => Some(trait_bits::PROMPT_TEMPLATE),
        "code" => Some(trait_bits::CODE_SNIPPET),
        "ebook" | "comic" => Some(trait_bits::EBOOK_SPREAD),
        "archive" => Some(trait_bits::ARCHIVE_INSPECTABLE),
        "bookmark" => Some(trait_bits::WEB_BOOKMARK),
        "compound" => Some(trait_bits::IS_COMPOUND),
        "virtual" => Some(trait_bits::IS_VIRTUAL),
        "cmyk" => Some(trait_bits::CMYK_PRINT),
        "exr" => Some(trait_bits::MULTILAYER_EXR),
        "sprite" => Some(trait_bits::SPRITE_SHEET),
        "timelapse" => Some(trait_bits::HAS_TIMELAPSE),
        "c2pa" => Some(trait_bits::HAS_C2PA),
        "live" | "livephoto" => Some(trait_bits::LIVE_PHOTO),
        "bpm" => Some(trait_bits::HAS_BPM_KEY),
        "loop" => Some(trait_bits::SEAMLESS_LOOP),
        "midi" => Some(trait_bits::MIDI_OR_SYNTH),
        "3dgs" | "splat" => Some(trait_bits::GAUSSIAN_SPLAT),
        "vdb" => Some(trait_bits::VOLUMETRIC_VDB),
        "brush" => Some(trait_bits::BRUSH_PACK),
        "palette" | "swatch" => Some(trait_bits::PALETTE_SWATCH),
        "easing" | "curve" => Some(trait_bits::EASING_CURVE),
        "tokens" => Some(trait_bits::DESIGN_TOKENS),
        "shader" => Some(trait_bits::SHADER_LIVE),
        "model" | "lora" | "checkpoint" => Some(trait_bits::AIGC_MODEL),
        "workflow" | "comfy" | "comfyui" => Some(trait_bits::WORKFLOW_GRAPH),
        "cjk" => Some(trait_bits::FONT_CJK),
        "commercial" => Some(trait_bits::FONT_COMMERCIAL_OK),
        "subtitle" | "srt" => Some(trait_bits::TIMED_SUBTITLE),
        "sandbox" => Some(trait_bits::SANDBOX_ACTIVE),
        "locked" => Some(trait_bits::COMPOUND_LOCKED),
        _ => None,
    }
}

/// Convert a traits bitmask into a list of canonical trait keys.
pub fn traits_to_names(mask: u64) -> Vec<&'static str> {
    if mask == 0 {
        return Vec::new();
    }
    let mut out = Vec::new();
    for &(bit, key) in TRAIT_NAMES {
        if (mask & (1u64 << bit)) != 0 {
            out.push(key);
        }
    }
    out
}

/// Schema v4 extension trait bitmask constants (`u64`) for traits beyond the 64-bit `trait_bits`.
/// Persisted in `assets.traits_ext` (`INTEGER NOT NULL DEFAULT 0`) and stored sparsely in RAM
/// so `ItemRecord` remains strictly frozen at 424 bytes.
pub mod trait_ext_bits {
    /// C2PA provenance verified with matching Hard Binding (bytes intact).
    pub const C2PA_HARD_BINDING_OK: u64 = 1 << 0;
    /// C2PA provenance detected tampering (Hard Binding or signature/chain mismatch).
    pub const C2PA_TAMPERED: u64 = 1 << 1;
    /// Visual saliency focal point (`focal_x`/`focal_y`) computed by Vision / analyzer.
    pub const HAS_SALIENCY_FOCAL: u64 = 1 << 2;
    /// Zero-tag audio MIR features (Camelot key / BPM / stereo phase) extracted.
    pub const HAS_AUDIO_MIR: u64 = 1 << 3;
    /// Asset participates in one or more `asset_refs` (transclusions / external backlinks).
    pub const HAS_EXTERNAL_REFS: u64 = 1 << 4;
    /// Asset participates in a saved `visual_trails` exploration trail.
    pub const HAS_VISUAL_TRAIL: u64 = 1 << 5;
    /// Asset has moodboard edge connections (`moodboard_edges`).
    pub const HAS_MOODBOARD_EDGES: u64 = 1 << 6;
    /// Asset has archival preservation fixity record (`asset_preservation`).
    pub const HAS_PRESERVATION_RECORD: u64 = 1 << 7;
    /// Asset has perceptual color distribution (`Sliced-W2` / multi-swatch histogram).
    pub const HAS_COLOR_HISTOGRAM: u64 = 1 << 8;
    /// Asset has active cloud-sync conflict copy requiring user review.
    pub const HAS_SYNC_CONFLICT: u64 = 1 << 9;
}

/// Named Schema v4 extension traits `(bit_index, canonical_key)`.
pub const TRAIT_EXT_NAMES: &[(u8, &str)] = &[
    (0, "c2pa_hard_binding_ok"),
    (1, "c2pa_tampered"),
    (2, "has_saliency_focal"),
    (3, "has_audio_mir"),
    (4, "has_external_refs"),
    (5, "has_visual_trail"),
    (6, "has_moodboard_edges"),
    (7, "has_preservation_record"),
    (8, "has_color_histogram"),
    (9, "has_sync_conflict"),
];

/// Look up an extension trait bitmask (`AssetTraitsExt`) by canonical key or alias.
pub fn trait_ext_bit_from_name(name: &str) -> Option<u64> {
    let low = name.trim().to_ascii_lowercase();
    for &(bit, key) in TRAIT_EXT_NAMES {
        if key == low {
            return Some(1u64 << bit);
        }
    }
    match low.as_str() {
        "c2pa_intact" | "hard_binding" => Some(trait_ext_bits::C2PA_HARD_BINDING_OK),
        "tampered" => Some(trait_ext_bits::C2PA_TAMPERED),
        "saliency" | "focal" => Some(trait_ext_bits::HAS_SALIENCY_FOCAL),
        "audio_mir" | "mir" => Some(trait_ext_bits::HAS_AUDIO_MIR),
        "backlinks" | "refs" => Some(trait_ext_bits::HAS_EXTERNAL_REFS),
        "trail" | "trails" => Some(trait_ext_bits::HAS_VISUAL_TRAIL),
        "edges" => Some(trait_ext_bits::HAS_MOODBOARD_EDGES),
        "preservation" | "fixity" => Some(trait_ext_bits::HAS_PRESERVATION_RECORD),
        "color_hist" | "sliced_w2" => Some(trait_ext_bits::HAS_COLOR_HISTOGRAM),
        "sync_conflict" => Some(trait_ext_bits::HAS_SYNC_CONFLICT),
        _ => None,
    }
}

/// Convert an extension traits bitmask into its list of canonical keys.
pub fn traits_ext_to_names(mask: u64) -> Vec<&'static str> {
    if mask == 0 {
        return Vec::new();
    }
    let mut out = Vec::new();
    for &(bit, key) in TRAIT_EXT_NAMES {
        if (mask & (1u64 << bit)) != 0 {
            out.push(key);
        }
    }
    out
}

/// Strongly-typed 64-bit extension bitmask (`Schema v4` `assets.traits_ext`), providing
/// 64 additional orthogonal trait slots without expanding `ItemRecord` (frozen at 424 B).
#[repr(transparent)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(transparent)]
pub struct AssetTraitsExt(pub u64);

impl AssetTraitsExt {
    pub const EMPTY: Self = Self(0);

    #[inline]
    pub const fn new(bits: u64) -> Self {
        Self(bits)
    }

    #[inline]
    pub const fn from_i64(bits: i64) -> Self {
        Self(bits as u64)
    }

    #[inline]
    pub const fn bits(self) -> u64 {
        self.0
    }

    #[inline]
    pub const fn as_i64(self) -> i64 {
        self.0 as i64
    }

    #[inline]
    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }

    #[inline]
    pub const fn contains(self, mask: u64) -> bool {
        (self.0 & mask) == mask
    }

    #[inline]
    pub const fn intersects(self, mask: u64) -> bool {
        (self.0 & mask) != 0
    }

    #[inline]
    pub const fn contains_ext(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    #[inline]
    pub const fn with(self, mask: u64) -> Self {
        Self(self.0 | mask)
    }

    #[inline]
    pub const fn without(self, mask: u64) -> Self {
        Self(self.0 & !mask)
    }

    #[inline]
    pub fn insert(&mut self, mask: u64) {
        self.0 |= mask;
    }

    #[inline]
    pub fn remove(&mut self, mask: u64) {
        self.0 &= !mask;
    }

    #[inline]
    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    #[inline]
    pub const fn intersection(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }

    #[inline]
    pub fn from_name(name: &str) -> Option<Self> {
        trait_ext_bit_from_name(name).map(Self)
    }

    pub fn to_names(self) -> Vec<&'static str> {
        traits_ext_to_names(self.0)
    }
}

impl From<u64> for AssetTraitsExt {
    #[inline]
    fn from(bits: u64) -> Self {
        Self(bits)
    }
}

impl From<AssetTraitsExt> for u64 {
    #[inline]
    fn from(v: AssetTraitsExt) -> Self {
        v.0
    }
}

impl std::ops::BitOr for AssetTraitsExt {
    type Output = Self;
    #[inline]
    fn bitor(self, rhs: Self) -> Self {
        Self(self.0 | rhs.0)
    }
}

impl std::ops::BitOr<u64> for AssetTraitsExt {
    type Output = Self;
    #[inline]
    fn bitor(self, rhs: u64) -> Self {
        Self(self.0 | rhs)
    }
}

impl std::ops::BitOrAssign for AssetTraitsExt {
    #[inline]
    fn bitor_assign(&mut self, rhs: Self) {
        self.0 |= rhs.0;
    }
}

impl std::ops::BitOrAssign<u64> for AssetTraitsExt {
    #[inline]
    fn bitor_assign(&mut self, rhs: u64) {
        self.0 |= rhs;
    }
}

impl std::ops::BitAnd for AssetTraitsExt {
    type Output = Self;
    #[inline]
    fn bitand(self, rhs: Self) -> Self {
        Self(self.0 & rhs.0)
    }
}

impl std::ops::BitAnd<u64> for AssetTraitsExt {
    type Output = Self;
    #[inline]
    fn bitand(self, rhs: u64) -> Self {
        Self(self.0 & rhs)
    }
}

impl std::ops::BitAndAssign for AssetTraitsExt {
    #[inline]
    fn bitand_assign(&mut self, rhs: Self) {
        self.0 &= rhs.0;
    }
}

/// Pack `AssetDomain` (bits `0..=3`) + `AssetRepresentation` (bits `4..=5`) into 1 wire byte.
#[inline]
pub const fn pack_domain_repr(domain: AssetDomain, repr: AssetRepresentation) -> u8 {
    ((domain as u8) & 0x0F) | (((repr as u8) & 0x03) << 4)
}

/// Unpack `domain_repr` wire byte back into `(AssetDomain, AssetRepresentation)`.
#[inline]
pub const fn unpack_domain_repr(v: u8) -> (AssetDomain, AssetRepresentation) {
    (
        AssetDomain::from_u8(v & 0x0F),
        AssetRepresentation::from_u8((v >> 4) & 0x03),
    )
}

/// Pack `CardGrammar` (bits `0..=3`) + `CompoundKind` (bits `4..=7`) into 1 wire byte.
#[inline]
pub const fn pack_grammar_compound(grammar: CardGrammar, compound: CompoundKind) -> u8 {
    ((grammar as u8) & 0x0F) | (((compound as u8) & 0x0F) << 4)
}

/// Unpack `grammar_compound` wire byte back into `(CardGrammar, CompoundKind)`.
#[inline]
pub const fn unpack_grammar_compound(v: u8) -> (CardGrammar, CompoundKind) {
    (
        CardGrammar::from_u8(v & 0x0F),
        CompoundKind::from_u8((v >> 4) & 0x0F),
    )
}

/// Explicit security blacklist: executables, installers, native binary plugins, and build artifacts.
/// Hard-rejected from creative auto-import / watch / In-Place indexing.
pub const REJECTED_EXECUTABLE_EXTS: &[&str] = &[
    "app", "pkg", "dmg", "exe", "dll", "so", "dylib", "kext", "vst3", "vst", "component", "au",
    "aaxplugin", "msi", "bat", "cmd", "sh", "command", "iso", "deb", "rpm", "apk", "ipa", "bin",
    "run", "elf", "o", "a", "lib", "pdb", "class", "pyc", "pyo", "wasm",
];

#[inline]
pub fn is_rejected_executable_ext(ext: &str) -> bool {
    let trimmed = ext.trim().trim_start_matches('.');
    !trimmed.is_empty()
        && REJECTED_EXECUTABLE_EXTS
            .iter()
            .any(|&bad| bad.eq_ignore_ascii_case(trimmed))
}

/// Static extension-based classification result (before deep content probing overrides it).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExtClassificationV3 {
    pub domain: AssetDomain,
    pub representation: AssetRepresentation,
    pub subtype: AssetSubtype,
    pub card_grammar: CardGrammar,
    pub default_traits: u64,
}

impl ExtClassificationV3 {
    pub const UNKNOWN: Self = Self::new(
        AssetDomain::Unknown,
        AssetRepresentation::Atomic,
        AssetSubtype::Unknown,
        CardGrammar::VisualCanvas,
        0,
    );

    #[inline]
    const fn new(
        domain: AssetDomain,
        representation: AssetRepresentation,
        subtype: AssetSubtype,
        card_grammar: CardGrammar,
        default_traits: u64,
    ) -> Self {
        Self { domain, representation, subtype, card_grammar, default_traits }
    }

    #[inline]
    const fn atomic(
        domain: AssetDomain,
        subtype: AssetSubtype,
        card_grammar: CardGrammar,
        default_traits: u64,
    ) -> Self {
        Self::new(domain, AssetRepresentation::Atomic, subtype, card_grammar, default_traits)
    }

    #[inline]
    const fn virt(
        domain: AssetDomain,
        subtype: AssetSubtype,
        card_grammar: CardGrammar,
        default_traits: u64,
    ) -> Self {
        Self::new(
            domain,
            AssetRepresentation::Virtual,
            subtype,
            card_grammar,
            trait_bits::IS_VIRTUAL | default_traits,
        )
    }
}

/// Zero-allocation O(1) static 3D taxonomy classification for an already-lowercased extension.
#[inline]
pub fn classify_ext_v3(ext_lower: &str) -> ExtClassificationV3 {
    use trait_bits as tb;
    use AssetDomain as D;
    use AssetSubtype as S;
    use CardGrammar as G;
    let e = ext_lower.trim().trim_start_matches('.');
    if e.is_empty() {
        return ExtClassificationV3::UNKNOWN;
    }
    match e {
        // --- D1: Visual2d ---
        "jpg" | "jpeg" | "bmp" | "jxl" | "qoi" | "jp2" | "j2k" => {
            ExtClassificationV3::atomic(D::Visual2d, S::RasterImage, G::VisualCanvas, 0)
        }
        "png" | "webp" | "tif" | "tiff" | "avif" | "heic" | "heif" | "heics" | "hif" | "tga" => {
            ExtClassificationV3::atomic(D::Visual2d, S::RasterImage, G::VisualCanvas, tb::HAS_ALPHA)
        }
        "dpx" => ExtClassificationV3::atomic(
            D::Visual2d, S::RasterImage, G::VisualCanvas, tb::HDR | tb::WIDE_GAMUT,
        ),
        "ico" | "icns" => {
            ExtClassificationV3::atomic(D::Visual2d, S::IconAsset, G::VisualCanvas, tb::HAS_ALPHA)
        }
        "svg" => ExtClassificationV3::atomic(
            D::Visual2d, S::VectorSvg, G::VisualCanvas, tb::VECTOR | tb::HAS_ALPHA | tb::SANDBOX_ACTIVE,
        ),
        "exr" => ExtClassificationV3::atomic(
            D::Visual2d, S::ExrMultilayer, G::VisualCanvas, tb::HDR | tb::WIDE_GAMUT | tb::MULTILAYER_EXR,
        ),
        "raw" | "cr2" | "cr3" | "nef" | "arw" | "dng" | "orf" | "rw2" | "raf" | "pef" | "iiq"
        | "3fr" | "srw" | "gpr" | "x3f" => {
            ExtClassificationV3::atomic(D::Visual2d, S::CameraRaw, G::VisualCanvas, tb::CAMERA_RAW)
        }
        "psd" | "psb" | "sketch" | "fig" | "xd" | "afdesign" | "afphoto" | "pxd" => {
            ExtClassificationV3::atomic(D::Visual2d, S::DesignSource, G::VisualCanvas, tb::HAS_ALPHA)
        }
        "ai" | "eps" => ExtClassificationV3::atomic(
            D::Visual2d, S::DesignSource, G::VisualCanvas, tb::VECTOR | tb::HAS_ALPHA,
        ),
        "indd" | "afpub" => {
            ExtClassificationV3::atomic(D::Visual2d, S::PrintLayout, G::VisualCanvas, tb::CMYK_PRINT)
        }
        "procreate" | "clip" | "kra" => {
            ExtClassificationV3::atomic(D::Visual2d, S::IllustrationSource, G::VisualCanvas, tb::HAS_ALPHA)
        }
        "aseprite" => ExtClassificationV3::atomic(
            D::Visual2d, S::PixelArt, G::VisualCanvas, tb::PIXEL_ART | tb::HAS_ALPHA,
        ),

        // --- D2: MotionVideo ---
        "gif" | "apng" => ExtClassificationV3::atomic(
            D::MotionVideo, S::AnimatedImage, G::VisualCanvas, tb::ANIMATED | tb::HAS_ALPHA,
        ),
        "mp4" | "mov" | "qt" | "avi" | "mkv" | "webm" | "m4v" | "wmv" | "flv" | "mpg" | "mpeg"
        | "3gp" | "mxf" | "r3d" | "braw" | "m2ts" | "mts" | "ogv" | "ivf" | "crm" | "nev"
        | "insv" => ExtClassificationV3::atomic(
            D::MotionVideo, S::VideoClip, G::VisualCanvas, tb::ANIMATED | tb::HAS_AUDIO,
        ),
        "lottie" | "riv" => ExtClassificationV3::atomic(
            D::MotionVideo, S::InteractiveMotion, G::VisualCanvas,
            tb::ANIMATED | tb::INTERACTIVE_MOTION | tb::SANDBOX_ACTIVE,
        ),
        "svga" | "pag" => ExtClassificationV3::atomic(
            D::MotionVideo, S::InteractiveMotion, G::VisualCanvas, tb::ANIMATED | tb::INTERACTIVE_MOTION,
        ),

        // --- D3: AudioSound ---
        "mp3" | "wav" | "flac" | "aac" | "m4a" | "m4b" | "m4r" | "ogg" | "oga" | "opus"
        | "aiff" | "aif" | "aifc" | "wma" | "caf" | "alac" => ExtClassificationV3::atomic(
            D::AudioSound, S::AudioTrack, G::AudioWaveform,
            tb::AUDIO_WAVEFORM | tb::HAS_AUDIO | tb::TRANSCRIBABLE,
        ),
        "mid" | "midi" => ExtClassificationV3::atomic(
            D::AudioSound, S::MidiSequence, G::AudioWaveform, tb::MIDI_OR_SYNTH,
        ),

        // --- D4: Spatial3d ---
        "hdr" => ExtClassificationV3::atomic(
            D::Spatial3d, S::HdriEnv, G::VisualCanvas, tb::HDR | tb::WIDE_GAMUT | tb::HDRI_360,
        ),
        "glb" | "gltf" | "usdz" | "usd" | "usdc" | "usda" | "obj" | "fbx" | "stl" | "dae"
        | "ply" | "abc" | "3mf" | "scn" | "3ds" => {
            ExtClassificationV3::atomic(D::Spatial3d, S::MeshModel, G::VisualCanvas, tb::SCENE_3D)
        }
        "blend" | "c4d" => ExtClassificationV3::atomic(
            D::Spatial3d, S::DccScene, G::VisualCanvas, tb::SCENE_3D | tb::CAD_DCC_SOURCE,
        ),
        "mtlx" | "sbsar" | "mtl" => {
            ExtClassificationV3::atomic(D::Spatial3d, S::PbrMaterial, G::VisualCanvas, tb::PBR_MATERIAL)
        }
        "splat" | "spz" => ExtClassificationV3::atomic(
            D::Spatial3d, S::GaussianSplat, G::VisualCanvas, tb::SCENE_3D | tb::GAUSSIAN_SPLAT,
        ),
        "vdb" => ExtClassificationV3::atomic(
            D::Spatial3d, S::VolumetricVdb, G::VisualCanvas, tb::SCENE_3D | tb::VOLUMETRIC_VDB,
        ),

        // --- D5: CreativeAi ---
        "cube" | "3dl" | "look" => {
            ExtClassificationV3::atomic(D::CreativeAi, S::Lut3d, G::LutFilter, tb::LUT_3D)
        }
        "abr" | "brush" | "brushset" | "sut" => {
            ExtClassificationV3::atomic(D::CreativeAi, S::BrushPack, G::VisualCanvas, tb::BRUSH_PACK)
        }
        "ase" | "aco" | "clr" | "swatches" | "gpl" => {
            ExtClassificationV3::atomic(D::CreativeAi, S::PaletteSwatch, G::SwatchAtom, tb::PALETTE_SWATCH)
        }
        "glsl" | "wgsl" | "metal" | "hlsl" | "frag" | "vert" | "fsh" | "vsh" | "msl" | "fx" => {
            ExtClassificationV3::atomic(
                D::CreativeAi, S::ShaderCode, G::CodeSnippet,
                tb::SHADER_LIVE | tb::CODE_SNIPPET | tb::READABLE_TEXT,
            )
        }
        "safetensors" | "ckpt" | "gguf" | "onnx" | "pt" | "pth" => ExtClassificationV3::atomic(
            D::CreativeAi, S::AigcModel, G::VisualCanvas, tb::AIGC_MODEL | tb::HAS_AI_META,
        ),

        // --- D6: Typography ---
        "ttf" | "otf" => {
            ExtClassificationV3::atomic(D::Typography, S::FontFile, G::FontSpecimen, tb::FONT_ACTIVATABLE)
        }
        "ttc" | "otc" | "dfont" => ExtClassificationV3::atomic(
            D::Typography, S::FontCollection, G::FontSpecimen, tb::FONT_ACTIVATABLE | tb::FONT_FAMILY,
        ),
        "woff" | "woff2" | "eot" => {
            ExtClassificationV3::atomic(D::Typography, S::FontFile, G::FontSpecimen, 0)
        }

        // --- D7: TextCode ---
        "pdf" | "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "key" | "numbers" | "pages"
        | "rtf" => ExtClassificationV3::atomic(
            D::TextCode, S::DocumentPdf, G::VisualCanvas, tb::READABLE_TEXT,
        ),
        "epub" | "cbz" | "cbr" => ExtClassificationV3::atomic(
            D::TextCode, S::EbookComic, G::VisualCanvas, tb::EBOOK_SPREAD | tb::READABLE_TEXT,
        ),
        "txt" | "md" | "csv" | "tsv" => {
            ExtClassificationV3::atomic(D::TextCode, S::MarkdownNote, G::TypoText, tb::READABLE_TEXT)
        }
        "srt" | "vtt" | "ass" | "ssa" => ExtClassificationV3::atomic(
            D::TextCode, S::MarkdownNote, G::TypoText, tb::TIMED_SUBTITLE | tb::READABLE_TEXT,
        ),
        "prompt" => ExtClassificationV3::atomic(
            D::TextCode, S::PromptTemplate, G::TypoText, tb::PROMPT_TEMPLATE | tb::READABLE_TEXT,
        ),
        "json" | "yaml" | "yml" | "toml" | "css" | "scss" | "js" | "jsx" | "ts" | "tsx"
        | "py" | "swift" | "rs" | "go" | "c" | "h" | "cpp" | "hpp" | "sql" | "xml" => {
            ExtClassificationV3::atomic(
                D::TextCode, S::CodeSnippet, G::CodeSnippet, tb::CODE_SNIPPET | tb::READABLE_TEXT,
            )
        }

        // --- D8: WebArchive ---
        "url" | "webloc" => ExtClassificationV3::new(
            D::WebArchive, AssetRepresentation::Reference, S::WebBookmark, G::VisualCanvas,
            tb::WEB_BOOKMARK | tb::EXTERNAL_REF,
        ),
        "html" | "htm" | "webarchive" | "mhtml" | "mht" => ExtClassificationV3::atomic(
            D::WebArchive, S::WebArchive, G::VisualCanvas, tb::SANDBOX_ACTIVE | tb::READABLE_TEXT,
        ),
        "zip" | "eaglepack" | "trovepack" => ExtClassificationV3::atomic(
            D::WebArchive, S::ArchivePackage, G::ArchiveContainer, tb::ARCHIVE_INSPECTABLE,
        ),
        "7z" | "rar" => {
            ExtClassificationV3::atomic(D::WebArchive, S::ArchivePackage, G::ArchiveContainer, 0)
        }

        _ => ExtClassificationV3::UNKNOWN,
    }
}

/// Classification for Virtual (`asset_payloads`) payload kinds.
pub fn classify_virtual_payload_kind(payload_kind: &str) -> ExtClassificationV3 {
    use trait_bits as tb;
    use AssetDomain as D;
    use AssetSubtype as S;
    use CardGrammar as G;
    match payload_kind.trim().to_ascii_lowercase().as_str() {
        "palette" | "gradient" => {
            ExtClassificationV3::virt(D::CreativeAi, S::PaletteSwatch, G::SwatchAtom, tb::PALETTE_SWATCH)
        }
        "easing_curve" => {
            ExtClassificationV3::virt(D::CreativeAi, S::EasingCurve, G::SwatchAtom, tb::EASING_CURVE)
        }
        "design_tokens" => ExtClassificationV3::virt(
            D::CreativeAi, S::DesignTokens, G::SwatchAtom, tb::DESIGN_TOKENS | tb::READABLE_TEXT,
        ),
        "comfy_workflow" => ExtClassificationV3::virt(
            D::CreativeAi, S::WorkflowGraph, G::CodeSnippet, tb::WORKFLOW_GRAPH | tb::HAS_AI_META,
        ),
        "prompt_template" => ExtClassificationV3::virt(
            D::TextCode, S::PromptTemplate, G::TypoText, tb::PROMPT_TEMPLATE | tb::READABLE_TEXT,
        ),
        "code_snippet" => ExtClassificationV3::virt(
            D::TextCode, S::CodeSnippet, G::CodeSnippet, tb::CODE_SNIPPET | tb::READABLE_TEXT,
        ),
        "web_bookmark" => ExtClassificationV3::virt(
            D::WebArchive, S::WebBookmark, G::VisualCanvas, tb::WEB_BOOKMARK | tb::EXTERNAL_REF,
        ),
        "cloud_ref" => ExtClassificationV3::new(
            D::WebArchive, AssetRepresentation::Reference, S::WebBookmark, G::VisualCanvas, tb::EXTERNAL_REF,
        ),
        "archive_manifest" => ExtClassificationV3::virt(
            D::WebArchive, S::ArchivePackage, G::ArchiveContainer, tb::ARCHIVE_INSPECTABLE,
        ),
        _ => ExtClassificationV3::virt(D::TextCode, S::MarkdownNote, G::TypoText, tb::READABLE_TEXT),
    }
}

/// Static archival format obsolescence risk tier (OAIS / Format Obsolescence Watch).
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FormatObsolescenceRisk {
    /// Open, ISO/IETF/W3C-standardized, widely implemented archival formats (20+ year longevity).
    #[default]
    Low = 0,
    /// Mainstream industry formats with broad decoder support or vendor-specific RAW/container variants.
    Moderate = 1,
    /// Proprietary, vendor-locked, or single-ecosystem creative source formats with 10–20 year risk.
    High = 2,
    /// Discontinued, deprecated, or endangered legacy formats requiring proactive archival migration.
    Legacy = 3,
}

impl FormatObsolescenceRisk {
    #[inline]
    pub const fn as_u8(self) -> u8 {
        self as u8
    }

    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        match v {
            0 => Self::Low,
            1 => Self::Moderate,
            2 => Self::High,
            _ => Self::Legacy,
        }
    }

    #[inline]
    pub const fn key(self) -> &'static str {
        match self {
            Self::Low => "low",
            Self::Moderate => "moderate",
            Self::High => "high",
            Self::Legacy => "legacy",
        }
    }

    #[inline]
    pub const fn label_zh(self) -> &'static str {
        match self {
            Self::Low => "低风险（开放归档）",
            Self::Moderate => "中等风险（主流稳定）",
            Self::High => "高风险（专有受限）",
            Self::Legacy => "遗留高危（急需迁移）",
        }
    }

    #[inline]
    pub const fn label_en(self) -> &'static str {
        match self {
            Self::Low => "Low (Archival Open)",
            Self::Moderate => "Moderate (Mainstream)",
            Self::High => "High (Proprietary)",
            Self::Legacy => "Legacy (Endangered)",
        }
    }

    pub fn from_key(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "0" | "low" | "archival_open" => Some(Self::Low),
            "1" | "moderate" | "mainstream_stable" => Some(Self::Moderate),
            "2" | "high" | "proprietary_at_risk" => Some(Self::High),
            "3" | "legacy" | "legacy_endangered" => Some(Self::Legacy),
            _ => None,
        }
    }
}

/// Static format obsolescence assessment + recommended open archival companion format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FormatObsolescenceInfo {
    pub risk: FormatObsolescenceRisk,
    pub recommended_target: Option<&'static str>,
    pub reason: &'static str,
}

impl FormatObsolescenceInfo {
    #[inline]
    const fn new(
        risk: FormatObsolescenceRisk,
        recommended_target: Option<&'static str>,
        reason: &'static str,
    ) -> Self {
        Self {
            risk,
            recommended_target,
            reason,
        }
    }
}

/// Zero-allocation O(1) static format obsolescence radar covering every known extension in
/// `KNOWN_EXT_TABLE` (and common aliases), returning risk tier + recommended archival target format.
#[inline]
pub fn classify_format_obsolescence(ext_lower: &str) -> FormatObsolescenceInfo {
    use FormatObsolescenceRisk as R;
    let e = ext_lower.trim().trim_start_matches('.');
    if e.is_empty() {
        return FormatObsolescenceInfo::new(R::Moderate, None, "unknown_extension");
    }
    match e.to_ascii_lowercase().as_str() {
        // --- Low: Open / ISO / IETF / W3C / Khronos / ASWF archival standards ---
        "png" | "jpg" | "jpeg" | "tif" | "tiff" | "svg" | "exr" | "dng" | "bmp" | "qoi"
        | "apng" | "jp2" | "j2k" | "dpx" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_archival_image")
        }

        "mp4" | "mkv" | "webm" | "mxf" | "ogv" | "ivf" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_standard_video_container")
        }

        "wav" | "flac" | "aiff" | "aif" | "aifc" | "ogg" | "oga" | "opus" | "mp3" | "mid"
        | "midi" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_archival_audio")
        }

        "glb" | "gltf" | "usd" | "usda" | "usdc" | "usdz" | "obj" | "mtl" | "stl" | "ply"
        | "abc" | "3mf" | "vdb" | "mtlx" | "hdr" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_standard_3d_spatial")
        }

        "ttf" | "otf" | "ttc" | "otc" | "woff" | "woff2" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_standard_typography")
        }

        "pdf" | "epub" | "cbz" | "txt" | "md" | "csv" | "tsv" | "srt" | "vtt" | "json" | "yaml"
        | "yml" | "toml" | "css" | "scss" | "js" | "jsx" | "ts" | "tsx" | "py" | "swift"
        | "rs" | "go" | "c" | "h" | "cpp" | "hpp" | "sql" | "xml" | "html" | "htm"
        | "prompt" | "glsl" | "wgsl" | "hlsl" | "metal" | "frag" | "vert" | "fsh" | "vsh"
        | "msl" | "fx" | "gpl" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_text_or_document_standard")
        }

        "cube" | "zip" | "trovepack" | "safetensors" | "onnx" | "gguf" => {
            FormatObsolescenceInfo::new(R::Low, None, "open_exchange_or_archive_format")
        }

        // --- Moderate: Mainstream formats or vendor-specific RAWs with clear open archival targets ---
        "webp" | "avif" | "jxl" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("png"), "modern_compressed_image")
        }
        "heic" | "heif" | "heics" | "hif" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("png/tiff"), "patent_encumbered_heif")
        }
        "gif" => FormatObsolescenceInfo::new(R::Moderate, Some("apng/mp4"), "legacy_palette_animation"),
        "ico" | "icns" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("png"), "platform_icon_container")
        }
        "tga" => FormatObsolescenceInfo::new(R::Moderate, Some("png/tiff"), "unstandardized_tga"),

        // Vendor Camera RAW -> Adobe/ISO DNG archival target
        "raw" | "cr2" | "cr3" | "nef" | "arw" | "orf" | "rw2" | "raf" | "pef" | "iiq"
        | "3fr" | "srw" | "gpr" | "x3f" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("dng"), "vendor_camera_raw")
        }

        "mov" | "qt" | "m4v" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("mp4/mkv"), "quicktime_container")
        }
        "mpg" | "mpeg" | "m2ts" | "mts" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("mp4/mkv"), "older_mpeg_stream")
        }
        "lottie" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("mp4/svg"), "runtime_vector_animation")
        }

        "aac" | "m4a" | "m4b" | "m4r" | "alac" | "caf" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("flac/wav"), "ecosystem_audio_container")
        }

        "dae" => FormatObsolescenceInfo::new(R::Moderate, Some("glb/gltf"), "aging_collada_schema"),
        "blend" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("glb/usd"), "version_sensitive_dcc_scene")
        }
        "splat" | "spz" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("ply"), "evolving_gaussian_splat_format")
        }

        "3dl" | "look" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("cube"), "vendor_lut_variant")
        }

        "docx" | "xlsx" | "pptx" | "rtf" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("pdf"), "office_editable_document")
        }
        "ass" | "ssa" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("vtt/srt"), "styled_subtitle_script")
        }
        "7z" => FormatObsolescenceInfo::new(R::Moderate, Some("zip"), "solid_compressed_archive"),
        "url" | "webloc" | "mhtml" | "mht" => {
            FormatObsolescenceInfo::new(R::Moderate, Some("html/pdf"), "external_or_composite_web_ref")
        }

        // --- High: Proprietary / vendor-locked creative sources ---
        "psd" | "psb" => {
            FormatObsolescenceInfo::new(R::High, Some("tiff/png"), "proprietary_photoshop_source")
        }
        "ai" => FormatObsolescenceInfo::new(R::High, Some("svg/pdf"), "proprietary_illustrator_source"),
        "sketch" | "fig" | "afdesign" | "afphoto" | "pxd" => {
            FormatObsolescenceInfo::new(R::High, Some("svg/png/pdf"), "proprietary_design_source")
        }
        "indd" | "afpub" => {
            FormatObsolescenceInfo::new(R::High, Some("pdf"), "proprietary_print_layout")
        }
        "procreate" | "clip" | "kra" | "aseprite" => {
            FormatObsolescenceInfo::new(R::High, Some("png/tiff"), "proprietary_illustration_source")
        }

        "r3d" | "braw" | "crm" | "nev" | "insv" => {
            FormatObsolescenceInfo::new(R::High, Some("mkv/exr"), "proprietary_cinema_raw")
        }
        "riv" | "svga" | "pag" => {
            FormatObsolescenceInfo::new(R::High, Some("mp4/webm"), "proprietary_runtime_motion")
        }

        "fbx" | "c4d" | "scn" | "3ds" => {
            FormatObsolescenceInfo::new(R::High, Some("glb/usd"), "proprietary_3d_format")
        }
        "sbsar" => {
            FormatObsolescenceInfo::new(R::High, Some("mtlx/png"), "proprietary_procedural_material")
        }

        "abr" | "brush" | "brushset" | "sut" => {
            FormatObsolescenceInfo::new(R::High, Some("png"), "proprietary_brush_pack")
        }
        "ase" | "aco" | "clr" | "swatches" => {
            FormatObsolescenceInfo::new(R::High, Some("json"), "proprietary_color_swatch")
        }
        "ckpt" | "pt" | "pth" => {
            FormatObsolescenceInfo::new(R::High, Some("safetensors"), "legacy_pickle_model_weights")
        }

        "key" | "numbers" | "pages" => {
            FormatObsolescenceInfo::new(R::High, Some("pdf"), "apple_iwork_proprietary_doc")
        }
        "rar" | "cbr" => {
            FormatObsolescenceInfo::new(R::High, Some("zip/cbz"), "proprietary_rar_archive")
        }
        "webarchive" => {
            FormatObsolescenceInfo::new(R::High, Some("html/pdf"), "apple_proprietary_webarchive")
        }
        "eaglepack" => {
            FormatObsolescenceInfo::new(R::High, Some("trovepack"), "vendor_specific_pack")
        }

        // --- Legacy: Discontinued / deprecated / endangered formats ---
        "flv" | "wmv" | "avi" | "3gp" => {
            FormatObsolescenceInfo::new(R::Legacy, Some("mp4/mkv"), "deprecated_legacy_video")
        }
        "wma" => FormatObsolescenceInfo::new(R::Legacy, Some("flac/wav"), "deprecated_legacy_audio"),
        "xd" => {
            FormatObsolescenceInfo::new(R::Legacy, Some("svg/pdf/png"), "discontinued_adobe_xd")
        }
        "eps" => {
            FormatObsolescenceInfo::new(R::Legacy, Some("svg/pdf"), "deprecated_postscript_eps")
        }
        "eot" => FormatObsolescenceInfo::new(R::Legacy, Some("woff2/ttf"), "deprecated_ie_font"),
        "dfont" => {
            FormatObsolescenceInfo::new(R::Legacy, Some("ttf/otf"), "deprecated_classic_mac_font")
        }
        "doc" | "xls" | "ppt" => {
            FormatObsolescenceInfo::new(R::Legacy, Some("pdf"), "legacy_binary_ole_office")
        }

        _ => FormatObsolescenceInfo::new(R::Moderate, None, "unclassified_format"),
    }
}

/// Convenience helper returning just the `FormatObsolescenceRisk` tier for an extension.
#[inline]
pub fn format_obsolescence_risk(ext_lower: &str) -> FormatObsolescenceRisk {
    classify_format_obsolescence(ext_lower).risk
}

/// Decoder routing is distinct from the user-facing domain. Animated images
/// belong to MotionVideo but must never enter a video container decoder.
fn preview_group(c: &ExtClassificationV3) -> &'static str {
    use AssetDomain as D;
    use AssetSubtype as S;
    match (c.domain, c.subtype) {
        (_, S::CameraRaw) => "raw",
        (_, S::DesignSource | S::PrintLayout | S::IllustrationSource) => "design",
        (_, S::AnimatedImage) | (D::Visual2d, _) => "image",
        (_, S::InteractiveMotion) => "interactive",
        (D::MotionVideo, _) => "video",
        (D::AudioSound, _) => "audio",
        (D::Spatial3d, _) => "3d",
        (D::CreativeAi, _) => "creative",
        (D::Typography, _) => "font",
        (D::TextCode, S::CodeSnippet) => "code",
        (D::TextCode, _) => "doc",
        (D::WebArchive, _) => "web",
        (D::Unknown, _) => "unknown",
    }
}

/// Complete JSON manifest of taxonomy enums, traits, and `KNOWN_EXT_TABLE` for Swift startup hydration
/// (`summary_json["extTable"]` / `workflow_get_json("taxonomy")`) so Swift never drifts from Rust.
pub fn taxonomy_manifest_json() -> Value {
    let domains: Vec<Value> = ASSET_DOMAIN_ORDER
        .iter()
        .map(|&d| {
            json!({
                "code": d as u8,
                "key": d.key(),
                "labelZh": d.label_zh(),
                "labelEn": d.label_en(),
            })
        })
        .collect();
    let representations: Vec<Value> = [
        AssetRepresentation::Atomic,
        AssetRepresentation::Compound,
        AssetRepresentation::Virtual,
        AssetRepresentation::Reference,
    ]
    .iter()
    .map(|&r| json!({ "code": r as u8, "key": r.key(), "labelZh": r.label_zh() }))
    .collect();
    let grammars: Vec<Value> = (0u8..=7u8)
        .map(|c| {
            let g = CardGrammar::from_u8(c);
            json!({ "code": c, "key": g.key() })
        })
        .collect();
    let compound_kinds: Vec<Value> = (0u8..=15u8)
        .map(|c| {
            let k = CompoundKind::from_u8(c);
            json!({ "code": c, "key": k.key() })
        })
        .collect();
    let subtypes: Vec<Value> = (0u8..=48u8)
        .map(|c| {
            let s = AssetSubtype::from_u8(c);
            json!({ "code": c, "key": s.key() })
        })
        .collect();
    let traits: Vec<Value> = TRAIT_NAMES
        .iter()
        .map(|&(bit, key)| json!({ "bit": bit, "key": key }))
        .collect();
    let traits_ext: Vec<Value> = TRAIT_EXT_NAMES
        .iter()
        .map(|&(bit, key)| json!({ "bit": bit, "key": key }))
        .collect();
    let ext_entries: Vec<Value> = crate::KNOWN_EXT_TABLE
        .iter()
        .enumerate()
        .skip(1)
        .map(|(code, &ext)| {
            let c = classify_ext_v3(ext);
            let obs = classify_format_obsolescence(ext);
            json!({
                "code": code,
                "ext": ext,
                "domain": c.domain as u8,
                "representation": c.representation as u8,
                "subtype": c.subtype as u8,
                "cardGrammar": c.card_grammar as u8,
                "previewGroup": preview_group(&c),
                "defaultTraitsLo": (c.default_traits & 0xFFFF_FFFF) as u32,
                "defaultTraitsHi": (c.default_traits >> 32) as u32,
                "legacyFormat": crate::format_key_lower(ext),
                "legacyMediaKind": crate::media_kind_code_lower(ext),
                "obsolescenceRisk": obs.risk.key(),
                "recommendedArchivalFormat": obs.recommended_target,
            })
        })
        .collect();
    json!({
        "taxonomyVersion": TAXONOMY_VERSION,
        "domains": domains,
        "representations": representations,
        "cardGrammars": grammars,
        "compoundKinds": compound_kinds,
        "subtypes": subtypes,
        "traits": traits,
        "traitsExt": traits_ext,
        "extTable": crate::KNOWN_EXT_TABLE,
        "extClassifications": ext_entries,
        "rejectedExecutableExts": REJECTED_EXECUTABLE_EXTS,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pack_unpack_roundtrip_matches_wire_contract() {
        for d in 0u8..=8u8 {
            for r in 0u8..=3u8 {
                let packed = pack_domain_repr(
                    AssetDomain::from_u8(d),
                    AssetRepresentation::from_u8(r),
                );
                assert_eq!(packed & 0x0F, d);
                assert_eq!((packed >> 4) & 0x03, r);
                let (ud, ur) = unpack_domain_repr(packed);
                assert_eq!(ud as u8, d);
                assert_eq!(ur as u8, r);
            }
        }
        for g in 0u8..=7u8 {
            for c in 0u8..=15u8 {
                let packed = pack_grammar_compound(
                    CardGrammar::from_u8(g),
                    CompoundKind::from_u8(c),
                );
                assert_eq!(packed & 0x0F, g);
                assert_eq!((packed >> 4) & 0x0F, c);
                let (ug, uc) = unpack_grammar_compound(packed);
                assert_eq!(ug as u8, g);
                assert_eq!(uc as u8, c);
            }
        }
    }

    #[test]
    fn traits_table_covers_all_64_bits_and_legacy_parity() {
        assert_eq!(TRAIT_NAMES.len(), 64);
        for (idx, &(bit, key)) in TRAIT_NAMES.iter().enumerate() {
            assert_eq!(bit as usize, idx);
            assert_eq!(trait_bit_from_name(key), Some(1u64 << bit));
        }
        assert_eq!(trait_bits::ANIMATED, 1 << 0);
        assert_eq!(trait_bits::HDR, 1 << 1);
        assert_eq!(trait_bits::WIDE_GAMUT, 1 << 2);
        assert_eq!(trait_bits::CAMERA_RAW, 1 << 3);
        assert_eq!(trait_bits::HAS_ALPHA, 1 << 4);
        assert_eq!(trait_bits::HAS_GPS, 1 << 5);
        assert_eq!(trait_bits::HAS_AI_META, 1 << 6);
        assert_eq!(trait_bits::IS_COMPOUND, 1 << 30);
        assert_eq!(trait_bits::IS_VIRTUAL, 1 << 31);
        assert_eq!(trait_bits::COMPOUND_LOCKED, 1 << 62);
        assert_eq!(trait_bits::EXTERNAL_REF, 1 << 63);
    }

    #[test]
    fn executable_blacklist_and_d1_d8_classification() {
        for bad in ["app", "pkg", "dmg", "exe", "dll", "dylib", "kext", "vst3", "component", "msi"] {
            assert!(is_rejected_executable_ext(bad), "must reject {bad}");
            assert_eq!(classify_ext_v3(bad).domain, AssetDomain::Unknown);
        }
        assert_eq!(classify_ext_v3("png").domain, AssetDomain::Visual2d);
        assert_eq!(classify_ext_v3("cr3").subtype, AssetSubtype::CameraRaw);
        assert_eq!(classify_ext_v3("svg").default_traits & trait_bits::SANDBOX_ACTIVE, trait_bits::SANDBOX_ACTIVE);
        assert_eq!(classify_ext_v3("mp4").domain, AssetDomain::MotionVideo);
        assert_eq!(classify_ext_v3("lottie").domain, AssetDomain::MotionVideo);
        assert_eq!(classify_ext_v3("wav").card_grammar, CardGrammar::AudioWaveform);
        assert_eq!(classify_ext_v3("hdr").domain, AssetDomain::Spatial3d);
        assert_eq!(classify_ext_v3("glb").domain, AssetDomain::Spatial3d);
        assert_eq!(classify_ext_v3("cube").card_grammar, CardGrammar::LutFilter);
        assert_eq!(classify_ext_v3("ase").card_grammar, CardGrammar::SwatchAtom);
        assert_eq!(classify_ext_v3("otf").card_grammar, CardGrammar::FontSpecimen);
        assert_eq!(classify_ext_v3("md").card_grammar, CardGrammar::TypoText);
        assert_eq!(classify_ext_v3("swift").card_grammar, CardGrammar::CodeSnippet);
        assert_eq!(classify_ext_v3("zip").card_grammar, CardGrammar::ArchiveContainer);
    }

    #[test]
    fn wave1_taxonomy_honesty_and_swift_aligned_extensions() {
        // Honest traits: svga/pag do NOT claim SANDBOX_ACTIVE; 7z/rar do NOT claim ARCHIVE_INSPECTABLE
        for ext in ["svga", "pag"] {
            assert_eq!(
                classify_ext_v3(ext).default_traits & trait_bits::SANDBOX_ACTIVE,
                0,
                "{ext} must not falsely advertise SANDBOX_ACTIVE"
            );
        }
        for ext in ["lottie", "riv"] {
            assert_ne!(
                classify_ext_v3(ext).default_traits & trait_bits::SANDBOX_ACTIVE,
                0,
                "{ext} must keep SANDBOX_ACTIVE"
            );
        }
        for ext in ["7z", "rar"] {
            assert_eq!(
                classify_ext_v3(ext).default_traits & trait_bits::ARCHIVE_INSPECTABLE,
                0,
                "{ext} must not falsely advertise ARCHIVE_INSPECTABLE"
            );
        }
        for ext in ["zip", "eaglepack", "trovepack"] {
            let c = classify_ext_v3(ext);
            assert_eq!(c.domain, AssetDomain::WebArchive);
            assert_ne!(c.default_traits & trait_bits::ARCHIVE_INSPECTABLE, 0);
            assert!(crate::ext_code_lower(ext) > 0);
        }
        assert_eq!(classify_ext_v3("scn").domain, AssetDomain::Spatial3d);
        assert_eq!(classify_ext_v3("scn").subtype, AssetSubtype::MeshModel);
        assert_eq!(classify_ext_v3("frag").domain, AssetDomain::CreativeAi);
        assert_eq!(classify_ext_v3("frag").subtype, AssetSubtype::ShaderCode);
        assert_eq!(classify_ext_v3("prompt").subtype, AssetSubtype::PromptTemplate);
        for code_ext in ["scss", "jsx", "tsx", "rs", "go", "c", "h", "cpp", "hpp", "sql", "xml"] {
            let c = classify_ext_v3(code_ext);
            assert_eq!(c.subtype, AssetSubtype::CodeSnippet, "expected CodeSnippet for {code_ext}");
            assert!(crate::ext_code_lower(code_ext) >= 168, "{code_ext} must be appended at >=168");
        }
    }

    #[test]
    fn asset_traits_ext_bitmask_roundtrip_and_names() {
        assert_eq!(std::mem::size_of::<AssetTraitsExt>(), 8);
        assert!(AssetTraitsExt::EMPTY.is_empty());

        let mut ext = AssetTraitsExt::EMPTY
            .with(trait_ext_bits::C2PA_HARD_BINDING_OK)
            .with(trait_ext_bits::HAS_AUDIO_MIR);
        assert!(!ext.is_empty());
        assert!(ext.contains(trait_ext_bits::C2PA_HARD_BINDING_OK));
        assert!(ext.contains(trait_ext_bits::HAS_AUDIO_MIR));
        assert!(!ext.contains(trait_ext_bits::C2PA_TAMPERED));

        ext.insert(trait_ext_bits::HAS_EXTERNAL_REFS);
        assert_eq!(
            ext.to_names(),
            vec!["c2pa_hard_binding_ok", "has_audio_mir", "has_external_refs"]
        );
        ext.remove(trait_ext_bits::HAS_AUDIO_MIR);
        assert!(!ext.contains(trait_ext_bits::HAS_AUDIO_MIR));

        for &(bit, key) in TRAIT_EXT_NAMES {
            assert_eq!(trait_ext_bit_from_name(key), Some(1u64 << bit));
            assert_eq!(AssetTraitsExt::from_name(key), Some(AssetTraitsExt::new(1u64 << bit)));
        }
        assert_eq!(
            AssetTraitsExt::from_name("saliency"),
            Some(AssetTraitsExt::new(trait_ext_bits::HAS_SALIENCY_FOCAL))
        );
        let combined = AssetTraitsExt::new(trait_ext_bits::HAS_VISUAL_TRAIL)
            | trait_ext_bits::HAS_MOODBOARD_EDGES;
        assert!(combined.contains(trait_ext_bits::HAS_VISUAL_TRAIL | trait_ext_bits::HAS_MOODBOARD_EDGES));
        let manifest = taxonomy_manifest_json();
        assert_eq!(
            manifest["traitsExt"].as_array().map(|a| a.len()),
            Some(TRAIT_EXT_NAMES.len())
        );
    }

    #[test]
    fn format_obsolescence_table_covers_all_known_extensions() {
        for &ext in crate::KNOWN_EXT_TABLE.iter().skip(1) {
            let info = classify_format_obsolescence(ext);
            assert_ne!(
                info.reason, "unclassified_format",
                "KNOWN_EXT_TABLE extension `.{ext}` must have an explicit obsolescence rating"
            );
            assert_eq!(
                FormatObsolescenceRisk::from_key(info.risk.key()),
                Some(info.risk)
            );
            assert_eq!(FormatObsolescenceRisk::from_u8(info.risk.as_u8()), info.risk);
            if matches!(
                info.risk,
                FormatObsolescenceRisk::High | FormatObsolescenceRisk::Legacy
            ) {
                assert!(
                    info.recommended_target.is_some(),
                    "High/Legacy format `.{ext}` must provide a recommended archival target"
                );
            }
        }
        assert_eq!(format_obsolescence_risk("png"), FormatObsolescenceRisk::Low);
        assert_eq!(format_obsolescence_risk(".PNG"), FormatObsolescenceRisk::Low);
        assert_eq!(format_obsolescence_risk("dng"), FormatObsolescenceRisk::Low);
        assert_eq!(format_obsolescence_risk("cr3"), FormatObsolescenceRisk::Moderate);
        assert_eq!(classify_format_obsolescence("cr3").recommended_target, Some("dng"));
        assert_eq!(format_obsolescence_risk("psd"), FormatObsolescenceRisk::High);
        assert_eq!(classify_format_obsolescence("psd").recommended_target, Some("tiff/png"));
        assert_eq!(format_obsolescence_risk("flv"), FormatObsolescenceRisk::Legacy);
        assert_eq!(format_obsolescence_risk("xd"), FormatObsolescenceRisk::Legacy);
        assert_eq!(format_obsolescence_risk("eot"), FormatObsolescenceRisk::Legacy);
        assert_eq!(format_obsolescence_risk("wma"), FormatObsolescenceRisk::Legacy);
        assert_eq!(format_obsolescence_risk("unknown_future_ext"), FormatObsolescenceRisk::Moderate);
    }
}
