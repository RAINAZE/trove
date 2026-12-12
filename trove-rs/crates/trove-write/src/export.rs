//! Out-of-library asset export with real format transcoding (`jpeg` / `png` / `webp` / `heic` /
//! `original`), aspect-preserving `max_size` downscaling, `quality` control, and optional
//! folder-hierarchy preservation (`preserve_folders`).
//!
//! - macOS uses Apple `ImageIO` (`CGImageSource` + `CGImageDestination`) + `CoreGraphics` with
//!   zero third-party dependencies (`jpeg` / `png` / `heic` / `tiff` / `bmp` / `gif`), plus a
//!   built-in RFC 9649 lossless VP8L encoder for `webp` (since macOS `CGImageDestination` does not
//!   ship a WebP encoder).
//! - Non-destructive guarantee: `out_dir` MUST lie strictly outside the library directory and
//!   existing destination files are NEVER overwritten (automatic `-1`, `-2`, … suffixing).

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use trove_core::asset::{clean_name, image_dims_stdlib};
use trove_core::platform::path_is_inside;
use trove_core::{ItemRecord, Library};

use crate::atomic::{WResult, WriteError};

pub const SUPPORTED_FORMATS: &[&str] = &[
    "original", "jpeg", "png", "webp", "heic", "heic10", "avif", "heics",
];
const MAX_COLLISION_SUFFIX: usize = 200;
const MAX_ANIM_EXPORT_FRAMES: usize = 2048;

#[derive(Debug, Clone)]
pub struct ExportOptions {
    pub out_dir: PathBuf,
    pub ids: Vec<String>,
    pub format: String,
    pub max_size: Option<u32>,
    pub quality: Option<u8>,
    pub preserve_folders: bool,
    pub force: bool,
    /// When `true`, strips GPS/EXIF/AI metadata on export (default `false` preserves safe EXIF/ICC).
    pub strip_metadata: bool,
    /// Target color profile: `"preserve"` | `"srgb"` | `"p3"` (default `"preserve"`).
    pub color_profile: String,
    /// When `format == "original"` and `max_size.is_some()`: keep original format if true,
    /// or auto-fallback to `jpeg` for RAW/unsupported containers if false (default `true`).
    pub keep_original_format_on_resize: bool,
    /// Optional filename template supporting `{name}`, `{date}`, `{camera}`, `{seq}`, `{w}`, `{h}`, `{id}`.
    pub filename_template: Option<String>,
}

pub fn normalize_color_profile(raw: &str) -> WResult<String> {
    let low = raw.trim().to_ascii_lowercase();
    match low.as_str() {
        "" | "preserve" | "original" => Ok("preserve".to_string()),
        "srgb" => Ok("srgb".to_string()),
        "p3" | "display_p3" | "displayp3" | "display-p3" => Ok("p3".to_string()),
        _ => Err(WriteError::BadRequest(format!(
            "export.transform：color_profile 只支持 preserve / srgb / p3（收到 {raw:?}）"
        ))),
    }
}

#[derive(Debug, Clone)]
pub struct ExportedItemInfo {
    pub id: String,
    pub name: String,
    pub target: PathBuf,
    pub bytes: u64,
    pub mode: String,
    pub src_w: u32,
    pub src_h: u32,
    pub dst_w: u32,
    pub dst_h: u32,
}

/// Normalize and validate export format (`original`, `jpeg`/`jpg`, `png`/`apng`, `webp`, `heic`/`heif`, `heic10`, `avif`, `heics`).
pub fn normalize_format(raw: &str) -> WResult<String> {
    let low = raw.trim().to_ascii_lowercase();
    let canon = match low.as_str() {
        "" | "original" => "original",
        "jpeg" | "jpg" => "jpeg",
        "png" | "apng" => "png",
        "webp" => "webp",
        "heic" | "heif" => "heic",
        "heic10" | "heic_10bit" | "heic-10bit" | "heif10" => "heic10",
        "avif" => "avif",
        "heics" => "heics",
        _ => {
            return Err(WriteError::BadRequest(format!(
                "export.transform：format 只支持 original / jpeg / png / webp / heic / heic10 / avif / heics（收到 {raw:?}）"
            )));
        }
    };
    Ok(canon.to_string())
}

pub fn validate_out_dir(lib: &Path, raw_out_dir: &str) -> WResult<PathBuf> {
    let trimmed = raw_out_dir.trim();
    let p_out = Path::new(trimmed);
    if trimmed.is_empty() || !p_out.is_absolute() || p_out.parent().is_none() || !p_out.is_dir() {
        return Err(WriteError::BadRequest(format!(
            "export.transform：out_dir 必须是库外已存在的绝对路径（收到 {raw_out_dir:?}）"
        )));
    }
    if path_is_inside(p_out, lib) {
        return Err(WriteError::BadRequest(
            "export.transform：out_dir 不能落在库目录内".into(),
        ));
    }
    Ok(fs::canonicalize(p_out).unwrap_or_else(|_| p_out.to_path_buf()))
}

pub fn validate_options(
    lib: &Path,
    out_dir_raw: &str,
    ids: Vec<String>,
    format_raw: &str,
    max_size_raw: Option<i64>,
    quality_raw: Option<i64>,
    preserve_folders: bool,
    force: bool,
) -> WResult<ExportOptions> {
    let out_dir = validate_out_dir(lib, out_dir_raw)?;
    let format = normalize_format(format_raw)?;
    if ids.is_empty() {
        return Err(WriteError::BadRequest(
            "export.transform：ids 不能为空".into(),
        ));
    }
    let max_size = match max_size_raw {
        None => None,
        Some(v) if v > 0 && v <= 65_535 => Some(v as u32),
        Some(v) => {
            return Err(WriteError::BadRequest(format!(
                "export.transform：max_size 必须是 1..=65535 的正整数（收到 {v}）"
            )));
        }
    };
    let quality = match quality_raw {
        None => None,
        Some(v) if (1..=100).contains(&v) => Some(v as u8),
        Some(v) => {
            return Err(WriteError::BadRequest(format!(
                "export.transform：quality 必须是 1..=100 的整数（收到 {v}）"
            )));
        }
    };
    Ok(ExportOptions {
        out_dir,
        ids,
        format,
        max_size,
        quality,
        preserve_folders,
        force,
        strip_metadata: false,
        color_profile: "preserve".to_string(),
        keep_original_format_on_resize: true,
        filename_template: None,
    })
}

#[allow(clippy::too_many_arguments)]
pub fn validate_options_v2(
    lib: &Path,
    out_dir_raw: &str,
    ids: Vec<String>,
    format_raw: &str,
    max_size_raw: Option<i64>,
    quality_raw: Option<i64>,
    preserve_folders: bool,
    force: bool,
    strip_metadata: bool,
    color_profile_raw: Option<&str>,
    keep_original_format_on_resize: bool,
    filename_template: Option<String>,
) -> WResult<ExportOptions> {
    let mut opts = validate_options(
        lib,
        out_dir_raw,
        ids,
        format_raw,
        max_size_raw,
        quality_raw,
        preserve_folders,
        force,
    )?;
    opts.strip_metadata = strip_metadata;
    opts.color_profile = normalize_color_profile(color_profile_raw.unwrap_or("preserve"))?;
    opts.keep_original_format_on_resize = keep_original_format_on_resize;
    opts.filename_template = filename_template
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    Ok(opts)
}

/// Format an export filename stem using `filename_template` (e.g. `{name}_{date}_{camera}_{seq}`).
pub fn render_export_stem(rec: &ItemRecord, seq_1based: usize, template: Option<&str>) -> String {
    let base_name = clean_name(&rec.name).unwrap_or_else(|_| rec.id.clone());
    let Some(tpl) = template.map(str::trim).filter(|s| !s.is_empty()) else {
        return base_name;
    };
    let date_ms = rec
        .exif
        .as_deref()
        .and_then(|e| e.taken_at_ms)
        .or(rec.btime)
        .unwrap_or(0);
    let date_str = if date_ms > 0 {
        chrono::DateTime::<chrono::Utc>::from_timestamp_millis(date_ms)
            .map(|dt| dt.format("%Y%m%d").to_string())
            .unwrap_or_else(|| "00000000".to_string())
    } else {
        "00000000".to_string()
    };
    let camera_str = rec
        .exif
        .as_deref()
        .and_then(|e| e.camera.as_deref())
        .map(|s| sanitize_path_segment(s, "unknown"))
        .unwrap_or_else(|| "unknown".to_string());
    let seq_str = format!("{seq_1based:03}");
    let w_str = (rec.width.unwrap_or(0.0).max(0.0) as u32).to_string();
    let h_str = (rec.height.unwrap_or(0.0).max(0.0) as u32).to_string();

    let rendered = tpl
        .replace("{name}", &base_name)
        .replace("{date}", &date_str)
        .replace("{camera}", &camera_str)
        .replace("{seq}", &seq_str)
        .replace("{w}", &w_str)
        .replace("{h}", &h_str)
        .replace("{id}", &rec.id);
    sanitize_path_segment(&rendered, &base_name)
}

/// Fit `(w, h)` within `max_size` on the longest edge while preserving aspect ratio (never upscales).
#[inline]
pub fn fit_dims(w: u32, h: u32, max_size: Option<u32>) -> (u32, u32) {
    let Some(limit) = max_size else {
        return (w, h);
    };
    let longest = w.max(h);
    if limit == 0 || longest == 0 || longest <= limit {
        return (w, h);
    }
    let scale = limit as f64 / longest as f64;
    let tw = ((w as f64) * scale).round().max(1.0) as u32;
    let th = ((h as f64) * scale).round().max(1.0) as u32;
    if w >= h {
        (limit, th.min(limit))
    } else {
        (tw.min(limit), limit)
    }
}

fn default_quality_for(fmt: &str) -> u8 {
    match fmt {
        "jpeg" => 88,
        "heic" => 85,
        "heic10" => 88,
        "heics" => 85,
        "avif" => 80,
        "webp" => 86,
        _ => 90,
    }
}

fn target_ext_for(fmt: &str, orig_ext: &str) -> String {
    match fmt {
        "jpeg" => "jpg".to_string(),
        "png" => "png".to_string(),
        "webp" => "webp".to_string(),
        "heic" | "heic10" => "heic".to_string(),
        "avif" => "avif".to_string(),
        "heics" => "heics".to_string(),
        _ => orig_ext
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
            .collect::<String>()
            .to_ascii_lowercase(),
    }
}

fn recode_format_for_original(orig_ext: &str) -> Option<&'static str> {
    match orig_ext.trim().to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" => Some("jpeg"),
        "png" | "apng" => Some("png"),
        "webp" => Some("webp"),
        "heic" | "heif" => Some("heic"),
        "heics" => Some("heics"),
        "avif" => Some("avif"),
        "tif" | "tiff" => Some("tiff"),
        "bmp" => Some("bmp"),
        "gif" => Some("gif"),
        _ => None,
    }
}

fn sanitize_path_segment(raw: &str, fallback: &str) -> String {
    trove_store::sanitize_filename_segment(raw, fallback, 0)
}

fn build_folder_rel_paths(nodes: &[Value], prefix: &[String], out: &mut HashMap<String, PathBuf>) {
    for n in nodes {
        let Some(id) = n.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
            continue;
        };
        let raw_name = n.get("name").and_then(|v| v.as_str()).unwrap_or(id);
        let seg = sanitize_path_segment(raw_name, id);
        let mut cur = prefix.to_vec();
        cur.push(seg);
        let mut rel = PathBuf::new();
        for s in &cur {
            rel.push(s);
        }
        out.insert(id.to_string(), rel);
        if let Some(children) = n.get("children").and_then(|v| v.as_array()) {
            build_folder_rel_paths(children, &cur, out);
        }
    }
}

// ============================================================================
// Pure-Rust Compressed Lossless WebP (VP8L, RFC 9649) Encoder — Zero Deps
// Subtract-Green + Color Cache (64) + Hash-Chain LZ77 + Canonical Huffman
// ============================================================================

const VP8L_CACHE_BITS: u32 = 6;
const VP8L_CACHE_SIZE: usize = 1 << VP8L_CACHE_BITS;
const VP8L_MAX_LEN: usize = 4096;
const VP8L_MAX_DIST: usize = 1 << 18;
const VP8L_HASH_BITS: usize = 15;
const VP8L_HASH_SIZE: usize = 1 << VP8L_HASH_BITS;
const VP8L_CL_ORDER: [usize; 19] = [
    17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
];

struct LsbBitWriter {
    bytes: Vec<u8>,
    bit_buf: u64,
    bit_cnt: u32,
}

impl LsbBitWriter {
    fn with_capacity(cap: usize) -> Self {
        Self {
            bytes: Vec::with_capacity(cap),
            bit_buf: 0,
            bit_cnt: 0,
        }
    }

    #[inline]
    fn write_bits(&mut self, val: u32, nbits: u32) {
        if nbits == 0 {
            return;
        }
        debug_assert!(nbits <= 32);
        let mask = if nbits == 32 {
            u64::from(u32::MAX)
        } else {
            (1u64 << nbits) - 1
        };
        self.bit_buf |= (u64::from(val) & mask) << self.bit_cnt;
        self.bit_cnt += nbits;
        while self.bit_cnt >= 8 {
            self.bytes.push((self.bit_buf & 0xFF) as u8);
            self.bit_buf >>= 8;
            self.bit_cnt -= 8;
        }
    }

    fn finish(mut self) -> Vec<u8> {
        if self.bit_cnt > 0 {
            self.bytes.push((self.bit_buf & 0xFF) as u8);
            self.bit_buf = 0;
            self.bit_cnt = 0;
        }
        self.bytes
    }
}

#[inline]
fn vp8l_color_cache_hash(argb: u32) -> usize {
    (0x1e35_a7bd_u32.wrapping_mul(argb) >> (32 - VP8L_CACHE_BITS)) as usize
}

#[inline]
fn vp8l_prefix_encode(value_1based: u32) -> (u16, u32, u32) {
    debug_assert!(value_1based >= 1);
    if value_1based <= 4 {
        return ((value_1based - 1) as u16, 0, 0);
    }
    let val = value_1based - 1;
    let highest_bit = 31 - val.leading_zeros();
    let extra_bits = highest_bit - 1;
    let second_bit = (val >> extra_bits) & 1;
    let code = (2 + 2 * extra_bits + second_bit) as u16;
    let extra_val = val & ((1u32 << extra_bits) - 1);
    (code, extra_bits, extra_val)
}

#[inline]
fn vp8l_plane_code(dist: usize, width: usize) -> u32 {
    if dist == width {
        1 // RFC 9649 kDistanceMap[0] = (0, 1) -> above
    } else if dist == 1 {
        2 // kDistanceMap[1] = (1, 0) -> left
    } else if dist == width + 1 {
        3 // kDistanceMap[2] = (1, 1) -> top-left
    } else if width >= 2 && dist == width - 1 {
        4 // kDistanceMap[3] = (-1, 1) -> top-right
    } else {
        (dist as u32) + 120
    }
}

#[inline]
fn vp8l_hash_pair(a: u32, b: u32) -> usize {
    let h = a.wrapping_mul(0x1e35_a7bd).wrapping_add(b.wrapping_mul(0x9e37_79b9));
    ((h ^ (h >> 16)) as usize) & (VP8L_HASH_SIZE - 1)
}

#[derive(Clone, Copy)]
enum Vp8lToken {
    Literal(u32),
    CacheHit(u8),
    Copy { len: u16, dist: u32 },
}

/// Build exact Kraft-complete length-limited (`<= max_bits`) canonical Huffman code lengths.
fn build_huffman_lengths(freqs: &[u32], max_bits: u8) -> Vec<u8> {
    use std::cmp::Reverse;
    use std::collections::BinaryHeap;

    let n = freqs.len();
    let mut lens = vec![0u8; n];
    let active: Vec<(usize, u32)> = freqs
        .iter()
        .enumerate()
        .filter_map(|(s, &f)| if f > 0 { Some((s, f)) } else { None })
        .collect();
    if active.is_empty() {
        return lens;
    }
    if active.len() == 1 {
        let s0 = active[0].0;
        lens[s0] = 1;
        // Normal Huffman needs Kraft sum == 1.0 -> add a 2nd dummy symbol of length 1 if needed.
        let s1 = if s0 == 0 { 1.min(n - 1) } else { 0 };
        if s1 != s0 {
            lens[s1] = 1;
        }
        return lens;
    }

    // Build standard binary Huffman tree using a min-heap
    struct Node {
        left: i32,
        right: i32,
        sym: i32,
    }
    let mut nodes: Vec<Node> = Vec::with_capacity(active.len() * 2);
    let mut heap: BinaryHeap<Reverse<(u64, usize)>> = BinaryHeap::with_capacity(active.len());
    for &(sym, freq) in &active {
        let idx = nodes.len();
        nodes.push(Node {
            left: -1,
            right: -1,
            sym: sym as i32,
        });
        heap.push(Reverse((freq as u64, idx)));
    }
    while heap.len() > 1 {
        let Reverse((fa, a)) = heap.pop().unwrap();
        let Reverse((fb, b)) = heap.pop().unwrap();
        let idx = nodes.len();
        nodes.push(Node {
            left: a as i32,
            right: b as i32,
            sym: -1,
        });
        heap.push(Reverse((fa + fb, idx)));
    }
    let root = heap.pop().unwrap().0 .1;
    let mut stack = vec![(root, 0u8)];
    let mut need_clamp = false;
    while let Some((ni, depth)) = stack.pop() {
        let nd = &nodes[ni];
        if nd.sym >= 0 {
            let d = depth.max(1);
            if d > max_bits {
                need_clamp = true;
            }
            lens[nd.sym as usize] = d.min(max_bits);
        } else {
            stack.push((nd.left as usize, depth.saturating_add(1)));
            stack.push((nd.right as usize, depth.saturating_add(1)));
        }
    }

    if need_clamp {
        // Exact Kraft repair so sum_{l>0} 2^(max_bits - l) == 2^max_bits
        let target: u64 = 1u64 << max_bits;
        let mut sorted_syms: Vec<(u32, usize)> = active.iter().map(|&(s, f)| (f, s)).collect();
        sorted_syms.sort_unstable(); // lowest freq first

        let mut kraft: u64 = active
            .iter()
            .map(|&(s, _)| 1u64 << (max_bits - lens[s]))
            .sum();

        while kraft > target {
            let mut changed = false;
            for &(_, s) in &sorted_syms {
                if lens[s] < max_bits {
                    let old_w = 1u64 << (max_bits - lens[s]);
                    lens[s] += 1;
                    let new_w = 1u64 << (max_bits - lens[s]);
                    kraft -= old_w - new_w;
                    changed = true;
                    if kraft <= target {
                        break;
                    }
                }
            }
            if !changed {
                break;
            }
        }
        while kraft < target {
            let mut changed = false;
            for &(_, s) in sorted_syms.iter().rev() {
                if lens[s] > 1 {
                    let delta = 1u64 << (max_bits - lens[s]);
                    if kraft + delta <= target {
                        lens[s] -= 1;
                        kraft += delta;
                        changed = true;
                        if kraft == target {
                            break;
                        }
                    }
                }
            }
            if !changed {
                break;
            }
        }
    }
    lens
}

/// Assign canonical LSB-first VP8L codes from `lens` (each entry: `(lsb_code, bit_len)`).
fn build_canonical_codes(lens: &[u8], max_bits: usize) -> Vec<(u32, u8)> {
    let mut bl_count = vec![0u32; max_bits + 1];
    for &l in lens {
        if l > 0 && (l as usize) <= max_bits {
            bl_count[l as usize] += 1;
        }
    }
    let mut next_code = vec![0u32; max_bits + 1];
    let mut code = 0u32;
    for bits in 1..=max_bits {
        code = (code + bl_count[bits - 1]) << 1;
        next_code[bits] = code;
    }
    let mut out = vec![(0u32, 0u8); lens.len()];
    for (sym, &l) in lens.iter().enumerate() {
        if l > 0 {
            let msb = next_code[l as usize];
            next_code[l as usize] += 1;
            let lsb = msb.reverse_bits() >> (32 - l as u32);
            out[sym] = (lsb, l);
        }
    }
    out
}

enum Vp8lPrefixTable {
    Simple1(u16),
    Simple2(u16, u16),
    Normal {
        lens: Vec<u8>,
        codes: Vec<(u32, u8)>,
    },
}

impl Vp8lPrefixTable {
    fn from_freqs(freqs: &[u32]) -> Self {
        let mut nonzero = Vec::new();
        for (s, &f) in freqs.iter().enumerate() {
            if f > 0 {
                nonzero.push(s);
            }
        }
        match nonzero.as_slice() {
            [] => Self::Simple1(0),
            &[s0] if s0 <= 255 => Self::Simple1(s0 as u16),
            &[s0, s1] if s0 <= 255 && s1 <= 255 => Self::Simple2(s0 as u16, s1 as u16),
            _ => {
                let lens = build_huffman_lengths(freqs, 15);
                let codes = build_canonical_codes(&lens, 15);
                Self::Normal { lens, codes }
            }
        }
    }

    fn write_header(&self, bw: &mut LsbBitWriter) {
        match self {
            Self::Simple1(s0) => {
                bw.write_bits(1, 1); // simple
                bw.write_bits(0, 1); // 1 symbol
                if *s0 <= 1 {
                    bw.write_bits(0, 1); // 1-bit symbol
                    bw.write_bits(u32::from(*s0), 1);
                } else {
                    bw.write_bits(1, 1); // 8-bit symbol
                    bw.write_bits(u32::from(*s0), 8);
                }
            }
            Self::Simple2(s0, s1) => {
                bw.write_bits(1, 1); // simple
                bw.write_bits(1, 1); // 2 symbols
                if *s0 <= 1 {
                    bw.write_bits(0, 1);
                    bw.write_bits(u32::from(*s0), 1);
                } else {
                    bw.write_bits(1, 1);
                    bw.write_bits(u32::from(*s0), 8);
                }
                bw.write_bits(u32::from(*s1), 8);
            }
            Self::Normal { lens, .. } => {
                // RLE encode `lens` using symbols 0..=18
                let mut rle: Vec<(u8, u8, u8)> = Vec::with_capacity(lens.len());
                let mut cl_freqs = [0u32; 19];
                let mut i = 0usize;
                let mut prev_nonzero = 8u8;
                while i < lens.len() {
                    let cur = lens[i];
                    let mut run = 1usize;
                    while i + run < lens.len() && lens[i + run] == cur {
                        run += 1;
                    }
                    if cur == 0 {
                        let mut rem = run;
                        while rem > 0 {
                            if rem >= 11 {
                                let take = rem.min(138);
                                rle.push((18, (take - 11) as u8, 7));
                                cl_freqs[18] += 1;
                                rem -= take;
                            } else if rem >= 3 {
                                let take = rem.min(10);
                                rle.push((17, (take - 3) as u8, 3));
                                cl_freqs[17] += 1;
                                rem -= take;
                            } else {
                                rle.push((0, 0, 0));
                                cl_freqs[0] += 1;
                                rem -= 1;
                            }
                        }
                    } else {
                        let mut rem = run;
                        if cur != prev_nonzero || i == 0 {
                            rle.push((cur, 0, 0));
                            cl_freqs[cur as usize] += 1;
                            prev_nonzero = cur;
                            rem -= 1;
                        }
                        while rem > 0 {
                            if rem >= 3 {
                                let take = rem.min(6);
                                rle.push((16, (take - 3) as u8, 2));
                                cl_freqs[16] += 1;
                                rem -= take;
                            } else {
                                rle.push((cur, 0, 0));
                                cl_freqs[cur as usize] += 1;
                                rem -= 1;
                            }
                        }
                    }
                    i += run;
                }

                let cl_lens = build_huffman_lengths(&cl_freqs, 7);
                let cl_codes = build_canonical_codes(&cl_lens, 7);

                let mut num_cl = 19usize;
                while num_cl > 4 && cl_lens[VP8L_CL_ORDER[num_cl - 1]] == 0 {
                    num_cl -= 1;
                }

                bw.write_bits(0, 1); // normal code
                bw.write_bits((num_cl - 4) as u32, 4);
                for &ord in &VP8L_CL_ORDER[..num_cl] {
                    bw.write_bits(u32::from(cl_lens[ord]), 3);
                }
                bw.write_bits(0, 1); // use_max_symbol = 0 (decode full alphabet)
                for &(sym, extra, nbits) in &rle {
                    let (code, clen) = cl_codes[sym as usize];
                    bw.write_bits(code, u32::from(clen));
                    if nbits > 0 {
                        bw.write_bits(u32::from(extra), u32::from(nbits));
                    }
                }
            }
        }
    }

    #[inline]
    fn write_symbol(&self, bw: &mut LsbBitWriter, sym: usize) {
        match self {
            Self::Simple1(_) => {}
            Self::Simple2(s0, _) => {
                bw.write_bits(u32::from(sym != usize::from(*s0)), 1);
            }
            Self::Normal { codes, .. } => {
                let (code, len) = codes[sym];
                bw.write_bits(code, u32::from(len));
            }
        }
    }
}

/// Encode tightly-packed straight-alpha RGBA8888 pixels into a spec-compliant compressed
/// lossless WebP (`VP8L`, RFC 9649) using Subtract-Green transform, 64-entry Color Cache,
/// hash-chain LZ77 backward references (with 2D plane distance codes), and canonical Huffman coding.
pub fn encode_webp_lossless_rgba(rgba: &[u8], width: u32, height: u32) -> Result<Vec<u8>, String> {
    if width == 0 || height == 0 || width > 16_383 || height > 16_383 {
        return Err(format!(
            "WebP 尺寸超限或非法：{width}×{height}（支持 1..=16383）"
        ));
    }
    let npixels = (width as usize)
        .checked_mul(height as usize)
        .ok_or_else(|| "WebP 像素数溢出".to_string())?;
    let expected = npixels
        .checked_mul(4)
        .ok_or_else(|| "WebP 像素数溢出".to_string())?;
    if rgba.len() < expected {
        return Err("WebP RGBA 缓冲区不足".into());
    }
    let slice = &rgba[..expected];
    let w_us = width as usize;

    // 1. Convert RGBA -> Subtract-Green transformed ARGB (`R' = R - G`, `B' = B - G`)
    let mut alpha_used = false;
    let mut pixels = Vec::with_capacity(npixels);
    for px in slice.chunks_exact(4) {
        let r = px[0];
        let g = px[1];
        let b = px[2];
        let a = px[3];
        if a < 255 {
            alpha_used = true;
        }
        let rg = r.wrapping_sub(g);
        let bg = b.wrapping_sub(g);
        let argb = ((a as u32) << 24) | ((rg as u32) << 16) | ((g as u32) << 8) | (bg as u32);
        pixels.push(argb);
    }

    // 2. Hash-chain LZ77 + 64-entry Color Cache tokenization
    let mut tokens: Vec<Vp8lToken> = Vec::with_capacity(npixels / 2 + 16);
    let mut head = vec![u32::MAX; VP8L_HASH_SIZE];
    let mut prev = vec![u32::MAX; npixels];
    let mut cache = [0u32; VP8L_CACHE_SIZE];
    let mut cache_valid = [false; VP8L_CACHE_SIZE];

    let mut green_freqs = vec![0u32; 256 + 24 + VP8L_CACHE_SIZE];
    let mut red_freqs = [0u32; 256];
    let mut blue_freqs = [0u32; 256];
    let mut alpha_freqs = [0u32; 256];
    let mut dist_freqs = [0u32; 40];

    let mut pos = 0usize;
    while pos < npixels {
        let cur = pixels[pos];

        // Check fast 2D & hash-chain LZ77 matches (need >= 2 pixels for a worthwhile match)
        let mut best_len = 0usize;
        let mut best_dist = 0usize;
        let max_match = (npixels - pos).min(VP8L_MAX_LEN);

        if max_match >= 2 {
            // Priority check: left (d=1) and above (d=width) RLE/vertical copies (distance codes 1 & 2!)
            for cand_d in [1usize, w_us] {
                if pos >= cand_d && pixels[pos - cand_d] == cur {
                    let mut mlen = 1usize;
                    while mlen < max_match && pixels[pos - cand_d + mlen] == pixels[pos + mlen] {
                        mlen += 1;
                    }
                    if mlen > best_len && mlen >= 2 {
                        best_len = mlen;
                        best_dist = cand_d;
                    }
                }
            }

            // Hash-chain search on 2-pixel window
            if best_len < 64 && pos + 1 < npixels {
                let h = vp8l_hash_pair(cur, pixels[pos + 1]);
                let mut cand = head[h];
                let mut depth = 0usize;
                while cand != u32::MAX && depth < 12 {
                    let cpos = cand as usize;
                    let dist = pos - cpos;
                    if dist > VP8L_MAX_DIST {
                        break;
                    }
                    if pixels[cpos] == cur && pixels[cpos + 1] == pixels[pos + 1] {
                        let mut mlen = 2usize;
                        while mlen < max_match && pixels[cpos + mlen] == pixels[pos + mlen] {
                            mlen += 1;
                        }
                        if mlen >= 3 && mlen > best_len {
                            best_len = mlen;
                            best_dist = dist;
                            if best_len >= 64 {
                                break;
                            }
                        }
                    }
                    cand = prev[cpos];
                    depth += 1;
                }
            }
        }

        if best_len >= 3 || (best_len >= 2 && (best_dist == 1 || best_dist == w_us)) {
            let (lcode, _, _) = vp8l_prefix_encode(best_len as u32);
            let pcode = vp8l_plane_code(best_dist, w_us);
            let (dcode, _, _) = vp8l_prefix_encode(pcode);
            green_freqs[256 + lcode as usize] += 1;
            dist_freqs[dcode as usize] += 1;
            tokens.push(Vp8lToken::Copy {
                len: best_len as u16,
                dist: best_dist as u32,
            });
            // Update hash chain & color cache for all copied pixels
            let end_pos = pos + best_len;
            while pos < end_pos {
                let px = pixels[pos];
                let ch = vp8l_color_cache_hash(px);
                cache[ch] = px;
                cache_valid[ch] = true;
                if pos + 1 < npixels {
                    let h = vp8l_hash_pair(px, pixels[pos + 1]);
                    prev[pos] = head[h];
                    head[h] = pos as u32;
                }
                pos += 1;
            }
        } else {
            let ch = vp8l_color_cache_hash(cur);
            if cache_valid[ch] && cache[ch] == cur {
                green_freqs[280 + ch] += 1;
                tokens.push(Vp8lToken::CacheHit(ch as u8));
            } else {
                let a = ((cur >> 24) & 0xFF) as usize;
                let r = ((cur >> 16) & 0xFF) as usize;
                let g = ((cur >> 8) & 0xFF) as usize;
                let b = (cur & 0xFF) as usize;
                green_freqs[g] += 1;
                red_freqs[r] += 1;
                blue_freqs[b] += 1;
                alpha_freqs[a] += 1;
                tokens.push(Vp8lToken::Literal(cur));
                cache[ch] = cur;
                cache_valid[ch] = true;
            }
            if pos + 1 < npixels {
                let h = vp8l_hash_pair(cur, pixels[pos + 1]);
                prev[pos] = head[h];
                head[h] = pos as u32;
            }
            pos += 1;
        }
    }

    // 3. Build optimal canonical Huffman prefix codes
    let g_tbl = Vp8lPrefixTable::from_freqs(&green_freqs);
    let r_tbl = Vp8lPrefixTable::from_freqs(&red_freqs);
    let b_tbl = Vp8lPrefixTable::from_freqs(&blue_freqs);
    let a_tbl = Vp8lPrefixTable::from_freqs(&alpha_freqs);
    let d_tbl = Vp8lPrefixTable::from_freqs(&dist_freqs);

    // 4. Emit RFC 9649 VP8L bitstream
    let mut bw = LsbBitWriter::with_capacity(expected / 4 + 256);
    bw.write_bits(0x2F, 8); // VP8L signature
    bw.write_bits(width - 1, 14);
    bw.write_bits(height - 1, 14);
    bw.write_bits(u32::from(alpha_used), 1);
    bw.write_bits(0, 3); // version = 0

    // Transform: Subtract-Green (type 2 = 0b10), then end of transforms (0)
    bw.write_bits(1, 1);
    bw.write_bits(2, 2);
    bw.write_bits(0, 1);

    // Color cache enabled: cache_bits = 6 (64 entries)
    bw.write_bits(1, 1);
    bw.write_bits(VP8L_CACHE_BITS, 4);

    // Single Huffman meta group
    bw.write_bits(0, 1);

    // Write 5 prefix code headers
    g_tbl.write_header(&mut bw);
    r_tbl.write_header(&mut bw);
    b_tbl.write_header(&mut bw);
    a_tbl.write_header(&mut bw);
    d_tbl.write_header(&mut bw);

    // Emit compressed token stream
    for tok in tokens {
        match tok {
            Vp8lToken::Literal(argb) => {
                let a = ((argb >> 24) & 0xFF) as usize;
                let r = ((argb >> 16) & 0xFF) as usize;
                let g = ((argb >> 8) & 0xFF) as usize;
                let b = (argb & 0xFF) as usize;
                g_tbl.write_symbol(&mut bw, g);
                r_tbl.write_symbol(&mut bw, r);
                b_tbl.write_symbol(&mut bw, b);
                a_tbl.write_symbol(&mut bw, a);
            }
            Vp8lToken::CacheHit(idx) => {
                g_tbl.write_symbol(&mut bw, 280 + usize::from(idx));
            }
            Vp8lToken::Copy { len, dist } => {
                let (lcode, l_eb, l_ev) = vp8l_prefix_encode(u32::from(len));
                g_tbl.write_symbol(&mut bw, 256 + usize::from(lcode));
                if l_eb > 0 {
                    bw.write_bits(l_ev, l_eb);
                }
                let pcode = vp8l_plane_code(dist as usize, w_us);
                let (dcode, d_eb, d_ev) = vp8l_prefix_encode(pcode);
                d_tbl.write_symbol(&mut bw, usize::from(dcode));
                if d_eb > 0 {
                    bw.write_bits(d_ev, d_eb);
                }
            }
        }
    }

    let vp8l = bw.finish();

    let pad = vp8l.len() & 1;
    let riff_size = (4 + 8 + vp8l.len() + pad) as u32;
    let mut out = Vec::with_capacity(12 + 8 + vp8l.len() + pad);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff_size.to_le_bytes());
    out.extend_from_slice(b"WEBP");
    out.extend_from_slice(b"VP8L");
    out.extend_from_slice(&(vp8l.len() as u32).to_le_bytes());
    out.extend_from_slice(&vp8l);
    if pad == 1 {
        out.push(0);
    }
    Ok(out)
}

// ============================================================================
// macOS Apple ImageIO Transcode + High-Quality Scale Backend
// ============================================================================

#[cfg(target_os = "macos")]
mod macos_imageio_export {
    use super::{encode_webp_lossless_rgba, fit_dims};
    use std::ffi::{c_void, CStr};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;
    use std::sync::OnceLock;

    type CFTypeRef = *const c_void;
    type CFAllocatorRef = *const c_void;
    type CFURLRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFNumberRef = *const c_void;
    type CFMutableDataRef = *mut c_void;
    type CFDataRef = *const c_void;
    type CFIndex = isize;
    type CGImageSourceRef = *const c_void;
    type CGImageDestinationRef = *mut c_void;
    type CGImageRef = *const c_void;
    type CGColorSpaceRef = *const c_void;
    type CGContextRef = *const c_void;

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_CF_NUMBER_FLOAT64_TYPE: CFIndex = 6;
    const K_CF_NUMBER_INT_TYPE: CFIndex = 9;
    const K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST: u32 = 1;
    const K_CG_IMAGE_ALPHA_NONE_SKIP_LAST: u32 = 5;
    const K_CG_BITMAP_FLOAT_COMPONENTS: u32 = 1 << 8;
    #[cfg(target_endian = "little")]
    const K_CG_BITMAP_BYTE_ORDER_16_HOST: u32 = 1 << 12;
    #[cfg(target_endian = "big")]
    const K_CG_BITMAP_BYTE_ORDER_16_HOST: u32 = 3 << 12;
    const K_CG_BITMAP_BYTE_ORDER_32_BIG: u32 = 4 << 12;
    const K_CG_INTERPOLATION_HIGH: i32 = 3;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint {
        x: f64,
        y: f64,
    }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGSize {
        width: f64,
        height: f64,
    }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFBooleanTrue: CFTypeRef;
        static kCFBooleanFalse: CFTypeRef;
        static kCFNull: CFTypeRef;
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;

        fn CFURLCreateFromFileSystemRepresentation(
            allocator: CFAllocatorRef,
            buffer: *const u8,
            buf_len: CFIndex,
            is_directory: u8,
        ) -> CFURLRef;
        fn CFStringCreateWithCString(
            alloc: CFAllocatorRef,
            c_str: *const i8,
            encoding: u32,
        ) -> CFStringRef;
        fn CFNumberCreate(
            allocator: CFAllocatorRef,
            the_type: CFIndex,
            value_ptr: *const c_void,
        ) -> CFNumberRef;
        fn CFNumberGetValue(
            number: CFNumberRef,
            the_type: CFIndex,
            value_ptr: *mut c_void,
        ) -> u8;
        fn CFDictionaryCreateMutable(
            allocator: CFAllocatorRef,
            capacity: CFIndex,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> *mut c_void;
        fn CFDictionaryCreateMutableCopy(
            allocator: CFAllocatorRef,
            capacity: CFIndex,
            the_dict: CFDictionaryRef,
        ) -> *mut c_void;
        fn CFDictionarySetValue(the_dict: *mut c_void, key: *const c_void, value: *const c_void);
        fn CFDictionaryRemoveValue(the_dict: *mut c_void, key: *const c_void);
        fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: *const c_void) -> *const c_void;
        fn CFDataCreateMutable(allocator: CFAllocatorRef, capacity: CFIndex) -> CFMutableDataRef;
        fn CFDataGetLength(the_data: CFDataRef) -> CFIndex;
        fn CFDataGetBytePtr(the_data: CFDataRef) -> *const u8;
        fn CFRelease(cf: CFTypeRef);
    }

    #[link(name = "ImageIO", kind = "framework")]
    extern "C" {
        static kCGImageSourceThumbnailMaxPixelSize: CFStringRef;
        static kCGImageSourceCreateThumbnailFromImageAlways: CFStringRef;
        static kCGImageSourceCreateThumbnailWithTransform: CFStringRef;
        static kCGImageSourceShouldCache: CFStringRef;

        static kCGImagePropertyPixelWidth: CFStringRef;
        static kCGImagePropertyPixelHeight: CFStringRef;
        static kCGImagePropertyOrientation: CFStringRef;
        static kCGImagePropertyDepth: CFStringRef;
        static kCGImagePropertyProfileName: CFStringRef;
        static kCGImagePropertyExifDictionary: CFStringRef;
        static kCGImagePropertyGPSDictionary: CFStringRef;
        static kCGImagePropertyIPTCDictionary: CFStringRef;
        static kCGImagePropertyTIFFDictionary: CFStringRef;

        static kCGImagePropertyGIFDictionary: CFStringRef;
        static kCGImagePropertyGIFLoopCount: CFStringRef;
        static kCGImagePropertyGIFDelayTime: CFStringRef;
        static kCGImagePropertyGIFUnclampedDelayTime: CFStringRef;

        static kCGImagePropertyPNGDictionary: CFStringRef;
        static kCGImagePropertyAPNGLoopCount: CFStringRef;
        static kCGImagePropertyAPNGDelayTime: CFStringRef;
        static kCGImagePropertyAPNGUnclampedDelayTime: CFStringRef;

        static kCGImagePropertyHEICSDictionary: CFStringRef;
        static kCGImagePropertyHEICSLoopCount: CFStringRef;
        static kCGImagePropertyHEICSDelayTime: CFStringRef;
        static kCGImagePropertyHEICSUnclampedDelayTime: CFStringRef;

        static kCGImagePropertyWebPDictionary: CFStringRef;
        static kCGImagePropertyWebPLoopCount: CFStringRef;
        static kCGImagePropertyWebPDelayTime: CFStringRef;
        static kCGImagePropertyWebPUnclampedDelayTime: CFStringRef;

        static kCGImageAuxiliaryDataTypeHDRGainMap: CFStringRef;

        static kCGImageDestinationLossyCompressionQuality: CFStringRef;
        static kCGImageDestinationImageMaxPixelSize: CFStringRef;
        static kCGImageDestinationPreserveGainMap: CFStringRef;
        static kCGImageMetadataShouldExcludeGPS: CFStringRef;
        static kCGImageMetadataShouldExcludeXMP: CFStringRef;

        fn CGImageSourceCreateWithURL(
            url: CFURLRef,
            options: CFDictionaryRef,
        ) -> CGImageSourceRef;
        fn CGImageSourceGetCount(isrc: CGImageSourceRef) -> usize;
        fn CGImageSourceGetPrimaryImageIndex(isrc: CGImageSourceRef) -> usize;
        fn CGImageSourceCopyProperties(
            isrc: CGImageSourceRef,
            options: CFDictionaryRef,
        ) -> CFDictionaryRef;
        fn CGImageSourceCopyPropertiesAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CFDictionaryRef;
        fn CGImageSourceCopyAuxiliaryDataInfoAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            auxiliary_image_data_type: CFStringRef,
        ) -> CFDictionaryRef;
        fn CGImageSourceCreateThumbnailAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        fn CGImageSourceCreateImageAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        fn CGImageDestinationCreateWithData(
            data: CFMutableDataRef,
            uti: CFStringRef,
            count: usize,
            options: CFDictionaryRef,
        ) -> CGImageDestinationRef;
        fn CGImageDestinationSetProperties(
            idst: CGImageDestinationRef,
            properties: CFDictionaryRef,
        );
        fn CGImageDestinationAddImage(
            idst: CGImageDestinationRef,
            image: CGImageRef,
            properties: CFDictionaryRef,
        );
        fn CGImageDestinationAddImageFromSource(
            idst: CGImageDestinationRef,
            isrc: CGImageSourceRef,
            index: usize,
            properties: CFDictionaryRef,
        );
        fn CGImageDestinationFinalize(idst: CGImageDestinationRef) -> u8;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        static kCGColorSpaceSRGB: CFStringRef;
        static kCGColorSpaceDisplayP3: CFStringRef;
        static kCGColorSpaceExtendedSRGB: CFStringRef;
        static kCGColorSpaceExtendedDisplayP3: CFStringRef;

        fn CGColorSpaceCreateWithName(name: CFStringRef) -> CGColorSpaceRef;
        fn CGColorSpaceCreateDeviceRGB() -> CGColorSpaceRef;
        fn CGColorSpaceRetain(space: CGColorSpaceRef) -> CGColorSpaceRef;
        fn CGColorSpaceGetModel(space: CGColorSpaceRef) -> i32;
        fn CGColorSpaceUsesITUR_2100TF(space: CGColorSpaceRef) -> bool;
        fn CGColorSpaceUsesExtendedRange(space: CGColorSpaceRef) -> bool;
        fn CGColorSpaceRelease(space: CGColorSpaceRef);
        fn CGImageGetColorSpace(image: CGImageRef) -> CGColorSpaceRef;
        fn CGImageGetBitsPerComponent(image: CGImageRef) -> usize;
        fn CGImageGetWidth(image: CGImageRef) -> usize;
        fn CGImageGetHeight(image: CGImageRef) -> usize;
        fn CGImageRelease(image: CGImageRef);
        fn CGBitmapContextCreate(
            data: *mut c_void,
            width: usize,
            height: usize,
            bits_per_component: usize,
            bytes_per_row: usize,
            space: CGColorSpaceRef,
            bitmap_info: u32,
        ) -> CGContextRef;
        fn CGBitmapContextCreateImage(c: CGContextRef) -> CGImageRef;
        fn CGContextSetInterpolationQuality(c: CGContextRef, quality: i32);
        fn CGContextSetRGBFillColor(c: CGContextRef, red: f64, green: f64, blue: f64, alpha: f64);
        fn CGContextFillRect(c: CGContextRef, rect: CGRect);
        fn CGContextDrawImage(c: CGContextRef, rect: CGRect, image: CGImageRef);
        fn CGContextRelease(c: CGContextRef);
    }

    struct CfOwned(CFTypeRef);
    impl CfOwned {
        fn new(ptr: CFTypeRef) -> Option<Self> {
            if ptr.is_null() {
                None
            } else {
                Some(Self(ptr))
            }
        }
        fn as_ptr(&self) -> CFTypeRef {
            self.0
        }
    }
    impl Drop for CfOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    struct CgImageOwned(CGImageRef);
    impl Drop for CgImageOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CGImageRelease(self.0) };
            }
        }
    }

    struct CgColorSpaceOwned(CGColorSpaceRef);
    impl Drop for CgColorSpaceOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CGColorSpaceRelease(self.0) };
            }
        }
    }

    struct CgContextOwned(CGContextRef);
    impl Drop for CgContextOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CGContextRelease(self.0) };
            }
        }
    }

    fn dict_get_i32(dict: CFDictionaryRef, key: CFStringRef) -> Option<i32> {
        let val = unsafe { CFDictionaryGetValue(dict, key) };
        if val.is_null() {
            return None;
        }
        let mut out: i32 = 0;
        let ok = unsafe {
            CFNumberGetValue(
                val,
                K_CF_NUMBER_INT_TYPE,
                &mut out as *mut i32 as *mut c_void,
            )
        };
        if ok != 0 { Some(out) } else { None }
    }

    fn dict_get_f64(dict: CFDictionaryRef, key: CFStringRef) -> Option<f64> {
        let val = unsafe { CFDictionaryGetValue(dict, key) };
        if val.is_null() {
            return None;
        }
        let mut out: f64 = 0.0;
        let ok = unsafe {
            CFNumberGetValue(
                val,
                K_CF_NUMBER_FLOAT64_TYPE,
                &mut out as *mut f64 as *mut c_void,
            )
        };
        if ok != 0 && out.is_finite() {
            Some(out)
        } else {
            None
        }
    }

    fn cf_number_i32(val: i32) -> Option<CfOwned> {
        CfOwned::new(unsafe {
            CFNumberCreate(
                std::ptr::null(),
                K_CF_NUMBER_INT_TYPE,
                &val as *const i32 as *const c_void,
            )
        })
    }

    fn cf_number_f64(val: f64) -> Option<CfOwned> {
        CfOwned::new(unsafe {
            CFNumberCreate(
                std::ptr::null(),
                K_CF_NUMBER_FLOAT64_TYPE,
                &val as *const f64 as *const c_void,
            )
        })
    }

    fn cf_mutable_dict(cap: CFIndex) -> Option<CfOwned> {
        CfOwned::new(unsafe {
            CFDictionaryCreateMutable(
                std::ptr::null(),
                cap,
                std::ptr::addr_of!(kCFTypeDictionaryKeyCallBacks),
                std::ptr::addr_of!(kCFTypeDictionaryValueCallBacks),
            ) as CFTypeRef
        })
    }

    fn uti_for_format(fmt: &str) -> Option<&'static str> {
        match fmt {
            "jpeg" => Some("public.jpeg\0"),
            "png" => Some("public.png\0"),
            "heic" | "heic10" => Some("public.heic\0"),
            "heics" => Some("public.heics\0"),
            "avif" => Some("public.avif\0"),
            "tiff" => Some("public.tiff\0"),
            "bmp" => Some("com.microsoft.bmp\0"),
            "gif" => Some("com.compuserve.gif\0"),
            "webp" => Some("org.webmproject.webp\0"),
            _ => None,
        }
    }

    /// Weak-resolve an exported `const CFStringRef` symbol from loaded macOS frameworks
    /// (macOS 14/15 ImageIO HDR keys) via `dlsym(RTLD_DEFAULT, ...)` so binaries built for
    /// macOS 13.0 never emit hard Mach-O bindings for symbols absent on older OS releases.
    pub(super) fn lookup_cfstring_symbol(sym_cstr: &CStr) -> Option<CFStringRef> {
        let sym_addr = unsafe { libc::dlsym(libc::RTLD_DEFAULT, sym_cstr.as_ptr()) };
        if sym_addr.is_null() {
            return None;
        }
        let val = unsafe { *(sym_addr as *const CFStringRef) };
        if val.is_null() { None } else { Some(val) }
    }

    #[inline]
    fn cached_cfstring_symbol(cell: &OnceLock<Option<usize>>, sym_cstr: &CStr) -> Option<CFStringRef> {
        let addr = *cell.get_or_init(|| lookup_cfstring_symbol(sym_cstr).map(|p| p as usize));
        addr.map(|p| p as CFStringRef)
    }

    /// macOS 14.0+ `kCGImageSourceDecodeRequest`
    fn sym_decode_request() -> Option<CFStringRef> {
        static CELL: OnceLock<Option<usize>> = OnceLock::new();
        cached_cfstring_symbol(&CELL, c"kCGImageSourceDecodeRequest")
    }

    /// macOS 14.0+ `kCGImageSourceDecodeToHDR`
    fn sym_decode_to_hdr() -> Option<CFStringRef> {
        static CELL: OnceLock<Option<usize>> = OnceLock::new();
        cached_cfstring_symbol(&CELL, c"kCGImageSourceDecodeToHDR")
    }

    /// macOS 15.0+ `kCGImageAuxiliaryDataTypeISOGainMap`
    fn sym_aux_iso_gain_map() -> Option<CFStringRef> {
        static CELL: OnceLock<Option<usize>> = OnceLock::new();
        cached_cfstring_symbol(&CELL, c"kCGImageAuxiliaryDataTypeISOGainMap")
    }

    /// macOS 15.0+ `kCGImageDestinationEncodeRequest`
    fn sym_encode_request() -> Option<CFStringRef> {
        static CELL: OnceLock<Option<usize>> = OnceLock::new();
        cached_cfstring_symbol(&CELL, c"kCGImageDestinationEncodeRequest")
    }

    /// macOS 15.0+ `kCGImageDestinationEncodeToISOHDR`
    fn sym_encode_to_iso_hdr() -> Option<CFStringRef> {
        static CELL: OnceLock<Option<usize>> = OnceLock::new();
        cached_cfstring_symbol(&CELL, c"kCGImageDestinationEncodeToISOHDR")
    }

    /// macOS 15.0+ `kCGImageDestinationEncodeToISOGainmap`
    fn sym_encode_to_iso_gainmap() -> Option<CFStringRef> {
        static CELL: OnceLock<Option<usize>> = OnceLock::new();
        cached_cfstring_symbol(&CELL, c"kCGImageDestinationEncodeToISOGainmap")
    }

    fn source_has_gain_map(src: CGImageSourceRef, index: usize) -> bool {
        let hdr = CfOwned::new(unsafe {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                src,
                index,
                kCGImageAuxiliaryDataTypeHDRGainMap,
            ) as CFTypeRef
        });
        if hdr.is_some() {
            return true;
        }
        if let Some(iso_key) = sym_aux_iso_gain_map() {
            let iso = CfOwned::new(unsafe {
                CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, index, iso_key) as CFTypeRef
            });
            return iso.is_some();
        }
        false
    }

    fn extract_loop_count(container_props: Option<CFDictionaryRef>) -> i32 {
        let Some(props) = container_props else {
            return 0;
        };
        let pairs = unsafe {
            [
                (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFLoopCount),
                (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGLoopCount),
                (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSLoopCount),
                (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPLoopCount),
            ]
        };
        for (dict_key, loop_key) in pairs {
            let sub = unsafe { CFDictionaryGetValue(props, dict_key) };
            if !sub.is_null() {
                if let Some(lc) = dict_get_i32(sub, loop_key) {
                    return lc.max(0);
                }
            }
        }
        0
    }

    fn extract_frame_delay_sec(frame_props: Option<CFDictionaryRef>) -> f64 {
        let Some(props) = frame_props else {
            return 0.1;
        };
        let triples = unsafe {
            [
                (
                    kCGImagePropertyGIFDictionary,
                    kCGImagePropertyGIFUnclampedDelayTime,
                    kCGImagePropertyGIFDelayTime,
                ),
                (
                    kCGImagePropertyPNGDictionary,
                    kCGImagePropertyAPNGUnclampedDelayTime,
                    kCGImagePropertyAPNGDelayTime,
                ),
                (
                    kCGImagePropertyHEICSDictionary,
                    kCGImagePropertyHEICSUnclampedDelayTime,
                    kCGImagePropertyHEICSDelayTime,
                ),
                (
                    kCGImagePropertyWebPDictionary,
                    kCGImagePropertyWebPUnclampedDelayTime,
                    kCGImagePropertyWebPDelayTime,
                ),
            ]
        };
        for (dict_key, unclamped_key, clamped_key) in triples {
            let sub = unsafe { CFDictionaryGetValue(props, dict_key) };
            if !sub.is_null() {
                if let Some(d) = dict_get_f64(sub, unclamped_key) {
                    if d > 0.0 {
                        return d;
                    }
                }
                if let Some(d) = dict_get_f64(sub, clamped_key) {
                    if d > 0.0 {
                        return d;
                    }
                }
            }
        }
        0.1
    }

    /// Decode a single frame from `CGImageSource` with EXIF transform applied and optional HDR headroom.
    fn decode_frame(
        src: CGImageSourceRef,
        index: usize,
        orient: u16,
        decode_max_dim: i32,
        decode_hdr: bool,
    ) -> Option<CgImageOwned> {
        let opts = cf_mutable_dict(6)?;
        unsafe {
            CFDictionarySetValue(opts.as_ptr() as *mut c_void, kCGImageSourceShouldCache, kCFBooleanFalse);
            if decode_hdr {
                if let (Some(req_k), Some(hdr_v)) = (sym_decode_request(), sym_decode_to_hdr()) {
                    CFDictionarySetValue(opts.as_ptr() as *mut c_void, req_k, hdr_v);
                }
            }
        }
        let raw = if decode_max_dim > 0 {
            let max_num = cf_number_i32(decode_max_dim)?;
            unsafe {
                CFDictionarySetValue(
                    opts.as_ptr() as *mut c_void,
                    kCGImageSourceThumbnailMaxPixelSize,
                    max_num.as_ptr(),
                );
                CFDictionarySetValue(
                    opts.as_ptr() as *mut c_void,
                    kCGImageSourceCreateThumbnailFromImageAlways,
                    kCFBooleanTrue,
                );
                CFDictionarySetValue(
                    opts.as_ptr() as *mut c_void,
                    kCGImageSourceCreateThumbnailWithTransform,
                    kCFBooleanTrue,
                );
                let thumb = CGImageSourceCreateThumbnailAtIndex(src, index, opts.as_ptr());
                if !thumb.is_null() {
                    thumb
                } else {
                    CGImageSourceCreateImageAtIndex(src, index, opts.as_ptr())
                }
            }
        } else if orient > 1 {
            unsafe {
                CFDictionarySetValue(
                    opts.as_ptr() as *mut c_void,
                    kCGImageSourceCreateThumbnailFromImageAlways,
                    kCFBooleanTrue,
                );
                CFDictionarySetValue(
                    opts.as_ptr() as *mut c_void,
                    kCGImageSourceCreateThumbnailWithTransform,
                    kCFBooleanTrue,
                );
                let thumb = CGImageSourceCreateThumbnailAtIndex(src, index, opts.as_ptr());
                if !thumb.is_null() {
                    thumb
                } else {
                    CGImageSourceCreateImageAtIndex(src, index, opts.as_ptr())
                }
            }
        } else {
            unsafe { CGImageSourceCreateImageAtIndex(src, index, opts.as_ptr()) }
        };
        if raw.is_null() {
            None
        } else {
            Some(CgImageOwned(raw))
        }
    }

    enum RenderedBuffer {
        HighPrecision(CgImageOwned),
        Rgba8 { image: CgImageOwned, bytes: Vec<u8> },
    }

    /// Render `decoded` into `(dst_w, dst_h)` using a 3-tier precision cascade:
    /// 1. 16-bit float (`rgba16Float`) when `prefer_float16` (HDR / 10-bit HEIC / AVIF / extended gamut)
    /// 2. 16-bit integer (`rgba16`) preserving exact RGB ICC profile with zero 8-bit banding
    /// 3. 8-bit RGBA (`rgba8`) when `force_rgba8` (GIF/BMP/VP8L) or exotic ICC fallback.
    fn render_scaled_image(
        decoded: CGImageRef,
        dst_w: u32,
        dst_h: u32,
        opaque_fmt: bool,
        color_profile: &str,
        prefer_float16: bool,
        force_rgba8: bool,
    ) -> Result<RenderedBuffer, String> {
        let w_us = dst_w as usize;
        let h_us = dst_h as usize;
        let alpha_bits = if opaque_fmt {
            K_CG_IMAGE_ALPHA_NONE_SKIP_LAST
        } else {
            K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST
        };
        let rect = CGRect {
            origin: CGPoint { x: 0.0, y: 0.0 },
            size: CGSize {
                width: dst_w as f64,
                height: dst_h as f64,
            },
        };

        let pick_cs = |want_extended: bool| -> Option<CgColorSpaceOwned> {
            let raw_cs = unsafe {
                let chosen = match color_profile {
                    "p3" => {
                        if want_extended {
                            CGColorSpaceCreateWithName(kCGColorSpaceExtendedDisplayP3)
                        } else {
                            CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3)
                        }
                    }
                    "srgb" => {
                        if want_extended {
                            CGColorSpaceCreateWithName(kCGColorSpaceExtendedSRGB)
                        } else {
                            CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
                        }
                    }
                    _ => {
                        let src_cs = CGImageGetColorSpace(decoded);
                        if !src_cs.is_null() && CGColorSpaceGetModel(src_cs) == 1 {
                            if want_extended
                                && !CGColorSpaceUsesExtendedRange(src_cs)
                                && !CGColorSpaceUsesITUR_2100TF(src_cs)
                            {
                                CGColorSpaceCreateWithName(kCGColorSpaceExtendedDisplayP3)
                            } else {
                                CGColorSpaceRetain(src_cs)
                            }
                        } else if want_extended {
                            CGColorSpaceCreateWithName(kCGColorSpaceExtendedDisplayP3)
                        } else {
                            CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
                        }
                    }
                };
                if chosen.is_null() {
                    CGColorSpaceCreateDeviceRGB()
                } else {
                    chosen
                }
            };
            if raw_cs.is_null() {
                None
            } else {
                Some(CgColorSpaceOwned(raw_cs))
            }
        };

        // Tier 1: 16-bit float (`rgba16Float`) for HDR / 10-bit / extended range fidelity
        if !force_rgba8 && prefer_float16 {
            let row_bytes = w_us
                .checked_mul(8)
                .ok_or_else(|| "目标 16-bit float 行字节溢出".to_string())?;
            let buf_len = row_bytes
                .checked_mul(h_us)
                .ok_or_else(|| "目标 16-bit float 缓冲区溢出".to_string())?;
            if let Some(cs) = pick_cs(true) {
                let mut f16_buf = vec![0u8; buf_len];
                let bitmap_info =
                    alpha_bits | K_CG_BITMAP_FLOAT_COMPONENTS | K_CG_BITMAP_BYTE_ORDER_16_HOST;
                let raw_ctx = unsafe {
                    CGBitmapContextCreate(
                        f16_buf.as_mut_ptr() as *mut c_void,
                        w_us,
                        h_us,
                        16,
                        row_bytes,
                        cs.0,
                        bitmap_info,
                    )
                };
                if !raw_ctx.is_null() {
                    let ctx = CgContextOwned(raw_ctx);
                    unsafe {
                        CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
                        if opaque_fmt {
                            CGContextSetRGBFillColor(ctx.0, 1.0, 1.0, 1.0, 1.0);
                            CGContextFillRect(ctx.0, rect);
                        }
                        CGContextDrawImage(ctx.0, rect, decoded);
                    }
                    let raw_out = unsafe { CGBitmapContextCreateImage(ctx.0) };
                    if !raw_out.is_null() {
                        return Ok(RenderedBuffer::HighPrecision(CgImageOwned(raw_out)));
                    }
                }
            }
        }

        // Tier 2: 16-bit integer (`rgba16`) preserving exact RGB ICC profile with zero 8-bit banding
        if !force_rgba8 {
            let row_bytes = w_us
                .checked_mul(8)
                .ok_or_else(|| "目标 16-bit 行字节溢出".to_string())?;
            let buf_len = row_bytes
                .checked_mul(h_us)
                .ok_or_else(|| "目标 16-bit 缓冲区溢出".to_string())?;
            if let Some(cs) = pick_cs(false) {
                let mut u16_buf = vec![0u8; buf_len];
                let bitmap_info = alpha_bits | K_CG_BITMAP_BYTE_ORDER_16_HOST;
                let raw_ctx = unsafe {
                    CGBitmapContextCreate(
                        u16_buf.as_mut_ptr() as *mut c_void,
                        w_us,
                        h_us,
                        16,
                        row_bytes,
                        cs.0,
                        bitmap_info,
                    )
                };
                if !raw_ctx.is_null() {
                    let ctx = CgContextOwned(raw_ctx);
                    unsafe {
                        CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
                        if opaque_fmt {
                            CGContextSetRGBFillColor(ctx.0, 1.0, 1.0, 1.0, 1.0);
                            CGContextFillRect(ctx.0, rect);
                        }
                        CGContextDrawImage(ctx.0, rect, decoded);
                    }
                    let raw_out = unsafe { CGBitmapContextCreateImage(ctx.0) };
                    if !raw_out.is_null() {
                        return Ok(RenderedBuffer::HighPrecision(CgImageOwned(raw_out)));
                    }
                }
            }
        }

        // Tier 3: 8-bit RGBA (`rgba8`) for GIF / BMP / VP8L WebP / fallback
        let cs = pick_cs(false).ok_or_else(|| "无法创建目标色彩空间".to_string())?;
        let row_bytes = w_us
            .checked_mul(4)
            .ok_or_else(|| "目标图像行字节溢出".to_string())?;
        let buf_len = row_bytes
            .checked_mul(h_us)
            .ok_or_else(|| "目标图像缓冲区溢出".to_string())?;
        let mut rgba = vec![0u8; buf_len];
        let bitmap_info = alpha_bits | K_CG_BITMAP_BYTE_ORDER_32_BIG;
        let raw_ctx = unsafe {
            CGBitmapContextCreate(
                rgba.as_mut_ptr() as *mut c_void,
                w_us,
                h_us,
                8,
                row_bytes,
                cs.0,
                bitmap_info,
            )
        };
        if raw_ctx.is_null() {
            return Err("无法创建导出位图上下文".into());
        }
        let ctx = CgContextOwned(raw_ctx);
        unsafe {
            CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
            if opaque_fmt {
                CGContextSetRGBFillColor(ctx.0, 1.0, 1.0, 1.0, 1.0);
                CGContextFillRect(ctx.0, rect);
            }
            CGContextDrawImage(ctx.0, rect, decoded);
        }
        let raw_out = unsafe { CGBitmapContextCreateImage(ctx.0) };
        if raw_out.is_null() {
            return Err("无法从位图上下文生成 CGImage".into());
        }
        drop(ctx);
        Ok(RenderedBuffer::Rgba8 {
            image: CgImageOwned(raw_out),
            bytes: rgba,
        })
    }

    fn finalize_dest_bytes(dest: &CfOwned, cf_data: &CfOwned, uti_nul: &str) -> Result<Vec<u8>, String> {
        let ok = unsafe { CGImageDestinationFinalize(dest.as_ptr() as CGImageDestinationRef) };
        if ok == 0 {
            return Err(format!(
                "ImageIO 编码输出失败（{}）",
                uti_nul.trim_end_matches('\0')
            ));
        }
        let len = unsafe { CFDataGetLength(cf_data.as_ptr()) };
        if len <= 0 {
            return Err("ImageIO 编码输出为空".into());
        }
        let ptr = unsafe { CFDataGetBytePtr(cf_data.as_ptr()) };
        if ptr.is_null() {
            return Err("ImageIO 输出指针为空".into());
        }
        let slice = unsafe { std::slice::from_raw_parts(ptr, len as usize) };
        Ok(slice.to_vec())
    }

    /// Native Apple ImageIO path using `CGImageDestinationAddImageFromSource` +
    /// `kCGImageDestinationPreserveGainMap` (+ `kCGImageDestinationImageMaxPixelSize` on downscale)
    /// so HDR Gain Maps are preserved and proportionally scaled with full fidelity.
    fn try_transcode_preserving_gain_map(
        src: CGImageSourceRef,
        primary_idx: usize,
        uti_nul: &str,
        target_fmt: &str,
        src_max_dim: u32,
        dst_max_dim: u32,
        quality: u8,
        strip_metadata: bool,
    ) -> Option<Vec<u8>> {
        let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })?;
        let cf_uti = CfOwned::new(unsafe {
            CFStringCreateWithCString(
                std::ptr::null(),
                uti_nul.as_ptr() as *const i8,
                K_CF_STRING_ENCODING_UTF8,
            )
        })?;
        let dest = CfOwned::new(unsafe {
            CGImageDestinationCreateWithData(
                cf_data.as_ptr() as CFMutableDataRef,
                cf_uti.as_ptr(),
                1,
                std::ptr::null(),
            ) as CFTypeRef
        })?;
        let props = cf_mutable_dict(12)?;
        let q_num = cf_number_f64((quality.clamp(1, 100) as f64) / 100.0)?;
        let max_px_num = if dst_max_dim > 0 && dst_max_dim < src_max_dim {
            cf_number_i32(dst_max_dim as i32)
        } else {
            None
        };
        let depth_num = if matches!(target_fmt, "heic10" | "avif") {
            cf_number_i32(10)
        } else {
            None
        };

        unsafe {
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImageDestinationPreserveGainMap,
                kCFBooleanTrue,
            );
            if matches!(target_fmt, "jpeg" | "heic" | "heic10" | "avif") {
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImageDestinationLossyCompressionQuality,
                    q_num.as_ptr(),
                );
            }
            if let Some(ref mnum) = max_px_num {
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImageDestinationImageMaxPixelSize,
                    mnum.as_ptr(),
                );
            }
            if let Some(ref dnum) = depth_num {
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImagePropertyDepth,
                    dnum.as_ptr(),
                );
                if let (Some(req_k), Some(gm_v)) =
                    (sym_encode_request(), sym_encode_to_iso_gainmap())
                {
                    CFDictionarySetValue(props.as_ptr() as *mut c_void, req_k, gm_v);
                }
            }
            if strip_metadata {
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImageMetadataShouldExcludeGPS,
                    kCFBooleanTrue,
                );
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImageMetadataShouldExcludeXMP,
                    kCFBooleanTrue,
                );
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImagePropertyExifDictionary,
                    kCFNull,
                );
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImagePropertyGPSDictionary,
                    kCFNull,
                );
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImagePropertyIPTCDictionary,
                    kCFNull,
                );
                CFDictionarySetValue(
                    props.as_ptr() as *mut c_void,
                    kCGImagePropertyTIFFDictionary,
                    kCFNull,
                );
            }
            CGImageDestinationAddImageFromSource(
                dest.as_ptr() as CGImageDestinationRef,
                src,
                primary_idx,
                props.as_ptr(),
            );
        }
        finalize_dest_bytes(&dest, &cf_data, uti_nul).ok()
    }

    /// Multi-frame animated transcode/resize preserving every frame, delay time, and loop count
    /// for GIF, APNG (`png`), and HEICS (`heics`).
    #[allow(clippy::too_many_arguments)]
    fn transcode_animated_sequence(
        src: CGImageSourceRef,
        frame_count: usize,
        target_fmt: &str,
        uti_nul: &str,
        dst_w: u32,
        dst_h: u32,
        quality: u8,
        color_profile: &str,
        orient: u16,
    ) -> Result<Vec<u8>, String> {
        let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
            .ok_or_else(|| "无法分配动图输出 CFMutableData".to_string())?;
        let cf_uti = CfOwned::new(unsafe {
            CFStringCreateWithCString(
                std::ptr::null(),
                uti_nul.as_ptr() as *const i8,
                K_CF_STRING_ENCODING_UTF8,
            )
        })
        .ok_or_else(|| "无法构造动图目标 UTI".to_string())?;

        let dest = CfOwned::new(unsafe {
            CGImageDestinationCreateWithData(
                cf_data.as_ptr() as CFMutableDataRef,
                cf_uti.as_ptr(),
                frame_count,
                std::ptr::null(),
            ) as CFTypeRef
        })
        .ok_or_else(|| format!("系统 ImageIO 不支持动图编码 {}", uti_nul.trim_end_matches('\0')))?;

        let container_props = CfOwned::new(unsafe {
            CGImageSourceCopyProperties(src, std::ptr::null()) as CFTypeRef
        });
        let loop_count = extract_loop_count(container_props.as_ref().map(|p| p.as_ptr()));
        let (fmt_dict_key, loop_key, unclamped_key, delay_key) = unsafe {
            match target_fmt {
                "gif" => (
                    kCGImagePropertyGIFDictionary,
                    kCGImagePropertyGIFLoopCount,
                    kCGImagePropertyGIFUnclampedDelayTime,
                    kCGImagePropertyGIFDelayTime,
                ),
                "heics" => (
                    kCGImagePropertyHEICSDictionary,
                    kCGImagePropertyHEICSLoopCount,
                    kCGImagePropertyHEICSUnclampedDelayTime,
                    kCGImagePropertyHEICSDelayTime,
                ),
                _ => (
                    kCGImagePropertyPNGDictionary,
                    kCGImagePropertyAPNGLoopCount,
                    kCGImagePropertyAPNGUnclampedDelayTime,
                    kCGImagePropertyAPNGDelayTime,
                ),
            }
        };

        if let (Some(outer), Some(inner), Some(lc_num)) = (
            cf_mutable_dict(2),
            cf_mutable_dict(2),
            cf_number_i32(loop_count),
        ) {
            unsafe {
                CFDictionarySetValue(inner.as_ptr() as *mut c_void, loop_key, lc_num.as_ptr());
                CFDictionarySetValue(outer.as_ptr() as *mut c_void, fmt_dict_key, inner.as_ptr());
                CGImageDestinationSetProperties(
                    dest.as_ptr() as CGImageDestinationRef,
                    outer.as_ptr(),
                );
            }
        }

        let force_rgba8 = target_fmt == "gif";
        let q_num = if target_fmt == "heics" {
            cf_number_f64((quality.clamp(1, 100) as f64) / 100.0)
        } else {
            None
        };

        for idx in 0..frame_count {
            let fprops = CfOwned::new(unsafe {
                CGImageSourceCopyPropertiesAtIndex(src, idx, std::ptr::null()) as CFTypeRef
            });
            let delay_sec = extract_frame_delay_sec(fprops.as_ref().map(|p| p.as_ptr()));
            let frame_orient = fprops
                .as_ref()
                .and_then(|p| dict_get_i32(p.as_ptr(), unsafe { kCGImagePropertyOrientation }))
                .and_then(|v| u16::try_from(v).ok())
                .unwrap_or(orient);
            let decoded = decode_frame(src, idx, frame_orient, 0, false)
                .ok_or_else(|| format!("无法解码动图第 {idx} 帧"))?;
            let rendered = render_scaled_image(
                decoded.0,
                dst_w,
                dst_h,
                false,
                color_profile,
                false,
                force_rgba8,
            )?;
            let frame_cg = match &rendered {
                RenderedBuffer::HighPrecision(img) => img.0,
                RenderedBuffer::Rgba8 { image, .. } => image.0,
            };

            let outer_frame = cf_mutable_dict(3);
            let inner_delay = cf_mutable_dict(3);
            let d_num = cf_number_f64(delay_sec);
            let clamped_d = cf_number_f64(delay_sec.max(0.02));
            if let (Some(ref outer), Some(ref inner), Some(ref dn), Some(ref cdn)) =
                (&outer_frame, &inner_delay, &d_num, &clamped_d)
            {
                unsafe {
                    CFDictionarySetValue(inner.as_ptr() as *mut c_void, unclamped_key, dn.as_ptr());
                    CFDictionarySetValue(inner.as_ptr() as *mut c_void, delay_key, cdn.as_ptr());
                    CFDictionarySetValue(
                        outer.as_ptr() as *mut c_void,
                        fmt_dict_key,
                        inner.as_ptr(),
                    );
                    if let Some(ref qn) = q_num {
                        CFDictionarySetValue(
                            outer.as_ptr() as *mut c_void,
                            kCGImageDestinationLossyCompressionQuality,
                            qn.as_ptr(),
                        );
                    }
                    CGImageDestinationAddImage(
                        dest.as_ptr() as CGImageDestinationRef,
                        frame_cg,
                        outer.as_ptr(),
                    );
                }
            } else {
                unsafe {
                    CGImageDestinationAddImage(
                        dest.as_ptr() as CGImageDestinationRef,
                        frame_cg,
                        std::ptr::null(),
                    );
                }
            }
        }

        finalize_dest_bytes(&dest, &cf_data, uti_nul)
    }

    #[allow(clippy::too_many_arguments)]
    fn encode_cgimage_via_imageio(
        img: CGImageRef,
        uti_nul: &str,
        quality: Option<u8>,
        src_props: Option<CFDictionaryRef>,
        strip_metadata: bool,
        color_profile: &str,
        target_bit_depth: Option<i32>,
        hdr_encode_request: Option<CFStringRef>,
    ) -> Result<Vec<u8>, String> {
        let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
            .ok_or_else(|| "无法分配 CFMutableData".to_string())?;
        let cf_uti = CfOwned::new(unsafe {
            CFStringCreateWithCString(
                std::ptr::null(),
                uti_nul.as_ptr() as *const i8,
                K_CF_STRING_ENCODING_UTF8,
            )
        })
        .ok_or_else(|| "无法构造目标格式 UTI".to_string())?;

        let dest = CfOwned::new(unsafe {
            CGImageDestinationCreateWithData(
                cf_data.as_ptr() as CFMutableDataRef,
                cf_uti.as_ptr(),
                1,
                std::ptr::null(),
            ) as CFTypeRef
        })
        .ok_or_else(|| format!("系统 ImageIO 不支持编码格式 {}", uti_nul.trim_end_matches('\0')))?;

        let mdict = if !strip_metadata {
            if let Some(sp) = src_props {
                let mcopy = unsafe { CFDictionaryCreateMutableCopy(std::ptr::null(), 0, sp) };
                if !mcopy.is_null() {
                    unsafe {
                        // Pixels are already upright & resized; clear stale geometry/profile tags.
                        CFDictionaryRemoveValue(mcopy, kCGImagePropertyOrientation);
                        CFDictionaryRemoveValue(mcopy, kCGImagePropertyPixelWidth);
                        CFDictionaryRemoveValue(mcopy, kCGImagePropertyPixelHeight);
                        if color_profile != "preserve" {
                            CFDictionaryRemoveValue(mcopy, kCGImagePropertyProfileName);
                        }
                    }
                    CfOwned::new(mcopy as CFTypeRef)
                } else {
                    cf_mutable_dict(6)
                }
            } else {
                cf_mutable_dict(6)
            }
        } else {
            cf_mutable_dict(6)
        };

        let q_num_guard = quality.and_then(|q| cf_number_f64((q.clamp(1, 100) as f64) / 100.0));
        let depth_num_guard = target_bit_depth.and_then(cf_number_i32);

        if let Some(ref d) = mdict {
            let ptr = d.as_ptr() as *mut c_void;
            unsafe {
                if let Some(ref qn) = q_num_guard {
                    CFDictionarySetValue(
                        ptr,
                        kCGImageDestinationLossyCompressionQuality,
                        qn.as_ptr(),
                    );
                }
                if let Some(ref dn) = depth_num_guard {
                    CFDictionarySetValue(ptr, kCGImagePropertyDepth, dn.as_ptr());
                }
                if let Some(req) = hdr_encode_request {
                    if let Some(req_k) = sym_encode_request() {
                        CFDictionarySetValue(ptr, req_k, req);
                    }
                }
                if strip_metadata {
                    CFDictionarySetValue(ptr, kCGImageMetadataShouldExcludeGPS, kCFBooleanTrue);
                    CFDictionarySetValue(ptr, kCGImageMetadataShouldExcludeXMP, kCFBooleanTrue);
                }
            }
        }

        let props_ptr = mdict.as_ref().map(|d| d.as_ptr()).unwrap_or(std::ptr::null());
        unsafe {
            CGImageDestinationAddImage(dest.as_ptr() as CGImageDestinationRef, img, props_ptr);
        }
        finalize_dest_bytes(&dest, &cf_data, uti_nul)
    }

    pub(super) fn transcode_and_scale(
        src_path: &Path,
        target_fmt: &str,
        max_size: Option<u32>,
        quality: u8,
        strip_metadata: bool,
        color_profile: &str,
    ) -> Result<super::TranscodeOutput, String> {
        let bytes = src_path.as_os_str().as_bytes();
        if bytes.is_empty() {
            return Err("源文件路径为空".into());
        }
        let url = CfOwned::new(unsafe {
            CFURLCreateFromFileSystemRepresentation(
                std::ptr::null(),
                bytes.as_ptr(),
                bytes.len() as CFIndex,
                0,
            )
        })
        .ok_or_else(|| "无法创建源文件 CFURL".to_string())?;
        let src = CfOwned::new(unsafe {
            CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null())
        })
        .ok_or_else(|| format!("ImageIO 无法打开源文件：{}", src_path.display()))?;

        let total_frames = unsafe { CGImageSourceGetCount(src.as_ptr()) };
        let primary_idx = if total_frames > 1 {
            let idx = unsafe { CGImageSourceGetPrimaryImageIndex(src.as_ptr()) };
            if idx < total_frames { idx } else { 0 }
        } else {
            0
        };

        // Read visual dimensions (with EXIF orientation) and source metadata dictionary
        let mut src_w = 0u32;
        let mut src_h = 0u32;
        let mut orient = 1u16;
        let src_props = CfOwned::new(unsafe {
            CGImageSourceCopyPropertiesAtIndex(src.as_ptr(), primary_idx, std::ptr::null())
        });
        if let Some(ref props) = src_props {
            let pw = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyPixelWidth })
                .unwrap_or(0)
                .max(0) as u32;
            let ph = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyPixelHeight })
                .unwrap_or(0)
                .max(0) as u32;
            orient = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyOrientation })
                .and_then(|v| u16::try_from(v).ok())
                .unwrap_or(1);
            if matches!(orient, 5..=8) {
                src_w = ph;
                src_h = pw;
            } else {
                src_w = pw;
                src_h = ph;
            }
        }

        // Multi-frame animation path: preserve ALL frames, per-frame delays, and loop count
        // for GIF / APNG (`png`) / HEICS (`heics`).
        if total_frames > 1
            && total_frames <= super::MAX_ANIM_EXPORT_FRAMES
            && matches!(target_fmt, "gif" | "png" | "heics")
        {
            let first = decode_frame(src.as_ptr(), 0, orient, 0, false)
                .ok_or_else(|| format!("无法解码动图首帧：{}", src_path.display()))?;
            if src_w == 0 || src_h == 0 {
                src_w = unsafe { CGImageGetWidth(first.0) } as u32;
                src_h = unsafe { CGImageGetHeight(first.0) } as u32;
            }
            drop(first);
            let (dst_w, dst_h) = fit_dims(src_w, src_h, max_size);
            if dst_w > 0 && dst_h > 0 {
                if let Some(uti) = uti_for_format(target_fmt) {
                    let encoded = transcode_animated_sequence(
                        src.as_ptr(),
                        total_frames,
                        target_fmt,
                        uti,
                        dst_w,
                        dst_h,
                        quality,
                        color_profile,
                        orient,
                    )?;
                    return Ok(super::TranscodeOutput {
                        data: encoded,
                        src_dims: (src_w, src_h),
                        dst_dims: (dst_w, dst_h),
                        webp_vp8l_fallback: false,
                    });
                }
            }
        }

        let has_gain_map = source_has_gain_map(src.as_ptr(), primary_idx);

        // Native HDR Gain Map preservation path (macOS 15+ `kCGImageDestinationPreserveGainMap`
        // + proportional Gain Map scaling via `kCGImageDestinationImageMaxPixelSize`).
        if total_frames <= 1
            && has_gain_map
            && color_profile == "preserve"
            && matches!(target_fmt, "jpeg" | "heic" | "heic10" | "avif")
            && src_w > 0
            && src_h > 0
        {
            let (dst_w, dst_h) = fit_dims(src_w, src_h, max_size);
            if let Some(uti) = uti_for_format(target_fmt) {
                if let Some(encoded) = try_transcode_preserving_gain_map(
                    src.as_ptr(),
                    primary_idx,
                    uti,
                    target_fmt,
                    src_w.max(src_h),
                    dst_w.max(dst_h),
                    quality,
                    strip_metadata,
                ) {
                    return Ok(super::TranscodeOutput {
                        data: encoded,
                        src_dims: (src_w, src_h),
                        dst_dims: (dst_w, dst_h),
                        webp_vp8l_fallback: false,
                    });
                }
            }
        }

        // Decode with EXIF transform applied (+ HDR headroom when source is HDR / >8bpc).
        let preliminary_target = if src_w > 0 && src_h > 0 {
            fit_dims(src_w, src_h, max_size)
        } else {
            (0, 0)
        };
        let decode_max_dim: i32 = if preliminary_target.0 > 0 && preliminary_target.1 > 0 {
            preliminary_target.0.max(preliminary_target.1) as i32
        } else if let Some(m) = max_size {
            m as i32
        } else {
            0
        };
        let target_supports_hdr = matches!(target_fmt, "heic" | "heic10" | "avif" | "png" | "tiff" | "jpeg");
        let src_depth = src_props
            .as_ref()
            .and_then(|p| dict_get_i32(p.as_ptr(), unsafe { kCGImagePropertyDepth }))
            .unwrap_or(8);
        let decode_hdr = target_supports_hdr && (has_gain_map || src_depth > 8);

        let decoded = decode_frame(src.as_ptr(), primary_idx, orient, decode_max_dim, decode_hdr)
            .or_else(|| decode_frame(src.as_ptr(), primary_idx, orient, decode_max_dim, false))
            .ok_or_else(|| format!("无法解码源图片：{}", src_path.display()))?;

        let dec_w = unsafe { CGImageGetWidth(decoded.0) } as u32;
        let dec_h = unsafe { CGImageGetHeight(decoded.0) } as u32;
        if dec_w == 0 || dec_h == 0 {
            return Err("解码后的图片尺寸为 0".into());
        }
        if src_w == 0 || src_h == 0 {
            src_w = dec_w;
            src_h = dec_h;
        }
        let (dst_w, dst_h) = fit_dims(src_w, src_h, max_size);

        let dec_bpc = unsafe { CGImageGetBitsPerComponent(decoded.0) };
        let dec_is_hdr = unsafe {
            let scs = CGImageGetColorSpace(decoded.0);
            has_gain_map
                || (!scs.is_null()
                    && (CGColorSpaceUsesITUR_2100TF(scs) || CGColorSpaceUsesExtendedRange(scs)))
        };
        let prefer_float16 =
            dec_is_hdr || dec_bpc > 8 || src_depth > 8 || matches!(target_fmt, "heic10" | "avif");
        let opaque_fmt = matches!(target_fmt, "jpeg" | "bmp");
        let force_rgba8 = matches!(target_fmt, "webp" | "gif" | "bmp");

        let rendered = render_scaled_image(
            decoded.0,
            dst_w,
            dst_h,
            opaque_fmt,
            color_profile,
            prefer_float16,
            force_rgba8,
        )?;
        let sp_opt = src_props.as_ref().map(|p| p.as_ptr());

        if target_fmt == "webp" {
            let (out_img, mut rgba) = match rendered {
                RenderedBuffer::Rgba8 { image, bytes } => (image, bytes),
                RenderedBuffer::HighPrecision(_) => {
                    return Err("WebP 编码需要 8-bit RGBA 缓冲区".into());
                }
            };
            if let Some(uti) = uti_for_format("webp") {
                if let Ok(encoded) = encode_cgimage_via_imageio(
                    out_img.0,
                    uti,
                    Some(quality),
                    sp_opt,
                    strip_metadata,
                    color_profile,
                    None,
                    None,
                ) {
                    return Ok(super::TranscodeOutput {
                        data: encoded,
                        src_dims: (src_w, src_h),
                        dst_dims: (dst_w, dst_h),
                        webp_vp8l_fallback: false,
                    });
                }
            }
            drop(out_img);
            for px in rgba.chunks_exact_mut(4) {
                let a = px[3];
                if a > 0 && a < 255 {
                    let af = a as u32;
                    px[0] = ((px[0] as u32 * 255 + af / 2) / af).min(255) as u8;
                    px[1] = ((px[1] as u32 * 255 + af / 2) / af).min(255) as u8;
                    px[2] = ((px[2] as u32 * 255 + af / 2) / af).min(255) as u8;
                }
            }
            let encoded = encode_webp_lossless_rgba(&rgba, dst_w, dst_h)?;
            return Ok(super::TranscodeOutput {
                data: encoded,
                src_dims: (src_w, src_h),
                dst_dims: (dst_w, dst_h),
                webp_vp8l_fallback: true,
            });
        }

        let out_img = match rendered {
            RenderedBuffer::HighPrecision(img) => img,
            RenderedBuffer::Rgba8 { image, .. } => image,
        };
        let uti = uti_for_format(target_fmt)
            .ok_or_else(|| format!("不支持的目标编码格式：{target_fmt}"))?;
        let lossy_q = match target_fmt {
            "jpeg" | "heic" | "heic10" | "heics" | "avif" => Some(quality),
            _ => None,
        };
        let target_depth = match target_fmt {
            "heic10" | "avif" => Some(10),
            "heic" if dec_bpc > 8 || src_depth > 8 || dec_is_hdr => Some(10),
            _ => None,
        };

        // For HDR output into GainMap/ISO-HDR capable formats, try ISO GainMap -> ISO HDR -> standard encode.
        if dec_is_hdr && matches!(target_fmt, "heic" | "heic10" | "avif" | "jpeg") {
            let mut hdr_modes: Vec<Option<CFStringRef>> = Vec::with_capacity(3);
            if sym_encode_request().is_some() {
                if let Some(gm) = sym_encode_to_iso_gainmap() {
                    hdr_modes.push(Some(gm));
                }
                if let Some(iso) = sym_encode_to_iso_hdr() {
                    hdr_modes.push(Some(iso));
                }
            }
            hdr_modes.push(None);
            let mut last_err = String::new();
            for req in hdr_modes {
                match encode_cgimage_via_imageio(
                    out_img.0,
                    uti,
                    lossy_q,
                    sp_opt,
                    strip_metadata,
                    color_profile,
                    target_depth,
                    req,
                ) {
                    Ok(encoded) => {
                        return Ok(super::TranscodeOutput {
                            data: encoded,
                            src_dims: (src_w, src_h),
                            dst_dims: (dst_w, dst_h),
                            webp_vp8l_fallback: false,
                        });
                    }
                    Err(e) => last_err = e,
                }
            }
            return Err(last_err);
        }

        let encoded = encode_cgimage_via_imageio(
            out_img.0,
            uti,
            lossy_q,
            sp_opt,
            strip_metadata,
            color_profile,
            target_depth,
            None,
        )
        .or_else(|_| {
            // Graceful fallback if target encoder rejects explicit depth hint on 8-bit source
            encode_cgimage_via_imageio(
                out_img.0,
                uti,
                lossy_q,
                sp_opt,
                strip_metadata,
                color_profile,
                None,
                None,
            )
        })?;
        Ok(super::TranscodeOutput {
            data: encoded,
            src_dims: (src_w, src_h),
            dst_dims: (dst_w, dst_h),
            webp_vp8l_fallback: false,
        })
    }

    #[cfg(test)]
    pub(super) fn test_supports_destination_uti(uti_nul: &str) -> bool {
        let Some(cf_data) = CfOwned::new(unsafe {
            CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef
        }) else {
            return false;
        };
        let Some(cf_uti) = CfOwned::new(unsafe {
            CFStringCreateWithCString(
                std::ptr::null(),
                uti_nul.as_ptr() as *const i8,
                K_CF_STRING_ENCODING_UTF8,
            )
        }) else {
            return false;
        };
        CfOwned::new(unsafe {
            CGImageDestinationCreateWithData(
                cf_data.as_ptr() as CFMutableDataRef,
                cf_uti.as_ptr(),
                1,
                std::ptr::null(),
            ) as CFTypeRef
        })
        .is_some()
    }

    #[cfg(test)]
    pub(super) fn test_inspect_image(path: &Path) -> Option<(usize, usize, usize, usize)> {
        let pbytes = path.as_os_str().as_bytes();
        let url = CfOwned::new(unsafe {
            CFURLCreateFromFileSystemRepresentation(
                std::ptr::null(),
                pbytes.as_ptr(),
                pbytes.len() as CFIndex,
                0,
            )
        })?;
        let src = CfOwned::new(unsafe {
            CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null())
        })?;
        let count = unsafe { CGImageSourceGetCount(src.as_ptr()) };
        if count == 0 {
            return None;
        }
        let raw_img = unsafe {
            CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, std::ptr::null())
        };
        if raw_img.is_null() {
            return None;
        }
        let img = CgImageOwned(raw_img);
        let w = unsafe { CGImageGetWidth(img.0) };
        let h = unsafe { CGImageGetHeight(img.0) };
        let bpc = unsafe { CGImageGetBitsPerComponent(img.0) };
        Some((count, w, h, bpc))
    }

    #[cfg(test)]
    pub(super) fn test_write_animated_gif(dst: &Path, frame_paths: &[&Path]) -> Result<(), String> {
        let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
            .ok_or_else(|| "alloc data".to_string())?;
        let cf_uti = CfOwned::new(unsafe {
            CFStringCreateWithCString(
                std::ptr::null(),
                "com.compuserve.gif\0".as_ptr() as *const i8,
                K_CF_STRING_ENCODING_UTF8,
            )
        })
        .ok_or_else(|| "gif uti".to_string())?;
        let dest = CfOwned::new(unsafe {
            CGImageDestinationCreateWithData(
                cf_data.as_ptr() as CFMutableDataRef,
                cf_uti.as_ptr(),
                frame_paths.len(),
                std::ptr::null(),
            ) as CFTypeRef
        })
        .ok_or_else(|| "create gif dest".to_string())?;

        // Container loopCount = 0 (infinite)
        if let (Some(c_outer), Some(c_inner), Some(zero)) =
            (cf_mutable_dict(2), cf_mutable_dict(2), cf_number_i32(0))
        {
            unsafe {
                CFDictionarySetValue(
                    c_inner.as_ptr() as *mut c_void,
                    kCGImagePropertyGIFLoopCount,
                    zero.as_ptr(),
                );
                CFDictionarySetValue(
                    c_outer.as_ptr() as *mut c_void,
                    kCGImagePropertyGIFDictionary,
                    c_inner.as_ptr(),
                );
                CGImageDestinationSetProperties(
                    dest.as_ptr() as CGImageDestinationRef,
                    c_outer.as_ptr(),
                );
            }
        }

        for fp in frame_paths {
            let pbytes = fp.as_os_str().as_bytes();
            let url = CfOwned::new(unsafe {
                CFURLCreateFromFileSystemRepresentation(
                    std::ptr::null(),
                    pbytes.as_ptr(),
                    pbytes.len() as CFIndex,
                    0,
                )
            })
            .ok_or_else(|| "frame url".to_string())?;
            let src = CfOwned::new(unsafe {
                CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null())
            })
            .ok_or_else(|| "frame src".to_string())?;
            let raw_img = unsafe {
                CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, std::ptr::null())
            };
            if raw_img.is_null() {
                return Err("frame img".to_string());
            }
            let img = CgImageOwned(raw_img);
            if let (Some(f_outer), Some(f_inner), Some(dn)) =
                (cf_mutable_dict(2), cf_mutable_dict(2), cf_number_f64(0.08))
            {
                unsafe {
                    CFDictionarySetValue(
                        f_inner.as_ptr() as *mut c_void,
                        kCGImagePropertyGIFUnclampedDelayTime,
                        dn.as_ptr(),
                    );
                    CFDictionarySetValue(
                        f_inner.as_ptr() as *mut c_void,
                        kCGImagePropertyGIFDelayTime,
                        dn.as_ptr(),
                    );
                    CFDictionarySetValue(
                        f_outer.as_ptr() as *mut c_void,
                        kCGImagePropertyGIFDictionary,
                        f_inner.as_ptr(),
                    );
                    CGImageDestinationAddImage(
                        dest.as_ptr() as CGImageDestinationRef,
                        img.0,
                        f_outer.as_ptr(),
                    );
                }
            }
        }
        let bytes = finalize_dest_bytes(&dest, &cf_data, "com.compuserve.gif\0")?;
        std::fs::write(dst, bytes).map_err(|e| e.to_string())
    }
}

struct TranscodeOutput {
    data: Vec<u8>,
    src_dims: (u32, u32),
    dst_dims: (u32, u32),
    webp_vp8l_fallback: bool,
}

fn transcode_image_file_v2_ex(
    src_path: &Path,
    target_fmt: &str,
    max_size: Option<u32>,
    quality: Option<u8>,
    strip_metadata: bool,
    color_profile: &str,
) -> Result<TranscodeOutput, String> {
    let q = quality.unwrap_or_else(|| default_quality_for(target_fmt));
    #[cfg(target_os = "macos")]
    {
        macos_imageio_export::transcode_and_scale(
            src_path,
            target_fmt,
            max_size,
            q,
            strip_metadata,
            color_profile,
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (src_path, target_fmt, max_size, q, strip_metadata, color_profile);
        Err("当前非 macOS 平台未启用 ImageIO 转码，请使用 format=original 原样复制".into())
    }
}

/// Transcode and/or scale an image file into target format bytes (`jpeg`, `png`, `webp`, `heic`,
/// `tiff`, `bmp`, `gif`). Returns `(encoded_bytes, (src_w, src_h), (dst_w, dst_h))`.
pub fn transcode_image_file(
    src_path: &Path,
    target_fmt: &str,
    max_size: Option<u32>,
    quality: Option<u8>,
) -> Result<(Vec<u8>, (u32, u32), (u32, u32)), String> {
    transcode_image_file_v2(src_path, target_fmt, max_size, quality, false, "preserve")
}

pub fn transcode_image_file_v2(
    src_path: &Path,
    target_fmt: &str,
    max_size: Option<u32>,
    quality: Option<u8>,
    strip_metadata: bool,
    color_profile: &str,
) -> Result<(Vec<u8>, (u32, u32), (u32, u32)), String> {
    let out = transcode_image_file_v2_ex(
        src_path,
        target_fmt,
        max_size,
        quality,
        strip_metadata,
        color_profile,
    )?;
    Ok((out.data, out.src_dims, out.dst_dims))
}

/// Exclusively create a non-colliding file inside `dir` (never overwrites existing files).
fn create_unique_file(dir: &Path, root_out: &Path, base_name: &str) -> WResult<(File, PathBuf)> {
    let mut cand = base_name.to_string();
    let mut n = 0usize;
    loop {
        let dst = dir.join(&cand);
        if !path_is_inside(&dst, root_out) {
            return Err(WriteError::BadRequest(format!(
                "非法导出目标路径：{}",
                dst.display()
            )));
        }
        match OpenOptions::new().write(true).create_new(true).open(&dst) {
            Ok(f) => return Ok((f, dst)),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                n += 1;
                if n > MAX_COLLISION_SUFFIX {
                    return Err(WriteError::BadRequest(format!(
                        "目标目录同名文件过多（{base_name}）"
                    )));
                }
                if let Some((stem, ext)) = base_name.rsplit_once('.') {
                    cand = format!("{stem}-{n}.{ext}");
                } else {
                    cand = format!("{base_name}-{n}");
                }
            }
            Err(e) => return Err(WriteError::Io(e.to_string())),
        }
    }
}

fn opts_need_xform(opts: &ExportOptions) -> bool {
    opts.format != "original"
        || opts.max_size.is_some()
        || opts.strip_metadata
        || opts.color_profile != "preserve"
}

fn resolve_visible_record<'a>(
    l: &'a Library,
    iid: &str,
    mcp_context: bool,
) -> Option<&'a ItemRecord> {
    let &idx = l.id_to_idx.get(iid)?;
    let rec = &l.records[idx];
    if mcp_context && l.is_rec_mcp_hidden(rec) {
        return None;
    }
    Some(rec)
}

fn cloud_evicted_entry(rec: &ItemRecord, src: &Path) -> (Value, u64) {
    let bytes = rec
        .size
        .map(|s| s.max(0) as u64)
        .filter(|&b| b > 0)
        .unwrap_or_else(|| fs::symlink_metadata(src).map(|m| m.len()).unwrap_or(0));
    (
        json!({
            "id": rec.id,
            "path": src.to_string_lossy().into_owned(),
            "bytes": bytes,
        }),
        bytes,
    )
}

fn format_export_filename(rec: &ItemRecord, seq_1based: usize, eff_fmt: &str, tpl: Option<&str>) -> String {
    let safe_stem = render_export_stem(rec, seq_1based, tpl);
    let dst_ext = target_ext_for(eff_fmt, &rec.ext);
    if dst_ext.is_empty() {
        safe_stem
    } else {
        format!("{safe_stem}.{dst_ext}")
    }
}

/// Non-materializing preflight scan of export target IDs to identify cloud-evicted
/// (`SF_DATALESS` or `.icloud` placeholder) source files so Swift can hydrate with progress
/// before executing the actual export.
pub fn preflight_export_dataless(
    l: &Library,
    ids: &[String],
    mcp_context: bool,
) -> (Vec<Value>, u64) {
    let mut seen: HashSet<&str> = HashSet::new();
    let mut dataless_items: Vec<Value> = Vec::new();
    let mut dataless_bytes: u64 = 0;
    for iid in ids {
        if !seen.insert(iid.as_str()) {
            continue;
        }
        let Some(rec) = resolve_visible_record(l, iid, mcp_context) else {
            continue;
        };
        let Some(ref src) = rec.original else {
            continue;
        };
        if trove_core::platform::is_cloud_evicted_path(src) {
            let (entry, bytes) = cloud_evicted_entry(rec, src);
            dataless_bytes = dataless_bytes.saturating_add(bytes);
            dataless_items.push(entry);
        }
    }
    (dataless_items, dataless_bytes)
}

/// Build dry-run preview lines for `export.transform`.
pub fn preview_export_transform(
    lib_path: &Path,
    loaded_lib: Option<&Library>,
    opts: &ExportOptions,
    mcp_context: bool,
) -> WResult<Vec<String>> {
    let owned;
    let l = match loaded_lib {
        Some(existing) => existing,
        None => {
            owned = Library::open_auto(lib_path, None, None).map_err(WriteError::Io)?;
            &owned
        }
    };
    let mut head = format!(
        "导出 {} 个条目到 {}（格式 {}",
        opts.ids.len(),
        opts.out_dir.display(),
        opts.format
    );
    if let Some(m) = opts.max_size {
        head.push_str(&format!("，最长边上限 {m}px"));
    }
    if let Some(q) = opts.quality {
        if matches!(
            opts.format.as_str(),
            "jpeg" | "heic" | "heic10" | "heics" | "avif" | "webp"
        ) {
            head.push_str(&format!("，质量 {q}"));
        }
    }
    if opts.preserve_folders {
        head.push_str("，保留文件夹层级");
    }
    if opts.strip_metadata {
        head.push_str("，剥离 EXIF/GPS/AI 元数据");
    }
    if opts.color_profile != "preserve" {
        head.push_str(&format!("，色彩空间 {}", opts.color_profile));
    }
    head.push('）');
    let mut lines = vec![head];
    let need_xform = opts_need_xform(opts);
    for (seq_idx, iid) in opts.ids.iter().enumerate() {
        let Some(rec) = resolve_visible_record(l, iid, mcp_context) else {
            lines.push(format!("{iid} 不在库中，导出时跳过"));
            continue;
        };
        if rec.is_virtual() {
            if let Some(ref mtx) = l.store {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if let Ok(Some(payload)) = guard.load_asset_payload(&rec.id) {
                    let lang = rec.domain_meta.as_deref().and_then(|d| d.code_lang.as_deref());
                    let stem =
                        render_export_stem(rec, seq_idx + 1, opts.filename_template.as_deref());
                    let fnames = crate::virtual_ops::preview_materialized_filenames(
                        &stem,
                        &payload.payload_kind,
                        lang,
                    );
                    lines.push(format!(
                        "{iid}「{}」→ {}（虚拟资产物化导出）",
                        rec.name,
                        fnames.join(" + ")
                    ));
                    continue;
                }
            }
            lines.push(format!("{iid}「{}」缺少虚拟载荷，跳过", rec.name));
            continue;
        }
        let Some(ref src) = rec.original else {
            lines.push(format!("{iid}「{}」缺少原文件，跳过", rec.name));
            continue;
        };
        let dst_name =
            format_export_filename(rec, seq_idx + 1, &opts.format, opts.filename_template.as_deref());
        if trove_core::platform::is_cloud_evicted_path(src) {
            lines.push(format!(
                "{iid}「{}」→ {dst_name}（仅在 iCloud 云端，导出前需先下载）",
                rec.name
            ));
            continue;
        }
        if need_xform {
            let (sw, sh) = (
                rec.width.unwrap_or(0.0).max(0.0) as u32,
                rec.height.unwrap_or(0.0).max(0.0) as u32,
            );
            let (sw, sh) = if sw > 0 && sh > 0 {
                (sw, sh)
            } else {
                image_dims_stdlib(src)
            };
            let (dw, dh) = fit_dims(sw, sh, opts.max_size);
            lines.push(format!(
                "{iid}「{}」→ {dst_name}（转码/缩放 {sw}×{sh} → {dw}×{dh}）",
                rec.name
            ));
        } else {
            lines.push(format!("{iid}「{}」→ {dst_name}（原样复制）", rec.name));
        }
    }
    Ok(lines)
}

struct PreparedExportJob<'a> {
    rec: &'a ItemRecord,
    src: PathBuf,
    target_dir: PathBuf,
    base_name: String,
    recode_fmt: Option<String>,
}

/// Execute `export.transform`: fast copy for `original` without resize, or parallel ImageIO/VP8L
/// transcode + resize for `jpeg` / `png` / `webp` / `heic` (or `original` with `max_size`).
pub fn execute_export_transform(
    lib_path: &Path,
    loaded_lib: Option<&Library>,
    opts: &ExportOptions,
    mcp_context: bool,
) -> WResult<Value> {
    if !opts.force {
        return Err(WriteError::BadRequest(
            "export.transform：真跑需要显式 force=True".into(),
        ));
    }
    let owned;
    let l = match loaded_lib {
        Some(existing) => existing,
        None => {
            owned = Library::open_auto(lib_path, None, None).map_err(WriteError::Io)?;
            &owned
        }
    };

    let mut folder_rel_map: HashMap<String, PathBuf> = HashMap::new();
    if opts.preserve_folders {
        build_folder_rel_paths(&l.folders, &[], &mut folder_rel_map);
    }

    let need_xform = opts_need_xform(opts);
    let mut seen_ids: HashSet<&str> = HashSet::new();
    let mut jobs: Vec<PreparedExportJob<'_>> = Vec::with_capacity(opts.ids.len());
    let mut skipped = 0usize;
    let mut failed = 0usize;
    let mut errors: Vec<Value> = Vec::new();
    let mut notes: Vec<String> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    let mut dataless_items: Vec<Value> = Vec::new();
    let mut dataless_bytes: u64 = 0;
    let mut exported = 0usize;
    let mut total_bytes = 0u64;
    let mut files: Vec<String> = Vec::new();
    let mut item_details: Vec<Value> = Vec::new();
    let mut seq_counter = 0usize;

    for iid in &opts.ids {
        if !seen_ids.insert(iid.as_str()) {
            continue;
        }
        let Some(rec) = resolve_visible_record(l, iid, mcp_context) else {
            skipped += 1;
            continue;
        };
        seq_counter += 1;
        let target_dir = if opts.preserve_folders {
            let mut dir = opts.out_dir.clone();
            if let Some(rel) = rec
                .folders
                .iter()
                .find_map(|fid| folder_rel_map.get(fid))
            {
                let cand_dir = opts.out_dir.join(rel);
                if path_is_inside(&cand_dir, &opts.out_dir) {
                    dir = cand_dir;
                }
            }
            dir
        } else {
            opts.out_dir.clone()
        };
        if rec.is_virtual() {
            if let Some(ref mtx) = l.store {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if let Ok(Some(payload)) = guard.load_asset_payload(&rec.id) {
                    let lang = rec.domain_meta.as_deref().and_then(|d| d.code_lang.as_deref());
                    let stem =
                        render_export_stem(rec, seq_counter, opts.filename_template.as_deref());
                    match crate::virtual_ops::materialize_payload_to_dir_with_stem(
                        &rec.name,
                        Some(&stem),
                        rec.url.as_str(),
                        &rec.tags,
                        &payload,
                        lang,
                        &target_dir,
                    ) {
                        Ok(paths) => {
                            for dst in paths {
                                let sz = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
                                let dst_str = dst.to_string_lossy().into_owned();
                                exported += 1;
                                total_bytes = total_bytes.saturating_add(sz);
                                files.push(dst_str.clone());
                                item_details.push(json!({
                                    "id": rec.id,
                                    "name": rec.name,
                                    "target": dst_str,
                                    "bytes": sz,
                                    "mode": "virtual_materialize",
                                    "src_w": 0,
                                    "src_h": 0,
                                    "dst_w": 0,
                                    "dst_h": 0,
                                }));
                            }
                        }
                        Err(e) => {
                            failed += 1;
                            errors.push(json!({"id": rec.id, "error": e.to_string()}));
                        }
                    }
                    continue;
                }
            }
            skipped += 1;
            continue;
        }
        let Some(ref src) = rec.original else {
            skipped += 1;
            continue;
        };
        if trove_core::platform::is_cloud_evicted_path(src) {
            let (entry, bytes) = cloud_evicted_entry(rec, src);
            dataless_bytes = dataless_bytes.saturating_add(bytes);
            dataless_items.push(entry);
            skipped += 1;
            continue;
        }
        if !src.is_file() {
            skipped += 1;
            continue;
        }

        let recode_fmt = if !need_xform {
            None
        } else if opts.format != "original" {
            Some(opts.format.clone())
        } else {
            match recode_format_for_original(&rec.ext) {
                Some(f) => Some(f.to_string()),
                None if !opts.keep_original_format_on_resize => Some("jpeg".to_string()),
                None => {
                    failed += 1;
                    errors.push(json!({
                        "id": rec.id,
                        "error": format!("原格式 {} 不支持缩放重编码，请显式指定 format 或设置 keep_original_format_on_resize=false", rec.ext),
                    }));
                    continue;
                }
            }
        };

        let eff_fmt = recode_fmt.as_deref().unwrap_or("original");
        let base_name =
            format_export_filename(rec, seq_counter, eff_fmt, opts.filename_template.as_deref());

        jobs.push(PreparedExportJob {
            rec,
            src: src.clone(),
            target_dir,
            base_name,
            recode_fmt,
        });
    }

    // Parallel transcode phase for jobs that require image decoding/encoding (keeps file writes deterministic).
    let xform_indices: Vec<usize> = jobs
        .iter()
        .enumerate()
        .filter_map(|(i, j)| j.recode_fmt.as_ref().map(|_| i))
        .collect();
    let mut rendered: HashMap<usize, Result<TranscodeOutput, String>> =
        HashMap::with_capacity(xform_indices.len());

    let strip_metadata = opts.strip_metadata;
    let color_profile = opts.color_profile.as_str();

    if xform_indices.len() >= 4 {
        let workers = std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(2)
            .clamp(2, 4)
            .min(xform_indices.len());
        let chunk_sz = xform_indices.len().div_ceil(workers);
        let jobs_ref = &jobs;
        let max_size = opts.max_size;
        let quality = opts.quality;
        let mut results_all: Vec<(usize, Result<TranscodeOutput, String>)> =
            Vec::with_capacity(xform_indices.len());
        std::thread::scope(|s| {
            let mut handles = Vec::with_capacity(workers);
            for chunk in xform_indices.chunks(chunk_sz) {
                handles.push(s.spawn(move || {
                    let mut local = Vec::with_capacity(chunk.len());
                    for &i in chunk {
                        let job = &jobs_ref[i];
                        let fmt = job.recode_fmt.as_deref().unwrap();
                        local.push((
                            i,
                            transcode_image_file_v2_ex(
                                &job.src,
                                fmt,
                                max_size,
                                quality,
                                strip_metadata,
                                color_profile,
                            ),
                        ));
                    }
                    local
                }));
            }
            for h in handles {
                if let Ok(local) = h.join() {
                    results_all.extend(local);
                }
            }
        });
        for (i, r) in results_all {
            rendered.insert(i, r);
        }
    } else {
        for &i in &xform_indices {
            let job = &jobs[i];
            let fmt = job.recode_fmt.as_deref().unwrap();
            rendered.insert(
                i,
                transcode_image_file_v2_ex(
                    &job.src,
                    fmt,
                    opts.max_size,
                    opts.quality,
                    strip_metadata,
                    color_profile,
                ),
            );
        }
    }

    files.reserve(jobs.len());
    item_details.reserve(jobs.len());
    let mut webp_vp8l_fallback_count = 0usize;

    for (i, job) in jobs.iter().enumerate() {
        if job.target_dir != opts.out_dir {
            if let Err(e) = fs::create_dir_all(&job.target_dir) {
                failed += 1;
                errors.push(json!({"id": job.rec.id, "error": e.to_string()}));
                continue;
            }
        }
        if let Some(ref fmt) = job.recode_fmt {
            match rendered.remove(&i).unwrap() {
                Ok(out) => {
                    let (sw, sh) = out.src_dims;
                    let (dw, dh) = out.dst_dims;
                    if out.webp_vp8l_fallback {
                        webp_vp8l_fallback_count += 1;
                    }
                    let data = out.data;
                    match create_unique_file(&job.target_dir, &opts.out_dir, &job.base_name) {
                        Ok((mut f, dst)) => {
                            if let Err(e) = f.write_all(&data) {
                                let _ = fs::remove_file(&dst);
                                failed += 1;
                                errors.push(json!({"id": job.rec.id, "error": e.to_string()}));
                                continue;
                            }
                            let sz = data.len() as u64;
                            exported += 1;
                            total_bytes += sz;
                            let dst_str = dst.to_string_lossy().into_owned();
                            files.push(dst_str.clone());
                            item_details.push(json!({
                                "id": job.rec.id,
                                "name": job.rec.name,
                                "target": dst_str,
                                "bytes": sz,
                                "mode": fmt,
                                "src_w": sw,
                                "src_h": sh,
                                "dst_w": dw,
                                "dst_h": dh,
                            }));
                        }
                        Err(e) => {
                            failed += 1;
                            errors.push(json!({"id": job.rec.id, "error": e.to_string()}));
                        }
                    }
                }
                Err(reason) => {
                    failed += 1;
                    errors.push(json!({"id": job.rec.id, "error": reason}));
                }
            }
        } else {
            // Fast path: original file byte copy (zero re-encode)
            match create_unique_file(&job.target_dir, &opts.out_dir, &job.base_name) {
                Ok((mut df, dst)) => {
                    let copy_res = File::open(&job.src).and_then(|mut sf| io::copy(&mut sf, &mut df));
                    match copy_res {
                        Ok(sz) => {
                            exported += 1;
                            total_bytes += sz;
                            let dst_str = dst.to_string_lossy().into_owned();
                            let w = job.rec.width.unwrap_or(0.0).max(0.0) as u32;
                            let h = job.rec.height.unwrap_or(0.0).max(0.0) as u32;
                            files.push(dst_str.clone());
                            item_details.push(json!({
                                "id": job.rec.id,
                                "name": job.rec.name,
                                "target": dst_str,
                                "bytes": sz,
                                "mode": "original",
                                "src_w": w,
                                "src_h": h,
                                "dst_w": w,
                                "dst_h": h,
                            }));
                        }
                        Err(e) => {
                            let _ = fs::remove_file(&dst);
                            failed += 1;
                            errors.push(json!({"id": job.rec.id, "error": e.to_string()}));
                        }
                    }
                }
                Err(e) => {
                    failed += 1;
                    errors.push(json!({"id": job.rec.id, "error": e.to_string()}));
                }
            }
        }
        // Export companion members for Compound assets alongside the primary file without silent drops.
        if job.rec.effective_representation() == trove_types::AssetRepresentation::Compound {
            if let Some(ref mtx) = l.store {
                let members = {
                    let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    guard.load_asset_members(&job.rec.id).unwrap_or_default()
                };
                for mem in members {
                    if mem.is_primary || mem.rel_path.trim().is_empty() {
                        continue;
                    }
                    if mem.is_missing {
                        warnings.push(format!(
                            "复合资产 {} 的伴随成员 {}（{}）标记为缺失，已跳过",
                            job.rec.id, mem.id, mem.role
                        ));
                        continue;
                    }
                    let rel_clean = mem.rel_path.trim_start_matches('/');
                    let has_parent_traversal = Path::new(rel_clean)
                        .components()
                        .any(|c| matches!(c, std::path::Component::ParentDir | std::path::Component::RootDir));
                    let (m_root, m_src) = if mem.root_id == "managed" {
                        let base = l.path.join("media");
                        let src = base.join(rel_clean);
                        (base, src)
                    } else if let Some(ip_root) = l.in_place_roots.get(&mem.root_id) {
                        (ip_root.clone(), ip_root.join(rel_clean))
                    } else {
                        (l.path.clone(), l.path.join(rel_clean))
                    };
                    if has_parent_traversal
                        || !trove_core::platform::path_is_inside(&m_src, &m_root)
                    {
                        failed += 1;
                        errors.push(json!({
                            "id": job.rec.id,
                            "memberId": mem.id,
                            "error": format!("伴随成员路径越界，已拒绝导出：{}", mem.rel_path),
                        }));
                        continue;
                    }
                    if trove_core::platform::is_cloud_evicted_path(&m_src) {
                        let m_bytes = fs::symlink_metadata(&m_src).map(|m| m.len()).unwrap_or(0);
                        dataless_bytes = dataless_bytes.saturating_add(m_bytes);
                        dataless_items.push(json!({
                            "id": mem.id,
                            "parentId": job.rec.id,
                            "path": m_src.to_string_lossy().into_owned(),
                            "bytes": m_bytes,
                        }));
                        continue;
                    }
                    if !m_src.is_file() {
                        warnings.push(format!(
                            "复合资产 {} 的伴随成员文件不存在：{}",
                            job.rec.id,
                            m_src.display()
                        ));
                        continue;
                    }
                    let raw_fname = m_src
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("member");
                    let clean_fname = if mem.root_id == "managed" {
                        let prefix = format!("{}__", mem.id);
                        raw_fname.strip_prefix(&prefix).unwrap_or(raw_fname)
                    } else {
                        raw_fname
                    };
                    match create_unique_file(&job.target_dir, &opts.out_dir, clean_fname) {
                        Ok((mut df, dst)) => {
                            match File::open(&m_src).and_then(|mut sf| io::copy(&mut sf, &mut df)) {
                                Ok(sz) => {
                                    total_bytes = total_bytes.saturating_add(sz);
                                    files.push(dst.to_string_lossy().into_owned());
                                }
                                Err(e) => {
                                    let _ = fs::remove_file(&dst);
                                    failed += 1;
                                    errors.push(json!({
                                        "id": job.rec.id,
                                        "memberId": mem.id,
                                        "error": format!("伴随成员复制失败：{e}"),
                                    }));
                                }
                            }
                        }
                        Err(e) => {
                            failed += 1;
                            errors.push(json!({
                                "id": job.rec.id,
                                "memberId": mem.id,
                                "error": format!("伴随成员目标文件创建失败：{e}"),
                            }));
                        }
                    }
                }
            }
        }
    }

    if webp_vp8l_fallback_count > 0 {
        let msg = format!(
            "macOS ImageIO 未内置 WebP 编码器，{webp_vp8l_fallback_count} 张图片已自动回退为无损 VP8L WebP 编码（lossless VP8L fallback）"
        );
        warnings.push(msg);
    }
    if opts.quality.is_some() && opts.format == "png" {
        notes.push("PNG 为无损格式，quality 参数被忽略".into());
    }
    if !dataless_items.is_empty() {
        notes.push(format!(
            "{} 条条目仅在 iCloud 云端（共 {} 字节），需先下载后再导出",
            dataless_items.len(),
            dataless_bytes
        ));
    }
    if skipped > 0 {
        notes.push(format!("{skipped} 条条目缺失或不可访问，已跳过"));
    }
    if failed > 0 {
        notes.push(format!("{failed} 条导出失败（见 errors）"));
    }

    Ok(json!({
        "exported": exported,
        "failed": failed,
        "skipped": skipped,
        "bytes": total_bytes,
        "out_dir": opts.out_dir.to_string_lossy().into_owned(),
        "files": files,
        "items": item_details,
        "errors": errors,
        "notes": notes,
        "warnings": warnings,
        "datalessItems": dataless_items,
        "datalessBytes": dataless_bytes,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!(
            "trove_export_{name}_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn build_test_bmp(w: u32, h: u32) -> Vec<u8> {
        let row_stride = ((w as usize * 3) + 3) & !3;
        let px_bytes = row_stride * h as usize;
        let file_size = 54 + px_bytes;
        let mut out = Vec::with_capacity(file_size);
        out.extend_from_slice(b"BM");
        out.extend_from_slice(&(file_size as u32).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&54u32.to_le_bytes());
        out.extend_from_slice(&40u32.to_le_bytes());
        out.extend_from_slice(&(w as i32).to_le_bytes());
        out.extend_from_slice(&(h as i32).to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&24u16.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&(px_bytes as u32).to_le_bytes());
        out.extend_from_slice(&[0u8; 16]);
        let mut row = vec![0u8; row_stride];
        for y in 0..h as usize {
            for x in 0..w as usize {
                row[x * 3] = ((x * 255) / (w as usize).max(1)) as u8;
                row[x * 3 + 1] = ((y * 255) / (h as usize).max(1)) as u8;
                row[x * 3 + 2] = 180;
            }
            out.extend_from_slice(&row);
        }
        out
    }

    #[test]
    fn export_transcode_jpeg_png_webp_heic_resize_headers_and_preserve_folders() {
        let base = temp_dir("transcode");
        let lib_dir = base.join("ExportStudio.trovelib");
        let out_dir = base.join("out");
        fs::create_dir_all(&out_dir).unwrap();

        let src_bmp = base.join("landscape_240x120.bmp");
        fs::write(&src_bmp, build_test_bmp(240, 120)).unwrap();

        let _store = trove_store::Store::create_managed(&lib_dir, "ExportStudio").unwrap();
        let f_parent = crate::run_action(
            "folder.create",
            &lib_dir,
            Some(json!({"name": "Campaign"}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let f_parent_id = f_parent["result"]["id"].as_str().unwrap().to_string();
        let f_child = crate::run_action(
            "folder.create",
            &lib_dir,
            Some(json!({"name": "Social", "parent_id": f_parent_id}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let f_child_id = f_child["result"]["id"].as_str().unwrap().to_string();

        let imp = crate::run_action(
            "import.files",
            &lib_dir,
            Some(
                json!({
                    "paths": [src_bmp.to_string_lossy()],
                    "folder_id": f_child_id
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        let iid = imp["ids"][0].as_str().unwrap().to_string();
        let loaded = Library::open(&lib_dir, None).unwrap();

        // 1. JPEG resize to max_size=64 + quality=85 -> verify SOI 0xFFD8 + exact 64x32 dims!
        let r_jpg = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&iid],
                    "format": "jpeg",
                    "max_size": 64,
                    "quality": 85,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_jpg["exported"], json!(1), "{r_jpg}");
        let jpg_path = PathBuf::from(r_jpg["files"][0].as_str().unwrap());
        assert_eq!(jpg_path.extension().and_then(|s| s.to_str()), Some("jpg"));
        let jpg_bytes = fs::read(&jpg_path).unwrap();
        assert!(jpg_bytes.starts_with(&[0xFF, 0xD8, 0xFF]), "invalid JPEG magic");
        assert_eq!(image_dims_stdlib(&jpg_path), (64, 32));
        assert_eq!(r_jpg["items"][0]["dst_w"], json!(64));
        assert_eq!(r_jpg["items"][0]["dst_h"], json!(32));

        // 2. PNG resize to max_size=80 -> verify PNG magic + exact 80x40 dims!
        let r_png = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&iid],
                    "format": "png",
                    "max_size": 80,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_png["exported"], json!(1), "{r_png}");
        let png_path = PathBuf::from(r_png["files"][0].as_str().unwrap());
        let png_bytes = fs::read(&png_path).unwrap();
        assert!(png_bytes.starts_with(b"\x89PNG\r\n\x1a\n"), "invalid PNG magic");
        assert_eq!(image_dims_stdlib(&png_path), (80, 40));

        // 3. WebP resize to max_size=64 -> verify RIFF..WEBPVP8L magic + exact 64x32 + decodable by ImageIO/dhash!
        let r_webp = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&iid],
                    "format": "webp",
                    "max_size": 64,
                    "quality": 85,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_webp["exported"], json!(1), "{r_webp}");
        let webp_path = PathBuf::from(r_webp["files"][0].as_str().unwrap());
        let webp_bytes = fs::read(&webp_path).unwrap();
        assert!(
            webp_bytes.len() > 20 && &webp_bytes[0..4] == b"RIFF" && &webp_bytes[8..12] == b"WEBP",
            "invalid WebP RIFF magic"
        );
        assert_eq!(image_dims_stdlib(&webp_path), (64, 32));
        // Round-trip decode our generated WebP through macOS ImageIO (`dhash_file`)!
        assert!(
            trove_core::phash::dhash_file(&webp_path).is_some(),
            "generated WebP must decode cleanly through ImageIO"
        );

        // 4. HEIC resize to max_size=64 with preserve_folders=true -> verify ISOBMFF ftyp + Campaign/Social subdir!
        let r_heic = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&iid],
                    "format": "heic",
                    "max_size": 64,
                    "quality": 85,
                    "preserve_folders": true,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_heic["exported"], json!(1), "{r_heic}");
        let heic_path = PathBuf::from(r_heic["files"][0].as_str().unwrap());
        let out_canon = fs::canonicalize(&out_dir).unwrap();
        assert!(
            heic_path.starts_with(out_canon.join("Campaign").join("Social")),
            "expected preserved folder hierarchy: {heic_path:?}"
        );
        let heic_bytes = fs::read(&heic_path).unwrap();
        assert!(heic_bytes.len() > 12 && &heic_bytes[4..8] == b"ftyp", "invalid HEIC ftyp magic");
        assert_eq!(image_dims_stdlib(&heic_path), (64, 32));

        // 5. Out-dir inside library is refused
        let bad = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": lib_dir.join("media").to_string_lossy(),
                    "ids": [&iid],
                    "format": "png",
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        );
        assert!(bad.is_err());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v080_vp8l_real_compression_and_export_v2_options() {
        let base = temp_dir("vp8l_v2");
        // 1. Test real VP8L compression on 128x128 RGBA image (UI panels + gradient + transparency)
        let w = 128u32;
        let h = 128u32;
        let mut rgba = vec![0u8; (w * h * 4) as usize];
        for y in 0..h as usize {
            for x in 0..w as usize {
                let off = (y * w as usize + x) * 4;
                if y < 64 {
                    // Solid + striped UI card area -> strong LZ77 & color-cache compression
                    let stripe = if (x / 16) % 2 == 0 { 40 } else { 220 };
                    rgba[off] = stripe;
                    rgba[off + 1] = stripe.wrapping_add(10);
                    rgba[off + 2] = stripe.wrapping_add(20);
                    rgba[off + 3] = 255;
                } else {
                    // Smooth gradient with alpha -> strong Subtract-Green + Huffman compression
                    rgba[off] = ((x * 2) & 0xFF) as u8;
                    rgba[off + 1] = ((x * 2 + 4) & 0xFF) as u8;
                    rgba[off + 2] = ((y * 2) & 0xFF) as u8;
                    rgba[off + 3] = if x < 16 { 128 } else { 255 };
                }
            }
        }
        let raw_size = rgba.len(); // 65,536 bytes
        let encoded = encode_webp_lossless_rgba(&rgba, w, h).expect("vp8l encode");
        // Top half (UI stripes) compresses >100x via LZ77; bottom half (2D gradient) compresses 2x via Subtract-Green+Huffman.
        assert!(
            encoded.len() < raw_size / 3,
            "VP8L must genuinely compress mixed image (got {} bytes vs {} raw)",
            encoded.len(),
            raw_size
        );
        // Pure UI/striped RGBA graphic compresses >40x via hash-chain LZ77 + Color Cache.
        let mut ui_rgba = vec![0u8; raw_size];
        for y in 0..h as usize {
            for x in 0..w as usize {
                let off = (y * w as usize + x) * 4;
                let stripe = if ((x / 16) + (y / 32)) % 2 == 0 { 40 } else { 220 };
                ui_rgba[off] = stripe;
                ui_rgba[off + 1] = stripe.wrapping_add(10);
                ui_rgba[off + 2] = stripe.wrapping_add(20);
                ui_rgba[off + 3] = 255;
            }
        }
        let ui_encoded = encode_webp_lossless_rgba(&ui_rgba, w, h).expect("vp8l encode ui");
        assert!(
            ui_encoded.len() < raw_size / 40,
            "VP8L LZ77+ColorCache must compress UI graphics >40x (got {} bytes vs {} raw)",
            ui_encoded.len(),
            raw_size
        );
        let webp_file = base.join("compressed.webp");
        fs::write(&webp_file, &encoded).unwrap();
        assert_eq!(image_dims_stdlib(&webp_file), (w, h));
        // Verify Apple ImageIO decodes our compressed VP8L bitstream cleanly AND matches dHash!
        let h_expected = trove_core::phash::dhash_from_rgba(&rgba, w as usize, h as usize, false).unwrap();
        let h_decoded = trove_core::phash::dhash_file(&webp_file).expect("ImageIO must decode compressed VP8L");
        assert!(
            trove_core::phash::hamming(h_expected, h_decoded) <= 2,
            "ImageIO decoded VP8L mismatch: expected={h_expected:016x}, decoded={h_decoded:016x}"
        );

        // 2. Verify color_profile defaults to "preserve" and preserves lossless byte copy for format="original"
        assert_eq!(normalize_color_profile("").unwrap(), "preserve");
        assert_eq!(normalize_color_profile("preserve").unwrap(), "preserve");
        assert_eq!(normalize_color_profile("srgb").unwrap(), "srgb");
        assert_eq!(normalize_color_profile("display_p3").unwrap(), "p3");

        let lib_dir = base.join("ColorProfDefault.trovelib");
        let out_dir = base.join("out_cp");
        fs::create_dir_all(&out_dir).unwrap();
        let src_bmp = base.join("orig_cp.bmp");
        let raw_bmp = build_test_bmp(32, 24);
        fs::write(&src_bmp, &raw_bmp).unwrap();
        let _store = trove_store::Store::create_managed(&lib_dir, "ColorProfDefault").unwrap();
        let imp = crate::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let iid = imp["ids"][0].as_str().unwrap().to_string();
        let loaded = Library::open(&lib_dir, None).unwrap();
        let r_orig = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&iid],
                    "format": "original",
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_orig["exported"], json!(1), "{r_orig}");
        assert_eq!(r_orig["items"][0]["mode"], json!("original"));
        let copied_bytes = fs::read(r_orig["files"][0].as_str().unwrap()).unwrap();
        assert_eq!(copied_bytes, raw_bmp, "default color_profile=preserve must byte-copy original");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn export_preflight_and_execute_report_and_skip_cloud_evicted_items() {
        let base = temp_dir("icloud_export");
        let lib_dir = base.join("CloudExp.trovelib");
        let out_dir = base.join("out");
        fs::create_dir_all(&out_dir).unwrap();

        let src_bmp = base.join("cloud_asset.bmp");
        let raw_bmp = build_test_bmp(16, 16);
        fs::write(&src_bmp, &raw_bmp).unwrap();
        let _store = trove_store::Store::create_managed(&lib_dir, "CloudExp").unwrap();
        let imp = crate::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let iid = imp["ids"][0].as_str().unwrap().to_string();

        // Evict the managed media file into a legacy `.icloud` placeholder
        let loaded = Library::open(&lib_dir, None).unwrap();
        let orig_path = loaded.records[loaded.id_to_idx[&iid]].original.clone().unwrap();
        let ph_path = trove_core::platform::icloud_placeholder_path_for(&orig_path).unwrap();
        fs::remove_file(&orig_path).unwrap();
        fs::write(&ph_path, b"bplist").unwrap();

        let (dl_items, dl_bytes) = preflight_export_dataless(&loaded, &[iid.clone()], false);
        assert_eq!(dl_items.len(), 1);
        assert_eq!(dl_items[0]["id"], json!(iid));
        assert!(dl_bytes > 0);

        let res = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&iid],
                    "format": "original",
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(res["exported"], json!(0));
        assert_eq!(res["skipped"], json!(1));
        assert_eq!(res["datalessItems"].as_array().unwrap().len(), 1);
        assert_eq!(res["datalessBytes"].as_u64().unwrap(), dl_bytes);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1a_virtual_domain_override_export_template_preview_and_webp_warning() {
        let base = temp_dir("wave1a_export");
        let lib_dir = base.join("Wave1A.trovelib");
        let out_dir = base.join("out");
        fs::create_dir_all(&out_dir).unwrap();

        let _store = trove_store::Store::create_managed(&lib_dir, "Wave1A").unwrap();

        // 1. Catalog default for keep_original_format_on_resize must be `true`
        let exp_action = crate::actions::list_actions()
            .into_iter()
            .find(|a| a["name"] == "export.transform")
            .expect("export.transform in catalog");
        assert_eq!(
            exp_action["params"]["keep_original_format_on_resize"]["default"],
            json!(true)
        );

        // 2. virtual.create honors explicit `domain` override & rejects unknown domain strings
        let created = crate::run_action(
            "virtual.create",
            &lib_dir,
            Some(
                json!({
                    "payload_kind": "markdown_note",
                    "name": "Shader Notes",
                    "domain": "creative_ai",
                    "body_text": "# Hello Shader"
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        let vid = created["id"].as_str().unwrap().to_string();

        let bad_dom = crate::run_action(
            "virtual.create",
            &lib_dir,
            Some(
                json!({
                    "payload_kind": "markdown_note",
                    "name": "Bad",
                    "domain": "not_a_domain",
                    "body_text": "x"
                })
                .as_object()
                .unwrap(),
            ),
            false,
        );
        assert!(bad_dom.is_err(), "invalid domain string must fail");

        let loaded = Library::open(&lib_dir, None).unwrap();
        let vrec = &loaded.records[loaded.id_to_idx[&vid]];
        assert_eq!(vrec.effective_domain(), trove_types::AssetDomain::CreativeAi);

        // 3. preview_export_transform & execute_export_transform on virtual asset honor filename_template
        let preview = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&vid],
                    "filename_template": "doc_{seq}_{name}"
                })
                .as_object()
                .unwrap(),
            ),
            true,
        )
        .unwrap();
        let preview_lines = preview["would_change"].as_array().unwrap();
        assert!(
            preview_lines
                .iter()
                .any(|l| l.as_str().unwrap_or("").contains("doc_001_Shader Notes.md")),
            "preview must show materialized filename instead of skipping: {preview_lines:?}"
        );

        let exp_v = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&vid],
                    "filename_template": "doc_{seq}_{name}",
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(exp_v["exported"], json!(1), "{exp_v}");
        let exported_vpath = PathBuf::from(exp_v["files"][0].as_str().unwrap());
        assert_eq!(
            exported_vpath.file_name().and_then(|s| s.to_str()),
            Some("doc_001_Shader Notes.md")
        );

        // 4. macOS WebP lossless VP8L fallback emits clear `warnings` string without breaking existing fields
        #[cfg(target_os = "macos")]
        {
            let src_bmp = base.join("sample.bmp");
            fs::write(&src_bmp, build_test_bmp(32, 32)).unwrap();
            let imp = crate::run_action(
                "import.files",
                &lib_dir,
                Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
                false,
            )
            .unwrap();
            let img_id = imp["ids"][0].as_str().unwrap().to_string();
            let loaded2 = Library::open(&lib_dir, None).unwrap();
            let r_webp = crate::run_action_with_lib(
                "export.transform",
                &lib_dir,
                Some(&loaded2),
                Some(
                    json!({
                        "out_dir": out_dir.to_string_lossy(),
                        "ids": [&img_id],
                        "format": "webp",
                        "quality": 80,
                        "force": true
                    })
                    .as_object()
                    .unwrap(),
                ),
                false,
            )
            .unwrap();
            assert_eq!(r_webp["exported"], json!(1));
            let warns = r_webp["warnings"].as_array().expect("warnings array");
            assert!(
                warns
                    .iter()
                    .any(|w| w.as_str().unwrap_or("").contains("VP8L")),
                "expected lossless VP8L fallback warning: {r_webp}"
            );
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_export_2_0_high_bit_heic10_avif_animated_gif_apng_and_cas_import() {
        let base = temp_dir("wave2_export20");
        let lib_dir = base.join("Wave2Export.trovelib");
        let out_dir = base.join("out");
        let inbox = base.join("inbox");
        fs::create_dir_all(&out_dir).unwrap();
        fs::create_dir_all(&inbox).unwrap();

        let _store = trove_store::Store::create_managed(&lib_dir, "Wave2Export").unwrap();
        drop(_store);

        // 1. Format normalization covers Wave 2 formats (`heic10`, `avif`, `heics`)
        assert_eq!(normalize_format("heic10").unwrap(), "heic10");
        assert_eq!(normalize_format("heic-10bit").unwrap(), "heic10");
        assert_eq!(normalize_format("avif").unwrap(), "avif");
        assert_eq!(normalize_format("heics").unwrap(), "heics");

        // 2. Import image via `import.files` -> verify CAS hashes + sourceContext + sourceStem persisted
        let src_bmp = inbox.join("master_grade.bmp");
        let bmp_bytes = build_test_bmp(64, 32);
        fs::write(&src_bmp, &bmp_bytes).unwrap();

        let imp = crate::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let img_id = imp["ids"][0].as_str().unwrap().to_string();

        {
            let st = trove_store::Store::open_managed(&lib_dir).unwrap();
            let hashes = st.load_asset_cas_hashes(0).unwrap();
            let cas = hashes
                .get(&img_id)
                .expect("import.files must populate CAS hashes");
            assert_eq!(
                cas.sha256.as_deref(),
                Some(trove_store::sha256_bytes(&bmp_bytes).as_slice())
            );
            assert!(cas.prefix_sha1.as_ref().is_some_and(|p| p.len() == 20));

            let extra: Option<String> = st
                .conn()
                .query_row(
                    "SELECT extra_json FROM assets WHERE id = ?1",
                    [&img_id],
                    |r| r.get(0),
                )
                .unwrap();
            let (ctx, stem) = trove_store::parse_source_context_from_extra(extra.as_deref());
            assert!(ctx.is_some(), "import.files must persist sourceContext: {extra:?}");
            assert_eq!(stem.as_deref(), Some("master_grade"));
        }

        // 3. `library.health_check` action with `verify_sha256: true` verifies CAS integrity
        let loaded = Library::open(&lib_dir, None).unwrap();
        let hc = crate::run_action_with_lib(
            "library.health_check",
            &lib_dir,
            Some(&loaded),
            Some(json!({"verify_sha256": true}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(hc["ok"], json!(true), "{hc}");
        assert_eq!(hc["bitRot"]["checked"], json!(1), "{hc}");
        assert_eq!(hc["bitRot"]["corrupted"], json!([]), "{hc}");

        #[cfg(target_os = "macos")]
        {
            // 4. Export 2.0 `heic10` & `avif` + 16-bit-capable `png` resize
            let r_heic10 = crate::run_action_with_lib(
                "export.transform",
                &lib_dir,
                Some(&loaded),
                Some(
                    json!({
                        "out_dir": out_dir.to_string_lossy(),
                        "ids": [&img_id],
                        "format": "heic10",
                        "max_size": 32,
                        "quality": 90,
                        "color_profile": "p3",
                        "force": true
                    })
                    .as_object()
                    .unwrap(),
                ),
                false,
            )
            .unwrap();
            assert_eq!(r_heic10["exported"], json!(1), "{r_heic10}");
            let h10_path = PathBuf::from(r_heic10["files"][0].as_str().unwrap());
            assert_eq!(h10_path.extension().and_then(|s| s.to_str()), Some("heic"));
            let (fc, w, h, _bpc) = macos_imageio_export::test_inspect_image(&h10_path)
                .expect("heic10 must decode cleanly via ImageIO");
            assert_eq!((fc, w, h), (1, 32, 16));

            let r_avif = crate::run_action_with_lib(
                "export.transform",
                &lib_dir,
                Some(&loaded),
                Some(
                    json!({
                        "out_dir": out_dir.to_string_lossy(),
                        "ids": [&img_id],
                        "format": "avif",
                        "max_size": 32,
                        "quality": 85,
                        "force": true
                    })
                    .as_object()
                    .unwrap(),
                ),
                false,
            )
            .unwrap();
            if macos_imageio_export::test_supports_destination_uti("public.avif\0") {
                assert_eq!(r_avif["exported"], json!(1), "{r_avif}");
                let avif_path = PathBuf::from(r_avif["files"][0].as_str().unwrap());
                assert_eq!(avif_path.extension().and_then(|s| s.to_str()), Some("avif"));
                let (afc, aw, ah, _) = macos_imageio_export::test_inspect_image(&avif_path)
                    .expect("avif must decode cleanly via ImageIO");
                assert_eq!((afc, aw, ah), (1, 32, 16));
            } else {
                // Virtualized macOS 15 CI runners / older macOS hosts lack a public.avif
                // ImageIO destination encoder; verify structured per-item failure reporting.
                assert_eq!(r_avif["exported"], json!(0), "{r_avif}");
                assert_eq!(r_avif["failed"], json!(1), "{r_avif}");
                let err_msg = r_avif["errors"][0]["error"].as_str().unwrap_or_default();
                assert!(
                    err_msg.contains("public.avif"),
                    "expected unsupported public.avif error, got: {r_avif}"
                );
            }

            // 5. Multi-frame animated GIF resize (original + APNG) preserves ALL 3 frames!
            let f1 = inbox.join("f1.bmp");
            let f2 = inbox.join("f2.bmp");
            let f3 = inbox.join("f3.bmp");
            fs::write(&f1, build_test_bmp(48, 24)).unwrap();
            fs::write(&f2, build_test_bmp(48, 24)).unwrap();
            fs::write(&f3, build_test_bmp(48, 24)).unwrap();
            let anim_gif = inbox.join("spinner.gif");
            macos_imageio_export::test_write_animated_gif(&anim_gif, &[&f1, &f2, &f3]).unwrap();
            assert_eq!(
                macos_imageio_export::test_inspect_image(&anim_gif).map(|t| t.0),
                Some(3),
                "fixture GIF must have 3 frames"
            );

            let imp_gif = crate::run_action(
                "import.files",
                &lib_dir,
                Some(json!({"paths": [anim_gif.to_string_lossy()]}).as_object().unwrap()),
                false,
            )
            .unwrap();
            let gif_id = imp_gif["ids"][0].as_str().unwrap().to_string();
            let loaded2 = Library::open(&lib_dir, None).unwrap();

            // Resize keeping original GIF format -> must preserve all 3 frames & scale to 24x12
            let r_gif = crate::run_action_with_lib(
                "export.transform",
                &lib_dir,
                Some(&loaded2),
                Some(
                    json!({
                        "out_dir": out_dir.to_string_lossy(),
                        "ids": [&gif_id],
                        "format": "original",
                        "max_size": 24,
                        "force": true
                    })
                    .as_object()
                    .unwrap(),
                ),
                false,
            )
            .unwrap();
            assert_eq!(r_gif["exported"], json!(1), "{r_gif}");
            let out_gif = PathBuf::from(r_gif["files"][0].as_str().unwrap());
            let (g_frames, gw, gh, _) = macos_imageio_export::test_inspect_image(&out_gif)
                .expect("resized animated GIF must decode");
            assert_eq!(g_frames, 3, "animated GIF export must preserve all 3 frames");
            assert_eq!((gw, gh), (24, 12));

            // Transcode animated GIF -> animated PNG (APNG) -> must preserve all 3 frames!
            let r_apng = crate::run_action_with_lib(
                "export.transform",
                &lib_dir,
                Some(&loaded2),
                Some(
                    json!({
                        "out_dir": out_dir.to_string_lossy(),
                        "ids": [&gif_id],
                        "format": "png",
                        "max_size": 24,
                        "force": true
                    })
                    .as_object()
                    .unwrap(),
                ),
                false,
            )
            .unwrap();
            assert_eq!(r_apng["exported"], json!(1), "{r_apng}");
            let out_apng = PathBuf::from(r_apng["files"][0].as_str().unwrap());
            let (p_frames, pw, ph, _) = macos_imageio_export::test_inspect_image(&out_apng)
                .expect("APNG export must decode");
            assert_eq!(p_frames, 3, "APNG export must preserve all 3 frames");
            assert_eq!((pw, ph), (24, 12));
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_imageio_weak_symbol_lookup_handles_present_and_missing_symbols() {
        let present = macos_imageio_export::lookup_cfstring_symbol(c"kCGImagePropertyPixelWidth");
        assert!(
            present.is_some(),
            "existing ImageIO symbol kCGImagePropertyPixelWidth must resolve via dlsym"
        );
        let missing =
            macos_imageio_export::lookup_cfstring_symbol(c"kCGImage_TroveNonExistentWeakSymbol");
        assert!(
            missing.is_none(),
            "nonexistent ImageIO symbol must resolve cleanly to None"
        );
    }
}
