//! Unified Schema v2/v3 entry points (`probe_file*`, `probe_bytes*`) backed by single-handle
//! generic `probe_reader` / `probe_reader_v3` (zero redundant `File::open` or double container parses).

use serde_json::json;
use std::fs::File;
use std::io::{Cursor, Read, Seek, SeekFrom};
use std::path::Path;
use trove_conditions::normalize_key_to_camelot;
use trove_store::{AssetDomainMetaRow, CompoundHint};
use trove_types::taxonomy::{
    classify_ext_v3, trait_bits, AssetDomain, AssetSubtype, CardGrammar,
};

use crate::record::{
    MEDIA_FLAG_ANIMATED, MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_HAS_GPS, MEDIA_FLAG_HDR, MEDIA_FLAG_RAW,
    MEDIA_FLAG_WIDE_GAMUT,
};
use crate::video::{probe_video_reader, VideoProbe};

use super::audio::{
    lookup_ucs_v82_cat_id, parse_ucs_from_filename, probe_aiff_reader, probe_caf_reader,
    probe_flac_reader, probe_mp3_reader, probe_ogg_reader, probe_wav_reader,
};
use super::c2pa::c2pa_meta_to_json_value;
use super::creative_tools::{
    probe_abr_reader, probe_aco_swatch_bytes, probe_ase_swatch_bytes, probe_clr_swatch_bytes,
    probe_lut_reader, probe_procreate_brush_zip, probe_procreate_swatches_zip,
    probe_safetensors_reader,
};
use super::design::{
    apply_exr_probe_v3, apply_psd_probe_v3, parse_radiance_hdr_dims, probe_ase_or_aseprite_bytes,
    probe_clip_embedded_png, probe_dotlottie_zip, probe_json_content_v3, probe_psd_from_reader,
    probe_zip_design_container, MAX_EXR_HEADER_BYTES, MAX_JSON_SNIFF_BYTES,
};
use super::doc_text::{
    detect_code_lang_from_ext, probe_cbz_zip, probe_code_or_text_bytes, probe_epub_zip,
    probe_generic_zip_archive, probe_ooxml_zip, probe_subtitle_bytes,
};
use super::font::probe_font_reader;
use super::image::{
    probe_gif_reader, probe_jpeg_reader, probe_png_source, probe_raf_source, probe_tiff_reader,
    probe_webp_source,
};
use super::io::{merge_meta_json_fields, read_bounded_prefix, ReaderSource};
use super::isobmff::{detect_log_color_space_label, probe_isobmff_with_video};
use super::spatial_3d::{
    probe_glb_reader, probe_gltf_v3, probe_mtl_v3, probe_mtlx_bytes, probe_obj_reader,
    probe_obj_v3, probe_stl_reader, probe_usdz_reader, probe_usdz_v3,
};
use super::{
    AiMeta, C2paProbeMeta, EmbeddedPreviewLoc, ExifMeta, MediaMetaProbe, MediaMetaProbeV3,
    VideoStreamMeta,
};

fn filename_hints_vfx_overlay(file_name: Option<&str>) -> bool {
    let Some(name) = file_name else {
        return false;
    };
    let low = name.to_ascii_lowercase();
    const KEYWORDS: &[&str] = &[
        "overlay", "flare", "smoke", "spark", "matte", "transition", "alpha", "vfx", "explosion",
        "dust", "bokeh", "grain", "glitch", "lightleak", "light_leak", "particle", "ember",
        "shockwave", "muzzle", "fire_fx",
    ];
    KEYWORDS.iter().any(|kw| low.contains(kw))
}

fn is_raw_ext(ext_low: &str) -> bool {
    matches!(
        ext_low,
        "dng" | "cr2" | "cr3" | "nef" | "arw" | "raf" | "orf" | "rw2" | "pef" | "srw" | "iiq"
            | "3fr" | "gpr" | "x3f" | "raw"
    )
}

fn is_isobmff_header(head: &[u8], ext_low: &str) -> bool {
    (head.len() >= 12 && &head[4..8] == b"ftyp")
        || (head.len() >= 8
            && matches!(ext_low, "mov" | "qt")
            && matches!(&head[4..8], b"wide" | b"moov" | b"mdat" | b"free" | b"skip" | b"pnot"))
}

fn is_font_magic(head: &[u8]) -> bool {
    head.len() >= 4
        && (&head[0..4] == &[0x00, 0x01, 0x00, 0x00]
            || matches!(
                &head[0..4],
                b"OTTO" | b"ttcf" | b"true" | b"typ1" | b"wOFF" | b"wOF2"
            ))
}

trait ReadSeek: Read + Seek {}
impl<T: Read + Seek> ReadSeek for T {}

fn probe_reader_core(
    mut r: &mut dyn ReadSeek,
    total_len: u64,
    ext_low: &str,
    head: &[u8],
    from_v3: bool,
) -> (MediaMetaProbe, Option<VideoProbe>) {
    let r = &mut r;
    let n = head.len();
    if n < 4 {
        return (MediaMetaProbe::default(), None);
    }
    let mut video_opt: Option<VideoProbe> = None;
    let mut out = if n >= 8 && &head[0..8] == b"\x89PNG\r\n\x1a\n" {
        let mut src = ReaderSource::new(r, total_len);
        probe_png_source(&mut src)
    } else if head[0] == 0xFF && head[1] == 0xD8 {
        probe_jpeg_reader(r)
    } else if n >= 6 && (&head[0..6] == b"GIF87a" || &head[0..6] == b"GIF89a") {
        probe_gif_reader(r)
    } else if n >= 16 && &head[0..16] == b"FUJIFILMCCD-RAW " {
        let mut src = ReaderSource::new(r, total_len);
        probe_raf_source(&mut src)
    } else if matches!(
        &head[0..4],
        b"II\x2A\x00" | b"MM\x00\x2A" | b"IIRO" | b"IIRS" | b"MMOR"
    ) {
        probe_tiff_reader(r, total_len)
    } else if n >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WEBP" {
        let mut src = ReaderSource::new(r, total_len);
        probe_webp_source(&mut src)
    } else if n >= 12
        && matches!(&head[0..4], b"RIFF" | b"RF64" | b"BW64")
        && &head[8..12] == b"WAVE"
    {
        probe_wav_reader(r, total_len)
    } else if n >= 12
        && &head[0..4] == b"FORM"
        && (&head[8..12] == b"AIFF" || &head[8..12] == b"AIFC")
    {
        probe_aiff_reader(r, total_len)
    } else if n >= 8 && &head[0..4] == b"caff" {
        probe_caf_reader(r, total_len)
    } else if is_isobmff_header(head, ext_low) {
        let mut src = ReaderSource::new(r, total_len);
        let (mp, vp) = probe_isobmff_with_video(&mut src);
        video_opt = vp;
        mp
    } else if &head[0..4] == b"fLaC" {
        probe_flac_reader(r, total_len)
    } else if &head[0..4] == b"OggS" {
        probe_ogg_reader(r, total_len)
    } else if &head[0..3] == b"ID3"
        || (head[0] == 0xFF && (head[1] & 0xE0) == 0xE0 && (ext_low.is_empty() || ext_low == "mp3"))
    {
        probe_mp3_reader(r, total_len)
    } else if &head[0..4] == b"glTF" {
        probe_glb_reader(r)
    } else if !from_v3
        && &head[0..4] == b"8BPS"
        && n >= 6
        && head[4] == 0
        && (head[5] == 1 || head[5] == 2)
    {
        let mut base = MediaMetaProbe::default();
        let _ = probe_psd_from_reader(r, &mut base);
        base
    } else if is_font_magic(head) {
        probe_font_reader(r)
    } else if ext_low == "stl" {
        probe_stl_reader(r, total_len)
    } else if !from_v3 && ext_low == "obj" {
        probe_obj_reader(r)
    } else if !from_v3 && ext_low == "usdz" && &head[0..4] == b"PK\x03\x04" {
        probe_usdz_reader(r)
    } else {
        MediaMetaProbe::default()
    };

    if is_raw_ext(ext_low) {
        out.media_flags |= MEDIA_FLAG_RAW;
    }
    (out.finalize(), video_opt)
}

fn apply_video_probe_v3(vp: &VideoProbe, out: &mut MediaMetaProbeV3) {
    if vp.width > 0 && vp.height > 0 {
        out.width = Some(vp.width);
        out.height = Some(vp.height);
    }
    if let Some(d) = vp.duration {
        if d > 0.0 {
            out.duration_sec = Some(d);
            out.base.video_duration_sec = Some(d);
        }
    }
    if let Some(ref c) = vp.codec {
        out.base.video_codec = Some(c.clone());
    }
    if vp.is_hdr {
        out.base.media_flags |= MEDIA_FLAG_HDR | MEDIA_FLAG_WIDE_GAMUT;
    }
    if vp.has_alpha {
        out.base.media_flags |= MEDIA_FLAG_HAS_ALPHA;
    }
    if vp.has_c2pa {
        out.base.has_c2pa = true;
    }
    if out.base.color_profile.is_none() {
        out.base.color_profile = vp.color_profile.clone();
    }
    if out.base.log_color_space.is_none() {
        out.base.log_color_space = vp.log_profile.clone();
    }
    if out.base.ai.is_none() {
        out.base.ai = vp.ai_comment_meta.clone();
    }
    if vp.gps_lat.is_some() && vp.gps_lon.is_some() || vp.camera_make_model.is_some() {
        let ex = out.base.exif.get_or_insert_with(ExifMeta::default);
        if ex.gps_lat.is_none() && vp.gps_lat.is_some() && vp.gps_lon.is_some() {
            ex.gps_lat = vp.gps_lat;
            ex.gps_lon = vp.gps_lon;
            out.base.media_flags |= MEDIA_FLAG_HAS_GPS;
        }
        if ex.camera.is_none() && vp.camera_make_model.is_some() {
            ex.camera = vp.camera_make_model.clone();
        }
    }

    let vm = out.base.video_meta.get_or_insert_with(VideoStreamMeta::default);
    if vp.fps.is_some() {
        vm.fps = vp.fps;
        vm.is_vfr = vp.is_vfr;
    }
    if vp.bitrate_kbps.is_some() {
        vm.bitrate_kbps = vp.bitrate_kbps;
    }
    if vp.bit_depth.is_some() {
        vm.bit_depth = vp.bit_depth;
    }
    if vp.hdr_transfer.is_some() {
        vm.hdr_transfer = vp.hdr_transfer.clone();
    }
    vm.has_alpha |= vp.has_alpha;
    if vp.has_audio.is_some() {
        vm.has_audio = vp.has_audio;
    }
    if vm.audio_codec.is_none() {
        vm.audio_codec = vp.audio_codec.clone();
    }
    if vm.audio_channels.is_none() {
        vm.audio_channels = vp.audio_channels;
    }
    if vm.audio_sample_rate.is_none() {
        vm.audio_sample_rate = vp.audio_sample_rate;
    }
    if vm.audio_bits_per_sample.is_none() {
        vm.audio_bits_per_sample = vp.audio_bits_per_sample;
    }
    if vp.rotation_deg != 0 {
        vm.rotation_deg = vp.rotation_deg;
    }
    if vm.start_timecode.is_none() {
        vm.start_timecode = vp.start_timecode.clone();
    }
    if vm.reel_name.is_none() {
        vm.reel_name = vp.reel_name.clone();
    }
}

fn finalize_v3_probe(
    mut out: MediaMetaProbeV3,
    ext_low: &str,
    file_name: Option<&str>,
) -> MediaMetaProbeV3 {
    if out.base.c2pa.as_ref().is_some_and(|c| c.digital_source_type == "ai_generated")
        && out.base.ai.is_none()
    {
        let gen = out
            .base
            .c2pa
            .as_ref()
            .and_then(|c| c.claim_generator.clone())
            .or_else(|| Some("c2pa_ai".to_string()));
        out.base.ai = Some(AiMeta {
            generator: gen,
            ..Default::default()
        });
    }

    out.base = out.base.finalize();

    out.traits |= out.base.media_flags as u64;
    if out.base.has_c2pa || out.base.c2pa.is_some() {
        out.base.has_c2pa = true;
        out.traits |= trait_bits::HAS_C2PA;
        let c2pa_val = match out.base.c2pa.as_ref() {
            Some(c) => c2pa_meta_to_json_value(c),
            None => c2pa_meta_to_json_value(&C2paProbeMeta {
                has_c2pa: true,
                digital_source_type: "unknown".to_string(),
                ..Default::default()
            }),
        };
        let mut extra = serde_json::Map::new();
        extra.insert("c2pa".to_string(), c2pa_val);
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
    }

    let is_truly_animated = out.base.frame_count > 1
        || (out.base.media_flags & MEDIA_FLAG_ANIMATED) != 0;
    if matches!(ext_low, "webp" | "png" | "avif" | "heics") {
        if is_truly_animated {
            out.traits |= trait_bits::ANIMATED;
            out.domain = AssetDomain::MotionVideo;
            out.subtype = AssetSubtype::AnimatedImage;
        } else {
            out.traits &= !trait_bits::ANIMATED;
            if ext_low == "webp" || ext_low == "heics" {
                out.domain = AssetDomain::Visual2d;
                out.subtype = AssetSubtype::RasterImage;
            }
        }
    } else if matches!(ext_low, "gif" | "apng") && !is_truly_animated {
        // Demote single-frame static GIF / APNG so Lightbox renders them on the 2D static stage
        // instead of failing in the multi-frame animated decoder.
        out.traits &= !trait_bits::ANIMATED;
        out.domain = AssetDomain::Visual2d;
        out.subtype = AssetSubtype::RasterImage;
    }

    if out.embedded_preview.is_none() {
        if let (Some(off), Some(len)) = (out.base.raw_preview_offset, out.base.raw_preview_len) {
            if len > 0 {
                out.embedded_preview = Some(EmbeddedPreviewLoc::ByteRange {
                    offset: off,
                    length: len,
                    mime: Some("image/jpeg".to_string()),
                });
            }
        }
    }

    if let Some(ref exif) = out.base.exif {
        let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
        if exif.camera.as_deref().is_some_and(|c| !c.trim().is_empty()) {
            hint.has_camera_make = true;
        }
        if hint.taken_at_ms.is_none() {
            hint.taken_at_ms = exif.taken_at_ms;
        }
    }

    if let Some(ref cid) = out.base.live_photo_content_id {
        let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
        if hint.live_photo_content_id.is_none() {
            hint.live_photo_content_id = Some(cid.clone());
        }
        let mut extra = serde_json::Map::new();
        extra.insert("livePhotoContentId".to_string(), json!(cid));
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
    }

    if let Some(vdur) = out.base.video_duration_sec {
        if out.duration_sec.is_none() {
            out.duration_sec = Some(vdur);
        }
        let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
        if hint.duration_sec.is_none() {
            hint.duration_sec = Some(vdur);
        }
    }
    let log_profile = out.base.log_color_space.clone().or_else(|| {
        if out.domain == AssetDomain::MotionVideo {
            file_name
                .and_then(detect_log_color_space_label)
                .map(|s| s.to_string())
        } else {
            None
        }
    });
    if log_profile.is_some() || out.base.video_codec.is_some() || out.base.video_meta.is_some() {
        let mut extra = serde_json::Map::new();
        if let Some(lp) = log_profile {
            out.traits |= trait_bits::LOG_COLOR_SPACE;
            extra.insert("logProfile".to_string(), json!(lp));
        }
        if let Some(ref vc) = out.base.video_codec {
            extra.insert("videoCodec".to_string(), json!(vc));
        }
        if let Some(ref vm) = out.base.video_meta {
            if let Some(fps) = vm.fps { extra.insert("fps".to_string(), json!(fps)); }
            if vm.is_vfr { extra.insert("isVfr".to_string(), json!(true)); }
            if let Some(br) = vm.bitrate_kbps { extra.insert("bitrateKbps".to_string(), json!(br)); }
            if let Some(bd) = vm.bit_depth { extra.insert("bitDepth".to_string(), json!(bd)); }
            if let Some(ha) = vm.has_audio {
                extra.insert("hasAudio".to_string(), json!(ha));
                if ha {
                    out.traits |= trait_bits::HAS_AUDIO;
                } else {
                    out.traits &= !trait_bits::HAS_AUDIO;
                }
            }
            if let Some(ref ac) = vm.audio_codec { extra.insert("audioCodec".to_string(), json!(ac)); }
            if let Some(ch) = vm.audio_channels { extra.insert("audioChannels".to_string(), json!(ch)); }
            if let Some(sr) = vm.audio_sample_rate { extra.insert("audioSampleRate".to_string(), json!(sr)); }
            if let Some(bps) = vm.audio_bits_per_sample { extra.insert("audioBitsPerSample".to_string(), json!(bps)); }
            if vm.rotation_deg != 0 { extra.insert("rotationDeg".to_string(), json!(vm.rotation_deg)); }
            if let Some(ref ht) = vm.hdr_transfer { extra.insert("hdrTransfer".to_string(), json!(ht)); }
            if let Some(ref tc) = vm.start_timecode { extra.insert("startTimecode".to_string(), json!(tc)); }
            if let Some(ref reel) = vm.reel_name { extra.insert("reelName".to_string(), json!(reel)); }
            if vm.has_alpha {
                extra.insert("hasAlpha".to_string(), json!(true));
                out.traits |= trait_bits::HAS_ALPHA | trait_bits::VFX_OVERLAY;
            }
        }
        if out.domain == AssetDomain::MotionVideo {
            let has_alpha = (out.traits & trait_bits::HAS_ALPHA) != 0
                || out.base.video_meta.as_ref().is_some_and(|v| v.has_alpha);
            let is_silent = out.base.video_meta.as_ref().and_then(|v| v.has_audio) == Some(false);
            let short_clip = out.duration_sec.is_none_or(|d| d <= 25.0);
            if has_alpha || (short_clip && is_silent && filename_hints_vfx_overlay(file_name)) {
                out.traits |= trait_bits::VFX_OVERLAY;
            }
        }
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
    } else if out.domain == AssetDomain::MotionVideo
        && filename_hints_vfx_overlay(file_name)
        && out.duration_sec.is_some_and(|d| d <= 25.0)
    {
        out.traits |= trait_bits::VFX_OVERLAY;
    }

    if let Some(ref au) = out.base.audio {
        if out.duration_sec.is_none() {
            out.duration_sec = au.duration_sec;
        }
        if let Some(dur) = au.duration_sec {
            let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
            if hint.duration_sec.is_none() {
                hint.duration_sec = Some(dur);
            }
        }
        if !au.waveform_peaks.is_empty() {
            out.traits |= trait_bits::AUDIO_WAVEFORM;
        }
        if au.is_loop {
            out.traits |= trait_bits::SEAMLESS_LOOP;
        }

        let ucs_resolved = au
            .ucs_cat_id
            .as_deref()
            .and_then(lookup_ucs_v82_cat_id)
            .or_else(|| file_name.and_then(parse_ucs_from_filename));
        let ucs_cat_id = ucs_resolved
            .as_ref()
            .map(|(cid, _, _)| cid.clone())
            .or_else(|| au.ucs_cat_id.clone());

        let normalized_key = au
            .key
            .as_deref()
            .and_then(normalize_key_to_camelot)
            .map(|s| s.to_string())
            .or_else(|| au.key.clone());

        if au.bpm.is_some() || normalized_key.is_some() {
            out.traits |= trait_bits::HAS_BPM_KEY;
        }

        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        if let Some(bpm) = au.bpm { dm.audio_bpm = Some(bpm); }
        if let Some(k) = normalized_key { dm.audio_key = Some(k); }
        if let Some(lufs) = au.lufs { dm.audio_lufs = Some(lufs); }
        if let Some(cid) = ucs_cat_id { dm.audio_ucs_cat = Some(cid); }

        let mut extra = serde_json::Map::new();
        extra.insert("codec".to_string(), json!(au.codec));
        if let Some(sr) = au.sample_rate { extra.insert("sampleRate".to_string(), json!(sr)); }
        if let Some(ch) = au.channels { extra.insert("channels".to_string(), json!(ch)); }
        if let Some(br) = au.bitrate_kbps { extra.insert("bitrateKbps".to_string(), json!(br)); }
        if let Some(bps) = au.bits_per_sample { extra.insert("bitsPerSample".to_string(), json!(bps)); }
        if au.is_loop { extra.insert("isLoop".to_string(), json!(true)); }
        if let Some((_, cat, sub)) = ucs_resolved {
            extra.insert("ucsCategory".to_string(), json!(cat));
            extra.insert("ucsSubcategory".to_string(), json!(sub));
        }
        if let Some(ref desc) = au.description { extra.insert("description".to_string(), json!(desc)); }
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
    } else if out.domain == AssetDomain::AudioSound {
        if let Some((cid, cat, sub)) = file_name.and_then(parse_ucs_from_filename) {
            let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
            dm.audio_ucs_cat = Some(cid);
            let mut extra = serde_json::Map::new();
            extra.insert("ucsCategory".to_string(), json!(cat));
            extra.insert("ucsSubcategory".to_string(), json!(sub));
            dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
        }
    }

    if let Some(ref m3d) = out.base.model3d {
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        if dm.mesh_triangles.is_none() || m3d.triangles > 0 {
            dm.mesh_triangles = Some(m3d.triangles as i64);
        }
        if m3d.materials > 0 || dm.mesh_materials.is_none() {
            dm.mesh_materials = Some(m3d.materials as i64);
        }
        if m3d.pbr_slots_mask != 0 {
            dm.pbr_slots_mask |= m3d.pbr_slots_mask as i64;
        }
        if m3d.has_animations {
            out.traits |= trait_bits::RIGGED_3D;
        }
    }

    if let Some(ref font) = out.base.font {
        out.domain = AssetDomain::Typography;
        out.card_grammar = CardGrammar::FontSpecimen;
        let is_web_font = matches!(font.format.as_deref(), Some("woff" | "woff2"))
            || matches!(ext_low, "woff" | "woff2" | "eot");
        if is_web_font {
            out.traits &= !trait_bits::FONT_ACTIVATABLE;
        } else {
            out.traits |= trait_bits::FONT_ACTIVATABLE;
        }
        if font.face_count > 1 || matches!(ext_low, "ttc" | "otc") {
            out.subtype = AssetSubtype::FontCollection;
            out.traits |= trait_bits::FONT_FAMILY;
        } else if font.is_variable {
            out.subtype = AssetSubtype::VariableFont;
            out.traits |= trait_bits::VARIABLE_FONT;
        } else {
            out.subtype = AssetSubtype::FontFile;
        }
        if font.has_cjk || font.cjk_mask != 0 {
            out.traits |= trait_bits::FONT_CJK;
        }
        if font.commercial_ok {
            out.traits |= trait_bits::FONT_COMMERCIAL_OK;
        }

        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.font_family = font.family.clone();
        dm.font_subfamily = font.subfamily.clone();
        dm.font_style_cls = font.style_class.clone();
        dm.font_license = font.license.clone();
        dm.font_cjk_mask = font.cjk_mask as i64;
        if !font.axes_detail.is_empty() {
            dm.font_axes_json = serde_json::to_string(&font.axes_detail).ok();
        }
        let mut font_extra = serde_json::Map::new();
        font_extra.insert("format".to_string(), json!(font.format));
        font_extra.insert("faceCount".to_string(), json!(font.face_count));
        font_extra.insert("familyZh".to_string(), json!(font.family_zh));
        font_extra.insert("familyEn".to_string(), json!(font.family_en));
        font_extra.insert("weightClass".to_string(), json!(font.weight_class));
        font_extra.insert("isItalic".to_string(), json!(font.is_italic));
        font_extra.insert("commercialOk".to_string(), json!(font.commercial_ok));
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), font_extra);

        let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
        if hint.font_family.is_none() { hint.font_family = font.family.clone(); }
        if hint.font_weight.is_none() { hint.font_weight = font.weight_class; }
        if hint.font_italic.is_none() { hint.font_italic = Some(font.is_italic); }

        if let Some(ref zh) = font.family_zh {
            if out.extracted_text.is_none() {
                let txt = match font.family_en.as_deref() {
                    Some(en) if en != zh => format!("{zh} {en}"),
                    _ => zh.clone(),
                };
                out.extracted_text = Some(txt);
            }
        }
    }

    if let Some(ref ep) = out.embedded_preview {
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.embedded_preview_json = serde_json::to_string(ep).ok();
    }

    out
}

fn probe_reader_v3(
    mut r: &mut dyn ReadSeek,
    total_len: u64,
    ext_low: &str,
    file_name: Option<&str>,
    source_path: Option<&Path>,
) -> MediaMetaProbeV3 {
    let cls = classify_ext_v3(ext_low);
    let mut head = [0u8; 32];
    let n = if r.seek(SeekFrom::Start(0)).is_ok() {
        r.read(&mut head).unwrap_or(0)
    } else {
        0
    };
    let head_slice = &head[..n];

    let (base, pre_video) = probe_reader_core(r, total_len, ext_low, head_slice, true);
    let r = &mut r;
    let mut out = MediaMetaProbeV3 {
        base,
        domain: cls.domain,
        subtype: cls.subtype,
        card_grammar: cls.card_grammar,
        traits: cls.default_traits,
        ..Default::default()
    };

    if n < 4 {
        return finalize_v3_probe(out, ext_low, file_name);
    }

    let is_zip = &head_slice[0..4] == b"PK\x03\x04";
    if ext_low == "json" {
        let buf = read_bounded_prefix(r, MAX_JSON_SNIFF_BYTES);
        probe_json_content_v3(&buf, &mut out);
    } else if ext_low == "lottie" {
        if is_zip {
            probe_dotlottie_zip(r, &mut out);
        } else {
            let buf = read_bounded_prefix(r, MAX_JSON_SNIFF_BYTES);
            probe_json_content_v3(&buf, &mut out);
        }
    } else if ext_low == "gltf" {
        probe_gltf_v3(r, &mut out);
    } else if ext_low == "obj" {
        probe_obj_v3(r, &mut out);
    } else if is_zip && ext_low == "usdz" {
        probe_usdz_v3(r, &mut out);
    } else if ext_low == "mtl" {
        probe_mtl_v3(r, &mut out);
    } else if ext_low == "mtlx" {
        let buf = read_bounded_prefix(r, 524_288);
        probe_mtlx_bytes(&buf, &mut out);
    } else if ext_low == "safetensors" {
        probe_safetensors_reader(r, total_len, &mut out);
    } else if matches!(ext_low, "cube" | "3dl") {
        probe_lut_reader(r, ext_low, &mut out);
    } else if ext_low == "abr" {
        probe_abr_reader(r, total_len, &mut out);
    } else if &head_slice[0..4] == b"8BPS" && n >= 6 && head_slice[4] == 0 && (head_slice[5] == 1 || head_slice[5] == 2) {
        if let Some(info) = probe_psd_from_reader(r, &mut out.base) {
            apply_psd_probe_v3(&info, &mut out);
        }
    } else if &head_slice[0..4] == &[0x76, 0x2F, 0x31, 0x01] {
        let buf = read_bounded_prefix(r, MAX_EXR_HEADER_BYTES);
        apply_exr_probe_v3(&buf, file_name, &mut out);
    } else if n >= 10 && (&head_slice[0..10] == b"#?RADIANCE" || &head_slice[0..6] == b"#?RGBE") {
        let buf = read_bounded_prefix(r, 4096);
        if let Some((w, h)) = parse_radiance_hdr_dims(&buf) {
            out.width = Some(w);
            out.height = Some(h);
        }
        out.domain = AssetDomain::Spatial3d;
        out.subtype = AssetSubtype::HdriEnv;
        out.traits |= trait_bits::HDR | trait_bits::WIDE_GAMUT | trait_bits::HDRI_360;
        out.base.media_flags |= MEDIA_FLAG_HDR | MEDIA_FLAG_WIDE_GAMUT;
    } else if &head_slice[0..4] == b"ASEF" {
        let buf = read_bounded_prefix(r, 262_144);
        probe_ase_swatch_bytes(&buf, &mut out);
    } else if n >= 16 && u16::from_le_bytes([head_slice[4], head_slice[5]]) == 0xA5E0 {
        probe_ase_or_aseprite_bytes(head_slice, &mut out);
    } else if ext_low == "aco" {
        let buf = read_bounded_prefix(r, 262_144);
        probe_aco_swatch_bytes(&buf, &mut out);
    } else if ext_low == "clr" {
        let buf = read_bounded_prefix(r, 262_144);
        probe_clr_swatch_bytes(&buf, &mut out);
    } else if is_zip && matches!(ext_low, "procreate" | "sketch" | "fig" | "kra") {
        probe_zip_design_container(r, ext_low, &mut out);
    } else if is_zip && matches!(ext_low, "brush" | "brushset") {
        probe_procreate_brush_zip(r, ext_low, &mut out);
    } else if is_zip && ext_low == "swatches" {
        probe_procreate_swatches_zip(r, &mut out);
    } else if is_zip && ext_low == "epub" {
        probe_epub_zip(r, &mut out);
    } else if is_zip && ext_low == "cbz" {
        probe_cbz_zip(r, &mut out);
    } else if is_zip && matches!(ext_low, "docx" | "xlsx" | "pptx") {
        probe_ooxml_zip(r, ext_low, &mut out);
    } else if is_zip && matches!(ext_low, "zip" | "eaglepack" | "trovepack") {
        probe_generic_zip_archive(r, &mut out);
    } else if ext_low == "ts" && {
        // Distinguish MPEG-TS transport stream (sync byte 0x47 every 188 or 192 bytes) from TypeScript source.
        let probe_buf = read_bounded_prefix(r, 1024);
        let is_ts_188 = probe_buf.len() >= 377
            && probe_buf[0] == 0x47
            && probe_buf[188] == 0x47
            && probe_buf[376] == 0x47;
        let is_ts_192 = probe_buf.len() >= 389
            && probe_buf[4] == 0x47
            && probe_buf[196] == 0x47
            && probe_buf[388] == 0x47;
        is_ts_188 || is_ts_192
    } {
        out.domain = AssetDomain::MotionVideo;
        out.subtype = AssetSubtype::VideoClip;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits &= !(trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT);
        out.traits |= trait_bits::ANIMATED | trait_bits::HAS_AUDIO;
        if let Some(vp) = pre_video.or_else(|| probe_video_reader(r, total_len, head_slice)) {
            apply_video_probe_v3(&vp, &mut out);
        }
    } else if (out.domain == AssetDomain::MotionVideo
        && matches!(
            ext_low,
            "mp4" | "mov" | "qt" | "m4v" | "mkv" | "webm" | "avi" | "3gp"
                | "m2ts" | "mts" | "ogv" | "ivf" | "flv" | "wmv" | "mpg" | "mpeg"
                | "mxf" | "insv" | "crm" | "nev"
        ))
        || &head_slice[0..4] == &[0x1A, 0x45, 0xDF, 0xA3]
    {
        if let Some(vp) = pre_video.or_else(|| probe_video_reader(r, total_len, head_slice)) {
            apply_video_probe_v3(&vp, &mut out);
        }
    } else if ext_low == "clip" || (n >= 8 && &head_slice[0..8] == b"CSFCHUNK") {
        probe_clip_embedded_png(r, &mut out);
    } else if matches!(ext_low, "srt" | "vtt" | "ass" | "ssa") {
        let buf = read_bounded_prefix(r, 524_288);
        probe_subtitle_bytes(&buf, ext_low, &mut out);
    } else if detect_code_lang_from_ext(ext_low).is_some() {
        let buf = read_bounded_prefix(r, 262_144);
        probe_code_or_text_bytes(&buf, ext_low, &mut out);
    }

    if let Some(path) = source_path {
        if out.domain == AssetDomain::MotionVideo
            && crate::nfo_probe::is_nfo_eligible_video_ext(ext_low)
        {
            attach_nfo_from_source_path(path, &mut out);
        }
    }

    finalize_v3_probe(out, ext_low, file_name)
}

// ============================================================================
// Public Entry Points
// ============================================================================

/// Probe EXIF, AI generation metadata, color profile, HDR, animation, RAW preview, Audio/Font/3D from disk.
pub fn probe_file(path: &Path) -> MediaMetaProbe {
    let ext_low = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    let Ok(mut f) = File::open(path) else {
        return MediaMetaProbe::default();
    };
    let total_len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let mut head = [0u8; 32];
    let Ok(n) = f.read(&mut head) else {
        return MediaMetaProbe::default();
    };
    probe_reader_core(&mut f, total_len, &ext_low, &head[..n], false).0
}

pub fn probe_exif_file(path: &Path) -> Option<ExifMeta> {
    probe_file(path).exif
}

pub fn probe_ai_file(path: &Path) -> Option<AiMeta> {
    probe_file(path).ai
}

/// Probe EXIF, AI, HDR, ICC, animation, RAW preview, and specialty headers from an in-memory byte slice.
pub fn probe_bytes(bytes: &[u8]) -> MediaMetaProbe {
    let mut cur = Cursor::new(bytes);
    let head = &bytes[..bytes.len().min(32)];
    probe_reader_core(&mut cur, bytes.len() as u64, "", head, false).0
}

pub fn probe_exif_bytes(bytes: &[u8]) -> Option<ExifMeta> {
    probe_bytes(bytes).exif
}

pub fn probe_ai_bytes(bytes: &[u8]) -> Option<AiMeta> {
    probe_bytes(bytes).ai
}

/// Merge parsed `.nfo` sidecar metadata into `out.domain_meta.meta_json["nfo"]` (read-only).
pub fn attach_nfo_to_probe(nfo: &crate::nfo_probe::NfoMeta, out: &mut MediaMetaProbeV3) {
    if nfo.is_empty() {
        return;
    }
    if let Ok(nfo_val) = serde_json::to_value(nfo) {
        let mut extra = serde_json::Map::new();
        extra.insert("nfo".to_string(), nfo_val);
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
    }
}

/// Strictly read-only: probe sibling `<stem>.nfo` (or guarded `movie.nfo`) next to
/// `source_video_path` and attach under `out.domain_meta.meta_json["nfo"]` if not already present.
pub fn attach_nfo_from_source_path(source_video_path: &Path, out: &mut MediaMetaProbeV3) {
    let already_has_nfo = out
        .domain_meta
        .as_ref()
        .and_then(|dm| dm.meta_json.as_deref())
        .is_some_and(|s| s.contains("\"nfo\""));
    if already_has_nfo {
        return;
    }
    if let Some(nfo) = crate::nfo_probe::probe_nfo_for_video(source_video_path) {
        attach_nfo_to_probe(&nfo, out);
    }
}

/// Probe Schema v3 taxonomy, deep Phase 1/2/3/4 metadata, embedded previews, and compound hints from disk.
pub fn probe_file_v3(path: &Path) -> MediaMetaProbeV3 {
    probe_file_v3_with_name(path, None)
}

/// Probe Schema v3 metadata from disk, overriding the logical original filename (used by Managed
/// imports where on-disk filenames carry an `<asset_id>__` prefix).
pub fn probe_file_v3_with_name(path: &Path, original_file_name: Option<&str>) -> MediaMetaProbeV3 {
    let ext_low = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    let file_name = original_file_name.or_else(|| path.file_name().and_then(|s| s.to_str()));
    let Ok(mut f) = File::open(path) else {
        let cls = classify_ext_v3(&ext_low);
        return finalize_v3_probe(
            MediaMetaProbeV3 {
                domain: cls.domain,
                subtype: cls.subtype,
                card_grammar: cls.card_grammar,
                traits: cls.default_traits,
                ..Default::default()
            },
            &ext_low,
            file_name,
        );
    };
    let total_len = f.metadata().map(|m| m.len()).unwrap_or(0);
    probe_reader_v3(&mut f, total_len, &ext_low, file_name, Some(path))
}

/// Probe Schema v3 metadata from an in-memory byte slice + extension hint.
pub fn probe_bytes_v3(bytes: &[u8], ext_hint: &str) -> MediaMetaProbeV3 {
    probe_bytes_v3_with_name(bytes, ext_hint, None)
}

/// Probe Schema v3 metadata from an in-memory byte slice + extension hint + optional filename.
pub fn probe_bytes_v3_with_name(
    bytes: &[u8],
    ext_hint: &str,
    file_name: Option<&str>,
) -> MediaMetaProbeV3 {
    let ext_low = ext_hint.trim().trim_start_matches('.').to_ascii_lowercase();
    let mut cur = Cursor::new(bytes);
    probe_reader_v3(&mut cur, bytes.len() as u64, &ext_low, file_name, None)
}
