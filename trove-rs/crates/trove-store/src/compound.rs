//! Pure zero-IO Compound Asset rule & detection engine (P1–P7).
//!
//! Lives in `trove-store` (depending ONLY on `trove-types` + `std`, zero `regex` crate)
//! so `inplace.rs` and `compound_reconcile.rs` execute atomic single-transaction bundling
//! with a strictly acyclic crate DAG (`trove-types -> trove-store -> trove-core`).

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use trove_types::{trait_bits, CompoundKind};

/// Persisted `assets.bundle_policy` state machine.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub enum BundlePolicy {
    /// Eligible for automatic P1–P7 compound bundling during reconcile.
    #[default]
    Auto = 0,
    /// Manually grouped/locked (`compound.group` / `compound.edit_members`): also sets
    /// `AssetTraits::COMPOUND_LOCKED (bit 62)`; reconcile never reshapes or auto-dissolves.
    Locked = 1,
    /// Explicitly dissolved (`compound.dissolve`): clears `COMPOUND_LOCKED`, writes
    /// `bundle_suppressions`, and prevents future reconciles from re-bundling.
    SplitExempt = 2,
}

impl BundlePolicy {
    #[inline]
    pub const fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::Locked,
            2 => Self::SplitExempt,
            _ => Self::Auto,
        }
    }
}

/// Lightweight probe-derived metadata hint passed from `trove-core`/`InPlaceFileProbe`
/// into `trove-store` compound reconciliation without creating a cyclic dependency.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompoundHint {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_family: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_weight: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_italic: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_photo_content_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub referenced_rel_paths: Vec<String>,
    #[serde(default)]
    pub has_camera_make: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub taken_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_sec: Option<f64>,
    #[serde(default)]
    pub is_render_seq_hint: bool,
}

/// Pure metadata snapshot of one atomic candidate asset inside a single directory.
#[derive(Debug, Clone)]
pub struct CandidateAsset {
    pub id: String,
    pub root_id: String,
    pub rel_path: String,
    pub dir_rel: String,
    pub file_stem: String,
    pub ext_lower: String,
    pub size_bytes: i64,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub duration_sec: Option<f64>,
    pub mtime_ms: Option<i64>,
    pub bundle_policy: BundlePolicy,
    pub hint: CompoundHint,
}

/// Planned member of a detected compound bundle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlannedMember {
    pub source_asset_id: String,
    pub rel_path: String,
    pub role: String,
    pub is_primary: bool,
    pub sort_order: i32,
    pub frame_index: Option<i64>,
    pub weight_value: Option<i64>,
    pub sub_label: String,
}

/// PBR material channel bitmask constants (persisted in `asset_domain_meta.pbr_slots_mask`).
pub const PBR_SLOT_ALBEDO: u32 = 1 << 0;
pub const PBR_SLOT_NORMAL: u32 = 1 << 1;
pub const PBR_SLOT_ROUGHNESS: u32 = 1 << 2;
pub const PBR_SLOT_METALLIC: u32 = 1 << 3;
pub const PBR_SLOT_AO: u32 = 1 << 4;
pub const PBR_SLOT_HEIGHT: u32 = 1 << 5;
pub const PBR_SLOT_EMISSIVE: u32 = 1 << 6;
pub const PBR_SLOT_OPACITY: u32 = 1 << 7;
/// Strong physical channels required (`>= 1` must be present alongside `>= 2` distinct slots).
pub const PBR_STRONG_PHYSICAL_MASK: u32 =
    PBR_SLOT_NORMAL | PBR_SLOT_ROUGHNESS | PBR_SLOT_METALLIC | PBR_SLOT_AO | PBR_SLOT_HEIGHT;

/// Map a PBR slot name or alias to its `pbr_slots_mask` bit(s).
pub fn pbr_slot_name_to_bits(raw: &str) -> Option<u32> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "albedo" | "basecolor" | "base_color" | "diffuse" | "diff" | "color" | "col" => {
            Some(PBR_SLOT_ALBEDO)
        }
        "normal" | "nrm" | "norm" | "nor" | "normalgl" | "normaldx" | "bump" | "bmp" => {
            Some(PBR_SLOT_NORMAL)
        }
        "roughness" | "rough" | "rgh" | "gloss" | "glossiness" => Some(PBR_SLOT_ROUGHNESS),
        "metallic" | "metalness" | "metal" | "met" => Some(PBR_SLOT_METALLIC),
        "ao" | "ambientocclusion" | "ambient_occlusion" | "occlusion" => Some(PBR_SLOT_AO),
        "orm" | "arm" | "rma" => Some(PBR_SLOT_AO | PBR_SLOT_ROUGHNESS | PBR_SLOT_METALLIC),
        "height" | "disp" | "displacement" => Some(PBR_SLOT_HEIGHT),
        "emissive" | "emission" | "emit" => Some(PBR_SLOT_EMISSIVE),
        "opacity" | "alpha" | "mask" | "trans" | "transparency" => Some(PBR_SLOT_OPACITY),
        _ => None,
    }
}

/// Deterministic bundle formation plan produced by `detect_bundles_in_dir`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlannedBundle {
    pub compound_kind: CompoundKind,
    pub dir_rel: String,
    pub group_key: String,
    pub primary_asset_id: String,
    pub members: Vec<PlannedMember>,
    pub extra_traits: u64,
    pub pbr_slots_mask: u32,
}

/// Extract normalized `(dir_rel, file_stem)` from a forward-slash `rel_path`.
pub fn split_rel_dir_and_stem(rel_path: &str) -> (String, String) {
    let trimmed = rel_path.trim_matches('/');
    let (dir, fname) = match trimmed.rsplit_once('/') {
        Some((d, f)) => (d.to_string(), f),
        None => (String::new(), trimmed),
    };
    let stem = match fname.rsplit_once('.') {
        Some((s, _)) if !s.is_empty() => s.to_string(),
        _ => fname.to_string(),
    };
    (dir, stem)
}

#[inline]
pub fn is_camera_raw_ext(ext: &str) -> bool {
    matches!(
        ext,
        "raw"
            | "cr2"
            | "cr3"
            | "nef"
            | "arw"
            | "dng"
            | "orf"
            | "rw2"
            | "raf"
            | "pef"
            | "iiq"
            | "3fr"
            | "srw"
            | "gpr"
            | "x3f"
    )
}

pub fn is_camera_preview_ext(ext: &str) -> bool {
    matches!(ext, "jpg" | "jpeg" | "heic" | "heif")
}

pub fn is_design_preview_ext(ext: &str) -> bool {
    matches!(ext, "png" | "jpg" | "jpeg" | "webp")
}

pub fn capture_times_match(a: Option<i64>, b: Option<i64>) -> bool {
    a.zip(b).is_none_or(|(a, b)| a.abs_diff(b) <= 5_000)
}

#[inline]
fn is_preview_raster_ext(ext: &str) -> bool {
    matches!(ext, "jpg" | "jpeg" | "heic" | "heif" | "png" | "webp")
}

#[inline]
pub fn is_design_source_ext(ext: &str) -> bool {
    matches!(
        ext,
        "psd"
            | "psb"
            | "ai"
            | "sketch"
            | "fig"
            | "xd"
            | "afdesign"
            | "afphoto"
            | "pxd"
            | "procreate"
            | "clip"
            | "kra"
            | "blend"
            | "c4d"
    )
}

#[inline]
fn xmp_target_stem_lower(file_stem: &str) -> String {
    let low = file_stem.to_ascii_lowercase();
    if let Some((base, inner_ext)) = low.rsplit_once('.') {
        if !base.is_empty() && (is_camera_raw_ext(inner_ext) || is_preview_raster_ext(inner_ext)) {
            return base.to_string();
        }
    }
    low
}

#[inline]
fn is_live_photo_still_ext(ext: &str) -> bool {
    matches!(ext, "heic" | "heif" | "jpg" | "jpeg" | "dng")
}

#[inline]
fn is_seq_frame_ext(ext: &str) -> bool {
    matches!(
        ext,
        "exr" | "dpx" | "tga" | "png" | "tif" | "tiff" | "jpg" | "jpeg" | "webp" | "hdr" | "heic" | "heif"
    )
}

#[inline]
fn is_camera_burst_prefix(prefix_upper: &str) -> bool {
    const BURST_PREFIXES: &[&str] = &[
        "IMG_", "DSC_", "DSCF", "DSC0", "P10", "PXL_", "MVIMG_", "CIMG", "_MG_", "SAM_", "DJI_",
        "GOPR", "GX0", "GH0", "DCIM", "PHOTO_",
    ];
    BURST_PREFIXES.iter().any(|p| prefix_upper.starts_with(p))
}

#[inline]
pub fn dir_has_seq_render_hint(dir_rel: &str) -> bool {
    if dir_rel.is_empty() {
        return false;
    }
    let low = dir_rel.to_ascii_lowercase();
    low.contains("seq") || low.contains("render") || low.contains("timelapse")
}

/// Pure byte scanner equivalent to `^(.+?[._-])?(\d{3,8})$` (zero regex crate).
/// Returns `(prefix_with_sep, frame_number, digit_width)`.
pub fn parse_sequence_stem(stem: &str) -> Option<(String, i64, usize)> {
    let bytes = stem.as_bytes();
    if bytes.len() < 3 {
        return None;
    }
    let end = bytes.len();
    let mut start = end;
    while start > 0 && bytes[start - 1].is_ascii_digit() {
        start -= 1;
    }
    let digit_len = end - start;
    if !(3..=8).contains(&digit_len) {
        return None;
    }
    let prefix_raw = &stem[..start];
    if !prefix_raw.is_empty() {
        let sep_last = prefix_raw.as_bytes()[prefix_raw.len() - 1];
        if prefix_raw.len() < 2 || !matches!(sep_last, b'.' | b'_' | b'-') {
            return None;
        }
    }
    let frame_num = stem[start..end].parse::<i64>().ok()?;
    Some((prefix_raw.to_string(), frame_num, digit_len))
}

fn is_pbr_qualifier_token(tok: &str) -> bool {
    if matches!(
        tok,
        "1k" | "2k"
            | "3k"
            | "4k"
            | "6k"
            | "8k"
            | "16k"
            | "512"
            | "1024"
            | "2048"
            | "4096"
            | "8192"
            | "8bit"
            | "16bit"
            | "32bit"
            | "srgb"
            | "linear"
            | "raw"
            | "gl"
            | "dx"
            | "jpg"
            | "jpeg"
            | "png"
            | "exr"
            | "tif"
            | "tiff"
            | "tga"
            | "webp"
    ) {
        return true;
    }
    // UDIM tile indices (`1001..=1999`) or `u1_v1`
    if tok.len() == 4 && tok.bytes().all(|b| b.is_ascii_digit()) {
        if let Ok(n) = tok.parse::<u32>() {
            if (1001..=1999).contains(&n) {
                return true;
            }
        }
    }
    false
}

/// Strip trailing resolution (`1k/2k/4k/8k/2048/4096`), UDIM (`1001..=1999`), bit-depth, and format
/// qualifier suffixes separated by `_`, `-`, `.`, or space from a lowercase stem.
pub fn strip_pbr_qualifiers(stem_lower: &str) -> String {
    let mut cur = stem_lower.trim();
    for _ in 0..4 {
        let Some(sep_idx) = cur.rfind(|c: char| matches!(c, '_' | '-' | '.' | ' ')) else {
            break;
        };
        let tail = &cur[sep_idx + 1..];
        if tail.is_empty() || is_pbr_qualifier_token(tail) {
            let head = cur[..sep_idx].trim_end_matches(|c: char| matches!(c, '_' | '-' | '.' | ' '));
            if head.len() >= 2 {
                cur = head;
                continue;
            }
        }
        break;
    }
    cur.to_string()
}

/// Parse PBR material map suffix from a lowercase stem (stripping trailing resolution/UDIM tokens
/// both before and after the channel suffix). Returns `(canonical_base_key, channel_role, slot_mask)`.
pub fn parse_pbr_suffix(stem_lower: &str) -> Option<(String, &'static str, u32)> {
    const SUFFIXES: &[(&str, &str, u32)] = &[
        ("ambient_occlusion", "ao", PBR_SLOT_AO),
        ("ambient-occlusion", "ao", PBR_SLOT_AO),
        ("ambientocclusion", "ao", PBR_SLOT_AO),
        ("displacement", "height", PBR_SLOT_HEIGHT),
        ("base_color", "albedo", PBR_SLOT_ALBEDO),
        ("base-color", "albedo", PBR_SLOT_ALBEDO),
        ("basecolor", "albedo", PBR_SLOT_ALBEDO),
        ("glossiness", "roughness", PBR_SLOT_ROUGHNESS),
        ("roughness", "roughness", PBR_SLOT_ROUGHNESS),
        ("metalness", "metallic", PBR_SLOT_METALLIC),
        ("metallic", "metallic", PBR_SLOT_METALLIC),
        ("occlusion", "ao", PBR_SLOT_AO),
        ("emissive", "emissive", PBR_SLOT_EMISSIVE),
        ("emission", "emissive", PBR_SLOT_EMISSIVE),
        ("normalgl", "normal", PBR_SLOT_NORMAL),
        ("normaldx", "normal", PBR_SLOT_NORMAL),
        ("normal_gl", "normal", PBR_SLOT_NORMAL),
        ("normal_dx", "normal", PBR_SLOT_NORMAL),
        ("opacity", "opacity", PBR_SLOT_OPACITY),
        ("diffuse", "albedo", PBR_SLOT_ALBEDO),
        ("albedo", "albedo", PBR_SLOT_ALBEDO),
        ("normal", "normal", PBR_SLOT_NORMAL),
        ("height", "height", PBR_SLOT_HEIGHT),
        ("rough", "roughness", PBR_SLOT_ROUGHNESS),
        ("gloss", "roughness", PBR_SLOT_ROUGHNESS),
        ("metal", "metallic", PBR_SLOT_METALLIC),
        ("color", "albedo", PBR_SLOT_ALBEDO),
        ("alpha", "opacity", PBR_SLOT_OPACITY),
        ("bump", "normal", PBR_SLOT_NORMAL),
        ("disp", "height", PBR_SLOT_HEIGHT),
        ("norm", "normal", PBR_SLOT_NORMAL),
        ("diff", "albedo", PBR_SLOT_ALBEDO),
        ("emit", "emissive", PBR_SLOT_EMISSIVE),
        ("mask", "opacity", PBR_SLOT_OPACITY),
        ("nrm", "normal", PBR_SLOT_NORMAL),
        ("nor", "normal", PBR_SLOT_NORMAL),
        ("bmp", "normal", PBR_SLOT_NORMAL),
        ("rgh", "roughness", PBR_SLOT_ROUGHNESS),
        ("met", "metallic", PBR_SLOT_METALLIC),
        ("col", "albedo", PBR_SLOT_ALBEDO),
        ("arm", "orm", PBR_SLOT_AO | PBR_SLOT_ROUGHNESS | PBR_SLOT_METALLIC),
        ("orm", "orm", PBR_SLOT_AO | PBR_SLOT_ROUGHNESS | PBR_SLOT_METALLIC),
        ("rma", "orm", PBR_SLOT_AO | PBR_SLOT_ROUGHNESS | PBR_SLOT_METALLIC),
        ("ao", "ao", PBR_SLOT_AO),
    ];
    let stripped = strip_pbr_qualifiers(stem_lower);
    let s = stripped.as_str();
    for &(kw, role, mask) in SUFFIXES {
        if let Some(rest) = s.strip_suffix(kw) {
            let Some(last_b) = rest.as_bytes().last().copied() else {
                continue;
            };
            if matches!(last_b, b'_' | b'-' | b'.' | b' ') {
                let raw_base = rest.trim_end_matches(|c: char| matches!(c, '_' | '-' | '.' | ' '));
                let clean_base = strip_pbr_qualifiers(raw_base);
                if clean_base.len() >= 2 {
                    return Some((clean_base, role, mask));
                }
            }
        }
    }
    None
}

fn is_safe_ref_rel_path(raw: &str) -> bool {
    let t = raw.trim();
    if t.is_empty()
        || t.contains('\0')
        || t.contains('\\')
        || t.contains("://")
        || t.starts_with('/')
        || t.starts_with("data:")
    {
        return false;
    }
    !t.split('/').any(|seg| seg == "..")
}

/// Parse audio stem role suffix from a lowercase stem, returning `(base_key, canonical_stem_role)`.
/// Recognizes `full/mix/drums/bass/melody/vocal/inst/perc/synth/fx/backing` (plus common synonyms
/// and `_`/`-`/`.`/` `/parenthesized delimiters).
pub fn parse_audio_stem_suffix(stem_lower: &str) -> Option<(String, &'static str)> {
    const TOKENS: &[(&str, &str)] = &[
        ("instrumental", "inst"),
        ("percussion", "perc"),
        ("full_mix", "full"),
        ("full-mix", "full"),
        ("fullmix", "full"),
        ("backing", "backing"),
        ("strings", "strings"),
        ("vocals", "vocal"),
        ("melody", "melody"),
        ("master", "mix"),
        ("synths", "synth"),
        ("guitar", "guitar"),
        ("drums", "drums"),
        ("vocal", "vocal"),
        ("synth", "synth"),
        ("piano", "keys"),
        ("drum", "drums"),
        ("bass", "bass"),
        ("full", "full"),
        ("inst", "inst"),
        ("perc", "perc"),
        ("keys", "keys"),
        ("lead", "melody"),
        ("mix", "mix"),
        ("vox", "vocal"),
        ("sfx", "fx"),
        ("bgm", "backing"),
        ("fx", "fx"),
        ("bg", "backing"),
    ];
    let trimmed = stem_lower.trim();
    if trimmed.len() < 4 {
        return None;
    }
    // Support trailing `(drums)` / `[vocal]` wrappers as well as `_`/`-`/`.`/` ` separators.
    let (inner, had_wrapper) = if let Some(s) = trimmed.strip_suffix(')') {
        if let Some((before, inside)) = s.rsplit_once('(') {
            (
                (before.trim_end_matches(|c: char| matches!(c, '_' | '-' | '.' | ' ')), inside.trim()),
                true,
            )
        } else {
            ((trimmed, ""), false)
        }
    } else if let Some(s) = trimmed.strip_suffix(']') {
        if let Some((before, inside)) = s.rsplit_once('[') {
            (
                (before.trim_end_matches(|c: char| matches!(c, '_' | '-' | '.' | ' ')), inside.trim()),
                true,
            )
        } else {
            ((trimmed, ""), false)
        }
    } else {
        ((trimmed, ""), false)
    };
    if had_wrapper {
        let (base, tok) = inner;
        if base.len() >= 2 {
            for &(kw, role) in TOKENS {
                if tok == kw {
                    return Some((base.to_string(), role));
                }
            }
        }
    }
    for &(kw, role) in TOKENS {
        if let Some(rest) = trimmed.strip_suffix(kw) {
            let Some(last_b) = rest.as_bytes().last().copied() else {
                continue;
            };
            if matches!(last_b, b'_' | b'-' | b'.' | b' ') {
                let base = rest.trim_end_matches(|c: char| matches!(c, '_' | '-' | '.' | ' '));
                if base.len() >= 2 {
                    return Some((base.to_string(), role));
                }
            }
        }
    }
    None
}

/// Deterministic primary-promotion priority score (higher wins when current primary is deleted).
pub fn primary_promotion_score(role: &str, ext_lower: &str, weight_value: Option<i64>) -> i32 {
    if role == "raw" || is_camera_raw_ext(ext_lower) {
        return 900;
    }
    if role == "still" {
        return 880;
    }
    if role == "full" {
        return 860;
    }
    if role == "albedo" {
        return 850;
    }
    if role == "mix" || role == "master" {
        return 850;
    }
    if role == "preview_jpg" || role == "preview" {
        return 750;
    }
    if role == "font_weight" {
        let w = weight_value.unwrap_or(400);
        return 800 - ((w - 400).abs().min(500) as i32);
    }
    if role == "project" || role == "model" || role == "atlas_image" {
        return 880;
    }
    if role == "motion_video" || role == "motion" {
        return 600;
    }
    if role == "frame" {
        return 500;
    }
    if role == "sidecar_xmp" || role == "atlas_meta" || role == "mtl" || role == "bin" {
        return 100;
    }
    400
}

/// Run deterministic P1–P7 compound asset detection over atomic `Auto`-policy candidates in ONE
/// directory. Any `group_key` present in `suppressed_keys` (from `bundle_suppressions`) is skipped.
pub fn detect_bundles_in_dir(
    candidates: &[CandidateAsset],
    suppressed_keys: &HashSet<String>,
) -> Vec<PlannedBundle> {
    let eligible: Vec<&CandidateAsset> = candidates
        .iter()
        .filter(|c| c.bundle_policy == BundlePolicy::Auto)
        .collect();
    if eligible.len() < 2 {
        return Vec::new();
    }

    let mut claimed: HashSet<&str> = HashSet::new();
    let mut out: Vec<PlannedBundle> = Vec::new();

    // --- P1: Live Photo (HEIC/JPG/DNG + MOV, dur <= 6s with Apple ContentIdentifier UUID;
    //     fallback without UUID: same stem + |taken_at - mov_mtime| <= 3s && dur <= 4s) ---
    {
        // Pass 1a: Strong Apple ContentIdentifier UUID match
        let mut by_uuid: BTreeMap<String, Vec<&CandidateAsset>> = BTreeMap::new();
        for &c in &eligible {
            if let Some(ref cid) = c.hint.live_photo_content_id {
                let norm = cid.trim().to_ascii_lowercase();
                if !norm.is_empty() {
                    by_uuid.entry(norm).or_default().push(c);
                }
            }
        }
        for (cid, items) in by_uuid {
            let group_key = format!("live_photo:{cid}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            let still = items.iter().copied().find(|c| {
                !claimed.contains(c.id.as_str()) && is_live_photo_still_ext(&c.ext_lower)
            });
            let motion = items.iter().copied().find(|c| {
                if claimed.contains(c.id.as_str()) || !matches!(c.ext_lower.as_str(), "mov" | "mp4")
                {
                    return false;
                }
                match c.duration_sec.or(c.hint.duration_sec) {
                    Some(d) if d.is_finite() && d > 0.0 => d <= 6.0,
                    Some(_) => false,
                    None => true,
                }
            });
            if let (Some(st), Some(mv)) = (still, motion) {
                claimed.insert(st.id.as_str());
                claimed.insert(mv.id.as_str());
                out.push(PlannedBundle {
                    compound_kind: CompoundKind::LivePhoto,
                    dir_rel: st.dir_rel.clone(),
                    group_key,
                    primary_asset_id: st.id.clone(),
                    members: vec![
                        PlannedMember {
                            source_asset_id: st.id.clone(),
                            rel_path: st.rel_path.clone(),
                            role: "still".into(),
                            is_primary: true,
                            sort_order: 0,
                            frame_index: None,
                            weight_value: None,
                            sub_label: st.ext_lower.to_ascii_uppercase(),
                        },
                        PlannedMember {
                            source_asset_id: mv.id.clone(),
                            rel_path: mv.rel_path.clone(),
                            role: "motion_video".into(),
                            is_primary: false,
                            sort_order: 1,
                            frame_index: None,
                            weight_value: None,
                            sub_label: mv.ext_lower.to_ascii_uppercase(),
                        },
                    ],
                    extra_traits: trait_bits::LIVE_PHOTO | trait_bits::ANIMATED,
                    pbr_slots_mask: 0,
                });
            }
        }

        // Pass 1b: No-UUID fallback (`|taken_at - mov_mtime| <= 3s && dur <= 4s`)
        let mut by_stem: BTreeMap<String, Vec<&CandidateAsset>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            if c.hint
                .live_photo_content_id
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
            {
                continue;
            }
            if is_live_photo_still_ext(&c.ext_lower) || c.ext_lower == "mov" {
                by_stem
                    .entry(c.file_stem.to_ascii_lowercase())
                    .or_default()
                    .push(c);
            }
        }
        for (stem_low, items) in by_stem {
            if items.len() < 2 {
                continue;
            }
            let group_key = format!("live_photo_stem:{stem_low}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            let still = items.iter().copied().find(|c| {
                !claimed.contains(c.id.as_str()) && is_live_photo_still_ext(&c.ext_lower)
            });
            let motion = items.iter().copied().find(|c| {
                if claimed.contains(c.id.as_str()) || c.ext_lower != "mov" {
                    return false;
                }
                c.duration_sec
                    .or(c.hint.duration_sec)
                    .is_some_and(|d| d.is_finite() && d > 0.0 && d <= 4.0)
            });
            if let (Some(st), Some(mv)) = (still, motion) {
                let still_ts = st.hint.taken_at_ms.or(st.mtime_ms);
                let mov_ts = mv.mtime_ms.or(mv.hint.taken_at_ms);
                let time_ok = match (still_ts, mov_ts) {
                    (Some(t1), Some(t2)) => (t1 - t2).abs() <= 3_000,
                    _ => false,
                };
                if time_ok {
                    claimed.insert(st.id.as_str());
                    claimed.insert(mv.id.as_str());
                    out.push(PlannedBundle {
                        compound_kind: CompoundKind::LivePhoto,
                        dir_rel: st.dir_rel.clone(),
                        group_key,
                        primary_asset_id: st.id.clone(),
                        members: vec![
                            PlannedMember {
                                source_asset_id: st.id.clone(),
                                rel_path: st.rel_path.clone(),
                                role: "still".into(),
                                is_primary: true,
                                sort_order: 0,
                                frame_index: None,
                                weight_value: None,
                                sub_label: st.ext_lower.to_ascii_uppercase(),
                            },
                            PlannedMember {
                                source_asset_id: mv.id.clone(),
                                rel_path: mv.rel_path.clone(),
                                role: "motion_video".into(),
                                is_primary: false,
                                sort_order: 1,
                                frame_index: None,
                                weight_value: None,
                                sub_label: mv.ext_lower.to_ascii_uppercase(),
                            },
                        ],
                        extra_traits: trait_bits::LIVE_PHOTO | trait_bits::ANIMATED,
                        pbr_slots_mask: 0,
                    });
                }
            }
        }
    }

    // --- P2: RAW + JPG/HEIC (+ optional XMP) Pair ---
    {
        let mut by_stem: BTreeMap<String, Vec<&CandidateAsset>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            if is_camera_raw_ext(&c.ext_lower) || is_preview_raster_ext(&c.ext_lower) {
                by_stem
                    .entry(c.file_stem.to_ascii_lowercase())
                    .or_default()
                    .push(c);
            } else if c.ext_lower == "xmp" {
                by_stem
                    .entry(xmp_target_stem_lower(&c.file_stem))
                    .or_default()
                    .push(c);
            }
        }
        for (stem_low, items) in by_stem {
            if items.len() < 2 {
                continue;
            }
            let group_key = format!("raw_jpg:{stem_low}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            let raw_item = items
                .iter()
                .copied()
                .find(|c| is_camera_raw_ext(&c.ext_lower));
            let preview_item = items.iter().copied().find(|c| {
                is_camera_preview_ext(&c.ext_lower)
            });
            let xmp_item = items.iter().copied().find(|c| c.ext_lower == "xmp");

            let Some(raw) = raw_item else {
                continue;
            };
            if preview_item.is_none() && xmp_item.is_none() {
                continue;
            }
            if let Some(prev) = preview_item {
                // Guard: if both have taken_at_ms, require <= 5000 ms delta
                if !capture_times_match(raw.hint.taken_at_ms, prev.hint.taken_at_ms) {
                    continue;
                }
            }

            claimed.insert(raw.id.as_str());
            let mut members = vec![PlannedMember {
                source_asset_id: raw.id.clone(),
                rel_path: raw.rel_path.clone(),
                role: "raw".into(),
                is_primary: true,
                sort_order: 0,
                frame_index: None,
                weight_value: None,
                sub_label: raw.ext_lower.to_ascii_uppercase(),
            }];
            let mut order = 1i32;
            if let Some(prev) = preview_item {
                claimed.insert(prev.id.as_str());
                members.push(PlannedMember {
                    source_asset_id: prev.id.clone(),
                    rel_path: prev.rel_path.clone(),
                    role: "preview_jpg".into(),
                    is_primary: false,
                    sort_order: order,
                    frame_index: None,
                    weight_value: None,
                    sub_label: prev.ext_lower.to_ascii_uppercase(),
                });
                order += 1;
            }
            // Attach any extra same-stem RAW variants if present
            for &extra in &items {
                if !claimed.contains(extra.id.as_str()) && is_camera_raw_ext(&extra.ext_lower) {
                    claimed.insert(extra.id.as_str());
                    members.push(PlannedMember {
                        source_asset_id: extra.id.clone(),
                        rel_path: extra.rel_path.clone(),
                        role: "raw_alt".into(),
                        is_primary: false,
                        sort_order: order,
                        frame_index: None,
                        weight_value: None,
                        sub_label: extra.ext_lower.to_ascii_uppercase(),
                    });
                    order += 1;
                }
            }
            // Attach optional same-stem XMP sidecar candidate(s)
            for &extra in &items {
                if !claimed.contains(extra.id.as_str()) && extra.ext_lower == "xmp" {
                    claimed.insert(extra.id.as_str());
                    members.push(PlannedMember {
                        source_asset_id: extra.id.clone(),
                        rel_path: extra.rel_path.clone(),
                        role: "sidecar_xmp".into(),
                        is_primary: false,
                        sort_order: order,
                        frame_index: None,
                        weight_value: None,
                        sub_label: "XMP".into(),
                    });
                    order += 1;
                }
            }
            if members.len() >= 2 {
                out.push(PlannedBundle {
                    compound_kind: CompoundKind::RawJpgPair,
                    dir_rel: raw.dir_rel.clone(),
                    group_key,
                    primary_asset_id: raw.id.clone(),
                    members,
                    extra_traits: trait_bits::RAW_JPG_PAIR | trait_bits::CAMERA_RAW,
                    pbr_slots_mask: 0,
                });
            }
        }
    }

    // --- P5: Font Family (strictly by OpenType NameID 16->1, NEVER filename guessing) ---
    {
        let mut by_family: BTreeMap<String, Vec<&CandidateAsset>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            if !matches!(
                c.ext_lower.as_str(),
                "ttf" | "otf" | "ttc" | "otc" | "woff" | "woff2"
            ) {
                continue;
            }
            if let Some(ref fam) = c.hint.font_family {
                let norm = fam.trim().to_ascii_lowercase();
                if !norm.is_empty() {
                    by_family.entry(norm).or_default().push(c);
                }
            }
        }
        for (fam_key, mut items) in by_family {
            if items.len() < 2 {
                continue;
            }
            let group_key = format!("font_family:{fam_key}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            items.sort_by_key(|c| {
                (
                    c.hint.font_weight.unwrap_or(400),
                    u8::from(c.hint.font_italic.unwrap_or(false)),
                    c.rel_path.clone(),
                )
            });
            // Primary: closest weight to 400, preferring non-italic
            let primary_idx = items
                .iter()
                .enumerate()
                .min_by_key(|(_, c)| {
                    let w = c.hint.font_weight.unwrap_or(400) as i32;
                    (
                        u8::from(c.hint.font_italic.unwrap_or(false)),
                        (w - 400).abs(),
                        c.rel_path.as_str(),
                    )
                })
                .map(|(i, _)| i)
                .unwrap_or(0);
            let primary_id = items[primary_idx].id.clone();
            let mut members = Vec::with_capacity(items.len());
            for (idx, &c) in items.iter().enumerate() {
                claimed.insert(c.id.as_str());
                let w = c.hint.font_weight.unwrap_or(400);
                let italic = c.hint.font_italic.unwrap_or(false);
                let sub_label = if italic {
                    format!("{w} Italic")
                } else {
                    format!("{w}")
                };
                members.push(PlannedMember {
                    source_asset_id: c.id.clone(),
                    rel_path: c.rel_path.clone(),
                    role: "font_weight".into(),
                    is_primary: idx == primary_idx,
                    sort_order: idx as i32,
                    frame_index: None,
                    weight_value: Some(w as i64),
                    sub_label,
                });
            }
            out.push(PlannedBundle {
                compound_kind: CompoundKind::FontFamily,
                dir_rel: items[primary_idx].dir_rel.clone(),
                group_key,
                primary_asset_id: primary_id,
                members,
                extra_traits: trait_bits::FONT_FAMILY,
                pbr_slots_mask: 0,
            });
        }
    }

    // --- P6a: Explicit Reference (3D `.gltf`/`.obj`/`.usd` exact deps + Sprite Atlas JSON) ---
    // Runs BEFORE heuristic P4 PBR so `.gltf`/`.obj` referenced textures bind into Model3DBundle!
    {
        let mut by_rel: HashMap<String, &CandidateAsset> = HashMap::new();
        let mut by_dir_fname: HashMap<(String, String), &CandidateAsset> = HashMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            by_rel.insert(c.rel_path.to_ascii_lowercase(), c);
            let fname = c
                .rel_path
                .rsplit('/')
                .next()
                .unwrap_or(&c.rel_path)
                .to_ascii_lowercase();
            by_dir_fname.insert((c.dir_rel.to_ascii_lowercase(), fname), c);
        }
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) || c.hint.referenced_rel_paths.is_empty() {
                continue;
            }
            let dir_low = c.dir_rel.to_ascii_lowercase();
            let mut linked: Vec<&CandidateAsset> = Vec::new();
            let mut seen_linked: HashSet<&str> = HashSet::new();
            let mut queue: Vec<String> = c.hint.referenced_rel_paths.clone();
            let mut qi = 0usize;
            while qi < queue.len() && linked.len() < 128 {
                let r = queue[qi].clone();
                qi += 1;
                if !is_safe_ref_rel_path(&r) {
                    continue;
                }
                let raw_key = r.trim().trim_start_matches("./").to_ascii_lowercase();
                if raw_key.is_empty() {
                    continue;
                }
                let joined_key = if dir_low.is_empty() {
                    raw_key.clone()
                } else {
                    format!("{dir_low}/{raw_key}")
                };
                let target_opt = by_rel
                    .get(&raw_key)
                    .copied()
                    .or_else(|| by_rel.get(&joined_key).copied())
                    .or_else(|| {
                        let base = raw_key.rsplit('/').next().unwrap_or(&raw_key).to_string();
                        by_dir_fname.get(&(dir_low.clone(), base.clone())).copied().or_else(|| {
                            // Also resolve standard 3D texture subdirectories (`textures/`, `tex/`, `maps/`, `materials/`)
                            const TEX_SUBDIRS: &[&str] = &["textures", "tex", "maps", "materials"];
                            for sub in TEX_SUBDIRS {
                                let sub_dir = if dir_low.is_empty() {
                                    (*sub).to_string()
                                } else {
                                    format!("{dir_low}/{sub}")
                                };
                                if let Some(hit) = by_dir_fname.get(&(sub_dir, base.clone())).copied() {
                                    return Some(hit);
                                }
                            }
                            None
                        })
                    });
                if let Some(target) = target_opt {
                    if target.id != c.id
                        && !claimed.contains(target.id.as_str())
                        && seen_linked.insert(target.id.as_str())
                    {
                        linked.push(target);
                        // Transitive `.obj -> .mtl -> texture` resolution
                        if target.ext_lower == "mtl" {
                            for sub_r in &target.hint.referenced_rel_paths {
                                if is_safe_ref_rel_path(sub_r) {
                                    queue.push(sub_r.clone());
                                }
                            }
                        }
                    }
                }
            }
            if linked.is_empty() {
                continue;
            }
            if c.ext_lower == "json" {
                let group_key = format!(
                    "ref:{}:{}",
                    CompoundKind::SpriteSheet.key(),
                    c.file_stem.to_ascii_lowercase()
                );
                if suppressed_keys.contains(&group_key) {
                    continue;
                }
                let img = linked[0];
                claimed.insert(img.id.as_str());
                claimed.insert(c.id.as_str());
                let mut members = vec![
                    PlannedMember {
                        source_asset_id: img.id.clone(),
                        rel_path: img.rel_path.clone(),
                        role: "atlas_image".into(),
                        is_primary: true,
                        sort_order: 0,
                        frame_index: None,
                        weight_value: None,
                        sub_label: img.ext_lower.to_ascii_uppercase(),
                    },
                    PlannedMember {
                        source_asset_id: c.id.clone(),
                        rel_path: c.rel_path.clone(),
                        role: "atlas_meta".into(),
                        is_primary: false,
                        sort_order: 1,
                        frame_index: None,
                        weight_value: None,
                        sub_label: c.ext_lower.to_ascii_uppercase(),
                    },
                ];
                for (i, &extra) in linked.iter().skip(1).enumerate() {
                    claimed.insert(extra.id.as_str());
                    members.push(PlannedMember {
                        source_asset_id: extra.id.clone(),
                        rel_path: extra.rel_path.clone(),
                        role: "atlas_image".into(),
                        is_primary: false,
                        sort_order: (i + 2) as i32,
                        frame_index: None,
                        weight_value: None,
                        sub_label: extra.ext_lower.to_ascii_uppercase(),
                    });
                }
                out.push(PlannedBundle {
                    compound_kind: CompoundKind::SpriteSheet,
                    dir_rel: img.dir_rel.clone(),
                    group_key,
                    primary_asset_id: img.id.clone(),
                    members,
                    extra_traits: trait_bits::SPRITE_SHEET,
                    pbr_slots_mask: 0,
                });
                continue;
            }

            let is_3d = matches!(
                c.ext_lower.as_str(),
                "gltf" | "obj" | "usd" | "usda" | "usdc"
            );
            let (kind, extra_traits, primary_role) = if is_3d {
                (CompoundKind::Model3DBundle, trait_bits::SCENE_3D, "model")
            } else {
                (CompoundKind::ProjectPreviewPair, 0u64, "project")
            };
            let group_key = format!("ref:{}:{}", kind.key(), c.file_stem.to_ascii_lowercase());
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            claimed.insert(c.id.as_str());
            let mut members = vec![PlannedMember {
                source_asset_id: c.id.clone(),
                rel_path: c.rel_path.clone(),
                role: primary_role.into(),
                is_primary: true,
                sort_order: 0,
                frame_index: None,
                weight_value: None,
                sub_label: c.ext_lower.to_ascii_uppercase(),
            }];
            for (i, &t) in linked.iter().enumerate() {
                claimed.insert(t.id.as_str());
                let role_str = if is_3d {
                    match t.ext_lower.as_str() {
                        "bin" => "bin",
                        "mtl" => "mtl",
                        "png" | "jpg" | "jpeg" | "webp" | "tga" | "tif" | "tiff" | "exr" | "hdr"
                        | "ktx2" | "dds" | "bmp" => "texture",
                        _ => "resource",
                    }
                } else {
                    "attachment"
                };
                members.push(PlannedMember {
                    source_asset_id: t.id.clone(),
                    rel_path: t.rel_path.clone(),
                    role: role_str.into(),
                    is_primary: false,
                    sort_order: (i + 1) as i32,
                    frame_index: None,
                    weight_value: None,
                    sub_label: t.ext_lower.to_ascii_uppercase(),
                });
            }
            out.push(PlannedBundle {
                compound_kind: kind,
                dir_rel: c.dir_rel.clone(),
                group_key,
                primary_asset_id: c.id.clone(),
                members,
                extra_traits,
                pbr_slots_mask: 0,
            });
        }
    }

    // --- P4: PBR Material Set (>= 2 distinct slots + >= 1 strong physical channel;
    //     strips resolution/UDIM suffixes and bundles same-stem `.mtlx`/`.sbsar`) ---
    {
        let mut by_base: BTreeMap<String, Vec<(&CandidateAsset, &'static str, u32)>> =
            BTreeMap::new();
        let mut mat_defs_by_base: BTreeMap<String, Vec<&CandidateAsset>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            if matches!(c.ext_lower.as_str(), "mtlx" | "sbsar") {
                let key = strip_pbr_qualifiers(&c.file_stem.to_ascii_lowercase());
                if key.len() >= 2 {
                    mat_defs_by_base.entry(key).or_default().push(c);
                }
                continue;
            }
            if !matches!(
                c.ext_lower.as_str(),
                "png" | "jpg" | "jpeg" | "tif" | "tiff" | "exr" | "tga" | "webp" | "hdr" | "ktx2" | "dds"
            ) {
                continue;
            }
            let stem_low = c.file_stem.to_ascii_lowercase();
            if let Some((base, role, mask)) = parse_pbr_suffix(&stem_low) {
                by_base.entry(base).or_default().push((c, role, mask));
            }
        }
        for (base_key, mut items) in by_base {
            let group_key = format!("pbr:{base_key}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            let mut distinct_roles: HashSet<&str> = HashSet::new();
            let mut slots_mask = 0u32;
            for &(_, r, m) in &items {
                distinct_roles.insert(r);
                slots_mask |= m;
            }
            if distinct_roles.len() < 2 || (slots_mask & PBR_STRONG_PHYSICAL_MASK) == 0 {
                continue;
            }
            // Pull in any same-stem `.mtlx`/`.sbsar` material descriptor files
            if let Some(defs) = mat_defs_by_base.get(&base_key) {
                for &d in defs {
                    if !claimed.contains(d.id.as_str()) {
                        items.push((d, "material_def", 0));
                    }
                }
            }
            // Prefer albedo > material_def > normal > deterministic first
            let primary_idx = items
                .iter()
                .position(|(_, r, _)| *r == "albedo")
                .or_else(|| items.iter().position(|(_, r, _)| *r == "material_def"))
                .or_else(|| items.iter().position(|(_, r, _)| *r == "normal"))
                .unwrap_or(0);
            let primary_id = items[primary_idx].0.id.clone();
            let mut members = Vec::with_capacity(items.len());
            for (idx, &(c, role, _)) in items.iter().enumerate() {
                claimed.insert(c.id.as_str());
                members.push(PlannedMember {
                    source_asset_id: c.id.clone(),
                    rel_path: c.rel_path.clone(),
                    role: role.into(),
                    is_primary: idx == primary_idx,
                    sort_order: idx as i32,
                    frame_index: None,
                    weight_value: None,
                    sub_label: if role == "material_def" {
                        c.ext_lower.to_ascii_uppercase()
                    } else {
                        role.to_ascii_uppercase()
                    },
                });
            }
            out.push(PlannedBundle {
                compound_kind: CompoundKind::PbrMaterialSet,
                dir_rel: items[primary_idx].0.dir_rel.clone(),
                group_key,
                primary_asset_id: primary_id,
                members,
                extra_traits: trait_bits::PBR_MATERIAL,
                pbr_slots_mask: slots_mask,
            });
        }
    }

    // --- P3: Image Sequence (`^(.+?[._-])?(\d{3,8})$`, >=4 frames / EXR·DPX·TGA >=3,
    //     step mode in {1,2}, missing < 15%, first/mid/last dims equal, strict camera burst guard) ---
    {
        let mut by_seq: BTreeMap<(String, String), Vec<(&CandidateAsset, i64)>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) || !is_seq_frame_ext(&c.ext_lower) {
                continue;
            }
            if let Some((prefix, frame_num, _width)) = parse_sequence_stem(&c.file_stem) {
                let prefix_up = prefix.to_ascii_uppercase();
                let in_seq_dir = c.hint.is_render_seq_hint || dir_has_seq_render_hint(&c.dir_rel);
                // Anti-burst guard: camera burst photos are NOT VFX/render sequences unless in seq/render/timelapse dir
                if !in_seq_dir && is_camera_burst_prefix(&prefix_up) {
                    continue;
                }
                if c.hint.has_camera_make
                    && !in_seq_dir
                    && !matches!(c.ext_lower.as_str(), "exr" | "dpx" | "tga")
                {
                    continue;
                }
                by_seq
                    .entry((prefix.to_ascii_lowercase(), c.ext_lower.clone()))
                    .or_default()
                    .push((c, frame_num));
            }
        }
        for ((prefix_low, ext_low), mut frames) in by_seq {
            let min_frames = if matches!(ext_low.as_str(), "exr" | "dpx" | "tga") {
                3
            } else {
                4
            };
            if frames.len() < min_frames {
                continue;
            }
            let group_key = format!("seq:{prefix_low}.{ext_low}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            // Group-level camera EXIF guard: if any frame carries camera EXIF Make/Model outside a
            // render/seq/timelapse directory, reject the whole burst cleanly.
            let group_has_seq_dir = frames
                .iter()
                .any(|(c, _)| c.hint.is_render_seq_hint || dir_has_seq_render_hint(&c.dir_rel));
            if !group_has_seq_dir
                && !matches!(ext_low.as_str(), "exr" | "dpx" | "tga")
                && frames.iter().any(|(c, _)| c.hint.has_camera_make)
            {
                continue;
            }

            frames.sort_by_key(|(_, f)| *f);
            // Reject duplicate frame numbers and compute step frequency distribution
            let mut diff_counts: BTreeMap<i64, usize> = BTreeMap::new();
            let mut has_dup = false;
            for pair in frames.windows(2) {
                let diff = pair[1].1 - pair[0].1;
                if diff <= 0 {
                    has_dup = true;
                    break;
                }
                *diff_counts.entry(diff).or_insert(0) += 1;
            }
            if has_dup || diff_counts.is_empty() {
                continue;
            }
            // Step mode (tie-break smallest step) must be in {1, 2}
            let step_mode = diff_counts
                .iter()
                .max_by(|(d1, c1), (d2, c2)| c1.cmp(c2).then_with(|| d2.cmp(d1)))
                .map(|(&d, _)| d)
                .unwrap_or(0);
            if step_mode != 1 && step_mode != 2 {
                continue;
            }
            let first_f = frames[0].1;
            let last_f = frames[frames.len() - 1].1;
            let span = last_f - first_f;
            if step_mode == 2 && frames.iter().any(|(_, f)| (f - first_f) % 2 != 0) {
                continue;
            }
            let expected = (span / step_mode) + 1;
            let present = frames.len() as i64;
            if expected < present || expected <= 0 {
                continue;
            }
            let missing = expected - present;
            if (missing as f64) / (expected as f64) >= 0.15 {
                continue;
            }

            // First / Middle / Last pixel dimensions must match when dimensions are known
            let dims_of = |c: &CandidateAsset| -> Option<(u32, u32)> {
                let w = c.width?.round();
                let h = c.height?.round();
                if w > 0.0 && h > 0.0 {
                    Some((w as u32, h as u32))
                } else {
                    None
                }
            };
            let d_first = dims_of(frames[0].0);
            let d_mid = dims_of(frames[frames.len() / 2].0);
            let d_last = dims_of(frames[frames.len() - 1].0);
            if d_first.is_some() || d_mid.is_some() || d_last.is_some() {
                if d_first != d_mid || d_mid != d_last {
                    continue;
                }
            }

            let primary_id = frames[0].0.id.clone();
            let mut members = Vec::with_capacity(frames.len());
            for (idx, &(c, frame_num)) in frames.iter().enumerate() {
                claimed.insert(c.id.as_str());
                members.push(PlannedMember {
                    source_asset_id: c.id.clone(),
                    rel_path: c.rel_path.clone(),
                    role: "frame".into(),
                    is_primary: idx == 0,
                    sort_order: idx as i32,
                    frame_index: Some(frame_num),
                    weight_value: None,
                    sub_label: format!("f{frame_num}"),
                });
            }
            out.push(PlannedBundle {
                compound_kind: CompoundKind::ImageSequence,
                dir_rel: frames[0].0.dir_rel.clone(),
                group_key,
                primary_asset_id: primary_id,
                members,
                extra_traits: trait_bits::IMAGE_SEQUENCE | trait_bits::ANIMATED,
                pbr_slots_mask: 0,
            });
        }
    }

    // --- P6b: Design Source + Same-Stem Preview Pair (e.g. `poster.psd` + `poster.png`) ---
    {
        let mut by_design_stem: BTreeMap<String, Vec<&CandidateAsset>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            if is_design_source_ext(&c.ext_lower)
                || is_design_preview_ext(&c.ext_lower)
            {
                by_design_stem
                    .entry(c.file_stem.to_ascii_lowercase())
                    .or_default()
                    .push(c);
            }
        }
        for (stem_low, items) in by_design_stem {
            if items.len() < 2 {
                continue;
            }
            let group_key = format!("project_pair:{stem_low}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            let proj = items
                .iter()
                .copied()
                .find(|c| !claimed.contains(c.id.as_str()) && is_design_source_ext(&c.ext_lower));
            let prev = items.iter().copied().find(|c| {
                !claimed.contains(c.id.as_str())
                    && is_design_preview_ext(&c.ext_lower)
            });
            if let (Some(p), Some(img)) = (proj, prev) {
                claimed.insert(p.id.as_str());
                claimed.insert(img.id.as_str());
                out.push(PlannedBundle {
                    compound_kind: CompoundKind::ProjectPreviewPair,
                    dir_rel: p.dir_rel.clone(),
                    group_key,
                    primary_asset_id: p.id.clone(),
                    members: vec![
                        PlannedMember {
                            source_asset_id: p.id.clone(),
                            rel_path: p.rel_path.clone(),
                            role: "project".into(),
                            is_primary: true,
                            sort_order: 0,
                            frame_index: None,
                            weight_value: None,
                            sub_label: p.ext_lower.to_ascii_uppercase(),
                        },
                        PlannedMember {
                            source_asset_id: img.id.clone(),
                            rel_path: img.rel_path.clone(),
                            role: "preview".into(),
                            is_primary: false,
                            sort_order: 1,
                            frame_index: None,
                            weight_value: None,
                            sub_label: img.ext_lower.to_ascii_uppercase(),
                        },
                    ],
                    extra_traits: 0,
                    pbr_slots_mask: 0,
                });
            }
        }
    }

    // --- P7: Audio Stems (>=2 distinct stem roles, equal duration <= max(0.25s, 1% * dur),
    //     primary prefers full > mix, excluding unequal-duration outlier tracks) ---
    {
        let mut by_base: BTreeMap<String, Vec<(&CandidateAsset, &'static str)>> = BTreeMap::new();
        for &c in &eligible {
            if claimed.contains(c.id.as_str()) {
                continue;
            }
            if !matches!(
                c.ext_lower.as_str(),
                "wav" | "flac" | "aiff" | "aif" | "mp3" | "m4a" | "ogg" | "opus" | "caf" | "alac"
            ) {
                continue;
            }
            let stem_low = c.file_stem.to_ascii_lowercase();
            if let Some((base, role)) = parse_audio_stem_suffix(&stem_low) {
                by_base.entry(base).or_default().push((c, role));
            }
        }
        for (base_key, mut items) in by_base {
            let group_key = format!("stems:{base_key}");
            if suppressed_keys.contains(&group_key) {
                continue;
            }
            items.sort_by(|a, b| a.0.rel_path.cmp(&b.0.rel_path));
            let dur_of = |c: &CandidateAsset| -> Option<f64> {
                c.duration_sec
                    .or(c.hint.duration_sec)
                    .filter(|d| d.is_finite() && *d > 0.0)
            };
            let timed: Vec<(&CandidateAsset, &'static str, f64)> = items
                .iter()
                .filter_map(|&(c, r)| dur_of(c).map(|d| (c, r, d)))
                .collect();

            let chosen: Vec<(&CandidateAsset, &'static str)> = if !timed.is_empty() {
                // Cluster timed tracks within tolerance `<= max(0.25s, 1% * max_dur)` so unequal
                // outlier tracks are excluded instead of poisoning valid equal-length stems.
                let mut best_cluster: Vec<(&CandidateAsset, &'static str)> = Vec::new();
                let mut best_score: (u8, usize, usize) = (0, 0, 0);
                for &(_, _, anchor_d) in &timed {
                    let mut cluster: Vec<(&CandidateAsset, &'static str, f64)> = timed
                        .iter()
                        .copied()
                        .filter(|&(_, _, d)| {
                            let tol = 0.25_f64.max(0.01 * anchor_d.max(d));
                            (d - anchor_d).abs() <= tol
                        })
                        .collect();
                    if cluster.len() < 2 {
                        continue;
                    }
                    let min_d = cluster.iter().map(|x| x.2).fold(f64::INFINITY, f64::min);
                    let max_d = cluster.iter().map(|x| x.2).fold(0.0, f64::max);
                    if (max_d - min_d) > 0.25_f64.max(0.01 * max_d) {
                        // Trim farthest tracks if pairwise span exceeded tolerance
                        cluster.sort_by(|a, b| {
                            (a.2 - anchor_d)
                                .abs()
                                .partial_cmp(&(b.2 - anchor_d).abs())
                                .unwrap_or(std::cmp::Ordering::Equal)
                        });
                        let mut kept: Vec<(&CandidateAsset, &'static str, f64)> = Vec::new();
                        for cand in cluster {
                            let next_min = kept
                                .iter()
                                .map(|x| x.2)
                                .fold(cand.2, f64::min);
                            let next_max = kept
                                .iter()
                                .map(|x| x.2)
                                .fold(cand.2, f64::max);
                            if (next_max - next_min) <= 0.25_f64.max(0.01 * next_max) {
                                kept.push(cand);
                            }
                        }
                        cluster = kept;
                    }
                    let distinct_roles: HashSet<&str> = cluster.iter().map(|x| x.1).collect();
                    if distinct_roles.len() < 2 {
                        continue;
                    }
                    let has_primary = u8::from(
                        distinct_roles.contains("full") || distinct_roles.contains("mix"),
                    );
                    let score = (has_primary, distinct_roles.len(), cluster.len());
                    if score > best_score {
                        best_score = score;
                        best_cluster = cluster.into_iter().map(|(c, r, _)| (c, r)).collect();
                    }
                }
                best_cluster
            } else {
                let roles: HashSet<&str> = items.iter().map(|(_, r)| *r).collect();
                if roles.len() < 2 {
                    Vec::new()
                } else {
                    items
                }
            };

            if chosen.len() < 2 {
                continue;
            }
            let primary_idx = chosen
                .iter()
                .position(|(_, r)| *r == "full")
                .or_else(|| chosen.iter().position(|(_, r)| *r == "mix"))
                .unwrap_or(0);
            let primary_id = chosen[primary_idx].0.id.clone();
            let mut members = Vec::with_capacity(chosen.len());
            for (idx, &(c, role)) in chosen.iter().enumerate() {
                claimed.insert(c.id.as_str());
                members.push(PlannedMember {
                    source_asset_id: c.id.clone(),
                    rel_path: c.rel_path.clone(),
                    role: role.into(),
                    is_primary: idx == primary_idx,
                    sort_order: idx as i32,
                    frame_index: None,
                    weight_value: None,
                    sub_label: role.to_ascii_uppercase(),
                });
            }
            out.push(PlannedBundle {
                compound_kind: CompoundKind::AudioStems,
                dir_rel: chosen[primary_idx].0.dir_rel.clone(),
                group_key,
                primary_asset_id: primary_id,
                members,
                extra_traits: trait_bits::AUDIO_STEMS | trait_bits::AUDIO_WAVEFORM,
                pbr_slots_mask: 0,
            });
        }
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk(id: &str, rel: &str, ext: &str, hint: CompoundHint) -> CandidateAsset {
        let (dir_rel, file_stem) = split_rel_dir_and_stem(rel);
        CandidateAsset {
            id: id.into(),
            root_id: "r1".into(),
            rel_path: rel.into(),
            dir_rel,
            file_stem,
            ext_lower: ext.into(),
            size_bytes: 1024,
            width: Some(1920.0),
            height: Some(1080.0),
            duration_sec: hint.duration_sec,
            mtime_ms: hint.taken_at_ms,
            bundle_policy: BundlePolicy::Auto,
            hint,
        }
    }

    #[test]
    fn p2_raw_jpg_pair_respects_taken_at_and_suppressions() {
        let h1 = CompoundHint { taken_at_ms: Some(100_000), ..Default::default() };
        let h2 = CompoundHint { taken_at_ms: Some(102_000), ..Default::default() };
        let cands = vec![
            mk("a1", "shoot/DSCF001.RAF", "raf", h1),
            mk("a2", "shoot/DSCF001.JPG", "jpg", h2),
        ];
        let bundles = detect_bundles_in_dir(&cands, &HashSet::new());
        assert_eq!(bundles.len(), 1);
        assert_eq!(bundles[0].compound_kind, CompoundKind::RawJpgPair);
        assert_eq!(bundles[0].primary_asset_id, "a1");
        assert_eq!(bundles[0].members.len(), 2);

        // Suppression prevents re-bundling
        let mut sup = HashSet::new();
        sup.insert(bundles[0].group_key.clone());
        assert!(detect_bundles_in_dir(&cands, &sup).is_empty());
    }

    #[test]
    fn p3_sequence_blocks_camera_bursts_but_groups_vfx_renders() {
        let burst = vec![
            mk("b1", "trip/IMG_0001.jpg", "jpg", CompoundHint::default()),
            mk("b2", "trip/IMG_0002.jpg", "jpg", CompoundHint::default()),
            mk("b3", "trip/IMG_0003.jpg", "jpg", CompoundHint::default()),
        ];
        assert!(detect_bundles_in_dir(&burst, &HashSet::new()).is_empty());

        let seq = vec![
            mk("s1", "vfx/shot_0001.exr", "exr", CompoundHint::default()),
            mk("s2", "vfx/shot_0002.exr", "exr", CompoundHint::default()),
            mk("s3", "vfx/shot_0003.exr", "exr", CompoundHint::default()),
        ];
        let res = detect_bundles_in_dir(&seq, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::ImageSequence);
        assert_eq!(res[0].members.len(), 3);
    }

    #[test]
    fn p4_pbr_and_p5_font_family_guards() {
        let pbr = vec![
            mk("m1", "tex/brick_albedo.png", "png", CompoundHint::default()),
            mk("m2", "tex/brick_normal.png", "png", CompoundHint::default()),
            mk("m3", "tex/brick_roughness.png", "png", CompoundHint::default()),
        ];
        let res = detect_bundles_in_dir(&pbr, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::PbrMaterialSet);
        assert_eq!(res[0].primary_asset_id, "m1");

        // Font without OpenType NameID 16 hint MUST NOT guess by filename
        let no_hint_fonts = vec![
            mk("f1", "fonts/Inter-Regular.otf", "otf", CompoundHint::default()),
            mk("f2", "fonts/Inter-Bold.otf", "otf", CompoundHint::default()),
        ];
        assert!(detect_bundles_in_dir(&no_hint_fonts, &HashSet::new()).is_empty());

        let hinted_fonts = vec![
            mk(
                "f1",
                "fonts/Inter-Bold.otf",
                "otf",
                CompoundHint {
                    font_family: Some("Inter".into()),
                    font_weight: Some(700),
                    font_italic: Some(false),
                    ..Default::default()
                },
            ),
            mk(
                "f2",
                "fonts/Inter-Regular.otf",
                "otf",
                CompoundHint {
                    font_family: Some("Inter".into()),
                    font_weight: Some(400),
                    font_italic: Some(false),
                    ..Default::default()
                },
            ),
        ];
        let fres = detect_bundles_in_dir(&hinted_fonts, &HashSet::new());
        assert_eq!(fres.len(), 1);
        assert_eq!(fres[0].compound_kind, CompoundKind::FontFamily);
        assert_eq!(fres[0].primary_asset_id, "f2"); // 400 Regular chosen as primary
    }

    #[test]
    fn p2_raw_jpg_xmp_and_p6_sprite_atlas_and_design_preview_pair() {
        // P2: RAW + JPG + XMP (`DSCF002.RAF.xmp` stem normalization)
        let raw_trio = vec![
            mk("r1", "shoot/DSCF002.RAF", "raf", CompoundHint::default()),
            mk("r2", "shoot/DSCF002.JPG", "jpg", CompoundHint::default()),
            mk("r3", "shoot/DSCF002.RAF.xmp", "xmp", CompoundHint::default()),
        ];
        let b_raw = detect_bundles_in_dir(&raw_trio, &HashSet::new());
        assert_eq!(b_raw.len(), 1);
        assert_eq!(b_raw[0].compound_kind, CompoundKind::RawJpgPair);
        assert_eq!(b_raw[0].primary_asset_id, "r1");
        assert_eq!(b_raw[0].members.len(), 3);
        assert!(b_raw[0].members.iter().any(|m| m.role == "sidecar_xmp" && m.source_asset_id == "r3"));

        // P6: Sprite Atlas JSON referencing bare sibling filename inside subdirectory
        let sprite_cands = vec![
            mk(
                "j1",
                "sprites/hero.json",
                "json",
                CompoundHint {
                    referenced_rel_paths: vec!["hero.png".into()],
                    ..Default::default()
                },
            ),
            mk("p1", "sprites/hero.png", "png", CompoundHint::default()),
        ];
        let b_sp = detect_bundles_in_dir(&sprite_cands, &HashSet::new());
        assert_eq!(b_sp.len(), 1);
        assert_eq!(b_sp[0].compound_kind, CompoundKind::SpriteSheet);
        assert_eq!(b_sp[0].primary_asset_id, "p1", "atlas_image must be primary");
        assert!(b_sp[0].members.iter().any(|m| m.role == "atlas_image" && m.is_primary));
        assert!(b_sp[0].members.iter().any(|m| m.role == "atlas_meta" && !m.is_primary));

        // P6b: Design source + preview pair
        let design_pair = vec![
            mk("d1", "brand/poster.psd", "psd", CompoundHint::default()),
            mk("d2", "brand/poster.png", "png", CompoundHint::default()),
        ];
        let b_dp = detect_bundles_in_dir(&design_pair, &HashSet::new());
        assert_eq!(b_dp.len(), 1);
        assert_eq!(b_dp[0].compound_kind, CompoundKind::ProjectPreviewPair);
        assert_eq!(b_dp[0].primary_asset_id, "d1");
    }

    #[test]
    fn p1_live_photo_uuid_and_fallback_guards() {
        // 1. Strong Apple ContentIdentifier UUID match (HEIC + MOV <= 6s)
        let uuid = "8F3A2B1C-1234-4567-89AB-CDEF01234567";
        let live_uuid = vec![
            mk(
                "lp1",
                "dcim/IMG_1001.heic",
                "heic",
                CompoundHint {
                    live_photo_content_id: Some(uuid.into()),
                    ..Default::default()
                },
            ),
            mk(
                "lp2",
                "dcim/IMG_1001.mov",
                "mov",
                CompoundHint {
                    live_photo_content_id: Some(uuid.to_ascii_lowercase()),
                    duration_sec: Some(3.2),
                    ..Default::default()
                },
            ),
        ];
        let res = detect_bundles_in_dir(&live_uuid, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::LivePhoto);
        assert_eq!(res[0].primary_asset_id, "lp1");
        assert!(res[0].members.iter().any(|m| m.role == "motion_video" && m.source_asset_id == "lp2"));

        // 2. Reject MOV > 6s even with matching UUID
        let too_long = vec![
            mk(
                "l1",
                "dcim/IMG_1002.dng",
                "dng",
                CompoundHint {
                    live_photo_content_id: Some(uuid.into()),
                    ..Default::default()
                },
            ),
            mk(
                "l2",
                "dcim/IMG_1002.mov",
                "mov",
                CompoundHint {
                    live_photo_content_id: Some(uuid.into()),
                    duration_sec: Some(7.5),
                    ..Default::default()
                },
            ),
        ];
        assert!(detect_bundles_in_dir(&too_long, &HashSet::new()).is_empty());

        // 3. No-UUID fallback: same stem + |taken_at - mov_mtime| <= 3s && dur <= 4s
        let mut st = mk(
            "f1",
            "trip/SUNSET.jpg",
            "jpg",
            CompoundHint {
                taken_at_ms: Some(1_700_000_000_000),
                ..Default::default()
            },
        );
        st.mtime_ms = Some(1_700_000_000_000);
        let mut mv = mk(
            "f2",
            "trip/SUNSET.mov",
            "mov",
            CompoundHint {
                duration_sec: Some(2.8),
                ..Default::default()
            },
        );
        mv.mtime_ms = Some(1_700_000_002_500); // +2.5s <= 3s
        let fb = detect_bundles_in_dir(&[st.clone(), mv.clone()], &HashSet::new());
        assert_eq!(fb.len(), 1);
        assert_eq!(fb[0].compound_kind, CompoundKind::LivePhoto);

        // 4. Reject no-UUID fallback when |taken_at - mov_mtime| > 3s or dur > 4s
        mv.mtime_ms = Some(1_700_000_005_000); // +5s > 3s
        assert!(detect_bundles_in_dir(&[st.clone(), mv.clone()], &HashSet::new()).is_empty());
        mv.mtime_ms = Some(1_700_000_001_000);
        mv.duration_sec = Some(4.5); // > 4s
        assert!(detect_bundles_in_dir(&[st, mv], &HashSet::new()).is_empty());
    }

    #[test]
    fn p3_image_sequence_rules_and_camera_burst_hard_guard() {
        // 1. Standard 6-frame PNG sequence (`>= 4` frames)
        let png_seq: Vec<CandidateAsset> = (1..=6)
            .map(|i| mk(&format!("p{i}"), &format!("shots/render_{i:04}.png"), "png", CompoundHint::default()))
            .collect();
        let res = detect_bundles_in_dir(&png_seq, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::ImageSequence);
        assert_eq!(res[0].members.len(), 6);
        assert_eq!(res[0].members[0].frame_index, Some(1));
        assert_eq!(res[0].members[5].frame_index, Some(6));

        // 2. Only 3 PNG frames must NOT bundle (PNG requires >= 4; EXR/DPX/TGA allow >= 3)
        assert!(detect_bundles_in_dir(&png_seq[..3], &HashSet::new()).is_empty());
        let dpx_seq: Vec<CandidateAsset> = (1001..=1003)
            .map(|i| mk(&format!("d{i}"), &format!("plates/comp.{i}.dpx"), "dpx", CompoundHint::default()))
            .collect();
        let res_dpx = detect_bundles_in_dir(&dpx_seq, &HashSet::new());
        assert_eq!(res_dpx.len(), 1);
        assert_eq!(res_dpx[0].members.len(), 3);

        // 3. Hard camera burst guard: non-IMG prefix JPGs with EXIF camera Make/Model MUST NOT bundle
        let camera_burst: Vec<CandidateAsset> = (1..=6)
            .map(|i| {
                mk(
                    &format!("c{i}"),
                    &format!("vacation/beach_{i:04}.jpg"),
                    "jpg",
                    CompoundHint {
                        has_camera_make: true,
                        ..Default::default()
                    },
                )
            })
            .collect();
        assert!(
            detect_bundles_in_dir(&camera_burst, &HashSet::new()).is_empty(),
            "camera EXIF Make/Model JPGs must NEVER auto-bundle outside seq/render/timelapse dirs"
        );

        // 4. Same camera EXIF JPGs inside a `timelapse` directory DO bundle
        let timelapse: Vec<CandidateAsset> = (1..=5)
            .map(|i| {
                mk(
                    &format!("t{i}"),
                    &format!("timelapse_sunset/IMG_{i:04}.jpg"),
                    "jpg",
                    CompoundHint {
                        has_camera_make: true,
                        ..Default::default()
                    },
                )
            })
            .collect();
        let res_tl = detect_bundles_in_dir(&timelapse, &HashSet::new());
        assert_eq!(res_tl.len(), 1);
        assert_eq!(res_tl[0].members.len(), 5);

        // 5. Missing frame ratio: 1 missing out of 10 (10% < 15%) OK; 3 missing out of 10 (30% >= 15%) REJECT
        let sparse_ok: Vec<CandidateAsset> = [1, 2, 3, 4, 6, 7, 8, 9, 10]
            .iter()
            .map(|&i| mk(&format!("ok{i}"), &format!("vfx/fire_{i:04}.png"), "png", CompoundHint::default()))
            .collect();
        assert_eq!(detect_bundles_in_dir(&sparse_ok, &HashSet::new()).len(), 1);
        let sparse_bad: Vec<CandidateAsset> = [1, 2, 3, 7, 8, 9, 10]
            .iter()
            .map(|&i| mk(&format!("bd{i}"), &format!("vfx/fire_{i:04}.png"), "png", CompoundHint::default()))
            .collect();
        assert!(detect_bundles_in_dir(&sparse_bad, &HashSet::new()).is_empty());

        // 6. Dimension mismatch between first/mid/last rejects sequence
        let mut dim_mismatch = png_seq.clone();
        dim_mismatch[5].width = Some(1280.0);
        dim_mismatch[5].height = Some(720.0);
        assert!(detect_bundles_in_dir(&dim_mismatch, &HashSet::new()).is_empty());
    }

    #[test]
    fn p7_audio_stems_duration_tolerance_and_outlier_exclusion() {
        let mk_wav = |id: &str, rel: &str, dur: f64| {
            mk(
                id,
                rel,
                "wav",
                CompoundHint {
                    duration_sec: Some(dur),
                    ..Default::default()
                },
            )
        };
        // Equal-duration stems (`full` + `drums` + `bass`) + unequal outlier (`fx` 1.0s)
        let cands = vec![
            mk_wav("s_drums", "tracks/song_drums.wav", 4.00),
            mk_wav("s_full", "tracks/song_full.wav", 4.05),
            mk_wav("s_bass", "tracks/song_bass.wav", 3.98),
            mk_wav("s_fx", "tracks/song_fx.wav", 1.00),
        ];
        let res = detect_bundles_in_dir(&cands, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::AudioStems);
        assert_eq!(res[0].primary_asset_id, "s_full", "full must be preferred primary");
        assert_eq!(res[0].members.len(), 3, "unequal 1.0s outlier track must not be absorbed");
        assert!(!res[0].members.iter().any(|m| m.source_asset_id == "s_fx"));

        // Long 180s tracks tolerate 1% (1.8s) drift
        let long_stems = vec![
            mk_wav("l_mix", "tracks/anthem_mix.wav", 180.0),
            mk_wav("l_vox", "tracks/anthem_vocal.wav", 181.5),
            mk_wav("l_bak", "tracks/anthem_backing.wav", 180.4),
        ];
        let res_long = detect_bundles_in_dir(&long_stems, &HashSet::new());
        assert_eq!(res_long.len(), 1);
        assert_eq!(res_long[0].primary_asset_id, "l_mix");
        assert_eq!(res_long[0].members.len(), 3);

        // Two tracks with > max(0.25s, 1%) error must NOT bundle
        let bad_pair = vec![
            mk_wav("b1", "tracks/demo_full.wav", 4.0),
            mk_wav("b2", "tracks/demo_drums.wav", 4.6),
        ];
        assert!(detect_bundles_in_dir(&bad_pair, &HashSet::new()).is_empty());
    }

    #[test]
    fn p4_pbr_res_udim_mtlx_and_strong_physical_guard() {
        // 1. Resolution + UDIM stripped + same-stem `.mtlx` included + bitmask populated
        let cands = vec![
            mk("t1", "mats/WoodOak_4K_BaseColor_1001.png", "png", CompoundHint::default()),
            mk("t2", "mats/WoodOak_4K_NormalGL_1001.png", "png", CompoundHint::default()),
            mk("t3", "mats/WoodOak_2K_ORM.png", "png", CompoundHint::default()),
            mk("t4", "mats/WoodOak_4K.mtlx", "mtlx", CompoundHint::default()),
        ];
        let res = detect_bundles_in_dir(&cands, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::PbrMaterialSet);
        assert_eq!(res[0].primary_asset_id, "t1");
        assert_eq!(res[0].members.len(), 4);
        assert!(res[0].members.iter().any(|m| m.role == "material_def" && m.source_asset_id == "t4"));
        let mask = res[0].pbr_slots_mask;
        assert_ne!(mask & PBR_SLOT_ALBEDO, 0);
        assert_ne!(mask & PBR_SLOT_NORMAL, 0);
        assert_ne!(mask & PBR_SLOT_AO, 0);
        assert_ne!(mask & PBR_SLOT_ROUGHNESS, 0);
        assert_ne!(mask & PBR_SLOT_METALLIC, 0);

        // 2. Hard guard: Albedo + Opacity + Emissive ONLY (0 strong physical channels) MUST NOT bundle!
        let weak_only = vec![
            mk("w1", "ui/logo_color.png", "png", CompoundHint::default()),
            mk("w2", "ui/logo_opacity.png", "png", CompoundHint::default()),
            mk("w3", "ui/logo_emissive.png", "png", CompoundHint::default()),
        ];
        assert!(detect_bundles_in_dir(&weak_only, &HashSet::new()).is_empty());
    }

    #[test]
    fn p6a_gltf_obj_mtl_exact_refs_and_traversal_guard() {
        // 1. glTF references `.bin` + PBR-named textures -> P6a claims them as Model3DBundle (beats P4!)
        let gltf = vec![
            mk(
                "g0",
                "mesh/hero.gltf",
                "gltf",
                CompoundHint {
                    referenced_rel_paths: vec![
                        "hero.bin".into(),
                        "hero_albedo.png".into(),
                        "hero_normal.png".into(),
                        "../escape.png".into(), // traversal MUST be ignored!
                    ],
                    ..Default::default()
                },
            ),
            mk("g1", "mesh/hero.bin", "bin", CompoundHint::default()),
            mk("g2", "mesh/hero_albedo.png", "png", CompoundHint::default()),
            mk("g3", "mesh/hero_normal.png", "png", CompoundHint::default()),
            mk("g4", "mesh/escape.png", "png", CompoundHint::default()),
        ];
        let res = detect_bundles_in_dir(&gltf, &HashSet::new());
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].compound_kind, CompoundKind::Model3DBundle);
        assert_eq!(res[0].primary_asset_id, "g0");
        assert_eq!(res[0].members.len(), 4, "must bind gltf+bin+albedo+normal and reject ../escape.png");
        assert!(!res[0].members.iter().any(|m| m.source_asset_id == "g4"));

        // 2. OBJ -> MTL -> transitive texture resolution
        let obj_set = vec![
            mk(
                "o0",
                "props/chair.obj",
                "obj",
                CompoundHint {
                    referenced_rel_paths: vec!["chair.mtl".into()],
                    ..Default::default()
                },
            ),
            mk(
                "o1",
                "props/chair.mtl",
                "mtl",
                CompoundHint {
                    referenced_rel_paths: vec!["chair_wood.jpg".into()],
                    ..Default::default()
                },
            ),
            mk("o2", "props/chair_wood.jpg", "jpg", CompoundHint::default()),
        ];
        let ores = detect_bundles_in_dir(&obj_set, &HashSet::new());
        assert_eq!(ores.len(), 1);
        assert_eq!(ores[0].compound_kind, CompoundKind::Model3DBundle);
        assert_eq!(ores[0].primary_asset_id, "o0");
        assert_eq!(ores[0].members.len(), 3);
    }
}
