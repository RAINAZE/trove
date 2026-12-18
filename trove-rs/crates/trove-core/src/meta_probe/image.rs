//! Unified image container probes & header extractors:
//! ICC profile names, buffered JPEG (meta + dims), TIFF/RAW, Fuji RAF, GIF, WebP, PNG.

use std::io::{BufReader, Read, Seek, SeekFrom};

use crate::imageio::apply_exif_orientation;
use crate::record::{MEDIA_FLAG_ANIMATED, MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_HDR, MEDIA_FLAG_RAW};

use super::ai::{extract_ai_from_text_chunks, extract_ai_from_xmp_text, parse_ai_from_any_text};
use super::c2pa::{reassemble_jpeg_app11_jumbf, verify_c2pa_with_source, MAX_C2PA_BYTES};
use super::exif_tiff::{
    extract_content_id_from_xmp, parse_tiff_full, parse_tiff_ifd0_slice, tiff_result_to_ai,
    xmp_indicates_hdr_gain_map,
};
use super::io::{
    decode_latin1, decode_utf16_heuristic, inflate_zlib, read_bounded_prefix, ByteSource,
    ReaderSource, MAX_CHUNK_PAYLOAD_BYTES, MAX_ZLIB_OUTPUT_BYTES,
};
use super::{AiMeta, MediaMetaProbe};

#[inline]
pub(crate) fn is_wide_gamut_profile(name: &str) -> bool {
    let low = name.to_ascii_lowercase();
    low.contains("p3")
        || low.contains("adobe")
        || low.contains("2020")
        || low.contains("prophoto")
        || low.contains("wide")
}

/// Parse ICC profile header/description (`desc` / `mluc`) into canonical color profile name.
pub fn parse_icc_profile_name(icc: &[u8]) -> Option<String> {
    if icc.len() < 132 || &icc[36..40] != b"acsp" {
        return None;
    }
    let tag_count = u32::from_be_bytes([icc[128], icc[129], icc[130], icc[131]]) as usize;
    let mut raw_desc: Option<String> = None;
    for i in 0..tag_count.min(128) {
        let off = 132 + i * 12;
        if off + 12 > icc.len() {
            break;
        }
        if &icc[off..off + 4] == b"desc" {
            let tag_off =
                u32::from_be_bytes([icc[off + 4], icc[off + 5], icc[off + 6], icc[off + 7]])
                    as usize;
            let tag_len =
                u32::from_be_bytes([icc[off + 8], icc[off + 9], icc[off + 10], icc[off + 11]])
                    as usize;
            if tag_len >= 12 && tag_off.checked_add(tag_len).is_some_and(|e| e <= icc.len()) {
                let body = &icc[tag_off..tag_off + tag_len];
                if &body[0..4] == b"desc" && body.len() >= 12 {
                    let slen = u32::from_be_bytes([body[8], body[9], body[10], body[11]]) as usize;
                    let end = (12 + slen).min(body.len());
                    let clean = String::from_utf8_lossy(&body[12..end])
                        .trim_matches('\0')
                        .trim()
                        .to_string();
                    if !clean.is_empty() {
                        raw_desc = Some(clean);
                    }
                } else if &body[0..4] == b"mluc" && body.len() >= 28 {
                    let rec_len =
                        u32::from_be_bytes([body[20], body[21], body[22], body[23]]) as usize;
                    let rec_off =
                        u32::from_be_bytes([body[24], body[25], body[26], body[27]]) as usize;
                    if rec_len >= 2 && rec_off.checked_add(rec_len).is_some_and(|e| e <= body.len())
                    {
                        let clean =
                            decode_utf16_heuristic(&body[rec_off..rec_off + rec_len], false)
                                .trim_matches('\0')
                                .trim()
                                .to_string();
                        if !clean.is_empty() {
                            raw_desc = Some(clean);
                        }
                    }
                }
            }
            break;
        }
    }
    let desc = raw_desc?;
    let low = desc.to_ascii_lowercase();
    if low.contains("display p3") || low.contains("dci-p3") || low.contains("p3") {
        Some("Display P3".to_string())
    } else if low.contains("adobe rgb") || low.contains("adobergb") {
        Some("Adobe RGB".to_string())
    } else if low.contains("2020") {
        Some("Rec.2020".to_string())
    } else if low.contains("prophoto") {
        Some("ProPhoto RGB".to_string())
    } else if low.contains("srgb") {
        Some("sRGB".to_string())
    } else {
        Some(desc)
    }
}

// ============================================================================
// Buffered JPEG Segment Walker (eliminates 1-byte syscall storm)
// ============================================================================

enum JpegStep {
    Skip,
    Consumed,
    Stop,
}

fn walk_jpeg_segments<R: Read + Seek, F>(r: &mut R, mut on_seg: F)
where
    F: FnMut(u8, usize, &mut BufReader<&mut R>) -> JpegStep,
{
    if r.seek(SeekFrom::Start(2)).is_err() {
        return;
    }
    let mut br = BufReader::with_capacity(16 * 1024, r);
    let mut b = [0u8; 1];
    for _ in 0..512 {
        if br.read_exact(&mut b).is_err() {
            break;
        }
        if b[0] != 0xFF {
            continue;
        }
        let mut m = [0u8; 1];
        loop {
            if br.read_exact(&mut m).is_err() {
                return;
            }
            if m[0] != 0xFF {
                break;
            }
        }
        let marker = m[0];
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        if marker == 0xD9 || marker == 0xDA {
            break;
        }
        let mut len_b = [0u8; 2];
        if br.read_exact(&mut len_b).is_err() {
            break;
        }
        let seg_len = u16::from_be_bytes(len_b) as usize;
        if seg_len < 2 {
            break;
        }
        let payload_len = seg_len - 2;
        match on_seg(marker, payload_len, &mut br) {
            JpegStep::Consumed => {}
            JpegStep::Skip => {
                if br.seek_relative(payload_len as i64).is_err() {
                    break;
                }
            }
            JpegStep::Stop => break,
        }
    }
}

/// Fast buffered JPEG SOF + EXIF orientation dimension probe (shared with `asset.rs`).
pub(crate) fn parse_jpeg_dims_with_exif<R: Read + Seek>(r: &mut R) -> (u32, u32) {
    let mut dims: Option<(u32, u32)> = None;
    let mut orientation: Option<u16> = None;

    walk_jpeg_segments(r, |marker, payload_len, br| {
        if marker == 0xE1 && orientation.is_none() && (14..=131_072).contains(&payload_len) {
            let mut payload = vec![0u8; payload_len];
            if br.read_exact(&mut payload).is_err() {
                return JpegStep::Stop;
            }
            if payload.starts_with(b"Exif\0\0") {
                if let Some(info) = parse_tiff_ifd0_slice(&payload[6..]) {
                    orientation = info.orientation;
                }
            }
            if dims.is_some() && orientation.is_some() {
                return JpegStep::Stop;
            }
            return JpegStep::Consumed;
        }
        if dims.is_none()
            && matches!(marker, 0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF)
            && payload_len >= 5
        {
            let mut sof = [0u8; 5];
            if br.read_exact(&mut sof).is_err() {
                return JpegStep::Stop;
            }
            let h = u16::from_be_bytes([sof[1], sof[2]]) as u32;
            let w = u16::from_be_bytes([sof[3], sof[4]]) as u32;
            if w > 0 && h > 0 {
                dims = Some((w, h));
                if orientation.is_some() {
                    return JpegStep::Stop;
                }
            }
            let rem = payload_len - 5;
            if rem > 0 && br.seek_relative(rem as i64).is_err() {
                return JpegStep::Stop;
            }
            return JpegStep::Consumed;
        }
        JpegStep::Skip
    });

    dims.map(|(w, h)| apply_exif_orientation(w, h, orientation))
        .unwrap_or((0, 0))
}

/// Unified JPEG EXIF/XMP/ICC/C2PA/AI probe working over any `Read + Seek` (`File` or `Cursor<&[u8]>`).
pub(crate) fn probe_jpeg_reader<R: Read + Seek>(r: &mut R) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    let mut icc_chunks: Vec<(u8, Vec<u8>)> = Vec::new();
    let mut app11_chunks: Vec<Vec<u8>> = Vec::new();
    let mut app11_total_bytes = 0usize;

    walk_jpeg_segments(r, |marker, payload_len, br| {
        let want = match marker {
            0xE1 => (14..=262_144).contains(&payload_len),
            0xE2 => (15..=131_072).contains(&payload_len),
            0xEB => {
                (8..=262_144).contains(&payload_len)
                    && app11_total_bytes.saturating_add(payload_len) <= MAX_C2PA_BYTES
            }
            0xFE => out.ai.is_none() && (1..=262_144).contains(&payload_len),
            _ => false,
        };
        if !want {
            return JpegStep::Skip;
        }
        let mut payload = vec![0u8; payload_len];
        if br.read_exact(&mut payload).is_err() {
            return JpegStep::Stop;
        }
        match marker {
            0xE1 => {
                if payload.starts_with(b"Exif\0\0") && out.exif.is_none() {
                    let t = parse_tiff_full(&payload[6..]);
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
                } else if payload.starts_with(b"http://ns.adobe.com/xap/1.0/\0") {
                    let xmp = String::from_utf8_lossy(&payload[29..]);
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
            0xE2 => {
                if payload.starts_with(b"ICC_PROFILE\0") && payload.len() > 14 {
                    icc_chunks.push((payload[12], payload[14..].to_vec()));
                }
            }
            0xEB => {
                if payload.starts_with(b"JP")
                    || payload.windows(4).any(|w| w == b"jumb" || w == b"c2pa")
                {
                    app11_total_bytes = app11_total_bytes.saturating_add(payload.len());
                    app11_chunks.push(payload);
                }
            }
            0xFE => {
                let text = String::from_utf8_lossy(&payload);
                out.ai = parse_ai_from_any_text(&text);
            }
            _ => {}
        }
        JpegStep::Consumed
    });

    if !app11_chunks.is_empty() {
        let total_len = r.seek(SeekFrom::End(0)).unwrap_or(0);
        let mut src = ReaderSource::new(r, total_len);
        for box_buf in reassemble_jpeg_app11_jumbf(&app11_chunks) {
            if let Some(c2pa) = verify_c2pa_with_source(&box_buf, &mut src) {
                out.has_c2pa = true;
                if out.ai.is_none() && c2pa.digital_source_type == "ai_generated" {
                    out.ai = Some(AiMeta {
                        generator: c2pa
                            .claim_generator
                            .clone()
                            .or_else(|| Some("c2pa_ai".to_string())),
                        ..Default::default()
                    });
                }
                out.c2pa = Some(c2pa);
            }
        }
    }

    if !icc_chunks.is_empty() {
        icc_chunks.sort_by_key(|(seq, _)| *seq);
        let mut full_icc = Vec::new();
        for (_, ch) in icc_chunks {
            if full_icc.len() + ch.len() <= 262_144 {
                full_icc.extend_from_slice(&ch);
            }
        }
        if let Some(cp) = parse_icc_profile_name(&full_icc) {
            out.color_profile = Some(cp);
        }
    }
    out
}

// ============================================================================
// TIFF / Fuji RAF / GIF
// ============================================================================

pub(crate) fn probe_tiff_bytes(bytes: &[u8]) -> MediaMetaProbe {
    let t = parse_tiff_full(bytes);
    let ai = tiff_result_to_ai(&t);
    let mut media_flags = 0u32;
    if t.is_raw {
        media_flags |= MEDIA_FLAG_RAW;
    }
    if t.xmp_text.as_deref().is_some_and(xmp_indicates_hdr_gain_map) {
        media_flags |= MEDIA_FLAG_HDR;
    }
    MediaMetaProbe {
        exif: t.exif,
        ai,
        media_flags,
        frame_count: 1,
        color_profile: t.color_profile,
        raw_preview_offset: t.raw_preview_offset,
        raw_preview_len: t.raw_preview_len,
        live_photo_content_id: t.apple_content_id,
        ..Default::default()
    }
}

pub(crate) fn probe_tiff_reader<R: Read + Seek>(r: &mut R, total_len: u64) -> MediaMetaProbe {
    let total = total_len as usize;
    let first_win = total.min(256 * 1024);
    if first_win < 8 || r.seek(SeekFrom::Start(0)).is_err() {
        return MediaMetaProbe::default();
    }
    let mut buf = vec![0u8; first_win];
    if r.read_exact(&mut buf).is_err() {
        return MediaMetaProbe::default();
    }
    let res = probe_tiff_bytes(&buf);
    if res.exif.is_some() || res.ai.is_some() || res.raw_preview_offset.is_some() {
        return res;
    }
    if total > first_win {
        let big_win = total.min(2 * 1024 * 1024);
        let mut extra = vec![0u8; big_win - first_win];
        if r.read_exact(&mut extra).is_ok() {
            buf.extend_from_slice(&extra);
            return probe_tiff_bytes(&buf);
        }
    }
    res
}

/// Pure-Rust Fuji RAF extractor: `"FUJIFILMCCD-RAW "` -> embedded JPEG offset/len at [84..92].
pub(crate) fn probe_raf_source<S: ByteSource>(src: &mut S) -> MediaMetaProbe {
    let mut out = MediaMetaProbe {
        media_flags: MEDIA_FLAG_RAW,
        ..Default::default()
    };
    let total = src.total_len();
    let Some(hdr) = src.read_range(0, total.min(96)) else {
        return out;
    };
    if hdr.len() < 92 {
        return out;
    }
    let jpeg_off = u32::from_be_bytes([hdr[84], hdr[85], hdr[86], hdr[87]]) as u64;
    let jpeg_len = u32::from_be_bytes([hdr[88], hdr[89], hdr[90], hdr[91]]) as u64;
    if jpeg_off >= 92 && jpeg_len >= 16 && jpeg_off.saturating_add(jpeg_len) <= total {
        out.raw_preview_offset = Some(jpeg_off);
        out.raw_preview_len = Some(jpeg_len);
        let read_end = jpeg_off.saturating_add(jpeg_len.min(256 * 1024));
        if let Some(jbuf) = src.read_range(jpeg_off, read_end) {
            if jbuf.len() >= 2 && jbuf[0] == 0xFF && jbuf[1] == 0xD8 {
                let mut cur = std::io::Cursor::new(jbuf.as_slice());
                let jp = probe_jpeg_reader(&mut cur);
                out.exif = jp.exif;
                out.color_profile = jp.color_profile;
                out.media_flags |= jp.media_flags;
            }
        }
    }
    out
}

/// Fast pure-Rust GIF frame-count & transparency scanner (skips LZW sub-blocks without decoding pixels).
pub(crate) fn probe_gif_bytes(bytes: &[u8]) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if bytes.len() < 13 {
        return out;
    }
    let packed = bytes[10];
    let mut pos = 13usize;
    if (packed & 0x80) != 0 {
        pos = pos.saturating_add(3usize * (1usize << ((packed & 0x07) + 1)));
    }
    let mut frames = 0u32;
    let mut has_alpha = false;
    let mut steps = 0usize;
    while pos < bytes.len() && steps < 8192 {
        steps += 1;
        match bytes[pos] {
            0x3B => break,
            0x2C => {
                frames = frames.saturating_add(1);
                if frames >= 2000 || pos + 10 > bytes.len() {
                    break;
                }
                let l_packed = bytes[pos + 9];
                pos += 10;
                if (l_packed & 0x80) != 0 {
                    pos = pos.saturating_add(3usize * (1usize << ((l_packed & 0x07) + 1)));
                }
                if pos >= bytes.len() {
                    break;
                }
                pos += 1;
                while pos < bytes.len() {
                    let sub = bytes[pos] as usize;
                    pos += 1;
                    if sub == 0 {
                        break;
                    }
                    pos = pos.saturating_add(sub);
                }
            }
            0x21 => {
                if pos + 2 > bytes.len() {
                    break;
                }
                let label = bytes[pos + 1];
                pos += 2;
                if label == 0xF9 && pos + 5 <= bytes.len() && bytes[pos] == 4 && (bytes[pos + 1] & 0x01) != 0 {
                    has_alpha = true;
                }
                while pos < bytes.len() {
                    let sub = bytes[pos] as usize;
                    pos += 1;
                    if sub == 0 {
                        break;
                    }
                    pos = pos.saturating_add(sub);
                }
            }
            _ => break,
        }
    }
    out.frame_count = frames.max(1);
    if frames > 1 {
        out.media_flags |= MEDIA_FLAG_ANIMATED;
    }
    if has_alpha {
        out.media_flags |= MEDIA_FLAG_HAS_ALPHA;
    }
    out
}

pub(crate) fn probe_gif_reader<R: Read + Seek>(r: &mut R) -> MediaMetaProbe {
    let buf = read_bounded_prefix(r, 4 * 1024 * 1024);
    probe_gif_bytes(&buf)
}

// ============================================================================
// Unified WebP RIFF Walker
// ============================================================================

pub(crate) fn parse_webp_exif_orientation<S: ByteSource>(src: &mut S) -> Option<u16> {
    let total = src.total_len();
    let mut pos = 12u64;
    for _ in 0..64 {
        if pos + 8 > total {
            break;
        }
        let hdr = src.read_range(pos, pos + 8)?;
        let sz = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as u64;
        if &hdr[0..4] == b"EXIF" && (8..=131_072).contains(&sz) && pos + 8 + sz <= total {
            let buf = src.read_range(pos + 8, pos + 8 + sz)?;
            let slice = buf.strip_prefix(b"Exif\0\0").unwrap_or(&buf);
            return parse_tiff_ifd0_slice(slice).and_then(|t| t.orientation);
        }
        let step = 8u64.saturating_add(sz).saturating_add(sz & 1);
        if step < 8 {
            break;
        }
        pos = pos.saturating_add(step);
    }
    None
}

pub(crate) fn probe_webp_source<S: ByteSource>(src: &mut S) -> MediaMetaProbe {
    let total = src.total_len();
    let mut pos = 12u64;
    let mut out = MediaMetaProbe::default();
    let mut anmf_frames = 0u32;
    let mut has_anim_chunk = false;

    for _ in 0..4096 {
        if pos + 8 > total {
            break;
        }
        let Some(hdr) = src.read_range(pos, pos + 8) else {
            break;
        };
        let fourcc = &hdr[0..4];
        let sz = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as u64;
        let body = pos + 8;
        if body.checked_add(sz).is_some_and(|e| e <= total) {
            match fourcc {
                b"VP8X" if sz >= 4 => {
                    if let Some(fl) = src.read_range(body, body + 4) {
                        if (fl[0] & 0x10) != 0 {
                            out.media_flags |= MEDIA_FLAG_HAS_ALPHA;
                        }
                        if (fl[0] & 0x02) != 0 {
                            has_anim_chunk = true;
                        }
                    }
                }
                b"ALPH" => out.media_flags |= MEDIA_FLAG_HAS_ALPHA,
                b"ANIM" => has_anim_chunk = true,
                b"ANMF" => anmf_frames = anmf_frames.saturating_add(1),
                b"ICCP" if (132..=262_144).contains(&sz) => {
                    if let Some(buf) = src.read_range(body, body + sz) {
                        if let Some(cp) = parse_icc_profile_name(&buf) {
                            out.color_profile = Some(cp);
                        }
                    }
                }
                b"EXIF" if (8..=262_144).contains(&sz) => {
                    if let Some(buf) = src.read_range(body, body + sz) {
                        let slice = buf.strip_prefix(b"Exif\0\0").unwrap_or(&buf);
                        let t = parse_tiff_full(slice);
                        if out.exif.is_none() {
                            out.exif = t.exif.clone();
                        }
                        if out.ai.is_none() {
                            out.ai = tiff_result_to_ai(&t);
                        }
                        if out.color_profile.is_none() {
                            out.color_profile = t.color_profile;
                        }
                    }
                }
                b"XMP " if (16..=524_288).contains(&sz) => {
                    if let Some(buf) = src.read_range(body, body + sz) {
                        let xmp = String::from_utf8_lossy(&buf);
                        if xmp_indicates_hdr_gain_map(&xmp) {
                            out.media_flags |= MEDIA_FLAG_HDR;
                        }
                        if out.ai.is_none() {
                            out.ai = extract_ai_from_xmp_text(&xmp);
                        }
                    }
                }
                b"C2PA" | b"JUMB" => {
                    out.has_c2pa = true;
                    if sz <= MAX_C2PA_BYTES as u64 {
                        if let Some(buf) = src.read_range(body, body + sz) {
                            if let Some(c2pa) = verify_c2pa_with_source(&buf, src) {
                                out.c2pa = Some(c2pa);
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        let step = 8u64.saturating_add(sz).saturating_add(sz & 1);
        if step < 8 {
            break;
        }
        pos = pos.saturating_add(step);
    }

    if anmf_frames > 1 {
        out.frame_count = anmf_frames;
        out.media_flags |= MEDIA_FLAG_ANIMATED;
    } else if has_anim_chunk && anmf_frames == 1 {
        // Single-frame VP8X+ANIM is effectively a static image; never flag as animated.
        out.frame_count = 1;
    }
    out
}

// ============================================================================
// Unified PNG Chunk Walker (eXIf / tEXt / zTXt / iTXt / iCCP / cICP / acTL)
// ============================================================================

fn parse_png_text_chunk(ctype: &[u8; 4], payload: &[u8]) -> Option<(String, String)> {
    match ctype {
        b"tEXt" => {
            let nul = payload.iter().position(|&b| b == 0)?;
            Some((decode_latin1(&payload[..nul]), decode_latin1(&payload[nul + 1..])))
        }
        b"zTXt" => {
            let nul = payload.iter().position(|&b| b == 0)?;
            if nul + 2 > payload.len() || payload[nul + 1] != 0 {
                return None;
            }
            let inflated = inflate_zlib(&payload[nul + 2..], MAX_ZLIB_OUTPUT_BYTES).ok()?;
            Some((decode_latin1(&payload[..nul]), decode_latin1(&inflated)))
        }
        b"iTXt" => {
            let nul1 = payload.iter().position(|&b| b == 0)?;
            if nul1 + 3 > payload.len() {
                return None;
            }
            let key = decode_latin1(&payload[..nul1]);
            let comp_flag = payload[nul1 + 1];
            let comp_method = payload[nul1 + 2];
            let rest = &payload[nul1 + 3..];
            let nul2 = rest.iter().position(|&b| b == 0)?;
            let rest2 = &rest[nul2 + 1..];
            let nul3 = rest2.iter().position(|&b| b == 0)?;
            let text_bytes = &rest2[nul3 + 1..];
            let val = if comp_flag == 1 {
                if comp_method != 0 {
                    return None;
                }
                let inflated = inflate_zlib(text_bytes, MAX_ZLIB_OUTPUT_BYTES).ok()?;
                String::from_utf8_lossy(&inflated).into_owned()
            } else {
                String::from_utf8_lossy(text_bytes).into_owned()
            };
            Some((key, val))
        }
        _ => None,
    }
}

fn parse_png_iccp_profile(payload: &[u8]) -> Option<String> {
    let nul = payload.iter().position(|&b| b == 0)?;
    let pname = decode_latin1(&payload[..nul]);
    if nul + 2 < payload.len() && payload[nul + 1] == 0 {
        if let Ok(icc) = inflate_zlib(&payload[nul + 2..], 262_144) {
            if let Some(cp) = parse_icc_profile_name(&icc) {
                return Some(cp);
            }
        }
    }
    let low = pname.to_ascii_lowercase();
    if low.contains("p3") {
        Some("Display P3".to_string())
    } else if low.contains("adobe") {
        Some("Adobe RGB".to_string())
    } else if low.contains("2020") {
        Some("Rec.2020".to_string())
    } else if !pname.trim().is_empty() {
        Some(pname.trim().to_string())
    } else {
        None
    }
}

pub(crate) fn probe_png_source<S: ByteSource>(src: &mut S) -> MediaMetaProbe {
    let total = src.total_len();
    let mut pos = 8u64;
    let mut out = MediaMetaProbe::default();
    let mut text_chunks: Vec<(String, String)> = Vec::new();

    for _ in 0..4096 {
        if pos + 12 > total {
            break;
        }
        let Some(hdr) = src.read_range(pos, pos + 8) else {
            break;
        };
        let len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let ctype = [hdr[4], hdr[5], hdr[6], hdr[7]];
        let body = pos + 8;
        let Some(nxt) = body.checked_add(len).and_then(|v| v.checked_add(4)) else {
            break;
        };
        if nxt > total || nxt <= pos || &ctype == b"IEND" {
            break;
        }
        let want_read = match &ctype {
            b"IHDR" => (13..=64).contains(&len),
            b"tRNS" => {
                out.media_flags |= MEDIA_FLAG_HAS_ALPHA;
                false
            }
            b"cLLI" | b"mDCV" => {
                out.media_flags |= MEDIA_FLAG_HDR;
                false
            }
            b"caBX" => {
                out.has_c2pa = true;
                len <= MAX_C2PA_BYTES as u64
            }
            b"acTL" => (4..=64).contains(&len),
            b"cICP" => (4..=32).contains(&len),
            b"iCCP" => out.color_profile.is_none() && len <= 262_144,
            b"eXIf" => out.exif.is_none() && len <= MAX_CHUNK_PAYLOAD_BYTES as u64,
            b"tEXt" | b"zTXt" | b"iTXt" => len <= MAX_CHUNK_PAYLOAD_BYTES as u64,
            _ => false,
        };
        if want_read {
            if let Some(payload) = src.read_range(body, body + len) {
                match &ctype {
                    b"IHDR" if payload.len() >= 13 => {
                        if payload[9] == 4 || payload[9] == 6 {
                            out.media_flags |= MEDIA_FLAG_HAS_ALPHA;
                        }
                    }
                    b"acTL" if payload.len() >= 4 => {
                        let nf = u32::from_be_bytes([payload[0], payload[1], payload[2], payload[3]]);
                        if nf > 1 {
                            out.frame_count = nf;
                            out.media_flags |= MEDIA_FLAG_ANIMATED;
                        }
                    }
                    b"cICP" if payload.len() >= 4 => {
                        if payload[1] == 16 || payload[1] == 18 {
                            out.media_flags |= MEDIA_FLAG_HDR;
                        }
                        if payload[0] == 9 {
                            out.color_profile = Some("Rec.2020".to_string());
                        } else if payload[0] == 12 {
                            out.color_profile = Some("Display P3".to_string());
                        }
                    }
                    b"iCCP" => out.color_profile = parse_png_iccp_profile(&payload),
                    b"caBX" => {
                        if let Some(c2pa) = verify_c2pa_with_source(&payload, src) {
                            out.c2pa = Some(c2pa);
                        }
                    }
                    b"eXIf" => {
                        let t = parse_tiff_full(&payload);
                        out.exif = t.exif.clone();
                        if out.ai.is_none() {
                            out.ai = tiff_result_to_ai(&t);
                        }
                        if out.color_profile.is_none() {
                            out.color_profile = t.color_profile;
                        }
                    }
                    _ => {
                        if let Some(pair) = parse_png_text_chunk(&ctype, &payload) {
                            if pair.0.eq_ignore_ascii_case("XML:com.adobe.xmp")
                                && xmp_indicates_hdr_gain_map(&pair.1)
                            {
                                out.media_flags |= MEDIA_FLAG_HDR;
                            }
                            text_chunks.push(pair);
                        }
                    }
                }
            }
        }
        pos = nxt;
    }

    if let Some(ai) = extract_ai_from_text_chunks(&text_chunks) {
        out.ai = Some(ai);
    }
    out
}
