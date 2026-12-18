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

mod delivery;
mod dtcg;
#[cfg(target_os = "macos")]
mod macos_imageio_export;
mod planning;
mod webp;

pub use delivery::customer_delivery_json;
pub use dtcg::*;
use planning::*;
pub use planning::{export_conflicts_json, export_plan_json, render_export_stem};
pub use webp::encode_webp_lossless_rgba;

pub const SUPPORTED_FORMATS: &[&str] = &[
    "original", "jpeg", "png", "webp", "heic", "heic10", "avif", "heics", "dtcg",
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
    /// Original receipt positions when executing a subset (including a retry).
    pub sequence: Option<Vec<usize>>,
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

/// Normalize and validate export format (`original`, `jpeg`/`jpg`, `png`/`apng`, `webp`, `heic`/`heif`, `heic10`, `avif`, `heics`, `dtcg`/`tokens`).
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
        "dtcg" | "tokens" | "tokens.json" | "design_tokens" | "design-tokens" => "dtcg",
        _ => {
            return Err(WriteError::BadRequest(format!(
                "export.transform：format 只支持 original / jpeg / png / webp / heic / heic10 / avif / heics / dtcg（收到 {raw:?}）"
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
        sequence: None,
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
        let _ = (
            src_path,
            target_fmt,
            max_size,
            q,
            strip_metadata,
            color_profile,
        );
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
    if opts.format == "dtcg" {
        let dtcg_opts = DtcgExportOptions::from_export_options(opts);
        return preview_export_dtcg(lib_path, loaded_lib, &dtcg_opts, mcp_context);
    }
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
                    let lang = rec
                        .domain_meta
                        .as_deref()
                        .and_then(|d| d.code_lang.as_deref());
                    let stem = render_export_stem(
                        rec,
                        opts.sequence_at(seq_idx),
                        opts.filename_template.as_deref(),
                    );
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
        let dst_name = format_export_filename(
            rec,
            opts.sequence_at(seq_idx),
            &opts.format,
            opts.filename_template.as_deref(),
        );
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
    if opts.format == "dtcg" {
        let dtcg_opts = DtcgExportOptions::from_export_options(opts);
        return execute_export_dtcg(lib_path, loaded_lib, &dtcg_opts, mcp_context);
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

    for (position, iid) in opts.ids.iter().enumerate() {
        if !seen_ids.insert(iid.as_str()) {
            continue;
        }
        let Some(rec) = resolve_visible_record(l, iid, mcp_context) else {
            skipped += 1;
            continue;
        };
        let seq_counter = opts.sequence_at(position);
        let target_dir = if let Some(rel) = relative_folder(rec, &folder_rel_map) {
            let dir = opts.out_dir.join(rel);
            if !path_is_inside(&dir, &opts.out_dir) || path_is_inside(&dir, lib_path) {
                failed += 1;
                errors.push(json!({"id": rec.id, "error": "导出子目录不在目标目录内"}));
                continue;
            }
            dir
        } else {
            opts.out_dir.clone()
        };
        if rec.is_virtual() {
            if let Some(ref mtx) = l.store {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if let Ok(Some(payload)) = guard.load_asset_payload(&rec.id) {
                    let lang = rec
                        .domain_meta
                        .as_deref()
                        .and_then(|d| d.code_lang.as_deref());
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

        // Keep the source suffix for same-format edits (jpeg/heif/tif aliases included).
        let eff_fmt = if opts.format == "original" && recode_format_for_original(&rec.ext).is_some()
        {
            "original"
        } else {
            recode_fmt.as_deref().unwrap_or("original")
        };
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
                    let copy_res =
                        File::open(&job.src).and_then(|mut sf| io::copy(&mut sf, &mut df));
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
                    let has_parent_traversal = Path::new(rel_clean).components().any(|c| {
                        matches!(
                            c,
                            std::path::Component::ParentDir | std::path::Component::RootDir
                        )
                    });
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
mod tests;
