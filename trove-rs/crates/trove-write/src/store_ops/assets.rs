use serde_json::{json, Map, Value};
use std::path::Path;
use trove_core::asset::probe_asset_for_import;
use trove_core::meta_probe::probe_file as probe_exif_and_ai;
use trove_store::{guess_mime_from_ext, stat_dev_ino_mtime_ns, AssetAiMetaRow, AssetExifRow, AssetRow, AssetUpsert};

fn dominant_rgb_from_palettes(palettes: &[Value]) -> Option<i64> {
    let first = palettes.first()?;
    let rgb = first.get("color").and_then(trove_types::value_to_rgb)?;
    Some(((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64))
}

/// Schema v2 extended media fields extracted during managed import (`RAW` preview slice,
/// `media_flags`, `frame_count`, `color_profile`).
#[derive(Debug, Clone)]
pub struct ProbedV2MediaExt {
    pub asset_id: String,
    pub ext: String,
    pub media_flags: u32,
    pub frame_count: u32,
    pub raw_preview_offset: Option<i64>,
    pub raw_preview_len: Option<i64>,
    pub color_profile: Option<String>,
    /// Populated when raster import (`v3 == None`) detected C2PA metadata (`caBX` / APP11 / `C2PA`).
    pub c2pa_meta_json: Option<String>,
}

/// Probe a copied media file/bundle in `<trovelib>/media/<rel_path>` for dimensions, OKLab
/// palettes, video duration, EXIF camera scalars, AI generation metadata, and Schema v2 media
/// extensions (`RAW` embedded preview slice, HDR/wide-gamut/animated flags, `color_profile`).
#[allow(clippy::too_many_arguments)]
/// Build a complete `AssetUpsert` and optional `ProbedV2MediaExt` by reusing an already-computed
/// `MediaMetaProbeV3` (eliminates double disk probing of EXIF/AI/video/font/3D headers during batch import!).
#[allow(clippy::too_many_arguments)]
pub fn build_managed_asset_upsert_from_v3(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    is_package_dir: bool,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
    v3: Option<&trove_core::meta_probe::MediaMetaProbeV3>,
) -> (AssetUpsert, Option<ProbedV2MediaExt>) {
    let (dims, palettes, video) = if is_package_dir {
        ((0, 0), Vec::new(), None)
    } else if let Some(p3) = v3 {
        // Avoid re-parsing video containers when `probe_file_v3_with_name` already probed video metadata
        if p3.base.video_meta.is_some() {
            let d = (p3.width.unwrap_or(0), p3.height.unwrap_or(0));
            (d, Vec::new(), None)
        } else {
            probe_asset_for_import(dst_abs, ext)
        }
    } else {
        probe_asset_for_import(dst_abs, ext)
    };
    let meta_probe = if is_package_dir {
        trove_core::meta_probe::MediaMetaProbe::default()
    } else if let Some(p3) = v3 {
        p3.base.clone()
    } else {
        probe_exif_and_ai(dst_abs)
    };
    build_managed_asset_upsert_inner(
        iid,
        dst_abs,
        rel_path,
        name,
        ext,
        size_bytes,
        dims,
        palettes,
        video,
        meta_probe,
        v3,
        tags,
        folder_ids,
        ts_ms,
        overrides,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn build_managed_asset_upsert_with_v2(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    is_package_dir: bool,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
) -> (AssetUpsert, Option<ProbedV2MediaExt>) {
    build_managed_asset_upsert_from_v3(
        iid,
        dst_abs,
        rel_path,
        name,
        ext,
        size_bytes,
        is_package_dir,
        tags,
        folder_ids,
        ts_ms,
        overrides,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn build_managed_asset_upsert_inner(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    dims: (u32, u32),
    palettes: Vec<Value>,
    video: Option<trove_core::video::VideoProbe>,
    meta_probe: trove_core::meta_probe::MediaMetaProbe,
    v3: Option<&trove_core::meta_probe::MediaMetaProbeV3>,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
) -> (AssetUpsert, Option<ProbedV2MediaExt>) {
    let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(dst_abs);
    let (content_prefix_sha1, content_sha256) = if !dst_abs.is_dir() {
        trove_store::compute_cas_hashes_streaming(dst_abs)
            .ok()
            .flatten()
            .map(|(p, s)| (Some(p), Some(s)))
            .unwrap_or((None, None))
    } else {
        (None, None)
    };
    let mut dominant_rgb = dominant_rgb_from_palettes(&palettes);
    let mut palettes_json = if palettes.is_empty() {
        None
    } else {
        serde_json::to_string(&palettes).ok()
    };
    if palettes_json.is_none() {
        if let Some(p3) = v3 {
            if !p3.extracted_palettes.is_empty() {
                let synth: Vec<Value> = p3
                    .extracted_palettes
                    .iter()
                    .map(|(rgb, ratio)| {
                        serde_json::json!({
                            "color": [rgb[0], rgb[1], rgb[2]],
                            "ratio": ratio,
                        })
                    })
                    .collect();
                if dominant_rgb.is_none() {
                    if let Some((rgb, _)) = p3.extracted_palettes.first() {
                        dominant_rgb = Some(
                            ((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64),
                        );
                    }
                }
                palettes_json = serde_json::to_string(&synth).ok();
            }
        }
    }

    let (mut width, mut height) = if let Some(ref v) = video {
        let w = if v.width > 0 { v.width } else { dims.0 };
        let h = if v.height > 0 { v.height } else { dims.1 };
        (
            if w > 0 { Some(w as f64) } else { None },
            if h > 0 { Some(h as f64) } else { None },
        )
    } else {
        (
            if dims.0 > 0 { Some(dims.0 as f64) } else { None },
            if dims.1 > 0 { Some(dims.1 as f64) } else { None },
        )
    };
    if width.is_none() || height.is_none() {
        if let Some(p3) = v3 {
            if let (Some(w), Some(h)) = (p3.width, p3.height) {
                if w > 0 && h > 0 {
                    width = Some(w as f64);
                    height = Some(h as f64);
                }
            }
        }
    }
    let duration_sec = video
        .as_ref()
        .and_then(|v| v.duration)
        .or_else(|| v3.and_then(|p3| p3.duration_sec))
        .or(meta_probe.video_duration_sec)
        .or_else(|| meta_probe.audio.as_ref().and_then(|a| a.duration_sec));

    let mut media_flags = meta_probe.media_flags;
    let frame_count = meta_probe.frame_count.max(1);
    let raw_preview_offset = meta_probe.raw_preview_offset.map(|v| v as i64);
    let raw_preview_len = meta_probe.raw_preview_len.map(|v| v as i64);
    let mut color_profile = meta_probe.color_profile;
    if let Some(ref v) = video {
        if v.is_hdr {
            media_flags |=
                trove_core::record::MEDIA_FLAG_HDR | trove_core::record::MEDIA_FLAG_WIDE_GAMUT;
        }
        if v.has_alpha {
            media_flags |= trove_core::record::MEDIA_FLAG_HAS_ALPHA;
        }
        if v.gps_lat.is_some() && v.gps_lon.is_some() {
            media_flags |= trove_core::record::MEDIA_FLAG_HAS_GPS;
        }
        if color_profile.is_none() {
            color_profile = v.color_profile.clone();
        }
    }
    let c2pa_meta_json = if v3.is_none() && (meta_probe.has_c2pa || meta_probe.c2pa.is_some()) {
        let c2pa_val = match meta_probe.c2pa.as_ref() {
            Some(c) => trove_core::meta_probe::c2pa_meta_to_json_value(c),
            None => trove_core::meta_probe::c2pa_meta_to_json_value(
                &trove_core::meta_probe::C2paProbeMeta {
                    has_c2pa: true,
                    digital_source_type: "unknown".to_string(),
                    ..Default::default()
                },
            ),
        };
        serde_json::to_string(&json!({ "c2pa": c2pa_val })).ok()
    } else {
        None
    };
    let v2_ext = if media_flags != 0
        || frame_count > 1
        || raw_preview_offset.is_some()
        || color_profile.is_some()
        || c2pa_meta_json.is_some()
    {
        Some(ProbedV2MediaExt {
            asset_id: iid.to_string(),
            ext: ext.to_string(),
            media_flags,
            frame_count,
            raw_preview_offset,
            raw_preview_len,
            color_profile,
            c2pa_meta_json,
        })
    } else {
        None
    };

    let mut final_name = name.to_string();
    let mut url = String::new();
    let mut annotation = String::new();
    let mut star = 0i64;
    let mut final_tags = tags.to_vec();
    let mut final_folders = folder_ids.to_vec();

    if let Some(ov) = overrides {
        if let Some(n) = ov.get("name").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            final_name = n.to_string();
        }
        if let Some(u) = ov.get("url").and_then(|v| v.as_str()) {
            url = u.to_string();
        }
        if let Some(a) = ov.get("annotation").and_then(|v| v.as_str()) {
            annotation = a.to_string();
        }
        if let Some(s) = ov.get("star").and_then(|v| v.as_i64()) {
            star = s.clamp(0, 5);
        }
        if let Some(ov_tags) = ov.get("tags").and_then(|v| v.as_array()) {
            for tv in ov_tags {
                if let Some(ts) = tv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    if !final_tags.iter().any(|x| x.eq_ignore_ascii_case(ts)) {
                        final_tags.push(ts.to_string());
                    }
                }
            }
        }
        if let Some(ov_flds) = ov.get("folders").and_then(|v| v.as_array()) {
            for fv in ov_flds {
                if let Some(fs_id) = fv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    if !final_folders.iter().any(|x| x == fs_id) {
                        final_folders.push(fs_id.to_string());
                    }
                }
            }
        }
    }

    let mut exif = meta_probe.exif.map(|e| AssetExifRow {
        asset_id: iid.to_string(),
        camera: e.camera,
        lens: e.lens,
        iso: e.iso,
        aperture: e.aperture,
        focal_length: e.focal_length,
        shutter_sec: e.shutter_sec,
        taken_at_ms: e.taken_at_ms,
        orientation: e.orientation.map(|o| o as i64),
        color_space: e.color_space,
        gps_lat: e.gps_lat,
        gps_lon: e.gps_lon,
        raw_exif_json: None,
    });
    if let Some(ref v) = video {
        if (v.gps_lat.is_some() && v.gps_lon.is_some()) || v.camera_make_model.is_some() {
            let ex = exif.get_or_insert_with(|| AssetExifRow {
                asset_id: iid.to_string(),
                camera: None,
                lens: None,
                iso: None,
                aperture: None,
                focal_length: None,
                shutter_sec: None,
                taken_at_ms: None,
                orientation: None,
                color_space: None,
                gps_lat: None,
                gps_lon: None,
                raw_exif_json: None,
            });
            if ex.gps_lat.is_none() && v.gps_lat.is_some() && v.gps_lon.is_some() {
                ex.gps_lat = v.gps_lat;
                ex.gps_lon = v.gps_lon;
            }
            if ex.camera.is_none() {
                ex.camera = v.camera_make_model.clone();
            }
        }
    }
    let ai_meta = meta_probe.ai.map(|a| AssetAiMetaRow {
        asset_id: iid.to_string(),
        generator: a.generator,
        prompt: a.prompt,
        negative_prompt: a.negative_prompt,
        model_name: a.model_name,
        model_hash: a.model_hash,
        sampler: a.sampler,
        scheduler: a.scheduler,
        seed: a.seed,
        steps: a.steps,
        cfg_scale: a.cfg_scale,
        loras_json: if a.loras.is_empty() {
            None
        } else {
            serde_json::to_string(&a.loras).ok()
        },
        workflow_json: a.workflow_json,
        raw_params_text: a.raw_params_text,
    });

    let upsert = AssetUpsert {
        asset: AssetRow {
            id: iid.to_string(),
            root_id: "managed".to_string(),
            rel_path: rel_path.to_string(),
            fs_dev,
            fs_ino,
            content_prefix_sha1,
            content_sha256,
            name: final_name,
            ext: ext.to_string(),
            mime: guess_mime_from_ext(ext),
            width,
            height,
            size_bytes: size_bytes.min(i64::MAX as u64) as i64,
            duration_sec,
            btime_ms: ts_ms,
            mtime_ms: ts_ms,
            file_mtime_ns,
            star,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url,
            annotation,
            dominant_rgb,
            palettes_json,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: final_folders,
        tags: final_tags,
        shadow_tags: Vec::new(),
        exif,
        ai_meta,
        ocr: None,
        person_ids: Vec::new(),
    };
    (upsert, v2_ext)
}

#[allow(clippy::too_many_arguments)]
pub fn build_managed_asset_upsert(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    is_package_dir: bool,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
) -> AssetUpsert {
    build_managed_asset_upsert_with_v2(
        iid,
        dst_abs,
        rel_path,
        name,
        ext,
        size_bytes,
        is_package_dir,
        tags,
        folder_ids,
        ts_ms,
        overrides,
    )
    .0
}
