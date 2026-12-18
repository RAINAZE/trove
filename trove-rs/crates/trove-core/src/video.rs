//! Zero-dependency video container probe (ISO BMFF mp4/mov, Matroska/WebM EBML, RIFF avi)
//! aligned with `src/eagle_video.py` and Trove Video Management Mode (v0.9+).

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

#[derive(Debug, Clone, Default)]
pub struct VideoProbe {
    pub width: u32,
    pub height: u32,
    pub resolution_width: u32,
    pub resolution_height: u32,
    pub rotation_deg: u16,
    pub duration: Option<f64>,
    pub codec: Option<String>,
    pub fps: Option<f64>,
    pub is_vfr: bool,
    pub bitrate_kbps: Option<u32>,
    pub bit_depth: Option<u8>,
    pub is_hdr: bool,
    pub hdr_transfer: Option<String>,
    pub color_profile: Option<String>,
    pub log_profile: Option<String>,
    pub has_alpha: bool,
    pub has_audio: Option<bool>,
    pub audio_codec: Option<String>,
    pub audio_channels: Option<u16>,
    pub audio_sample_rate: Option<u32>,
    pub audio_bits_per_sample: Option<u16>,
    pub start_timecode: Option<String>,
    pub camera_make_model: Option<String>,
    pub reel_name: Option<String>,
    pub gps_lat: Option<f64>,
    pub gps_lon: Option<f64>,
    pub has_c2pa: bool,
    pub ai_comment_meta: Option<crate::meta_probe::AiMeta>,
}

const MAX_DURATION: f64 = 1e7;

fn read_range<R: Read + Seek>(r: &mut R, start: u64, end: u64) -> Option<Vec<u8>> {
    if end <= start || (end - start) > 16 * 1024 * 1024 {
        return None;
    }
    r.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = vec![0u8; (end - start) as usize];
    r.read_exact(&mut buf).ok()?;
    Some(buf)
}

pub(crate) fn parse_iso6709_gps(s: &str) -> Option<(f64, f64)> {
    // Format: "+35.6812+139.7671/" or "+35.6812-139.7671+040.0/"
    let clean = s.trim().trim_end_matches('/');
    let bytes = clean.as_bytes();
    if bytes.len() < 4 || (bytes[0] != b'+' && bytes[0] != b'-') {
        return None;
    }
    let split1 = (1..bytes.len()).find(|&i| bytes[i] == b'+' || bytes[i] == b'-')?;
    let third_sign = ((split1 + 1)..bytes.len())
        .find(|&i| bytes[i] == b'+' || bytes[i] == b'-')
        .unwrap_or(clean.len());
    let lat: f64 = clean[..split1].parse().ok()?;
    let lon: f64 = clean[split1..third_sign].parse().ok()?;
    if lat.is_finite()
        && lon.is_finite()
        && (-90.0..=90.0).contains(&lat)
        && (-180.0..=180.0).contains(&lon)
    {
        Some((lat, lon))
    } else {
        None
    }
}

// ============================================================================
// Pure-Rust Matroska / WebM (EBML) Container Probe
// ============================================================================

fn read_ebml_id(buf: &[u8], pos: &mut usize) -> Option<u32> {
    let first = *buf.get(*pos)?;
    if first == 0 {
        return None;
    }
    let len = first.leading_zeros() as usize + 1;
    if len > 4 || *pos + len > buf.len() {
        return None;
    }
    let mut val = 0u32;
    for i in 0..len {
        val = (val << 8) | (buf[*pos + i] as u32);
    }
    *pos += len;
    Some(val)
}

fn read_ebml_vint(buf: &[u8], pos: &mut usize) -> Option<u64> {
    let first = *buf.get(*pos)?;
    if first == 0 {
        return None;
    }
    let len = first.leading_zeros() as usize + 1;
    if len > 8 || *pos + len > buf.len() {
        return None;
    }
    let mask = 0xFFu8 >> len;
    let mut val = (first & mask) as u64;
    for i in 1..len {
        val = (val << 8) | (buf[*pos + i] as u64);
    }
    *pos += len;
    Some(val)
}

fn ebml_uint(slice: &[u8]) -> u64 {
    let mut v = 0u64;
    for &b in slice.iter().take(8) {
        v = (v << 8) | (b as u64);
    }
    v
}

fn ebml_float(slice: &[u8]) -> Option<f64> {
    match slice.len() {
        4 => Some(f32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]]) as f64),
        8 => Some(f64::from_be_bytes([
            slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
        ])),
        _ => None,
    }
}

pub fn probe_ebml_bytes(buf: &[u8]) -> Option<VideoProbe> {
    if buf.len() < 16 || &buf[0..4] != &[0x1A, 0x45, 0xDF, 0xA3] {
        return None;
    }
    let mut pos = 0usize;
    let hdr_id = read_ebml_id(buf, &mut pos)?;
    if hdr_id != 0x1A45_DFA3 {
        return None;
    }
    let hdr_sz = read_ebml_vint(buf, &mut pos)? as usize;
    pos = pos.checked_add(hdr_sz)?;
    if pos >= buf.len() {
        return None;
    }

    let mut seg_end = buf.len();
    let seg_id = read_ebml_id(buf, &mut pos)?;
    if seg_id != 0x1853_8067 {
        return None;
    }
    let seg_sz = read_ebml_vint(buf, &mut pos)?;
    if seg_sz < (1u64 << 50) {
        seg_end = (pos as u64).saturating_add(seg_sz).min(buf.len() as u64) as usize;
    }

    let mut out = VideoProbe::default();
    let mut ts_scale: u64 = 1_000_000;
    let mut raw_dur: Option<f64> = None;
    let mut saw_tracks = false;
    let mut saw_audio = false;

    let mut steps = 0usize;
    while pos < seg_end && steps < 512 {
        steps += 1;
        let Some(eid) = read_ebml_id(buf, &mut pos) else { break };
        let Some(esz) = read_ebml_vint(buf, &mut pos) else { break };
        let body_start = pos;
        let body_end = (body_start as u64).saturating_add(esz).min(seg_end as u64) as usize;
        if body_end <= body_start && esz > 0 {
            break;
        }
        match eid {
            0x1549_A966 => {
                // Info
                let mut p = body_start;
                while p < body_end {
                    let Some(cid) = read_ebml_id(buf, &mut p) else { break };
                    let Some(csz) = read_ebml_vint(buf, &mut p) else { break };
                    let cend = (p as u64).saturating_add(csz).min(body_end as u64) as usize;
                    match cid {
                        0x2A_D7B1 => {
                            let s = ebml_uint(&buf[p..cend]);
                            if s > 0 {
                                ts_scale = s;
                            }
                        }
                        0x4489 => {
                            raw_dur = ebml_float(&buf[p..cend]);
                        }
                        _ => {}
                    }
                    p = cend;
                }
            }
            0x1654_AE6B => {
                // Tracks
                saw_tracks = true;
                let mut p = body_start;
                while p < body_end {
                    let Some(tid) = read_ebml_id(buf, &mut p) else { break };
                    let Some(tsz) = read_ebml_vint(buf, &mut p) else { break };
                    let tend = (p as u64).saturating_add(tsz).min(body_end as u64) as usize;
                    if tid == 0xAE {
                        // TrackEntry
                        let mut tp = p;
                        let mut track_type = 0u64;
                        let mut codec_id: Option<String> = None;
                        let mut default_dur_ns: u64 = 0;
                        let mut vw = 0u32;
                        let mut vh = 0u32;
                        let mut v_hdr = false;
                        let mut v_hdr_transfer: Option<String> = None;
                        let mut v_color_profile: Option<String> = None;
                        let mut v_bit_depth: Option<u8> = None;
                        let mut v_alpha = false;
                        let mut a_sr: Option<u32> = None;
                        let mut a_ch: Option<u16> = None;
                        let mut a_bps: Option<u16> = None;
                        while tp < tend {
                            let Some(fid) = read_ebml_id(buf, &mut tp) else { break };
                            let Some(fsz) = read_ebml_vint(buf, &mut tp) else { break };
                            let fend = (tp as u64).saturating_add(fsz).min(tend as u64) as usize;
                            match fid {
                                0x83 => track_type = ebml_uint(&buf[tp..fend]),
                                0x86 => {
                                    if let Ok(s) = std::str::from_utf8(&buf[tp..fend]) {
                                        codec_id = Some(s.trim_end_matches('\0').to_string());
                                    }
                                }
                                0x23_E383 => {
                                    default_dur_ns = ebml_uint(&buf[tp..fend]);
                                }
                                0xE0 => {
                                    // Video sub-element
                                    let mut vp = tp;
                                    while vp < fend {
                                        let Some(vid) = read_ebml_id(buf, &mut vp) else { break };
                                        let Some(vsz) = read_ebml_vint(buf, &mut vp) else { break };
                                        let vend = (vp as u64).saturating_add(vsz).min(fend as u64) as usize;
                                        match vid {
                                            0xB0 => vw = ebml_uint(&buf[vp..vend]) as u32,
                                            0xBA => vh = ebml_uint(&buf[vp..vend]) as u32,
                                            0x53C0 => {
                                                // AlphaMode (1 = alpha present)
                                                if ebml_uint(&buf[vp..vend]) == 1 {
                                                    v_alpha = true;
                                                }
                                            }
                                            0x55B0 => {
                                                // Colour
                                                let mut cp = vp;
                                                while cp < vend {
                                                    let Some(col_id) = read_ebml_id(buf, &mut cp) else { break };
                                                    let Some(col_sz) = read_ebml_vint(buf, &mut cp) else { break };
                                                    let col_end = (cp as u64).saturating_add(col_sz).min(vend as u64) as usize;
                                                    match col_id {
                                                        0x55B2 => {
                                                            let bd = ebml_uint(&buf[cp..col_end]) as u8;
                                                            if matches!(bd, 8 | 10 | 12 | 16) {
                                                                v_bit_depth = Some(bd);
                                                            }
                                                        }
                                                        0x55BA => {
                                                            let tr = ebml_uint(&buf[cp..col_end]);
                                                            if tr == 16 {
                                                                v_hdr = true;
                                                                v_hdr_transfer = Some("PQ".to_string());
                                                            } else if tr == 18 {
                                                                v_hdr = true;
                                                                v_hdr_transfer = Some("HLG".to_string());
                                                            }
                                                        }
                                                        0x55BB => {
                                                            let pr = ebml_uint(&buf[cp..col_end]);
                                                            if pr == 9 {
                                                                v_color_profile = Some("Rec.2020".to_string());
                                                            } else if pr == 12 {
                                                                v_color_profile = Some("Display P3".to_string());
                                                            } else if pr == 1 {
                                                                v_color_profile = Some("Rec.709".to_string());
                                                            }
                                                        }
                                                        _ => {}
                                                    }
                                                    cp = col_end;
                                                }
                                            }
                                            _ => {}
                                        }
                                        vp = vend;
                                    }
                                }
                                0xE1 => {
                                    // Audio sub-element
                                    let mut ap = tp;
                                    while ap < fend {
                                        let Some(aid) = read_ebml_id(buf, &mut ap) else { break };
                                        let Some(asz) = read_ebml_vint(buf, &mut ap) else { break };
                                        let aend = (ap as u64).saturating_add(asz).min(fend as u64) as usize;
                                        match aid {
                                            0xB5 => {
                                                if let Some(sr_f) = ebml_float(&buf[ap..aend]) {
                                                    let sr = sr_f.round() as u32;
                                                    if (8_000..=384_000).contains(&sr) {
                                                        a_sr = Some(sr);
                                                    }
                                                }
                                            }
                                            0x9F => {
                                                let ch = ebml_uint(&buf[ap..aend]) as u16;
                                                if ch > 0 && ch <= 16 {
                                                    a_ch = Some(ch);
                                                }
                                            }
                                            0x6264 => {
                                                let bps = ebml_uint(&buf[ap..aend]) as u16;
                                                if bps > 0 && bps <= 64 {
                                                    a_bps = Some(bps);
                                                }
                                            }
                                            _ => {}
                                        }
                                        ap = aend;
                                    }
                                }
                                _ => {}
                            }
                            tp = fend;
                        }
                        if (track_type == 1 || vw > 0) && out.width == 0 {
                            out.width = vw;
                            out.height = vh;
                            out.resolution_width = vw;
                            out.resolution_height = vh;
                            out.is_hdr |= v_hdr;
                            if out.hdr_transfer.is_none() {
                                out.hdr_transfer = v_hdr_transfer;
                            }
                            if out.color_profile.is_none() {
                                out.color_profile = v_color_profile;
                            }
                            if out.bit_depth.is_none() {
                                out.bit_depth = v_bit_depth;
                            }
                            out.has_alpha |= v_alpha;
                            if default_dur_ns > 0 && out.fps.is_none() {
                                let fps = 1e9 / (default_dur_ns as f64);
                                if (1.0..=1000.0).contains(&fps) {
                                    out.fps = Some((fps * 100.0).round() / 100.0);
                                }
                            }
                            if let Some(cid) = codec_id {
                                let norm = match cid.as_str() {
                                    "V_VP9" => "vp9".to_string(),
                                    "V_VP8" => "vp8".to_string(),
                                    "V_AV1" => "av1".to_string(),
                                    "V_MPEG4/ISO/AVC" => "h264".to_string(),
                                    "V_MPEGH/ISO/HEVC" => "hevc".to_string(),
                                    "V_MPEGI/ISO/VVC" => "vvc".to_string(),
                                    "V_PRORES" => "prores".to_string(),
                                    "V_FFV1" => "ffv1".to_string(),
                                    "V_MJPEG" => "mjpeg".to_string(),
                                    "V_THEORA" => "theora".to_string(),
                                    "V_MPEG2" => "mpeg2".to_string(),
                                    "V_MPEG1" => "mpeg1".to_string(),
                                    "V_MPEG4/ISO/ASP" | "V_MPEG4/ISO/SP" => "mpeg4".to_string(),
                                    _ => cid,
                                };
                                out.codec = Some(norm);
                            }
                        } else if track_type == 2 {
                            saw_audio = true;
                            if out.audio_sample_rate.is_none() {
                                out.audio_sample_rate = a_sr;
                            }
                            if out.audio_channels.is_none() {
                                out.audio_channels = a_ch;
                            }
                            if out.audio_bits_per_sample.is_none() {
                                out.audio_bits_per_sample = a_bps;
                            }
                            if out.audio_codec.is_none() {
                                if let Some(cid) = codec_id {
                                    let norm = match cid.as_str() {
                                        "A_OPUS" => "opus".to_string(),
                                        "A_VORBIS" => "vorbis".to_string(),
                                        "A_AAC" | "A_AAC/MPEG4/LC" | "A_AAC/MPEG4/SBR" => "aac".to_string(),
                                        "A_FLAC" => "flac".to_string(),
                                        "A_ALAC" => "alac".to_string(),
                                        "A_MPEG/L3" => "mp3".to_string(),
                                        "A_AC3" => "ac3".to_string(),
                                        "A_EAC3" => "eac3".to_string(),
                                        "A_TRUEHD" => "truehd".to_string(),
                                        "A_DTS" | "A_DTS/EXPRESS" | "A_DTS/LOSSLESS" => "dts".to_string(),
                                        s if s.starts_with("A_PCM/") => "lpcm".to_string(),
                                        _ => cid.to_ascii_lowercase(),
                                    };
                                    out.audio_codec = Some(norm);
                                }
                            }
                        }
                    }
                    p = tend;
                }
            }
            0x1F43_B675 => break, // Cluster reached -> header done
            _ => {}
        }
        if esz >= (1u64 << 50) {
            break;
        }
        pos = body_end;
    }

    if saw_tracks {
        out.has_audio = Some(saw_audio);
    }

    if let Some(d) = raw_dur {
        let secs = (d * ts_scale as f64) / 1e9;
        if secs > 0.0 && secs < MAX_DURATION {
            out.duration = Some(secs);
        }
    }

    if out.duration.is_some() || out.width > 0 {
        Some(out)
    } else {
        None
    }
}

/// Probe an already-open video container (`ISO BMFF` / `EBML` / `RIFF AVI`) without re-opening the file.
pub(crate) fn probe_video_reader<R: Read + Seek>(
    r: &mut R,
    total: u64,
    head: &[u8],
) -> Option<VideoProbe> {
    let n = head.len();
    if n >= 8 {
        let box_sz = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as u64;
        let box_typ = &head[4..8];
        let is_ftyp = n >= 12 && box_typ == b"ftyp";
        let is_qt_no_ftyp = matches!(box_typ, b"wide" | b"moov" | b"mdat" | b"free" | b"skip" | b"pnot")
            && (box_sz == 0 || box_sz == 1 || (box_sz >= 8 && box_sz <= total));
        if is_ftyp || is_qt_no_ftyp {
            let mut src = crate::meta_probe::io::ReaderSource::new(r, total);
            return crate::meta_probe::isobmff::probe_isobmff_video(&mut src);
        }
    }
    if n >= 4 && &head[0..4] == &[0x1A, 0x45, 0xDF, 0xA3] {
        // MKV / WebM EBML header (check first 512 KiB; if Tracks/Info sit at tail, also follow SeekHead).
        if let Some(buf) = read_range(r, 0, total.min(512 * 1024)) {
            let mut vp_opt = probe_ebml_bytes(&buf);
            // If Tracks lived after Cluster (or beyond 512 KiB, e.g. large font attachments),
            // check the last 256 KiB tail window where muxers commonly place Tracks/Info.
            if vp_opt.as_ref().is_none_or(|v| v.width == 0 || v.codec.is_none()) && total > 512 * 1024 {
                let tail_start = total.saturating_sub(256 * 1024);
                if let Some(tail) = read_range(r, tail_start, total) {
                    if let Some(tpos) = tail.windows(4).position(|w| w == &[0x16, 0x54, 0xAE, 0x6B]) {
                        let mut synth = Vec::with_capacity(16 + (tail.len() - tpos));
                        synth.extend_from_slice(&[0x1A, 0x45, 0xDF, 0xA3, 0x80]); // empty EBML
                        synth.extend_from_slice(&[0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]); // Segment unknown len
                        synth.extend_from_slice(&tail[tpos..]);
                        if let Some(tail_vp) = probe_ebml_bytes(&synth) {
                            match vp_opt.as_mut() {
                                Some(vp) => {
                                    if vp.width == 0 {
                                        vp.width = tail_vp.width;
                                        vp.height = tail_vp.height;
                                        vp.resolution_width = tail_vp.resolution_width;
                                        vp.resolution_height = tail_vp.resolution_height;
                                    }
                                    if vp.codec.is_none() { vp.codec = tail_vp.codec; }
                                    if vp.fps.is_none() { vp.fps = tail_vp.fps; }
                                    if vp.bit_depth.is_none() { vp.bit_depth = tail_vp.bit_depth; }
                                    if vp.color_profile.is_none() { vp.color_profile = tail_vp.color_profile; }
                                    if vp.hdr_transfer.is_none() { vp.hdr_transfer = tail_vp.hdr_transfer; }
                                    vp.is_hdr |= tail_vp.is_hdr;
                                    vp.has_alpha |= tail_vp.has_alpha;
                                    if vp.has_audio.is_none() { vp.has_audio = tail_vp.has_audio; }
                                    if vp.audio_codec.is_none() { vp.audio_codec = tail_vp.audio_codec; }
                                }
                                None => vp_opt = Some(tail_vp),
                            }
                        }
                    }
                }
            }
            if let Some(mut vp) = vp_opt {
                if vp.bitrate_kbps.is_none() {
                    if let Some(d) = vp.duration.filter(|&d| d > 0.05) {
                        let br = ((total as f64 * 8.0) / (d * 1000.0)).round();
                        if br.is_finite() && br >= 1.0 && br < 10_000_000.0 {
                            vp.bitrate_kbps = Some(br as u32);
                        }
                    }
                }
                return Some(vp);
            }
        }
    }
    // IVF elementary video container ("DKIF", 32-byte header: FourCC AV01/VP90/VP80, w, h, fps)
    if n >= 32 && &head[0..4] == b"DKIF" {
        let w = u16::from_le_bytes([head[12], head[13]]) as u32;
        let h = u16::from_le_bytes([head[14], head[15]]) as u32;
        if w > 0 && h > 0 {
            let rate = u32::from_le_bytes([head[16], head[17], head[18], head[19]]) as f64;
            let scale = u32::from_le_bytes([head[20], head[21], head[22], head[23]]) as f64;
            let num_frames = u32::from_le_bytes([head[24], head[25], head[26], head[27]]) as f64;
            let fps = if rate > 0.0 && scale > 0.0 {
                let f = rate / scale;
                (1.0..=1000.0).contains(&f).then_some((f * 100.0).round() / 100.0)
            } else {
                None
            };
            let dur = fps
                .filter(|&f| f > 0.0 && num_frames > 0.0)
                .map(|f| num_frames / f)
                .filter(|&d| d > 0.0 && d < MAX_DURATION);
            let codec = match &head[8..12] {
                b"AV01" => Some("av1".to_string()),
                b"VP90" => Some("vp9".to_string()),
                b"VP80" => Some("vp8".to_string()),
                _ => None,
            };
            return Some(VideoProbe {
                width: w,
                height: h,
                resolution_width: w,
                resolution_height: h,
                duration: dur,
                codec,
                fps,
                has_audio: Some(false),
                ..Default::default()
            });
        }
    }
    if n >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"AVI " {
        // Basic AVIMAINHEADER + stream headers parse
        if let Some(buf) = read_range(r, 12, total.min(16_384)) {
            if let Some(pos) = buf.windows(4).position(|w| w == b"avih") {
                let p = pos + 8;
                if p + 40 <= buf.len() {
                    let us_per_frame = u32::from_le_bytes([buf[p], buf[p + 1], buf[p + 2], buf[p + 3]]) as f64;
                    let total_frames = u32::from_le_bytes([buf[p + 16], buf[p + 17], buf[p + 18], buf[p + 19]]) as f64;
                    let w = u32::from_le_bytes([buf[p + 32], buf[p + 33], buf[p + 34], buf[p + 35]]);
                    let h = u32::from_le_bytes([buf[p + 36], buf[p + 37], buf[p + 38], buf[p + 39]]);
                    let mut vp = VideoProbe {
                        width: w,
                        height: h,
                        resolution_width: w,
                        resolution_height: h,
                        ..Default::default()
                    };
                    if us_per_frame > 0.0 && total_frames > 0.0 {
                        let d = (us_per_frame * total_frames) / 1e6;
                        if d > 0.0 && d < MAX_DURATION {
                            vp.duration = Some(d);
                            if d > 0.05 {
                                let br = ((total as f64 * 8.0) / (d * 1000.0)).round();
                                if br.is_finite() && br >= 1.0 && br < 10_000_000.0 {
                                    vp.bitrate_kbps = Some(br as u32);
                                }
                            }
                        }
                        let fps = 1e6 / us_per_frame;
                        if (1.0..=240.0).contains(&fps) {
                            vp.fps = Some((fps * 100.0).round() / 100.0);
                        }
                    }
                    let mut saw_vids = false;
                    let mut saw_auds = false;
                    for (i, w4) in buf.windows(4).enumerate() {
                        if w4 == b"strh" && i + 16 <= buf.len() {
                            let fcc_type = &buf[i + 8..i + 12];
                            let fcc_handler = &buf[i + 12..i + 16];
                            if fcc_type == b"vids" {
                                saw_vids = true;
                                if vp.codec.is_none() {
                                    let low = String::from_utf8_lossy(fcc_handler).to_ascii_lowercase();
                                    let norm = match low.as_str() {
                                        "h264" | "avc1" | "x264" => Some("h264"),
                                        "hevc" | "hvc1" | "x265" => Some("hevc"),
                                        "mjpg" | "jpeg" => Some("mjpeg"),
                                        "vp90" => Some("vp9"),
                                        "vp80" => Some("vp8"),
                                        "av01" => Some("av1"),
                                        "xvid" | "divx" | "dx50" => Some("mpeg4"),
                                        _ => None,
                                    };
                                    if let Some(c) = norm {
                                        vp.codec = Some(c.to_string());
                                    }
                                }
                            } else if fcc_type == b"auds" {
                                saw_auds = true;
                            }
                        }
                    }
                    if saw_vids || saw_auds {
                        vp.has_audio = Some(saw_auds);
                    }
                    return Some(vp);
                }
            }
        }
    }
    None
}

pub fn probe_video(path: &Path) -> Option<VideoProbe> {
    let mut f = File::open(path).ok()?;
    let total = f.metadata().ok()?.len();
    let mut head = [0u8; 16];
    let n = f.read(&mut head).ok()?;
    probe_video_reader(&mut f, total, &head[..n])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::make_box;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn ebml_elem(id: &[u8], body: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(id);
        let len = body.len();
        if len < 127 {
            out.push(0x80 | (len as u8));
        } else {
            out.push(0x40 | ((len >> 8) as u8));
            out.push((len & 0xFF) as u8);
        }
        out.extend_from_slice(body);
        out
    }

    #[test]
    fn mp4_tkhd_90_degree_rotation_swaps_dims() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let path = std::env::temp_dir().join(format!("trove_vid_rot_{}_{nanos}.mp4", std::process::id()));

        let ftyp = make_box(b"ftyp", b"isom\x00\x00\x02\x00isom");
        // tkhd v0: 84 bytes body; matrix at 40..76, width at 76..80, height at 80..84
        let mut tkhd = vec![0u8; 84];
        // 90° rotation matrix: a=0, b=0x00010000, u=0, c=-0x00010000, d=0
        tkhd[44..48].copy_from_slice(&0x0001_0000i32.to_be_bytes());
        tkhd[52..56].copy_from_slice(&(-0x0001_0000i32).to_be_bytes());
        tkhd[76..80].copy_from_slice(&(1920u32 << 16).to_be_bytes());
        tkhd[80..84].copy_from_slice(&(1080u32 << 16).to_be_bytes());
        let trak = make_box(b"trak", &make_box(b"tkhd", &tkhd));
        let moov = make_box(b"moov", &trak);

        let mut data = Vec::new();
        data.extend_from_slice(&ftyp);
        data.extend_from_slice(&moov);
        fs::write(&path, &data).unwrap();

        let vp = probe_video(&path).expect("should probe rotated mp4");
        assert_eq!((vp.width, vp.height), (1080, 1920));
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn ebml_webm_mkv_duration_dims_codec_and_hdr() {
        let hdr = ebml_elem(&[0x1A, 0x45, 0xDF, 0xA3], &ebml_elem(&[0x42, 0x82], b"webm"));
        let mut info_body = Vec::new();
        info_body.extend_from_slice(&ebml_elem(&[0x2A, 0xD7, 0xB1], &1_000_000u32.to_be_bytes()));
        info_body.extend_from_slice(&ebml_elem(&[0x44, 0x89], &12_500.0f64.to_be_bytes())); // 12.5s
        let info = ebml_elem(&[0x15, 0x49, 0xA9, 0x66], &info_body);

        let colour = ebml_elem(&[0x55, 0xB0], &ebml_elem(&[0x55, 0xBA], &[16u8])); // PQ HDR
        let mut vid_body = Vec::new();
        vid_body.extend_from_slice(&ebml_elem(&[0xB0], &3840u16.to_be_bytes()));
        vid_body.extend_from_slice(&ebml_elem(&[0xBA], &2160u16.to_be_bytes()));
        vid_body.extend_from_slice(&colour);
        let mut trk_body = Vec::new();
        trk_body.extend_from_slice(&ebml_elem(&[0x83], &[1u8]));
        trk_body.extend_from_slice(&ebml_elem(&[0x86], b"V_VP9"));
        trk_body.extend_from_slice(&ebml_elem(&[0xE0], &vid_body));
        let tracks = ebml_elem(&[0x16, 0x54, 0xAE, 0x6B], &ebml_elem(&[0xAE], &trk_body));

        let mut seg_body = Vec::new();
        seg_body.extend_from_slice(&info);
        seg_body.extend_from_slice(&tracks);
        let seg = ebml_elem(&[0x18, 0x53, 0x80, 0x67], &seg_body);

        let mut webm = hdr;
        webm.extend_from_slice(&seg);
        let vp = probe_ebml_bytes(&webm).expect("should probe webm");
        assert_eq!((vp.width, vp.height), (3840, 2160));
        assert!((vp.duration.unwrap() - 12.5).abs() < 1e-6);
        assert_eq!(vp.codec.as_deref(), Some("vp9"));
        assert!(vp.is_hdr);
    }

    #[test]
    fn wave1_video_probe_mov_without_ftyp_vfr_tmcd_alpha_ai_c2pa_and_ebml_audio() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let path = std::env::temp_dir().join(format!("trove_vid_w1_{}_{nanos}.mov", std::process::id()));

        // QuickTime .mov WITHOUT leading `ftyp` (starts with `wide` + `moov`) + top-level C2PA `uuid`
        let wide = make_box(b"wide", &[]);

        // mvhd v0: timescale=24000, duration=240000 (10.0s)
        let mut mvhd = vec![0u8; 100];
        mvhd[12..16].copy_from_slice(&24000u32.to_be_bytes());
        mvhd[16..20].copy_from_slice(&240000u32.to_be_bytes());

        // Video track: tkhd 1920x1080 + mdia(mdhd timescale=24000, hdlr=vide, minf->stbl(stsd ap4h depth=32, stts VFR))
        let mut tkhd = vec![0u8; 84];
        tkhd[76..80].copy_from_slice(&(1920u32 << 16).to_be_bytes());
        tkhd[80..84].copy_from_slice(&(1080u32 << 16).to_be_bytes());
        let mut mdhd = vec![0u8; 24];
        mdhd[12..16].copy_from_slice(&24000u32.to_be_bytes());
        mdhd[16..20].copy_from_slice(&240000u32.to_be_bytes());
        let mut hdlr_v = vec![0u8; 24];
        hdlr_v[8..12].copy_from_slice(b"vide");
        // stsd: version/flags(4) + count=1(4) + VisualSampleEntry(86 bytes: size=86, fourcc="ap4h", depth=32 at +82)
        let mut stsd_v = Vec::new();
        stsd_v.extend_from_slice(&[0u8; 4]);
        stsd_v.extend_from_slice(&1u32.to_be_bytes());
        let mut vse = vec![0u8; 86];
        vse[0..4].copy_from_slice(&86u32.to_be_bytes());
        vse[4..8].copy_from_slice(b"ap4h");
        vse[82..84].copy_from_slice(&32u16.to_be_bytes());
        stsd_v.extend_from_slice(&vse);
        // stts with 2 distinct deltas (VFR: 100 frames @ 1001, 100 frames @ 500 -> VFR!)
        let mut stts_v = Vec::new();
        stts_v.extend_from_slice(&[0u8; 4]);
        stts_v.extend_from_slice(&2u32.to_be_bytes());
        stts_v.extend_from_slice(&100u32.to_be_bytes());
        stts_v.extend_from_slice(&1001u32.to_be_bytes());
        stts_v.extend_from_slice(&100u32.to_be_bytes());
        stts_v.extend_from_slice(&500u32.to_be_bytes());
        let stbl_v = make_box(
            b"stbl",
            &[make_box(b"stsd", &stsd_v), make_box(b"stts", &stts_v)].concat(),
        );
        let minf_v = make_box(b"minf", &stbl_v);
        let mdia_v = make_box(
            b"mdia",
            &[make_box(b"mdhd", &mdhd), make_box(b"hdlr", &hdlr_v), minf_v].concat(),
        );
        let trak_v = make_box(b"trak", &[make_box(b"tkhd", &tkhd), mdia_v].concat());

        // Timecode track (`tmcd`): 01:02:03:04 at 24fps = ((1*3600 + 2*60 + 3)*24 + 4) = 89356
        let mut hdlr_tc = vec![0u8; 24];
        hdlr_tc[8..12].copy_from_slice(b"tmcd");
        let mut stsd_tc = Vec::new();
        stsd_tc.extend_from_slice(&[0u8; 4]);
        stsd_tc.extend_from_slice(&1u32.to_be_bytes());
        let mut tce = vec![0u8; 34];
        tce[0..4].copy_from_slice(&34u32.to_be_bytes());
        tce[4..8].copy_from_slice(b"tmcd");
        tce[20..24].copy_from_slice(&0u32.to_be_bytes()); // flags (non-drop)
        tce[24..28].copy_from_slice(&24000u32.to_be_bytes()); // timescale
        tce[28..32].copy_from_slice(&1000u32.to_be_bytes()); // frame duration
        tce[32] = 24; // number of frames/sec
        stsd_tc.extend_from_slice(&tce);
        let tc_frame_num: u32 = (3600 + 120 + 3) * 24 + 4;
        // Put the 4-byte tc sample inside a trailing `mdat` at known offset
        let mut stco_tc = Vec::new();
        stco_tc.extend_from_slice(&[0u8; 4]);
        stco_tc.extend_from_slice(&1u32.to_be_bytes());
        // We'll patch stco offset after assembling moov!
        stco_tc.extend_from_slice(&0u32.to_be_bytes());

        // QuickTime mdta meta (camera make/model, GPS, reel, Sora comment)
        let mut keys_body = vec![0u8; 8];
        keys_body[4..8].copy_from_slice(&4u32.to_be_bytes());
        for k in [
            b"com.apple.quicktime.make".as_slice(),
            b"com.apple.quicktime.model".as_slice(),
            b"com.apple.quicktime.location.ISO6709".as_slice(),
            b"com.apple.proapps.reel".as_slice(),
        ] {
            keys_body.extend_from_slice(&((8 + k.len()) as u32).to_be_bytes());
            keys_body.extend_from_slice(b"mdta");
            keys_body.extend_from_slice(k);
        }
        let make_mdta_item = |idx: u32, val: &[u8]| -> Vec<u8> {
            let mut data_body = vec![0u8; 8];
            data_body[3] = 1; // UTF-8
            data_body.extend_from_slice(val);
            let data_box = make_box(b"data", &data_body);
            let mut item = Vec::new();
            item.extend_from_slice(&((8 + data_box.len()) as u32).to_be_bytes());
            item.extend_from_slice(&idx.to_be_bytes());
            item.extend_from_slice(&data_box);
            item
        };
        let ilst_body = [
            make_mdta_item(1, b"Sony"),
            make_mdta_item(2, b"FX3"),
            make_mdta_item(3, b"+35.6812+139.7671/"),
            make_mdta_item(4, b"A004"),
        ]
        .concat();
        // iTunes ©cmt in udta->meta->ilst with Sora prompt
        let mut cmt_data = vec![0u8; 8];
        cmt_data[3] = 1;
        cmt_data.extend_from_slice(b"Generated by Sora: neon rain over Tokyo");
        let cmt_atom = make_box(b"\xa9cmt", &make_box(b"data", &cmt_data));
        let mut udta_meta_body = vec![0u8; 4]; // FullBox version/flags
        udta_meta_body.extend_from_slice(&make_box(b"ilst", &cmt_atom));
        let udta = make_box(b"udta", &make_box(b"meta", &udta_meta_body));
        let qt_meta = make_box(
            b"meta",
            &[make_box(b"keys", &keys_body), make_box(b"ilst", &ilst_body)].concat(),
        );

        let build_file = |tc_off: u32| -> Vec<u8> {
            let mut stco_patched = stco_tc.clone();
            stco_patched[8..12].copy_from_slice(&tc_off.to_be_bytes());
            let stbl_tc = make_box(
                b"stbl",
                &[make_box(b"stsd", &stsd_tc), make_box(b"stco", &stco_patched)].concat(),
            );
            let mdia_tc = make_box(
                b"mdia",
                &[make_box(b"hdlr", &hdlr_tc), make_box(b"minf", &stbl_tc)].concat(),
            );
            let trak_tc = make_box(b"trak", &mdia_tc);
            let moov = make_box(
                b"moov",
                &[make_box(b"mvhd", &mvhd), trak_v.clone(), trak_tc, qt_meta.clone(), udta.clone()].concat(),
            );
            // Top-level C2PA uuid box
            let c2pa_uuid: [u8; 16] = [
                0xd8, 0xfe, 0xc3, 0xd6, 0x1b, 0x0e, 0x48, 0x3c,
                0x92, 0x97, 0x58, 0x28, 0x87, 0x7e, 0xc4, 0x81,
            ];
            let uuid_box = make_box(b"uuid", &c2pa_uuid);
            let mdat = make_box(b"mdat", &tc_frame_num.to_be_bytes());
            [wide.clone(), moov, uuid_box, mdat].concat()
        };
        let draft = build_file(0);
        let tc_data_off = (draft.len() - 4) as u32;
        let final_bytes = build_file(tc_data_off);
        fs::write(&path, &final_bytes).unwrap();

        let vp = probe_video(&path).expect("must probe .mov without ftyp");
        assert_eq!((vp.width, vp.height), (1920, 1080));
        assert_eq!(vp.codec.as_deref(), Some("prores_4444"));
        assert!(vp.is_vfr, "mixed stts deltas must set is_vfr");
        assert!(vp.has_alpha, "ap4h + depth 32 must set has_alpha");
        assert_eq!(vp.bit_depth, Some(12));
        assert_eq!(vp.has_audio, Some(false), "no audio track -> Some(false)");
        assert_eq!(vp.start_timecode.as_deref(), Some("01:02:03:04"));
        assert_eq!(vp.camera_make_model.as_deref(), Some("Sony FX3"));
        assert_eq!(vp.reel_name.as_deref(), Some("A004"));
        assert!(vp.gps_lat.is_some() && vp.gps_lon.is_some());
        assert!(vp.has_c2pa, "top-level C2PA uuid must set has_c2pa");
        let ai_vid = vp
            .ai_comment_meta
            .as_ref()
            .expect("Sora comment must parse into AiMeta");
        assert_eq!(ai_vid.generator.as_deref(), Some("sora"));
        assert!(ai_vid.prompt.contains("neon rain over Tokyo"));
        let _ = fs::remove_file(&path);

        // EBML MKV with DefaultDuration (60fps), AlphaMode=1, 10-bit HLG, AND Opus stereo 48kHz audio
        let hdr = ebml_elem(&[0x1A, 0x45, 0xDF, 0xA3], &ebml_elem(&[0x42, 0x82], b"matroska"));
        let mut info_body = Vec::new();
        info_body.extend_from_slice(&ebml_elem(&[0x2A, 0xD7, 0xB1], &1_000_000u32.to_be_bytes()));
        info_body.extend_from_slice(&ebml_elem(&[0x44, 0x89], &5_000.0f64.to_be_bytes()));
        let info = ebml_elem(&[0x15, 0x49, 0xA9, 0x66], &info_body);

        let colour = ebml_elem(
            &[0x55, 0xB0],
            &[
                ebml_elem(&[0x55, 0xB2], &[10u8]), // 10-bit
                ebml_elem(&[0x55, 0xBA], &[18u8]), // HLG
            ]
            .concat(),
        );
        let vid_body = [
            ebml_elem(&[0xB0], &1920u16.to_be_bytes()),
            ebml_elem(&[0xBA], &1080u16.to_be_bytes()),
            ebml_elem(&[0x53, 0xC0], &[1u8]), // AlphaMode=1
            colour,
        ]
        .concat();
        let trk_v = ebml_elem(
            &[0xAE],
            &[
                ebml_elem(&[0x83], &[1u8]),
                ebml_elem(&[0x86], b"V_MPEGH/ISO/HEVC"),
                ebml_elem(&[0x23, 0xE3, 0x83], &16_666_667u32.to_be_bytes()), // 60 fps
                ebml_elem(&[0xE0], &vid_body),
            ]
            .concat(),
        );
        let aud_body = [
            ebml_elem(&[0xB5], &48_000.0f64.to_be_bytes()),
            ebml_elem(&[0x9F], &[2u8]),
            ebml_elem(&[0x62, 0x64], &[24u8]),
        ]
        .concat();
        let trk_a = ebml_elem(
            &[0xAE],
            &[
                ebml_elem(&[0x83], &[2u8]),
                ebml_elem(&[0x86], b"A_OPUS"),
                ebml_elem(&[0xE1], &aud_body),
            ]
            .concat(),
        );

        let mkv_with_audio = [
            hdr.clone(),
            ebml_elem(
                &[0x18, 0x53, 0x80, 0x67],
                &[info.clone(), ebml_elem(&[0x16, 0x54, 0xAE, 0x6B], &[trk_v.clone(), trk_a].concat())].concat(),
            ),
        ]
        .concat();
        let vp_a = probe_ebml_bytes(&mkv_with_audio).expect("mkv with audio");
        assert!((vp_a.fps.unwrap() - 60.0).abs() < 0.05);
        assert!(vp_a.has_alpha);
        assert_eq!(vp_a.bit_depth, Some(10));
        assert_eq!(vp_a.hdr_transfer.as_deref(), Some("HLG"));
        assert_eq!(vp_a.codec.as_deref(), Some("hevc"));
        assert_eq!(vp_a.has_audio, Some(true));
        assert_eq!(vp_a.audio_codec.as_deref(), Some("opus"));
        assert_eq!(vp_a.audio_channels, Some(2));
        assert_eq!(vp_a.audio_sample_rate, Some(48000));
        assert_eq!(vp_a.audio_bits_per_sample, Some(24));

        let mkv_silent = [
            hdr,
            ebml_elem(
                &[0x18, 0x53, 0x80, 0x67],
                &[info, ebml_elem(&[0x16, 0x54, 0xAE, 0x6B], &trk_v)].concat(),
            ),
        ]
        .concat();
        let vp_s = probe_ebml_bytes(&mkv_silent).expect("silent mkv");
        assert_eq!(vp_s.has_audio, Some(false));
    }
}
