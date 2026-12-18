//! Pre-compiled hot-path condition evaluator (`compile_conditions`) & `EvalItem` trait.

use chrono::{Duration, Local, TimeZone};
use regex::{Regex, RegexBuilder};
use serde_json::Value;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use trove_types::{
    format_key_lower, is_grayscale_rgb, local_date_of, oklab_dist_sq, rgb_to_oklab, shape_of,
    trait_bit_from_name, trait_bits, type_set, value_to_rgb, AssetDomain, AssetRepresentation,
    AssetSubtype, CompoundKind, COLOR_MAIN_RATIO, DAY_MS,
};

use crate::spec::{canon_prop, prop_def, PropKind};
use crate::validate::conditions_roots;

const REGEX_MAX_PATTERN: usize = 500;
const REGEX_MAX_TEXT: usize = 2000;

/// Perceptual OKLab distance thresholds corresponding to `similar` and `accuracy` color rules.
const OKLAB_SIMILAR_DIST_SQ: f32 = 0.14 * 0.14;
const OKLAB_ACCURACY_DIST_SQ: f32 = 0.075 * 0.075;

const NAMED_ASPECT_RATIOS: &[f64] = &[
    16.0 / 9.0,
    9.0 / 16.0,
    2.39,
    21.0 / 9.0,
    1.0,
    4.0 / 3.0,
    3.0 / 4.0,
    4.0 / 5.0,
];

/// Abstract item interface for zero-allocation evaluation inside `trove-core`.
pub trait EvalItem {
    fn item_name(&self) -> &str;
    fn item_name_lower(&self) -> Option<&str> { None }
    fn item_url(&self) -> &str;
    fn item_annotation(&self) -> &str;
    fn item_ext(&self) -> &str;
    fn item_ext_lower(&self) -> Option<&str> { None }
    fn item_star(&self) -> Option<i64>;
    fn item_width(&self) -> f64;
    fn item_height(&self) -> f64;
    fn item_size(&self) -> f64;
    fn item_duration(&self) -> Option<f64>;
    fn item_btime(&self) -> Option<f64>;
    fn item_mtime(&self) -> Option<f64>;
    fn item_tags(&self) -> &[String];
    fn item_tags_lower(&self) -> Option<&[String]> { None }
    fn item_folders(&self) -> &[String];
    fn item_people(&self) -> &[String];
    fn item_palettes(&self) -> &[([u8; 3], f64)] { &[] }
    /// Compact 6-byte-per-entry palette `(rgb, ratio_x100)` used by compressed `ItemRecord`.
    fn item_palettes_compact(&self) -> Option<&[([u8; 3], u16)]> { None }
    /// Optional fallback dominant RGB when `palettes` is empty.
    fn item_dominant_rgb(&self) -> Option<[u8; 3]> { None }
    fn item_exif_camera(&self) -> Option<&str> { None }
    fn item_exif_lens(&self) -> Option<&str> { None }
    fn item_exif_iso(&self) -> Option<f64> { None }
    fn item_exif_aperture(&self) -> Option<f64> { None }
    fn item_exif_focal_length(&self) -> Option<f64> { None }
    fn item_exif_shutter(&self) -> Option<f64> { None }
    fn item_exif_taken_at_ms(&self) -> Option<f64> { None }
    fn item_exif_has_gps(&self) -> bool { false }
    fn item_exif_color_space(&self) -> Option<&str> { None }
    fn item_ai_prompt(&self) -> Option<&str> { None }
    fn item_ai_model(&self) -> Option<&str> { None }
    fn item_ai_generator(&self) -> Option<&str> { None }
    fn item_ai_sampler(&self) -> Option<&str> { None }
    fn item_ai_seed(&self) -> Option<&str> { None }
    fn item_ai_steps(&self) -> Option<f64> { None }
    fn item_ai_cfg(&self) -> Option<f64> { None }
    fn item_ai_loras(&self) -> &[String] { &[] }
    fn item_triage(&self) -> u8 { 0 }
    fn item_is_missing(&self) -> bool { false }
    fn item_ai_privacy_blocked(&self) -> bool { false }
    // === v0.9.0 Phase 0 Taxonomy & Compound accessors ===
    fn item_domain(&self) -> u8 { 0 }
    fn item_representation(&self) -> u8 { 0 }
    fn item_subtype(&self) -> u8 { 0 }
    fn item_traits(&self) -> u64 { 0 }
    fn item_compound_kind(&self) -> u8 { 0 }
    fn item_member_count(&self) -> u16 { 0 }
    // === v0.9.0 Phase 1 Font accessors ===
    fn item_font_family(&self) -> Option<&str> { None }
    fn item_font_style(&self) -> Option<&str> { None }
    fn item_font_license(&self) -> Option<&str> { None }
    fn item_font_cjk_mask(&self) -> u8 { 0 }
    fn item_font_activated(&self) -> bool { false }
    // === v0.9.0 Phase 2 Audio accessors ===
    fn item_audio_bpm(&self) -> Option<f64> { None }
    fn item_audio_key(&self) -> Option<&str> { None }
    fn item_audio_lufs(&self) -> Option<f64> { None }
    fn item_audio_ucs(&self) -> Option<&str> { None }
    // === v0.9.0 Phase 3 & 4 Spatial / AIGC / Code / Document accessors ===
    fn item_mesh_triangles(&self) -> Option<f64> { None }
    fn item_pbr_slots_mask(&self) -> u16 { 0 }
    fn item_aigc_arch(&self) -> Option<&str> { None }
    fn item_code_lang(&self) -> Option<&str> { None }
    fn item_page_count(&self) -> Option<f64> { None }
    // === v0.9.1 Video Management Mode accessors ===
    fn item_video_fps(&self) -> Option<f64> { None }
    fn item_video_codec(&self) -> Option<&str> { None }
    fn item_video_log_profile(&self) -> Option<&str> { None }
    fn item_video_bitrate_kbps(&self) -> Option<f64> { None }
    fn item_video_has_audio(&self) -> Option<bool> { None }
    fn item_video_bookmark_count(&self) -> u16 { 0 }
    // === v0.8.5 Collector Watch Footprint accessors ===
    fn item_play_count(&self) -> u32 { 0 }
    /// Unix epoch milliseconds of last view, or `None` if never viewed (unwatched).
    fn item_last_viewed_at_ms(&self) -> Option<i64> { None }
    // === v0.9.5 Comments / Quality / VLM / Lineage / Revisions / C2PA accessors ===
    fn item_video_bookmark_text(&self) -> Option<&str> { None }
    fn item_comments(&self) -> Option<&str> { None }
    fn item_qual_aesthetic(&self) -> Option<f64> { None }
    fn item_qual_sharp(&self) -> Option<f64> { None }
    fn item_qual_blur(&self) -> Option<f64> { None }
    fn item_qual_eyes_closed(&self) -> bool { false }
    fn item_qual_is_utility(&self) -> bool { false }
    fn item_vlm_caption(&self) -> Option<&str> { None }
    fn item_vlm_style(&self) -> Option<&str> { None }
    fn item_vlm_lighting(&self) -> Option<&str> { None }
    fn item_vlm_mood(&self) -> Option<&str> { None }
    /// 7-bit mask of `asset_links.link_kind` values attached to this asset (bits 0..=6).
    fn item_link_kinds_mask(&self) -> u8 { 0 }
    fn item_revision_count(&self) -> u16 { 0 }
    /// Canonical C2PA source string (`"none"|"camera"|"ai_generated"|"edited"|"unknown"`).
    fn item_c2pa_source(&self) -> &str {
        if (self.item_traits() & trait_bits::HAS_C2PA) != 0 {
            "unknown"
        } else {
            "none"
        }
    }
    // === Photographic Tone & Continuous OKLCH Optics accessors ===
    fn item_tone_class(&self) -> Option<&str> { None }
    fn item_tone_key(&self) -> Option<f64> { None }
    fn item_tone_contrast(&self) -> Option<f64> { None }
    fn item_tone_bimodal(&self) -> bool { false }
    fn item_tone_black_lifted(&self) -> bool { false }
    fn item_color_hue(&self) -> Option<f64> { None }
    fn item_color_chroma(&self) -> Option<f64> { None }
    fn item_color_temp(&self) -> Option<f64> { None }
    fn item_split_tone(&self) -> &str { "none" }
}

/// Map canonical `asset_links.link_kind` string into its 7-bit bitmask position (`0..=6`).
pub fn link_kind_bit(raw: &str) -> Option<u8> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "prompt_output" => Some(1 << 0),
        "workflow_output" => Some(1 << 1),
        "model_sample" => Some(1 << 2),
        "book_excerpt" => Some(1 << 3),
        "lut_reference" => Some(1 << 4),
        "derived_from" => Some(1 << 5),
        "related" => Some(1 << 6),
        _ => None,
    }
}

/// Normalize a `c2paSource` enum value (`none|camera|ai_generated|edited|unknown`).
pub fn normalize_c2pa_source(raw: &str) -> Option<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "none" | "false" | "0" => Some("none"),
        "camera" | "digitalcapture" | "digital_capture" => Some("camera"),
        "ai_generated" | "aigenerated" | "ai" => Some("ai_generated"),
        "edited" | "composite" => Some("edited"),
        "unknown" => Some("unknown"),
        _ => None,
    }
}

/// Pre-compiled aspect ratio target for zero-allocation 500k evaluation.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AspectTarget {
    Ratio(f64),
    Other,
}

/// Compile an aspect ratio label (`"16:9"`, `"2.39:1"`, `"scope"`, `"other"`, `"16:10"`) once.
pub fn compile_aspect_ratio(label: &str) -> Option<AspectTarget> {
    let low = label.trim().to_ascii_lowercase();
    if low == "other" {
        return Some(AspectTarget::Other);
    }
    let named = match low.as_str() {
        "16:9" => Some(16.0 / 9.0),
        "9:16" => Some(9.0 / 16.0),
        "2.39:1" | "2.39" | "2.35:1" | "scope" | "anamorphic" => Some(2.39),
        "21:9" => Some(21.0 / 9.0),
        "1:1" => Some(1.0),
        "4:3" => Some(4.0 / 3.0),
        "3:4" => Some(3.0 / 4.0),
        "4:5" => Some(4.0 / 5.0),
        _ => None,
    };
    if let Some(t) = named {
        return Some(AspectTarget::Ratio(t));
    }
    let (a, b) = low.split_once(':')?;
    let (aw, bh) = (a.trim().parse::<f64>().ok()?, b.trim().parse::<f64>().ok()?);
    (aw.is_finite() && bh.is_finite() && aw > 0.0 && bh > 0.0).then_some(AspectTarget::Ratio(aw / bh))
}

/// Zero-allocation aspect ratio check against a pre-compiled [`AspectTarget`] (±4% tolerance).
#[inline]
pub fn aspect_ratio_matches_compiled(w: f64, h: f64, target: AspectTarget) -> bool {
    if w <= 0.0 || h <= 0.0 || !w.is_finite() || !h.is_finite() {
        return false;
    }
    let r = w / h;
    match target {
        AspectTarget::Ratio(t) => ((r - t).abs() / t) <= 0.04,
        AspectTarget::Other => !NAMED_ASPECT_RATIOS.iter().any(|&t| ((r - t).abs() / t) <= 0.04),
    }
}

/// Match a video/image `(w, h)` against a canonical aspect ratio label with ±4% tolerance.
pub fn aspect_ratio_matches(w: f64, h: f64, label: &str) -> bool {
    compile_aspect_ratio(label).is_some_and(|t| aspect_ratio_matches_compiled(w, h, t))
}

/// Classify a pixel resolution `(w, h)` into a canonical resolution tier rank & label.
/// Rank: 8k=6, 6k=5, 4k=4, 2k=3, 1080p=2, 720p=1, sd=0.
pub fn resolution_tier_rank(w: f64, h: f64) -> Option<(u8, &'static str)> {
    let long = w.max(h);
    if !long.is_finite() || long <= 0.0 {
        return None;
    }
    Some(if long >= 7200.0 {
        (6, "8k")
    } else if long >= 5400.0 {
        (5, "6k")
    } else if long >= 3600.0 {
        (4, "4k")
    } else if long >= 2400.0 {
        (3, "2k")
    } else if long >= 1800.0 {
        (2, "1080p")
    } else if long >= 1200.0 {
        (1, "720p")
    } else {
        (0, "sd")
    })
}

pub fn resolution_tier_name_to_rank(raw: &str) -> Option<u8> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "8k" | "4320p" => Some(6),
        "6k" => Some(5),
        "4k" | "uhd" | "2160p" => Some(4),
        "2k" | "qhd" | "1440p" => Some(3),
        "1080p" | "fhd" | "hd" => Some(2),
        "720p" => Some(1),
        "sd" | "480p" => Some(0),
        _ => None,
    }
}

/// Normalize alphanumeric-only lowercase string into a stack buffer when ASCII & `<= 64` bytes
/// (0 heap allocations on hot paths like `S-Log3` / `Apple Log`), calling `f` on the normalized `&str`.
#[inline]
pub fn with_alnum_lower<R>(s: &str, f: impl FnOnce(&str) -> R) -> R {
    if s.is_ascii() && s.len() <= 64 {
        let mut buf = [0u8; 64];
        let mut n = 0usize;
        for &b in s.as_bytes() {
            if b.is_ascii_alphanumeric() {
                buf[n] = b.to_ascii_lowercase();
                n += 1;
            }
        }
        // SAFETY: every byte in `buf[..n]` is ASCII alphanumeric.
        let slice = unsafe { std::str::from_utf8_unchecked(&buf[..n]) };
        return f(slice);
    }
    let owned: String = s
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect();
    f(&owned)
}

pub struct EvalContext<'a> {
    pub folder_names: &'a HashMap<String, String>,
    pub tag_synonyms: Option<&'a HashMap<String, String>>,
    pub tag_parents: Option<&'a HashMap<String, Vec<String>>>,
}

impl<'a> EvalContext<'a> {
    pub fn simple(folder_names: &'a HashMap<String, String>) -> Self {
        Self { folder_names, tag_synonyms: None, tag_parents: None }
    }
}

/// Expand a lowercase tag term using `tag_synonyms` (alias <-> canonical) and `tag_parents`
/// (querying a parent tag also matches all descendant child tags, cycle-safe).
pub fn expand_tag_ontology_term(
    term_lower: &str,
    synonyms: Option<&HashMap<String, String>>,
    parents: Option<&HashMap<String, Vec<String>>>,
) -> HashSet<String> {
    let mut expanded = HashSet::new();
    let seed = term_lower.trim().to_lowercase();
    if seed.is_empty() {
        return expanded;
    }
    let mut queue = vec![seed.clone()];
    expanded.insert(seed);

    let children_by_parent: HashMap<String, Vec<String>> = match parents {
        Some(pm) if !pm.is_empty() => {
            let mut m: HashMap<String, Vec<String>> = HashMap::new();
            for (child_low, ps) in pm {
                for p in ps {
                    m.entry(p.to_lowercase()).or_default().push(child_low.to_lowercase());
                }
            }
            m
        }
        _ => HashMap::new(),
    };

    let aliases_by_canon: HashMap<String, Vec<String>> = match synonyms {
        Some(sm) if !sm.is_empty() => {
            let mut m: HashMap<String, Vec<String>> = HashMap::new();
            for (alias_low, canon) in sm {
                m.entry(canon.to_lowercase()).or_default().push(alias_low.to_lowercase());
            }
            m
        }
        _ => HashMap::new(),
    };

    while let Some(cur) = queue.pop() {
        if let Some(canon) = synonyms.and_then(|sm| sm.get(&cur)) {
            let c_low = canon.to_lowercase();
            if expanded.insert(c_low.clone()) {
                queue.push(c_low);
            }
        }
        if let Some(als) = aliases_by_canon.get(&cur) {
            for a in als {
                if expanded.insert(a.clone()) {
                    queue.push(a.clone());
                }
            }
        }
        if let Some(kids) = children_by_parent.get(&cur) {
            for k in kids {
                if expanded.insert(k.clone()) {
                    queue.push(k.clone());
                }
            }
        }
        if expanded.len() >= 256 {
            break;
        }
    }
    expanded
}

/// Map a PBR slot name or alias into its canonical `pbr_slots_mask` bitmask (matching `trove-store`).
pub fn pbr_slot_name_to_mask(raw: &str) -> Option<u16> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "albedo" | "basecolor" | "base_color" | "diffuse" | "diff" | "color" | "col" => Some(1 << 0),
        "normal" | "nrm" | "norm" | "nor" | "normalgl" | "normaldx" | "bump" | "bmp" => Some(1 << 1),
        "roughness" | "rough" | "rgh" | "gloss" | "glossiness" => Some(1 << 2),
        "metallic" | "metalness" | "metal" | "met" => Some(1 << 3),
        "ao" | "ambientocclusion" | "ambient_occlusion" | "occlusion" => Some(1 << 4),
        "orm" | "arm" | "rma" => Some((1 << 4) | (1 << 2) | (1 << 3)),
        "height" | "disp" | "displacement" => Some(1 << 5),
        "emissive" | "emission" | "emit" => Some(1 << 6),
        "opacity" | "alpha" | "mask" | "trans" | "transparency" => Some(1 << 7),
        _ => None,
    }
}

#[inline]
fn to_lower_cow(s: &str) -> Cow<'_, str> {
    if s.is_ascii() && !s.bytes().any(|b| b.is_ascii_uppercase()) {
        Cow::Borrowed(s)
    } else {
        Cow::Owned(s.to_lowercase())
    }
}

/// Normalize any standard musical key (`Am`, `C major`, `F#m`, `Bb`, `Eb min`, `G♯m`),
/// Open Key (`1m`–`12m`, `1d`–`12d`), or Camelot notation (`1A`–`12B`) into canonical
/// Camelot Wheel code (`1A`–`12B`).
pub fn normalize_key_to_camelot(raw: &str) -> Option<&'static str> {
    const CAMELOT_A: [&str; 12] = [
        "1A", "2A", "3A", "4A", "5A", "6A", "7A", "8A", "9A", "10A", "11A", "12A",
    ];
    const CAMELOT_B: [&str; 12] = [
        "1B", "2B", "3B", "4B", "5B", "6B", "7B", "8B", "9B", "10B", "11B", "12B",
    ];
    const MAJOR_BY_PC: [&str; 12] = [
        "8B", "3B", "10B", "5B", "12B", "7B", "2B", "9B", "4B", "11B", "6B", "1B",
    ];
    const MINOR_BY_PC: [&str; 12] = [
        "5A", "12A", "7A", "2A", "9A", "4A", "11A", "6A", "1A", "8A", "3A", "10A",
    ];

    let trimmed = raw
        .trim()
        .trim_matches(|c: char| matches!(c, '"' | '\'' | '(' | ')' | '[' | ']'));
    if trimmed.is_empty() || trimmed.len() > 24 {
        return None;
    }

    let bytes = trimmed.as_bytes();
    if bytes[0].is_ascii_digit() {
        let i = bytes.iter().take_while(|b| b.is_ascii_digit()).count();
        let num = trimmed[..i].parse::<usize>().ok()?;
        if !(1..=12).contains(&num) {
            return None;
        }
        let suf = trimmed[i..].trim();
        if suf.len() == 1 {
            return match suf.as_bytes()[0].to_ascii_uppercase() {
                b'A' => Some(CAMELOT_A[num - 1]),
                b'B' => Some(CAMELOT_B[num - 1]),
                b'M' => Some(CAMELOT_A[(num + 6) % 12]),
                b'D' => Some(CAMELOT_B[(num + 6) % 12]),
                _ => None,
            };
        }
        return None;
    }

    let mut chars = trimmed.chars();
    let base_pc: i32 = match chars.next()?.to_ascii_uppercase() {
        'C' => 0,
        'D' => 2,
        'E' => 4,
        'F' => 5,
        'G' => 7,
        'A' => 9,
        'B' => 11,
        _ => return None,
    };
    let mut rest = chars.as_str().trim_start();
    let mut acc: i32 = 0;

    if let Some(after) = rest.strip_prefix('#').or_else(|| rest.strip_prefix('♯')) {
        acc = 1;
        rest = after;
    } else if let Some(after) = rest
        .strip_prefix('b')
        .or_else(|| rest.strip_prefix('♭'))
        .or_else(|| rest.strip_prefix('B'))
    {
        acc = -1;
        rest = after;
    } else if rest.len() >= 5 && rest.as_bytes()[..5].eq_ignore_ascii_case(b"sharp") {
        acc = 1;
        rest = &rest[5..];
    } else if rest.len() >= 4 && rest.as_bytes()[..4].eq_ignore_ascii_case(b"flat") {
        acc = -1;
        rest = &rest[4..];
    }

    let mode_raw = rest
        .trim_start_matches(|c: char| c.is_whitespace() || c == '-' || c == '_')
        .trim();
    let is_minor = if rest.trim() == "-" {
        true
    } else if mode_raw == "M" {
        false
    } else {
        match mode_raw.to_ascii_lowercase().as_str() {
            "" | "maj" | "major" | "dur" | "ionian" | "+" => false,
            "m" | "min" | "minor" | "moll" | "aeolian" => true,
            _ => return None,
        }
    };

    let pc = (base_pc + acc).rem_euclid(12) as usize;
    Some(if is_minor { MINOR_BY_PC[pc] } else { MAJOR_BY_PC[pc] })
}

#[inline]
fn canon_font_style(raw: &str) -> Cow<'_, str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Cow::Borrowed("");
    }
    let low = to_lower_cow(trimmed);
    match low.as_ref() {
        "sans" | "sans-serif" | "sans_serif" | "sansserif" | "grotesque" | "gothic" | "heiti" | "hei" => {
            Cow::Borrowed("sans")
        }
        "serif" | "slab" | "slab-serif" | "slab_serif" | "songti" | "song" | "mingti" | "mincho" => {
            Cow::Borrowed("serif")
        }
        "mono" | "monospace" | "fixed" | "code" | "typewriter" => Cow::Borrowed("mono"),
        "display" | "decorative" | "ornamental" | "poster" | "title" | "art" => Cow::Borrowed("display"),
        "handwriting" | "script" | "cursive" | "calligraphy" | "brush" | "kaiti" | "kai" => {
            Cow::Borrowed("handwriting")
        }
        _ => low,
    }
}

// ============================================================================
// Flat AST Predicate Engine (Zero Closure Boxing / Zero Double-Dyn Dispatch)
// ============================================================================

#[derive(Clone, Copy)]
enum StrField {
    Name,
    Url,
    Annotation,
    ExifCamera,
    ExifLens,
    ExifColorSpace,
    AiPrompt,
    AiModel,
    AiGenerator,
    AiSampler,
    AiSeed,
    FontFamily,
    FontLicense,
    AudioKey,
    AudioUcs,
    AigcArch,
    CodeLang,
    VideoCodec,
    VlmCaption,
    VlmStyle,
    VlmLighting,
    VlmMood,
}

enum StrOp {
    Empty,
    NotEmpty,
    Equal(String),
    Unequal(String),
    StartWith(String),
    EndWith(String),
    Contain(String),
    Uncontain(String),
    Regex(Regex),
}

impl StrOp {
    fn compile(method: &str, raw_val: &str) -> Option<Self> {
        Some(match method {
            "empty" => Self::Empty,
            "not-empty" => Self::NotEmpty,
            "regex" => {
                if raw_val.is_empty() || raw_val.len() > REGEX_MAX_PATTERN {
                    return None;
                }
                Self::Regex(RegexBuilder::new(raw_val).case_insensitive(true).build().ok()?)
            }
            "equal" => Self::Equal(raw_val.to_lowercase()),
            "unequal" => Self::Unequal(raw_val.to_lowercase()),
            "startWith" => Self::StartWith(raw_val.to_lowercase()),
            "endWith" => Self::EndWith(raw_val.to_lowercase()),
            "contain" => Self::Contain(raw_val.to_lowercase()),
            "uncontain" => Self::Uncontain(raw_val.to_lowercase()),
            _ => return None,
        })
    }

    #[inline]
    fn matches(&self, lower_s: &str) -> bool {
        match self {
            Self::Empty => lower_s.is_empty(),
            Self::NotEmpty => !lower_s.is_empty(),
            Self::Equal(b) => lower_s == b,
            Self::Unequal(b) => lower_s != b,
            Self::StartWith(b) => lower_s.starts_with(b.as_str()),
            Self::EndWith(b) => lower_s.ends_with(b.as_str()),
            Self::Contain(b) => lower_s.contains(b.as_str()),
            Self::Uncontain(b) => !lower_s.contains(b.as_str()),
            Self::Regex(re) => lower_s.chars().count() <= REGEX_MAX_TEXT && re.is_match(lower_s),
        }
    }
}

#[derive(Clone, Copy)]
enum NumField {
    Width,
    Height,
    Size,
    Duration,
    Bpm,
    AudioLufs,
    MeshTriangles,
    PageCount,
    VideoFps,
    VideoBitrate,
    VideoBookmarks,
    PlayCount,
    ExifIso,
    ExifAperture,
    ExifFocalLength,
    ExifShutter,
    AiSteps,
    AiCfg,
    MemberCount,
    QualAesthetic,
    QualSharp,
    QualBlur,
    RevisionCount,
    ToneKey,
    ToneContrast,
    ColorChroma,
    ColorTemp,
}

#[derive(Clone, Copy)]
enum NumOp {
    Eq,
    Ge,
    Le,
    Gt,
    Lt,
    Between,
}

impl NumOp {
    fn from_method(m: &str) -> Option<Self> {
        Some(match m {
            "=" => Self::Eq,
            ">=" => Self::Ge,
            "<=" => Self::Le,
            ">" => Self::Gt,
            "<" => Self::Lt,
            "between" => Self::Between,
            _ => return None,
        })
    }

    #[inline]
    fn matches(self, x: f64, t1: f64, t2: f64, eq_tol: f64) -> bool {
        match self {
            Self::Eq => (x - t1).abs() <= eq_tol,
            Self::Ge => x >= t1,
            Self::Le => x <= t1,
            Self::Gt => x > t1,
            Self::Lt => x < t1,
            Self::Between => t1 <= x && x <= t2,
        }
    }
}

#[derive(Clone, Copy)]
enum DateField {
    Btime,
    Mtime,
    TakenAt,
}

#[derive(Clone, Copy)]
enum DateOp {
    RangeHalfOpen, // lo <= x && x < hi  ("on")
    Le,            // x <= hi            ("before")
    Ge,            // x >= lo            ("after" / "within")
    RangeClosed,   // lo <= x && x <= hi ("between")
}

#[derive(Clone, Copy)]
enum MaskKind {
    Traits,
    PbrSlots,
    LinkKinds,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum SetKind {
    Tags,
    Folders,
    People,
    Loras,
}

#[derive(Clone, Copy)]
enum SetOp {
    Empty,
    NotEmpty,
    Union,
    Intersection,
    Identity,
    Equal,
}

impl SetOp {
    fn from_method(m: &str) -> Option<Self> {
        Some(match m {
            "empty" => Self::Empty,
            "not-empty" => Self::NotEmpty,
            "union" => Self::Union,
            "intersection" => Self::Intersection,
            "identity" => Self::Identity,
            "equal" => Self::Equal,
            _ => return None,
        })
    }
}

#[derive(Clone, Copy)]
enum U8Field {
    Triage,
    Domain,
    Representation,
    Subtype,
    CompoundKind,
}

#[derive(Clone, Copy)]
enum BoolField {
    HasGps,
    HasAudio,
    IsMissing,
    AiPrivacyBlocked,
    FontActivated,
    QualEyesClosed,
    QualIsUtility,
    ToneBlackLifted,
}

#[derive(Clone, Copy)]
enum RatingOp {
    Eq,
    Ne,
    Ge,
}

#[derive(Clone, Copy)]
enum FontCjkMode {
    Bit(u8),
    Any,
    None,
}

enum PredNode {
    True,
    False,
    And(Box<[PredNode]>),
    Or(Box<[PredNode]>),
    Not(Box<PredNode>),
    Str { field: StrField, op: StrOp },
    Comments { op: StrOp },
    FolderName { names: HashMap<String, String>, op: StrOp },
    AudioKeyCamelot { target: &'static str, neg: bool },
    VideoLogProfile { op: StrOp },
    Num { field: NumField, op: NumOp, t1: f64, t2: f64, eq_tol: f64 },
    LastViewedDays { now_ms: f64, op: NumOp, t1: f64, t2: f64 },
    Date { field: DateField, op: DateOp, t1: f64, t2: f64 },
    Bitmask { kind: MaskKind, op: SetOp, req: u64 },
    Set { kind: SetKind, op: SetOp, val_set: HashSet<String>, groups: Box<[HashSet<String>]> },
    TypeOther { neg: bool },
    TypeGroup { set: &'static HashSet<&'static str>, neg: bool },
    TypeExact { val: String, neg: bool },
    Rating { op: RatingOp, target: i64 },
    ShapeCustom { ratio: f64, neg: bool },
    ShapeNamed { val: String, neg: bool },
    U8Eq { field: U8Field, target: u8, neg: bool },
    BoolEq { field: BoolField, want: bool, neg: bool },
    AspectRatio { target: AspectTarget, neg: bool },
    ResolutionTier { want_rank: u8, neg: bool },
    FontStyle { target: String, neg: bool },
    FontCjk { mode: FontCjkMode, neg: bool },
    C2paSource { target: &'static str, neg: bool },
    ToneClass { target: String, neg: bool },
    SplitTone { target: String, neg: bool },
    ColorHue { op: NumOp, t1: f64, t2: f64 },
    ColorGrayscale,
    ColorOklab { target_rgb: [u8; 3], target_ok: [f32; 3], dist_sq_lim: f32 },
}

impl PredNode {
    fn uses_watch_stats(&self) -> bool {
        match self {
            Self::Num { field: NumField::PlayCount, .. } | Self::LastViewedDays { .. } => true,
            Self::And(xs) | Self::Or(xs) => xs.iter().any(Self::uses_watch_stats),
            Self::Not(inner) => inner.uses_watch_stats(),
            _ => false,
        }
    }

    fn uses_sparse_maps(&self) -> bool {
        match self {
            Self::Comments { .. }
            | Self::LastViewedDays { .. }
            | Self::C2paSource { .. }
            | Self::ToneClass { .. }
            | Self::SplitTone { .. }
            | Self::ColorHue { .. }
            | Self::Bitmask { kind: MaskKind::LinkKinds, .. }
            | Self::BoolEq {
                field:
                    BoolField::QualEyesClosed
                    | BoolField::QualIsUtility
                    | BoolField::ToneBlackLifted,
                ..
            }
            | Self::Num {
                field:
                    NumField::PlayCount
                    | NumField::QualAesthetic
                    | NumField::QualSharp
                    | NumField::QualBlur
                    | NumField::RevisionCount
                    | NumField::ToneKey
                    | NumField::ToneContrast
                    | NumField::ColorChroma
                    | NumField::ColorTemp,
                ..
            }
            | Self::Str {
                field:
                    StrField::VlmCaption
                    | StrField::VlmStyle
                    | StrField::VlmLighting
                    | StrField::VlmMood,
                ..
            } => true,
            Self::And(xs) | Self::Or(xs) => xs.iter().any(Self::uses_sparse_maps),
            Self::Not(inner) => inner.uses_sparse_maps(),
            _ => false,
        }
    }

    #[inline]
    fn eval<T: EvalItem + ?Sized>(&self, m: &T) -> bool {
        match self {
            Self::True => true,
            Self::False => false,
            Self::And(xs) => xs.iter().all(|n| n.eval(m)),
            Self::Or(xs) => xs.iter().any(|n| n.eval(m)),
            Self::Not(n) => !n.eval(m),
            Self::Str { field, op } => {
                let cow: Cow<'_, str> = match field {
                    StrField::Name => match m.item_name_lower() {
                        Some(s) => Cow::Borrowed(s),
                        None => to_lower_cow(m.item_name()),
                    },
                    StrField::Url => to_lower_cow(m.item_url()),
                    StrField::Annotation => to_lower_cow(m.item_annotation()),
                    StrField::ExifCamera => m.item_exif_camera().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::ExifLens => m.item_exif_lens().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::ExifColorSpace => {
                        m.item_exif_color_space().map_or(Cow::Borrowed(""), to_lower_cow)
                    }
                    StrField::AiPrompt => m.item_ai_prompt().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AiModel => m.item_ai_model().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AiGenerator => m.item_ai_generator().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AiSampler => m.item_ai_sampler().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AiSeed => m.item_ai_seed().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::FontFamily => m.item_font_family().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::FontLicense => m.item_font_license().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AudioKey => m.item_audio_key().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AudioUcs => m.item_audio_ucs().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::AigcArch => m.item_aigc_arch().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::CodeLang => m.item_code_lang().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::VideoCodec => m.item_video_codec().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::VlmCaption => m.item_vlm_caption().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::VlmStyle => m.item_vlm_style().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::VlmLighting => m.item_vlm_lighting().map_or(Cow::Borrowed(""), to_lower_cow),
                    StrField::VlmMood => m.item_vlm_mood().map_or(Cow::Borrowed(""), to_lower_cow),
                };
                op.matches(cow.as_ref())
            }
            Self::Comments { op } => {
                let ann = m.item_annotation().trim();
                let bm = m.item_video_bookmark_text().map(str::trim).unwrap_or("");
                let extra = m.item_comments().map(str::trim).unwrap_or("");
                let mut non_empty: [&str; 3] = [""; 3];
                let mut n = 0usize;
                for s in [ann, bm, extra] {
                    if !s.is_empty() {
                        non_empty[n] = s;
                        n += 1;
                    }
                }
                match n {
                    0 => op.matches(""),
                    1 => op.matches(to_lower_cow(non_empty[0]).as_ref()),
                    _ => {
                        let mut buf = String::with_capacity(
                            non_empty[..n].iter().map(|s| s.len() + 1).sum(),
                        );
                        for (i, s) in non_empty[..n].iter().enumerate() {
                            if i > 0 {
                                buf.push(' ');
                            }
                            buf.push_str(s);
                        }
                        op.matches(to_lower_cow(&buf).as_ref())
                    }
                }
            }
            Self::FolderName { names, op } => {
                let fids = m.item_folders();
                if fids.is_empty() {
                    op.matches("")
                } else if fids.len() == 1 {
                    op.matches(names.get(&fids[0]).map(String::as_str).unwrap_or(""))
                } else {
                    let mut buf = String::new();
                    for (i, fid) in fids.iter().enumerate() {
                        if i > 0 {
                            buf.push(' ');
                        }
                        if let Some(nm) = names.get(fid) {
                            buf.push_str(nm);
                        }
                    }
                    op.matches(&buf)
                }
            }
            Self::AudioKeyCamelot { target, neg } => {
                let hit = m.item_audio_key().is_some_and(|k| {
                    k.eq_ignore_ascii_case(target) || normalize_key_to_camelot(k) == Some(*target)
                });
                hit ^ *neg
            }
            Self::VideoLogProfile { op } => match m.item_video_log_profile() {
                Some(s) => with_alnum_lower(s, |norm| op.matches(norm)),
                None => op.matches(""),
            },
            Self::Num { field, op, t1, t2, eq_tol } => {
                let val = match field {
                    NumField::Width => Some(m.item_width()),
                    NumField::Height => Some(m.item_height()),
                    NumField::Size => Some(m.item_size()),
                    NumField::Duration => m.item_duration(),
                    NumField::Bpm => m.item_audio_bpm(),
                    NumField::AudioLufs => m.item_audio_lufs(),
                    NumField::MeshTriangles => m.item_mesh_triangles(),
                    NumField::PageCount => m.item_page_count(),
                    NumField::VideoFps => m.item_video_fps(),
                    NumField::VideoBitrate => m.item_video_bitrate_kbps(),
                    NumField::VideoBookmarks => Some(m.item_video_bookmark_count() as f64),
                    NumField::PlayCount => Some(m.item_play_count() as f64),
                    NumField::ExifIso => m.item_exif_iso(),
                    NumField::ExifAperture => m.item_exif_aperture(),
                    NumField::ExifFocalLength => m.item_exif_focal_length(),
                    NumField::ExifShutter => m.item_exif_shutter(),
                    NumField::AiSteps => m.item_ai_steps(),
                    NumField::AiCfg => m.item_ai_cfg(),
                    NumField::MemberCount => Some(m.item_member_count() as f64),
                    NumField::QualAesthetic => m.item_qual_aesthetic(),
                    NumField::QualSharp => m.item_qual_sharp(),
                    NumField::QualBlur => m.item_qual_blur(),
                    NumField::RevisionCount => Some(m.item_revision_count() as f64),
                    NumField::ToneKey => m.item_tone_key(),
                    NumField::ToneContrast => m.item_tone_contrast(),
                    NumField::ColorChroma => m.item_color_chroma(),
                    NumField::ColorTemp => m.item_color_temp(),
                };
                val.is_some_and(|x| op.matches(x, *t1, *t2, *eq_tol))
            }
            Self::LastViewedDays { now_ms, op, t1, t2 } => {
                let Some(lv) = m.item_last_viewed_at_ms().filter(|&v| v > 0) else {
                    return false;
                };
                let x = ((*now_ms - lv as f64) / (DAY_MS as f64)).max(0.0);
                match op {
                    NumOp::Eq => {
                        if t1.fract() == 0.0 {
                            (x.floor() - *t1).abs() == 0.0
                        } else {
                            (x - *t1).abs() <= 1e-6
                        }
                    }
                    _ => op.matches(x, *t1, *t2, 0.0),
                }
            }
            Self::Date { field, op, t1, t2 } => {
                let val = match field {
                    DateField::Btime => m.item_btime(),
                    DateField::Mtime => m.item_mtime(),
                    DateField::TakenAt => m.item_exif_taken_at_ms(),
                };
                val.filter(|&x| x != 0.0).is_some_and(|x| match op {
                    DateOp::RangeHalfOpen => *t1 <= x && x < *t2,
                    DateOp::Le => x <= *t2,
                    DateOp::Ge => x >= *t1,
                    DateOp::RangeClosed => *t1 <= x && x <= *t2,
                })
            }
            Self::Bitmask { kind, op, req } => {
                let actual = match kind {
                    MaskKind::Traits => m.item_traits(),
                    MaskKind::PbrSlots => m.item_pbr_slots_mask() as u64,
                    MaskKind::LinkKinds => m.item_link_kinds_mask() as u64,
                };
                match op {
                    SetOp::Empty => actual == 0,
                    SetOp::NotEmpty => actual != 0,
                    SetOp::Union => (actual & *req) != 0,
                    SetOp::Intersection => (actual & *req) == *req,
                    SetOp::Identity => (actual & *req) == 0,
                    SetOp::Equal => actual == *req,
                }
            }
            Self::Set { kind, op, val_set, groups } => {
                let (cur, is_low) = match kind {
                    SetKind::Tags => match m.item_tags_lower() {
                        Some(tl) => (tl, true),
                        None => (m.item_tags(), false),
                    },
                    SetKind::Folders => (m.item_folders(), false),
                    SetKind::People => (m.item_people(), false),
                    SetKind::Loras => (m.item_ai_loras(), false),
                };
                match op {
                    SetOp::Empty => cur.is_empty(),
                    SetOp::NotEmpty => !cur.is_empty(),
                    SetOp::Union => !cur.is_empty() && slice_hits_any(cur, is_low, *kind, val_set),
                    SetOp::Intersection => {
                        !cur.is_empty() && groups.iter().all(|g| slice_hits_any(cur, is_low, *kind, g))
                    }
                    SetOp::Identity => cur.is_empty() || !slice_hits_any(cur, is_low, *kind, val_set),
                    SetOp::Equal => {
                        !cur.is_empty()
                            && slice_all_in(cur, is_low, *kind, val_set)
                            && groups.iter().all(|g| slice_hits_any(cur, is_low, *kind, g))
                    }
                }
            }
            Self::TypeOther { neg } => {
                let ext = ext_low(m);
                (format_key_lower(ext.as_ref()) == "other") ^ *neg
            }
            Self::TypeGroup { set, neg } => {
                let ext = ext_low(m);
                (!ext.is_empty() && set.contains(ext.as_ref())) ^ *neg
            }
            Self::TypeExact { val, neg } => {
                let ext = ext_low(m);
                (!ext.is_empty() && ext.as_ref() == val.as_str()) ^ *neg
            }
            Self::Rating { op, target } => {
                let s = m.item_star().unwrap_or(0);
                match op {
                    RatingOp::Eq => s == *target,
                    RatingOp::Ne => s != *target,
                    RatingOp::Ge => s >= *target,
                }
            }
            Self::ShapeCustom { ratio, neg } => {
                let (iw, ih) = (m.item_width(), m.item_height());
                if iw == 0.0 || ih == 0.0 {
                    false
                } else {
                    (((iw / ih) - *ratio).abs() < 1e-6) ^ *neg
                }
            }
            Self::ShapeNamed { val, neg } => (shape_of(m.item_width(), m.item_height()) == val.as_str()) ^ *neg,
            Self::U8Eq { field, target, neg } => {
                let actual = match field {
                    U8Field::Triage => m.item_triage(),
                    U8Field::Domain => m.item_domain(),
                    U8Field::Representation => m.item_representation(),
                    U8Field::Subtype => m.item_subtype(),
                    U8Field::CompoundKind => m.item_compound_kind(),
                };
                (actual == *target) ^ *neg
            }
            Self::BoolEq { field, want, neg } => {
                let actual = match field {
                    BoolField::HasGps => m.item_exif_has_gps(),
                    BoolField::HasAudio => m
                        .item_video_has_audio()
                        .unwrap_or_else(|| (m.item_traits() & trait_bits::HAS_AUDIO) != 0),
                    BoolField::IsMissing => m.item_is_missing(),
                    BoolField::AiPrivacyBlocked => m.item_ai_privacy_blocked(),
                    BoolField::FontActivated => m.item_font_activated(),
                    BoolField::QualEyesClosed => m.item_qual_eyes_closed(),
                    BoolField::QualIsUtility => m.item_qual_is_utility(),
                    BoolField::ToneBlackLifted => m.item_tone_black_lifted(),
                };
                (actual == *want) ^ *neg
            }
            Self::AspectRatio { target, neg } => {
                aspect_ratio_matches_compiled(m.item_width(), m.item_height(), *target) ^ *neg
            }
            Self::ResolutionTier { want_rank, neg } => {
                resolution_tier_rank(m.item_width(), m.item_height())
                    .is_some_and(|(rk, _)| rk == *want_rank)
                    ^ *neg
            }
            Self::FontStyle { target, neg } => {
                m.item_font_style()
                    .is_some_and(|s| canon_font_style(s).as_ref() == target.as_str())
                    ^ *neg
            }
            Self::FontCjk { mode, neg } => {
                let hit = match mode {
                    FontCjkMode::Bit(bit) => (m.item_font_cjk_mask() & *bit) != 0,
                    FontCjkMode::Any => {
                        m.item_font_cjk_mask() != 0 || (m.item_traits() & trait_bits::FONT_CJK) != 0
                    }
                    FontCjkMode::None => {
                        m.item_font_cjk_mask() == 0 && (m.item_traits() & trait_bits::FONT_CJK) == 0
                    }
                };
                hit ^ *neg
            }
            Self::C2paSource { target, neg } => {
                (m.item_c2pa_source().eq_ignore_ascii_case(target)) ^ *neg
            }
            Self::ToneClass { target, neg } => {
                let hit = if target == "full-bimodal" {
                    m.item_tone_bimodal()
                } else {
                    m.item_tone_class()
                        .is_some_and(|c| c.eq_ignore_ascii_case(target))
                };
                hit ^ *neg
            }
            Self::SplitTone { target, neg } => {
                let actual = m.item_split_tone();
                let hit = actual.eq_ignore_ascii_case(target)
                    || (target == "cool-shadow" && actual.eq_ignore_ascii_case("teal-orange"))
                    || (target == "warm-highlight" && actual.eq_ignore_ascii_case("teal-orange"));
                hit ^ *neg
            }
            Self::ColorHue { op, t1, t2 } => {
                let Some(h_raw) = m.item_color_hue() else {
                    return false;
                };
                let h = h_raw.rem_euclid(360.0);
                match op {
                    NumOp::Between => {
                        let lo = t1.rem_euclid(360.0);
                        let hi = t2.rem_euclid(360.0);
                        if (*t2 - *t1).abs() >= 359.5 {
                            true
                        } else if lo <= hi {
                            h >= lo && h <= hi
                        } else {
                            // Circular wrap-around across 0 deg red boundary (e.g. [340, 20])
                            h >= lo || h <= hi
                        }
                    }
                    _ => op.matches(h, *t1, *t2, 0.5),
                }
            }
            Self::ColorGrayscale => eval_color_grayscale(m),
            Self::ColorOklab { target_rgb, target_ok, dist_sq_lim } => {
                eval_color_oklab(m, *target_rgb, *target_ok, *dist_sq_lim)
            }
        }
    }
}

#[inline]
fn ext_low<T: EvalItem + ?Sized>(m: &T) -> Cow<'_, str> {
    match m.item_ext_lower() {
        Some(e) => Cow::Borrowed(e),
        None => to_lower_cow(m.item_ext()),
    }
}

#[inline]
fn item_in_set(x: &str, is_low: bool, kind: SetKind, set: &HashSet<String>) -> bool {
    if is_low {
        set.contains(x)
    } else if kind == SetKind::Loras {
        let low = to_lower_cow(x);
        set.contains(low.as_ref()) || low.split_once(':').is_some_and(|(base, _)| set.contains(base))
    } else {
        set.contains(to_lower_cow(x).as_ref())
    }
}

#[inline]
fn slice_hits_any(slice: &[String], is_low: bool, kind: SetKind, set: &HashSet<String>) -> bool {
    slice.iter().any(|x| item_in_set(x, is_low, kind, set))
}

#[inline]
fn slice_all_in(slice: &[String], is_low: bool, kind: SetKind, set: &HashSet<String>) -> bool {
    slice.iter().all(|x| item_in_set(x, is_low, kind, set))
}

#[inline]
fn check_grayscale_iter(mut it: impl Iterator<Item = ([u8; 3], f64)>) -> bool {
    let mut seen = false;
    while let Some((rgb, ratio)) = it.next() {
        if ratio < 2.0 {
            continue;
        }
        seen = true;
        if !is_grayscale_rgb(rgb) {
            return false;
        }
    }
    seen
}

#[inline]
fn eval_color_grayscale<T: EvalItem + ?Sized>(m: &T) -> bool {
    if let Some(cpals) = m.item_palettes_compact() {
        if !cpals.is_empty() {
            return check_grayscale_iter(cpals.iter().rev().map(|&(c, r)| (c, (r as f64) / 100.0)));
        }
        return m.item_dominant_rgb().is_some_and(is_grayscale_rgb);
    }
    let pals = m.item_palettes();
    if pals.is_empty() {
        return m.item_dominant_rgb().is_some_and(is_grayscale_rgb);
    }
    check_grayscale_iter(pals.iter().rev().copied())
}

#[inline]
fn check_oklab_iter(
    len: usize,
    first: [u8; 3],
    it: impl Iterator<Item = ([u8; 3], f64)>,
    target_rgb: [u8; 3],
    target_ok: [f32; 3],
    dist_sq_lim: f32,
) -> bool {
    if first == target_rgb {
        return true;
    }
    let min_ratio = COLOR_MAIN_RATIO * 0.45;
    for (rgb, ratio) in it.take(4) {
        if ratio < min_ratio && len > 1 {
            continue;
        }
        if oklab_dist_sq(rgb_to_oklab(rgb), target_ok) <= dist_sq_lim {
            return true;
        }
    }
    false
}

#[inline]
fn eval_color_oklab<T: EvalItem + ?Sized>(
    m: &T,
    target_rgb: [u8; 3],
    target_ok: [f32; 3],
    dist_sq_lim: f32,
) -> bool {
    if let Some(cpals) = m.item_palettes_compact() {
        if cpals.is_empty() {
            return m.item_dominant_rgb().is_some_and(|rgb| {
                rgb == target_rgb || oklab_dist_sq(rgb_to_oklab(rgb), target_ok) <= dist_sq_lim
            });
        }
        return check_oklab_iter(
            cpals.len(),
            cpals[0].0,
            cpals.iter().map(|&(c, r)| (c, (r as f64) / 100.0)),
            target_rgb,
            target_ok,
            dist_sq_lim,
        );
    }
    let pals = m.item_palettes();
    if pals.is_empty() {
        return false;
    }
    check_oklab_iter(pals.len(), pals[0].0, pals.iter().copied(), target_rgb, target_ok, dist_sq_lim)
}

pub struct CompiledConditions {
    root: PredNode,
    uses_watch: bool,
    uses_sparse: bool,
}

impl CompiledConditions {
    #[inline]
    pub fn matches(&self, item: &dyn EvalItem) -> bool {
        self.root.eval(item)
    }

    /// Monomorphized zero-vtable entry point for hot 500k loops (`query.rs`).
    #[inline]
    pub fn matches_ref<T: EvalItem>(&self, item: &T) -> bool {
        self.root.eval(item)
    }

    /// `true` iff any compiled rule reads `playCount` or `lastViewedDays`, allowing `query.rs`
    /// to skip per-item `watch_stats` HashMap lookups across 500k items when unused.
    #[inline]
    pub fn uses_watch_stats(&self) -> bool {
        self.uses_watch
    }

    /// `true` iff any compiled rule reads any `Library` sparse map (`watch_stats`, `comments`/bookmarks,
    /// Vision quality, VLM enrichment, `linkKind`, `revisionCount`, `c2paSource`).
    #[inline]
    pub fn uses_sparse_maps(&self) -> bool {
        self.uses_sparse
    }
}

fn day_bounds_ms(v: f64) -> Option<(f64, f64)> {
    let d = local_date_of(v)?;
    let nd = d + Duration::days(1);
    let lo_dt = Local.from_local_datetime(&d.and_hms_opt(0, 0, 0)?).earliest()?;
    let hi_dt = Local.from_local_datetime(&nd.and_hms_opt(0, 0, 0)?).earliest()?;
    Some((lo_dt.timestamp_millis() as f64, hi_dt.timestamp_millis() as f64))
}

fn parse_pair(rule: &Value) -> (f64, f64) {
    let arr = match rule.get("value") {
        Some(Value::Number(n)) => {
            let a = n.as_f64().filter(|x| x.is_finite()).unwrap_or(0.0);
            return (a, a);
        }
        Some(Value::Array(a)) if !a.is_empty() => a,
        _ => return (0.0, 0.0),
    };
    let a = arr[0].as_f64().filter(|x| x.is_finite()).unwrap_or(0.0);
    let b = arr.get(1).and_then(|x| x.as_f64()).filter(|x| x.is_finite()).unwrap_or(a);
    (a, b)
}

fn parse_set_terms(rule: &Value) -> Vec<String> {
    match rule.get("value") {
        Some(Value::String(s)) => vec![s.to_lowercase()],
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|v| v.as_str().map(str::to_lowercase))
            .collect(),
        _ => Vec::new(),
    }
}

fn compile_bitmask_rule(
    kind: MaskKind,
    method: &str,
    rule: &Value,
    parse_bit: fn(&str) -> Option<u64>,
) -> PredNode {
    let Some(op) = SetOp::from_method(method) else {
        return PredNode::False;
    };
    if matches!(op, SetOp::Empty | SetOp::NotEmpty) {
        return PredNode::Bitmask { kind, op, req: 0 };
    }
    let mut req = 0u64;
    for t in parse_set_terms(rule) {
        match parse_bit(&t) {
            Some(bit) => req |= bit,
            None => return PredNode::False,
        }
    }
    if req == 0 {
        return PredNode::False;
    }
    PredNode::Bitmask { kind, op, req }
}

fn compile_rule(rule: &Value, ctx: &EvalContext<'_>, now_ms: f64) -> PredNode {
    let Some(prop_raw) = rule.get("property").and_then(|v| v.as_str()) else {
        return PredNode::False;
    };
    let prop = canon_prop(prop_raw);
    let Some(d) = prop_def(prop) else {
        return PredNode::False;
    };
    if d.unsupported {
        return PredNode::False;
    }
    let method = rule.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let raw_str = rule.get("value").and_then(|v| v.as_str()).unwrap_or("");

    if prop == "folderName" {
        let Some(op) = StrOp::compile(method, raw_str) else {
            return PredNode::False;
        };
        let names = ctx
            .folder_names
            .iter()
            .map(|(k, v)| (k.clone(), v.to_lowercase()))
            .collect();
        return PredNode::FolderName { names, op };
    }

    match d.kind {
        PropKind::String => {
            let field_name = d.field.unwrap_or("");
            if field_name == "comments" {
                return match StrOp::compile(method, raw_str) {
                    Some(op) => PredNode::Comments { op },
                    None => PredNode::False,
                };
            }
            if field_name == "_audio_key" && matches!(method, "equal" | "unequal" | "contain") {
                if let Some(target) = normalize_key_to_camelot(raw_str) {
                    return PredNode::AudioKeyCamelot { target, neg: method == "unequal" };
                }
            }
            if field_name == "_video_log_profile" {
                let norm_val: String = with_alnum_lower(raw_str, str::to_string);
                return match StrOp::compile(method, &norm_val) {
                    Some(op) => PredNode::VideoLogProfile { op },
                    None => PredNode::False,
                };
            }
            let field = match field_name {
                "name" => StrField::Name,
                "url" => StrField::Url,
                "annotation" => StrField::Annotation,
                "_exif_camera" => StrField::ExifCamera,
                "_exif_lens" => StrField::ExifLens,
                "_exif_colorSpace" => StrField::ExifColorSpace,
                "_ai_prompt" => StrField::AiPrompt,
                "_ai_model" => StrField::AiModel,
                "_ai_generator" => StrField::AiGenerator,
                "_ai_sampler" => StrField::AiSampler,
                "_ai_seed" => StrField::AiSeed,
                "_font_family" => StrField::FontFamily,
                "_font_license" => StrField::FontLicense,
                "_audio_key" => StrField::AudioKey,
                "_audio_ucs" => StrField::AudioUcs,
                "_aigc_arch" => StrField::AigcArch,
                "_code_lang" => StrField::CodeLang,
                "_video_codec" => StrField::VideoCodec,
                "_vlm_caption" => StrField::VlmCaption,
                "_vlm_style" => StrField::VlmStyle,
                "_vlm_lighting" => StrField::VlmLighting,
                "_vlm_mood" => StrField::VlmMood,
                _ => return PredNode::False,
            };
            match StrOp::compile(method, raw_str) {
                Some(op) => PredNode::Str { field, op },
                None => PredNode::False,
            }
        }
        PropKind::Number => {
            let Some(op) = NumOp::from_method(method) else {
                return PredNode::False;
            };
            let field_name = d.field.unwrap_or("");
            let scale = if !d.unit.is_empty() {
                let u = rule
                    .get("unit")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .or(d.unit_default)
                    .unwrap_or(d.unit[0]);
                match field_name {
                    "size" => if u == "kb" { 1024.0 } else { 1024.0 * 1024.0 },
                    "_video_bitrate" => if u.eq_ignore_ascii_case("mbps") { 1000.0 } else { 1.0 },
                    _ => match u {
                        "m" => 60.0,
                        "h" => 3600.0,
                        _ => 1.0,
                    },
                }
            } else {
                1.0
            };
            let (v1, v2) = parse_pair(rule);
            let (t1, t2) = (v1 * scale, v2 * scale);
            if field_name == "_last_viewed_days" {
                return PredNode::LastViewedDays { now_ms, op, t1, t2 };
            }
            if field_name == "_color_hue" {
                return PredNode::ColorHue { op, t1, t2 };
            }
            let field = match field_name {
                "width" => NumField::Width,
                "height" => NumField::Height,
                "size" => NumField::Size,
                "duration" => NumField::Duration,
                "bpm" => NumField::Bpm,
                "_audio_lufs" => NumField::AudioLufs,
                "_mesh_triangles" => NumField::MeshTriangles,
                "_page_count" => NumField::PageCount,
                "_video_fps" => NumField::VideoFps,
                "_video_bitrate" => NumField::VideoBitrate,
                "_video_bookmarks" => NumField::VideoBookmarks,
                "_play_count" => NumField::PlayCount,
                "_exif_iso" => NumField::ExifIso,
                "_exif_aperture" => NumField::ExifAperture,
                "_exif_focalLength" => NumField::ExifFocalLength,
                "_exif_shutter" => NumField::ExifShutter,
                "_ai_steps" => NumField::AiSteps,
                "_ai_cfg" => NumField::AiCfg,
                "_memberCount" => NumField::MemberCount,
                "_qual_aesthetic" => NumField::QualAesthetic,
                "_qual_sharp" => NumField::QualSharp,
                "_qual_blur" => NumField::QualBlur,
                "_rev_count" => NumField::RevisionCount,
                "_tone_key" => NumField::ToneKey,
                "_tone_contrast" => NumField::ToneContrast,
                "_color_chroma" => NumField::ColorChroma,
                "_color_temp" => NumField::ColorTemp,
                _ => return PredNode::False,
            };
            let eq_tol = if matches!(field, NumField::VideoFps) {
                0.15
            } else if matches!(
                field,
                NumField::QualAesthetic | NumField::QualSharp | NumField::QualBlur
            ) {
                1e-4
            } else {
                0.0
            };
            PredNode::Num { field, op, t1, t2, eq_tol }
        }
        PropKind::Date => {
            let field = match d.field.unwrap_or("mtime") {
                "btime" => DateField::Btime,
                "_exif_takenAt" => DateField::TakenAt,
                _ => DateField::Mtime,
            };
            let (v1, v2) = parse_pair(rule);
            match method {
                "on" => match day_bounds_ms(v1) {
                    Some((lo, hi)) => PredNode::Date { field, op: DateOp::RangeHalfOpen, t1: lo, t2: hi },
                    None => PredNode::False,
                },
                "before" => PredNode::Date { field, op: DateOp::Le, t1: 0.0, t2: v1 + DAY_MS as f64 },
                "after" => PredNode::Date { field, op: DateOp::Ge, t1: v1, t2: 0.0 },
                "between" => PredNode::Date { field, op: DateOp::RangeClosed, t1: v1, t2: v2 + DAY_MS as f64 },
                "within" => PredNode::Date { field, op: DateOp::Ge, t1: now_ms - v1 * (DAY_MS as f64), t2: 0.0 },
                _ => PredNode::False,
            }
        }
        PropKind::Set if d.field == Some("_traits") => {
            compile_bitmask_rule(MaskKind::Traits, method, rule, trait_bit_from_name)
        }
        PropKind::Set if d.field == Some("_pbr_slots") => {
            compile_bitmask_rule(MaskKind::PbrSlots, method, rule, |t| pbr_slot_name_to_mask(t).map(u64::from))
        }
        PropKind::Set if d.field == Some("_link_kinds") => {
            compile_bitmask_rule(MaskKind::LinkKinds, method, rule, |t| link_kind_bit(t).map(u64::from))
        }
        PropKind::Set => {
            let Some(op) = SetOp::from_method(method) else {
                return PredNode::False;
            };
            let kind = match d.field.unwrap_or("tags") {
                "folders" => SetKind::Folders,
                "_people" => SetKind::People,
                "_ai_loras" => SetKind::Loras,
                _ => SetKind::Tags,
            };
            if matches!(op, SetOp::Empty | SetOp::NotEmpty) {
                return PredNode::Set { kind, op, val_set: HashSet::new(), groups: Box::new([]) };
            }
            let raw_terms = parse_set_terms(rule);
            if raw_terms.is_empty() {
                return PredNode::False;
            }
            let groups: Vec<HashSet<String>> =
                if kind == SetKind::Tags && (ctx.tag_synonyms.is_some() || ctx.tag_parents.is_some()) {
                    raw_terms
                        .iter()
                        .map(|t| expand_tag_ontology_term(t, ctx.tag_synonyms, ctx.tag_parents))
                        .collect()
                } else {
                    raw_terms.into_iter().map(|t| [t].into_iter().collect()).collect()
                };
            let val_set: HashSet<String> = groups.iter().flat_map(|g| g.iter().cloned()).collect();
            PredNode::Set { kind, op, val_set, groups: groups.into_boxed_slice() }
        }
        PropKind::Color => {
            if method == "grayscale" {
                return PredNode::ColorGrayscale;
            }
            let Some(target_rgb) = rule.get("value").and_then(value_to_rgb) else {
                return PredNode::False;
            };
            let dist_sq_lim = if method == "accuracy" {
                OKLAB_ACCURACY_DIST_SQ
            } else {
                OKLAB_SIMILAR_DIST_SQ
            };
            PredNode::ColorOklab {
                target_rgb,
                target_ok: rgb_to_oklab(target_rgb),
                dist_sq_lim,
            }
        }
        PropKind::Enum => {
            let neg = method == "unequal";
            match prop {
                "type" => {
                    let val = raw_str.to_lowercase();
                    if val == "other" {
                        PredNode::TypeOther { neg }
                    } else if let Some(set) = type_set(&val) {
                        PredNode::TypeGroup { set, neg }
                    } else {
                        PredNode::TypeExact { val, neg }
                    }
                }
                "rating" => {
                    let val = rule.get("value");
                    if val.and_then(|v| v.as_str()) == Some("none") {
                        return PredNode::Rating {
                            op: if neg { RatingOp::Ne } else { RatingOp::Eq },
                            target: 0,
                        };
                    }
                    let Some(target) = val.and_then(|v| {
                        v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse::<i64>().ok()))
                    }) else {
                        return PredNode::False;
                    };
                    let op = match method {
                        "equal" => RatingOp::Eq,
                        "unequal" => RatingOp::Ne,
                        "contain" => RatingOp::Ge,
                        _ => return PredNode::False,
                    };
                    PredNode::Rating { op, target }
                }
                "shape" => {
                    if raw_str == "custom" {
                        let rw = rule.get("width").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let rh = rule.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        if rw == 0.0 || rh == 0.0 {
                            PredNode::False
                        } else {
                            PredNode::ShapeCustom { ratio: rw / rh, neg }
                        }
                    } else {
                        PredNode::ShapeNamed { val: raw_str.to_string(), neg }
                    }
                }
                "triage" => {
                    let target = match raw_str.to_ascii_lowercase().as_str() {
                        "pick" | "1" => 1,
                        "reject" | "2" => 2,
                        _ => 0,
                    };
                    PredNode::U8Eq { field: U8Field::Triage, target, neg }
                }
                "domain" => AssetDomain::from_key(raw_str).map_or(PredNode::False, |v| {
                    PredNode::U8Eq { field: U8Field::Domain, target: v as u8, neg }
                }),
                "representation" => AssetRepresentation::from_key(raw_str).map_or(PredNode::False, |v| {
                    PredNode::U8Eq { field: U8Field::Representation, target: v as u8, neg }
                }),
                "subtype" => AssetSubtype::from_key(raw_str).map_or(PredNode::False, |v| {
                    PredNode::U8Eq { field: U8Field::Subtype, target: v as u8, neg }
                }),
                "compoundKind" => CompoundKind::from_key(raw_str).map_or(PredNode::False, |v| {
                    PredNode::U8Eq { field: U8Field::CompoundKind, target: v as u8, neg }
                }),
                "hasGps" => PredNode::BoolEq {
                    field: BoolField::HasGps,
                    want: rule.get("value").and_then(Value::as_str).unwrap_or("true").eq_ignore_ascii_case("true"),
                    neg,
                },
                "hasAudio" => PredNode::BoolEq {
                    field: BoolField::HasAudio,
                    want: rule.get("value").and_then(Value::as_str).unwrap_or("true").eq_ignore_ascii_case("true"),
                    neg,
                },
                "isMissing" => PredNode::BoolEq {
                    field: BoolField::IsMissing,
                    want: rule.get("value").and_then(Value::as_str).unwrap_or("true").eq_ignore_ascii_case("true"),
                    neg,
                },
                "aiPrivacy" => PredNode::BoolEq {
                    field: BoolField::AiPrivacyBlocked,
                    want: rule.get("value").and_then(Value::as_str).unwrap_or("blocked").eq_ignore_ascii_case("blocked"),
                    neg,
                },
                "fontActivated" => match method {
                    "activate" => PredNode::BoolEq { field: BoolField::FontActivated, want: true, neg: false },
                    "deactivate" => PredNode::BoolEq { field: BoolField::FontActivated, want: false, neg: false },
                    _ => PredNode::False,
                },
                "aspectRatio" => compile_aspect_ratio(raw_str)
                    .map_or(PredNode::False, |target| PredNode::AspectRatio { target, neg }),
                "resolutionTier" => resolution_tier_name_to_rank(raw_str)
                    .map_or(PredNode::False, |want_rank| PredNode::ResolutionTier { want_rank, neg }),
                "fontStyle" => {
                    let target = canon_font_style(raw_str).into_owned();
                    if target.is_empty() {
                        PredNode::False
                    } else {
                        PredNode::FontStyle { target, neg }
                    }
                }
                "fontCjk" => {
                    let mode = match raw_str.trim().to_ascii_lowercase().as_str() {
                        "sc" | "hans" | "zh-hans" | "cn" | "chs" => FontCjkMode::Bit(1 << 0),
                        "tc" | "hant" | "zh-hant" | "tw" | "hk" | "cht" => FontCjkMode::Bit(1 << 1),
                        "jp" | "ja" | "ja-jp" => FontCjkMode::Bit(1 << 2),
                        "kr" | "ko" | "ko-kr" => FontCjkMode::Bit(1 << 3),
                        "any" | "cjk" | "true" => FontCjkMode::Any,
                        "none" | "false" => FontCjkMode::None,
                        _ => return PredNode::False,
                    };
                    PredNode::FontCjk { mode, neg }
                }
                "eyesClosed" => PredNode::BoolEq {
                    field: BoolField::QualEyesClosed,
                    want: rule
                        .get("value")
                        .and_then(Value::as_str)
                        .unwrap_or("true")
                        .eq_ignore_ascii_case("true"),
                    neg,
                },
                "isUtility" => PredNode::BoolEq {
                    field: BoolField::QualIsUtility,
                    want: rule
                        .get("value")
                        .and_then(Value::as_str)
                        .unwrap_or("true")
                        .eq_ignore_ascii_case("true"),
                    neg,
                },
                "c2paSource" => normalize_c2pa_source(raw_str)
                    .map_or(PredNode::False, |target| PredNode::C2paSource { target, neg }),
                "toneClass" => PredNode::ToneClass {
                    target: raw_str.trim().to_ascii_lowercase(),
                    neg,
                },
                "splitTone" => PredNode::SplitTone {
                    target: raw_str.trim().to_ascii_lowercase(),
                    neg,
                },
                "blackLifted" => PredNode::BoolEq {
                    field: BoolField::ToneBlackLifted,
                    want: rule
                        .get("value")
                        .and_then(Value::as_str)
                        .unwrap_or("true")
                        .eq_ignore_ascii_case("true"),
                    neg,
                },
                _ => PredNode::False,
            }
        }
    }
}

fn compile_cond(cond: &Value, ctx: &EvalContext<'_>, now_ms: f64, depth: usize) -> PredNode {
    if depth > 8 {
        return PredNode::False;
    }
    let Some(obj) = cond.as_object() else {
        return PredNode::False;
    };
    let Some(rules) = obj.get("rules").and_then(|v| v.as_array()) else {
        return PredNode::False;
    };
    if rules.is_empty() {
        return PredNode::False;
    }
    let mut preds: Vec<PredNode> = rules
        .iter()
        .map(|r| {
            if r.get("rules").is_some() {
                compile_cond(r, ctx, now_ms, depth + 1)
            } else {
                compile_rule(r, ctx, now_ms)
            }
        })
        .collect();
    let is_or = obj.get("match").and_then(|v| v.as_str()) == Some("OR");
    let neg = obj
        .get("boolean")
        .and_then(|v| v.as_str())
        .is_some_and(|s| s.trim().eq_ignore_ascii_case("FALSE"));
    let node = if preds.len() == 1 {
        preds.pop().unwrap()
    } else if is_or {
        PredNode::Or(preds.into_boxed_slice())
    } else {
        PredNode::And(preds.into_boxed_slice())
    };
    if neg { PredNode::Not(Box::new(node)) } else { node }
}

pub fn compile_conditions(conditions: &Value, ctx: &EvalContext<'_>) -> CompiledConditions {
    let arr = conditions_roots(conditions);
    if arr.is_empty() {
        return CompiledConditions {
            root: PredNode::True,
            uses_watch: false,
            uses_sparse: false,
        };
    }
    let now_ms = Local::now().timestamp_millis() as f64;
    let mut preds: Vec<PredNode> = arr.iter().map(|c| compile_cond(c, ctx, now_ms, 0)).collect();
    let root = if preds.len() == 1 {
        preds.pop().unwrap()
    } else {
        PredNode::And(preds.into_boxed_slice())
    };
    let uses_watch = root.uses_watch_stats();
    let uses_sparse = root.uses_sparse_maps();
    CompiledConditions {
        root,
        uses_watch,
        uses_sparse,
    }
}

/// Helper for direct evaluation against raw JSON item dicts (used by unit tests & CLI).
pub struct JsonEvalItem<'a>(pub &'a Value, pub Vec<([u8; 3], f64)>, pub Vec<String>, pub Vec<String>);

impl<'a> JsonEvalItem<'a> {
    pub fn wrap(v: &'a Value) -> Self {
        let str_arr = |k: &str| -> Vec<String> {
            v.get(k)
                .and_then(|x| x.as_array())
                .map(|a| a.iter().filter_map(|t| t.as_str().map(str::to_string)).collect())
                .unwrap_or_default()
        };
        let pals = v
            .get("palettes")
            .and_then(|x| x.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|p| {
                        let c = p.get("color").and_then(value_to_rgb)?;
                        let r = p.get("ratio").and_then(|x| x.as_f64()).unwrap_or(0.0);
                        Some((c, r))
                    })
                    .collect()
            })
            .unwrap_or_default();
        Self(v, pals, str_arr("tags"), str_arr("folders"))
    }

    fn dm_get(&self, top_keys: &[&str], dm_keys: &[&str]) -> Option<&Value> {
        for &k in top_keys {
            if let Some(v) = self.0.get(k) {
                return Some(v);
            }
        }
        let dm = self.0.get("domainMeta")?;
        for &k in dm_keys {
            if let Some(v) = dm.get(k) {
                return Some(v);
            }
        }
        None
    }
}

impl EvalItem for JsonEvalItem<'_> {
    fn item_name(&self) -> &str { self.0.get("name").and_then(Value::as_str).unwrap_or("") }
    fn item_url(&self) -> &str { self.0.get("url").and_then(Value::as_str).unwrap_or("") }
    fn item_annotation(&self) -> &str { self.0.get("annotation").and_then(Value::as_str).unwrap_or("") }
    fn item_ext(&self) -> &str { self.0.get("ext").and_then(Value::as_str).unwrap_or("") }
    fn item_star(&self) -> Option<i64> { self.0.get("star").and_then(Value::as_i64) }
    fn item_width(&self) -> f64 { self.0.get("width").and_then(Value::as_f64).unwrap_or(0.0) }
    fn item_height(&self) -> f64 { self.0.get("height").and_then(Value::as_f64).unwrap_or(0.0) }
    fn item_size(&self) -> f64 { self.0.get("size").and_then(Value::as_f64).unwrap_or(0.0) }
    fn item_duration(&self) -> Option<f64> { self.0.get("duration").and_then(Value::as_f64) }
    fn item_btime(&self) -> Option<f64> { self.0.get("btime").and_then(Value::as_f64) }
    fn item_mtime(&self) -> Option<f64> { self.0.get("mtime").and_then(Value::as_f64) }
    fn item_tags(&self) -> &[String] { &self.2 }
    fn item_folders(&self) -> &[String] { &self.3 }
    fn item_people(&self) -> &[String] { &[] }
    fn item_palettes(&self) -> &[([u8; 3], f64)] { &self.1 }
    fn item_traits(&self) -> u64 { self.0.get("traits").and_then(Value::as_u64).unwrap_or(0) }
    fn item_font_family(&self) -> Option<&str> { self.dm_get(&["fontFamily"], &["fontFamily"]).and_then(Value::as_str) }
    fn item_font_style(&self) -> Option<&str> {
        self.dm_get(&["fontStyle", "fontStyleCls"], &["fontStyleCls", "fontStyle"]).and_then(Value::as_str)
    }
    fn item_font_license(&self) -> Option<&str> { self.dm_get(&["fontLicense"], &["fontLicense"]).and_then(Value::as_str) }
    fn item_font_cjk_mask(&self) -> u8 {
        self.dm_get(&["fontCjkMask"], &["fontCjkMask"]).and_then(Value::as_u64).map_or(0, |v| v.min(255) as u8)
    }
    fn item_font_activated(&self) -> bool {
        self.dm_get(&["fontActivated"], &["fontActivated"]).and_then(Value::as_bool).unwrap_or(false)
    }
    fn item_audio_bpm(&self) -> Option<f64> { self.dm_get(&["bpm", "audioBpm"], &["audioBpm"]).and_then(Value::as_f64) }
    fn item_audio_key(&self) -> Option<&str> { self.dm_get(&["audioKey", "key"], &["audioKey"]).and_then(Value::as_str) }
    fn item_audio_lufs(&self) -> Option<f64> { self.dm_get(&["audioLufs", "lufs"], &["audioLufs"]).and_then(Value::as_f64) }
    fn item_audio_ucs(&self) -> Option<&str> {
        self.dm_get(&["audioUcs", "audioUcsCat", "ucs"], &["audioUcsCat"]).and_then(Value::as_str)
    }
    fn item_mesh_triangles(&self) -> Option<f64> { self.dm_get(&["meshTriangles"], &["meshTriangles"]).and_then(Value::as_f64) }
    fn item_pbr_slots_mask(&self) -> u16 {
        self.dm_get(&["pbrSlotsMask"], &["pbrSlotsMask"]).and_then(Value::as_u64).map_or(0, |v| v.min(u16::MAX as u64) as u16)
    }
    fn item_aigc_arch(&self) -> Option<&str> { self.dm_get(&["aigcArch"], &["aigcArch"]).and_then(Value::as_str) }
    fn item_code_lang(&self) -> Option<&str> { self.dm_get(&["codeLang"], &["codeLang"]).and_then(Value::as_str) }
    fn item_page_count(&self) -> Option<f64> { self.dm_get(&["pageCount"], &["pageCount"]).and_then(Value::as_f64) }
    fn item_video_fps(&self) -> Option<f64> { self.dm_get(&["fps"], &["fps"]).and_then(Value::as_f64) }
    fn item_video_codec(&self) -> Option<&str> { self.dm_get(&["videoCodec"], &["videoCodec"]).and_then(Value::as_str) }
    fn item_video_log_profile(&self) -> Option<&str> { self.dm_get(&["logProfile"], &["logProfile"]).and_then(Value::as_str) }
    fn item_video_bitrate_kbps(&self) -> Option<f64> {
        self.dm_get(&["videoBitrateKbps", "bitrateKbps"], &["bitrateKbps"]).and_then(Value::as_f64)
    }
    fn item_video_has_audio(&self) -> Option<bool> { self.dm_get(&["hasAudio"], &["hasAudio"]).and_then(Value::as_bool) }
    fn item_video_bookmark_count(&self) -> u16 {
        self.dm_get(&["videoBookmarkCount"], &["videoBookmarkCount"])
            .and_then(Value::as_u64)
            .or_else(|| self.0.get("videoBookmarks").and_then(Value::as_array).map(|a| a.len() as u64))
            .map_or(0, |n| n.min(u16::MAX as u64) as u16)
    }
    fn item_play_count(&self) -> u32 {
        self.0.get("playCount").or_else(|| self.0.get("pc"))
            .and_then(Value::as_u64)
            .map_or(0, |n| n.min(u32::MAX as u64) as u32)
    }
    fn item_last_viewed_at_ms(&self) -> Option<i64> {
        if let Some(ts) = self.0.get("lastViewedAtMs").or_else(|| self.0.get("lv"))
            .and_then(Value::as_i64)
            .filter(|&v| v > 0)
        {
            return Some(ts);
        }
        self.0
            .get("lastViewedDays")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite() && *v >= 0.0)
            .map(|days| (chrono::Utc::now().timestamp_millis() as f64 - days * (DAY_MS as f64)).round() as i64)
            .filter(|&ts| ts > 0)
    }
    fn item_video_bookmark_text(&self) -> Option<&str> {
        self.0.get("videoBookmarkText").and_then(Value::as_str)
    }
    fn item_comments(&self) -> Option<&str> {
        self.0.get("comments").and_then(Value::as_str)
    }
    fn item_qual_aesthetic(&self) -> Option<f64> {
        self.0
            .get("aestheticScore")
            .or_else(|| self.0.get("quality").and_then(|q| q.get("aestheticScore")))
            .and_then(Value::as_f64)
    }
    fn item_qual_sharp(&self) -> Option<f64> {
        self.0
            .get("sharpScore")
            .or_else(|| self.0.get("quality").and_then(|q| q.get("sharpScore")))
            .and_then(Value::as_f64)
    }
    fn item_qual_blur(&self) -> Option<f64> {
        self.0
            .get("blurScore")
            .or_else(|| self.0.get("quality").and_then(|q| q.get("blurScore")))
            .and_then(Value::as_f64)
    }
    fn item_qual_eyes_closed(&self) -> bool {
        self.0
            .get("eyesClosed")
            .or_else(|| self.0.get("quality").and_then(|q| q.get("eyesClosed")))
            .and_then(Value::as_bool)
            .unwrap_or(false)
    }
    fn item_qual_is_utility(&self) -> bool {
        self.0
            .get("isUtility")
            .or_else(|| self.0.get("quality").and_then(|q| q.get("isUtility")))
            .and_then(Value::as_bool)
            .unwrap_or(false)
    }
    fn item_vlm_caption(&self) -> Option<&str> {
        self.0
            .get("vlmCaption")
            .or_else(|| self.0.get("aiEnrichment").and_then(|a| a.get("caption")))
            .and_then(Value::as_str)
    }
    fn item_vlm_style(&self) -> Option<&str> {
        self.0
            .get("vlmStyle")
            .or_else(|| self.0.get("aiEnrichment").and_then(|a| a.get("style")))
            .and_then(Value::as_str)
    }
    fn item_vlm_lighting(&self) -> Option<&str> {
        self.0
            .get("vlmLighting")
            .or_else(|| self.0.get("aiEnrichment").and_then(|a| a.get("lighting")))
            .and_then(Value::as_str)
    }
    fn item_vlm_mood(&self) -> Option<&str> {
        self.0
            .get("vlmMood")
            .or_else(|| self.0.get("aiEnrichment").and_then(|a| a.get("mood")))
            .and_then(Value::as_str)
    }
    fn item_link_kinds_mask(&self) -> u8 {
        if let Some(m) = self.0.get("linkKindsMask").and_then(Value::as_u64) {
            return m.min(255) as u8;
        }
        let mut mask = 0u8;
        if let Some(arr) = self.0.get("linkKinds").and_then(Value::as_array) {
            for v in arr {
                if let Some(b) = v.as_str().and_then(link_kind_bit) {
                    mask |= b;
                }
            }
        }
        mask
    }
    fn item_revision_count(&self) -> u16 {
        self.0
            .get("revisionCount")
            .and_then(Value::as_u64)
            .map_or(0, |n| n.min(u16::MAX as u64) as u16)
    }
    fn item_c2pa_source(&self) -> &str {
        if let Some(s) = self
            .0
            .get("c2paSource")
            .or_else(|| self.0.get("c2pa").and_then(|c| c.get("digitalSourceType")))
            .and_then(Value::as_str)
        {
            if let Some(norm) = normalize_c2pa_source(s) {
                return norm;
            }
        }
        if (self.item_traits() & trait_bits::HAS_C2PA) != 0 {
            "unknown"
        } else {
            "none"
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::validate::validate_conditions;
    use serde_json::json;

    #[test]
    fn validate_and_eval_conditions() {
        let conds = json!([{
            "match": "AND",
            "boolean": "TRUE",
            "rules": [
                {"property": "type", "method": "equal", "value": "image"},
                {"property": "width", "method": ">=", "value": [1000, 0]},
                {"property": "tags", "method": "intersection", "value": ["UI"]},
                {"property": "color", "method": "similar", "value": "#3366CC"}
            ]
        }]);
        assert!(validate_conditions(&conds).is_ok());
        let fnames = HashMap::new();
        let compiled = compile_conditions(&conds, &EvalContext::simple(&fnames));
        assert!(!compiled.uses_watch_stats());
        let item = json!({
            "name": "hero",
            "ext": "png",
            "width": 1920,
            "height": 1080,
            "tags": ["ui", "banner"],
            "palettes": [{"color": [51, 102, 204], "ratio": 75.0}]
        });
        assert!(compiled.matches(&JsonEvalItem::wrap(&item)));
        let bad_cond = json!([{"match": "XOR", "rules": [{"property": "name", "method": "contain", "value": "a"}]}]);
        assert!(validate_conditions(&bad_cond).is_err());

        let mut syns = HashMap::new();
        syns.insert("ux".to_string(), "UI".to_string());
        let mut parents = HashMap::new();
        parents.insert("ui".to_string(), vec!["Design".to_string()]);
        let ctx_ont = EvalContext {
            folder_names: &fnames,
            tag_synonyms: Some(&syns),
            tag_parents: Some(&parents),
        };
        let cond_parent = json!([{"match": "AND", "rules": [{"property": "tags", "method": "union", "value": ["Design"]}]}]);
        let cond_syn = json!([{"match": "AND", "rules": [{"property": "tags", "method": "union", "value": ["ux"]}]}]);
        assert!(compile_conditions(&cond_parent, &ctx_ont).matches(&JsonEvalItem::wrap(&item)));
        assert!(compile_conditions(&cond_syn, &ctx_ont).matches(&JsonEvalItem::wrap(&item)));
    }

    #[test]
    fn eval_type_other_format_condition() {
        let fnames = HashMap::new();
        let eq_other = json!([{"match": "AND", "rules": [{"property": "type", "method": "equal", "value": "other"}]}]);
        let ne_other = json!([{"match": "AND", "rules": [{"property": "type", "method": "unequal", "value": "other"}]}]);
        assert!(validate_conditions(&eq_other).is_ok());
        assert!(validate_conditions(&ne_other).is_ok());
        let c_eq = compile_conditions(&eq_other, &EvalContext::simple(&fnames));
        let c_ne = compile_conditions(&ne_other, &EvalContext::simple(&fnames));

        let img = json!({"name": "a", "ext": "png"});
        let raw = json!({"name": "b", "ext": "cr3"});
        let zip = json!({"name": "c", "ext": "zip"});
        let empty = json!({"name": "d", "ext": ""});

        assert!(!c_eq.matches(&JsonEvalItem::wrap(&img)));
        assert!(!c_eq.matches(&JsonEvalItem::wrap(&raw)));
        assert!(c_eq.matches(&JsonEvalItem::wrap(&zip)));
        assert!(c_eq.matches(&JsonEvalItem::wrap(&empty)));

        assert!(c_ne.matches(&JsonEvalItem::wrap(&img)));
        assert!(c_ne.matches(&JsonEvalItem::wrap(&raw)));
        assert!(!c_ne.matches(&JsonEvalItem::wrap(&zip)));
        assert!(!c_ne.matches(&JsonEvalItem::wrap(&empty)));
    }

    #[test]
    fn eval_phase1_font_conditions() {
        use crate::spec::{fields_meta, prop_def};
        use crate::validate::{describe_conditions, unsupported_properties, validate_rule};

        for prop in ["fontActivated", "fontFamily", "fontStyle", "fontLicense", "fontCjk"] {
            let def = prop_def(prop).expect("font prop must exist");
            assert!(!def.unsupported, "{prop} must be supported");
        }
        for f in fields_meta() {
            let p = f["property"].as_str().unwrap_or("");
            if matches!(p, "fontActivated" | "fontFamily" | "fontStyle" | "fontLicense" | "fontCjk") {
                assert!(validate_rule(&f["default"]).is_ok(), "invalid default rule for {p}");
                assert_eq!(f["unsupported"], json!(false), "{p} must report unsupported=false");
            }
        }

        let conds = json!([{
            "match": "AND",
            "boolean": "TRUE",
            "rules": [
                {"property": "fontFamily", "method": "contain", "value": "Inter"},
                {"property": "fontStyle", "method": "equal", "value": "sans"},
                {"property": "fontLicense", "method": "contain", "value": "OFL"},
                {"property": "fontCjk", "method": "equal", "value": "sc"},
                {"property": "fontActivated", "method": "activate"}
            ]
        }]);
        assert!(validate_conditions(&conds).is_ok());
        assert!(unsupported_properties(&conds).is_empty());
        assert!(describe_conditions(&conds).contains("字体已激活 已激活"));

        let fnames = HashMap::new();
        let compiled = compile_conditions(&conds, &EvalContext::simple(&fnames));

        let matching_font = json!({
            "name": "InterSC-Regular",
            "ext": "otf",
            "domainMeta": {
                "fontFamily": "Inter SC",
                "fontStyleCls": "sans-serif",
                "fontLicense": "SIL OFL-1.1",
                "fontCjkMask": 1,
                "fontActivated": true
            }
        });
        assert!(compiled.matches(&JsonEvalItem::wrap(&matching_font)));

        let inactive_font = json!({
            "name": "InterSC-Regular",
            "ext": "otf",
            "domainMeta": {
                "fontFamily": "Inter SC",
                "fontStyleCls": "sans",
                "fontLicense": "SIL OFL-1.1",
                "fontCjkMask": 1,
                "fontActivated": false
            }
        });
        assert!(!compiled.matches(&JsonEvalItem::wrap(&inactive_font)));

        let deact = compile_conditions(
            &json!([{"match": "AND", "rules": [{"property": "fontActivated", "method": "deactivate"}]}]),
            &EvalContext::simple(&fnames),
        );
        assert!(deact.matches(&JsonEvalItem::wrap(&inactive_font)));
        assert!(!deact.matches(&JsonEvalItem::wrap(&matching_font)));

        let cjk_none = compile_conditions(
            &json!([{"match": "AND", "rules": [{"property": "fontCjk", "method": "equal", "value": "none"}]}]),
            &EvalContext::simple(&fnames),
        );
        let cjk_any = compile_conditions(
            &json!([{"match": "AND", "rules": [{"property": "fontCjk", "method": "equal", "value": "any"}]}]),
            &EvalContext::simple(&fnames),
        );
        let latin_font = json!({"name": "JetBrainsMono", "ext": "ttf", "domainMeta": {"fontFamily": "JetBrains Mono", "fontStyleCls": "monospace", "fontCjkMask": 0}});
        assert!(cjk_none.matches(&JsonEvalItem::wrap(&latin_font)));
        assert!(!cjk_any.matches(&JsonEvalItem::wrap(&latin_font)));
        assert!(cjk_any.matches(&JsonEvalItem::wrap(&matching_font)));

        let trait_cjk = json!({"name": "SourceHan", "ext": "otf", "traits": trait_bits::FONT_CJK});
        assert!(cjk_any.matches(&JsonEvalItem::wrap(&trait_cjk)));
        assert!(!cjk_none.matches(&JsonEvalItem::wrap(&trait_cjk)));
    }

    #[test]
    fn eval_phase2_audio_conditions_and_camelot_normalization() {
        use crate::spec::{fields_meta, prop_def};
        use crate::validate::{unsupported_properties, validate_rule};

        assert_eq!(normalize_key_to_camelot("Am"), Some("8A"));
        assert_eq!(normalize_key_to_camelot("A minor"), Some("8A"));
        assert_eq!(normalize_key_to_camelot("C"), Some("8B"));
        assert_eq!(normalize_key_to_camelot("C Major"), Some("8B"));
        assert_eq!(normalize_key_to_camelot("F#m"), Some("11A"));
        assert_eq!(normalize_key_to_camelot("Gbm"), Some("11A"));
        assert_eq!(normalize_key_to_camelot("G♯m"), Some("1A"));
        assert_eq!(normalize_key_to_camelot("Ab minor"), Some("1A"));
        assert_eq!(normalize_key_to_camelot("Bb"), Some("6B"));
        assert_eq!(normalize_key_to_camelot("12b"), Some("12B"));
        assert_eq!(normalize_key_to_camelot("08A"), Some("8A"));
        assert_eq!(normalize_key_to_camelot("1m"), Some("8A"));
        assert_eq!(normalize_key_to_camelot("1d"), Some("8B"));
        assert_eq!(normalize_key_to_camelot("invalid"), None);

        for prop in ["bpm", "audioKey", "audioLufs", "audioUcs"] {
            assert!(!prop_def(prop).expect("audio prop must exist").unsupported);
        }
        for f in fields_meta() {
            let p = f["property"].as_str().unwrap_or("");
            if matches!(p, "bpm" | "audioKey" | "audioLufs" | "audioUcs") {
                assert!(validate_rule(&f["default"]).is_ok(), "invalid default rule for {p}");
                assert_eq!(f["unsupported"], json!(false));
            }
        }

        let conds = json!([{
            "match": "AND",
            "boolean": "TRUE",
            "rules": [
                {"property": "bpm", "method": "between", "value": [120, 130]},
                {"property": "audioKey", "method": "equal", "value": "A minor"},
                {"property": "audioLufs", "method": "<=", "value": [-12.0, 0]},
                {"property": "audioUcs", "method": "contain", "value": "MUSC"}
            ]
        }]);
        assert!(validate_conditions(&conds).is_ok());
        assert!(unsupported_properties(&conds).is_empty());

        let fnames = HashMap::new();
        let compiled = compile_conditions(&conds, &EvalContext::simple(&fnames));
        let hit_track = json!({"name": "MUSCLoop_House_124", "ext": "wav", "domainMeta": {"audioBpm": 124.0, "audioKey": "8A", "audioLufs": -14.1, "audioUcsCat": "MUSCLoop"}});
        let miss_bpm = json!({"name": "slow", "ext": "wav", "domainMeta": {"audioBpm": 92.0, "audioKey": "8A", "audioLufs": -14.1, "audioUcsCat": "MUSCLoop"}});
        let miss_key = json!({"name": "wrong_key", "ext": "wav", "domainMeta": {"audioBpm": 124.0, "audioKey": "11B", "audioLufs": -14.1, "audioUcsCat": "MUSCLoop"}});
        assert!(compiled.matches(&JsonEvalItem::wrap(&hit_track)));
        assert!(!compiled.matches(&JsonEvalItem::wrap(&miss_bpm)));
        assert!(!compiled.matches(&JsonEvalItem::wrap(&miss_key)));
    }

    #[test]
    fn eval_phase3_4_spatial_aigc_code_doc_conditions() {
        use crate::spec::{fields_meta, prop_def};
        use crate::validate::{unsupported_properties, validate_rule};

        for prop in ["meshTriangles", "pbrSlots", "aigcArch", "codeLang", "pageCount"] {
            assert!(!prop_def(prop).expect("prop must exist").unsupported);
        }
        for f in fields_meta() {
            let p = f["property"].as_str().unwrap_or("");
            if matches!(p, "meshTriangles" | "pbrSlots" | "aigcArch" | "codeLang" | "pageCount") {
                assert!(validate_rule(&f["default"]).is_ok(), "invalid default rule for {p}");
                assert_eq!(f["unsupported"], json!(false));
            }
        }

        let conds = json!([{
            "match": "AND",
            "rules": [
                {"property": "meshTriangles", "method": "between", "value": [10000, 100000]},
                {"property": "pbrSlots", "method": "intersection", "value": ["normal", "roughness"]},
                {"property": "aigcArch", "method": "contain", "value": "flux"},
                {"property": "codeLang", "method": "equal", "value": "rust"},
                {"property": "pageCount", "method": ">=", "value": [12, 0]}
            ]
        }]);
        assert!(validate_conditions(&conds).is_ok());
        assert!(unsupported_properties(&conds).is_empty());

        let fnames = HashMap::new();
        let compiled = compile_conditions(&conds, &EvalContext::simple(&fnames));
        let hit = json!({"name": "combo", "domainMeta": {"meshTriangles": 42000, "pbrSlotsMask": (1 << 0) | (1 << 1) | (1 << 2), "aigcArch": "Flux.1-dev", "codeLang": "rust", "pageCount": 24}});
        let miss = json!({"name": "miss", "domainMeta": {"meshTriangles": 42000, "pbrSlotsMask": (1 << 0), "aigcArch": "Flux.1-dev", "codeLang": "rust", "pageCount": 24}});
        assert!(compiled.matches(&JsonEvalItem::wrap(&hit)));
        assert!(!compiled.matches(&JsonEvalItem::wrap(&miss)));
    }

    #[test]
    fn wave1_video_conditions_and_helpers() {
        use crate::spec::{fields_meta, prop_def};
        use crate::validate::{unsupported_properties, validate_rule};

        let video_props = [
            "fps", "videoCodec", "aspectRatio", "resolutionTier",
            "videoBitrate", "hasAudio", "logProfile", "videoBookmarks",
        ];
        for prop in video_props {
            assert!(!prop_def(prop).unwrap_or_else(|| panic!("missing prop {prop}")).unsupported);
        }
        for f in fields_meta() {
            let p = f["property"].as_str().unwrap_or("");
            if video_props.contains(&p) {
                assert!(validate_rule(&f["default"]).is_ok(), "invalid default rule for {p}");
                assert_eq!(f["unsupported"], json!(false));
            }
        }

        let conds = json!([{
            "match": "AND",
            "rules": [
                {"property": "fps", "method": "=", "value": [24]},
                {"property": "videoCodec", "method": "contain", "value": "prores"},
                {"property": "aspectRatio", "method": "equal", "value": "16:9"},
                {"property": "resolutionTier", "method": "equal", "value": "4k"},
                {"property": "videoBitrate", "method": ">=", "value": [50, 0], "unit": "mbps"},
                {"property": "hasAudio", "method": "equal", "value": "true"},
                {"property": "logProfile", "method": "contain", "value": "slog3"},
                {"property": "videoBookmarks", "method": ">=", "value": [2]}
            ]
        }]);
        assert!(validate_conditions(&conds).is_ok());
        assert!(unsupported_properties(&conds).is_empty());

        let fnames = HashMap::new();
        let compiled = compile_conditions(&conds, &EvalContext::simple(&fnames));
        assert!(!compiled.uses_watch_stats());
        let hit = json!({"name": "A001_C002", "width": 3840, "height": 2160, "domainMeta": {"fps": 23.976, "videoCodec": "prores_4444", "bitrateKbps": 120000, "hasAudio": true, "logProfile": "S-Log3", "videoBookmarkCount": 3}});
        let miss_silent = json!({"name": "A001_C002", "width": 3840, "height": 2160, "domainMeta": {"fps": 23.976, "videoCodec": "prores_4444", "bitrateKbps": 120000, "hasAudio": false, "logProfile": "S-Log3", "videoBookmarkCount": 3}});
        assert!(compiled.matches(&JsonEvalItem::wrap(&hit)));
        assert!(!compiled.matches(&JsonEvalItem::wrap(&miss_silent)));
    }

    #[test]
    fn collector_watch_footprint_conditions_play_count_and_last_viewed_days() {
        use crate::spec::{fields_meta, prop_def};
        use crate::validate::{unsupported_properties, validate_rule};

        for prop in ["playCount", "lastViewedDays"] {
            assert!(!prop_def(prop).unwrap_or_else(|| panic!("missing prop {prop}")).unsupported);
        }
        for f in fields_meta() {
            let p = f["property"].as_str().unwrap_or("");
            if matches!(p, "playCount" | "lastViewedDays") {
                assert!(validate_rule(&f["default"]).is_ok(), "invalid default rule for {p}");
                assert_eq!(f["unsupported"], json!(false));
            }
        }

        let now_ms = chrono::Utc::now().timestamp_millis();
        let days_45_ago = now_ms - 45 * DAY_MS;
        let days_3_ago = now_ms - 3 * DAY_MS;
        let fnames = HashMap::new();

        let watched_old = json!({"name": "OldClip", "playCount": 4, "lastViewedAtMs": days_45_ago});
        let watched_recent = json!({"name": "FreshClip", "playCount": 1, "lastViewedAtMs": days_3_ago});
        let unwatched = json!({"name": "UnseenClip"});

        let c_unwatched = json!([{"match": "AND", "rules": [{"property": "playCount", "method": "=", "value": [0]}]}]);
        assert!(validate_conditions(&c_unwatched).is_ok());
        let p_unwatched = compile_conditions(&c_unwatched, &EvalContext::simple(&fnames));
        assert!(p_unwatched.uses_watch_stats());
        assert!(p_unwatched.matches(&JsonEvalItem::wrap(&unwatched)));
        assert!(!p_unwatched.matches(&JsonEvalItem::wrap(&watched_recent)));

        let c_between = json!([{"match": "AND", "rules": [{"property": "playCount", "method": "between", "value": [2, 5]}]}]);
        assert!(validate_conditions(&c_between).is_ok());
        let p_between = compile_conditions(&c_between, &EvalContext::simple(&fnames));
        assert!(p_between.uses_watch_stats());
        assert!(p_between.matches(&JsonEvalItem::wrap(&watched_old)));
        assert!(!p_between.matches(&JsonEvalItem::wrap(&watched_recent)));
        assert!(!p_between.matches(&JsonEvalItem::wrap(&unwatched)));

        let c_stale = json!([{"match": "AND", "rules": [{"property": "lastViewedDays", "method": ">=", "value": [30]}]}]);
        assert!(validate_conditions(&c_stale).is_ok());
        assert!(unsupported_properties(&c_stale).is_empty());
        let p_stale = compile_conditions(&c_stale, &EvalContext::simple(&fnames));
        assert!(p_stale.uses_watch_stats());
        assert!(p_stale.matches(&JsonEvalItem::wrap(&watched_old)));
        assert!(!p_stale.matches(&JsonEvalItem::wrap(&watched_recent)));
        assert!(!p_stale.matches(&JsonEvalItem::wrap(&unwatched)));

        let c_recent = json!([{"match": "AND", "rules": [{"property": "lastViewedDays", "method": "<=", "value": [7]}]}]);
        let p_recent = compile_conditions(&c_recent, &EvalContext::simple(&fnames));
        assert!(p_recent.matches(&JsonEvalItem::wrap(&watched_recent)));
        assert!(!p_recent.matches(&JsonEvalItem::wrap(&watched_old)));
        assert!(!p_recent.matches(&JsonEvalItem::wrap(&unwatched)));
    }

    #[test]
    fn wave2_properties_comments_quality_vlm_links_revs_and_c2pa() {
        use crate::spec::{fields_meta, prop_def, PROPERTY_ORDER};
        use crate::validate::{unsupported_properties, validate_rule};

        for def in PROPERTY_ORDER {
            assert!(!def.unsupported, "property {} must be supported", def.name);
        }
        let all_meta = fields_meta();
        assert_eq!(all_meta.len(), PROPERTY_ORDER.len());
        for f in &all_meta {
            let p = f["property"].as_str().unwrap();
            assert_eq!(f["unsupported"], json!(false), "{p} must not be unsupported");
            assert!(
                validate_rule(&f["default"]).is_ok(),
                "invalid default rule for {p}: {:?}",
                f["default"]
            );
        }

        let new_props = [
            "comments",
            "aestheticScore",
            "sharpScore",
            "blurScore",
            "eyesClosed",
            "isUtility",
            "vlmCaption",
            "vlmStyle",
            "vlmLighting",
            "vlmMood",
            "linkKind",
            "revisionCount",
            "c2paSource",
        ];
        for p in new_props {
            assert!(prop_def(p).is_some(), "missing prop {p}");
        }

        let conds = json!([{
            "match": "AND",
            "rules": [
                {"property": "comments", "method": "contain", "value": "导演剪辑"},
                {"property": "aestheticScore", "method": ">=", "value": [0.8]},
                {"property": "sharpScore", "method": ">=", "value": [0.7]},
                {"property": "blurScore", "method": "<=", "value": [0.2]},
                {"property": "eyesClosed", "method": "equal", "value": "false"},
                {"property": "isUtility", "method": "equal", "value": "false"},
                {"property": "vlmCaption", "method": "contain", "value": "neon"},
                {"property": "vlmStyle", "method": "equal", "value": "noir"},
                {"property": "vlmLighting", "method": "contain", "value": "rim"},
                {"property": "vlmMood", "method": "contain", "value": "melancholic"},
                {"property": "linkKind", "method": "intersection", "value": ["model_sample", "prompt_output"]},
                {"property": "revisionCount", "method": ">=", "value": [2]},
                {"property": "c2paSource", "method": "equal", "value": "camera"}
            ]
        }]);
        assert!(validate_conditions(&conds).is_ok());
        assert!(unsupported_properties(&conds).is_empty());

        let fnames = HashMap::new();
        let compiled = compile_conditions(&conds, &EvalContext::simple(&fnames));
        assert!(compiled.uses_sparse_maps());
        assert!(!compiled.uses_watch_stats());

        let hit = json!({
            "name": "hero",
            "annotation": "初稿备注",
            "videoBookmarkText": "00:12 导演剪辑终版",
            "aestheticScore": 0.91,
            "sharpScore": 0.85,
            "blurScore": 0.12,
            "eyesClosed": false,
            "isUtility": false,
            "vlmCaption": "Neon cyberpunk rain street",
            "vlmStyle": "noir",
            "vlmLighting": "volumetric rim light",
            "vlmMood": "melancholic",
            "linkKinds": ["model_sample", "prompt_output", "workflow_output"],
            "revisionCount": 3,
            "c2paSource": "camera"
        });
        assert!(compiled.matches(&JsonEvalItem::wrap(&hit)));

        // Non-matching c2paSource
        let mut miss_c2pa = hit.clone();
        miss_c2pa["c2paSource"] = json!("ai_generated");
        assert!(!compiled.matches(&JsonEvalItem::wrap(&miss_c2pa)));

        // Comments empty / not-empty checks both annotation and videoBookmarkText
        let c_empty = compile_conditions(
            &json!([{"match": "AND", "rules": [{"property": "comments", "method": "empty"}]}]),
            &EvalContext::simple(&fnames),
        );
        assert!(c_empty.matches(&JsonEvalItem::wrap(&json!({"name": "a"}))));
        assert!(!c_empty.matches(&JsonEvalItem::wrap(&json!({"name": "a", "videoBookmarkText": "cut here"}))));
        assert!(!c_empty.matches(&JsonEvalItem::wrap(&json!({"name": "a", "annotation": "note"}))));
    }
}
