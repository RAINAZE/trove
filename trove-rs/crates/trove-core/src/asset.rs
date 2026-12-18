//! Asset inspection helpers: `clean_name`, SHA-1, multi-format header dimensions
//! (PNG/GIF/BMP/WebP/JPEG+EXIF/TIFF/HEIC/HEIF/AVIF/PSD/SVG/PDF), dominant color
//! palette extraction, and Eagle `new_item_meta` & `mtime.json` layout.

use regex::Regex;
use serde_json::{json, Map, Value};
use sha1::{Digest, Sha1};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use trove_types::{format_key, hex_to_rgb, oklab_dist_sq, rgb_to_oklab};

use crate::imageio::apply_exif_orientation;
use crate::video::probe_video;

const BAD_NAME_CHARS: &[char] = &['<', '>', ':', '"', '/', '\\', '|', '?', '*', '\0'];
const RESERVED_NAMES: &[&str] = &[
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

static SVG_OPEN_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<svg\b([^>]*)>").unwrap());
static SVG_WIDTH_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)(?:^|[\s])width\s*=\s*["']([^"']+)["']"#).unwrap());
static SVG_HEIGHT_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)(?:^|[\s])height\s*=\s*["']([^"']+)["']"#).unwrap());
static SVG_VIEWBOX_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)(?:^|[\s])viewBox\s*=\s*["']([^"']+)["']"#).unwrap());
static SVG_HEX_COLOR_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)(?:fill|stroke|stop-color|background-color)\s*[:=]\s*["']?\s*(#[0-9a-f]{3,6})\b"#)
        .unwrap()
});
static PDF_MEDIABOX_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"/MediaBox\s*\[\s*([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\s+([+-]?\d+(?:\.\d+)?)\s*\]",
    )
    .unwrap()
});
static PDF_ROTATE_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"/Rotate\s+([+-]?\d+)").unwrap());

pub fn clean_name(name: &str) -> Result<String, String> {
    clean_name_with_code(name).map_err(|(_, message)| message)
}

/// Keep the human-readable CLI message and a stable code for native localization.
pub fn clean_name_with_code(name: &str) -> Result<String, (&'static str, String)> {
    let n = name.trim();
    if n.is_empty() {
        return Err(("empty", "名字不能为空".into()));
    }
    if n == "." || n == ".." {
        return Err(("dots", format!("名字里有非法字符：{name}")));
    }
    if n.chars().any(|c| BAD_NAME_CHARS.contains(&c)) {
        return Err(("invalid_chars", format!("名字里有非法字符：{name}")));
    }
    if n.ends_with('.') {
        return Err(("trailing_dot", format!("名字不能以点或空格结尾：{name}")));
    }
    let stem = n.split('.').next().unwrap_or("").to_ascii_uppercase();
    if RESERVED_NAMES.contains(&stem.as_str()) {
        return Err(("reserved", format!("名字是系统保留名：{name}")));
    }
    Ok(n.to_string())
}

pub fn sha1_file(path: &Path) -> Result<String, String> {
    let mut f = File::open(path).map_err(|e| format!("open failed: {e}"))?;
    let mut hasher = Sha1::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf).map_err(|e| format!("read failed: {e}"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(format!("{:x}", hasher.finalize()))
}

pub fn sha1_prefix(path: &Path, max_bytes: usize) -> Result<String, String> {
    let mut f = File::open(path).map_err(|e| format!("open failed: {e}"))?;
    let mut hasher = Sha1::new();
    let mut buf = vec![0u8; max_bytes];
    let mut total = 0usize;
    while total < max_bytes {
        let n = f.read(&mut buf[total..]).map_err(|e| format!("read failed: {e}"))?;
        if n == 0 {
            break;
        }
        total += n;
    }
    hasher.update(&buf[..total]);
    Ok(format!("{:x}", hasher.finalize()))
}

// --------------------------------------------------------------------------
// Pure-Rust Multi-Format Header Dimensions + EXIF Orientation
// --------------------------------------------------------------------------

fn parse_svg_len_px(raw: &str) -> Option<f64> {
    let s = raw.trim();
    if s.is_empty() || s.ends_with('%') {
        return None;
    }
    let low = s.to_ascii_lowercase();
    let (num_str, factor) = if let Some(v) = low.strip_suffix("px") {
        (v, 1.0)
    } else if let Some(v) = low.strip_suffix("pt") {
        (v, 96.0 / 72.0)
    } else if let Some(v) = low.strip_suffix("pc") {
        (v, 16.0)
    } else if let Some(v) = low.strip_suffix("in") {
        (v, 96.0)
    } else if let Some(v) = low.strip_suffix("cm") {
        (v, 96.0 / 2.54)
    } else if let Some(v) = low.strip_suffix("mm") {
        (v, 96.0 / 25.4)
    } else {
        (low.as_str(), 1.0)
    };
    let val = num_str.trim().parse::<f64>().ok()?;
    if val.is_finite() && val > 0.0 {
        Some(val * factor)
    } else {
        None
    }
}

fn parse_svg_dims(f: &mut File) -> (u32, u32) {
    if f.seek(SeekFrom::Start(0)).is_err() {
        return (0, 0);
    }
    let mut buf = vec![0u8; 65_536];
    let n = f.read(&mut buf).unwrap_or(0);
    if n == 0 {
        return (0, 0);
    }
    let text = String::from_utf8_lossy(&buf[..n]);
    let Some(cap) = SVG_OPEN_RE.captures(&text) else {
        return (0, 0);
    };
    let attrs = &cap[1];
    let w_attr = SVG_WIDTH_RE
        .captures(attrs)
        .and_then(|c| parse_svg_len_px(&c[1]));
    let h_attr = SVG_HEIGHT_RE
        .captures(attrs)
        .and_then(|c| parse_svg_len_px(&c[1]));
    let vb = SVG_VIEWBOX_RE.captures(attrs).and_then(|c| {
        let nums: Vec<f64> = c[1]
            .split(|ch: char| ch == ',' || ch.is_whitespace())
            .filter(|s| !s.is_empty())
            .filter_map(|s| s.parse::<f64>().ok())
            .collect();
        if nums.len() == 4 && nums[2] > 0.0 && nums[3] > 0.0 {
            Some((nums[2], nums[3]))
        } else {
            None
        }
    });

    let (wf, hf) = match (w_attr, h_attr, vb) {
        (Some(w), Some(h), _) => (w, h),
        (Some(w), None, Some((vw, vh))) => (w, w * vh / vw),
        (None, Some(h), Some((vw, vh))) => (h * vw / vh, h),
        (None, None, Some((vw, vh))) => (vw, vh),
        _ => return (0, 0),
    };
    let w = wf.round().clamp(1.0, u32::MAX as f64) as u32;
    let h = hf.round().clamp(1.0, u32::MAX as f64) as u32;
    (w, h)
}

fn pdf_scan_mediabox(chunk: &[u8]) -> Option<(u32, u32)> {
    let ascii: String = chunk
        .iter()
        .map(|&b| if b.is_ascii() { b as char } else { ' ' })
        .collect();
    let m = PDF_MEDIABOX_RE.captures(&ascii)?;
    let full = m.get(0)?;
    let x0: f64 = m[1].parse().ok()?;
    let y0: f64 = m[2].parse().ok()?;
    let x1: f64 = m[3].parse().ok()?;
    let y1: f64 = m[4].parse().ok()?;
    let mut w = (x1 - x0).abs().round() as u32;
    let mut h = (y1 - y0).abs().round() as u32;
    if w == 0 || h == 0 {
        return None;
    }
    // Look for `/Rotate` inside the enclosing PDF object dictionary `<< ... >>`.
    let start_win = full.start().saturating_sub(1024);
    let end_win = (full.end() + 1024).min(ascii.len());
    let dict_start = ascii[start_win..full.start()]
        .rfind("<<")
        .map(|i| start_win + i)
        .unwrap_or(start_win);
    let dict_end = ascii[full.end()..end_win]
        .find(">>")
        .map(|i| full.end() + i)
        .unwrap_or(end_win);
    if let Some(rc) = PDF_ROTATE_RE.captures(&ascii[dict_start..dict_end]) {
        if let Ok(deg) = rc[1].parse::<i32>() {
            let norm = deg.rem_euclid(360);
            if norm == 90 || norm == 270 {
                std::mem::swap(&mut w, &mut h);
            }
        }
    }
    Some((w, h))
}

fn parse_pdf_dims(f: &mut File) -> (u32, u32) {
    const WINDOW: usize = 256 * 1024;
    let total = f.metadata().map(|m| m.len()).unwrap_or(0);
    if f.seek(SeekFrom::Start(0)).is_err() {
        return (0, 0);
    }
    let mut buf = vec![0u8; (total as usize).min(WINDOW)];
    let n = f.read(&mut buf).unwrap_or(0);
    if let Some(d) = pdf_scan_mediabox(&buf[..n]) {
        return d;
    }
    if total > WINDOW as u64 {
        let tail_start = total - WINDOW as u64;
        if f.seek(SeekFrom::Start(tail_start)).is_ok() {
            let mut tail = vec![0u8; WINDOW];
            let tn = f.read(&mut tail).unwrap_or(0);
            if let Some(d) = pdf_scan_mediabox(&tail[..tn]) {
                return d;
            }
        }
    }
    (0, 0)
}

pub fn image_dims_stdlib(path: &Path) -> (u32, u32) {
    let Ok(mut f) = File::open(path) else {
        return (0, 0);
    };
    let mut head = [0u8; 32];
    let Ok(n) = f.read(&mut head) else {
        return (0, 0);
    };
    // Fast path for PNG (hot path for cold-loading *_thumbnail.png — single 32B read!)
    if n >= 24 && &head[0..8] == b"\x89PNG\r\n\x1a\n" {
        let w = u32::from_be_bytes([head[16], head[17], head[18], head[19]]);
        let h = u32::from_be_bytes([head[20], head[21], head[22], head[23]]);
        return (w, h);
    }
    if n >= 10 && (&head[0..6] == b"GIF87a" || &head[0..6] == b"GIF89a") {
        let w = u16::from_le_bytes([head[6], head[7]]) as u32;
        let h = u16::from_le_bytes([head[8], head[9]]) as u32;
        return (w, h);
    }
    if n >= 26 && &head[0..2] == b"BM" {
        let w = i32::from_le_bytes([head[18], head[19], head[20], head[21]]).unsigned_abs();
        let h = i32::from_le_bytes([head[22], head[23], head[24], head[25]]).unsigned_abs();
        return (w, h);
    }
    if n >= 12 && &head[0..4] == b"qoif" {
        let w = u32::from_be_bytes([head[4], head[5], head[6], head[7]]);
        let h = u32::from_be_bytes([head[8], head[9], head[10], head[11]]);
        if w > 0 && h > 0 {
            return (w, h);
        }
    }
    if n >= 25 && &head[0..4] == b"RIFF" && &head[8..12] == b"WEBP" {
        let fourcc = &head[12..16];
        if fourcc == b"VP8X" && n >= 30 {
            let w = u32::from_le_bytes([head[24], head[25], head[26], 0]) + 1;
            let h = u32::from_le_bytes([head[27], head[28], head[29], 0]) + 1;
            let has_exif = (head[20] & 0x08) != 0;
            let orient = if has_exif {
                let total = f.metadata().map(|m| m.len()).unwrap_or(0);
                let mut src = crate::meta_probe::io::ReaderSource::new(&mut f, total);
                crate::meta_probe::image::parse_webp_exif_orientation(&mut src)
            } else {
                None
            };
            return apply_exif_orientation(w, h, orient);
        }
        if fourcc == b"VP8 " && n >= 30 && &head[23..26] == b"\x9d\x01\x2a" {
            let w = (u16::from_le_bytes([head[26], head[27]]) & 0x3FFF) as u32;
            let h = (u16::from_le_bytes([head[28], head[29]]) & 0x3FFF) as u32;
            return (w, h);
        }
        if fourcc == b"VP8L" && head[20] == 0x2F {
            let bits = u32::from_le_bytes([head[21], head[22], head[23], head[24]]);
            return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1);
        }
    }
    if n >= 2 && head[0] == 0xFF && head[1] == 0xD8 {
        return crate::meta_probe::image::parse_jpeg_dims_with_exif(&mut f);
    }
    // TIFF (little-endian II*0 or big-endian MM0*)
    if n >= 8
        && ((&head[0..4] == b"II\x2A\x00") || (&head[0..4] == b"MM\x00\x2A"))
    {
        return crate::meta_probe::exif_tiff::parse_tiff_ifd0_dims_reader(&mut f, &head[..n]);
    }
    // PSD / PSB (`8BPS`: bytes 14..18 = height, 18..22 = width)
    if n >= 22 && &head[0..4] == b"8BPS" && head[4] == 0 && (head[5] == 1 || head[5] == 2) {
        let h = u32::from_be_bytes([head[14], head[15], head[16], head[17]]);
        let w = u32::from_be_bytes([head[18], head[19], head[20], head[21]]);
        return (w, h);
    }
    // OpenEXR (`76 2F 31 01`: `dataWindow` box2i)
    if n >= 16 && &head[0..4] == &[0x76, 0x2F, 0x31, 0x01] {
        if f.seek(SeekFrom::Start(0)).is_ok() {
            let mut buf = vec![0u8; 64 * 1024];
            let k = f.read(&mut buf).unwrap_or(0);
            if let Some(exr) = crate::meta_probe::parse_exr_header_bytes(&buf[..k]) {
                if let (Some(w), Some(h)) = (exr.width, exr.height) {
                    return (w, h);
                }
            }
        }
    }
    // Radiance HDR (`#?RADIANCE` / `#?RGBE`)
    if n >= 10 && (&head[0..10] == b"#?RADIANCE" || &head[0..6] == b"#?RGBE") {
        if f.seek(SeekFrom::Start(0)).is_ok() {
            let mut buf = vec![0u8; 4096];
            let k = f.read(&mut buf).unwrap_or(0);
            if let Some(dims) = crate::meta_probe::parse_radiance_hdr_dims(&buf[..k]) {
                return dims;
            }
        }
    }
    // Aseprite (`0xA5E0` at offset 4..6; width 8..10, height 10..12 LE)
    if n >= 16 && u16::from_le_bytes([head[4], head[5]]) == 0xA5E0 {
        let w = u16::from_le_bytes([head[8], head[9]]) as u32;
        let h = u16::from_le_bytes([head[10], head[11]]) as u32;
        if w > 0 && h > 0 {
            return (w, h);
        }
    }
    // QOI (`qoif`: width 4..8 BE, height 8..12 BE)
    if n >= 14 && &head[0..4] == b"qoif" {
        let w = u32::from_be_bytes([head[4], head[5], head[6], head[7]]);
        let h = u32::from_be_bytes([head[8], head[9], head[10], head[11]]);
        if w > 0 && h > 0 {
            return (w, h);
        }
    }
    // TGA (extension-gated since TGA has no leading magic)
    if n >= 18
        && path
            .extension()
            .and_then(|s| s.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("tga"))
    {
        let img_type = head[2];
        if matches!(img_type, 1 | 2 | 3 | 9 | 10 | 11) {
            let w = u16::from_le_bytes([head[12], head[13]]) as u32;
            let h = u16::from_le_bytes([head[14], head[15]]) as u32;
            if w > 0 && h > 0 {
                return (w, h);
            }
        }
    }
    // DPX (`SDPX` big-endian or `XPDS` little-endian, SMPTE 268M: pixelsPerLine@772, linesPerImage@776)
    if n >= 4 && (&head[0..4] == b"SDPX" || &head[0..4] == b"XPDS") {
        let be = &head[0..4] == b"SDPX";
        if f.seek(SeekFrom::Start(772)).is_ok() {
            let mut db = [0u8; 8];
            if f.read_exact(&mut db).is_ok() {
                let (w, h) = if be {
                    (
                        u32::from_be_bytes([db[0], db[1], db[2], db[3]]),
                        u32::from_be_bytes([db[4], db[5], db[6], db[7]]),
                    )
                } else {
                    (
                        u32::from_le_bytes([db[0], db[1], db[2], db[3]]),
                        u32::from_le_bytes([db[4], db[5], db[6], db[7]]),
                    )
                };
                if w > 0 && h > 0 && w <= 65_536 && h <= 65_536 {
                    return (w, h);
                }
            }
        }
    }
    // ISOBMFF (HEIC / HEIF / AVIF)
    if n >= 12 && &head[4..8] == b"ftyp" {
        let total = f.metadata().map(|m| m.len()).unwrap_or(0);
        let mut src = crate::meta_probe::io::ReaderSource::new(&mut f, total);
        let dims = crate::meta_probe::isobmff::parse_isobmff_image_dims(&mut src);
        if dims.0 > 0 && dims.1 > 0 {
            return dims;
        }
    }
    // PDF (`%PDF-`)
    if n >= 5 && &head[0..5] == b"%PDF-" {
        return parse_pdf_dims(&mut f);
    }
    // SVG (`<svg ...>` or `<?xml ...>` / BOM / comments)
    let is_svg_ext = path
        .extension()
        .and_then(|s| s.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("svg"));
    let starts_xml_or_svg = {
        let slice = head[..n].strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&head[..n]);
        let trimmed = slice
            .iter()
            .skip_while(|b| b.is_ascii_whitespace())
            .copied()
            .take(5)
            .collect::<Vec<u8>>();
        trimmed.starts_with(b"<svg")
            || trimmed.starts_with(b"<SVG")
            || trimmed.starts_with(b"<?xml")
            || trimmed.starts_with(b"<!DOC")
            || trimmed.starts_with(b"<!--")
    };
    if is_svg_ext || starts_xml_or_svg {
        return parse_svg_dims(&mut f);
    }
    (0, 0)
}

// --------------------------------------------------------------------------
// Dominant Color Palette Extraction (OKLab deterministic k-means, up to 5)
// --------------------------------------------------------------------------

#[derive(Clone, Copy, Default)]
struct HistBin {
    sum_r: u64,
    sum_g: u64,
    sum_b: u64,
    count: u32,
}

/// Extract up to `max_colors` (<= 5) dominant representative colors from tightly-packed
/// straight-alpha or premultiplied RGBA8888 pixels. Returns Eagle `palettes` JSON items
/// `[{"color": [r, g, b], "ratio": f64}, ...]` sorted descending by ratio.
pub fn extract_palette_from_rgba(
    rgba: &[u8],
    width: usize,
    height: usize,
    premultiplied: bool,
    max_colors: usize,
) -> Vec<Value> {
    let max_k = max_colors.clamp(1, 5);
    let px_count = width.saturating_mul(height);
    if px_count == 0 || rgba.len() < px_count.saturating_mul(4) {
        return Vec::new();
    }

    // 4-bit per channel RGB histogram (4096 bins, exact per-bin RGB mean).
    let mut bins = vec![HistBin::default(); 4096];
    let mut opaque_total = 0u64;
    for chunk in rgba[..px_count * 4].chunks_exact(4) {
        let a = chunk[3];
        if a < 128 {
            continue;
        }
        let (r, g, b) = if premultiplied && a < 255 {
            let af = a as u32;
            let unpm = |v: u8| -> u8 { ((v as u32 * 255 + af / 2) / af).min(255) as u8 };
            (unpm(chunk[0]), unpm(chunk[1]), unpm(chunk[2]))
        } else {
            (chunk[0], chunk[1], chunk[2])
        };
        let idx = (((r as usize) >> 4) << 8) | (((g as usize) >> 4) << 4) | ((b as usize) >> 4);
        let slot = &mut bins[idx];
        slot.sum_r += r as u64;
        slot.sum_g += g as u64;
        slot.sum_b += b as u64;
        slot.count += 1;
        opaque_total += 1;
    }

    if opaque_total == 0 {
        return Vec::new();
    }

    struct WeightedPoint {
        r: f64,
        g: f64,
        b: f64,
        lab: [f32; 3],
        weight: u64,
    }

    let mut points: Vec<WeightedPoint> = Vec::with_capacity(256);
    for bin in &bins {
        if bin.count == 0 {
            continue;
        }
        let c = bin.count as f64;
        let r = bin.sum_r as f64 / c;
        let g = bin.sum_g as f64 / c;
        let b = bin.sum_b as f64 / c;
        let rgb = [
            r.round().clamp(0.0, 255.0) as u8,
            g.round().clamp(0.0, 255.0) as u8,
            b.round().clamp(0.0, 255.0) as u8,
        ];
        points.push(WeightedPoint {
            r,
            g,
            b,
            lab: rgb_to_oklab(rgb),
            weight: bin.count as u64,
        });
    }

    if points.is_empty() {
        return Vec::new();
    }

    let k = max_k.min(points.len());
    // Deterministic farthest-point seeding in OKLab space, weighted by sqrt(weight)
    // so genuine secondary regions are chosen without letting 1px noise steal slots.
    let mut seeds: Vec<[f32; 3]> = Vec::with_capacity(k);
    let first_idx = points
        .iter()
        .enumerate()
        .max_by(|a, b| a.1.weight.cmp(&b.1.weight).then_with(|| b.0.cmp(&a.0)))
        .map(|(i, _)| i)
        .unwrap_or(0);
    seeds.push(points[first_idx].lab);

    let min_seed_weight = (opaque_total / 250).max(1);
    for _ in 1..k {
        let mut best_idx = None;
        let mut best_score = -1.0f64;
        for (i, pt) in points.iter().enumerate() {
            if pt.weight < min_seed_weight {
                continue;
            }
            let min_d2 = seeds
                .iter()
                .map(|&s| oklab_dist_sq(pt.lab, s))
                .fold(f32::INFINITY, f32::min);
            if min_d2 < 0.0020 {
                continue;
            }
            let score = (pt.weight as f64).sqrt() * (min_d2 as f64);
            if score > best_score {
                best_score = score;
                best_idx = Some(i);
            }
        }
        let Some(idx) = best_idx else {
            break;
        };
        seeds.push(points[idx].lab);
    }

    let k_eff = seeds.len();
    let mut assign = vec![0usize; points.len()];
    let mut centers = seeds;

    for _ in 0..6 {
        let mut sum_l = vec![0.0f64; k_eff];
        let mut sum_a = vec![0.0f64; k_eff];
        let mut sum_b = vec![0.0f64; k_eff];
        let mut sum_w = vec![0u64; k_eff];
        for (pi, pt) in points.iter().enumerate() {
            let mut best_c = 0usize;
            let mut best_d = f32::INFINITY;
            for (ci, &c) in centers.iter().enumerate() {
                let d = oklab_dist_sq(pt.lab, c);
                if d < best_d {
                    best_d = d;
                    best_c = ci;
                }
            }
            assign[pi] = best_c;
            let w = pt.weight as f64;
            sum_l[best_c] += pt.lab[0] as f64 * w;
            sum_a[best_c] += pt.lab[1] as f64 * w;
            sum_b[best_c] += pt.lab[2] as f64 * w;
            sum_w[best_c] += pt.weight;
        }
        for ci in 0..k_eff {
            if sum_w[ci] > 0 {
                let w = sum_w[ci] as f64;
                centers[ci] = [(sum_l[ci] / w) as f32, (sum_a[ci] / w) as f32, (sum_b[ci] / w) as f32];
            }
        }
    }

    // Accumulate weighted RGB centroids per cluster.
    let mut cl_r = vec![0.0f64; k_eff];
    let mut cl_g = vec![0.0f64; k_eff];
    let mut cl_b = vec![0.0f64; k_eff];
    let mut cl_w = vec![0u64; k_eff];
    for (pi, pt) in points.iter().enumerate() {
        let ci = assign[pi];
        let w = pt.weight as f64;
        cl_r[ci] += pt.r * w;
        cl_g[ci] += pt.g * w;
        cl_b[ci] += pt.b * w;
        cl_w[ci] += pt.weight;
    }

    struct Cluster {
        sum_r: f64,
        sum_g: f64,
        sum_b: f64,
        weight: u64,
        rgb: [u8; 3],
        lab: [f32; 3],
    }

    let mut clusters: Vec<Cluster> = Vec::with_capacity(k_eff);
    for ci in 0..k_eff {
        if cl_w[ci] == 0 {
            continue;
        }
        let wf = cl_w[ci] as f64;
        let rgb = [
            (cl_r[ci] / wf).round().clamp(0.0, 255.0) as u8,
            (cl_g[ci] / wf).round().clamp(0.0, 255.0) as u8,
            (cl_b[ci] / wf).round().clamp(0.0, 255.0) as u8,
        ];
        clusters.push(Cluster {
            sum_r: cl_r[ci],
            sum_g: cl_g[ci],
            sum_b: cl_b[ci],
            weight: cl_w[ci],
            rgb,
            lab: rgb_to_oklab(rgb),
        });
    }

    // Sort heaviest first and merge perceptually near-duplicate clusters (OKLab dist < 0.05).
    clusters.sort_by(|a, b| b.weight.cmp(&a.weight));
    let mut merged: Vec<Cluster> = Vec::with_capacity(clusters.len());
    for cl in clusters {
        if let Some(target) = merged
            .iter_mut()
            .find(|m| oklab_dist_sq(m.lab, cl.lab) < 0.0025)
        {
            target.sum_r += cl.sum_r;
            target.sum_g += cl.sum_g;
            target.sum_b += cl.sum_b;
            target.weight += cl.weight;
            let wf = target.weight as f64;
            target.rgb = [
                (target.sum_r / wf).round().clamp(0.0, 255.0) as u8,
                (target.sum_g / wf).round().clamp(0.0, 255.0) as u8,
                (target.sum_b / wf).round().clamp(0.0, 255.0) as u8,
            ];
            target.lab = rgb_to_oklab(target.rgb);
        } else {
            merged.push(cl);
        }
    }
    merged.sort_by(|a, b| b.weight.cmp(&a.weight));
    merged.truncate(max_k);

    // Filter negligible trailing slivers (< 1%) while always keeping at least the dominant color.
    let kept_total: u64 = merged.iter().map(|c| c.weight).sum();
    if kept_total == 0 {
        return Vec::new();
    }
    let mut final_cl: Vec<Cluster> = Vec::with_capacity(merged.len());
    for (idx, cl) in merged.into_iter().enumerate() {
        let pct = (cl.weight as f64 * 100.0) / kept_total as f64;
        if idx == 0 || pct >= 1.0 {
            final_cl.push(cl);
        }
    }
    let norm_total: u64 = final_cl.iter().map(|c| c.weight).sum();
    if norm_total == 0 {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(final_cl.len());
    for cl in final_cl {
        let ratio = ((cl.weight as f64 * 10000.0) / norm_total as f64).round() / 100.0;
        out.push(json!({
            "color": [cl.rgb[0], cl.rgb[1], cl.rgb[2]],
            "ratio": ratio,
        }));
    }
    out
}

/// Pure-Rust SVG palette fallback: harvest dominant `#RRGGBB` / `#RGB` fill/stroke colors.
fn extract_svg_palette(path: &Path, max_colors: usize) -> Vec<Value> {
    let Ok(mut f) = File::open(path) else {
        return Vec::new();
    };
    let mut buf = vec![0u8; 256 * 1024];
    let n = f.read(&mut buf).unwrap_or(0);
    if n == 0 {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&buf[..n]);
    let mut counts: std::collections::HashMap<[u8; 3], u32> = std::collections::HashMap::new();
    for cap in SVG_HEX_COLOR_RE.captures_iter(&text) {
        if let Some(rgb) = hex_to_rgb(&cap[1]) {
            *counts.entry(rgb).or_insert(0) += 1;
        }
    }
    if counts.is_empty() {
        return Vec::new();
    }
    let mut rows: Vec<([u8; 3], u32)> = counts.into_iter().collect();
    rows.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    rows.truncate(max_colors.clamp(1, 5));
    let tot: u32 = rows.iter().map(|x| x.1).sum();
    if tot == 0 {
        return Vec::new();
    }
    rows.into_iter()
        .map(|(rgb, c)| {
            let ratio = ((c as f64 * 10000.0) / tot as f64).round() / 100.0;
            json!({"color": [rgb[0], rgb[1], rgb[2]], "ratio": ratio})
        })
        .collect()
}

/// Extract up to 5 representative dominant colors (`[{"color": [r,g,b], "ratio": f64}, ...]`)
/// for an image/design/RAW asset without spawning any external subprocess.
pub fn extract_image_palette(path: &Path, ext: &str) -> Vec<Value> {
    let ext_low = ext.trim().trim_start_matches('.').to_ascii_lowercase();
    if ext_low == "svg" {
        return extract_svg_palette(path, 5);
    }
    let fk = format_key(&ext_low);
    if !matches!(fk, "image" | "raw" | "design") {
        return Vec::new();
    }
    #[cfg(target_os = "macos")]
    {
        if let Some((rgba, w, h)) = crate::imageio::macos::decode_rgba_thumb(path, 64) {
            let pals = extract_palette_from_rgba(&rgba, w, h, true, 5);
            if !pals.is_empty() {
                return pals;
            }
        }
    }
    if ext_low == "bmp" {
        if let Some((rgba, w, h)) = crate::imageio::decode_bmp_rgba(path, 16_384, usize::MAX, Some(64)) {
            return extract_palette_from_rgba(&rgba, w, h, false, 5);
        }
    }
    Vec::new()
}

pub fn mtime_path(lib: &Path) -> PathBuf {
    lib.join("mtime.json")
}

pub fn probe_asset_dims_and_video(
    path: &Path,
    ext: &str,
) -> ((u32, u32), Option<crate::video::VideoProbe>) {
    if format_key(ext) == "video" {
        if let Some(v) = probe_video(path) {
            return ((v.width, v.height), Some(v));
        }
        return ((0, 0), None);
    }
    let mut dims = image_dims_stdlib(path);
    #[cfg(target_os = "macos")]
    if (dims.0 == 0 || dims.1 == 0) && matches!(format_key(ext), "image" | "raw" | "design") {
        if let Some(d) = crate::imageio::macos::probe_dims(path) {
            dims = d;
        }
    }
    (dims, None)
}

/// Single entry point for file import: resolves dimensions (with EXIF/ISOBMFF/TIFF/PSD/SVG/PDF
/// support), video metadata, and up to 5 dominant RGB palette colors.
pub fn probe_asset_for_import(
    path: &Path,
    ext: &str,
) -> ((u32, u32), Vec<Value>, Option<crate::video::VideoProbe>) {
    let (dims, video) = probe_asset_dims_and_video(path, ext);
    let palettes = if video.is_some() {
        Vec::new()
    } else {
        extract_image_palette(path, ext)
    };
    (dims, palettes, video)
}

/// Schema v3 single entry point for file import: combines dimensions, palette, video, and
/// `MediaMetaProbeV3` (content-sniffed domain/subtype/traits/domain_meta/compound_hint).
pub fn probe_asset_for_import_v3(
    path: &Path,
    ext: &str,
) -> (
    (u32, u32),
    Vec<Value>,
    Option<crate::video::VideoProbe>,
    crate::meta_probe::MediaMetaProbeV3,
) {
    let (mut dims, palettes, video) = probe_asset_for_import(path, ext);
    let v3 = crate::meta_probe::probe_file_v3(path);
    if dims.0 == 0 || dims.1 == 0 {
        if let (Some(w), Some(h)) = (v3.width, v3.height) {
            if w > 0 && h > 0 {
                dims = (w, h);
            }
        }
    }
    (dims, palettes, video, v3)
}

/// Build Eagle-compatible item metadata JSON preserving canonical field order.
#[allow(clippy::too_many_arguments)]
pub fn new_item_meta(
    iid: &str,
    name: &str,
    ext: &str,
    size: u64,
    dims: (u32, u32),
    palettes: Vec<Value>,
    tags: &[String],
    folders: &[String],
    t_ms: i64,
    video: Option<&crate::video::VideoProbe>,
) -> Value {
    let (w, h) = dims;
    let mut obj = Map::new();
    obj.insert("id".into(), json!(iid));
    obj.insert("name".into(), json!(name));
    obj.insert("size".into(), json!(size));
    obj.insert("btime".into(), json!(t_ms));
    obj.insert("mtime".into(), json!(t_ms));
    obj.insert("ext".into(), json!(ext));
    obj.insert("tags".into(), json!(tags));
    obj.insert("folders".into(), json!(folders));
    obj.insert("isDeleted".into(), json!(false));
    obj.insert("url".into(), json!(""));
    obj.insert("annotation".into(), json!(""));
    obj.insert("modificationTime".into(), json!(t_ms));
    if let Some(v) = video {
        obj.insert("width".into(), json!(w));
        obj.insert("height".into(), json!(h));
        if w > 0 && h > 0 {
            obj.insert("resolutionWidth".into(), json!(v.resolution_width.max(w)));
            obj.insert("resolutionHeight".into(), json!(v.resolution_height.max(h)));
        }
        if let Some(d) = v.duration {
            if d > 0.0 {
                let rounded = (d * 1_000_000.0).round() / 1_000_000.0;
                obj.insert("duration".into(), json!(rounded));
            }
        }
        if let Some(fps) = v.fps {
            obj.insert("fps".into(), json!(fps));
        }
        if let Some(ref codec) = v.codec {
            obj.insert("videoCodec".into(), json!(codec));
        }
        if let Some(ha) = v.has_audio {
            obj.insert("hasAudio".into(), json!(ha));
        }
        if v.has_alpha {
            obj.insert("hasAlpha".into(), json!(true));
        }
    } else {
        obj.insert("height".into(), json!(h));
        obj.insert("width".into(), json!(w));
    }
    obj.insert("lastModified".into(), json!(t_ms));
    obj.insert("palettes".into(), Value::Array(palettes));
    if w == 0 || h == 0 {
        obj.insert("noPreview".into(), json!(true));
    }
    obj.insert("noThumbnail".into(), json!(true));
    Value::Object(obj)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir_for(name: &str) -> PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let d = std::env::temp_dir().join(format!("trove_asset_{name}_{}_{nanos}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn build_min_tiff_le(w: u32, h: u32, orientation: Option<u16>) -> Vec<u8> {
        let mut buf = Vec::new();
        buf.extend_from_slice(b"II");
        buf.extend_from_slice(&42u16.to_le_bytes());
        buf.extend_from_slice(&8u32.to_le_bytes()); // IFD0 at offset 8
        let mut entries: Vec<(u16, u16, u32, u32)> = vec![
            (0x0100, 4, 1, w),
            (0x0101, 4, 1, h),
        ];
        if let Some(o) = orientation {
            entries.push((0x0112, 3, 1, o as u32));
        }
        buf.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        for (tag, typ, cnt, val) in entries {
            buf.extend_from_slice(&tag.to_le_bytes());
            buf.extend_from_slice(&typ.to_le_bytes());
            buf.extend_from_slice(&cnt.to_le_bytes());
            if typ == 3 {
                buf.extend_from_slice(&(val as u16).to_le_bytes());
                buf.extend_from_slice(&0u16.to_le_bytes());
            } else {
                buf.extend_from_slice(&val.to_le_bytes());
            }
        }
        buf.extend_from_slice(&0u32.to_le_bytes());
        buf
    }

    fn build_min_jpeg_with_exif(w: u16, h: u16, orientation: Option<u16>) -> Vec<u8> {
        let mut out = vec![0xFF, 0xD8];
        if let Some(orient) = orientation {
            let mut app1 = Vec::new();
            app1.extend_from_slice(b"Exif\0\0");
            app1.extend_from_slice(&build_min_tiff_le(w as u32, h as u32, Some(orient)));
            let seg_len = (app1.len() + 2) as u16;
            out.extend_from_slice(&[0xFF, 0xE1]);
            out.extend_from_slice(&seg_len.to_be_bytes());
            out.extend_from_slice(&app1);
        }
        // SOF0 segment: precision=8, height, width, components=3
        out.extend_from_slice(&[0xFF, 0xC0, 0x00, 0x0B, 0x08]);
        out.extend_from_slice(&h.to_be_bytes());
        out.extend_from_slice(&w.to_be_bytes());
        out.extend_from_slice(&[0x03, 1, 0x11, 0]);
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }

    use crate::test_support::{build_bmp24, make_box};

    fn build_min_heic(w: u32, h: u32, irot: Option<u8>, brand: &[u8; 4]) -> Vec<u8> {
        let mut ftyp_body = Vec::new();
        ftyp_body.extend_from_slice(brand);
        ftyp_body.extend_from_slice(&0u32.to_be_bytes());
        ftyp_body.extend_from_slice(b"mif1");
        let ftyp = make_box(b"ftyp", &ftyp_body);

        // Tile ispe (512x512) as prop #1, primary ispe (w x h) as prop #2, optional irot as prop #3
        let mut ispe1 = vec![0, 0, 0, 0];
        ispe1.extend_from_slice(&512u32.to_be_bytes());
        ispe1.extend_from_slice(&512u32.to_be_bytes());
        let mut ispe2 = vec![0, 0, 0, 0];
        ispe2.extend_from_slice(&w.to_be_bytes());
        ispe2.extend_from_slice(&h.to_be_bytes());
        let mut ipco_body = Vec::new();
        ipco_body.extend_from_slice(&make_box(b"ispe", &ispe1));
        ipco_body.extend_from_slice(&make_box(b"ispe", &ispe2));
        if let Some(r) = irot {
            ipco_body.extend_from_slice(&make_box(b"irot", &[r]));
        }
        let ipco = make_box(b"ipco", &ipco_body);

        // ipma associating item_id=1 with prop #2 (and #3 if irot)
        let mut ipma_body = vec![0, 0, 0, 0];
        ipma_body.extend_from_slice(&1u32.to_be_bytes()); // entry_count = 1
        ipma_body.extend_from_slice(&1u16.to_be_bytes()); // item_id = 1
        if irot.is_some() {
            ipma_body.push(2); // 2 assocs
            ipma_body.push(0x80 | 2);
            ipma_body.push(0x80 | 3);
        } else {
            ipma_body.push(1);
            ipma_body.push(0x80 | 2);
        }
        let ipma = make_box(b"ipma", &ipma_body);

        let mut iprp_body = Vec::new();
        iprp_body.extend_from_slice(&ipco);
        iprp_body.extend_from_slice(&ipma);
        let iprp = make_box(b"iprp", &iprp_body);

        let mut pitm_body = vec![0, 0, 0, 0];
        pitm_body.extend_from_slice(&1u16.to_be_bytes());
        let pitm = make_box(b"pitm", &pitm_body);

        let mut meta_body = vec![0, 0, 0, 0]; // FullBox header
        meta_body.extend_from_slice(&pitm);
        meta_body.extend_from_slice(&iprp);
        let meta = make_box(b"meta", &meta_body);

        let mut file = Vec::new();
        file.extend_from_slice(&ftyp);
        file.extend_from_slice(&meta);
        file
    }

    fn build_min_bmp(w: u32, h: u32, left_rgb: [u8; 3], right_rgb: [u8; 3]) -> Vec<u8> {
        build_bmp24(w, h, |x, _| if x < w / 2 { left_rgb } else { right_rgb })
    }

    #[test]
    fn dims_exif_heic_avif_tiff_psd_svg_pdf() {
        let dir = temp_dir_for("dims");

        // JPEG without EXIF vs Orientation 1 vs Orientation 6 (90 CW -> swap) & 8 (270 CW -> swap)
        let j1 = dir.join("orient1.jpg");
        fs::write(&j1, build_min_jpeg_with_exif(1600, 900, Some(1))).unwrap();
        assert_eq!(image_dims_stdlib(&j1), (1600, 900));

        let j6 = dir.join("orient6.jpg");
        fs::write(&j6, build_min_jpeg_with_exif(1600, 900, Some(6))).unwrap();
        assert_eq!(image_dims_stdlib(&j6), (900, 1600));

        let j8 = dir.join("orient8.jpg");
        fs::write(&j8, build_min_jpeg_with_exif(1600, 900, Some(8))).unwrap();
        assert_eq!(image_dims_stdlib(&j8), (900, 1600));

        // HEIC (with grid tile ispe + primary ispe + irot=1 -> swapped) & AVIF (no rot)
        let heic = dir.join("photo.heic");
        fs::write(&heic, build_min_heic(4032, 3024, Some(1), b"heic")).unwrap();
        assert_eq!(image_dims_stdlib(&heic), (3024, 4032));

        let avif = dir.join("pic.avif");
        fs::write(&avif, build_min_heic(1920, 1080, None, b"avif")).unwrap();
        assert_eq!(image_dims_stdlib(&avif), (1920, 1080));

        // TIFF LE with orientation 6 (swap) & without orientation
        let tif = dir.join("scan.tiff");
        fs::write(&tif, build_min_tiff_le(2400, 1600, Some(6))).unwrap();
        assert_eq!(image_dims_stdlib(&tif), (1600, 2400));

        // PSD (8BPS: bytes 14..18 = height, 18..22 = width)
        let psd = dir.join("comp.psd");
        let mut psd_bytes = vec![0u8; 26];
        psd_bytes[0..4].copy_from_slice(b"8BPS");
        psd_bytes[5] = 1;
        psd_bytes[14..18].copy_from_slice(&1080u32.to_be_bytes());
        psd_bytes[18..22].copy_from_slice(&1920u32.to_be_bytes());
        fs::write(&psd, &psd_bytes).unwrap();
        assert_eq!(image_dims_stdlib(&psd), (1920, 1080));

        // SVG: explicit px, viewBox fallback, unit conversion, stroke-width trap
        let svg1 = dir.join("icon.svg");
        fs::write(
            &svg1,
            r##"<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg" stroke-width="2" width="100%" viewBox="0 0 640 480"><rect fill="#e63946" width="640" height="480"/></svg>"##,
        )
        .unwrap();
        assert_eq!(image_dims_stdlib(&svg1), (640, 480));
        let svg_pal = extract_image_palette(&svg1, "svg");
        assert_eq!(svg_pal.len(), 1);
        assert_eq!(svg_pal[0]["color"], json!([0xe6, 0x39, 0x46]));

        let svg2 = dir.join("print.svg");
        fs::write(&svg2, r#"<svg width="2in" height="1in"></svg>"#).unwrap();
        assert_eq!(image_dims_stdlib(&svg2), (192, 96));

        // PDF MediaBox + /Rotate 90
        let pdf1 = dir.join("doc.pdf");
        fs::write(
            &pdf1,
            b"%PDF-1.7\n1 0 obj\n<< /Type /Page /MediaBox [0 0 595.28 841.89] >>\nendobj\n%%EOF\n",
        )
        .unwrap();
        assert_eq!(image_dims_stdlib(&pdf1), (595, 842));

        let pdf2 = dir.join("landscape.pdf");
        fs::write(
            &pdf2,
            b"%PDF-1.7\n1 0 obj\n<< /Type /Page /MediaBox [0 0 600 800] /Rotate 90 >>\nendobj\n%%EOF\n",
        )
        .unwrap();
        assert_eq!(image_dims_stdlib(&pdf2), (800, 600));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn palette_extraction_from_rgba_and_real_bmp_file() {
        // 2-color RGBA test: 70% red, 30% blue
        let mut rgba = Vec::with_capacity(100 * 4);
        for i in 0..100 {
            if i < 70 {
                rgba.extend_from_slice(&[230, 30, 30, 255]);
            } else {
                rgba.extend_from_slice(&[25, 80, 235, 255]);
            }
        }
        let pals = extract_palette_from_rgba(&rgba, 10, 10, false, 5);
        assert_eq!(pals.len(), 2, "{pals:?}");
        assert_eq!(pals[0]["color"], json!([230, 30, 30]));
        assert!((pals[0]["ratio"].as_f64().unwrap() - 70.0).abs() < 1.0);
        assert_eq!(pals[1]["color"], json!([25, 80, 235]));
        assert!((pals[1]["ratio"].as_f64().unwrap() - 30.0).abs() < 1.0);

        // End-to-end file probe on real BMP (tests macOS ImageIO + fallback)
        let dir = temp_dir_for("palette");
        let bmp = dir.join("split.bmp");
        fs::write(&bmp, build_min_bmp(32, 32, [240, 40, 40], [30, 180, 70])).unwrap();
        let (dims, file_pals, vid) = probe_asset_for_import(&bmp, "bmp");
        assert_eq!(dims, (32, 32));
        assert!(vid.is_none());
        assert!(file_pals.len() >= 2 && file_pals.len() <= 5, "{file_pals:?}");
        let sum_ratio: f64 = file_pals
            .iter()
            .filter_map(|v| v["ratio"].as_f64())
            .sum();
        assert!((sum_ratio - 100.0).abs() < 1.5, "ratio sum={sum_ratio}");

        let _ = fs::remove_dir_all(&dir);
    }
}
