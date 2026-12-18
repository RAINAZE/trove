//! Photographic Tone (Key × Contrast 16-bin Perceptual Luminance Histogram) &
//! Continuous-Anchor OKLCH Color / Split-Tone Engine.
//!
//! Design invariants:
//! - Zero `ItemRecord` bloat: stored as a compact parallel `Vec<ToneColorSig>` (36 bytes/item;
//!   ~18 MiB for 500k items) alongside `Library::color_keys`.
//! - Zero Schema v4 changes & zero library pollution: persisted out-of-library under
//!   `STATE_DIR/toneindex/<lib_hash>.tidx` via atomic temp-file write + rename.
//! - Instant Day-0 coverage: items without pixel-scanned `.tidx` entries receive an immediate
//!   palette-derived approximation, transparently upgraded to `TONE_FLAG_PIXEL_EXACT` via
//!   bounded background thumbnail scanning.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};

use serde_json::{json, Value};
use trove_types::{oklab_to_oklch, rgb_to_oklab};

use crate::record::palette_ratio_from_u16;

/// Magic header for out-of-library binary tone index (`STATE_DIR/toneindex/<hash>.tidx`).
const TIDX_MAGIC: &[u8; 4] = b"TTON";
const TIDX_VERSION: u32 = 1;
const TIDX_RECORD_BYTES: usize = 8 + 8 + 36; // item_uid(8) + mtime(8) + ToneColorSig(36)

/// Bitflags for `ToneColorSig::flags`.
pub const TONE_FLAG_VALID: u8 = 1 << 0;
pub const TONE_FLAG_PIXEL_EXACT: u8 = 1 << 1;
pub const TONE_FLAG_BLACK_LIFTED: u8 = 1 << 2;
pub const TONE_FLAG_BIMODAL_FULL: u8 = 1 << 3;
pub const TONE_FLAG_SPLIT_TEAL_ORANGE: u8 = 1 << 4;
pub const TONE_FLAG_SPLIT_DUOTONE: u8 = 1 << 5;
pub const TONE_FLAG_ACHROMATIC: u8 = 1 << 6;
pub const TONE_FLAG_MONOCHROME_HUE: u8 = 1 << 7;

/// Upper bound of OKLCH chroma mapped to `u8::MAX` (255 -> C = 0.37).
pub const MAX_OKLCH_CHROMA: f32 = 0.37;

/// Compact 36-byte continuous tone + OKLCH + split-toning signature for a visual asset.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub struct ToneColorSig {
    /// 16-bin normalized OKLab perceptual luminance histogram (bins sum to 255 when valid).
    pub hist16: [u8; 16],
    /// Luminance key / brightness center (`P50` in OKLab L, 0..=255 -> 0..100%).
    pub key_u8: u8,
    /// Effective dynamic contrast span (`P95 - P05` in OKLab L, 0..=255 -> 0..100%).
    pub contrast_u8: u8,
    /// Black floor (`P02` in OKLab L, 0..=255 -> 0..100%; lifted matte film >= 20).
    pub black_floor_u8: u8,
    /// Shadow clipping ratio (`L < 0.04`, 0..=255 -> 0..100%).
    pub shadow_clip_u8: u8,
    /// Highlight clipping ratio (`L > 0.96`, 0..=255 -> 0..100%).
    pub highlight_clip_u8: u8,
    /// Dominant chroma-weighted OKLCH hue in tenths of a degree (`0..=3599`; `u16::MAX` = achromatic).
    pub hue_u16: u16,
    /// RMS perceptual OKLCH chroma (`0..=255` -> `0.0..=0.37`, displayed as `0..100%`).
    pub chroma_u8: u8,
    /// Continuous color temperature bias (`-100..=100`; negative = cool, positive = warm).
    pub warmth_i8: i8,
    /// Mean OKLab `(a, b)` cast in shadows (`L < 0.35`), quantized by `* 400.0`.
    pub shadow_ab: [i8; 2],
    /// Mean OKLab `(a, b)` cast in midtones (`0.35 <= L <= 0.65`), quantized by `* 400.0`.
    pub mid_ab: [i8; 2],
    /// Mean OKLab `(a, b)` cast in highlights (`L > 0.65`), quantized by `* 400.0`.
    pub high_ab: [i8; 2],
    /// Chroma & center-salience weighted accent RGB (never drowned out by neutral backgrounds).
    pub accent_rgb: [u8; 3],
    /// Packed `TONE_FLAG_*` bits.
    pub flags: u8,
    /// Reserved alignment byte.
    pub _pad: u8,
}

impl Default for ToneColorSig {
    fn default() -> Self {
        Self {
            hist16: [0; 16],
            key_u8: 0,
            contrast_u8: 0,
            black_floor_u8: 0,
            shadow_clip_u8: 0,
            highlight_clip_u8: 0,
            hue_u16: u16::MAX,
            chroma_u8: 0,
            warmth_i8: 0,
            shadow_ab: [0, 0],
            mid_ab: [0, 0],
            high_ab: [0, 0],
            accent_rgb: [0, 0, 0],
            flags: 0,
            _pad: 0,
        }
    }
}

impl ToneColorSig {
    #[inline]
    pub fn is_valid(&self) -> bool {
        (self.flags & TONE_FLAG_VALID) != 0
    }

    #[inline]
    pub fn is_pixel_exact(&self) -> bool {
        (self.flags & TONE_FLAG_PIXEL_EXACT) != 0
    }

    #[inline]
    pub fn is_black_lifted(&self) -> bool {
        (self.flags & TONE_FLAG_BLACK_LIFTED) != 0
    }

    #[inline]
    pub fn is_bimodal(&self) -> bool {
        (self.flags & TONE_FLAG_BIMODAL_FULL) != 0
    }

    #[inline]
    pub fn is_achromatic(&self) -> bool {
        (self.flags & TONE_FLAG_ACHROMATIC) != 0 || self.hue_u16 == u16::MAX
    }

    /// Key luminance in `0.0..=100.0`.
    #[inline]
    pub fn key_pct(&self) -> f64 {
        (self.key_u8 as f64) * (100.0 / 255.0)
    }

    /// Contrast dynamic span in `0.0..=100.0`.
    #[inline]
    pub fn contrast_pct(&self) -> f64 {
        (self.contrast_u8 as f64) * (100.0 / 255.0)
    }

    /// Black floor (`P02`) in `0.0..=100.0`.
    #[inline]
    pub fn black_floor_pct(&self) -> f64 {
        (self.black_floor_u8 as f64) * (100.0 / 255.0)
    }

    /// OKLCH chroma in `0.0..=100.0` (normalized against `MAX_OKLCH_CHROMA = 0.37`).
    #[inline]
    pub fn chroma_pct(&self) -> f64 {
        (self.chroma_u8 as f64) * (100.0 / 255.0)
    }

    /// OKLCH hue in `0.0..360.0`, or `None` if achromatic/grayscale.
    #[inline]
    pub fn hue_deg(&self) -> Option<f64> {
        if self.is_achromatic() || self.hue_u16 > 3600 {
            None
        } else {
            Some((self.hue_u16 as f64) / 10.0)
        }
    }

    /// Continuous warmth / temperature in `-100.0..=100.0`.
    #[inline]
    pub fn warmth_score(&self) -> f64 {
        self.warmth_i8 as f64
    }

    /// Canonical 3×3 photographic tone grid index (`0..9`):
    /// Row 0 = High-Key (`0=high-short, 1=high-mid, 2=high-long`),
    /// Row 1 = Mid-Key  (`3=mid-short,  4=mid-mid,  5=mid-long`),
    /// Row 2 = Low-Key  (`6=low-short,  7=low-mid,  8=low-long`).
    #[inline]
    pub fn tone_grid_idx(&self) -> usize {
        let key = (self.key_u8 as f32) / 255.0;
        let span = (self.contrast_u8 as f32) / 255.0;
        let row = if key >= 0.65 {
            0
        } else if key > 0.35 {
            1
        } else {
            2
        };
        let col = if span < 0.38 {
            0
        } else if span <= 0.68 {
            1
        } else {
            2
        };
        row * 3 + col
    }

    /// Canonical photographic tone class string (`high-short` .. `low-long`).
    #[inline]
    pub fn tone_class_key(&self) -> &'static str {
        const LABELS: [&str; 9] = [
            "high-short",
            "high-mid",
            "high-long",
            "mid-short",
            "mid-mid",
            "mid-long",
            "low-short",
            "low-mid",
            "low-long",
        ];
        LABELS[self.tone_grid_idx()]
    }

    /// Canonical chroma tier (`achromatic` | `muted` | `natural` | `vivid`).
    #[inline]
    pub fn chroma_tier(&self) -> &'static str {
        let pct = self.chroma_pct();
        if self.is_achromatic() || pct < 7.0 {
            "achromatic"
        } else if pct < 24.0 {
            "muted"
        } else if pct < 48.0 {
            "natural"
        } else {
            "vivid"
        }
    }

    /// Canonical temperature tier (`cool` | `neutral` | `warm`).
    #[inline]
    pub fn temp_tier(&self) -> &'static str {
        if self.warmth_i8 <= -15 {
            "cool"
        } else if self.warmth_i8 >= 15 {
            "warm"
        } else {
            "neutral"
        }
    }

    /// Canonical split-toning classification (`teal-orange` | `cool-shadow` | `warm-highlight` | `duotone` | `none`).
    pub fn split_tone_class(&self) -> &'static str {
        if !self.is_valid() || self.is_achromatic() {
            return "none";
        }
        if (self.flags & TONE_FLAG_SPLIT_TEAL_ORANGE) != 0 {
            return "teal-orange";
        }
        let (sa, sb) = (self.shadow_ab[0] as f32 / 400.0, self.shadow_ab[1] as f32 / 400.0);
        let (ha, hb) = (self.high_ab[0] as f32 / 400.0, self.high_ab[1] as f32 / 400.0);
        let sc = (sa * sa + sb * sb).sqrt();
        let hc = (ha * ha + hb * hb).sqrt();
        let s_cool = sc >= 0.016 && (sb < -0.012 || (sa < -0.008 && sb < 0.006));
        let h_warm = hc >= 0.016 && (hb > 0.012 || (ha > 0.008 && hb > -0.004));
        if s_cool && h_warm {
            "teal-orange"
        } else if (self.flags & TONE_FLAG_SPLIT_DUOTONE) != 0 {
            "duotone"
        } else if s_cool {
            "cool-shadow"
        } else if h_warm {
            "warm-highlight"
        } else {
            "none"
        }
    }

    pub fn to_bytes(&self) -> [u8; 36] {
        let mut out = [0u8; 36];
        out[0..16].copy_from_slice(&self.hist16);
        out[16] = self.key_u8;
        out[17] = self.contrast_u8;
        out[18] = self.black_floor_u8;
        out[19] = self.shadow_clip_u8;
        out[20] = self.highlight_clip_u8;
        out[21..23].copy_from_slice(&self.hue_u16.to_le_bytes());
        out[23] = self.chroma_u8;
        out[24] = self.warmth_i8 as u8;
        out[25] = self.shadow_ab[0] as u8;
        out[26] = self.shadow_ab[1] as u8;
        out[27] = self.mid_ab[0] as u8;
        out[28] = self.mid_ab[1] as u8;
        out[29] = self.high_ab[0] as u8;
        out[30] = self.high_ab[1] as u8;
        out[31..34].copy_from_slice(&self.accent_rgb);
        out[34] = self.flags;
        out[35] = self._pad;
        out
    }

    pub fn from_bytes(b: &[u8; 36]) -> Self {
        Self {
            hist16: b[0..16].try_into().unwrap_or([0; 16]),
            key_u8: b[16],
            contrast_u8: b[17],
            black_floor_u8: b[18],
            shadow_clip_u8: b[19],
            highlight_clip_u8: b[20],
            hue_u16: u16::from_le_bytes([b[21], b[22]]),
            chroma_u8: b[23],
            warmth_i8: b[24] as i8,
            shadow_ab: [b[25] as i8, b[26] as i8],
            mid_ab: [b[27] as i8, b[28] as i8],
            high_ab: [b[29] as i8, b[30] as i8],
            accent_rgb: [b[31], b[32], b[33]],
            flags: b[34],
            _pad: b[35],
        }
    }

    /// Serialize full photographic diagnosis to JSON for Inspector / Lightbox Scope UI.
    pub fn to_inspect_json(&self) -> Value {
        let hist: Vec<u8> = self.hist16.to_vec();
        let ab_to_rgb = |l: f32, ab: [i8; 2]| -> [u8; 3] {
            crate::color_ot::oklab_to_rgb([l, ab[0] as f32 / 400.0, ab[1] as f32 / 400.0])
        };
        let shadow_rgb = ab_to_rgb(0.28, self.shadow_ab);
        let mid_rgb = ab_to_rgb(0.55, self.mid_ab);
        let high_rgb = ab_to_rgb(0.82, self.high_ab);
        json!({
            "valid": self.is_valid(),
            "pixelExact": self.is_pixel_exact(),
            "toneClass": self.tone_class_key(),
            "toneGridIdx": self.tone_grid_idx(),
            "key": (self.key_pct() * 10.0).round() / 10.0,
            "contrast": (self.contrast_pct() * 10.0).round() / 10.0,
            "blackFloor": (self.black_floor_pct() * 10.0).round() / 10.0,
            "shadowClip": ((self.shadow_clip_u8 as f64 * 100.0 / 255.0) * 10.0).round() / 10.0,
            "highlightClip": ((self.highlight_clip_u8 as f64 * 100.0 / 255.0) * 10.0).round() / 10.0,
            "blackLifted": self.is_black_lifted(),
            "bimodal": self.is_bimodal(),
            "achromatic": self.is_achromatic(),
            "hue": self.hue_deg(),
            "chroma": (self.chroma_pct() * 10.0).round() / 10.0,
            "chromaTier": self.chroma_tier(),
            "warmth": self.warmth_i8,
            "tempTier": self.temp_tier(),
            "splitTone": self.split_tone_class(),
            "shadowRgb": shadow_rgb,
            "midRgb": mid_rgb,
            "highlightRgb": high_rgb,
            "accentRgb": self.accent_rgb,
            "hist16": hist,
        })
    }
}

#[inline]
fn quantize_ab(v: f32) -> i8 {
    (v * 400.0).round().clamp(-127.0, 127.0) as i8
}

#[inline]
fn circular_hue_diff_deg(a: f32, b: f32) -> f32 {
    let d = (a - b).abs() % 360.0;
    if d > 180.0 {
        360.0 - d
    } else {
        d
    }
}

/// Exact normalized 1-Wasserstein (Earth Mover's) distance between two 16-bin luminance histograms.
/// Returns a value in `[0.0, 1.0]` (`0.0` = identical tonal curve). Runs in ~16 integer ops.
#[inline]
pub fn tone_emd_1d(a: &[u8; 16], b: &[u8; 16]) -> f32 {
    let mut cdf_a: i32 = 0;
    let mut cdf_b: i32 = 0;
    let mut acc: i32 = 0;
    for i in 0..16 {
        cdf_a += a[i] as i32;
        cdf_b += b[i] as i32;
        acc += (cdf_a - cdf_b).abs();
    }
    (acc as f32) / (255.0 * 15.0)
}

/// Normalize a 16-bin u64 histogram into `[u8; 16]` summing to 255 (exact largest-remainder rounding).
fn normalize_hist16(raw: &[u64; 16], total: u64) -> [u8; 16] {
    if total == 0 {
        return [0; 16];
    }
    let mut out = [0u8; 16];
    let mut rem = [(0.0f64, 0usize); 16];
    let mut sum: u32 = 0;
    for i in 0..16 {
        let exact = (raw[i] as f64) * 255.0 / (total as f64);
        let fl = exact.floor().clamp(0.0, 255.0) as u8;
        out[i] = fl;
        sum += fl as u32;
        rem[i] = (exact - fl as f64, i);
    }
    if sum < 255 {
        rem.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        let mut need = (255 - sum) as usize;
        for &(_, idx) in &rem {
            if need == 0 {
                break;
            }
            if out[idx] < 255 {
                out[idx] += 1;
                need -= 1;
            }
        }
    }
    out
}

/// Percentile in `[0.0, 1.0]` from a 256-bin histogram over `L ∈ [0, 1]`.
fn percentile_from_hist256(hist: &[u64; 256], total: u64, q: f64) -> f32 {
    if total == 0 {
        return 0.5;
    }
    let target = ((total as f64) * q).clamp(0.0, total as f64) as u64;
    let mut acc = 0u64;
    for (i, &cnt) in hist.iter().enumerate() {
        acc += cnt;
        if acc >= target {
            return (i as f32 + 0.5) / 256.0;
        }
    }
    1.0
}

/// Extract pixel-exact `ToneColorSig` from RGBA8888 pixels in a single O(N) pass.
pub fn extract_tone_sig_from_rgba(
    rgba: &[u8],
    width: usize,
    height: usize,
    premultiplied: bool,
) -> ToneColorSig {
    let px_count = width.saturating_mul(height);
    if px_count == 0 || rgba.len() < px_count.saturating_mul(4) {
        return ToneColorSig::default();
    }

    let mut hist256 = [0u64; 256];
    let mut hist16_raw = [0u64; 16];
    let mut opaque_total = 0u64;
    let mut shadow_clip = 0u64;
    let mut highlight_clip = 0u64;

    // Shadow / Midtone / Highlight OKLab (a, b) accumulators
    let mut s_a = 0.0f64;
    let mut s_b = 0.0f64;
    let mut s_n = 0u64;
    let mut m_a = 0.0f64;
    let mut m_b = 0.0f64;
    let mut m_n = 0u64;
    let mut h_a = 0.0f64;
    let mut h_b = 0.0f64;
    let mut h_n = 0u64;

    // Chroma, warmth, and circular hue statistics
    let mut sum_c_sq = 0.0f64;
    let mut sum_warmth = 0.0f64;
    let mut hue_cos = 0.0f64;
    let mut hue_sin = 0.0f64;
    let mut hue_w_sum = 0.0f64;

    // 12-hue × 4-lightness accent buckets (chroma × center-salience weighted)
    #[derive(Clone, Copy, Default)]
    struct AccentBin {
        sum_r: f64,
        sum_g: f64,
        sum_b: f64,
        sum_c: f64,
        weight: f64,
        count: u64,
    }
    let mut accent_bins = [AccentBin::default(); 48];

    let wf = width.max(1) as f32;
    let hf = height.max(1) as f32;
    let inv_w = 1.0 / wf;
    let inv_h = 1.0 / hf;

    for y in 0..height {
        let dy = ((y as f32 + 0.5) * inv_h - 0.5) * 2.0;
        let row_off = y * width * 4;
        for x in 0..width {
            let p = row_off + x * 4;
            let a = rgba[p + 3];
            if a < 128 {
                continue;
            }
            let (r, g, b) = if premultiplied && a < 255 {
                let af = a as u32;
                let unpm = |v: u8| -> u8 { ((v as u32 * 255 + af / 2) / af).min(255) as u8 };
                (unpm(rgba[p]), unpm(rgba[p + 1]), unpm(rgba[p + 2]))
            } else {
                (rgba[p], rgba[p + 1], rgba[p + 2])
            };

            let lab = rgb_to_oklab([r, g, b]);
            let l = lab[0].clamp(0.0, 1.0);
            let oa = lab[1];
            let ob = lab[2];
            let c = (oa * oa + ob * ob).sqrt();

            let b256 = ((l * 255.0).round() as usize).min(255);
            hist256[b256] += 1;
            hist16_raw[b256 >> 4] += 1;
            opaque_total += 1;

            if l < 0.04 {
                shadow_clip += 1;
            } else if l > 0.96 {
                highlight_clip += 1;
            }

            if l < 0.35 {
                s_a += oa as f64;
                s_b += ob as f64;
                s_n += 1;
            } else if l <= 0.65 {
                m_a += oa as f64;
                m_b += ob as f64;
                m_n += 1;
            } else {
                h_a += oa as f64;
                h_b += ob as f64;
                h_n += 1;
            }

            sum_c_sq += (c as f64) * (c as f64);
            // Warmth projection: +b (yellow) dominant + slight +a (red/amber)
            sum_warmth += (ob as f64) * 0.85 + (oa as f64) * 0.35;

            if c >= 0.020 {
                let [_, _, hue_deg] = oklab_to_oklch(lab);
                let rad = (hue_deg as f64).to_radians();
                // Weight hue by chroma^1.5 so neutral walls do not dilute chromatic hues
                let hw = (c as f64).powf(1.5);
                hue_cos += rad.cos() * hw;
                hue_sin += rad.sin() * hw;
                hue_w_sum += hw;

                // Accent bin with mild center salience bias
                let dx = ((x as f32 + 0.5) * inv_w - 0.5) * 2.0;
                let r2 = dx * dx + dy * dy;
                let salience = (1.0 + 0.35 * (-1.6 * r2).exp()) as f64;
                let h_slot = ((hue_deg / 30.0).floor() as usize).min(11);
                let l_slot = ((l * 4.0).floor() as usize).min(3);
                let slot = &mut accent_bins[h_slot * 4 + l_slot];
                slot.sum_r += r as f64;
                slot.sum_g += g as f64;
                slot.sum_b += b as f64;
                slot.sum_c += c as f64;
                slot.weight += salience * (c as f64);
                slot.count += 1;
            }
        }
    }

    if opaque_total == 0 {
        return ToneColorSig::default();
    }

    let p02 = percentile_from_hist256(&hist256, opaque_total, 0.02);
    let p05 = percentile_from_hist256(&hist256, opaque_total, 0.05);
    let p50 = percentile_from_hist256(&hist256, opaque_total, 0.50);
    let p95 = percentile_from_hist256(&hist256, opaque_total, 0.95);
    let contrast = (p95 - p05).clamp(0.0, 1.0);

    let hist16 = normalize_hist16(&hist16_raw, opaque_total);
    let key_u8 = (p50 * 255.0).round().clamp(0.0, 255.0) as u8;
    let contrast_u8 = (contrast * 255.0).round().clamp(0.0, 255.0) as u8;
    let black_floor_u8 = (p02 * 255.0).round().clamp(0.0, 255.0) as u8;
    let shadow_clip_u8 = ((shadow_clip as f64 * 255.0) / opaque_total as f64)
        .round()
        .clamp(0.0, 255.0) as u8;
    let highlight_clip_u8 = ((highlight_clip as f64 * 255.0) / opaque_total as f64)
        .round()
        .clamp(0.0, 255.0) as u8;

    let rms_c = (sum_c_sq / opaque_total as f64).sqrt() as f32;
    let chroma_u8 = ((rms_c / MAX_OKLCH_CHROMA) * 255.0)
        .round()
        .clamp(0.0, 255.0) as u8;

    let mean_warmth = (sum_warmth / opaque_total as f64) as f32;
    let warmth_i8 = (mean_warmth * 900.0).round().clamp(-100.0, 100.0) as i8;

    let mut flags = TONE_FLAG_VALID | TONE_FLAG_PIXEL_EXACT;

    // Achromatic & dominant OKLCH hue
    let (hue_u16, is_achrom) = if rms_c < 0.024 || hue_w_sum < 1e-6 {
        flags |= TONE_FLAG_ACHROMATIC;
        (u16::MAX, true)
    } else {
        let mut deg = hue_sin.atan2(hue_cos).to_degrees();
        if deg < 0.0 {
            deg += 360.0;
        }
        let r_len = (hue_cos * hue_cos + hue_sin * hue_sin).sqrt() / hue_w_sum;
        if r_len >= 0.78 {
            flags |= TONE_FLAG_MONOCHROME_HUE;
        }
        (((deg * 10.0).round() as u16) % 3600, false)
    };

    // Lifted matte film blacks: P02 >= 0.08, minimal hard shadow clip (< 2%), not extreme pure white
    if p02 >= 0.08 && p02 <= 0.36 && shadow_clip_u8 <= 5 && contrast <= 0.84 {
        flags |= TONE_FLAG_BLACK_LIFTED;
    }

    // Full-range bimodal / silhouette: heavy shadow + heavy highlight, hollowed midtones
    let shadow_mass = (hist16[0] as u32 + hist16[1] as u32 + hist16[2] as u32) as f32 / 255.0;
    let high_mass = (hist16[13] as u32 + hist16[14] as u32 + hist16[15] as u32) as f32 / 255.0;
    let mid_mass = (hist16[5] as u32
        + hist16[6] as u32
        + hist16[7] as u32
        + hist16[8] as u32
        + hist16[9] as u32
        + hist16[10] as u32) as f32
        / 255.0;
    if shadow_mass >= 0.22 && high_mass >= 0.22 && mid_mass <= 0.24 {
        flags |= TONE_FLAG_BIMODAL_FULL;
    }

    // Three-zone split-tone casts
    let (sa, sb) = if s_n >= 4 {
        ((s_a / s_n as f64) as f32, (s_b / s_n as f64) as f32)
    } else {
        (0.0, 0.0)
    };
    let (ma, mb) = if m_n >= 4 {
        ((m_a / m_n as f64) as f32, (m_b / m_n as f64) as f32)
    } else {
        (0.0, 0.0)
    };
    let (ha, hb) = if h_n >= 4 {
        ((h_a / h_n as f64) as f32, (h_b / h_n as f64) as f32)
    } else {
        (0.0, 0.0)
    };

    if !is_achrom {
        let sc = (sa * sa + sb * sb).sqrt();
        let hc = (ha * ha + hb * hb).sqrt();
        if sc >= 0.015 && hc >= 0.015 {
            let [_, _, sh] = oklab_to_oklch([0.25, sa, sb]);
            let [_, _, hh] = oklab_to_oklch([0.80, ha, hb]);
            let s_teal = (165.0..=275.0).contains(&sh) || sb < -0.012;
            let h_orange = (20.0..=115.0).contains(&hh) || hb > 0.012;
            if s_teal && h_orange {
                flags |= TONE_FLAG_SPLIT_TEAL_ORANGE;
            } else if circular_hue_diff_deg(sh, hh) >= 55.0 && sc >= 0.020 && hc >= 0.020 {
                flags |= TONE_FLAG_SPLIT_DUOTONE;
            }
        }
    }

    // Accent RGB selection: ignore tiny noise (< 0.4% of pixels), pick highest salience * chroma * sqrt(count)
    let min_accent_px = (opaque_total / 250).max(2);
    let mut best_accent_score = -1.0f64;
    let mut accent_rgb = [
        (p50 * 255.0).round().clamp(0.0, 255.0) as u8,
        (p50 * 255.0).round().clamp(0.0, 255.0) as u8,
        (p50 * 255.0).round().clamp(0.0, 255.0) as u8,
    ];
    for bin in &accent_bins {
        if bin.count < min_accent_px {
            continue;
        }
        let mean_c = bin.sum_c / (bin.count as f64);
        let score = (bin.count as f64).sqrt() * mean_c.powf(1.35) * (bin.weight / bin.count as f64);
        if score > best_accent_score {
            best_accent_score = score;
            let n = bin.count as f64;
            accent_rgb = [
                (bin.sum_r / n).round().clamp(0.0, 255.0) as u8,
                (bin.sum_g / n).round().clamp(0.0, 255.0) as u8,
                (bin.sum_b / n).round().clamp(0.0, 255.0) as u8,
            ];
        }
    }

    ToneColorSig {
        hist16,
        key_u8,
        contrast_u8,
        black_floor_u8,
        shadow_clip_u8,
        highlight_clip_u8,
        hue_u16,
        chroma_u8,
        warmth_i8,
        shadow_ab: [quantize_ab(sa), quantize_ab(sb)],
        mid_ab: [quantize_ab(ma), quantize_ab(mb)],
        high_ab: [quantize_ab(ha), quantize_ab(hb)],
        accent_rgb,
        flags,
        _pad: 0,
    }
}

/// Fast zero-I/O approximation from existing `ItemRecord.palettes` / `first_palette_color`.
/// Used immediately on Day 0 before background thumbnail backfill upgrades items to `PIXEL_EXACT`.
pub fn approx_tone_sig_from_palettes(
    palettes: &[([u8; 3], u16)],
    first_fallback: Option<[u8; 3]>,
) -> ToneColorSig {
    let mut entries: Vec<([u8; 3], f64)> = Vec::with_capacity(palettes.len().max(1));
    for &(rgb, ratio_u16) in palettes.iter().take(8) {
        let w = palette_ratio_from_u16(ratio_u16).max(0.5);
        entries.push((rgb, w));
    }
    if entries.is_empty() {
        if let Some(rgb) = first_fallback {
            entries.push((rgb, 100.0));
        } else {
            return ToneColorSig::default();
        }
    }

    let mut total_w = 0.0f64;
    let mut l_list: Vec<(f32, f64)> = Vec::with_capacity(entries.len());
    let mut hist16_f = [0.0f64; 16];
    let mut sum_c_sq = 0.0f64;
    let mut sum_warmth = 0.0f64;
    let mut hue_cos = 0.0f64;
    let mut hue_sin = 0.0f64;
    let mut hue_w = 0.0f64;
    let mut s_a = 0.0f64;
    let mut s_b = 0.0f64;
    let mut s_w = 0.0f64;
    let mut m_a = 0.0f64;
    let mut m_b = 0.0f64;
    let mut m_w = 0.0f64;
    let mut h_a = 0.0f64;
    let mut h_b = 0.0f64;
    let mut h_w = 0.0f64;
    let mut best_accent = entries[0].0;
    let mut best_accent_score = -1.0f64;

    for &(rgb, w) in &entries {
        let lab = rgb_to_oklab(rgb);
        let l = lab[0].clamp(0.0, 1.0);
        let c = (lab[1] * lab[1] + lab[2] * lab[2]).sqrt();
        total_w += w;
        l_list.push((l, w));

        // Soft Gaussian-like spread across 3 adjacent bins so coarse palettes form smooth curves
        let bin_f = l * 15.0;
        let center = (bin_f.round() as isize).clamp(0, 15) as usize;
        hist16_f[center] += w * 0.60;
        if center > 0 {
            hist16_f[center - 1] += w * 0.20;
        } else {
            hist16_f[center] += w * 0.20;
        }
        if center < 15 {
            hist16_f[center + 1] += w * 0.20;
        } else {
            hist16_f[center] += w * 0.20;
        }

        sum_c_sq += (c as f64) * (c as f64) * w;
        sum_warmth += ((lab[2] as f64) * 0.85 + (lab[1] as f64) * 0.35) * w;

        if c >= 0.020 {
            let [_, _, hue_deg] = oklab_to_oklch(lab);
            let rad = (hue_deg as f64).to_radians();
            let hw = (c as f64).powf(1.5) * w;
            hue_cos += rad.cos() * hw;
            hue_sin += rad.sin() * hw;
            hue_w += hw;
        }
        let acc_score = (c as f64).powf(1.3) * w.sqrt();
        if acc_score > best_accent_score {
            best_accent_score = acc_score;
            best_accent = rgb;
        }

        if l < 0.35 {
            s_a += lab[1] as f64 * w;
            s_b += lab[2] as f64 * w;
            s_w += w;
        } else if l <= 0.65 {
            m_a += lab[1] as f64 * w;
            m_b += lab[2] as f64 * w;
            m_w += w;
        } else {
            h_a += lab[1] as f64 * w;
            h_b += lab[2] as f64 * w;
            h_w += w;
        }
    }

    if total_w <= 0.0 {
        return ToneColorSig::default();
    }

    l_list.sort_by(|a, b| a.0.total_cmp(&b.0));
    let quantile = |q: f64| -> f32 {
        let target = total_w * q;
        let mut acc = 0.0;
        for &(l, w) in &l_list {
            acc += w;
            if acc >= target {
                return l;
            }
        }
        l_list.last().map(|x| x.0).unwrap_or(0.5)
    };
    let p02 = quantile(0.02);
    let p05 = quantile(0.05);
    let p50 = quantile(0.50);
    let p95 = quantile(0.95);
    let contrast = (p95 - p05).clamp(0.0, 1.0);

    let mut hist16_u64 = [0u64; 16];
    let mut sum_u64 = 0u64;
    for i in 0..16 {
        let v = (hist16_f[i] * 100.0).round() as u64;
        hist16_u64[i] = v;
        sum_u64 += v;
    }
    let hist16 = normalize_hist16(&hist16_u64, sum_u64);

    let rms_c = (sum_c_sq / total_w).sqrt() as f32;
    let chroma_u8 = ((rms_c / MAX_OKLCH_CHROMA) * 255.0)
        .round()
        .clamp(0.0, 255.0) as u8;
    let warmth_i8 = ((sum_warmth / total_w) as f32 * 900.0)
        .round()
        .clamp(-100.0, 100.0) as i8;

    let mut flags = TONE_FLAG_VALID;
    let hue_u16 = if rms_c < 0.024 || hue_w < 1e-6 {
        flags |= TONE_FLAG_ACHROMATIC;
        u16::MAX
    } else {
        let mut deg = hue_sin.atan2(hue_cos).to_degrees();
        if deg < 0.0 {
            deg += 360.0;
        }
        ((deg * 10.0).round() as u16) % 3600
    };

    let (sa, sb) = if s_w > 0.0 {
        ((s_a / s_w) as f32, (s_b / s_w) as f32)
    } else {
        (0.0, 0.0)
    };
    let (ma, mb) = if m_w > 0.0 {
        ((m_a / m_w) as f32, (m_b / m_w) as f32)
    } else {
        (0.0, 0.0)
    };
    let (ha, hb) = if h_w > 0.0 {
        ((h_a / h_w) as f32, (h_b / h_w) as f32)
    } else {
        (0.0, 0.0)
    };

    if (flags & TONE_FLAG_ACHROMATIC) == 0 {
        let sc = (sa * sa + sb * sb).sqrt();
        let hc = (ha * ha + hb * hb).sqrt();
        if sc >= 0.015 && hc >= 0.015 {
            let [_, _, sh] = oklab_to_oklch([0.25, sa, sb]);
            let [_, _, hh] = oklab_to_oklch([0.80, ha, hb]);
            let s_teal = (165.0..=275.0).contains(&sh) || sb < -0.012;
            let h_orange = (20.0..=115.0).contains(&hh) || hb > 0.012;
            if s_teal && h_orange {
                flags |= TONE_FLAG_SPLIT_TEAL_ORANGE;
            } else if circular_hue_diff_deg(sh, hh) >= 55.0 && sc >= 0.020 && hc >= 0.020 {
                flags |= TONE_FLAG_SPLIT_DUOTONE;
            }
        }
    }

    ToneColorSig {
        hist16,
        key_u8: (p50 * 255.0).round().clamp(0.0, 255.0) as u8,
        contrast_u8: (contrast * 255.0).round().clamp(0.0, 255.0) as u8,
        black_floor_u8: (p02 * 255.0).round().clamp(0.0, 255.0) as u8,
        shadow_clip_u8: 0,
        highlight_clip_u8: 0,
        hue_u16,
        chroma_u8,
        warmth_i8,
        shadow_ab: [quantize_ab(sa), quantize_ab(sb)],
        mid_ab: [quantize_ab(ma), quantize_ab(mb)],
        high_ab: [quantize_ab(ha), quantize_ab(hb)],
        accent_rgb: best_accent,
        flags,
        _pad: 0,
    }
}

/// Extract pixel-exact `ToneColorSig` directly from an image or thumbnail file on disk.
pub fn extract_image_tone_sig(path: &Path, ext: &str) -> Option<ToneColorSig> {
    let ext_low = ext.trim().trim_start_matches('.').to_ascii_lowercase();
    #[cfg(target_os = "macos")]
    {
        if let Some((rgba, w, h)) = crate::imageio::macos::decode_rgba_thumb(path, 128) {
            let sig = extract_tone_sig_from_rgba(&rgba, w, h, true);
            if sig.is_valid() {
                return Some(sig);
            }
        }
    }
    if ext_low == "bmp" {
        if let Some((rgba, w, h)) =
            crate::imageio::decode_bmp_rgba(path, 16_384, usize::MAX, Some(128))
        {
            let sig = extract_tone_sig_from_rgba(&rgba, w, h, false);
            if sig.is_valid() {
                return Some(sig);
            }
        }
    }
    None
}

// ============================================================================
// Out-of-library binary cache (`STATE_DIR/toneindex/<hash>.tidx`)
// ============================================================================

/// Compute deterministic path `state_dir/toneindex/<key>.tidx`.
pub fn tone_index_file(state_dir: &Path, library_id_or_path: &str) -> PathBuf {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in library_id_or_path.as_bytes() {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    state_dir
        .join("toneindex")
        .join(format!("{h:016x}.tidx"))
}

/// Load persisted pixel-exact tone signatures keyed by `item_uid -> (mtime, ToneColorSig)`.
pub fn load_tone_index_map(path: &Path) -> HashMap<u64, (i64, ToneColorSig)> {
    let Ok(f) = File::open(path) else {
        return HashMap::new();
    };
    let mut r = BufReader::new(f);
    let mut hdr = [0u8; 12];
    if r.read_exact(&mut hdr).is_err() {
        return HashMap::new();
    }
    if &hdr[0..4] != TIDX_MAGIC {
        return HashMap::new();
    }
    let ver = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
    if ver != TIDX_VERSION {
        return HashMap::new();
    }
    let count = u32::from_le_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]) as usize;
    if count > 5_000_000 {
        return HashMap::new();
    }
    let mut map = HashMap::with_capacity(count.min(65536));
    let mut buf = [0u8; TIDX_RECORD_BYTES];
    for _ in 0..count {
        if r.read_exact(&mut buf).is_err() {
            break;
        }
        let uid = u64::from_le_bytes(buf[0..8].try_into().unwrap());
        let mtime = i64::from_le_bytes(buf[8..16].try_into().unwrap());
        let sig_bytes: [u8; 36] = buf[16..52].try_into().unwrap();
        let sig = ToneColorSig::from_bytes(&sig_bytes);
        if sig.is_valid() {
            map.insert(uid, (mtime, sig));
        }
    }
    map
}

/// Atomically persist pixel-exact tone signatures to `STATE_DIR/toneindex/<hash>.tidx`.
pub fn save_tone_index_atomic<'a, I>(path: &Path, entries: I) -> bool
where
    I: IntoIterator<Item = (u64, i64, ToneColorSig)>,
{
    let items: Vec<(u64, i64, ToneColorSig)> = entries
        .into_iter()
        .filter(|(_, _, s)| s.is_valid() && s.is_pixel_exact())
        .collect();
    if let Some(parent) = path.parent() {
        if fs::create_dir_all(parent).is_err() {
            return false;
        }
    }
    let tmp = path.with_extension(format!("tidx.tmp-{}", std::process::id()));
    let write_ok = (|| -> std::io::Result<()> {
        let f = File::create(&tmp)?;
        let mut w = BufWriter::new(f);
        w.write_all(TIDX_MAGIC)?;
        w.write_all(&TIDX_VERSION.to_le_bytes())?;
        w.write_all(&(items.len().min(u32::MAX as usize) as u32).to_le_bytes())?;
        for (uid, mtime, sig) in &items {
            w.write_all(&uid.to_le_bytes())?;
            w.write_all(&mtime.to_le_bytes())?;
            w.write_all(&sig.to_bytes())?;
        }
        w.flush()?;
        Ok(())
    })()
    .is_ok();

    if !write_ok {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    fs::rename(&tmp, path).is_ok()
}

// ============================================================================
// Scoped Density Heatmap (12x12 Tone Matrix + 12x4 OKLCH Vectorscope)
// ============================================================================

/// Live density cloud payload returned to the Swift Tone × Vectorscope filter UI.
pub struct ToneOpticsDensity {
    /// Exact counts for the 3×3 photographic tone grid (`0=high-short .. 8=low-long`).
    pub tone_grid9: [u32; 9],
    /// 12×12 continuous density cloud: `row = 0..12` (High-Key top -> Low-Key bottom),
    /// `col = 0..12` (Short left -> Long right).
    pub tone_heatmap_12x12: [u32; 144],
    /// 12×4 polar OKLCH vectorscope cloud: `sector = 0..12` (30° hue bands),
    /// `ring = 0..4` (`0=achromatic, 1=muted, 2=natural, 3=vivid`).
    pub vectorscope_12x4: [u32; 48],
    pub achromatic_count: u32,
    pub muted_count: u32,
    pub natural_count: u32,
    pub vivid_count: u32,
    pub cool_count: u32,
    pub neutral_count: u32,
    pub warm_count: u32,
    pub bimodal_count: u32,
    pub black_lifted_count: u32,
    pub teal_orange_count: u32,
    pub cool_shadow_count: u32,
    pub warm_highlight_count: u32,
    pub duotone_count: u32,
    pub valid_count: u32,
    pub pixel_exact_count: u32,
    pub total_count: u32,
}

impl ToneOpticsDensity {
    pub fn compute(sigs: &[ToneColorSig], indices: &[usize]) -> Self {
        let mut d = Self {
            tone_grid9: [0; 9],
            tone_heatmap_12x12: [0; 144],
            vectorscope_12x4: [0; 48],
            achromatic_count: 0,
            muted_count: 0,
            natural_count: 0,
            vivid_count: 0,
            cool_count: 0,
            neutral_count: 0,
            warm_count: 0,
            bimodal_count: 0,
            black_lifted_count: 0,
            teal_orange_count: 0,
            cool_shadow_count: 0,
            warm_highlight_count: 0,
            duotone_count: 0,
            valid_count: 0,
            pixel_exact_count: 0,
            total_count: indices.len() as u32,
        };

        for &idx in indices {
            let Some(sig) = sigs.get(idx) else {
                continue;
            };
            if !sig.is_valid() {
                continue;
            }
            d.valid_count += 1;
            if sig.is_pixel_exact() {
                d.pixel_exact_count += 1;
            }

            d.tone_grid9[sig.tone_grid_idx()] += 1;

            // 12x12 heatmap: row 0 = bright High-Key (1.0), row 11 = dark Low-Key (0.0)
            let key_norm = sig.key_u8 as f32 / 255.0;
            let con_norm = sig.contrast_u8 as f32 / 255.0;
            let row = (((1.0 - key_norm) * 12.0).floor() as usize).min(11);
            let col = ((con_norm * 12.0).floor() as usize).min(11);
            d.tone_heatmap_12x12[row * 12 + col] += 1;

            // Chroma tier + Vectorscope 12x4 polar grid
            let c_pct = sig.chroma_pct();
            let ring = if sig.is_achromatic() || c_pct < 7.0 {
                d.achromatic_count += 1;
                0
            } else if c_pct < 24.0 {
                d.muted_count += 1;
                1
            } else if c_pct < 48.0 {
                d.natural_count += 1;
                2
            } else {
                d.vivid_count += 1;
                3
            };
            if ring == 0 {
                // Distribute achromatic core gently in ring 0 sector 0 (UI renders unified core)
                d.vectorscope_12x4[0] += 1;
            } else if let Some(h) = sig.hue_deg() {
                let sector = ((h / 30.0).floor() as usize).min(11);
                d.vectorscope_12x4[sector * 4 + ring] += 1;
            }

            match sig.temp_tier() {
                "cool" => d.cool_count += 1,
                "warm" => d.warm_count += 1,
                _ => d.neutral_count += 1,
            }

            if sig.is_bimodal() {
                d.bimodal_count += 1;
            }
            if sig.is_black_lifted() {
                d.black_lifted_count += 1;
            }
            match sig.split_tone_class() {
                "teal-orange" => d.teal_orange_count += 1,
                "cool-shadow" => d.cool_shadow_count += 1,
                "warm-highlight" => d.warm_highlight_count += 1,
                "duotone" => d.duotone_count += 1,
                _ => {}
            }
        }
        d
    }

    pub fn to_json(&self) -> Value {
        json!({
            "toneGrid9": self.tone_grid9.to_vec(),
            "toneHeatmap12x12": self.tone_heatmap_12x12.to_vec(),
            "vectorscope12x4": self.vectorscope_12x4.to_vec(),
            "achromaticCount": self.achromatic_count,
            "mutedCount": self.muted_count,
            "naturalCount": self.natural_count,
            "vividCount": self.vivid_count,
            "coolCount": self.cool_count,
            "neutralCount": self.neutral_count,
            "warmCount": self.warm_count,
            "bimodalCount": self.bimodal_count,
            "blackLiftedCount": self.black_lifted_count,
            "tealOrangeCount": self.teal_orange_count,
            "coolShadowCount": self.cool_shadow_count,
            "warmHighlightCount": self.warm_highlight_count,
            "duotoneCount": self.duotone_count,
            "validCount": self.valid_count,
            "pixelExactCount": self.pixel_exact_count,
            "totalCount": self.total_count,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_solid_rgba(w: usize, h: usize, rgb: [u8; 3]) -> Vec<u8> {
        let mut out = Vec::with_capacity(w * h * 4);
        for _ in 0..(w * h) {
            out.extend_from_slice(&[rgb[0], rgb[1], rgb[2], 255]);
        }
        out
    }

    #[test]
    fn tone_classes_and_lifted_blacks_and_bimodal_are_accurate() {
        // 1. Low-Short matte film image (dark grays 35..65 -> lifted blacks!)
        let mut low_short = Vec::with_capacity(32 * 32 * 4);
        for i in 0..(32 * 32) {
            let v = 32 + (i % 24) as u8;
            low_short.extend_from_slice(&[v, v, v, 255]);
        }
        let s_ls = extract_tone_sig_from_rgba(&low_short, 32, 32, false);
        assert!(s_ls.is_valid() && s_ls.is_pixel_exact());
        assert_eq!(s_ls.tone_class_key(), "low-short");
        assert!(s_ls.is_black_lifted(), "matte dark gray must trigger black_lifted");
        assert!(s_ls.is_achromatic());

        // 2. High-Short airy image (bright grays 215..245)
        let mut high_short = Vec::with_capacity(32 * 32 * 4);
        for i in 0..(32 * 32) {
            let v = 215 + (i % 30) as u8;
            high_short.extend_from_slice(&[v, v, v, 255]);
        }
        let s_hs = extract_tone_sig_from_rgba(&high_short, 32, 32, false);
        assert_eq!(s_hs.tone_class_key(), "high-short");

        // 3. Bimodal silhouette (half deep black 8, half bright white 250)
        let mut bimodal = Vec::with_capacity(32 * 32 * 4);
        for i in 0..(32 * 32) {
            let v = if i < 512 { 8u8 } else { 250u8 };
            bimodal.extend_from_slice(&[v, v, v, 255]);
        }
        let s_bi = extract_tone_sig_from_rgba(&bimodal, 32, 32, false);
        assert!(s_bi.is_bimodal(), "50/50 black/white must trigger bimodal");
        assert!(s_bi.contrast_pct() > 75.0);

        // 4. Teal shadows + Orange highlights (cinematic split-tone)
        let mut teal_orange = Vec::with_capacity(32 * 32 * 4);
        for i in 0..(32 * 32) {
            let rgb = if i < 512 {
                [18u8, 62u8, 78u8] // dark teal shadows
            } else {
                [242u8, 178u8, 112u8] // warm amber highlights
            };
            teal_orange.extend_from_slice(&[rgb[0], rgb[1], rgb[2], 255]);
        }
        let s_to = extract_tone_sig_from_rgba(&teal_orange, 32, 32, false);
        assert_eq!(s_to.split_tone_class(), "teal-orange");
        assert!(!s_to.is_achromatic());

        // 5. 1D-EMD orders similar histograms closer than opposite ones
        let d_self = tone_emd_1d(&s_ls.hist16, &s_ls.hist16);
        let d_opp = tone_emd_1d(&s_ls.hist16, &s_hs.hist16);
        assert!(d_self < 1e-6);
        assert!(d_opp > 0.55, "low-short vs high-short EMD must be large, got {d_opp}");
    }

    #[test]
    fn tidx_roundtrip_persists_exact_sigs() {
        let dir = std::env::temp_dir().join(format!("trove_tidx_test_{}", std::process::id()));
        let path = tone_index_file(&dir, "test_lib_id_01");
        let rgba = make_solid_rgba(16, 16, [40, 120, 210]);
        let sig = extract_tone_sig_from_rgba(&rgba, 16, 16, false);
        assert!(save_tone_index_atomic(&path, vec![(42u64, 1700000000i64, sig)]));
        let loaded = load_tone_index_map(&path);
        assert_eq!(loaded.get(&42), Some(&(1700000000i64, sig)));
        let _ = fs::remove_dir_all(&dir);
    }
}
