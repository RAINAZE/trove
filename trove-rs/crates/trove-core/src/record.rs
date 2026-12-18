//! Single-item metadata record (`ItemRecord`), JSON loader, brief serializer, and `EvalItem` impl.

use serde::{Deserialize, Serialize, Serializer};
use serde_json::{json, Value};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs::{self, File};
use std::io::BufReader;
use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, OnceLock};
use trove_conditions::EvalItem;
use trove_types::{
    classify_ext_v3, pack_domain_repr, pack_grammar_compound, trait_bits, unpack_domain_repr,
    unpack_grammar_compound, value_to_rgb, AssetDomain, AssetRepresentation, AssetSubtype,
    AssetTraitsExt, CardGrammar, CompoundKind, ExtClassificationV3,
};

use crate::asset::image_dims_stdlib;
use crate::cache::{stat_mtime_ns, CachedItem};
use crate::platform::name_variants;

// ---------------------------------------------------------------------------
// M4 Compact Memory Types (`InternedStr` = 4 B, `ThinStr` = 8 B, `OnceLock<Box<Box<str>>>` = 16 B)
// ---------------------------------------------------------------------------

/// Built-in common lowercase extensions resolved with ZERO lock, ZERO heap, and 1-instruction lookup.
const BUILTIN_INTERNED_EXTS: &[&str] = &[
    "", "png", "jpg", "jpeg", "webp", "gif", "bmp", "tif", "tiff", "heic", "heif", "avif", "svg",
    "ico", "pdf", "mp4", "m4v", "mov", "webm", "avi", "mkv", "mp3", "wav", "flac", "aac", "ogg",
    "psd", "ai", "eps", "fig", "sketch", "raw", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf",
    "exr", "hdr", "tga", "ttf", "otf", "woff", "woff2", "obj", "fbx", "glb", "gltf", "blend",
    "c4d", "zip", "txt", "md", "json",
];

const BUILTIN_EXT_COUNT: u32 = BUILTIN_INTERNED_EXTS.len() as u32;
const POOL_SEG0_SIZE: usize = 256;
const POOL_SEG_COUNT: usize = 16;

struct DynamicInternState {
    map: HashMap<&'static str, u32>,
    next_dyn: u32,
}

static INTERN_SEGMENTS: [OnceLock<Box<[OnceLock<&'static str>]>>; POOL_SEG_COUNT] = [
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
    OnceLock::new(),
];

static INTERN_LOCK: OnceLock<Mutex<DynamicInternState>> = OnceLock::new();

#[inline]
fn dyn_slot_coords(dyn_idx: u32) -> Option<(usize, usize)> {
    // Segment k has size `POOL_SEG0_SIZE << k`.
    let mut rem = dyn_idx as usize;
    for seg in 0..POOL_SEG_COUNT {
        let cap = POOL_SEG0_SIZE << seg;
        if rem < cap {
            return Some((seg, rem));
        }
        rem -= cap;
    }
    None
}

/// 4-byte lock-free interned string handle (zero heap per item for high-frequency short strings
/// like `ext_lower`). 100% safe Rust.
#[derive(Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct InternedStr(u32);

/// Facts shared by all cards of a format. The interned ID is already stored
/// on each item, so the wall needs no additional per-record cache.
#[derive(Clone, Copy)]
pub(crate) struct CardFormat {
    pub code: u16,
    pub media_kind: u8,
    pub has_alpha: bool,
    raw: bool,
    defaults: ExtClassificationV3,
}

impl CardFormat {
    fn classify(ext: &str) -> Self {
        Self {
            code: trove_types::ext_code_lower(ext),
            // TGA uses the image canvas even in libraries where it is unclassified.
            media_kind: if ext == "tga" { 0 } else { trove_types::media_kind_code_lower(ext) },
            has_alpha: matches!(ext, "png" | "heic" | "heif" | "avif" | "ico" | "tif" | "tiff" |
                "tga" | "webp" | "gif" | "svg" | "psd"),
            raw: trove_types::format_key_lower(ext) == "raw",
            defaults: classify_ext_v3(ext),
        }
    }
}

impl InternedStr {
    pub const EMPTY: Self = Self(0);

    #[inline]
    pub(crate) fn card_format(self) -> CardFormat {
        static FORMATS: LazyLock<[CardFormat; BUILTIN_INTERNED_EXTS.len()]> =
            LazyLock::new(|| std::array::from_fn(|i| CardFormat::classify(BUILTIN_INTERNED_EXTS[i])));
        FORMATS.get(self.0 as usize).copied().unwrap_or_else(|| CardFormat::classify(self.as_str()))
    }

    #[inline]
    fn match_builtin(s: &str) -> Option<u32> {
        // Fast length + byte dispatch for the top extensions before linear scan.
        match s {
            "" => Some(0),
            "png" => Some(1),
            "jpg" => Some(2),
            "jpeg" => Some(3),
            "webp" => Some(4),
            "gif" => Some(5),
            "bmp" => Some(6),
            "tif" => Some(7),
            "tiff" => Some(8),
            "heic" => Some(9),
            "heif" => Some(10),
            "avif" => Some(11),
            "svg" => Some(12),
            "ico" => Some(13),
            "pdf" => Some(14),
            "mp4" => Some(15),
            "m4v" => Some(16),
            "mov" => Some(17),
            "webm" => Some(18),
            "avi" => Some(19),
            "mkv" => Some(20),
            "mp3" => Some(21),
            "wav" => Some(22),
            "flac" => Some(23),
            "aac" => Some(24),
            "ogg" => Some(25),
            "psd" => Some(26),
            "ai" => Some(27),
            "eps" => Some(28),
            "fig" => Some(29),
            "sketch" => Some(30),
            "raw" => Some(31),
            "dng" => Some(32),
            "cr2" => Some(33),
            "cr3" => Some(34),
            "nef" => Some(35),
            "arw" => Some(36),
            "raf" => Some(37),
            "orf" => Some(38),
            "exr" => Some(39),
            "hdr" => Some(40),
            "tga" => Some(41),
            "ttf" => Some(42),
            "otf" => Some(43),
            "woff" => Some(44),
            "woff2" => Some(45),
            "obj" => Some(46),
            "fbx" => Some(47),
            "glb" => Some(48),
            "gltf" => Some(49),
            "blend" => Some(50),
            "c4d" => Some(51),
            "zip" => Some(52),
            "txt" => Some(53),
            "md" => Some(54),
            "json" => Some(55),
            _ => None,
        }
    }

    pub fn intern(s: &str) -> Self {
        if let Some(id) = Self::match_builtin(s) {
            return Self(id);
        }
        let lock = INTERN_LOCK.get_or_init(|| {
            Mutex::new(DynamicInternState {
                map: HashMap::new(),
                next_dyn: 0,
            })
        });
        let mut st = lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(&id) = st.map.get(s) {
            return Self(id);
        }
        let dyn_idx = st.next_dyn;
        let Some((seg, off)) = dyn_slot_coords(dyn_idx) else {
            return Self::EMPTY;
        };
        let leaked: &'static str = Box::leak(s.to_string().into_boxed_str());
        let seg_slice = INTERN_SEGMENTS[seg].get_or_init(|| {
            let cap = POOL_SEG0_SIZE << seg;
            let mut v = Vec::with_capacity(cap);
            for _ in 0..cap {
                v.push(OnceLock::new());
            }
            v.into_boxed_slice()
        });
        let _ = seg_slice[off].set(leaked);
        let id = BUILTIN_EXT_COUNT + dyn_idx;
        st.next_dyn = dyn_idx + 1;
        st.map.insert(leaked, id);
        Self(id)
    }

    #[inline]
    pub fn intern_lower(s: &str) -> Self {
        if s.is_empty() {
            return Self::EMPTY;
        }
        if s.bytes().all(|b| !b.is_ascii_uppercase()) && s.is_ascii() {
            return Self::intern(s);
        }
        let low = s.to_lowercase();
        Self::intern(&low)
    }

    #[inline]
    pub fn as_str(&self) -> &'static str {
        let id = self.0;
        if id < BUILTIN_EXT_COUNT {
            return BUILTIN_INTERNED_EXTS[id as usize];
        }
        if let Some((seg, off)) = dyn_slot_coords(id - BUILTIN_EXT_COUNT) {
            if let Some(slice) = INTERN_SEGMENTS[seg].get() {
                if let Some(&s) = slice[off].get() {
                    return s;
                }
            }
        }
        ""
    }
}

impl Deref for InternedStr {
    type Target = str;
    #[inline]
    fn deref(&self) -> &str {
        self.as_str()
    }
}

impl AsRef<str> for InternedStr {
    #[inline]
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Debug for InternedStr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_str(), f)
    }
}

impl fmt::Display for InternedStr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl Ord for InternedStr {
    #[inline]
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.as_str().cmp(other.as_str())
    }
}

impl PartialOrd for InternedStr {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq<str> for InternedStr {
    #[inline]
    fn eq(&self, other: &str) -> bool {
        self.as_str() == other
    }
}

impl PartialEq<&str> for InternedStr {
    #[inline]
    fn eq(&self, other: &&str) -> bool {
        self.as_str() == *other
    }
}

/// Deterministic non-zero 64-bit stable UID for an asset ID (`FNV-1a` + `SplitMix64` finalizer).
/// Stable across reloads & restarts so Metal/Swift 500k caches avoid O(N) String rebinding.
#[inline]
pub fn item_uid_for_id(id: &str) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in id.as_bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h ^= h >> 30;
    h = h.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    h ^= h >> 27;
    h = h.wrapping_mul(0x94d0_49bb_1331_11eb);
    h ^= h >> 31;
    if h == 0 { 1 } else { h }
}

/// Zero-allocation case-insensitive substring search (fast ASCII byte window + Unicode fallback).
#[inline]
pub fn contains_ignore_case(haystack: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    if haystack.is_empty() {
        return false;
    }
    let hb = haystack.as_bytes();
    let nb = needle_lower.as_bytes();
    if nb.iter().all(|&b| b < 0x80) {
        if nb.len() > hb.len() {
            return false;
        }
        let first = nb[0];
        let first_upper = first.to_ascii_uppercase();
        let last_start = hb.len() - nb.len();
        let mut i = 0usize;
        while i <= last_start {
            let b = hb[i];
            if b == first || b == first_upper {
                let mut ok = true;
                for j in 1..nb.len() {
                    if hb[i + j].to_ascii_lowercase() != nb[j] {
                        ok = false;
                        break;
                    }
                }
                if ok {
                    return true;
                }
            }
            i += 1;
        }
        return false;
    }
    if haystack.contains(needle_lower) {
        return true;
    }
    haystack.to_lowercase().contains(needle_lower)
}

/// Bitmask constants for `ItemRecord::media_flags` and `TroveCardRectV4::media_flags`.
pub const MEDIA_FLAG_ANIMATED: u32 = 1 << 0;
pub const MEDIA_FLAG_HDR: u32 = 1 << 1;
pub const MEDIA_FLAG_WIDE_GAMUT: u32 = 1 << 2;
pub const MEDIA_FLAG_RAW: u32 = 1 << 3;
pub const MEDIA_FLAG_HAS_ALPHA: u32 = 1 << 4;
pub const MEDIA_FLAG_HAS_GPS: u32 = 1 << 5;
pub const MEDIA_FLAG_HAS_AI: u32 = 1 << 6;

#[inline]
pub fn palette_ratio_to_u16(ratio: f64) -> u16 {
    if !ratio.is_finite() || ratio <= 0.0 {
        0
    } else {
        (ratio * 100.0).round().clamp(0.0, 10_000.0) as u16
    }
}

#[inline]
pub fn palette_ratio_from_u16(raw: u16) -> f64 {
    (raw as f64) / 100.0
}

impl PartialEq<String> for InternedStr {
    #[inline]
    fn eq(&self, other: &String) -> bool {
        self.as_str() == other.as_str()
    }
}

impl PartialEq<InternedStr> for String {
    #[inline]
    fn eq(&self, other: &InternedStr) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Serialize for InternedStr {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for InternedStr {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let s = String::deserialize(deserializer)?;
        Ok(Self::intern(&s))
    }
}

/// 8-byte nullable thin string (`0` heap bytes when empty, saves 16 bytes inline vs `String`).
#[derive(Clone, Default)]
pub struct ThinStr(Option<Box<Box<str>>>);

impl ThinStr {
    pub const EMPTY: Self = Self(None);

    #[inline]
    pub fn new(s: &str) -> Self {
        if s.is_empty() {
            Self(None)
        } else {
            Self(Some(Box::new(s.to_string().into_boxed_str())))
        }
    }

    #[inline]
    pub fn from_owned(s: String) -> Self {
        if s.is_empty() {
            Self(None)
        } else {
            Self(Some(Box::new(s.into_boxed_str())))
        }
    }

    /// Store a lowercased copy ONLY when `s` differs from `s.to_lowercase()`;
    /// returns `ThinStr::EMPTY` (0 heap bytes!) when `s` is already lowercase.
    #[inline]
    pub fn lower_override(s: &str) -> Self {
        if s.is_ascii() && s.bytes().all(|b| !b.is_ascii_uppercase()) {
            return Self(None);
        }
        let low = s.to_lowercase();
        if low == s {
            Self(None)
        } else {
            Self(Some(Box::new(low.into_boxed_str())))
        }
    }

    #[inline]
    pub fn as_str(&self) -> &str {
        match &self.0 {
            Some(b) => b,
            None => "",
        }
    }
}

impl Deref for ThinStr {
    type Target = str;
    #[inline]
    fn deref(&self) -> &str {
        self.as_str()
    }
}

impl AsRef<str> for ThinStr {
    #[inline]
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Debug for ThinStr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_str(), f)
    }
}

impl fmt::Display for ThinStr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl PartialEq for ThinStr {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Eq for ThinStr {}

impl PartialEq<str> for ThinStr {
    #[inline]
    fn eq(&self, other: &str) -> bool {
        self.as_str() == other
    }
}

impl PartialEq<&str> for ThinStr {
    #[inline]
    fn eq(&self, other: &&str) -> bool {
        self.as_str() == *other
    }
}

impl PartialEq<String> for ThinStr {
    #[inline]
    fn eq(&self, other: &String) -> bool {
        self.as_str() == other.as_str()
    }
}

impl From<String> for ThinStr {
    #[inline]
    fn from(s: String) -> Self {
        Self::from_owned(s)
    }
}

impl From<&str> for ThinStr {
    #[inline]
    fn from(s: &str) -> Self {
        Self::new(s)
    }
}

impl Serialize for ThinStr {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

#[inline]
fn join_exact_path(base: &str, rel: &str) -> PathBuf {
    let bt = base.trim_end_matches('/');
    let rt = rel.trim_start_matches('/');
    let mut s = String::with_capacity(bt.len() + 1 + rt.len());
    s.push_str(bt);
    s.push('/');
    s.push_str(rt);
    PathBuf::from(s)
}

/// 1-byte lossless compact star rating (`u8::MAX` = `None`, `0..=5` = `Some(v)`).
/// Saves 15 bytes per `ItemRecord` vs `Option<i64>` while remaining source-compatible
/// with `.unwrap_or(0)`, `== Some(n)`, `Serialize`, and `Debug`.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct CompactStar(u8);

impl CompactStar {
    pub const NONE: Self = Self(u8::MAX);

    #[inline]
    pub const fn from_opt(v: Option<i64>) -> Self {
        match v {
            Some(n) if n <= 0 => Self(0),
            Some(n) if n >= 5 => Self(5),
            Some(n) => Self(n as u8),
            None => Self::NONE,
        }
    }

    #[inline]
    pub const fn get(self) -> Option<i64> {
        if self.0 == u8::MAX {
            None
        } else {
            Some(self.0 as i64)
        }
    }

    #[inline]
    pub const fn unwrap_or(self, default: i64) -> i64 {
        if self.0 == u8::MAX {
            default
        } else {
            self.0 as i64
        }
    }

    #[inline]
    pub const fn is_some(self) -> bool {
        self.0 != u8::MAX
    }

    #[inline]
    pub const fn is_none(self) -> bool {
        self.0 == u8::MAX
    }
}

impl Default for CompactStar {
    #[inline]
    fn default() -> Self {
        Self::NONE
    }
}

impl From<Option<i64>> for CompactStar {
    #[inline]
    fn from(v: Option<i64>) -> Self {
        Self::from_opt(v)
    }
}

impl From<CompactStar> for Option<i64> {
    #[inline]
    fn from(v: CompactStar) -> Self {
        v.get()
    }
}

impl PartialEq<Option<i64>> for CompactStar {
    #[inline]
    fn eq(&self, other: &Option<i64>) -> bool {
        self.get() == *other
    }
}

impl PartialEq<CompactStar> for Option<i64> {
    #[inline]
    fn eq(&self, other: &CompactStar) -> bool {
        *self == other.get()
    }
}

impl fmt::Debug for CompactStar {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&self.get(), f)
    }
}

impl Serialize for CompactStar {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.get().serialize(serializer)
    }
}

/// Video hot-path flags inside `DomainMetaSummary.video_flags`.
pub const VIDEO_FLAG_VFR: u8 = 1 << 0;
pub const VIDEO_FLAG_AUDIO_KNOWN: u8 = 1 << 1;
pub const VIDEO_FLAG_HAS_AUDIO: u8 = 1 << 2;
pub const VIDEO_FLAG_HAS_ALPHA: u8 = 1 << 3;

/// Sparse hot-path domain metadata kept behind `Option<Box<DomainMetaSummary>>`
/// (0 heap bytes for plain images; populated only for fonts/audio/video/3D/code/AIGC/docs).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DomainMetaSummary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub font_family: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub font_subfamily: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub font_style_cls: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub font_license: Option<String>,
    #[serde(default)]
    pub font_cjk_mask: u8,
    #[serde(default)]
    pub font_activated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_bpm: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_lufs: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_ucs_cat: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mesh_triangles: Option<u32>,
    #[serde(default)]
    pub pbr_slots_mask: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub aigc_arch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page_count: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code_lang: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub aggregation_key: Option<String>,
    // === v0.9.1 Sparse Video Hot Fields (0 heap bytes for plain images) ===
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_fps_x100: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_codec: Option<InternedStr>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_log_profile: Option<InternedStr>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_bitrate_kbps: Option<u32>,
    #[serde(default)]
    pub video_audio_channels: u8,
    /// bit0 = is_vfr, bit1 = audio_known, bit2 = has_audio, bit3 = has_alpha
    #[serde(default)]
    pub video_flags: u8,
    #[serde(default)]
    pub video_bookmark_count: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_start_timecode: Option<String>,
    /// Schema v4 `assets.traits_ext` 64-bit extension bitmask (0 heap bytes when unused).
    #[serde(default)]
    pub traits_ext: u64,
}

#[derive(Default)]
struct ParsedMetaJsonHot {
    font_activated: bool,
    video_fps_x100: Option<u32>,
    video_codec: Option<InternedStr>,
    video_log_profile: Option<InternedStr>,
    video_bitrate_kbps: Option<u32>,
    video_audio_channels: u8,
    video_flags: u8,
    video_start_timecode: Option<String>,
}

#[inline]
fn parse_meta_json_hot(raw: Option<&str>) -> ParsedMetaJsonHot {
    let mut out = ParsedMetaJsonHot::default();
    let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty() && *s != "{}") else {
        return out;
    };
    let interesting = s.contains("fontActivated")
        || s.contains("font_activated")
        || s.contains("videoCodec")
        || s.contains("\"fps\"")
        || s.contains("logProfile")
        || s.contains("bitrateKbps")
        || s.contains("hasAudio")
        || s.contains("hasAlpha")
        || s.contains("audioChannels")
        || s.contains("startTimecode")
        || s.contains("isVfr");
    if !interesting {
        return out;
    }
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(s) else {
        return out;
    };
    out.font_activated = map
        .get("fontActivated")
        .or_else(|| map.get("font_activated"))
        .and_then(|x| x.as_bool())
        .unwrap_or(false);
    if let Some(fps) = map.get("fps").and_then(|x| x.as_f64()) {
        if fps.is_finite() && (0.5..=1000.0).contains(&fps) {
            out.video_fps_x100 = Some((fps * 100.0).round() as u32);
        }
    }
    if let Some(vc) = map.get("videoCodec").and_then(|x| x.as_str()).map(str::trim).filter(|x| !x.is_empty()) {
        out.video_codec = Some(InternedStr::intern_lower(vc));
    }
    if let Some(lp) = map.get("logProfile").and_then(|x| x.as_str()).map(str::trim).filter(|x| !x.is_empty()) {
        out.video_log_profile = Some(InternedStr::intern(lp));
    }
    if let Some(br) = map.get("bitrateKbps").and_then(|x| x.as_u64()) {
        if br > 0 && br <= u32::MAX as u64 {
            out.video_bitrate_kbps = Some(br as u32);
        }
    }
    if let Some(ch) = map.get("audioChannels").and_then(|x| x.as_u64()) {
        out.video_audio_channels = ch.min(255) as u8;
    }
    if map.get("isVfr").and_then(|x| x.as_bool()).unwrap_or(false) {
        out.video_flags |= VIDEO_FLAG_VFR;
    }
    if let Some(ha) = map.get("hasAudio").and_then(|x| x.as_bool()) {
        out.video_flags |= VIDEO_FLAG_AUDIO_KNOWN;
        if ha {
            out.video_flags |= VIDEO_FLAG_HAS_AUDIO;
        }
    }
    if map.get("hasAlpha").and_then(|x| x.as_bool()).unwrap_or(false) {
        out.video_flags |= VIDEO_FLAG_HAS_ALPHA;
    }
    if let Some(tc) = map.get("startTimecode").and_then(|x| x.as_str()).map(str::trim).filter(|x| !x.is_empty()) {
        out.video_start_timecode = Some(tc.to_string());
    }
    out
}

impl DomainMetaSummary {
    #[inline]
    pub fn video_fps(&self) -> Option<f64> {
        self.video_fps_x100.map(|v| (v as f64) / 100.0)
    }

    #[inline]
    pub fn video_is_vfr(&self) -> bool {
        (self.video_flags & VIDEO_FLAG_VFR) != 0
    }

    #[inline]
    pub fn video_has_audio(&self) -> Option<bool> {
        if (self.video_flags & VIDEO_FLAG_AUDIO_KNOWN) != 0 {
            Some((self.video_flags & VIDEO_FLAG_HAS_AUDIO) != 0)
        } else {
            None
        }
    }

    #[inline]
    pub fn video_has_alpha(&self) -> bool {
        (self.video_flags & VIDEO_FLAG_HAS_ALPHA) != 0
    }

    pub fn from_store_row(row: &trove_store::AssetDomainMetaRow) -> Option<Box<Self>> {
        let hot = parse_meta_json_hot(row.meta_json.as_deref());
        let s = Self {
            font_family: row.font_family.clone().filter(|v| !v.is_empty()),
            font_subfamily: row.font_subfamily.clone().filter(|v| !v.is_empty()),
            font_style_cls: row.font_style_cls.clone().filter(|v| !v.is_empty()),
            font_license: row.font_license.clone().filter(|v| !v.is_empty()),
            font_cjk_mask: row.font_cjk_mask.clamp(0, 255) as u8,
            font_activated: hot.font_activated,
            audio_bpm: row.audio_bpm.map(|v| v as f32),
            audio_key: row.audio_key.clone().filter(|v| !v.is_empty()),
            audio_lufs: row.audio_lufs.map(|v| v as f32),
            audio_ucs_cat: row.audio_ucs_cat.clone().filter(|v| !v.is_empty()),
            mesh_triangles: row.mesh_triangles.and_then(|v| u32::try_from(v).ok()),
            pbr_slots_mask: row.pbr_slots_mask.clamp(0, u16::MAX as i64) as u16,
            aigc_arch: row.aigc_arch.clone().filter(|v| !v.is_empty()),
            page_count: row.page_count.and_then(|v| u32::try_from(v).ok()),
            code_lang: row.code_lang.clone().filter(|v| !v.is_empty()),
            aggregation_key: row.aggregation_key.clone().filter(|v| !v.is_empty()),
            video_fps_x100: hot.video_fps_x100,
            video_codec: hot.video_codec,
            video_log_profile: hot.video_log_profile,
            video_bitrate_kbps: hot.video_bitrate_kbps,
            video_audio_channels: hot.video_audio_channels,
            video_flags: hot.video_flags,
            video_bookmark_count: 0,
            video_start_timecode: hot.video_start_timecode,
            traits_ext: 0,
        };
        if s.font_family.is_none()
            && s.font_subfamily.is_none()
            && s.font_style_cls.is_none()
            && s.font_license.is_none()
            && s.font_cjk_mask == 0
            && !s.font_activated
            && s.audio_bpm.is_none()
            && s.audio_key.is_none()
            && s.audio_lufs.is_none()
            && s.audio_ucs_cat.is_none()
            && s.mesh_triangles.is_none()
            && s.pbr_slots_mask == 0
            && s.aigc_arch.is_none()
            && s.page_count.is_none()
            && s.code_lang.is_none()
            && s.aggregation_key.is_none()
            && s.video_fps_x100.is_none()
            && s.video_codec.is_none()
            && s.video_log_profile.is_none()
            && s.video_bitrate_kbps.is_none()
            && s.video_audio_channels == 0
            && s.video_flags == 0
            && s.video_bookmark_count == 0
            && s.video_start_timecode.is_none()
            && s.traits_ext == 0
        {
            None
        } else {
            Some(Box::new(s))
        }
    }
}

/// Fail-closed item privacy bitmask flags (propagated down from folder hierarchy + asset overrides).
pub const PRIVACY_NO_AI_INDEX: u8 = 1 << 0; // 1 = NO_AI_INDEX
pub const PRIVACY_NO_MCP: u8 = 1 << 1;      // 2 = NO_MCP
pub const PRIVACY_NO_CLOUD_AI: u8 = 1 << 2; // 4 = NO_CLOUD_AI

/// Lightweight hot-path EXIF summary kept in memory behind `Option<Box<ExifSummary>>`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExifSummary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub camera: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lens: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub iso: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub aperture: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub focal_length: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shutter_sec: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub taken_at_ms: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orientation: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub color_space: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gps_lat: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gps_lon: Option<f64>,
}

impl ExifSummary {
    pub fn is_empty(&self) -> bool {
        self.camera.is_none()
            && self.lens.is_none()
            && self.iso.is_none()
            && self.aperture.is_none()
            && self.focal_length.is_none()
            && self.shutter_sec.is_none()
            && self.taken_at_ms.is_none()
            && self.orientation.is_none()
            && self.color_space.is_none()
            && self.gps_lat.is_none()
            && self.gps_lon.is_none()
    }

    pub fn from_store_row(row: &trove_store::AssetExifRow) -> Option<Box<Self>> {
        let s = Self {
            camera: row.camera.clone().filter(|v| !v.is_empty()),
            lens: row.lens.clone().filter(|v| !v.is_empty()),
            iso: row.iso,
            aperture: row.aperture,
            focal_length: row.focal_length,
            shutter_sec: row.shutter_sec,
            taken_at_ms: row.taken_at_ms,
            orientation: row
                .orientation
                .and_then(|v| u16::try_from(v).ok())
                .filter(|&v| (1..=8).contains(&v)),
            color_space: row.color_space.clone().filter(|v| !v.is_empty()),
            gps_lat: row.gps_lat,
            gps_lon: row.gps_lon,
        };
        if s.is_empty() {
            None
        } else {
            Some(Box::new(s))
        }
    }
}

/// Lightweight hot-path AI generation metadata kept in memory behind `Option<Box<AiMetaSummary>>`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AiMetaSummary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub generator: Option<String>,
    pub prompt: String,
    pub negative_prompt: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_hash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sampler: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scheduler: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub seed: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub steps: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cfg_scale: Option<f64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub loras: Vec<String>,
}

fn parse_loras_json(raw: Option<&str>) -> Vec<String> {
    raw.map(str::trim)
        .filter(|s| !s.is_empty() && *s != "[]")
        .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok())
        .unwrap_or_default()
}

impl AiMetaSummary {
    pub fn is_empty(&self) -> bool {
        self.generator.is_none()
            && self.prompt.is_empty()
            && self.negative_prompt.is_empty()
            && self.model_name.is_none()
            && self.model_hash.is_none()
            && self.sampler.is_none()
            && self.scheduler.is_none()
            && self.seed.is_none()
            && self.steps.is_none()
            && self.cfg_scale.is_none()
            && self.loras.is_empty()
    }

    pub fn from_store_summary(row: &trove_store::AssetAiMetaSummary) -> Option<Box<Self>> {
        let s = Self {
            generator: row.generator.clone().filter(|v| !v.is_empty()),
            prompt: row.prompt.clone(),
            negative_prompt: row.negative_prompt.clone(),
            model_name: row.model_name.clone().filter(|v| !v.is_empty()),
            model_hash: row.model_hash.clone().filter(|v| !v.is_empty()),
            sampler: row.sampler.clone().filter(|v| !v.is_empty()),
            scheduler: row.scheduler.clone().filter(|v| !v.is_empty()),
            seed: row.seed.clone().filter(|v| !v.is_empty()),
            steps: row.steps,
            cfg_scale: row.cfg_scale,
            loras: parse_loras_json(row.loras_json.as_deref()),
        };
        if s.is_empty() {
            None
        } else {
            Some(Box::new(s))
        }
    }

    pub fn from_store_row(row: &trove_store::AssetAiMetaRow) -> Option<Box<Self>> {
        let s = Self {
            generator: row.generator.clone().filter(|v| !v.is_empty()),
            prompt: row.prompt.clone(),
            negative_prompt: row.negative_prompt.clone(),
            model_name: row.model_name.clone().filter(|v| !v.is_empty()),
            model_hash: row.model_hash.clone().filter(|v| !v.is_empty()),
            sampler: row.sampler.clone().filter(|v| !v.is_empty()),
            scheduler: row.scheduler.clone().filter(|v| !v.is_empty()),
            seed: row.seed.clone().filter(|v| !v.is_empty()),
            steps: row.steps,
            cfg_scale: row.cfg_scale,
            loras: parse_loras_json(row.loras_json.as_deref()),
        };
        if s.is_empty() {
            None
        } else {
            Some(Box::new(s))
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawPalette {
    color: Option<Value>,
    ratio: Option<Value>,
    #[serde(rename = "$$hashKey")]
    hash_key: Option<Value>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawItemMeta {
    id: Option<String>,
    name: Option<Value>,
    ext: Option<Value>,
    width: Option<Value>,
    height: Option<Value>,
    size: Option<Value>,
    btime: Option<Value>,
    mtime: Option<Value>,
    star: Option<Value>,
    duration: Option<Value>,
    is_deleted: Option<bool>,
    no_thumbnail: Option<bool>,
    url: Option<Value>,
    annotation: Option<Value>,
    tags: Option<Value>,
    folders: Option<Value>,
    palettes: Option<Vec<RawPalette>>,
}

#[derive(Debug, Clone, Deserialize)]
struct FastPaletteEntry {
    color: [u8; 3],
    #[serde(default)]
    ratio: f64,
}

/// Zero-allocation fast byte parser for standard palette JSON arrays:
/// `[{"color":[r,g,b],"ratio":f}, ...]` -> compact 6-byte `([u8; 3], u16)` entries (`ratio * 100`).
fn fast_parse_palettes_json(raw: &str) -> Option<Box<[([u8; 3], u16)]>> {
    let bytes = raw.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let skip_ws = |idx: &mut usize| {
        while *idx < len && bytes[*idx].is_ascii_whitespace() {
            *idx += 1;
        }
    };
    let parse_u8 = |idx: &mut usize| -> Option<u8> {
        skip_ws(idx);
        let start = *idx;
        let mut val: u16 = 0;
        while *idx < len && bytes[*idx].is_ascii_digit() {
            val = val * 10 + (bytes[*idx] - b'0') as u16;
            if val > 255 {
                return None;
            }
            *idx += 1;
        }
        if *idx == start {
            return None;
        }
        Some(val as u8)
    };
    let parse_f64 = |idx: &mut usize| -> Option<f64> {
        skip_ws(idx);
        let start = *idx;
        while *idx < len
            && matches!(
                bytes[*idx],
                b'0'..=b'9' | b'.' | b'-' | b'+' | b'e' | b'E'
            )
        {
            *idx += 1;
        }
        if *idx == start {
            return None;
        }
        raw[start..*idx].parse::<f64>().ok()
    };

    skip_ws(&mut i);
    if i >= len || bytes[i] != b'[' {
        return None;
    }
    i += 1;
    let mut stack_buf = [([0u8; 3], 0u16); 8];
    let mut stack_len = 0usize;
    let mut heap_out: Option<Vec<([u8; 3], u16)>> = None;
    loop {
        skip_ws(&mut i);
        if i >= len {
            return None;
        }
        if bytes[i] == b']' {
            i += 1;
            skip_ws(&mut i);
            return if i == len {
                Some(match heap_out {
                    Some(v) => v.into_boxed_slice(),
                    None => Box::from(&stack_buf[..stack_len]),
                })
            } else {
                None
            };
        }
        if stack_len > 0 || heap_out.is_some() {
            if bytes[i] != b',' {
                return None;
            }
            i += 1;
            skip_ws(&mut i);
        }
        if i >= len || bytes[i] != b'{' {
            return None;
        }
        i += 1;
        let mut rgb: Option<[u8; 3]> = None;
        let mut ratio: f64 = 0.0;
        loop {
            skip_ws(&mut i);
            if i >= len {
                return None;
            }
            if bytes[i] == b'}' {
                i += 1;
                break;
            }
            if bytes[i] == b',' {
                i += 1;
                skip_ws(&mut i);
            }
            if i >= len || bytes[i] != b'"' {
                return None;
            }
            i += 1;
            let kstart = i;
            while i < len && bytes[i] != b'"' {
                if bytes[i] == b'\\' {
                    return None;
                }
                i += 1;
            }
            if i >= len {
                return None;
            }
            let key = &raw[kstart..i];
            i += 1;
            skip_ws(&mut i);
            if i >= len || bytes[i] != b':' {
                return None;
            }
            i += 1;
            skip_ws(&mut i);
            match key {
                "color" => {
                    if i >= len || bytes[i] != b'[' {
                        return None;
                    }
                    i += 1;
                    let r = parse_u8(&mut i)?;
                    skip_ws(&mut i);
                    if i >= len || bytes[i] != b',' {
                        return None;
                    }
                    i += 1;
                    let g = parse_u8(&mut i)?;
                    skip_ws(&mut i);
                    if i >= len || bytes[i] != b',' {
                        return None;
                    }
                    i += 1;
                    let b = parse_u8(&mut i)?;
                    skip_ws(&mut i);
                    if i >= len || bytes[i] != b']' {
                        return None;
                    }
                    i += 1;
                    rgb = Some([r, g, b]);
                }
                "ratio" => {
                    ratio = parse_f64(&mut i)?;
                }
                _ => return None,
            }
        }
        let c = rgb?;
        let r16 = palette_ratio_to_u16(ratio);
        if let Some(ref mut v) = heap_out {
            v.push((c, r16));
        } else if stack_len < stack_buf.len() {
            stack_buf[stack_len] = (c, r16);
            stack_len += 1;
        } else {
            let mut v = Vec::with_capacity(16);
            v.extend_from_slice(&stack_buf);
            v.push((c, r16));
            heap_out = Some(v);
        }
    }
}

fn parse_store_palettes(
    dominant_rgb: Option<i64>,
    palettes_json: Option<&str>,
) -> (Box<[([u8; 3], u16)]>, Option<[u8; 3]>) {
    let mut palettes_box: Option<Box<[([u8; 3], u16)]>> = None;
    if let Some(raw) = palettes_json.map(str::trim).filter(|s| !s.is_empty() && *s != "[]") {
        if let Some(fast_box) = fast_parse_palettes_json(raw) {
            palettes_box = Some(fast_box);
        } else if let Ok(fast) = serde_json::from_str::<Vec<FastPaletteEntry>>(raw) {
            let mut v = Vec::with_capacity(fast.len());
            for p in fast {
                v.push((p.color, palette_ratio_to_u16(p.ratio)));
            }
            palettes_box = Some(v.into_boxed_slice());
        } else if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(raw) {
            let mut v = Vec::with_capacity(arr.len());
            for entry in arr {
                if let Some(rgb) = entry.get("color").and_then(value_to_rgb) {
                    let ratio = entry.get("ratio").and_then(|v| v.as_f64()).unwrap_or(0.0);
                    v.push((rgb, palette_ratio_to_u16(ratio)));
                }
            }
            palettes_box = Some(v.into_boxed_slice());
        }
    }
    let palettes = palettes_box.unwrap_or_default();
    let first = dominant_rgb
        .filter(|&v| v >= 0)
        .map(|v| {
            [
                ((v >> 16) & 0xFF) as u8,
                ((v >> 8) & 0xFF) as u8,
                (v & 0xFF) as u8,
            ]
        })
        .or_else(|| palettes.first().map(|p| p.0));
    if palettes.is_empty() {
        if let Some(c) = first {
            return (Box::from([(c, 10_000u16)]), first);
        }
    }
    (palettes, first)
}

#[derive(Debug)]
pub struct ItemRecord {
    pub order_pos: usize,
    /// Deterministic non-zero 64-bit stable UID for zero-rebind Metal/FFI v4 & delta sync.
    pub item_uid: u64,
    pub id: String,
    pub name: String,
    /// Lowercased `name` stored ONLY when `name` contains uppercase chars (0 heap bytes otherwise).
    name_lower_override: ThinStr,
    /// 4-byte lock-free interned original-case extension (0 heap bytes per item).
    pub ext: InternedStr,
    /// 4-byte lock-free interned lowercase extension (0 heap bytes per item).
    pub ext_lower: InternedStr,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub px: f64,
    pub size: Option<i64>,
    pub btime: Option<i64>,
    /// Compact `mtime` (`i64::MIN` sentinel denotes `None`, saves 8 bytes vs `Option<i64>`).
    pub mtime: i64,
    /// Compact 1-byte lossless star rating (`u8::MAX` = `None`, `0..=5` = `Some(v)`).
    pub star: CompactStar,
    pub duration: Option<f32>,
    pub url: ThinStr,
    pub annotation: ThinStr,
    pub tags: Vec<String>,
    pub folders: Vec<String>,
    pub people: Vec<String>,
    /// Compact 6-byte-per-entry palette `(rgb, ratio_x100)` (down from 16 B/entry).
    pub palettes: Box<[([u8; 3], u16)]>,
    pub exif: Option<Box<ExifSummary>>,
    pub ai_meta: Option<Box<AiMetaSummary>>,
    /// Sparse Schema v3 domain metadata (`None` = 0 heap bytes for plain bitmaps).
    pub domain_meta: Option<Box<DomainMetaSummary>>,
    /// For `EagleLegacy` (or missing `ManagedV1`/`InPlace` assets), holds the item directory;
    /// left empty (`0` heap bytes!) when `original.is_some()` on `ManagedV1`/`InPlace` and
    /// derived on demand via `dir_path()`.
    pub dir: PathBuf,
    pub thumb: Option<PathBuf>,
    pub original: Option<PathBuf>,
    pub thumb_mtime_ns: i64,
    pub first_palette_color: Option<[u8; 3]>,
    pub thumb_max_dim: u16,
    /// Native triage state: 0 = unflagged, 1 = pick, 2 = reject.
    pub triage: u8,
    pub is_deleted: bool,
    pub no_thumbnail: bool,
    pub has_hashkey_leak: bool,
    /// Asset-own privacy bitmask before folder inheritance (`1=NO_AI_INDEX, 2=NO_MCP, 4=NO_CLOUD_AI`).
    pub base_privacy_flags: u8,
    /// Effective fail-closed privacy bitmask (`base_privacy_flags | inherited folder restrictions`).
    pub privacy_flags: u8,
    /// Low 32 bits of `AssetTraits(u64)` (bits `0..=6` identical to v0.8.0 `MEDIA_FLAG_*`).
    pub media_flags: u32,
    /// High 32 bits (`32..=63`) of `AssetTraits(u64)`.
    pub traits_hi: u32,
    /// True animation frame count (`1` for static images).
    pub frame_count: u16,
    /// Compound bundle member count (`0` for non-compound assets).
    pub compound_count: u16,
    /// Packed wire byte: `bits 0..=3` = `AssetDomain`, `bits 4..=5` = `AssetRepresentation`.
    pub domain_repr: u8,
    /// Packed wire byte: `bits 0..=3` = `CardGrammar`, `bits 4..=7` = `CompoundKind`.
    pub grammar_compound: u8,
    /// Fine-grained `AssetSubtype` (`0..=48`).
    pub subtype: u8,
    /// Compound bundling policy (`0=auto, 1=locked, 2=split_exempt`).
    pub bundle_policy: u8,
    /// Visual focal point `0..=255` normalized `[0.0..1.0]` (`128` = center).
    pub focal_x: u8,
    pub focal_y: u8,
    /// Quarter-turn persisted rotation (`0..=3` -> 0/90/180/270 deg).
    pub rotation_q: u8,
    pub(crate) brief_json_cache: OnceLock<Box<Box<str>>>,
}

// Compile-time redline: `ItemRecord` MUST stay strictly 424 bytes so 500k records remain <= 212 MiB.
const _: () = assert!(std::mem::size_of::<ItemRecord>() == 424);

impl ItemRecord {
    /// Zero-heap-allocation placeholder used to pre-allocate disjoint `&mut [ItemRecord]`
    /// slices for safe parallel cold-load filling without doubling peak RSS.
    #[inline]
    pub(crate) fn placeholder() -> Self {
        Self {
            order_pos: 0,
            item_uid: 0,
            id: String::new(),
            name: String::new(),
            name_lower_override: ThinStr::EMPTY,
            ext: InternedStr::EMPTY,
            ext_lower: InternedStr::EMPTY,
            width: None,
            height: None,
            px: 0.0,
            size: None,
            btime: None,
            mtime: i64::MIN,
            star: CompactStar::NONE,
            duration: None,
            url: ThinStr::EMPTY,
            annotation: ThinStr::EMPTY,
            tags: Vec::new(),
            folders: Vec::new(),
            people: Vec::new(),
            palettes: Box::default(),
            exif: None,
            ai_meta: None,
            domain_meta: None,
            dir: PathBuf::new(),
            thumb: None,
            original: None,
            thumb_mtime_ns: 0,
            first_palette_color: None,
            thumb_max_dim: 0,
            triage: 0,
            is_deleted: false,
            no_thumbnail: false,
            has_hashkey_leak: false,
            base_privacy_flags: 0,
            privacy_flags: 0,
            media_flags: 0,
            traits_hi: 0,
            frame_count: 1,
            compound_count: 0,
            domain_repr: 0,
            grammar_compound: 0,
            subtype: 0,
            bundle_policy: 0,
            focal_x: 128,
            focal_y: 128,
            rotation_q: 0,
            brief_json_cache: OnceLock::new(),
        }
    }

    /// Apply persisted Schema v3 taxonomy/compound columns onto this record.
    #[inline]
    pub fn apply_v3_ext(&mut self, v3: &trove_store::AssetV3ExtRow) {
        self.domain_repr = pack_domain_repr(
            AssetDomain::from_u8(v3.domain),
            AssetRepresentation::from_u8(v3.representation),
        );
        self.grammar_compound = pack_grammar_compound(
            CardGrammar::from_u8(v3.card_grammar),
            CompoundKind::from_u8(v3.compound_kind),
        );
        self.subtype = v3.subtype;
        self.compound_count = v3.compound_count;
        self.bundle_policy = v3.bundle_policy;
        self.media_flags |= (v3.traits & 0xFFFF_FFFF) as u32;
        self.traits_hi |= (v3.traits >> 32) as u32;
        self.brief_json_cache = OnceLock::new();
    }

    /// Resolve effective `(domain, representation, subtype, card_grammar, compound_kind)`.
    /// When `domain == 0` (legacy `.library`, unprobed v2 row, or `Scale500kStressProbe`),
    /// lazily falls back O(1) to `trove_types::classify_ext_v3(ext_lower)`.
    #[inline]
    pub fn effective_taxonomy(
        &self,
    ) -> (
        AssetDomain,
        AssetRepresentation,
        AssetSubtype,
        CardGrammar,
        CompoundKind,
    ) {
        let (cls, kind) = self.resolve_classification(|| classify_ext_v3(self.ext_lower.as_str()));
        (cls.domain, cls.representation, cls.subtype, cls.card_grammar, kind)
    }

    #[inline]
    fn resolve_classification(&self, defaults: impl FnOnce() -> ExtClassificationV3) -> (ExtClassificationV3, CompoundKind) {
        let (domain, representation) = unpack_domain_repr(self.domain_repr);
        let (card_grammar, kind) = unpack_grammar_compound(self.grammar_compound);
        if domain != AssetDomain::Unknown {
            return (ExtClassificationV3 {
                domain, representation, card_grammar,
                subtype: AssetSubtype::from_u8(self.subtype),
                default_traits: 0,
            }, kind);
        }
        let mut cls = defaults();
        if representation != AssetRepresentation::Atomic {
            cls.representation = representation;
        }
        if card_grammar != CardGrammar::VisualCanvas {
            cls.card_grammar = card_grammar;
        }
        (cls, kind)
    }

    /// Resolve schema overrides, format defaults and per-asset flags together.
    #[inline]
    pub(crate) fn card_traits(&self, format: CardFormat) -> (u8, u8, u64, bool) {
        let (cls, kind) = self.resolve_classification(|| format.defaults);
        let traits = self.traits_for(cls, self.media_flags_for(format.raw));
        (
            pack_domain_repr(cls.domain, cls.representation),
            pack_grammar_compound(cls.card_grammar, kind),
            traits,
            self.has_no_file() && cls.representation != AssetRepresentation::Virtual,
        )
    }

    #[inline]
    pub fn effective_domain(&self) -> AssetDomain {
        self.effective_taxonomy().0
    }

    #[inline]
    pub fn effective_representation(&self) -> AssetRepresentation {
        self.effective_taxonomy().1
    }

    #[inline]
    pub fn effective_subtype(&self) -> AssetSubtype {
        self.effective_taxonomy().2
    }

    #[inline]
    pub fn effective_card_grammar(&self) -> CardGrammar {
        self.effective_taxonomy().3
    }

    #[inline]
    pub fn effective_compound_kind(&self) -> CompoundKind {
        self.effective_taxonomy().4
    }

    #[inline]
    pub fn effective_domain_repr(&self) -> u8 {
        let (d, r, _, _, _) = self.effective_taxonomy();
        pack_domain_repr(d, r)
    }

    #[inline]
    pub fn effective_grammar_compound(&self) -> u8 {
        let (_, _, _, g, c) = self.effective_taxonomy();
        pack_grammar_compound(g, c)
    }

    #[inline]
    pub fn is_virtual(&self) -> bool {
        self.effective_representation() == AssetRepresentation::Virtual
    }

    /// True iff this record represents a file-backed asset whose original file is missing.
    /// Virtual/inline assets (`AssetRepresentation::Virtual`) never have an on-disk original file
    /// and therefore MUST NEVER be flagged as missing.
    #[inline]
    pub fn is_missing(&self) -> bool {
        self.has_no_file() && !self.is_virtual()
    }

    #[inline]
    fn has_no_file(&self) -> bool {
        self.original.is_none() && !self.ext.is_empty()
    }

    /// Full effective 64-bit `AssetTraits` mask (low 32 bits match `effective_media_flags()`).
    #[inline]
    pub fn effective_traits(&self) -> u64 {
        let (cls, _) = self.resolve_classification(|| classify_ext_v3(self.ext_lower.as_str()));
        self.traits_for(cls, self.effective_media_flags())
    }

    #[inline]
    fn traits_for(&self, cls: ExtClassificationV3, flags: u32) -> u64 {
        let mut t = u64::from(flags) | (u64::from(self.traits_hi) << 32) | cls.default_traits;
        if self.compound_count > 1 || cls.representation == AssetRepresentation::Compound {
            t |= trait_bits::IS_COMPOUND;
        }
        if cls.representation == AssetRepresentation::Virtual {
            t |= trait_bits::IS_VIRTUAL;
        }
        t
    }

    /// Sparse Schema v4 extension traits (`AssetTraitsExt`, 64 extra bits, 0 bytes on `ItemRecord`).
    #[inline]
    pub fn effective_traits_ext(&self) -> AssetTraitsExt {
        AssetTraitsExt::new(self.domain_meta.as_deref().map_or(0, |d| d.traits_ext))
    }

    #[inline]
    pub fn has_trait_ext(&self, mask: u64) -> bool {
        self.effective_traits_ext().contains(mask)
    }

    /// Set Schema v4 extension traits without allocating `DomainMetaSummary` when `ext` is empty.
    #[inline]
    pub fn set_traits_ext(&mut self, ext: AssetTraitsExt) {
        if let Some(ref mut dm) = self.domain_meta {
            dm.traits_ext = ext.bits();
        } else if !ext.is_empty() {
            let mut dm = DomainMetaSummary::default();
            dm.traits_ext = ext.bits();
            self.domain_meta = Some(Box::new(dm));
        }
    }

    #[inline]
    pub fn add_trait_ext(&mut self, mask: u64) {
        if mask == 0 {
            return;
        }
        let cur = self.effective_traits_ext();
        self.set_traits_ext(cur.with(mask));
    }

    #[inline]
    pub fn remove_trait_ext(&mut self, mask: u64) {
        if let Some(ref mut dm) = self.domain_meta {
            dm.traits_ext &= !mask;
        }
    }

    #[inline]
    pub fn apply_v2_ext(&mut self, v2: &trove_store::AssetV2ExtRow) {
        self.media_flags |= v2.media_flags;
        self.frame_count = v2.frame_count.clamp(1, u16::MAX as u32) as u16;
        if let Some(fx) = v2.focal_x {
            self.focal_x = (fx.clamp(0.0, 1.0) * 255.0).round() as u8;
        }
        if let Some(fy) = v2.focal_y {
            self.focal_y = (fy.clamp(0.0, 1.0) * 255.0).round() as u8;
        }
        self.rotation_q = (((v2.rotation_deg % 360) + 360) % 360 / 90) as u8;
        if self.frame_count > 1 {
            self.media_flags |= MEDIA_FLAG_ANIMATED;
        }
    }

    #[inline]
    pub fn effective_media_flags(&self) -> u32 {
        self.media_flags_for(trove_types::format_key_lower(self.ext_lower.as_str()) == "raw")
    }

    #[inline]
    fn media_flags_for(&self, raw: bool) -> u32 {
        let mut f = self.media_flags;
        if self.frame_count > 1 {
            f |= MEDIA_FLAG_ANIMATED;
        }
        if raw {
            f |= MEDIA_FLAG_RAW;
        }
        if let Some(ref ex) = self.exif {
            if ex.gps_lat.is_some() && ex.gps_lon.is_some() {
                f |= MEDIA_FLAG_HAS_GPS;
            }
            if let Some(ref cs) = ex.color_space {
                let low = cs.to_ascii_lowercase();
                if low.contains("p3") || low.contains("adobe") || low.contains("2020") {
                    f |= MEDIA_FLAG_WIDE_GAMUT;
                }
                if low.contains("hdr") || low.contains("pq") || low.contains("hlg") || low.contains("2100") {
                    f |= MEDIA_FLAG_HDR;
                }
            }
        }
        if self.ai_meta.is_some() {
            f |= MEDIA_FLAG_HAS_AI;
        }
        f
    }

    #[inline]
    pub fn name_lower(&self) -> &str {
        if self.name_lower_override.is_empty() {
            &self.name
        } else {
            self.name_lower_override.as_str()
        }
    }

    #[inline]
    pub fn set_name_and_lower(&mut self, new_name: String) {
        self.name_lower_override = ThinStr::lower_override(&new_name);
        self.name = new_name;
    }

    #[inline]
    pub fn mtime_opt(&self) -> Option<i64> {
        if self.mtime == i64::MIN {
            None
        } else {
            Some(self.mtime)
        }
    }

    /// Resolve parent directory on demand without duplicating `PathBuf` heap storage.
    #[inline]
    pub fn dir_path(&self) -> Option<&Path> {
        if !self.dir.as_os_str().is_empty() {
            Some(self.dir.as_path())
        } else {
            self.original.as_deref().and_then(Path::parent)
        }
    }

    #[inline]
    pub fn no_ai_index(&self) -> bool {
        (self.privacy_flags & PRIVACY_NO_AI_INDEX) != 0
    }

    #[inline]
    pub fn no_mcp(&self) -> bool {
        (self.privacy_flags & PRIVACY_NO_MCP) != 0
    }

    #[inline]
    pub fn no_cloud_ai(&self) -> bool {
        (self.privacy_flags & PRIVACY_NO_CLOUD_AI) != 0
    }

    /// Zero-allocation streaming free-text match against all searchable fields
    /// (replaces permanent `search_blob_cache` 60–150 MiB memory leak!).
    pub fn matches_free_text_term(&self, term_lower: &str) -> bool {
        if term_lower.is_empty() {
            return true;
        }
        if self.name_lower().contains(term_lower) {
            return true;
        }
        if !self.annotation.is_empty() && contains_ignore_case(self.annotation.as_str(), term_lower) {
            return true;
        }
        if !self.url.is_empty() && contains_ignore_case(self.url.as_str(), term_lower) {
            return true;
        }
        for t in &self.tags {
            if contains_ignore_case(t, term_lower) {
                return true;
            }
        }
        if let Some(ref ai) = self.ai_meta {
            if !ai.prompt.is_empty() && contains_ignore_case(&ai.prompt, term_lower) {
                return true;
            }
            if !ai.negative_prompt.is_empty()
                && contains_ignore_case(&ai.negative_prompt, term_lower)
            {
                return true;
            }
            if let Some(ref model) = ai.model_name {
                if contains_ignore_case(model, term_lower) {
                    return true;
                }
            }
            if let Some(ref gen) = ai.generator {
                if contains_ignore_case(gen, term_lower) {
                    return true;
                }
            }
            if let Some(ref seed) = ai.seed {
                if contains_ignore_case(seed, term_lower) {
                    return true;
                }
            }
            if let Some(ref sampler) = ai.sampler {
                if contains_ignore_case(sampler, term_lower) {
                    return true;
                }
            }
            for lora in &ai.loras {
                if contains_ignore_case(lora, term_lower) {
                    return true;
                }
            }
        }
        if let Some(ref ex) = self.exif {
            if let Some(ref cam) = ex.camera {
                if contains_ignore_case(cam, term_lower) {
                    return true;
                }
            }
            if let Some(ref lens) = ex.lens {
                if contains_ignore_case(lens, term_lower) {
                    return true;
                }
            }
        }
        false
    }

    pub fn brief_json(&self) -> &str {
        self.brief_json_cache
            .get_or_init(|| {
                let pal = self.first_palette_color.map(|c| vec![c[0], c[1], c[2]]);
                let missing = self.is_missing();
                let (dom, repr, _sub, _gram, ckind) = self.effective_taxonomy();
                let traits_bits = self.effective_traits();
                let path_s = self
                    .original
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned());
                let dir_s = self
                    .dir_path()
                    .map(|p| p.to_string_lossy().into_owned());
                let obj = BriefPayload {
                    id: &self.id,
                    name: &self.name,
                    ext: &self.ext,
                    width: self.width.map(|v| {
                        if v.fract() == 0.0 && v >= 0.0 && v <= i64::MAX as f64 {
                            json!(v as i64)
                        } else {
                            json!(v)
                        }
                    }),
                    height: self.height.map(|v| {
                        if v.fract() == 0.0 && v >= 0.0 && v <= i64::MAX as f64 {
                            json!(v as i64)
                        } else {
                            json!(v)
                        }
                    }),
                    size: self.size,
                    tags: &self.tags,
                    folders: &self.folders,
                    people: &self.people,
                    btime: self.btime,
                    mtime: self.mtime_opt(),
                    star: self.star.get(),
                    triage: self.triage,
                    privacy_flags: self.privacy_flags,
                    is_deleted: self.is_deleted,
                    url: self.url.as_str(),
                    annotation: self.annotation.as_str(),
                    has_thumb: self.thumb.is_some(),
                    no_thumbnail: self.no_thumbnail,
                    palette: pal,
                    duration: self.duration.map(f64::from),
                    missing,
                    path: path_s,
                    dir: dir_s,
                    domain: dom.key(),
                    representation: repr.key(),
                    compound_kind: (ckind != CompoundKind::None).then(|| ckind.key()),
                    member_count: self.compound_count,
                    traits_bits,
                };
                let s = serde_json::to_string(&obj).unwrap_or_else(|_| "{}".into());
                Box::new(s.into_boxed_str())
            })
            .as_ref()
    }

    pub fn brief_value(&self) -> Value {
        serde_json::from_str(self.brief_json()).unwrap_or(Value::Null)
    }

    /// Build an Eagle-compatible metadata JSON object directly from an in-memory `ItemRecord`
    /// (used for `ManagedV1` / `InPlace` libraries that have no per-item `metadata.json`).
    pub fn to_raw_meta_value(&self) -> Value {
        let pals: Vec<Value> = self
            .palettes
            .iter()
            .map(|&(c, r16)| json!({"color": [c[0], c[1], c[2]], "ratio": palette_ratio_from_u16(r16)}))
            .collect();
        let mut obj = serde_json::Map::new();
        obj.insert("id".into(), json!(self.id));
        obj.insert("name".into(), json!(self.name));
        obj.insert("ext".into(), json!(self.ext));
        if let Some(w) = self.width {
            obj.insert("width".into(), json!(w));
        }
        if let Some(h) = self.height {
            obj.insert("height".into(), json!(h));
        }
        if let Some(sz) = self.size {
            obj.insert("size".into(), json!(sz));
        }
        if let Some(bt) = self.btime {
            obj.insert("btime".into(), json!(bt));
        }
        if let Some(mt) = self.mtime_opt() {
            obj.insert("mtime".into(), json!(mt));
            obj.insert("modificationTime".into(), json!(mt));
        }
        if let Some(st) = self.star.get() {
            obj.insert("star".into(), json!(st));
        }
        obj.insert("triage".into(), json!(self.triage));
        obj.insert("privacyFlags".into(), json!(self.privacy_flags));
        if let Some(dur) = self.duration {
            obj.insert("duration".into(), json!(f64::from(dur)));
        }
        obj.insert("isDeleted".into(), json!(self.is_deleted));
        obj.insert("noThumbnail".into(), json!(self.no_thumbnail));
        obj.insert("url".into(), json!(self.url.as_str()));
        obj.insert("annotation".into(), json!(self.annotation.as_str()));
        obj.insert("tags".into(), json!(self.tags));
        obj.insert("folders".into(), json!(self.folders));
        obj.insert("palettes".into(), Value::Array(pals));
        if let Some(ref ex) = self.exif {
            if let Ok(v) = serde_json::to_value(ex.as_ref()) {
                obj.insert("exif".into(), v);
            }
        }
        if let Some(ref ai) = self.ai_meta {
            if let Ok(v) = serde_json::to_value(ai.as_ref()) {
                obj.insert("aiMeta".into(), v);
            }
        }
        Value::Object(obj)
    }

    /// Project a `trove_store::AssetRow` and its relational tags/folders/people into an
    /// in-memory `ItemRecord` with ZERO filesystem `stat`/`lstat` syscalls.
    pub fn from_store_row(
        order_pos: usize,
        lib_root: &Path,
        media_root: &Path,
        row: &trove_store::AssetRow,
        folders: Vec<String>,
        tags: Vec<String>,
        people: Vec<String>,
    ) -> Self {
        Self::from_store_row_ex(
            order_pos,
            lib_root,
            media_root,
            None,
            None,
            row,
            folders,
            tags,
            people,
            None,
            None,
        )
    }

    #[inline]
    #[allow(clippy::too_many_arguments)]
    fn from_store_row_inner<'a>(
        order_pos: usize,
        lib_root_str: &str,
        media_root_str: &str,
        catalog_path: Option<&Path>,
        resolve_ip_root: impl Fn(&str) -> Option<Cow<'a, str>>,
        row: &trove_store::read::AssetRowRef<'_>,
        folders: Vec<String>,
        tags: Vec<String>,
        people: Vec<String>,
        exif: Option<Box<ExifSummary>>,
        ai_meta: Option<Box<AiMetaSummary>>,
    ) -> Self {
        let name_lower_override = ThinStr::lower_override(row.name);
        let ext_lower = InternedStr::intern_lower(row.ext);
        let px = match (row.width, row.height) {
            (Some(w), Some(h)) => (w * h).max(0.0),
            _ => 0.0,
        };
        let (palettes, first_palette_color) =
            parse_store_palettes(row.dominant_rgb, row.palettes_json);

        let rel_trimmed = row.rel_path.trim().trim_start_matches('/');
        let original = if row.is_missing || rel_trimmed.is_empty() {
            None
        } else if rel_trimmed.starts_with(trove_store::APPLE_PHOTOS_URI_PREFIX) {
            Some(PathBuf::from(rel_trimmed))
        } else if rel_trimmed.starts_with(trove_store::STATE_ATTACHMENTS_PREFIX) {
            catalog_path.and_then(|cp| trove_store::resolve_state_attachment_path(cp, rel_trimmed))
        } else if row.root_id == "virtual" {
            None
        } else if row.root_id == "managed" {
            Some(join_exact_path(media_root_str, rel_trimmed))
        } else if let Some(root_str) = resolve_ip_root(row.root_id) {
            Some(join_exact_path(root_str.as_ref(), rel_trimmed))
        } else {
            Some(join_exact_path(lib_root_str, rel_trimmed))
        };

        let thumb = row
            .thumb_rel_path
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|tr| {
                let rel = tr.trim_start_matches('/');
                if rel.starts_with(trove_store::STATE_ATTACHMENTS_PREFIX) {
                    catalog_path.and_then(|cp| trove_store::resolve_state_attachment_path(cp, rel))
                } else if rel.starts_with("attachments/") || rel.starts_with("media/") {
                    Some(join_exact_path(lib_root_str, rel))
                } else {
                    let mut p = String::with_capacity(lib_root_str.len() + 13 + rel.len());
                    p.push_str(lib_root_str.trim_end_matches('/'));
                    p.push_str("/attachments/");
                    p.push_str(rel);
                    Some(PathBuf::from(p))
                }
            });

        // Omit duplicate `dir` PathBuf allocation whenever `original.is_some()` (derived on demand via `dir_path()`).
        let dir = if original.is_some() || row.root_id == "virtual" {
            PathBuf::new()
        } else if row.root_id == "managed" {
            PathBuf::from(media_root_str)
        } else if let Some(root_str) = resolve_ip_root(row.root_id) {
            PathBuf::from(root_str.as_ref())
        } else {
            PathBuf::from(lib_root_str)
        };

        let star = CompactStar::from_opt(if row.star > 0 {
            Some(row.star.clamp(1, 5))
        } else {
            None
        });
        let triage = row.triage.clamp(0, 2) as u8;
        let base_privacy_flags = (row.ai_privacy.max(0) as u8) & 0x07;
        let no_thumbnail = thumb.is_none();

        Self {
            order_pos,
            item_uid: item_uid_for_id(row.id),
            id: row.id.to_string(),
            name: row.name.to_string(),
            name_lower_override,
            ext: InternedStr::intern(row.ext),
            ext_lower,
            width: row.width,
            height: row.height,
            px,
            size: Some(row.size_bytes.max(0)),
            btime: Some(row.btime_ms),
            mtime: row.mtime_ms,
            star,
            duration: row.duration_sec.map(|d| d as f32),
            url: ThinStr::new(row.url),
            annotation: ThinStr::new(row.annotation),
            tags,
            folders,
            people,
            palettes,
            exif,
            ai_meta,
            domain_meta: None,
            dir,
            thumb,
            original,
            thumb_mtime_ns: row.file_mtime_ns,
            first_palette_color,
            thumb_max_dim: row.thumb_max_dim.clamp(0, u16::MAX as i64) as u16,
            triage,
            is_deleted: row.is_deleted,
            no_thumbnail,
            has_hashkey_leak: false,
            base_privacy_flags,
            privacy_flags: base_privacy_flags,
            media_flags: 0,
            traits_hi: 0,
            frame_count: 1,
            compound_count: 0,
            domain_repr: 0,
            grammar_compound: 0,
            subtype: 0,
            bundle_policy: 0,
            focal_x: 128,
            focal_y: 128,
            rotation_q: 0,
            brief_json_cache: OnceLock::new(),
        }
    }

    /// Zero-copy streaming cold-load constructor from `trove_store::read::AssetRowRef`.
    /// Allocates exact capacities and avoids redundant `dir` / `meta_path` / `tags_lower` heap buffers.
    pub(crate) fn from_store_row_ref(
        order_pos: usize,
        lib_root_str: &str,
        media_root_str: &str,
        catalog_path: Option<&Path>,
        in_place_roots_str: Option<&HashMap<String, String>>,
        row: &trove_store::read::AssetRowRef<'_>,
    ) -> Self {
        Self::from_store_row_inner(
            order_pos,
            lib_root_str,
            media_root_str,
            catalog_path,
            |rid| in_place_roots_str.and_then(|m| m.get(rid)).map(|s| Cow::Borrowed(s.as_str())),
            row,
            Vec::new(),
            Vec::new(),
            Vec::new(),
            None,
            None,
        )
    }

    /// Extended zero-`stat` projection from `trove_store` supporting In-Place root maps,
    /// external `catalog.sqlite` path, EXIF summary, and AI generation metadata summary.
    #[allow(clippy::too_many_arguments)]
    pub fn from_store_row_ex(
        order_pos: usize,
        lib_root: &Path,
        media_root: &Path,
        catalog_path: Option<&Path>,
        in_place_roots: Option<&HashMap<String, PathBuf>>,
        row: &trove_store::AssetRow,
        mut folders: Vec<String>,
        mut tags: Vec<String>,
        mut people: Vec<String>,
        exif: Option<Box<ExifSummary>>,
        ai_meta: Option<Box<AiMetaSummary>>,
    ) -> Self {
        folders.shrink_to_fit();
        tags.shrink_to_fit();
        people.shrink_to_fit();
        let lib_root_str = lib_root.to_string_lossy();
        let media_root_str = media_root.to_string_lossy();
        let row_ref = trove_store::read::AssetRowRef {
            id: &row.id,
            root_id: &row.root_id,
            rel_path: &row.rel_path,
            name: &row.name,
            ext: &row.ext,
            width: row.width,
            height: row.height,
            size_bytes: row.size_bytes,
            duration_sec: row.duration_sec,
            btime_ms: row.btime_ms,
            mtime_ms: row.mtime_ms,
            file_mtime_ns: row.file_mtime_ns,
            star: row.star,
            triage: row.triage,
            is_deleted: row.is_deleted,
            is_missing: row.is_missing,
            url: &row.url,
            annotation: &row.annotation,
            dominant_rgb: row.dominant_rgb,
            palettes_json: row.palettes_json.as_deref(),
            thumb_rel_path: row.thumb_rel_path.as_deref(),
            thumb_max_dim: row.thumb_max_dim,
            ai_privacy: row.ai_privacy,
        };
        Self::from_store_row_inner(
            order_pos,
            lib_root_str.as_ref(),
            media_root_str.as_ref(),
            catalog_path,
            |rid| in_place_roots.and_then(|m| m.get(rid)).map(|p| p.to_string_lossy()),
            &row_ref,
            folders,
            tags,
            people,
            exif,
            ai_meta,
        )
    }

    pub fn to_cached(&self) -> CachedItem {
        CachedItem {
            id: self.id.clone(),
            name: self.name.clone(),
            ext: self.ext.as_str().to_string(),
            width: self.width,
            height: self.height,
            size: self.size,
            btime: self.btime,
            mtime: self.mtime_opt(),
            star: self.star.get(),
            duration: self.duration.map(f64::from),
            is_deleted: self.is_deleted,
            no_thumbnail: self.no_thumbnail,
            url: self.url.as_str().to_string(),
            annotation: self.annotation.as_str().to_string(),
            tags: self.tags.clone(),
            folders: self.folders.clone(),
            palettes: self
                .palettes
                .iter()
                .map(|&(c, r16)| (c, palette_ratio_from_u16(r16)))
                .collect(),
            first_palette_color: self.first_palette_color,
            has_hashkey_leak: self.has_hashkey_leak,
            dir: self
                .dir_path()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default(),
            meta_path: String::new(),
            thumb: self.thumb.as_ref().map(|p| p.to_string_lossy().into_owned()),
            original: self.original.as_ref().map(|p| p.to_string_lossy().into_owned()),
            thumb_max_dim: self.thumb_max_dim,
            thumb_mtime_ns: self.thumb_mtime_ns,
        }
    }

    pub(crate) fn from_cached(order_pos: usize, mut c: CachedItem) -> Self {
        let name_lower_override = ThinStr::lower_override(&c.name);
        let ext_lower = InternedStr::intern_lower(&c.ext);
        let ext = InternedStr::intern(&c.ext);
        let item_uid = item_uid_for_id(&c.id);
        c.tags.shrink_to_fit();
        c.folders.shrink_to_fit();
        let px = match (c.width, c.height) {
            (Some(w), Some(h)) => (w * h).max(0.0),
            _ => 0.0,
        };
        let palettes: Box<[([u8; 3], u16)]> = c
            .palettes
            .into_iter()
            .map(|(rgb, ratio)| (rgb, palette_ratio_to_u16(ratio)))
            .collect::<Vec<_>>()
            .into_boxed_slice();
        Self {
            order_pos,
            item_uid,
            id: c.id,
            name: c.name,
            name_lower_override,
            ext,
            ext_lower,
            width: c.width,
            height: c.height,
            px,
            size: c.size,
            btime: c.btime,
            mtime: c.mtime.unwrap_or(i64::MIN),
            star: CompactStar::from_opt(c.star),
            duration: c.duration.map(|d| d as f32),
            url: ThinStr::from_owned(c.url),
            annotation: ThinStr::from_owned(c.annotation),
            tags: c.tags,
            folders: c.folders,
            people: Vec::new(),
            palettes,
            exif: None,
            ai_meta: None,
            domain_meta: None,
            dir: PathBuf::from(c.dir),
            thumb: c.thumb.map(PathBuf::from),
            original: c.original.map(PathBuf::from),
            thumb_mtime_ns: c.thumb_mtime_ns,
            first_palette_color: c.first_palette_color,
            thumb_max_dim: c.thumb_max_dim,
            triage: 0,
            is_deleted: c.is_deleted,
            no_thumbnail: c.no_thumbnail,
            has_hashkey_leak: c.has_hashkey_leak,
            base_privacy_flags: 0,
            privacy_flags: 0,
            media_flags: 0,
            traits_hi: 0,
            frame_count: 1,
            compound_count: 0,
            domain_repr: 0,
            grammar_compound: 0,
            subtype: 0,
            bundle_policy: 0,
            focal_x: 128,
            focal_y: 128,
            rotation_q: 0,
            brief_json_cache: OnceLock::new(),
        }
    }
}

#[inline]
fn is_zero_u8(v: &u8) -> bool {
    *v == 0
}

#[inline]
fn is_zero_u16(v: &u16) -> bool {
    *v == 0
}

#[inline]
fn is_zero_u64(v: &u64) -> bool {
    *v == 0
}

#[derive(Serialize)]
struct BriefPayload<'a> {
    id: &'a str,
    name: &'a str,
    ext: &'a str,
    width: Option<Value>,
    height: Option<Value>,
    size: Option<i64>,
    tags: &'a [String],
    folders: &'a [String],
    people: &'a [String],
    btime: Option<i64>,
    mtime: Option<i64>,
    star: Option<i64>,
    #[serde(skip_serializing_if = "is_zero_u8")]
    triage: u8,
    #[serde(rename = "privacyFlags", skip_serializing_if = "is_zero_u8")]
    privacy_flags: u8,
    #[serde(rename = "isDeleted")]
    is_deleted: bool,
    url: &'a str,
    annotation: &'a str,
    #[serde(rename = "hasThumb")]
    has_thumb: bool,
    #[serde(rename = "noThumbnail")]
    no_thumbnail: bool,
    palette: Option<Vec<u8>>,
    duration: Option<f64>,
    missing: bool,
    path: Option<String>,
    dir: Option<String>,
    domain: &'static str,
    representation: &'static str,
    #[serde(rename = "compoundKind", skip_serializing_if = "Option::is_none")]
    compound_kind: Option<&'static str>,
    #[serde(rename = "memberCount", skip_serializing_if = "is_zero_u16")]
    member_count: u16,
    #[serde(rename = "traitsBits", skip_serializing_if = "is_zero_u64")]
    traits_bits: u64,
}

impl EvalItem for ItemRecord {
    fn item_name(&self) -> &str { &self.name }
    fn item_name_lower(&self) -> Option<&str> { Some(self.name_lower()) }
    fn item_url(&self) -> &str { self.url.as_str() }
    fn item_annotation(&self) -> &str { self.annotation.as_str() }
    fn item_ext(&self) -> &str { self.ext.as_str() }
    fn item_ext_lower(&self) -> Option<&str> { Some(self.ext_lower.as_str()) }
    fn item_star(&self) -> Option<i64> { self.star.get() }
    fn item_width(&self) -> f64 { self.width.unwrap_or(0.0) }
    fn item_height(&self) -> f64 { self.height.unwrap_or(0.0) }
    fn item_size(&self) -> f64 { self.size.unwrap_or(0) as f64 }
    fn item_duration(&self) -> Option<f64> { self.duration.map(f64::from) }
    fn item_btime(&self) -> Option<f64> { self.btime.map(|v| v as f64) }
    fn item_mtime(&self) -> Option<f64> { self.mtime_opt().map(|v| v as f64) }
    fn item_tags(&self) -> &[String] { &self.tags }
    fn item_tags_lower(&self) -> Option<&[String]> { None }
    fn item_folders(&self) -> &[String] { &self.folders }
    fn item_people(&self) -> &[String] { &self.people }
    fn item_palettes_compact(&self) -> Option<&[([u8; 3], u16)]> { Some(&self.palettes) }
    fn item_dominant_rgb(&self) -> Option<[u8; 3]> { self.first_palette_color }
    fn item_exif_camera(&self) -> Option<&str> {
        self.exif.as_deref().and_then(|e| e.camera.as_deref())
    }
    fn item_exif_lens(&self) -> Option<&str> {
        self.exif.as_deref().and_then(|e| e.lens.as_deref())
    }
    fn item_exif_iso(&self) -> Option<f64> {
        self.exif.as_deref().and_then(|e| e.iso)
    }
    fn item_exif_aperture(&self) -> Option<f64> {
        self.exif.as_deref().and_then(|e| e.aperture)
    }
    fn item_exif_focal_length(&self) -> Option<f64> {
        self.exif.as_deref().and_then(|e| e.focal_length)
    }
    fn item_exif_shutter(&self) -> Option<f64> {
        self.exif.as_deref().and_then(|e| e.shutter_sec)
    }
    fn item_exif_taken_at_ms(&self) -> Option<f64> {
        self.exif.as_deref().and_then(|e| e.taken_at_ms).map(|v| v as f64)
    }
    fn item_exif_has_gps(&self) -> bool {
        self.exif
            .as_deref()
            .is_some_and(|e| e.gps_lat.is_some() && e.gps_lon.is_some())
    }
    fn item_exif_color_space(&self) -> Option<&str> {
        self.exif.as_deref().and_then(|e| e.color_space.as_deref())
    }
    fn item_ai_prompt(&self) -> Option<&str> {
        self.ai_meta.as_deref().map(|a| a.prompt.as_str()).filter(|s| !s.is_empty())
    }
    fn item_ai_model(&self) -> Option<&str> {
        self.ai_meta.as_deref().and_then(|a| a.model_name.as_deref())
    }
    fn item_ai_generator(&self) -> Option<&str> {
        self.ai_meta.as_deref().and_then(|a| a.generator.as_deref())
    }
    fn item_ai_sampler(&self) -> Option<&str> {
        self.ai_meta.as_deref().and_then(|a| a.sampler.as_deref())
    }
    fn item_ai_seed(&self) -> Option<&str> {
        self.ai_meta.as_deref().and_then(|a| a.seed.as_deref())
    }
    fn item_ai_steps(&self) -> Option<f64> {
        self.ai_meta.as_deref().and_then(|a| a.steps).map(|v| v as f64)
    }
    fn item_ai_cfg(&self) -> Option<f64> {
        self.ai_meta.as_deref().and_then(|a| a.cfg_scale)
    }
    fn item_ai_loras(&self) -> &[String] {
        self.ai_meta.as_deref().map(|a| a.loras.as_slice()).unwrap_or(&[])
    }
    fn item_triage(&self) -> u8 { self.triage }
    fn item_is_missing(&self) -> bool {
        self.is_missing()
    }
    fn item_ai_privacy_blocked(&self) -> bool { self.no_ai_index() }
    fn item_domain(&self) -> u8 { self.effective_domain() as u8 }
    fn item_representation(&self) -> u8 { self.effective_representation() as u8 }
    fn item_subtype(&self) -> u8 { self.effective_subtype() as u8 }
    fn item_traits(&self) -> u64 { self.effective_traits() }
    fn item_compound_kind(&self) -> u8 { self.effective_compound_kind() as u8 }
    fn item_member_count(&self) -> u16 { self.compound_count }
    fn item_font_family(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.font_family.as_deref())
    }
    fn item_font_style(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.font_style_cls.as_deref())
    }
    fn item_font_license(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.font_license.as_deref())
    }
    fn item_font_cjk_mask(&self) -> u8 {
        self.domain_meta.as_deref().map(|d| d.font_cjk_mask).unwrap_or(0)
    }
    fn item_font_activated(&self) -> bool {
        self.domain_meta.as_deref().is_some_and(|d| d.font_activated)
    }
    fn item_audio_bpm(&self) -> Option<f64> {
        self.domain_meta.as_deref().and_then(|d| d.audio_bpm).map(f64::from)
    }
    fn item_audio_key(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.audio_key.as_deref())
    }
    fn item_audio_lufs(&self) -> Option<f64> {
        self.domain_meta.as_deref().and_then(|d| d.audio_lufs).map(f64::from)
    }
    fn item_audio_ucs(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.audio_ucs_cat.as_deref())
    }
    fn item_mesh_triangles(&self) -> Option<f64> {
        self.domain_meta.as_deref().and_then(|d| d.mesh_triangles).map(f64::from)
    }
    fn item_pbr_slots_mask(&self) -> u16 {
        self.domain_meta.as_deref().map_or(0, |d| d.pbr_slots_mask)
    }
    fn item_aigc_arch(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.aigc_arch.as_deref())
    }
    fn item_code_lang(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.code_lang.as_deref())
    }
    fn item_page_count(&self) -> Option<f64> {
        self.domain_meta.as_deref().and_then(|d| d.page_count).map(f64::from)
    }
    fn item_video_fps(&self) -> Option<f64> {
        self.domain_meta.as_deref().and_then(|d| d.video_fps())
    }
    fn item_video_codec(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.video_codec.as_deref())
    }
    fn item_video_log_profile(&self) -> Option<&str> {
        self.domain_meta.as_deref().and_then(|d| d.video_log_profile.as_deref())
    }
    fn item_video_bitrate_kbps(&self) -> Option<f64> {
        self.domain_meta.as_deref().and_then(|d| d.video_bitrate_kbps).map(f64::from)
    }
    fn item_video_has_audio(&self) -> Option<bool> {
        self.domain_meta.as_deref().and_then(|d| d.video_has_audio())
    }
    fn item_video_bookmark_count(&self) -> u16 {
        self.domain_meta.as_deref().map_or(0, |d| d.video_bookmark_count)
    }
}

pub fn valid_id(s: &str) -> bool {
    let n = s.len();
    (1..=128).contains(&n)
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

pub fn resolve_child(parent: &Path, name: &str, names: Option<&HashSet<String>>) -> Option<PathBuf> {
    if name.is_empty()
        || name == "."
        || name == ".."
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
    {
        return None;
    }
    if let Some(set) = names {
        if set.contains(name) {
            return Some(parent.join(name));
        }
        for alt in name_variants(name) {
            if set.contains(&alt) {
                return Some(parent.join(alt));
            }
        }
        let want_low = name.to_lowercase();
        for fn_name in set {
            if fn_name.to_lowercase() == want_low {
                return Some(parent.join(fn_name));
            }
        }
        return None;
    }
    let exact = parent.join(name);
    if exact.is_file() {
        return Some(exact);
    }
    for alt in name_variants(name) {
        let p = parent.join(alt);
        if p.is_file() {
            return Some(p);
        }
    }
    let want_low = name.to_lowercase();
    if let Ok(rd) = fs::read_dir(parent) {
        for e in rd.flatten() {
            if e.file_type().is_ok_and(|t| t.is_file()) {
                let en = e.file_name();
                if let Some(s) = en.to_str() {
                    if s.to_lowercase() == want_low {
                        return Some(e.path());
                    }
                }
            }
        }
    }
    None
}

fn val_str(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn val_f64(v: Option<&Value>) -> Option<f64> {
    match v {
        Some(Value::Number(n)) => n.as_f64().filter(|x| x.is_finite()),
        Some(Value::String(s)) => s.trim().parse::<f64>().ok().filter(|x| x.is_finite()),
        _ => None,
    }
}

fn val_i64(v: Option<&Value>) -> Option<i64> {
    match v {
        Some(Value::Number(n)) => n
            .as_i64()
            .or_else(|| n.as_f64().filter(|x| x.is_finite()).map(|x| x as i64)),
        Some(Value::String(s)) => s.trim().parse::<f64>().ok().filter(|x| x.is_finite()).map(|x| x as i64),
        _ => None,
    }
}

fn val_str_list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| x.as_str().map(str::to_string))
            .collect(),
        Some(Value::String(s)) if !s.is_empty() => vec![s.clone()],
        _ => Vec::new(),
    }
}

pub fn load_item_record(
    dir: &Path,
    folder_id_fallback: &str,
    files_opt: Option<&HashSet<String>>,
) -> Result<ItemRecord, String> {
    let mp = dir.join("metadata.json");
    let f = File::open(&mp).map_err(|e| format!("{e}"))?;
    let reader = BufReader::with_capacity(8192, f);
    let raw: RawItemMeta = serde_json::from_reader(reader).map_err(|e| format!("{e}"))?;
    let mut iid = raw.id.clone().unwrap_or_default();
    if iid.is_empty() {
        iid = folder_id_fallback.to_string();
    }
    if !valid_id(&iid) {
        return Err(format!("invalid id: {iid}"));
    }
    let name = val_str(raw.name.as_ref());
    let name_lower_override = ThinStr::lower_override(&name);
    let ext_orig = val_str(raw.ext.as_ref());
    let ext_lower = InternedStr::intern_lower(&ext_orig);
    let width = val_f64(raw.width.as_ref());
    let height = val_f64(raw.height.as_ref());
    let px = match (width, height) {
        (Some(w), Some(h)) => (w * h).max(0.0),
        _ => 0.0,
    };
    let size = val_i64(raw.size.as_ref());
    let btime = val_i64(raw.btime.as_ref());
    let mtime = val_i64(raw.mtime.as_ref()).unwrap_or(i64::MIN);
    let star = val_i64(raw.star.as_ref());
    let duration = val_f64(raw.duration.as_ref()).map(|d| d as f32);
    let is_deleted = raw.is_deleted.unwrap_or(false);
    let no_thumbnail = raw.no_thumbnail.unwrap_or(false);
    let url = ThinStr::from_owned(val_str(raw.url.as_ref()));
    let annotation = ThinStr::from_owned(val_str(raw.annotation.as_ref()));
    let mut tags = val_str_list(raw.tags.as_ref());
    tags.shrink_to_fit();
    let mut folders = val_str_list(raw.folders.as_ref());
    folders.shrink_to_fit();

    let mut palettes = Vec::new();
    let mut first_palette_color = None;
    let mut has_hashkey_leak = false;
    if let Some(ref ps) = raw.palettes {
        for (i, p) in ps.iter().enumerate() {
            if p.hash_key.is_some() {
                has_hashkey_leak = true;
            }
            let c = p.color.as_ref().and_then(value_to_rgb);
            if i == 0 {
                first_palette_color = c;
            }
            if let Some(rgb) = c {
                let ratio = val_f64(p.ratio.as_ref()).unwrap_or(0.0);
                palettes.push((rgb, palette_ratio_to_u16(ratio)));
            }
        }
    }

    let thumb = resolve_child(dir, &format!("{name}_thumbnail.png"), files_opt);
    let original = if ext_lower.is_empty() {
        None
    } else {
        resolve_child(dir, &format!("{name}.{ext_orig}"), files_opt)
            .or_else(|| resolve_child(dir, &format!("{name}.{}", ext_lower.as_str()), files_opt))
    };
    let thumb_max_dim = if let Some(ref tp) = thumb {
        let (tw, th) = image_dims_stdlib(tp);
        tw.max(th).min(u16::MAX as u32) as u16
    } else {
        0
    };
    let thumb_mtime_ns = if let Some(media_path) = thumb.as_ref().or(original.as_ref()) {
        fs::metadata(media_path)
            .map(|md| stat_mtime_ns(&md).clamp(0, i64::MAX as i128) as i64)
            .unwrap_or(0)
    } else {
        0
    };

    let item_uid = item_uid_for_id(&iid);
    Ok(ItemRecord {
        order_pos: 0,
        item_uid,
        id: iid,
        name,
        name_lower_override,
        ext: InternedStr::intern(&ext_orig),
        ext_lower,
        width,
        height,
        px,
        size,
        btime,
        mtime,
        star: CompactStar::from_opt(star),
        duration,
        url,
        annotation,
        tags,
        folders,
        people: Vec::new(),
        palettes: palettes.into_boxed_slice(),
        exif: None,
        ai_meta: None,
        domain_meta: None,
        dir: dir.to_path_buf(),
        thumb,
        original,
        thumb_mtime_ns,
        first_palette_color,
        thumb_max_dim,
        triage: 0,
        is_deleted,
        no_thumbnail,
        has_hashkey_leak,
        base_privacy_flags: 0,
        privacy_flags: 0,
        media_flags: 0,
        traits_hi: 0,
        frame_count: 1,
        compound_count: 0,
        domain_repr: 0,
        grammar_compound: 0,
        subtype: 0,
        bundle_policy: 0,
        focal_x: 128,
        focal_y: 128,
        rotation_q: 0,
        brief_json_cache: OnceLock::new(),
    })
}

pub fn load_item_raw(lib: &Path, iid: &str) -> Option<Value> {
    if !valid_id(iid) {
        return None;
    }
    let mp = lib.join("images").join(format!("{iid}.info")).join("metadata.json");
    let f = File::open(&mp).ok()?;
    serde_json::from_reader(BufReader::new(f)).ok()
}

#[cfg(test)]
mod tests {
    use super::ItemRecord;
    use trove_types::{trait_ext_bits, AssetTraitsExt};

    #[test]
    fn wall_formats_match_individual_record_fields() {
        use super::{InternedStr, BUILTIN_INTERNED_EXTS};
        use trove_types::{pack_domain_repr, AssetDomain, AssetRepresentation, KNOWN_EXT_TABLE};

        for ext in BUILTIN_INTERNED_EXTS.iter().chain(KNOWN_EXT_TABLE).copied().chain(["custom-asset"]) {
            let mut rec = ItemRecord::placeholder();
            rec.ext = InternedStr::intern(ext);
            rec.ext_lower = rec.ext;
            let format = rec.ext_lower.card_format();
            assert_eq!(format.code, trove_types::ext_code_lower(ext));
            let kind = if ext == "tga" { 0 } else { trove_types::media_kind_code_lower(ext) };
            assert_eq!(format.media_kind, kind);
            rec.frame_count = 2;
            rec.traits_hi = 42;
            for domain in [AssetDomain::Unknown, AssetDomain::Visual2d] {
                for repr in [AssetRepresentation::Atomic, AssetRepresentation::Virtual, AssetRepresentation::Compound] {
                    rec.domain_repr = pack_domain_repr(domain, repr);
                    assert_eq!(
                        rec.card_traits(format),
                        (rec.effective_domain_repr(), rec.effective_grammar_compound(), rec.effective_traits(), rec.is_missing()),
                        "card metadata for {ext}, {domain:?}, {repr:?}",
                    );
                }
            }
        }
    }

    #[test]
    fn item_record_size_is_frozen_at_424_bytes() {
        assert_eq!(std::mem::size_of::<ItemRecord>(), 424);
    }

    #[test]
    fn item_record_traits_ext_hooks_preserve_zero_alloc_when_empty() {
        let mut rec = ItemRecord::placeholder();
        assert_eq!(rec.effective_traits_ext(), AssetTraitsExt::EMPTY);
        assert!(rec.domain_meta.is_none());

        // Setting empty traits_ext must not allocate DomainMetaSummary.
        rec.set_traits_ext(AssetTraitsExt::EMPTY);
        assert!(rec.domain_meta.is_none());

        rec.add_trait_ext(trait_ext_bits::C2PA_HARD_BINDING_OK | trait_ext_bits::HAS_SALIENCY_FOCAL);
        assert!(rec.domain_meta.is_some());
        assert!(rec.has_trait_ext(trait_ext_bits::C2PA_HARD_BINDING_OK));
        assert!(rec.has_trait_ext(trait_ext_bits::HAS_SALIENCY_FOCAL));
        assert!(!rec.has_trait_ext(trait_ext_bits::C2PA_TAMPERED));

        rec.remove_trait_ext(trait_ext_bits::C2PA_HARD_BINDING_OK);
        assert!(!rec.has_trait_ext(trait_ext_bits::C2PA_HARD_BINDING_OK));
        assert!(rec.has_trait_ext(trait_ext_bits::HAS_SALIENCY_FOCAL));
    }

    #[test]
    fn virtual_inline_asset_is_not_missing_and_brief_json_emits_taxonomy() {
        use super::{InternedStr};
        use trove_conditions::EvalItem;
        use trove_types::{
            pack_domain_repr, pack_grammar_compound, trait_bits, AssetDomain, AssetRepresentation,
            CardGrammar, CompoundKind,
        };

        let inline_repr = AssetRepresentation::from_key("inline").expect("inline alias");
        assert_eq!(inline_repr, AssetRepresentation::Virtual);

        for (ext, dom, gram) in [
            ("md", AssetDomain::TextCode, CardGrammar::TypoText),
            ("json", AssetDomain::CreativeAi, CardGrammar::SwatchAtom),
        ] {
            let mut rec = ItemRecord::placeholder();
            rec.id = format!("V_{ext}");
            rec.name = format!("Virtual {ext}");
            rec.ext = InternedStr::intern(ext);
            rec.ext_lower = InternedStr::intern_lower(ext);
            rec.original = None;
            rec.domain_repr = pack_domain_repr(dom, inline_repr);
            rec.grammar_compound = pack_grammar_compound(gram, CompoundKind::None);

            assert!(rec.is_virtual());
            assert!(!rec.is_missing(), "virtual .{ext} must not be missing");
            assert!(!rec.item_is_missing());

            let v: serde_json::Value =
                serde_json::from_str(rec.brief_json()).expect("valid brief_json");
            assert_eq!(v["missing"], serde_json::json!(false));
            assert_eq!(v["representation"], serde_json::json!("virtual"));
            assert_eq!(v["domain"], serde_json::json!(dom.key()));
            assert!(v.get("compoundKind").is_none());
            assert!(v.get("memberCount").is_none());
            let traits = v["traitsBits"].as_u64().expect("traitsBits present for virtual");
            assert_ne!(traits & trait_bits::IS_VIRTUAL, 0);
        }

        // Genuinely missing file-backed atomic asset -> missing == true, representation == "atomic".
        let mut missing_rec = ItemRecord::placeholder();
        missing_rec.id = "M_PNG".into();
        missing_rec.name = "Missing Photo".into();
        missing_rec.ext = InternedStr::intern("png");
        missing_rec.ext_lower = InternedStr::intern_lower("png");
        missing_rec.original = None;
        missing_rec.domain_repr =
            pack_domain_repr(AssetDomain::Visual2d, AssetRepresentation::Atomic);
        assert!(!missing_rec.is_virtual());
        assert!(missing_rec.is_missing());
        assert!(missing_rec.item_is_missing());
        let mv: serde_json::Value =
            serde_json::from_str(missing_rec.brief_json()).expect("valid brief_json");
        assert_eq!(mv["missing"], serde_json::json!(true));
        assert_eq!(mv["representation"], serde_json::json!("atomic"));
        assert_eq!(mv["domain"], serde_json::json!("visual_2d"));

        // Extensionless atomic record is also not flagged missing.
        let mut no_ext = ItemRecord::placeholder();
        no_ext.id = "NO_EXT".into();
        no_ext.original = None;
        assert!(!no_ext.is_missing());
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(no_ext.brief_json()).unwrap()["missing"],
            serde_json::json!(false)
        );

        // Compound audio stems record includes optional compoundKind + memberCount.
        let mut comp = ItemRecord::placeholder();
        comp.id = "C_WAV".into();
        comp.ext = InternedStr::intern("wav");
        comp.ext_lower = InternedStr::intern_lower("wav");
        comp.original = Some(std::path::PathBuf::from("/tmp/stem.wav"));
        comp.compound_count = 4;
        comp.domain_repr =
            pack_domain_repr(AssetDomain::AudioSound, AssetRepresentation::Compound);
        comp.grammar_compound =
            pack_grammar_compound(CardGrammar::AudioWaveform, CompoundKind::AudioStems);
        assert!(!comp.is_missing());
        let cv: serde_json::Value =
            serde_json::from_str(comp.brief_json()).expect("valid brief_json");
        assert_eq!(cv["missing"], serde_json::json!(false));
        assert_eq!(cv["representation"], serde_json::json!("compound"));
        assert_eq!(cv["compoundKind"], serde_json::json!("audio_stems"));
        assert_eq!(cv["memberCount"], serde_json::json!(4));
    }
}
