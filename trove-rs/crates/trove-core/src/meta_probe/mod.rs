//! Pure-Rust universal media probe (modularized across EXIF/TIFF, Image, ISOBMFF, Audio,
//! Font, AI, Design, 3D/Spatial, Creative Tools, Docs/Text/Archives, and Schema v3 dispatch).

pub(crate) mod ai;
pub(crate) mod audio;
pub(crate) mod c2pa;
pub(crate) mod creative_tools;
pub(crate) mod design;
pub(crate) mod doc_text;
pub(crate) mod exif_tiff;
pub(crate) mod font;
pub(crate) mod image;
pub(crate) mod io;
pub(crate) mod isobmff;
pub(crate) mod spatial_3d;
pub(crate) mod v3;

#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};
use trove_store::{AssetDomainMetaRow, CompoundHint};
use trove_types::taxonomy::{AssetDomain, AssetSubtype, CardGrammar};

use crate::record::{
    MEDIA_FLAG_ANIMATED, MEDIA_FLAG_HAS_AI, MEDIA_FLAG_HAS_GPS, MEDIA_FLAG_WIDE_GAMUT,
};

pub use ai::{
    parse_a1111_parameters, parse_ai_from_any_text, parse_comfyui_prompt_json,
    parse_midjourney_prompt, parse_novelai_comment,
};
pub use audio::{lookup_ucs_v82_cat_id, parse_ucs_from_filename, ucs_v82_category_label};
pub use c2pa::{
    c2pa_meta_to_json_value, extract_c2pa_verification_material,
    finalize_c2pa_trust_with_verifier, parse_c2pa_jumbf, verify_c2pa_in_bytes, C2paCryptoOutcome,
    C2paCryptoVerifier, C2paTrustStatus, C2paVerificationMaterial,
};
pub use image::parse_icc_profile_name;
pub use v3::{
    attach_nfo_from_source_path, attach_nfo_to_probe, probe_ai_bytes, probe_ai_file, probe_bytes,
    probe_bytes_v3, probe_bytes_v3_with_name, probe_exif_bytes, probe_exif_file, probe_file,
    probe_file_v3, probe_file_v3_with_name,
};

pub(crate) use design::{parse_exr_header_bytes, parse_radiance_hdr_dims};
pub(crate) use io::{inflate_zlib, merge_meta_json_fields};

/// Camera EXIF scalars extracted from JPEG / TIFF / WebP / PNG `eXIf` / HEIC ISOBMFF.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExifMeta {
    pub camera: Option<String>,
    pub lens: Option<String>,
    pub iso: Option<f64>,
    pub aperture: Option<f64>,
    pub focal_length: Option<f64>,
    pub shutter_sec: Option<f64>,
    pub taken_at_ms: Option<i64>,
    pub orientation: Option<u16>,
    pub color_space: Option<String>,
    pub gps_lat: Option<f64>,
    pub gps_lon: Option<f64>,
}

impl ExifMeta {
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
}

/// AI generation metadata extracted from PNG text chunks (`tEXt`/`iTXt`/`zTXt`) or JPEG EXIF comments.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AiMeta {
    pub generator: Option<String>,
    pub prompt: String,
    pub negative_prompt: String,
    pub model_name: Option<String>,
    pub model_hash: Option<String>,
    pub sampler: Option<String>,
    pub scheduler: Option<String>,
    pub seed: Option<String>,
    pub steps: Option<i64>,
    pub cfg_scale: Option<f64>,
    pub loras: Vec<String>,
    pub workflow_json: Option<String>,
    pub raw_params_text: Option<String>,
}

impl AiMeta {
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
            && self.workflow_json.is_none()
            && self.raw_params_text.is_none()
    }
}

/// Pure-Rust deep audio header & metadata probe v3.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioProbeMeta {
    pub codec: String,
    pub duration_sec: Option<f64>,
    pub sample_rate: Option<u32>,
    pub channels: Option<u16>,
    pub bitrate_kbps: Option<u32>,
    pub bpm: Option<f64>,
    /// Normalized Camelot Wheel musical key (`1A`–`12B`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    /// Integrated loudness in LUFS (from BWF `bext`, `iXML`, ReplayGain, or 144-window RMS estimate).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lufs: Option<f64>,
    /// Canonical UCS v8.2 CatID (e.g. `EXPLBoom`, `AMBCity`, `MUSCLoop`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ucs_cat_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bits_per_sample: Option<u16>,
    #[serde(default)]
    pub is_loop: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub waveform_peaks: Vec<u8>,
}

/// Variable font axis specification (`fvar` table).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FontAxisSpec {
    pub tag: String,
    pub min: f64,
    pub default: f64,
    pub max: f64,
}

/// Lightweight pure-Rust OpenType/TrueType/WOFF font header probe.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FontProbeMeta {
    pub family: Option<String>,
    pub subfamily: Option<String>,
    pub is_variable: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub axes: Vec<String>,
    pub has_cjk: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family_zh: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family_en: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weight_class: Option<u16>,
    #[serde(default)]
    pub is_italic: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub style_class: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license: Option<String>,
    #[serde(default)]
    pub commercial_ok: bool,
    /// CJK coverage bitmask from OpenType `cmap` Format 4/12: bit0=SC, bit1=TC, bit2=JP, bit3=KR.
    #[serde(default)]
    pub cjk_mask: u8,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub axes_detail: Vec<FontAxisSpec>,
    #[serde(default)]
    pub face_count: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<String>,
}

/// Location of an embedded JPEG/PNG preview inside a host asset file or ZIP container.
/// Serializes to `asset_domain_meta.embedded_preview_json` aligned with Swift `EmbeddedPreviewLoc`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum EmbeddedPreviewLoc {
    ByteRange {
        offset: u64,
        length: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mime: Option<String>,
    },
    ZipEntry {
        entry: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mime: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        uncompressed_size: Option<u64>,
    },
}

/// Schema v3 universal content probe output, strictly backward-compatible with `MediaMetaProbe`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaMetaProbeV3 {
    pub base: MediaMetaProbe,
    pub domain: AssetDomain,
    pub subtype: AssetSubtype,
    pub card_grammar: CardGrammar,
    pub traits: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_sec: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub domain_meta: Option<AssetDomainMetaRow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub embedded_preview: Option<EmbeddedPreviewLoc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extracted_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text_source_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub text_segments: Vec<trove_store::TextSegmentPayload>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub extracted_palettes: Vec<([u8; 3], f64)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compound_hint: Option<CompoundHint>,
}

/// Lightweight pure-Rust 3D asset header probe (GLB/STL/OBJ/USDZ).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Model3dProbeMeta {
    pub format: String,
    pub meshes: u32,
    pub triangles: u64,
    pub materials: u32,
    pub has_animations: bool,
    #[serde(default)]
    pub pbr_slots_mask: u16,
}

/// Probed video container & audio-track details (populated for MP4/MOV/MKV/WebM/AVI).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoStreamMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fps: Option<f64>,
    #[serde(default)]
    pub is_vfr: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bitrate_kbps: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bit_depth: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hdr_transfer: Option<String>,
    #[serde(default)]
    pub has_alpha: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_audio: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_codec: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_channels: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_sample_rate: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_bits_per_sample: Option<u16>,
    #[serde(default)]
    pub rotation_deg: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_timecode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reel_name: Option<String>,
}

/// Ingredient lineage record extracted from `c2pa.ingredient` / `v2` / `v3` assertions.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct C2paIngredient {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<String>,
    /// Canonical relationship: `"parentOf" | "componentOf" | "inputTo"`.
    pub relationship: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instance_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub document_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifest_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claim_generator: Option<String>,
}

/// Compact COSE_Sign1 + X.509 certificate summary preserved for upper-layer
/// macOS `Security.framework` / `CryptoKit` cryptographic signature & trust-anchor verification.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct C2paCoseSummary {
    pub alg_id: i64,
    pub alg_name: String,
    pub sig_len: usize,
    pub cert_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claim_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sig_structure_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub leaf_cert_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root_cert_sha256: Option<String>,
    pub root_is_self_signed: bool,
    pub chain_structurally_valid: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub leaf_not_before: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub leaf_not_after: Option<String>,
}

/// Structured C2PA Content Credentials metadata parsed from JUMBF + CBOR + COSE_Sign1.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct C2paProbeMeta {
    pub has_c2pa: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
    /// Canonical classification: `"camera" | "ai_generated" | "edited" | "unknown"`.
    pub digital_source_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claim_generator: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub actions: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signed_at: Option<String>,
    /// Strictly `true` ONLY when Hard Binding + real cryptographic COSE/X.509 signature +
    /// trusted C2PA root anchor have all been verified (`trust_status == "verified"`).
    pub verified_chain: bool,
    /// Honest 5-state trust indicator:
    /// `"verified" | "valid_untrusted_root" | "tampered" | "unverified" | "none"`.
    #[serde(default)]
    pub trust_status: String,
    /// Streaming Hard Binding result: `"matched" | "mismatch" | "missing" | "unchecked"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hard_binding_status: Option<String>,
    /// Extracted C2PA Ingredient provenance lineage (`c2pa.ingredient` / `v2` / `v3`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ingredients: Vec<C2paIngredient>,
    /// COSE_Sign1 + X.509 digest summary for upper-layer `Security`/`CryptoKit` verification.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cose_summary: Option<C2paCoseSummary>,
}

/// Combined EXIF + AI + v0.8.0/v0.9.0 universal media probe result for a single media file.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaMetaProbe {
    pub exif: Option<ExifMeta>,
    pub ai: Option<AiMeta>,
    pub media_flags: u32,
    pub frame_count: u32,
    pub color_profile: Option<String>,
    pub raw_preview_offset: Option<u64>,
    pub raw_preview_len: Option<u64>,
    pub has_c2pa: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub c2pa: Option<C2paProbeMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio: Option<AudioProbeMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font: Option<FontProbeMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model3d: Option<Model3dProbeMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_photo_content_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_color_space: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_codec: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_duration_sec: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_meta: Option<VideoStreamMeta>,
}

impl Default for MediaMetaProbe {
    fn default() -> Self {
        Self {
            exif: None,
            ai: None,
            media_flags: 0,
            frame_count: 1,
            color_profile: None,
            raw_preview_offset: None,
            raw_preview_len: None,
            has_c2pa: false,
            c2pa: None,
            audio: None,
            font: None,
            model3d: None,
            live_photo_content_id: None,
            log_color_space: None,
            video_codec: None,
            video_duration_sec: None,
            video_meta: None,
        }
    }
}

impl MediaMetaProbe {
    pub(crate) fn finalize(mut self) -> Self {
        if self.c2pa.as_ref().is_some_and(|c| c.has_c2pa) {
            self.has_c2pa = true;
        }
        if self.frame_count > 1 {
            self.media_flags |= MEDIA_FLAG_ANIMATED;
        } else {
            self.frame_count = 1;
        }
        if let Some(ref cp) = self.color_profile {
            if image::is_wide_gamut_profile(cp) {
                self.media_flags |= MEDIA_FLAG_WIDE_GAMUT;
            }
            if let Some(ref mut e) = self.exif {
                if e.color_space.is_none() || e.color_space.as_deref() == Some("Uncalibrated") {
                    e.color_space = Some(cp.clone());
                }
            }
        } else if let Some(cs) = self.exif.as_ref().and_then(|e| e.color_space.clone()) {
            if image::is_wide_gamut_profile(&cs) {
                self.media_flags |= MEDIA_FLAG_WIDE_GAMUT;
            }
            self.color_profile = Some(cs);
        }
        if self
            .exif
            .as_ref()
            .is_some_and(|e| e.gps_lat.is_some() && e.gps_lon.is_some())
        {
            self.media_flags |= MEDIA_FLAG_HAS_GPS;
        }
        if self.ai.is_some() {
            self.media_flags |= MEDIA_FLAG_HAS_AI;
        }
        self
    }
}
