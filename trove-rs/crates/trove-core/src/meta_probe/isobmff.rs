//! Unified ISO BMFF (MP4 / QuickTime MOV / M4A / HEIC / HEIF / AVIF / Canon CR3)
//! box walker and metadata extractor shared by `meta_probe`, `video`, and `asset`.

use crate::record::{MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_HAS_GPS, MEDIA_FLAG_HDR, MEDIA_FLAG_RAW};
use crate::video::{parse_iso6709_gps, VideoProbe};

use super::ai::{extract_ai_from_xmp_text, parse_ai_from_video_text};
use super::audio::{apply_audio_kv_tag, extract_ucs_from_text};
use super::c2pa::{verify_c2pa_with_source, MAX_C2PA_BYTES};
use super::exif_tiff::{
    extract_content_id_from_xmp, parse_tiff_full, tiff_result_to_ai, xmp_indicates_hdr_gain_map,
};
use super::image::parse_icc_profile_name;
use super::io::{combine_make_model, ByteSource};
use super::{AudioProbeMeta, C2paProbeMeta, ExifMeta, MediaMetaProbe, VideoStreamMeta};

pub(crate) const HEIF_BRANDS: &[[u8; 4]] = &[
    *b"heic", *b"heix", *b"hevc", *b"hevx", *b"heim", *b"heis", *b"hevm", *b"hevs", *b"mif1",
    *b"msf1", *b"avif", *b"avis", *b"miaf",
];

pub(crate) const C2PA_JUMBF_UUID: [u8; 16] = [
    0xd8, 0xfe, 0xc3, 0xd6, 0x1b, 0x0e, 0x48, 0x3c, 0x92, 0x97, 0x58, 0x28, 0x87, 0x7e, 0xc4, 0x81,
];
pub(super) const CANON_CR3_MOOV_UUID: [u8; 16] = [
    0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0, 0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48,
];
const CANON_CR3_PRVW_UUID: [u8; 16] = [
    0xEA, 0xF4, 0x2B, 0x5E, 0x1C, 0x98, 0x4B, 0x88, 0xB9, 0xFB, 0xB7, 0xDC, 0x40, 0x6E, 0x4D, 0x16,
];

const MAX_VIDEO_DURATION: f64 = 1e7;

#[derive(Debug, Clone, Copy)]
pub(crate) struct BoxSpan {
    pub(crate) typ: [u8; 4],
    pub(crate) body: u64,
    pub(crate) end: u64,
}

pub(crate) fn walk_boxes<S: ByteSource>(src: &mut S, start: u64, end: u64) -> Vec<BoxSpan> {
    let mut out = Vec::new();
    let mut pos = start;
    let mut steps = 0usize;
    while pos + 8 <= end && steps < 1024 {
        steps += 1;
        let Some(head) = src.read_range(pos, pos + 8) else {
            break;
        };
        let mut size = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as u64;
        let typ = [head[4], head[5], head[6], head[7]];
        let mut body = pos + 8;
        if size == 1 {
            let Some(ext) = src.read_range(body, body + 8) else {
                break;
            };
            size = u64::from_be_bytes([
                ext[0], ext[1], ext[2], ext[3], ext[4], ext[5], ext[6], ext[7],
            ]);
            body = pos + 16;
        } else if size == 0 {
            size = end - pos;
        }
        if size < (body - pos) {
            break;
        }
        let nxt = pos.saturating_add(size).min(end);
        out.push(BoxSpan { typ, body, end: nxt });
        if nxt <= pos {
            break;
        }
        pos = nxt;
    }
    out
}

/// Walk child boxes inside a `meta` box, tolerating both ISO FullBox (4-byte version/flags header)
/// and legacy QuickTime `meta` (0-byte header directly starting with `hdlr`/`keys`/`ilst`).
fn walk_meta_children<S: ByteSource>(src: &mut S, body: u64, end: u64) -> Vec<BoxSpan> {
    if end.saturating_sub(body) < 8 {
        return Vec::new();
    }
    if let Some(head) = src.read_range(body, body + 8) {
        if matches!(
            &head[4..8],
            b"hdlr" | b"keys" | b"ilst" | b"pitm" | b"iinf" | b"iloc"
        ) {
            return walk_boxes(src, body, end);
        }
    }
    if end.saturating_sub(body) >= 12 {
        walk_boxes(src, body + 4, end)
    } else {
        Vec::new()
    }
}

/// Detect known camera Log color space markers in container metadata strings or filenames.
pub(crate) fn detect_log_color_space_label(text: &str) -> Option<&'static str> {
    let low = text.to_ascii_lowercase();
    const PATTERNS: &[(&[&str], &str)] = &[
        (&["apple log", "applelog", "apple_log", "com.apple.proapps.image.log"], "Apple Log"),
        (&["s-log3", "slog3", "s_log3"], "S-Log3"),
        (&["s-log2", "slog2", "s_log2"], "S-Log2"),
        (&["s-log", "slog"], "S-Log"),
        (&["c-log3", "clog3", "canon log 3"], "C-Log3"),
        (&["c-log2", "clog2", "canon log 2"], "C-Log2"),
        (&["c-log", "clog", "canon log"], "C-Log"),
        (&["v-log", "vlog"], "V-Log"),
        (&["f-log2", "flog2"], "F-Log2"),
        (&["f-log", "flog"], "F-Log"),
        (&["n-log", "nlog"], "N-Log"),
        (&["logc4", "arri logc4"], "ARRI LogC4"),
        (&["logc", "arri log"], "ARRI LogC"),
        (&["log3g10", "redlog"], "RED Log3G10"),
        (&["bmdfilm", "blackmagic film"], "BMD Film"),
        (&["d-log", "dlog"], "D-Log"),
    ];
    for &(needles, label) in PATTERNS {
        if needles.iter().any(|n| low.contains(n)) {
            return Some(label);
        }
    }
    None
}

fn read_ilst_data_atom(entry_bytes: &[u8]) -> Option<(u32, &[u8])> {
    let mut pos = 0usize;
    while pos + 8 <= entry_bytes.len() {
        let sz = u32::from_be_bytes([
            entry_bytes[pos],
            entry_bytes[pos + 1],
            entry_bytes[pos + 2],
            entry_bytes[pos + 3],
        ]) as usize;
        if sz < 8 || pos + sz > entry_bytes.len() {
            break;
        }
        if &entry_bytes[pos + 4..pos + 8] == b"data" && sz >= 16 {
            let dtype = u32::from_be_bytes([
                entry_bytes[pos + 8],
                entry_bytes[pos + 9],
                entry_bytes[pos + 10],
                entry_bytes[pos + 11],
            ]);
            return Some((dtype, &entry_bytes[pos + 16..pos + sz]));
        }
        pos += sz;
    }
    None
}

fn format_smpte_timecode(frame_num: u32, nominal_fps: u32, drop_frame: bool) -> Option<String> {
    let fps = nominal_fps.clamp(1, 240);
    if fps == 0 {
        return None;
    }
    let sep = if drop_frame { ';' } else { ':' };
    let adj = if drop_frame && (fps == 30 || fps == 60) {
        let drop = if fps == 60 { 4u64 } else { 2u64 };
        let frames_per_min = (fps as u64) * 60 - drop;
        let frames_per_10min = frames_per_min * 10 + drop;
        let d = (frame_num as u64) / frames_per_10min;
        let m = (frame_num as u64) % frames_per_10min;
        if m >= drop {
            (frame_num as u64) + drop * 9 * d + drop * ((m - drop) / frames_per_min)
        } else {
            (frame_num as u64) + drop * 9 * d
        }
    } else {
        frame_num as u64
    };
    let ff = adj % (fps as u64);
    let total_sec = adj / (fps as u64);
    let ss = total_sec % 60;
    let mm = (total_sec / 60) % 60;
    let hh = (total_sec / 3600) % 24;
    Some(format!("{hh:02}:{mm:02}:{ss:02}{sep}{ff:02}"))
}

fn parse_stsd_bit_depth(sbuf: &[u8], fcc: &[u8]) -> Option<u8> {
    match fcc {
        b"ap4h" | b"ap4x" | b"aprn" | b"aprh" => return Some(12),
        b"apch" | b"apcn" | b"apcs" | b"apco" => return Some(10),
        _ => {}
    }
    if let Some(pos) = sbuf.windows(4).position(|w| w == b"hvcC") {
        // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord:
        // byte 16 (pos+20) = chromaFormat, byte 17 (pos+21) = bitDepthLumaMinus8 (low 3 bits).
        if pos + 22 <= sbuf.len() {
            let bd = (sbuf[pos + 21] & 0x07) + 8;
            if matches!(bd, 8 | 10 | 12 | 14 | 16) {
                return Some(bd);
            }
        }
    }
    if let Some(pos) = sbuf.windows(4).position(|w| w == b"av1C") {
        // AV1-ISOBMFF AV1CodecConfigurationRecord:
        // byte 0 (pos+4)=marker/version, byte 1 (pos+5)=profile/level,
        // byte 2 (pos+6)=seq_tier(0x80) | high_bitdepth(0x40) | twelve_bit(0x20).
        if pos + 7 <= sbuf.len() {
            let b2 = sbuf[pos + 6];
            let high = (b2 & 0x40) != 0;
            let twelve = (b2 & 0x20) != 0;
            return Some(if high && twelve { 12 } else if high { 10 } else { 8 });
        }
    }
    if let Some(pos) = sbuf.windows(4).position(|w| w == b"vpcC") {
        if pos + 11 <= sbuf.len() {
            let bd = sbuf[pos + 10] >> 4;
            if matches!(bd, 8 | 10 | 12) {
                return Some(bd);
            }
        }
    }
    if let Some(pos) = sbuf.windows(4).position(|w| w == b"avcC") {
        if pos + 6 <= sbuf.len() {
            let profile = sbuf[pos + 5];
            if matches!(profile, 110 | 122 | 244 | 44) {
                let p_base = pos + 4;
                if p_base + 7 <= sbuf.len() {
                    let num_sps = (sbuf[p_base + 5] & 0x1F) as usize;
                    let mut cur = p_base + 6;
                    let mut ok = true;
                    for _ in 0..num_sps {
                        if cur + 2 > sbuf.len() {
                            ok = false;
                            break;
                        }
                        let slen = u16::from_be_bytes([sbuf[cur], sbuf[cur + 1]]) as usize;
                        cur += 2 + slen;
                    }
                    if ok && cur < sbuf.len() {
                        let num_pps = sbuf[cur] as usize;
                        cur += 1;
                        for _ in 0..num_pps {
                            if cur + 2 > sbuf.len() {
                                ok = false;
                                break;
                            }
                            let plen = u16::from_be_bytes([sbuf[cur], sbuf[cur + 1]]) as usize;
                            cur += 2 + plen;
                        }
                        if ok && cur + 2 <= sbuf.len() {
                            let bd = (sbuf[cur + 1] & 0x07) + 8;
                            if matches!(bd, 8 | 10 | 12) {
                                return Some(bd);
                            }
                        }
                    }
                }
                if profile == 110 {
                    return Some(10);
                }
            }
            return Some(8);
        }
    }
    None
}

fn sniff_ftyp_brands<S: ByteSource>(src: &mut S, top_boxes: &[BoxSpan]) -> (bool, bool) {
    let mut is_heif = false;
    let mut is_cr3 = false;
    for b in top_boxes {
        if &b.typ == b"ftyp" {
            let limit = b.end.min(b.body + 256);
            if let Some(buf) = src.read_range(b.body, limit) {
                if buf.len() >= 4 {
                    let major = [buf[0], buf[1], buf[2], buf[3]];
                    if &major == b"crx " {
                        is_cr3 = true;
                    }
                    if HEIF_BRANDS.contains(&major) {
                        is_heif = true;
                    }
                    if buf.len() >= 12 {
                        for chunk in buf[8..].chunks_exact(4) {
                            let brand = [chunk[0], chunk[1], chunk[2], chunk[3]];
                            if &brand == b"crx " {
                                is_cr3 = true;
                            }
                            if HEIF_BRANDS.contains(&brand) {
                                is_heif = true;
                            }
                        }
                    }
                }
            }
            break;
        }
    }
    (is_heif, is_cr3)
}

// ============================================================================
// HEIC / HEIF / AVIF Dimensions (`pitm` + `iprp/ipco(ispe,irot)/ipma`)
// ============================================================================

/// Parse HEIC/HEIF/AVIF ISOBMFF `meta -> pitm / iprp -> ipco (ispe, irot) + ipma` dimensions.
pub(crate) fn parse_isobmff_image_dims<S: ByteSource>(src: &mut S) -> (u32, u32) {
    let total = src.total_len();
    let top_boxes = walk_boxes(src, 0, total);
    let (is_heif, _) = sniff_ftyp_brands(src, &top_boxes);
    if !is_heif {
        return (0, 0);
    }

    #[derive(Clone, Copy)]
    enum Prop {
        Other,
        Ispe(u32, u32),
        Irot(u8),
    }

    for b in &top_boxes {
        if &b.typ != b"meta" || b.end.saturating_sub(b.body) < 4 {
            continue;
        }
        let meta_children = walk_boxes(src, b.body + 4, b.end);
        let mut primary_item_id: Option<u32> = None;
        let mut props: Vec<Prop> = Vec::new();
        let mut ipma_bufs: Vec<Vec<u8>> = Vec::new();

        for mc in &meta_children {
            if &mc.typ == b"pitm" && mc.end.saturating_sub(mc.body) >= 6 {
                if let Some(buf) = src.read_range(mc.body, mc.end.min(mc.body + 12)) {
                    let ver = buf[0];
                    if ver == 0 && buf.len() >= 6 {
                        primary_item_id = Some(u16::from_be_bytes([buf[4], buf[5]]) as u32);
                    } else if ver >= 1 && buf.len() >= 8 {
                        primary_item_id =
                            Some(u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]));
                    }
                }
            } else if &mc.typ == b"iprp" {
                for rb in walk_boxes(src, mc.body, mc.end) {
                    if &rb.typ == b"ipco" {
                        for pb in walk_boxes(src, rb.body, rb.end) {
                            if &pb.typ == b"ispe" && pb.end.saturating_sub(pb.body) >= 12 {
                                if let Some(buf) = src.read_range(pb.body + 4, pb.body + 12) {
                                    let w = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
                                    let h = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]);
                                    if w > 0 && h > 0 {
                                        props.push(Prop::Ispe(w, h));
                                        continue;
                                    }
                                }
                            } else if &pb.typ == b"irot" && pb.end.saturating_sub(pb.body) >= 1 {
                                if let Some(buf) = src.read_range(pb.body, pb.body + 1) {
                                    props.push(Prop::Irot(buf[0] & 0x03));
                                    continue;
                                }
                            }
                            props.push(Prop::Other);
                        }
                    } else if &rb.typ == b"ipma" && rb.end.saturating_sub(rb.body) >= 8 {
                        if let Some(buf) = src.read_range(rb.body, rb.end.min(rb.body + 262_144)) {
                            ipma_bufs.push(buf);
                        }
                    }
                }
            }
        }

        if let Some(pid) = primary_item_id {
            let mut primary_dims: Option<(u32, u32)> = None;
            let mut primary_rot: u8 = 0;
            for buf in &ipma_bufs {
                if buf.len() < 8 {
                    continue;
                }
                let ver = buf[0];
                let flags = u32::from_be_bytes([0, buf[1], buf[2], buf[3]]);
                let entry_count = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]) as usize;
                let mut cur = 8usize;
                for _ in 0..entry_count.min(4096) {
                    let item_id = if ver < 1 {
                        if cur + 2 > buf.len() { break; }
                        let v = u16::from_be_bytes([buf[cur], buf[cur + 1]]) as u32;
                        cur += 2;
                        v
                    } else {
                        if cur + 4 > buf.len() { break; }
                        let v = u32::from_be_bytes([buf[cur], buf[cur + 1], buf[cur + 2], buf[cur + 3]]);
                        cur += 4;
                        v
                    };
                    if cur >= buf.len() { break; }
                    let assoc_count = buf[cur] as usize;
                    cur += 1;
                    for _ in 0..assoc_count {
                        let prop_idx_1 = if (flags & 1) != 0 {
                            if cur + 2 > buf.len() { break; }
                            let v = u16::from_be_bytes([buf[cur], buf[cur + 1]]) & 0x7FFF;
                            cur += 2;
                            v as usize
                        } else {
                            if cur >= buf.len() { break; }
                            let v = buf[cur] & 0x7F;
                            cur += 1;
                            v as usize
                        };
                        if item_id == pid && prop_idx_1 >= 1 {
                            if let Some(&prop) = props.get(prop_idx_1 - 1) {
                                match prop {
                                    Prop::Ispe(w, h) => primary_dims = Some((w, h)),
                                    Prop::Irot(r) => primary_rot = r,
                                    Prop::Other => {}
                                }
                            }
                        }
                    }
                }
            }
            if let Some((w, h)) = primary_dims {
                return if primary_rot == 1 || primary_rot == 3 { (h, w) } else { (w, h) };
            }
        }

        let mut best: Option<(u32, u32)> = None;
        let mut rot: u8 = 0;
        for prop in props {
            match prop {
                Prop::Ispe(w, h) => {
                    let area = (w as u64).saturating_mul(h as u64);
                    let best_area = best.map(|(bw, bh)| (bw as u64).saturating_mul(bh as u64)).unwrap_or(0);
                    if area > best_area {
                        best = Some((w, h));
                    }
                }
                Prop::Irot(r) => rot = r,
                Prop::Other => {}
            }
        }
        if let Some((w, h)) = best {
            return if rot == 1 || rot == 3 { (h, w) } else { (w, h) };
        }
    }
    (0, 0)
}

// ============================================================================
// HEIF Item Location (`iinf` + `iloc`) & Canon CR3
// ============================================================================

fn read_be_var(buf: &[u8], cur: &mut usize, nbytes: u8) -> Option<u64> {
    match nbytes {
        0 => Some(0),
        4 => {
            let s = buf.get(*cur..*cur + 4)?;
            *cur += 4;
            Some(u32::from_be_bytes([s[0], s[1], s[2], s[3]]) as u64)
        }
        8 => {
            let s = buf.get(*cur..*cur + 8)?;
            *cur += 8;
            Some(u64::from_be_bytes([
                s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
            ]))
        }
        _ => None,
    }
}

#[derive(Default)]
struct IinfMeta {
    exif_item_id: Option<u32>,
    xmp_item_id: Option<u32>,
    c2pa_item_id: Option<u32>,
    has_tmap_hdr: bool,
    has_c2pa: bool,
}

fn scan_iinf_items(buf: &[u8]) -> IinfMeta {
    let mut out = IinfMeta::default();
    if buf.len() < 6 {
        return out;
    }
    let mut cur = if buf[0] == 0 { 6 } else { 8 };
    let mut steps = 0usize;
    while cur + 8 <= buf.len() && steps < 512 {
        steps += 1;
        let sz = u32::from_be_bytes([buf[cur], buf[cur + 1], buf[cur + 2], buf[cur + 3]]) as usize;
        if sz < 8 || cur + sz > buf.len() {
            break;
        }
        if &buf[cur + 4..cur + 8] == b"infe" && sz >= 16 {
            let body = &buf[cur + 8..cur + sz];
            let parsed = match body[0] {
                2 if body.len() >= 12 => {
                    Some((u16::from_be_bytes([body[4], body[5]]) as u32, &body[8..12], &body[12..]))
                }
                3 if body.len() >= 14 => {
                    Some((u32::from_be_bytes([body[4], body[5], body[6], body[7]]), &body[10..14], &body[14..]))
                }
                _ => None,
            };
            if let Some((item_id, item_type, rest)) = parsed {
                if item_type == b"Exif" && out.exif_item_id.is_none() {
                    out.exif_item_id = Some(item_id);
                } else if item_type == b"tmap" {
                    out.has_tmap_hdr = true;
                } else if item_type == b"mime" {
                    if rest.windows(16).any(|w| w.eq_ignore_ascii_case(b"application/rdf+")) {
                        out.xmp_item_id = Some(item_id);
                    } else if rest.windows(4).any(|w| w.eq_ignore_ascii_case(b"c2pa")) {
                        out.has_c2pa = true;
                        if out.c2pa_item_id.is_none() {
                            out.c2pa_item_id = Some(item_id);
                        }
                    }
                } else if item_type == b"c2pa" || item_type == b"jumb" {
                    out.has_c2pa = true;
                    if out.c2pa_item_id.is_none() {
                        out.c2pa_item_id = Some(item_id);
                    }
                }
            }
        }
        cur += sz;
    }
    out
}

#[derive(Debug, Clone, Copy)]
struct IlocExtent {
    construction_method: u8,
    offset: u64,
    length: u64,
}

fn find_item_extent_in_iloc(buf: &[u8], target_id: u32) -> Option<IlocExtent> {
    if buf.len() < 8 {
        return None;
    }
    let ver = buf[0];
    let offset_size = buf[4] >> 4;
    let length_size = buf[4] & 0x0F;
    let base_offset_size = buf[5] >> 4;
    let index_size = if ver == 1 || ver == 2 { buf[5] & 0x0F } else { 0 };
    let mut cur = 6usize;
    let item_count = if ver < 2 {
        let s = buf.get(cur..cur + 2)?;
        cur += 2;
        u16::from_be_bytes([s[0], s[1]]) as usize
    } else if ver == 2 {
        let s = buf.get(cur..cur + 4)?;
        cur += 4;
        u32::from_be_bytes([s[0], s[1], s[2], s[3]]) as usize
    } else {
        return None;
    };

    for _ in 0..item_count.min(4096) {
        let item_id = if ver < 2 {
            let s = buf.get(cur..cur + 2)?;
            cur += 2;
            u16::from_be_bytes([s[0], s[1]]) as u32
        } else {
            let s = buf.get(cur..cur + 4)?;
            cur += 4;
            u32::from_be_bytes([s[0], s[1], s[2], s[3]])
        };
        let construction_method = if ver == 1 || ver == 2 {
            let s = buf.get(cur..cur + 2)?;
            cur += 2;
            (u16::from_be_bytes([s[0], s[1]]) & 0x000F) as u8
        } else {
            0
        };
        cur = cur.checked_add(2)?;
        if cur > buf.len() {
            return None;
        }
        let base_offset = read_be_var(buf, &mut cur, base_offset_size)?;
        let ext_cnt_s = buf.get(cur..cur + 2)?;
        cur += 2;
        let extent_count = u16::from_be_bytes([ext_cnt_s[0], ext_cnt_s[1]]) as usize;
        for ei in 0..extent_count.min(256) {
            if (ver == 1 || ver == 2) && index_size > 0 {
                let _ = read_be_var(buf, &mut cur, index_size)?;
            }
            let ext_off = read_be_var(buf, &mut cur, offset_size)?;
            let ext_len = read_be_var(buf, &mut cur, length_size)?;
            if item_id == target_id && ei == 0 && ext_len >= 8 {
                return Some(IlocExtent {
                    construction_method,
                    offset: base_offset.saturating_add(ext_off),
                    length: ext_len,
                });
            }
        }
    }
    None
}

fn merge_exif_prefer_some(dst: &mut Option<ExifMeta>, src: Option<ExifMeta>) {
    let Some(s) = src else { return };
    if let Some(d) = dst {
        if d.camera.is_none() { d.camera = s.camera; }
        if d.lens.is_none() { d.lens = s.lens; }
        if d.iso.is_none() { d.iso = s.iso; }
        if d.aperture.is_none() { d.aperture = s.aperture; }
        if d.focal_length.is_none() { d.focal_length = s.focal_length; }
        if d.shutter_sec.is_none() { d.shutter_sec = s.shutter_sec; }
        if d.taken_at_ms.is_none() { d.taken_at_ms = s.taken_at_ms; }
        if d.orientation.is_none() { d.orientation = s.orientation; }
        if d.color_space.is_none() { d.color_space = s.color_space; }
        if d.gps_lat.is_none() { d.gps_lat = s.gps_lat; }
        if d.gps_lon.is_none() { d.gps_lon = s.gps_lon; }
    } else {
        *dst = Some(s);
    }
}

fn probe_cr3_source<S: ByteSource>(src: &mut S, top_boxes: &[BoxSpan]) -> MediaMetaProbe {
    let mut out = MediaMetaProbe {
        media_flags: MEDIA_FLAG_RAW,
        ..Default::default()
    };
    for b in top_boxes {
        if &b.typ == b"moov" {
            for child in walk_boxes(src, b.body, b.end) {
                if &child.typ == b"uuid" && child.end.saturating_sub(child.body) > 24 {
                    if let Some(uuid) = src.read_range(child.body, child.body + 16) {
                        if uuid.as_slice() == CANON_CR3_MOOV_UUID {
                            for sub in walk_boxes(src, child.body + 16, child.end) {
                                if matches!(&sub.typ, b"CMT1" | b"CMT2" | b"CMT4") {
                                    if let Some(tbuf) =
                                        src.read_range(sub.body, sub.end.min(sub.body + 262_144))
                                    {
                                        let t = parse_tiff_full(&tbuf);
                                        merge_exif_prefer_some(&mut out.exif, t.exif);
                                        if out.color_profile.is_none() {
                                            out.color_profile = t.color_profile;
                                        }
                                    }
                                } else if &sub.typ == b"THMB" && out.raw_preview_offset.is_none() {
                                    if sub.end.saturating_sub(sub.body) > 24 {
                                        if let Some(hdr) = src.read_range(sub.body, sub.body + 24) {
                                            if let Some(soi) = hdr.windows(2).position(|w| w == [0xFF, 0xD8]) {
                                                let joff = sub.body + soi as u64;
                                                out.raw_preview_offset = Some(joff);
                                                out.raw_preview_len = Some(sub.end.saturating_sub(joff));
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else if &b.typ == b"uuid" && b.end.saturating_sub(b.body) > 24 {
            if let Some(uuid) = src.read_range(b.body, b.body + 16) {
                if uuid.as_slice() == CANON_CR3_PRVW_UUID {
                    for sub in walk_boxes(src, b.body + 16, b.end) {
                        if &sub.typ == b"PRVW" && sub.end.saturating_sub(sub.body) > 24 {
                            if let Some(hdr) = src.read_range(sub.body, (sub.body + 32).min(sub.end)) {
                                if let Some(soi) = hdr.windows(2).position(|w| w == [0xFF, 0xD8]) {
                                    let joff = sub.body + soi as u64;
                                    out.raw_preview_offset = Some(joff);
                                    out.raw_preview_len = Some(sub.end.saturating_sub(joff));
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    out
}

// ============================================================================
// Unified MP4 / MOV / M4A `moov` Walker (powers BOTH `video.rs` & `meta_probe`)
// ============================================================================

#[derive(Default)]
struct IsoMetaTags {
    content_id: Option<String>,
    log_profile: Option<String>,
    bpm: Option<f64>,
    key: Option<String>,
    lufs: Option<f64>,
    ucs_cat_id: Option<String>,
    description: Option<String>,
    cam_make: Option<String>,
    cam_model: Option<String>,
    reel_name: Option<String>,
    gps_lat: Option<f64>,
    gps_lon: Option<f64>,
    tool_hint: Option<String>,
    comment_candidates: Vec<String>,
}

fn parse_isobmff_meta_box<S: ByteSource>(src: &mut S, body: u64, end: u64, tags: &mut IsoMetaTags) {
    let children = walk_meta_children(src, body, end);
    let mut mdta_keys: Vec<String> = Vec::new();
    let mut ilst_span: Option<(u64, u64)> = None;

    for ch in &children {
        if &ch.typ == b"keys" {
            if let Some(kbuf) = src.read_range(ch.body, ch.end.min(ch.body + 131_072)) {
                if kbuf.len() >= 8 {
                    let count = u32::from_be_bytes([kbuf[4], kbuf[5], kbuf[6], kbuf[7]]) as usize;
                    let mut cur = 8usize;
                    for _ in 0..count.min(512) {
                        if cur + 8 > kbuf.len() {
                            break;
                        }
                        let ksz = u32::from_be_bytes([
                            kbuf[cur],
                            kbuf[cur + 1],
                            kbuf[cur + 2],
                            kbuf[cur + 3],
                        ]) as usize;
                        if ksz < 8 || cur + ksz > kbuf.len() {
                            break;
                        }
                        mdta_keys.push(
                            String::from_utf8_lossy(&kbuf[cur + 8..cur + ksz]).into_owned(),
                        );
                        cur += ksz;
                    }
                }
            }
        } else if &ch.typ == b"ilst" {
            ilst_span = Some((ch.body, ch.end));
        }
    }

    let Some((i0, i1)) = ilst_span else { return };
    for item in walk_boxes(src, i0, i1) {
        let Some(ibuf) = src.read_range(item.body, item.end.min(item.body + 65_536)) else {
            continue;
        };
        let idx = u32::from_be_bytes(item.typ) as usize;
        if idx >= 1 && idx <= mdta_keys.len() {
            let kname = mdta_keys[idx - 1].as_str();
            if let Some((_dt, payload)) = read_ilst_data_atom(&ibuf) {
                let s = String::from_utf8_lossy(payload).trim_matches('\0').trim().to_string();
                if s.is_empty() {
                    continue;
                }
                let klow = kname.to_ascii_lowercase();
                if klow == "com.apple.quicktime.content.identifier" && tags.content_id.is_none() {
                    tags.content_id = Some(s);
                } else if klow == "com.apple.quicktime.make" && tags.cam_make.is_none() {
                    tags.cam_make = Some(s);
                } else if klow == "com.apple.quicktime.model" && tags.cam_model.is_none() {
                    tags.cam_model = Some(s);
                } else if klow == "com.apple.quicktime.location.iso6709" && tags.gps_lat.is_none() {
                    if let Some((lat, lon)) = parse_iso6709_gps(&s) {
                        tags.gps_lat = Some(lat);
                        tags.gps_lon = Some(lon);
                    }
                } else if (klow.contains("reel") || klow == "com.apple.proapps.reel")
                    && tags.reel_name.is_none()
                {
                    tags.reel_name = Some(s);
                } else if klow.contains("software") || klow.contains("encoder") {
                    if tags.tool_hint.is_none() {
                        tags.tool_hint = Some(s.clone());
                    }
                    if tags.log_profile.is_none() {
                        if let Some(lp) = detect_log_color_space_label(&s) {
                            tags.log_profile = Some(lp.to_string());
                        }
                    }
                } else if klow.contains("comment")
                    || klow.contains("description")
                    || klow.contains("prompt")
                    || klow.contains("workflow")
                {
                    tags.comment_candidates.push(s);
                } else if tags.log_profile.is_none() {
                    if let Some(lp) = detect_log_color_space_label(kname)
                        .or_else(|| detect_log_color_space_label(&s))
                    {
                        tags.log_profile = Some(lp.to_string());
                    }
                }
            }
            continue;
        }

        match &item.typ {
            b"tmpo" => {
                if let Some((_dt, payload)) = read_ilst_data_atom(&ibuf) {
                    let bpm_val = if payload.len() >= 2 {
                        Some(u16::from_be_bytes([payload[0], payload[1]]) as f64)
                    } else if payload.len() == 1 {
                        Some(payload[0] as f64)
                    } else {
                        None
                    };
                    if let Some(b) = bpm_val.filter(|v| (20.0..=300.0).contains(v)) {
                        tags.bpm = Some(b);
                    }
                }
            }
            b"\xa9mak" | b"\xa9mod" | b"\xa9too" | b"\xa9swr" => {
                if let Some((_dt, payload)) = read_ilst_data_atom(&ibuf) {
                    let s = String::from_utf8_lossy(payload).trim_matches('\0').trim().to_string();
                    if !s.is_empty() {
                        match &item.typ {
                            b"\xa9mak" if tags.cam_make.is_none() => tags.cam_make = Some(s),
                            b"\xa9mod" if tags.cam_model.is_none() => tags.cam_model = Some(s),
                            b"\xa9too" | b"\xa9swr" => {
                                if tags.tool_hint.is_none() {
                                    tags.tool_hint = Some(s.clone());
                                }
                                tags.comment_candidates.push(s);
                            }
                            _ => {}
                        }
                    }
                }
            }
            b"----" => {
                let mut name_str: Option<String> = None;
                let mut val_str: Option<String> = None;
                let mut pos = 0usize;
                while pos + 8 <= ibuf.len() {
                    let sz = u32::from_be_bytes([
                        ibuf[pos],
                        ibuf[pos + 1],
                        ibuf[pos + 2],
                        ibuf[pos + 3],
                    ]) as usize;
                    if sz < 8 || pos + sz > ibuf.len() {
                        break;
                    }
                    let fcc = &ibuf[pos + 4..pos + 8];
                    if fcc == b"name" && sz >= 12 {
                        name_str = Some(
                            String::from_utf8_lossy(&ibuf[pos + 12..pos + sz])
                                .trim_matches('\0')
                                .trim()
                                .to_string(),
                        );
                    } else if fcc == b"data" && sz >= 16 {
                        val_str = Some(
                            String::from_utf8_lossy(&ibuf[pos + 16..pos + sz])
                                .trim_matches('\0')
                                .trim()
                                .to_string(),
                        );
                    }
                    pos += sz;
                }
                if let (Some(k), Some(v)) = (name_str, val_str) {
                    if !v.is_empty() {
                        apply_audio_kv_tag(
                            &k,
                            &v,
                            &mut tags.bpm,
                            &mut tags.key,
                            &mut tags.lufs,
                            &mut tags.ucs_cat_id,
                            &mut tags.description,
                        );
                        let kl = k.to_ascii_lowercase();
                        if kl.contains("prompt")
                            || kl.contains("workflow")
                            || kl.contains("comment")
                            || kl.contains("description")
                        {
                            tags.comment_candidates.push(v);
                        } else if kl.contains("reel") && tags.reel_name.is_none() {
                            tags.reel_name = Some(v);
                        }
                    }
                }
            }
            b"\xa9cmt" | b"\xa9gen" | b"desc" | b"\xa9des" | b"\xa9nam" => {
                if let Some((_dt, payload)) = read_ilst_data_atom(&ibuf) {
                    let s = String::from_utf8_lossy(payload).trim_matches('\0').trim().to_string();
                    if !s.is_empty() {
                        if tags.ucs_cat_id.is_none() {
                            if let Some((cid, _, _)) = extract_ucs_from_text(&s) {
                                tags.ucs_cat_id = Some(cid);
                            }
                        }
                        if tags.log_profile.is_none() {
                            if let Some(lp) = detect_log_color_space_label(&s) {
                                tags.log_profile = Some(lp.to_string());
                            }
                        }
                        if matches!(&item.typ, b"\xa9cmt" | b"desc" | b"\xa9des")
                            && tags.description.is_none()
                        {
                            tags.description = Some(s.clone());
                        }
                        if &item.typ != b"\xa9gen" {
                            tags.comment_candidates.push(s);
                        }
                    }
                }
            }
            _ => {}
        }
    }
}

pub(crate) struct MoovScan {
    pub(crate) video: VideoProbe,
    pub(crate) has_video: bool,
    pub(crate) has_audio: bool,
    pub(crate) content_id: Option<String>,
    pub(crate) bpm: Option<f64>,
    pub(crate) key: Option<String>,
    pub(crate) lufs: Option<f64>,
    pub(crate) ucs_cat_id: Option<String>,
    pub(crate) description: Option<String>,
    pub(crate) c2pa: Option<C2paProbeMeta>,
}

fn scan_moov_source<S: ByteSource>(
    src: &mut S,
    top_boxes: &[BoxSpan],
    total: u64,
) -> Option<MoovScan> {
    let mut moov: Option<BoxSpan> = None;
    let mut has_c2pa = false;
    let mut c2pa_ai_hint: Option<String> = None;
    let mut c2pa_meta: Option<C2paProbeMeta> = None;

    for &tb in top_boxes {
        if &tb.typ == b"moov" && moov.is_none() {
            moov = Some(tb);
        } else if &tb.typ == b"jumb" {
            has_c2pa = true;
            if let Some(jbuf) = src.read_range(tb.body, tb.end.min(tb.body + MAX_C2PA_BYTES as u64)) {
                if let Some(parsed) = verify_c2pa_with_source(&jbuf, src) {
                    c2pa_meta = Some(parsed);
                }
                let s = String::from_utf8_lossy(&jbuf[..jbuf.len().min(65_536)]);
                if s.contains("trainedAlgorithmicMedia") || s.contains("Sora") || s.contains("OpenAI") {
                    c2pa_ai_hint = Some(s.into_owned());
                }
            }
        } else if &tb.typ == b"uuid" && tb.end.saturating_sub(tb.body) >= 16 {
            if let Some(ubuf) = src.read_range(tb.body, tb.end.min(tb.body + MAX_C2PA_BYTES as u64)) {
                if ubuf.len() >= 16 && ubuf[0..16] == C2PA_JUMBF_UUID {
                    has_c2pa = true;
                    if let Some(parsed) = verify_c2pa_with_source(&ubuf[16..], src) {
                        c2pa_meta = Some(parsed);
                    }
                    let s = String::from_utf8_lossy(&ubuf[16..ubuf.len().min(65_552)]);
                    if s.contains("trainedAlgorithmicMedia") || s.contains("Sora") || s.contains("OpenAI") {
                        c2pa_ai_hint = Some(s.into_owned());
                    }
                }
            }
        }
    }

    let moov = moov?;
    let mut vp = VideoProbe {
        has_c2pa,
        ..Default::default()
    };
    let mut saw_video_track = false;
    let mut saw_audio_track = false;
    let mut tags = IsoMetaTags::default();

    for child in walk_boxes(src, moov.body, moov.end) {
        match &child.typ {
            b"mvhd" if vp.duration.is_none() => {
                if let Some(buf) = src.read_range(child.body, child.end.min(child.body + 32)) {
                    if !buf.is_empty() {
                        let d_opt = if buf[0] == 0 && buf.len() >= 20 {
                            let ts = u32::from_be_bytes([buf[12], buf[13], buf[14], buf[15]]) as f64;
                            let dur = u32::from_be_bytes([buf[16], buf[17], buf[18], buf[19]]) as f64;
                            (ts > 0.0 && dur > 0.0).then_some(dur / ts)
                        } else if buf[0] == 1 && buf.len() >= 32 {
                            let ts = u32::from_be_bytes([buf[20], buf[21], buf[22], buf[23]]) as f64;
                            let dur = u64::from_be_bytes([
                                buf[24], buf[25], buf[26], buf[27], buf[28], buf[29], buf[30], buf[31],
                            ]) as f64;
                            (ts > 0.0 && dur > 0.0).then_some(dur / ts)
                        } else {
                            None
                        };
                        if let Some(d) = d_opt.filter(|&d| d > 0.0 && d < MAX_VIDEO_DURATION) {
                            vp.duration = Some(d);
                        }
                    }
                }
            }
            b"meta" => parse_isobmff_meta_box(src, child.body, child.end, &mut tags),
            b"udta" => {
                for uc in walk_boxes(src, child.body, child.end) {
                    if &uc.typ == b"meta" {
                        parse_isobmff_meta_box(src, uc.body, uc.end, &mut tags);
                    } else if &uc.typ == b"\xa9xyz" && tags.gps_lat.is_none() {
                        if let Some(buf) = src.read_range(uc.body, uc.end.min(uc.body + 64)) {
                            let body = if buf.len() > 4 { &buf[4..] } else { &buf[..] };
                            if let Ok(s) = std::str::from_utf8(body) {
                                if let Some((lat, lon)) = parse_iso6709_gps(s) {
                                    tags.gps_lat = Some(lat);
                                    tags.gps_lon = Some(lon);
                                }
                            }
                        }
                    } else if matches!(&uc.typ, b"\xa9cmt" | b"\xa9des" | b"\xa9mak" | b"\xa9mod" | b"\xa9too") {
                        if let Some(buf) = src.read_range(uc.body, uc.end.min(uc.body + 16_384)) {
                            let body = if buf.len() > 4 { &buf[4..] } else { &buf[..] };
                            let s = String::from_utf8_lossy(body).trim_matches('\0').trim().to_string();
                            if !s.is_empty() {
                                match &uc.typ {
                                    b"\xa9mak" if tags.cam_make.is_none() => tags.cam_make = Some(s),
                                    b"\xa9mod" if tags.cam_model.is_none() => tags.cam_model = Some(s),
                                    b"\xa9too" => {
                                        if tags.tool_hint.is_none() {
                                            tags.tool_hint = Some(s.clone());
                                        }
                                        tags.comment_candidates.push(s);
                                    }
                                    _ => {
                                        if tags.log_profile.is_none() {
                                            if let Some(lp) = detect_log_color_space_label(&s) {
                                                tags.log_profile = Some(lp.to_string());
                                            }
                                        }
                                        if tags.description.is_none() {
                                            tags.description = Some(s.clone());
                                        }
                                        tags.comment_candidates.push(s);
                                    }
                                }
                            }
                        }
                    } else if tags.log_profile.is_none() && uc.end.saturating_sub(uc.body) <= 8192 {
                        if let Some(ubuf) = src.read_range(uc.body, uc.end) {
                            let s = String::from_utf8_lossy(&ubuf);
                            if let Some(lp) = detect_log_color_space_label(&s) {
                                tags.log_profile = Some(lp.to_string());
                            }
                        }
                    }
                }
            }
            b"trak" => {
                let mut is_video_track = false;
                let mut is_audio_track = false;
                let mut is_tmcd_track = false;
                let mut track_dims: Option<(u32, u32)> = None;
                let mut track_rot: u16 = 0;
                let mut mdhd_timescale: Option<f64> = None;
                let mut stts_fps_info: Option<(f64, bool)> = None;
                let mut tmcd_fps: Option<(u32, bool)> = None;
                let mut tmcd_chunk_off: Option<u64> = None;

                for tc in walk_boxes(src, child.body, child.end) {
                    if &tc.typ == b"meta" {
                        parse_isobmff_meta_box(src, tc.body, tc.end, &mut tags);
                    } else if &tc.typ == b"tkhd" {
                        if let Some(buf) = src.read_range(tc.body, tc.end.min(tc.body + 96)) {
                            if !buf.is_empty() {
                                let (mat_off, off) = if buf[0] == 1 { (52, 88) } else { (40, 76) };
                                if buf.len() >= off + 8 {
                                    let raw_w = u32::from_be_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]]) >> 16;
                                    let raw_h = u32::from_be_bytes([buf[off + 4], buf[off + 5], buf[off + 6], buf[off + 7]]) >> 16;
                                    if raw_w > 0 && raw_h > 0 {
                                        let a = i32::from_be_bytes([buf[mat_off], buf[mat_off + 1], buf[mat_off + 2], buf[mat_off + 3]]);
                                        let b = i32::from_be_bytes([buf[mat_off + 4], buf[mat_off + 5], buf[mat_off + 6], buf[mat_off + 7]]);
                                        let c = i32::from_be_bytes([buf[mat_off + 12], buf[mat_off + 13], buf[mat_off + 14], buf[mat_off + 15]]);
                                        let d = i32::from_be_bytes([buf[mat_off + 16], buf[mat_off + 17], buf[mat_off + 18], buf[mat_off + 19]]);
                                        track_rot = if a == 0 && d == 0 && b > 0 && c < 0 {
                                            90
                                        } else if a < 0 && d < 0 && b == 0 && c == 0 {
                                            180
                                        } else if a == 0 && d == 0 && b < 0 && c > 0 {
                                            270
                                        } else {
                                            0
                                        };
                                        let (w, h) = if track_rot == 90 || track_rot == 270 {
                                            (raw_h, raw_w)
                                        } else {
                                            (raw_w, raw_h)
                                        };
                                        track_dims = Some((w, h));
                                    }
                                }
                            }
                        }
                    } else if &tc.typ == b"mdia" {
                        for mc in walk_boxes(src, tc.body, tc.end) {
                            if &mc.typ == b"mdhd" {
                                if let Some(buf) = src.read_range(mc.body, mc.end.min(mc.body + 32)) {
                                    if !buf.is_empty() {
                                        let ts = if buf[0] == 0 && buf.len() >= 16 {
                                            u32::from_be_bytes([buf[12], buf[13], buf[14], buf[15]]) as f64
                                        } else if buf[0] == 1 && buf.len() >= 24 {
                                            u32::from_be_bytes([buf[20], buf[21], buf[22], buf[23]]) as f64
                                        } else {
                                            0.0
                                        };
                                        if ts > 0.0 {
                                            mdhd_timescale = Some(ts);
                                        }
                                    }
                                }
                            } else if &mc.typ == b"hdlr" {
                                if let Some(hbuf) = src.read_range(mc.body, mc.end.min(mc.body + 16)) {
                                    if hbuf.len() >= 12 {
                                        match &hbuf[8..12] {
                                            b"vide" => is_video_track = true,
                                            b"soun" => is_audio_track = true,
                                            b"tmcd" => is_tmcd_track = true,
                                            _ => {}
                                        }
                                    }
                                }
                            } else if &mc.typ == b"minf" {
                                for ic in walk_boxes(src, mc.body, mc.end) {
                                    if &ic.typ != b"stbl" {
                                        continue;
                                    }
                                    for sc in walk_boxes(src, ic.body, ic.end) {
                                        match &sc.typ {
                                            b"stsd" => {
                                                let Some(buf) = src.read_range(sc.body, sc.end.min(sc.body + 1024)) else { continue };
                                                if buf.len() < 16 { continue; }
                                                let fcc = &buf[12..16];
                                                let cname = match fcc {
                                                    b"avc1" | b"avc3" => Some("h264"),
                                                    b"dvav" | b"dva1" => Some("h264_dv"),
                                                    b"hvc1" | b"hev1" => Some("hevc"),
                                                    b"dvh1" | b"dvhe" => Some("hevc_dv"),
                                                    b"vvc1" | b"vvi1" => Some("vvc"),
                                                    b"av01" => Some("av1"),
                                                    b"dav1" => Some("av1_dv"),
                                                    b"vp09" => Some("vp9"),
                                                    b"vp08" => Some("vp8"),
                                                    b"ap4h" => Some("prores_4444"),
                                                    b"ap4x" => Some("prores_4444_xq"),
                                                    b"apch" => Some("prores_422_hq"),
                                                    b"apcn" => Some("prores_422"),
                                                    b"apcs" => Some("prores_422_lt"),
                                                    b"apco" => Some("prores_422_proxy"),
                                                    b"aprn" => Some("prores_raw"),
                                                    b"aprh" => Some("prores_raw_hq"),
                                                    b"AVdn" | b"AVdh" => Some("dnxhr"),
                                                    b"CFHD" => Some("cineform"),
                                                    b"Hap1" | b"Hap5" | b"HapY" | b"HapM" | b"HapA" => Some("hap"),
                                                    b"FFV1" => Some("ffv1"),
                                                    b"rle " | b"png " => Some("qt_alpha"),
                                                    b"jpeg" | b"mjpa" | b"mjpb" | b"dmb1" => Some("mjpeg"),
                                                    _ => None,
                                                };
                                                if let Some(c) = cname {
                                                    is_video_track = true;
                                                    if vp.codec.is_none() {
                                                        vp.codec = Some(c.to_string());
                                                    }
                                                    if matches!(fcc, b"ap4h" | b"ap4x" | b"rle " | b"png " | b"Hap5" | b"HapA") {
                                                        vp.has_alpha = true;
                                                    }
                                                    if matches!(fcc, b"dvh1" | b"dvhe" | b"dav1" | b"dvav" | b"dva1") {
                                                        vp.is_hdr = true;
                                                        if vp.hdr_transfer.is_none() {
                                                            vp.hdr_transfer = Some("Dolby Vision".to_string());
                                                        }
                                                    }
                                                    if vp.bit_depth.is_none() {
                                                        vp.bit_depth = parse_stsd_bit_depth(&buf, fcc);
                                                    }
                                                }
                                                if is_video_track {
                                                    if buf.len() >= 92 && u16::from_be_bytes([buf[90], buf[91]]) == 32 {
                                                        vp.has_alpha = true;
                                                    }
                                                    if buf.windows(4).any(|w| w == b"alpc" || w == b"muxa") {
                                                        vp.has_alpha = true;
                                                    }
                                                    if buf.windows(4).any(|w| w == b"dvcC" || w == b"dvvC" || w == b"dvwC") {
                                                        vp.is_hdr = true;
                                                        if vp.hdr_transfer.is_none() {
                                                            vp.hdr_transfer = Some("Dolby Vision".to_string());
                                                        }
                                                    }
                                                    if let Some(cpos) = buf.windows(8).position(|w| {
                                                        &w[0..4] == b"colr" && (&w[4..8] == b"nclx" || &w[4..8] == b"nclc")
                                                    }) {
                                                        if cpos + 14 <= buf.len() {
                                                            let primaries = u16::from_be_bytes([buf[cpos + 8], buf[cpos + 9]]);
                                                            let transfer = u16::from_be_bytes([buf[cpos + 10], buf[cpos + 11]]);
                                                            if transfer == 16 {
                                                                vp.is_hdr = true;
                                                                vp.hdr_transfer = Some("PQ".to_string());
                                                            } else if transfer == 18 {
                                                                vp.is_hdr = true;
                                                                vp.hdr_transfer = Some("HLG".to_string());
                                                            }
                                                            if primaries == 9 {
                                                                vp.color_profile = Some("Rec.2020".to_string());
                                                            } else if primaries == 12 {
                                                                vp.color_profile = Some("Display P3".to_string());
                                                            } else if primaries == 1 && vp.color_profile.is_none() {
                                                                vp.color_profile = Some("Rec.709".to_string());
                                                            }
                                                        }
                                                    }
                                                    if tags.log_profile.is_none() {
                                                        let s_ascii = String::from_utf8_lossy(&buf);
                                                        if let Some(lp) = detect_log_color_space_label(&s_ascii) {
                                                            tags.log_profile = Some(lp.to_string());
                                                        }
                                                    }
                                                }

                                                let acodec = match fcc {
                                                    b"mp4a" => Some("aac"),
                                                    b"alac" => Some("alac"),
                                                    b"fLaC" => Some("flac"),
                                                    b"Opus" => Some("opus"),
                                                    b"lpcm" | b"sowt" | b"twos" | b"in24" | b"in32" | b"fl32" | b"fl64" => Some("lpcm"),
                                                    b"ec-3" => Some("eac3"),
                                                    b"ac-3" => Some("ac3"),
                                                    b"ac-4" => Some("ac4"),
                                                    b"dtsc" | b"dtsh" | b"dtsl" | b"dtse" => Some("dts"),
                                                    b"mlpa" => Some("truehd"),
                                                    b"iamf" => Some("iamf"),
                                                    b"mhm1" | b"mhm2" => Some("mpegh"),
                                                    _ => None,
                                                };
                                                if let Some(ac) = acodec {
                                                    is_audio_track = true;
                                                    if vp.audio_codec.is_none() {
                                                        vp.audio_codec = Some(ac.to_string());
                                                    }
                                                }
                                                if is_audio_track && buf.len() >= 44 {
                                                    let ch = u16::from_be_bytes([buf[32], buf[33]]);
                                                    let bps = u16::from_be_bytes([buf[34], buf[35]]);
                                                    let sr = u32::from_be_bytes([buf[40], buf[41], buf[42], buf[43]]) >> 16;
                                                    if (1..=16).contains(&ch) && vp.audio_channels.is_none() {
                                                        vp.audio_channels = Some(ch);
                                                    }
                                                    if (1..=64).contains(&bps) && vp.audio_bits_per_sample.is_none() {
                                                        vp.audio_bits_per_sample = Some(bps);
                                                    }
                                                    if (8_000..=384_000).contains(&sr) && vp.audio_sample_rate.is_none() {
                                                        vp.audio_sample_rate = Some(sr);
                                                    }
                                                }
                                                if (is_tmcd_track || fcc == b"tmcd") && buf.len() >= 41 {
                                                    is_tmcd_track = true;
                                                    let flags = u32::from_be_bytes([buf[28], buf[29], buf[30], buf[31]]);
                                                    let num_frames = buf[40] as u32;
                                                    if (1..=240).contains(&num_frames) {
                                                        tmcd_fps = Some((num_frames, (flags & 0x01) != 0));
                                                    }
                                                }
                                            }
                                            b"stts" if stts_fps_info.is_none() => {
                                                let max_read = (8 + 256 * 8).min(sc.end.saturating_sub(sc.body));
                                                if let Some(buf) = src.read_range(sc.body, sc.body + max_read) {
                                                    if buf.len() >= 16 {
                                                        let entry_count = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]) as usize;
                                                        let avail = ((buf.len() - 8) / 8).min(entry_count);
                                                        let (mut sum_s, mut sum_d, mut distinct, mut last_sc) = (0u64, 0u64, 0usize, 0u32);
                                                        let mut first_d: Option<u32> = None;
                                                        for ei in 0..avail {
                                                            let eo = 8 + ei * 8;
                                                            let s_cnt = u32::from_be_bytes([buf[eo], buf[eo + 1], buf[eo + 2], buf[eo + 3]]);
                                                            let s_dur = u32::from_be_bytes([buf[eo + 4], buf[eo + 5], buf[eo + 6], buf[eo + 7]]);
                                                            if s_cnt > 0 && s_dur > 0 {
                                                                sum_s = sum_s.saturating_add(s_cnt as u64);
                                                                sum_d = sum_d.saturating_add((s_cnt as u64).saturating_mul(s_dur as u64));
                                                                last_sc = s_cnt;
                                                                match first_d {
                                                                    None => { first_d = Some(s_dur); distinct = 1; }
                                                                    Some(fd) if fd != s_dur => distinct += 1,
                                                                    _ => {}
                                                                }
                                                            }
                                                        }
                                                        if sum_s > 0 && sum_d > 0 {
                                                            let is_vfr = entry_count > 1 && distinct > 1 && !(entry_count == 2 && last_sc == 1);
                                                            stts_fps_info = Some((sum_s as f64 / sum_d as f64, is_vfr));
                                                        }
                                                    }
                                                }
                                            }
                                            b"stco" if tmcd_chunk_off.is_none() => {
                                                if let Some(buf) = src.read_range(sc.body, sc.end.min(sc.body + 16)) {
                                                    if buf.len() >= 12 && u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]) > 0 {
                                                        tmcd_chunk_off = Some(u32::from_be_bytes([buf[8], buf[9], buf[10], buf[11]]) as u64);
                                                    }
                                                }
                                            }
                                            b"co64" if tmcd_chunk_off.is_none() => {
                                                if let Some(buf) = src.read_range(sc.body, sc.end.min(sc.body + 20)) {
                                                    if buf.len() >= 16 && u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]) > 0 {
                                                        tmcd_chunk_off = Some(u64::from_be_bytes([
                                                            buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15],
                                                        ]));
                                                    }
                                                }
                                            }
                                            _ => {}
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if is_video_track { saw_video_track = true; }
                if is_audio_track { saw_audio_track = true; }
                if is_tmcd_track && vp.start_timecode.is_none() {
                    if let (Some((tfps, drop)), Some(off)) = (tmcd_fps, tmcd_chunk_off) {
                        if off + 4 <= total {
                            if let Some(fbuf) = src.read_range(off, off + 4) {
                                let frame_num = u32::from_be_bytes([fbuf[0], fbuf[1], fbuf[2], fbuf[3]]);
                                vp.start_timecode = format_smpte_timecode(frame_num, tfps, drop);
                            }
                        }
                    }
                }
                if let Some((w, h)) = track_dims {
                    if vp.width == 0 || vp.height == 0 || is_video_track {
                        vp.width = w;
                        vp.height = h;
                        vp.resolution_width = w;
                        vp.resolution_height = h;
                        if is_video_track {
                            vp.rotation_deg = track_rot;
                        }
                    }
                }
                if is_video_track && vp.fps.is_none() {
                    if let (Some(ts), Some((ratio, is_vfr))) = (mdhd_timescale, stts_fps_info) {
                        let fps = ts * ratio;
                        if (1.0..=1000.0).contains(&fps) {
                            vp.fps = Some((fps * 100.0).round() / 100.0);
                            vp.is_vfr = is_vfr;
                        }
                    }
                }
            }
            _ => {}
        }
    }

    if saw_video_track || saw_audio_track {
        vp.has_audio = Some(saw_audio_track);
    }
    if let Some(d) = vp.duration.filter(|&d| d > 0.05) {
        let br = ((total as f64 * 8.0) / (d * 1000.0)).round();
        if br.is_finite() && (1.0..10_000_000.0).contains(&br) {
            vp.bitrate_kbps = Some(br as u32);
        }
    }
    vp.log_profile = tags.log_profile;
    vp.camera_make_model = combine_make_model(tags.cam_make, tags.cam_model);
    vp.reel_name = tags.reel_name;
    vp.gps_lat = tags.gps_lat;
    vp.gps_lon = tags.gps_lon;

    for cand in &tags.comment_candidates {
        if let Some(ai) = parse_ai_from_video_text(cand, tags.tool_hint.as_deref()) {
            vp.ai_comment_meta = Some(ai);
            break;
        }
    }
    if vp.ai_comment_meta.is_none() {
        if let Some(ref desc) = tags.description {
            vp.ai_comment_meta = parse_ai_from_video_text(desc, tags.tool_hint.as_deref());
        }
    }
    if vp.ai_comment_meta.is_none() {
        if let Some(ref hint) = c2pa_ai_hint {
            vp.ai_comment_meta = parse_ai_from_video_text(hint, Some("c2pa"));
        }
    }

    Some(MoovScan {
        video: vp,
        has_video: saw_video_track,
        has_audio: saw_audio_track,
        content_id: tags.content_id,
        bpm: tags.bpm,
        key: tags.key,
        lufs: tags.lufs,
        ucs_cat_id: tags.ucs_cat_id,
        description: tags.description,
        c2pa: c2pa_meta,
    })
}

/// Probe ISO BMFF container (MP4/MOV/M4V/3GP) into `VideoProbe` (shared with `video.rs`).
pub(crate) fn probe_isobmff_video<S: ByteSource>(src: &mut S) -> Option<VideoProbe> {
    let total = src.total_len();
    let top_boxes = walk_boxes(src, 0, total);
    let scan = scan_moov_source(src, &top_boxes, total)?;
    if scan.video.duration.is_some() || scan.video.width > 0 {
        Some(scan.video)
    } else {
        None
    }
}

/// Probe ISO BMFF container (HEIC / AVIF / Canon CR3 / MP4 / MOV / M4A) into `MediaMetaProbe`
/// plus optional `VideoProbe` when video tracks exist (zero double `moov` walks!).
pub(crate) fn probe_isobmff_with_video<S: ByteSource>(
    src: &mut S,
) -> (MediaMetaProbe, Option<VideoProbe>) {
    let total = src.total_len();
    let top_boxes = walk_boxes(src, 0, total);
    let (is_heif, is_cr3) = sniff_ftyp_brands(src, &top_boxes);
    if is_cr3 {
        return (probe_cr3_source(src, &top_boxes), None);
    }
    if !is_heif {
        let Some(scan) = scan_moov_source(src, &top_boxes, total) else {
            let mut out = MediaMetaProbe::default();
            for tb in &top_boxes {
                if &tb.typ == b"jumb" {
                    out.has_c2pa = true;
                    if let Some(jbuf) = src.read_range(tb.body, tb.end.min(tb.body + MAX_C2PA_BYTES as u64)) {
                        if let Some(parsed) = verify_c2pa_with_source(&jbuf, src) {
                            out.c2pa = Some(parsed);
                        }
                    }
                } else if &tb.typ == b"uuid" && tb.end.saturating_sub(tb.body) >= 16 {
                    if let Some(u) = src.read_range(tb.body, tb.end.min(tb.body + MAX_C2PA_BYTES as u64)) {
                        if u.len() >= 16 && &u[0..16] == C2PA_JUMBF_UUID {
                            out.has_c2pa = true;
                            if let Some(parsed) = verify_c2pa_with_source(&u[16..], src) {
                                out.c2pa = Some(parsed);
                            }
                        }
                    }
                }
            }
            return (out, None);
        };
        let vp = scan.video;
        let mut out = MediaMetaProbe {
            has_c2pa: vp.has_c2pa || scan.c2pa.is_some(),
            c2pa: scan.c2pa,
            color_profile: vp.color_profile.clone(),
            live_photo_content_id: scan.content_id,
            log_color_space: vp.log_profile.clone(),
            video_codec: vp.codec.clone(),
            video_duration_sec: vp.duration,
            ..Default::default()
        };
        if vp.is_hdr {
            out.media_flags |= MEDIA_FLAG_HDR;
        }
        if vp.has_alpha {
            out.media_flags |= MEDIA_FLAG_HAS_ALPHA;
        }
        if vp.gps_lat.is_some() && vp.gps_lon.is_some() || vp.camera_make_model.is_some() {
            let mut ex = ExifMeta::default();
            if vp.gps_lat.is_some() && vp.gps_lon.is_some() {
                ex.gps_lat = vp.gps_lat;
                ex.gps_lon = vp.gps_lon;
                out.media_flags |= MEDIA_FLAG_HAS_GPS;
            }
            ex.camera = vp.camera_make_model.clone();
            out.exif = Some(ex);
        }
        if scan.has_video {
            out.video_meta = Some(VideoStreamMeta {
                fps: vp.fps,
                is_vfr: vp.is_vfr,
                bitrate_kbps: vp.bitrate_kbps,
                bit_depth: vp.bit_depth,
                hdr_transfer: vp.hdr_transfer.clone(),
                has_alpha: vp.has_alpha,
                has_audio: vp.has_audio,
                audio_codec: vp.audio_codec.clone(),
                audio_channels: vp.audio_channels,
                audio_sample_rate: vp.audio_sample_rate,
                audio_bits_per_sample: vp.audio_bits_per_sample,
                rotation_deg: vp.rotation_deg,
                start_timecode: vp.start_timecode.clone(),
                reel_name: vp.reel_name.clone(),
            });
            out.ai = vp.ai_comment_meta.clone();
            let vopt = (vp.duration.is_some() || vp.width > 0).then_some(vp);
            return (out, vopt);
        } else if scan.has_audio {
            let bitrate_kbps = vp.bitrate_kbps.filter(|&b| b < 20_000);
            out.audio = Some(AudioProbeMeta {
                codec: vp.audio_codec.unwrap_or_else(|| "m4a".to_string()),
                duration_sec: vp.duration,
                sample_rate: vp.audio_sample_rate,
                channels: vp.audio_channels,
                bitrate_kbps,
                bpm: scan.bpm,
                key: scan.key,
                lufs: scan.lufs,
                ucs_cat_id: scan.ucs_cat_id,
                bits_per_sample: vp.audio_bits_per_sample,
                is_loop: false,
                description: scan.description,
                waveform_peaks: Vec::new(),
            });
            return (out, None);
        }
        return (out, None);
    }

    let mut out = MediaMetaProbe::default();
    for b in &top_boxes {
        if &b.typ == b"jumb" {
            out.has_c2pa = true;
            if let Some(jbuf) = src.read_range(b.body, b.end.min(b.body + MAX_C2PA_BYTES as u64)) {
                if let Some(parsed) = verify_c2pa_with_source(&jbuf, src) {
                    out.c2pa = Some(parsed);
                }
            }
            continue;
        }
        if &b.typ == b"uuid" && b.end.saturating_sub(b.body) >= 16 {
            if let Some(ubuf) = src.read_range(b.body, b.end.min(b.body + MAX_C2PA_BYTES as u64)) {
                if ubuf.len() >= 16 && &ubuf[0..16] == C2PA_JUMBF_UUID {
                    out.has_c2pa = true;
                    if let Some(parsed) = verify_c2pa_with_source(&ubuf[16..], src) {
                        out.c2pa = Some(parsed);
                    }
                }
            }
            continue;
        }
        if &b.typ != b"meta" || b.end.saturating_sub(b.body) < 4 {
            continue;
        }
        let children = walk_boxes(src, b.body + 4, b.end);
        let mut iinf_meta = IinfMeta::default();
        let mut iloc_buf: Option<Vec<u8>> = None;
        let mut idat_span: Option<(u64, u64)> = None;

        for child in children {
            match &child.typ {
                b"iinf" => {
                    if let Some(buf) = src.read_range(child.body, child.end.min(child.body + 262_144)) {
                        iinf_meta = scan_iinf_items(&buf);
                    }
                }
                b"iloc" => {
                    iloc_buf = src.read_range(child.body, child.end.min(child.body + 524_288));
                }
                b"idat" => idat_span = Some((child.body, child.end)),
                b"iprp" => {
                    for pbox in walk_boxes(src, child.body, child.end) {
                        if &pbox.typ == b"ipco" {
                            for prop in walk_boxes(src, pbox.body, pbox.end) {
                                if &prop.typ == b"colr" {
                                    if let Some(cbuf) = src.read_range(prop.body, prop.end.min(prop.body + 262_144)) {
                                        if cbuf.len() >= 10 && &cbuf[0..4] == b"nclx" {
                                            let primaries = u16::from_be_bytes([cbuf[4], cbuf[5]]);
                                            let transfer = u16::from_be_bytes([cbuf[6], cbuf[7]]);
                                            if transfer == 16 || transfer == 18 {
                                                out.media_flags |= MEDIA_FLAG_HDR;
                                            }
                                            if primaries == 9 {
                                                out.color_profile = Some("Rec.2020".to_string());
                                            } else if primaries == 12 {
                                                out.color_profile = Some("Display P3".to_string());
                                            }
                                        } else if cbuf.len() > 136 && (&cbuf[0..4] == b"prof" || &cbuf[0..4] == b"rICC") {
                                            if let Some(cp) = parse_icc_profile_name(&cbuf[4..]) {
                                                out.color_profile = Some(cp);
                                            }
                                        }
                                    }
                                } else if &prop.typ == b"auxC" {
                                    if let Some(abuf) = src.read_range(prop.body, prop.end.min(prop.body + 256)) {
                                        if abuf.windows(10).any(|w| w == b"hdrgainmap") {
                                            out.media_flags |= MEDIA_FLAG_HDR;
                                        }
                                        if abuf.windows(5).any(|w| w == b"alpha") {
                                            out.media_flags |= MEDIA_FLAG_HAS_ALPHA;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                b"jumb" => {
                    out.has_c2pa = true;
                    if let Some(jbuf) = src.read_range(child.body, child.end.min(child.body + MAX_C2PA_BYTES as u64)) {
                        if let Some(parsed) = verify_c2pa_with_source(&jbuf, src) {
                            out.c2pa = Some(parsed);
                        }
                    }
                }
                _ => {}
            }
        }

        if iinf_meta.has_tmap_hdr {
            out.media_flags |= MEDIA_FLAG_HDR;
        }
        if iinf_meta.has_c2pa {
            out.has_c2pa = true;
        }

        if let Some(ref iloc) = iloc_buf {
            let mut read_item = |target_id: u32| -> Option<Vec<u8>> {
                let ext = find_item_extent_in_iloc(iloc, target_id)?;
                let abs_start = match ext.construction_method {
                    0 => ext.offset,
                    1 => idat_span?.0.saturating_add(ext.offset),
                    _ => return None,
                };
                let abs_end = abs_start.saturating_add(ext.length).min(total);
                src.read_range(abs_start, abs_end)
            };

            if let Some(eid) = iinf_meta.exif_item_id {
                if let Some(payload) = read_item(eid) {
                    if payload.len() >= 12 {
                        let tiff_opt = if &payload[0..4] == b"II\x2A\x00" || &payload[0..4] == b"MM\x00\x2A" {
                            Some(&payload[..])
                        } else {
                            let tiff_off = u32::from_be_bytes([payload[0], payload[1], payload[2], payload[3]]) as usize;
                            let start = 4usize.saturating_add(tiff_off);
                            payload.get(start..).map(|s| s.strip_prefix(b"Exif\0\0").unwrap_or(s))
                        };
                        if let Some(tiff_slice) = tiff_opt {
                            let t = parse_tiff_full(tiff_slice);
                            out.exif = t.exif.clone();
                            if out.ai.is_none() {
                                out.ai = tiff_result_to_ai(&t);
                            }
                            if out.color_profile.is_none() {
                                out.color_profile = t.color_profile;
                            }
                            if out.live_photo_content_id.is_none() {
                                out.live_photo_content_id = t.apple_content_id;
                            }
                        }
                    }
                }
            }

            if let Some(xid) = iinf_meta.xmp_item_id {
                if let Some(xpayload) = read_item(xid) {
                    let xmp = String::from_utf8_lossy(&xpayload);
                    if xmp_indicates_hdr_gain_map(&xmp) {
                        out.media_flags |= MEDIA_FLAG_HDR;
                    }
                    if out.ai.is_none() {
                        out.ai = extract_ai_from_xmp_text(&xmp);
                    }
                    if out.live_photo_content_id.is_none() {
                        out.live_photo_content_id = extract_content_id_from_xmp(&xmp);
                    }
                }
            }
            if let Some(cid) = iinf_meta.c2pa_item_id {
                if out.c2pa.is_none() {
                    if let Some(cpayload) = read_item(cid) {
                        if let Some(parsed) = verify_c2pa_with_source(&cpayload, src) {
                            out.c2pa = Some(parsed);
                        }
                    }
                }
            }
        }
    }

    (out, None)
}
