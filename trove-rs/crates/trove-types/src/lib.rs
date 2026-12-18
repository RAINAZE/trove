//! Single source of truth for extension classes, orthogonal 3D asset taxonomy, shapes,
//! colors (RGB/HSL/CIE Lab/OKLab), labels, and local calendar date helpers.

pub mod taxonomy;
pub use taxonomy::{
    classify_ext_v3, classify_virtual_payload_kind, is_rejected_executable_ext, pack_domain_repr,
    pack_grammar_compound, taxonomy_manifest_json, trait_bit_from_name, trait_bits,
    trait_ext_bit_from_name, trait_ext_bits, traits_ext_to_names, traits_to_names,
    unpack_domain_repr, unpack_grammar_compound, AssetDomain, AssetRepresentation, AssetSubtype,
    AssetTraitsExt, CardGrammar, CompoundKind, ExtClassificationV3, ASSET_DOMAIN_COUNT,
    ASSET_DOMAIN_ORDER, ASSET_REPRESENTATION_COUNT, REJECTED_EXECUTABLE_EXTS, TAXONOMY_VERSION,
    TRAIT_EXT_NAMES, TRAIT_NAMES,
};

use chrono::{Local, NaiveDate, TimeZone};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::LazyLock;

pub const DAY_MS: i64 = 86_400_000;

pub const FORMAT_GROUPS: &[(&str, &str, &str)] = &[
    (
        "image",
        "图片",
        "jpg jpeg png gif webp bmp tif tiff svg avif heic heif heics hif ico jxl apng exr hdr jp2 j2k dpx",
    ),
    (
        "raw",
        "原始",
        "raw cr2 cr3 nef arw dng orf rw2 raf pef iiq 3fr srw gpr x3f",
    ),
    (
        "design",
        "设计",
        "psd psb ai eps sketch fig xd indd afdesign afphoto afpub procreate clip",
    ),
    (
        "video",
        "视频",
        "mp4 mov qt avi mkv webm m4v wmv flv mpg mpeg 3gp mxf r3d braw m2ts mts ogv ivf crm nev insv",
    ),
    (
        "audio",
        "音频",
        "mp3 wav flac aac m4a m4b m4r ogg oga opus aiff aifc wma",
    ),
    (
        "doc",
        "文档",
        "pdf doc docx xls xlsx ppt pptx txt md csv tsv key numbers pages",
    ),
    ("font", "字体", "ttf otf ttc woff woff2 eot"),
    (
        "3d",
        "3D",
        "glb gltf usdz usd obj fbx stl blend dae c4d 3ds",
    ),
];

pub const FORMAT_ORDER: &[(&str, &str)] = &[
    ("image", "图片"),
    ("raw", "原始"),
    ("design", "设计"),
    ("video", "视频"),
    ("audio", "音频"),
    ("doc", "文档"),
    ("font", "字体"),
    ("3d", "3D"),
    ("other", "其他"),
];

pub const FORMAT_ORDER_LEN: usize = FORMAT_ORDER.len();

/// Additional creative / 3D / photography extensions unified into `trove-types` SSoT.
pub const EXTRA_CREATIVE_EXTS: &[&str] = &[
    "exr",
    "hdr",
    "psb",
    "eps",
    "blend",
    "obj",
    "fbx",
    "glb",
    "gltf",
    "stl",
    "usdz",
    "usd",
    "dae",
    "c4d",
    "afdesign",
    "afphoto",
    "afpub",
    "procreate",
    "clip",
    "jxl",
    "apng",
    "mxf",
    "r3d",
    "braw",
    "ttc",
    "iiq",
    "3fr",
    "srw",
    "gpr",
    "x3f",
];

pub const SHAPE_RATIO: f64 = 2.5;
pub const SHAPE_VALUES: &[&str] = &[
    "panoramic-landscape",
    "landscape",
    "square",
    "portrait",
    "panoramic-portrait",
];
pub const SHAPE_BUCKETS: &[&str] = &[
    "panoramic-landscape",
    "landscape",
    "square",
    "portrait",
    "panoramic-portrait",
    "unknown",
];

pub const COLOR_BUCKETS: &[&str] = &[
    "black", "white", "gray", "red", "orange", "yellow", "green", "cyan", "blue", "purple",
    "magenta", "none",
];

pub const GRAY_SPAN: i32 = 24;
pub const DARK_MAX: i32 = 60;
pub const LIGHT_MIN: i32 = 200;

pub const HUE_BUCKETS: &[(&str, f64)] = &[
    ("red", 15.0),
    ("orange", 45.0),
    ("yellow", 70.0),
    ("green", 165.0),
    ("cyan", 195.0),
    ("blue", 260.0),
    ("purple", 300.0),
    ("magenta", 360.0),
];

pub const COLOR_SIMILAR: f64 = 20.0;
pub const COLOR_ACCURACY: f64 = 10.0;
pub const COLOR_MAIN_RATIO: f64 = 33.0;
pub const COLOR_CHANNEL_GUARD: i32 = 96;

/// `(format_key, format_order_idx, ffi_media_kind_code)` for a known extension.
#[derive(Debug, Clone, Copy)]
struct ExtInfo {
    key: &'static str,
    order_idx: usize,
    media_kind: u8,
}

const IMAGE_EXT_INFO: ExtInfo = ExtInfo { key: "image", order_idx: 0, media_kind: 0 };
const RAW_EXT_INFO: ExtInfo = ExtInfo { key: "raw", order_idx: 1, media_kind: 6 };
const DESIGN_EXT_INFO: ExtInfo = ExtInfo { key: "design", order_idx: 2, media_kind: 5 };
const VIDEO_EXT_INFO: ExtInfo = ExtInfo { key: "video", order_idx: 3, media_kind: 1 };
const AUDIO_EXT_INFO: ExtInfo = ExtInfo { key: "audio", order_idx: 4, media_kind: 2 };
const DOC_EXT_INFO: ExtInfo = ExtInfo { key: "doc", order_idx: 5, media_kind: 3 };
const FONT_EXT_INFO: ExtInfo = ExtInfo { key: "font", order_idx: 6, media_kind: 4 };
const MODEL3D_EXT_INFO: ExtInfo = ExtInfo { key: "3d", order_idx: 7, media_kind: 8 };
const OTHER_EXT_INFO: ExtInfo = ExtInfo { key: "other", order_idx: 8, media_kind: 7 };

pub const MEDIA_KIND_VIDEO: u8 = VIDEO_EXT_INFO.media_kind;
pub const MEDIA_KIND_AUDIO: u8 = AUDIO_EXT_INFO.media_kind;
pub const MEDIA_KIND_MODEL3D: u8 = MODEL3D_EXT_INFO.media_kind;

#[inline]
fn classify_ext_normalized(ext_lower: &str) -> ExtInfo {
    match ext_lower {
        "jpg" | "jpeg" | "png" | "gif" | "webp" | "bmp" | "tif" | "tiff" | "svg" | "avif"
        | "heic" | "heif" | "heics" | "hif" | "ico" | "jxl" | "apng" | "exr" | "hdr" | "jp2"
        | "j2k" | "dpx" => IMAGE_EXT_INFO,
        "raw" | "cr2" | "cr3" | "nef" | "arw" | "dng" | "orf" | "rw2" | "raf" | "pef" | "iiq"
        | "3fr" | "srw" | "gpr" | "x3f" => RAW_EXT_INFO,
        "psd" | "psb" | "ai" | "eps" | "sketch" | "fig" | "xd" | "indd" | "afdesign"
        | "afphoto" | "afpub" | "procreate" | "clip" => DESIGN_EXT_INFO,
        "mp4" | "mov" | "qt" | "avi" | "mkv" | "webm" | "m4v" | "wmv" | "flv" | "mpg" | "mpeg"
        | "3gp" | "mxf" | "r3d" | "braw" | "m2ts" | "mts" | "ogv" | "ivf" | "crm" | "nev"
        | "insv" => VIDEO_EXT_INFO,
        "mp3" | "wav" | "flac" | "aac" | "m4a" | "m4b" | "m4r" | "ogg" | "oga" | "opus"
        | "aiff" | "aifc" | "wma" => AUDIO_EXT_INFO,
        "pdf" | "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "txt" | "md" | "csv" | "tsv"
        | "key" | "numbers" | "pages" => DOC_EXT_INFO,
        "ttf" | "otf" | "ttc" | "woff" | "woff2" | "eot" => FONT_EXT_INFO,
        "glb" | "gltf" | "usdz" | "usd" | "obj" | "fbx" | "stl" | "blend" | "dae" | "c4d"
        | "3ds" => MODEL3D_EXT_INFO,
        _ => OTHER_EXT_INFO,
    }
}

/// Stable compact extension table (`1..=N`; `0` = unknown/other) for C-ABI `ext_code` & memory compression.
/// Indices `0..=97` are permanently frozen for ABI backwards compatibility; v0.9+ extensions append from `98`.
pub const KNOWN_EXT_TABLE: &[&str] = &[
    "", // 0 = unknown
    // image (1..=17) — FROZEN
    "jpg", "jpeg", "png", "gif", "webp", "bmp", "tif", "tiff", "svg", "avif", "heic", "heif",
    "ico", "jxl", "apng", "exr", "hdr",
    // raw (18..=32) — FROZEN
    "raw", "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "raf", "pef", "iiq", "3fr", "srw",
    "gpr", "x3f",
    // design (33..=45) — FROZEN
    "psd", "psb", "ai", "eps", "sketch", "fig", "xd", "indd", "afdesign", "afphoto", "afpub",
    "procreate", "clip",
    // video (46..=59) — FROZEN
    "mp4", "mov", "avi", "mkv", "webm", "m4v", "wmv", "flv", "mpg", "mpeg", "3gp", "mxf", "r3d",
    "braw",
    // audio (60..=68) — FROZEN
    "mp3", "wav", "flac", "aac", "m4a", "ogg", "opus", "aiff", "wma",
    // doc (69..=81) — FROZEN
    "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "csv", "key", "numbers",
    "pages",
    // font (82..=87) — FROZEN
    "ttf", "otf", "ttc", "woff", "woff2", "eot",
    // 3d (88..=97) — FROZEN
    "glb", "gltf", "usdz", "usd", "obj", "fbx", "stl", "blend", "dae", "c4d",
    // === v0.9.0 D1..D8 appended extensions (98+) ===
    // D1 visual_2d extra (98..=103)
    "aseprite", "kra", "pxd", "tga", "qoi", "icns",
    // D2 motion_video extra (104..=107)
    "lottie", "riv", "svga", "pag",
    // D3 audio_sound extra (108..=112)
    "caf", "aif", "alac", "mid", "midi",
    // D4 spatial_3d extra (113..=121)
    "usdc", "usda", "ply", "abc", "3mf", "vdb", "splat", "mtlx", "sbsar",
    // D5 creative_ai extra (122..=140)
    "cube", "3dl", "look", "abr", "brush", "brushset", "sut", "ase", "aco", "clr", "swatches",
    "glsl", "wgsl", "metal", "hlsl", "safetensors", "ckpt", "gguf", "onnx",
    // D6 typography extra (141..=142)
    "otc", "dfont",
    // D7 text_code extra (143..=158)
    "epub", "cbz", "cbr", "rtf", "srt", "vtt", "ass", "json", "yaml", "yml", "toml", "css", "js",
    "ts", "py", "swift",
    // D8 web_archive extra (159..=167)
    "html", "htm", "webarchive", "mhtml", "url", "webloc", "zip", "7z", "rar",
    // === v0.9.1 Swift-aligned extra extensions (168..=183) ===
    "scss", "jsx", "tsx", "rs", "go", "c", "h", "cpp", "hpp", "sql", "xml", "prompt", "frag",
    "scn", "eaglepack", "trovepack",
    // === v1.0.1 Modern media, cinema, audio, 3D & shader extensions (184..=214) ===
    "heics", "hif", "jp2", "j2k", "dpx",
    "m2ts", "mts", "ogv", "qt", "ivf", "crm", "nev", "insv",
    "m4b", "m4r", "aifc", "oga",
    "3ds", "mtl", "spz",
    "gpl", "vert", "fsh", "vsh", "msl", "fx", "pt", "pth",
    "ssa", "tsv", "mht",
];

/// Number of frozen v0.8.0 slots in `KNOWN_EXT_TABLE` (`0..=97`).
pub const KNOWN_EXT_FROZEN_LEN: usize = 98;

static EXT_TO_CODE_MAP: LazyLock<HashMap<&'static str, u16>> = LazyLock::new(|| {
    let mut m = HashMap::with_capacity(KNOWN_EXT_TABLE.len());
    for (idx, &ext) in KNOWN_EXT_TABLE.iter().enumerate().skip(1) {
        m.insert(ext, idx as u16);
    }
    m
});

/// Map a normalized lowercase extension to a stable compact `u16` code (`0` = unknown).
#[inline]
pub fn ext_code_lower(ext_lower: &str) -> u16 {
    let trimmed = ext_lower.trim().trim_start_matches('.');
    // Fast-path frozen high-frequency slots (indices 1..=97) to avoid SipHash lookups in 500k layout loops.
    match trimmed.as_bytes() {
        b"" => 0,
        b"jpg" => 1,
        b"jpeg" => 2,
        b"png" => 3,
        b"gif" => 4,
        b"webp" => 5,
        b"bmp" => 6,
        b"tif" => 7,
        b"tiff" => 8,
        b"svg" => 9,
        b"avif" => 10,
        b"heic" => 11,
        b"heif" => 12,
        b"psd" => 33,
        b"mp4" => 46,
        b"mov" => 47,
        b"mkv" => 49,
        b"webm" => 50,
        b"mp3" => 60,
        b"wav" => 61,
        b"pdf" => 69,
        b"ttf" => 82,
        b"otf" => 83,
        b"glb" => 88,
        _ => EXT_TO_CODE_MAP.get(trimmed).copied().unwrap_or(0),
    }
}

/// Resolve a compact `u16` extension code back to its canonical lowercase extension string.
#[inline]
pub fn ext_str_from_code(code: u16) -> Option<&'static str> {
    if code == 0 {
        return None;
    }
    KNOWN_EXT_TABLE.get(code as usize).copied()
}

/// Returns `true` if `ext` is a supported creative / D1..D8 asset format under the unified
/// `trove-types` SSoT (used by Watch Folder, In-Place scan, and Batch Import).
/// Explicitly hard-rejects executables, installers, and native binary plugins.
#[inline]
pub fn is_supported_creative_ext(ext: &str) -> bool {
    let trimmed = ext.trim().trim_start_matches('.');
    if trimmed.is_empty() {
        return false;
    }
    if !trimmed.bytes().any(|b| b.is_ascii_uppercase()) {
        if is_rejected_executable_ext(trimmed) {
            return false;
        }
        return classify_ext_normalized(trimmed).key != "other"
            || classify_ext_v3(trimmed).domain != AssetDomain::Unknown;
    }
    let low = trimmed.to_ascii_lowercase();
    if is_rejected_executable_ext(low.as_str()) {
        return false;
    }
    classify_ext_normalized(low.as_str()).key != "other"
        || classify_ext_v3(low.as_str()).domain != AssetDomain::Unknown
}

static TYPE_SETS_MAP: LazyLock<HashMap<&'static str, HashSet<&'static str>>> =
    LazyLock::new(|| {
        let mut m: HashMap<&'static str, HashSet<&'static str>> = HashMap::new();
        let projections = [
            ("video", "video"),
            ("audio", "audio"),
            ("font", "font"),
            ("image", "image"),
            ("office", "doc"),
            ("raw", "raw"),
            ("design", "design"),
            ("3d", "3d"),
        ];
        for (name, cls) in projections {
            let mut set = HashSet::new();
            for &(gcls, _, exts) in FORMAT_GROUPS {
                if gcls == cls {
                    for e in exts.split_whitespace() {
                        set.insert(e);
                    }
                }
            }
            m.insert(name, set);
        }
        let jpg_set: HashSet<&'static str> = ["jpg", "jpeg"].into_iter().collect();
        m.insert("jpeg", jpg_set.clone());
        m.insert("jpg", jpg_set);
        let tif_set: HashSet<&'static str> = ["tif", "tiff"].into_iter().collect();
        m.insert("tif", tif_set);
        m
    });

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PaletteEntry {
    pub color: Option<[u8; 3]>,
    pub ratio: Option<f64>,
}

/// Normalize extension: trimmed, lowercase, leading dots removed.
pub fn norm_ext(ext: &str) -> String {
    ext.trim().to_ascii_lowercase().trim_start_matches('.').to_string()
}

#[inline]
fn ext_info_lower(ext_lower: &str) -> ExtInfo {
    let b = ext_lower.as_bytes();
    if b.is_empty() {
        return OTHER_EXT_INFO;
    }
    let trimmed = if b[0] == b'.'
        || b[0].is_ascii_whitespace()
        || b[b.len() - 1].is_ascii_whitespace()
    {
        ext_lower.trim().trim_start_matches('.')
    } else {
        ext_lower
    };
    classify_ext_normalized(trimmed)
}

/// Zero-allocation format key lookup for an already-lowercased extension.
#[inline]
pub fn format_key_lower(ext_lower: &str) -> &'static str {
    ext_info_lower(ext_lower).key
}

/// Zero-allocation index into `FORMAT_ORDER` (`0..=7`) for an already-lowercased extension.
#[inline]
pub fn format_idx_lower(ext_lower: &str) -> usize {
    ext_info_lower(ext_lower).order_idx
}

/// Zero-allocation C-ABI `media_kind` code (`0=image, 1=video, 2=audio, 3=doc, 4=font, 5=design, 6=raw, 7=other, 8=3d`).
#[inline]
pub fn media_kind_code_lower(ext_lower: &str) -> u8 {
    ext_info_lower(ext_lower).media_kind
}

/// Map item extension to normalized format bucket (`other` when unknown).
pub fn format_key(ext: &str) -> &'static str {
    let trimmed = ext.trim().trim_start_matches('.');
    if trimmed.is_empty() {
        return "other";
    }
    if !trimmed.bytes().any(|b| b.is_ascii_uppercase()) {
        return classify_ext_normalized(trimmed).key;
    }
    let n = trimmed.to_ascii_lowercase();
    classify_ext_normalized(n.as_str()).key
}

pub fn type_set(val: &str) -> Option<&'static HashSet<&'static str>> {
    TYPE_SETS_MAP.get(val)
}

/// Map a file extension (with or without leading `.`, case-insensitive) to its canonical MIME type.
/// Single source of truth for `trove-server`, `trove-ingest`, `trove-mcp`, and `trove-ffi`.
#[inline]
pub fn ext_to_mime(ext: &str) -> &'static str {
    let trimmed = ext.trim().trim_start_matches('.');
    if trimmed.is_empty() || trimmed.len() > 16 {
        return "application/octet-stream";
    }
    let mut buf = [0u8; 16];
    let n = trimmed.len();
    for (dst, &b) in buf[..n].iter_mut().zip(trimmed.as_bytes()) {
        *dst = b.to_ascii_lowercase();
    }
    match &buf[..n] {
        b"png" | b"apng" => "image/png",
        b"jpg" | b"jpeg" => "image/jpeg",
        b"webp" => "image/webp",
        b"gif" => "image/gif",
        b"bmp" => "image/bmp",
        b"svg" => "image/svg+xml",
        b"ico" => "image/x-icon",
        b"tif" | b"tiff" => "image/tiff",
        b"avif" => "image/avif",
        b"heic" | b"heif" | b"hif" => "image/heic",
        b"heics" => "image/heic-sequence",
        b"jp2" | b"j2k" => "image/jp2",
        b"jxl" => "image/jxl",
        b"psd" | b"psb" => "image/vnd.adobe.photoshop",
        b"mp4" | b"m4v" => "video/mp4",
        b"mov" | b"qt" => "video/quicktime",
        b"webm" => "video/webm",
        b"mkv" => "video/x-matroska",
        b"avi" => "video/x-msvideo",
        b"3gp" => "video/3gpp",
        b"m2ts" | b"mts" => "video/mp2t",
        b"ogv" => "video/ogg",
        b"mxf" => "application/mxf",
        b"flv" => "video/x-flv",
        b"mpg" | b"mpeg" => "video/mpeg",
        b"wmv" => "video/x-ms-wmv",
        b"mp3" => "audio/mpeg",
        b"wav" => "audio/wav",
        b"flac" => "audio/flac",
        b"aac" => "audio/aac",
        b"m4a" | b"m4b" | b"m4r" => "audio/mp4",
        b"ogg" | b"oga" | b"opus" => "audio/ogg",
        b"aif" | b"aiff" | b"aifc" => "audio/aiff",
        b"mid" | b"midi" => "audio/midi",
        b"pdf" => "application/pdf",
        b"epub" => "application/epub+zip",
        b"ttf" => "font/ttf",
        b"otf" => "font/otf",
        b"woff" => "font/woff",
        b"woff2" => "font/woff2",
        b"glb" => "model/gltf-binary",
        b"gltf" => "model/gltf+json",
        b"usdz" => "model/vnd.usdz+zip",
        b"html" | b"htm" => "text/html; charset=utf-8",
        b"xml" | b"mtlx" => "application/xml; charset=utf-8",
        b"txt" | b"md" | b"srt" | b"vtt" | b"ass" | b"ssa" | b"csv" | b"tsv" | b"prompt" => {
            "text/plain; charset=utf-8"
        }
        b"css" | b"scss" => "text/css; charset=utf-8",
        b"js" | b"jsx" => "text/javascript; charset=utf-8",
        b"json" | b"lottie" => "application/json; charset=utf-8",
        b"zip" | b"cbz" => "application/zip",
        _ => "application/octet-stream",
    }
}

/// Width/height -> shape identifier (`""` if missing or non-positive).
#[inline]
pub fn shape_of(w: f64, h: f64) -> &'static str {
    match shape_idx(w, h) {
        5 => "",
        idx => SHAPE_BUCKETS[idx],
    }
}

/// Width/height -> index into `SHAPE_BUCKETS` (`0..=5`, where `5` is `"unknown"`).
#[inline]
pub fn shape_idx(w: f64, h: f64) -> usize {
    if !w.is_finite() || !h.is_finite() || w <= 0.0 || h <= 0.0 {
        return 5;
    }
    if w / h >= SHAPE_RATIO {
        0
    } else if h / w >= SHAPE_RATIO {
        4
    } else if w > h {
        1
    } else if h > w {
        3
    } else {
        2
    }
}

/// Canonical Chinese display label for a `SHAPE_BUCKETS` key.
#[inline]
pub fn shape_label(k: &str) -> &'static str {
    match k {
        "panoramic-landscape" => "全景横",
        "landscape" => "横图",
        "square" => "方图",
        "portrait" => "竖图",
        "panoramic-portrait" => "全景竖",
        _ => "未知",
    }
}

/// Canonical Chinese display label for a `COLOR_BUCKETS` key.
#[inline]
pub fn color_bucket_label(k: &str) -> &'static str {
    match k {
        "black" => "黑",
        "white" => "白",
        "gray" => "灰",
        "red" => "红",
        "orange" => "橙",
        "yellow" => "黄",
        "green" => "绿",
        "cyan" => "青",
        "blue" => "蓝",
        "purple" => "紫",
        "magenta" => "品红",
        _ => "未知",
    }
}

/// Parse `#rgb` or `#rrggbb` string into `(r, g, b)`.
pub fn hex_to_rgb(s: &str) -> Option<[u8; 3]> {
    let raw = s.trim().trim_start_matches('#');
    let b = raw.as_bytes();
    if b.len() == 3 {
        if !b.iter().all(u8::is_ascii_hexdigit) {
            return None;
        }
        let hex = [b[0], b[0], b[1], b[1], b[2], b[2]];
        let hex_str = std::str::from_utf8(&hex).ok()?;
        let r = u8::from_str_radix(&hex_str[0..2], 16).ok()?;
        let g = u8::from_str_radix(&hex_str[2..4], 16).ok()?;
        let bl = u8::from_str_radix(&hex_str[4..6], 16).ok()?;
        return Some([r, g, bl]);
    }
    if b.len() < 6 || !b[..6].iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    let r = u8::from_str_radix(&raw[0..2], 16).ok()?;
    let g = u8::from_str_radix(&raw[2..4], 16).ok()?;
    let bl = u8::from_str_radix(&raw[4..6], 16).ok()?;
    Some([r, g, bl])
}

pub fn value_to_rgb(v: &serde_json::Value) -> Option<[u8; 3]> {
    match v {
        serde_json::Value::String(s) => hex_to_rgb(s),
        serde_json::Value::Array(arr) if arr.len() >= 3 => {
            let mut out = [0u8; 3];
            for (i, slot) in out.iter_mut().enumerate() {
                let f = match &arr[i] {
                    serde_json::Value::Number(n) => n.as_f64()?,
                    serde_json::Value::Bool(b) => if *b { 1.0 } else { 0.0 },
                    serde_json::Value::String(s) => s.trim().parse::<f64>().ok()?,
                    _ => return None,
                };
                if !f.is_finite() || f < 0.0 {
                    return None;
                }
                *slot = f.round().clamp(0.0, 255.0) as u8;
            }
            Some(out)
        }
        _ => None,
    }
}

pub fn ratio_pct(v: &serde_json::Value) -> f64 {
    match v {
        serde_json::Value::Number(n) => n.as_f64().unwrap_or(0.0),
        serde_json::Value::String(s) => s.trim().parse::<f64>().unwrap_or(0.0),
        _ => 0.0,
    }
}

#[inline]
pub fn ratio_pct_val(v: f64) -> f64 {
    if v.is_finite() { v } else { 0.0 }
}

#[inline]
pub fn is_grayscale_rgb(rgb: [u8; 3]) -> bool {
    let r = rgb[0] as i32;
    let g = rgb[1] as i32;
    let b = rgb[2] as i32;
    let mx = r.max(g).max(b);
    let mn = r.min(g).min(b);
    (mx - mn) <= GRAY_SPAN
}

pub fn hue_of(r: u8, g: u8, b: u8) -> f64 {
    let rf = r as f64;
    let gf = g as f64;
    let bf = b as f64;
    let mx = rf.max(gf).max(bf);
    let mn = rf.min(gf).min(bf);
    let d = mx - mn;
    if d <= 0.0 {
        return 0.0;
    }
    let h = if (mx - rf).abs() < f64::EPSILON {
        60.0 * (((gf - bf) / d).rem_euclid(6.0))
    } else if (mx - gf).abs() < f64::EPSILON {
        60.0 * ((bf - rf) / d + 2.0)
    } else {
        60.0 * ((rf - gf) / d + 4.0)
    };
    h.rem_euclid(360.0)
}

/// Classify optional sRGB into index `0..=11` matching `COLOR_BUCKETS`.
#[inline]
pub fn color_bucket_idx(rgb: Option<[u8; 3]>) -> usize {
    let Some([r, g, b]) = rgb else {
        return 11; // "none"
    };
    let mx = (r.max(g).max(b)) as i32;
    if is_grayscale_rgb([r, g, b]) {
        if mx < DARK_MAX {
            return 0; // "black"
        }
        if mx > LIGHT_MIN {
            return 1; // "white"
        }
        return 2; // "gray"
    }
    let h = hue_of(r, g, b);
    if h < 15.0 || h >= 345.0 {
        return 3; // "red"
    }
    if h < 45.0 {
        4 // "orange"
    } else if h < 70.0 {
        5 // "yellow"
    } else if h < 165.0 {
        6 // "green"
    } else if h < 195.0 {
        7 // "cyan"
    } else if h < 260.0 {
        8 // "blue"
    } else if h < 300.0 {
        9 // "purple"
    } else {
        10 // "magenta"
    }
}

#[inline]
pub fn color_bucket_of_rgb(rgb: Option<[u8; 3]>) -> &'static str {
    COLOR_BUCKETS[color_bucket_idx(rgb)]
}

static SRGB_LIN: LazyLock<[f64; 256]> = LazyLock::new(|| {
    let mut lut = [0.0f64; 256];
    for (i, slot) in lut.iter_mut().enumerate() {
        let v = (i as f64) / 255.0;
        *slot = if v > 0.04045 {
            ((v + 0.055) / 1.055).powf(2.4)
        } else {
            v / 12.92
        };
    }
    lut
});

const LAB_C2: f64 = 16.0 / 116.0;

#[inline]
pub fn rgb_to_lab(rgb: [u8; 3]) -> [f64; 3] {
    let lut = &*SRGB_LIN;
    let r = lut[rgb[0] as usize];
    let g = lut[rgb[1] as usize];
    let b = lut[rgb[2] as usize];
    let x = (r * 0.4124 + g * 0.3576 + b * 0.1805) / 0.95047;
    let y = r * 0.2126 + g * 0.7152 + b * 0.0722;
    let z = (r * 0.0193 + g * 0.1192 + b * 0.9505) / 1.08883;
    let fx = if x > 0.008856 { x.cbrt() } else { 7.787 * x + LAB_C2 };
    let fy = if y > 0.008856 { y.cbrt() } else { 7.787 * y + LAB_C2 };
    let fz = if z > 0.008856 { z.cbrt() } else { 7.787 * z + LAB_C2 };
    [116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz)]
}

#[inline]
pub fn delta_e76_sq(a: [f64; 3], b: [f64; 3]) -> f64 {
    let dl = a[0] - b[0];
    let da = a[1] - b[1];
    let db = a[2] - b[2];
    dl * dl + da * da + db * db
}

#[inline]
pub fn color_near_lab(c0: [u8; 3], target: [u8; 3], target_lab: [f64; 3], sim_sq: f64) -> bool {
    if c0 == target {
        return true;
    }
    if sim_sq <= 0.0 {
        return false;
    }
    delta_e76_sq(rgb_to_lab(c0), target_lab) < sim_sq
}

/// Convert sRGB `[u8; 3]` to perceptual OKLab `[L, a, b]` using the precomputed `SRGB_LIN` LUT.
/// `L` is in `[0, 1]`; `a`, `b` are approximately in `[-0.4, 0.4]`.
#[inline]
pub fn rgb_to_oklab(rgb: [u8; 3]) -> [f32; 3] {
    let lut = &*SRGB_LIN;
    let r = lut[rgb[0] as usize] as f32;
    let g = lut[rgb[1] as usize] as f32;
    let b = lut[rgb[2] as usize] as f32;

    let l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
    let m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
    let s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;

    let l_ = l.cbrt();
    let m_ = m.cbrt();
    let s_ = s.cbrt();

    [
        0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
        1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
        0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_,
    ]
}

/// Squared perceptual OKLab distance between two OKLab triples.
#[inline]
pub fn oklab_dist_sq(a: [f32; 3], b: [f32; 3]) -> f32 {
    let dl = a[0] - b[0];
    let da = a[1] - b[1];
    let db = a[2] - b[2];
    dl * dl + da * da + db * db
}

/// Convert OKLab `[L, a, b]` to OKLCH `[L, C, H_deg]` where `H_deg` is in `[0, 360)`.
#[inline]
pub fn oklab_to_oklch(lab: [f32; 3]) -> [f32; 3] {
    let c = (lab[1] * lab[1] + lab[2] * lab[2]).sqrt();
    let mut h = lab[2].atan2(lab[1]).to_degrees();
    if h < 0.0 {
        h += 360.0;
    }
    [lab[0], c, h]
}

/// Convenience helper: convert sRGB `[u8; 3]` directly to OKLCH `[L, C, H_deg]`.
#[inline]
pub fn oklch_of_rgb(rgb: [u8; 3]) -> [f32; 3] {
    oklab_to_oklch(rgb_to_oklab(rgb))
}

/// Compute a 32-bit sortable OKLCH color key.
/// Chromatic colors (`C >= 0.035`) pack into `0x0000_0000..0x7FFF_FFFF` ordered by
/// hue (`[0, 360)`), then lightness, then chroma.
/// Neutrals (`C < 0.035`) pack into `0x8000_0000..` ordered from bright to dark.
#[inline]
pub fn color_sort_key(rgb: [u8; 3]) -> u32 {
    let [l, c, h] = oklch_of_rgb(rgb);
    let l_norm = l.clamp(0.0, 1.0);
    if c < 0.035 {
        let inv_l = ((1.0 - l_norm) * 65535.0).round() as u32;
        return 0x8000_0000 | inv_l;
    }
    let h_bin = ((h / 360.0).clamp(0.0, 0.99999) * 4096.0) as u32;
    let l_bin = (l_norm * 1023.0).round() as u32;
    let c_bin = ((c / 0.4).clamp(0.0, 1.0) * 511.0).round() as u32;
    (h_bin << 19) | (l_bin << 9) | c_bin
}

pub fn today_local() -> NaiveDate {
    Local::now().date_naive()
}

pub fn local_date_of(ms: f64) -> Option<NaiveDate> {
    if !ms.is_finite() || ms <= 0.0 {
        return None;
    }
    let secs = (ms / 1000.0).floor() as i64;
    let nsecs = (((ms / 1000.0) - secs as f64) * 1e9).round().clamp(0.0, 999_999_999.0) as u32;
    Local.timestamp_opt(secs, nsecs).single().map(|dt| dt.date_naive())
}

pub fn day_start_ms(d: NaiveDate) -> Option<i64> {
    let ndt = d.and_hms_opt(0, 0, 0)?;
    Local
        .from_local_datetime(&ndt)
        .earliest()
        .map(|dt| dt.timestamp_millis())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_and_shape_parity() {
        assert_eq!(format_key("JPG"), "image");
        assert_eq!(format_key(".cr3"), "raw");
        assert_eq!(format_key("psd"), "design");
        assert_eq!(format_key("unknownext"), "other");
        assert_eq!(format_key_lower("jpg"), "image");
        assert_eq!(format_key_lower("unknownext"), "other");
        assert_eq!(format_key_lower(""), "other");
        assert_eq!(format_idx_lower("png"), 0);
        assert_eq!(format_idx_lower("cr3"), 1);
        assert_eq!(format_idx_lower("psd"), 2);
        assert_eq!(format_idx_lower("mp4"), 3);
        assert_eq!(format_idx_lower("glb"), 7);
        assert_eq!(format_idx_lower("unknown"), 8);
        assert_eq!(format_key_lower("glb"), "3d");
        assert_eq!(format_key_lower("usdz"), "3d");
        assert_eq!(format_key_lower("jxl"), "image");
        assert_eq!(format_key_lower("apng"), "image");
        assert_eq!(format_key_lower("mxf"), "video");
        assert_eq!(format_key_lower("r3d"), "video");
        assert_eq!(format_key_lower("braw"), "video");
        assert_eq!(format_key_lower("ttc"), "font");
        assert_eq!(media_kind_code_lower("png"), 0);
        assert_eq!(media_kind_code_lower("mp4"), 1);
        assert_eq!(media_kind_code_lower("mp3"), 2);
        assert_eq!(media_kind_code_lower("pdf"), 3);
        assert_eq!(media_kind_code_lower("ttf"), 4);
        assert_eq!(media_kind_code_lower("psd"), 5);
        assert_eq!(media_kind_code_lower("cr3"), 6);
        assert_eq!(media_kind_code_lower("zip"), 7);
        assert_eq!(media_kind_code_lower("glb"), 8);
        assert!(is_supported_creative_ext("GLB"));
        assert!(is_supported_creative_ext("procreate"));
        assert!(is_supported_creative_ext("zip"));
        assert!(is_supported_creative_ext("cube"));
        assert!(is_supported_creative_ext("lottie"));
        assert!(is_supported_creative_ext("aseprite"));
        assert!(!is_supported_creative_ext("dmg"));
        assert!(!is_supported_creative_ext("exe"));
        assert!(!is_supported_creative_ext("app"));
        assert!(!is_supported_creative_ext("vst3"));
        assert!(!is_supported_creative_ext("dylib"));
        // Verify frozen 0..=97 slots & global uniqueness across KNOWN_EXT_TABLE
        assert_eq!(KNOWN_EXT_TABLE[1], "jpg");
        assert_eq!(KNOWN_EXT_TABLE[88], "glb");
        assert_eq!(KNOWN_EXT_TABLE[97], "c4d");
        let mut seen = HashSet::new();
        for (idx, &ext) in KNOWN_EXT_TABLE.iter().enumerate().skip(1) {
            assert!(seen.insert(ext), "duplicate ext in KNOWN_EXT_TABLE: {ext} at {idx}");
            assert_eq!(ext_code_lower(ext), idx as u16, "ext_code mismatch for {ext}");
            assert_ne!(
                classify_ext_v3(ext).domain,
                AssetDomain::Unknown,
                "KNOWN_EXT_TABLE entry {ext} must have a D1..D8 domain"
            );
        }
        let manifest = taxonomy_manifest_json();
        assert_eq!(manifest["taxonomyVersion"].as_u64(), Some(TAXONOMY_VERSION as u64));
        assert_eq!(
            manifest["extTable"].as_array().map(|a| a.len()),
            Some(KNOWN_EXT_TABLE.len())
        );
        for (order_idx, &(cls, _, exts)) in FORMAT_GROUPS.iter().enumerate() {
            for ext in exts.split_whitespace() {
                assert_eq!(format_key_lower(ext), cls, "ext={ext}");
                assert_eq!(format_idx_lower(ext), order_idx, "ext={ext}");
                let code = ext_code_lower(ext);
                assert!(code > 0, "missing ext_code for {ext}");
                assert_eq!(ext_str_from_code(code), Some(ext));
            }
        }

        assert_eq!(shape_of(2500.0, 1000.0), "panoramic-landscape");
        assert_eq!(shape_of(1000.0, 2500.0), "panoramic-portrait");
        assert_eq!(shape_of(1920.0, 1080.0), "landscape");
        assert_eq!(shape_of(1080.0, 1920.0), "portrait");
        assert_eq!(shape_of(500.0, 500.0), "square");
        assert_eq!(shape_of(0.0, 500.0), "");
        assert_eq!(SHAPE_BUCKETS[shape_idx(2500.0, 1000.0)], "panoramic-landscape");
        assert_eq!(SHAPE_BUCKETS[shape_idx(0.0, 500.0)], "unknown");
        assert_eq!(shape_label("landscape"), "横图");
        assert_eq!(ext_to_mime("PNG"), "image/png");
        assert_eq!(ext_to_mime(".jpg"), "image/jpeg");
        assert_eq!(ext_to_mime("mp4"), "video/mp4");
        assert_eq!(ext_to_mime("mov"), "video/quicktime");
        assert_eq!(ext_to_mime("json"), "application/json; charset=utf-8");
        assert_eq!(ext_to_mime("unknown_ext"), "application/octet-stream");
    }

    #[test]
    fn color_bucket_and_lab_parity() {
        assert_eq!(color_bucket_of_rgb(Some([120, 100, 100])), "gray");
        assert_eq!(color_bucket_of_rgb(Some([30, 20, 20])), "black");
        assert_eq!(color_bucket_of_rgb(Some([230, 225, 220])), "white");
        assert_eq!(color_bucket_of_rgb(Some([240, 20, 20])), "red");
        assert_eq!(color_bucket_of_rgb(Some([20, 200, 20])), "green");
        assert_eq!(color_bucket_of_rgb(Some([20, 20, 220])), "blue");
        assert_eq!(color_bucket_of_rgb(Some([240, 20, 180])), "magenta");
        assert_eq!(color_bucket_of_rgb(None), "none");
        assert_eq!(color_bucket_label("magenta"), "品红");
        let lab = rgb_to_lab([0, 135, 239]);
        assert!((lab[0] - 54.0).abs() < 3.0);
        assert!(color_near_lab([0, 135, 239], [0, 135, 239], lab, 100.0));
    }

    #[test]
    fn oklab_extremes_and_distances() {
        let black = rgb_to_oklab([0, 0, 0]);
        let white = rgb_to_oklab([255, 255, 255]);
        assert!(black[0].abs() < 1e-4);
        assert!((white[0] - 1.0).abs() < 1e-3);
        assert!(black[1].abs() < 1e-4 && black[2].abs() < 1e-4);

        let r1 = rgb_to_oklab([255, 0, 0]);
        let r2 = rgb_to_oklab([240, 20, 15]);
        let b1 = rgb_to_oklab([0, 40, 255]);
        assert!(oklab_dist_sq(r1, r2) < oklab_dist_sq(r1, b1));
    }

    #[test]
    fn oklch_sort_separates_chromatic_and_neutrals() {
        let red = color_sort_key([235, 50, 50]);
        let blue = color_sort_key([40, 90, 240]);
        let gray = color_sort_key([140, 140, 140]);
        let white = color_sort_key([250, 250, 250]);
        assert!(red < 0x8000_0000);
        assert!(blue < 0x8000_0000);
        assert!(red != blue);
        assert!(gray >= 0x8000_0000);
        assert!(white >= 0x8000_0000);
        assert!(white < gray);
    }

    #[test]
    fn ext_code_lower_fast_path_matches_full_known_ext_table() {
        for (idx, &ext) in KNOWN_EXT_TABLE.iter().enumerate() {
            assert_eq!(
                ext_code_lower(ext),
                idx as u16,
                "ext_code_lower mismatch for slot {idx} (`{ext}`)"
            );
            if !ext.is_empty() {
                assert_eq!(ext_code_lower(&format!(".{ext}")), idx as u16);
                assert_eq!(ext_str_from_code(idx as u16), Some(ext));
            }
        }
        assert_eq!(ext_code_lower("unknown_xyz"), 0);
        // Frozen RAW slots 19..=32 used by trove-core layout V4 bitmask fast check.
        assert_eq!(
            &KNOWN_EXT_TABLE[19..=32],
            &[
                "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "raf", "pef", "iiq", "3fr",
                "srw", "gpr", "x3f"
            ]
        );
    }
}
