//! Filename, folder and sequence planning shared by export preflight and execution.

use super::*;
use serde::{Deserialize, Serialize};

/// Format an export filename stem using `filename_template` (e.g. `{name}_{date}_{camera}_{seq}`).
pub fn render_export_stem(rec: &ItemRecord, seq_1based: usize, template: Option<&str>) -> String {
    let base_name =
        clean_name(&rec.name).unwrap_or_else(|_| sanitize_path_segment(&rec.id, "asset"));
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

pub(super) fn target_ext_for(fmt: &str, orig_ext: &str) -> String {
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

pub(super) fn recode_format_for_original(orig_ext: &str) -> Option<&'static str> {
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

pub(super) fn sanitize_path_segment(raw: &str, fallback: &str) -> String {
    trove_store::sanitize_filename_segment(raw, fallback, 0)
}

pub(super) fn build_folder_rel_paths(
    nodes: &[Value],
    prefix: &[String],
    out: &mut HashMap<String, PathBuf>,
) {
    for n in nodes {
        let Some(id) = n
            .get("id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let raw_name = n.get("name").and_then(|v| v.as_str()).unwrap_or(id);
        let seg = sanitize_path_segment(raw_name, &sanitize_path_segment(id, "folder"));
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

pub(super) fn format_export_filename(
    rec: &ItemRecord,
    seq_1based: usize,
    eff_fmt: &str,
    tpl: Option<&str>,
) -> String {
    let safe_stem = render_export_stem(rec, seq_1based, tpl);
    filename_for_stem(&safe_stem, eff_fmt, &rec.ext)
}

fn filename_for_stem(safe_stem: &str, eff_fmt: &str, orig_ext: &str) -> String {
    let dst_ext = target_ext_for(eff_fmt, orig_ext);
    if dst_ext.is_empty() {
        safe_stem.to_owned()
    } else {
        format!("{safe_stem}.{dst_ext}")
    }
}

impl ExportOptions {
    pub(crate) fn with_sequence(mut self, raw: Option<&Value>) -> WResult<Self> {
        if let Some(value) = raw.filter(|v| !v.is_null()) {
            let sequence: Vec<usize> = serde_json::from_value(value.clone())
                .map_err(|_| WriteError::BadRequest("export.transform：序号必须是正整数".into()))?;
            if sequence.len() != self.ids.len() || sequence.contains(&0) {
                return Err(WriteError::BadRequest(
                    "export.transform：序号必须与 ids 逐项对应且从 1 开始".into(),
                ));
            }
            self.sequence = Some(sequence);
        }
        Ok(self)
    }

    pub(super) fn sequence_at(&self, index: usize) -> usize {
        self.sequence
            .as_ref()
            .map_or(index + 1, |slots| slots[index])
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PlanRequest {
    revision: u64,
    hidden: HashSet<String>,
    entries: Vec<PlanEntry>,
    format: String,
    template: Option<String>,
    preserve_folders: bool,
    sample_limit: Option<usize>,
    recipe: Option<String>,
}

#[derive(Deserialize)]
struct PlanEntry {
    id: String,
    sequence: usize,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PlannedSource<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    signature: Option<String>,
    index: usize,
    name: &'a str,
    ext: &'a str,
    source: Option<&'a Path>,
    thumbnail: Option<&'a Path>,
    width: Option<f64>,
    height: Option<f64>,
    star: i64,
    camera: Option<&'a str>,
    lens: Option<&'a str>,
    iso: Option<f64>,
    folders: &'a [String],
    is_virtual: bool,
    is_compound: bool,
    member_count: u16,
    stem: String,
    relative_folder: Option<&'a Path>,
    filenames: Vec<String>,
}

#[derive(Serialize, Default)]
struct ExportPlan<'a> {
    rows: HashMap<&'a str, PlannedSource<'a>>,
    locked: Vec<&'a str>,
    bytes: i64,
    formats: HashMap<&'a str, usize>,
}

/// One revision-bound read per page. Never expose metadata for a hidden row.
/// Swift uses the returned paths for platform-specific readability and format checks.
pub fn export_plan_json(lib: &Library, raw: &str) -> Result<String, String> {
    let req: PlanRequest = serde_json::from_str(raw).map_err(|e| e.to_string())?;
    if req.revision != lib.rev || req.entries.len() > 4096 {
        return Err("selection_changed".into());
    }
    let format = normalize_format(&req.format).map_err(|e| e.to_string())?;
    let mut folders = HashMap::new();
    if req.preserve_folders {
        build_folder_rel_paths(&lib.folders, &[], &mut folders);
    }
    let mut result = ExportPlan::default();
    for entry in req.entries {
        let Some(&index) = lib.id_to_idx.get(&entry.id) else {
            continue;
        };
        let rec = &lib.records[index];
        if rec.folders.iter().any(|id| req.hidden.contains(id)) {
            result.locked.push(&rec.id);
            continue;
        }
        if rec.is_deleted {
            continue;
        }
        if let Some(limit) = req.sample_limit {
            result.bytes = result.bytes.saturating_add(rec.size.unwrap_or(0).max(0));
            *result.formats.entry(&rec.ext_lower).or_default() += 1;
            if result.rows.len() >= limit {
                continue;
            }
        }
        if entry.sequence == 0 {
            return Err("selection_changed".into());
        }
        let stem = render_export_stem(rec, entry.sequence, req.template.as_deref());
        let filenames = if rec.is_virtual() {
            let lang = rec
                .domain_meta
                .as_deref()
                .and_then(|m| m.code_lang.as_deref());
            lib.store
                .as_ref()
                .and_then(|store| {
                    let guard = store.lock().unwrap_or_else(|e| e.into_inner());
                    guard.load_asset_payload(&rec.id).ok().flatten()
                })
                .map(|payload| {
                    crate::virtual_ops::preview_materialized_filenames(
                        &stem,
                        &payload.payload_kind,
                        lang,
                    )
                })
                .unwrap_or_default()
        } else {
            vec![filename_for_stem(&stem, &format, &rec.ext)]
        };
        let exif = rec.exif.as_deref();
        result.rows.insert(
            &rec.id,
            PlannedSource {
                signature: req.recipe.as_deref()
                    .map(|recipe| delivery::source_signature(lib, rec, recipe, relative_folder(rec, &folders)))
                    .transpose()?,
                index,
                name: &rec.name,
                ext: &rec.ext_lower,
                source: rec.original.as_deref(),
                thumbnail: rec.thumb.as_deref(),
                width: rec.width,
                height: rec.height,
                star: rec.star.unwrap_or(0),
                camera: exif.and_then(|e| e.camera.as_deref()),
                lens: exif.and_then(|e| e.lens.as_deref()),
                iso: exif.and_then(|e| e.iso),
                folders: &rec.folders,
                is_virtual: rec.is_virtual(),
                is_compound: rec.effective_representation()
                    == trove_types::AssetRepresentation::Compound,
                member_count: rec.compound_count,
                stem,
                relative_folder: relative_folder(rec, &folders),
                filenames,
            },
        );
    }
    serde_json::to_string(&result).map_err(|e| e.to_string())
}

pub(super) fn relative_folder<'a>(
    rec: &ItemRecord,
    folders: &'a HashMap<String, PathBuf>,
) -> Option<&'a Path> {
    rec.folders
        .iter()
        .find_map(|fid| folders.get(fid))
        .map(PathBuf::as_path)
}

#[derive(Deserialize)]
struct OutputGroups {
    root: PathBuf,
    overwrite: bool,
    groups: Vec<Vec<PathBuf>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
enum Collision {
    Clear,
    Existing,
    Duplicate,
    Invalid,
}

/// Reserve one entire group at a time, after platform preflight has removed unusable
/// assets. A rejected companion must not consume a later asset's output name.
pub fn export_conflicts_json(lib: &Library, raw: &str) -> Result<String, String> {
    use trove_core::platform::norm_path_str;
    let req: OutputGroups = serde_json::from_str(raw).map_err(|e| e.to_string())?;
    if !req.root.is_absolute() || path_is_inside(&req.root, &lib.path) {
        return Err("selection_changed".into());
    }
    let root = PathBuf::from(norm_path_str(&req.root));
    let library = PathBuf::from(norm_path_str(&lib.path));
    let mut reserved = HashSet::new();
    let mut issues = Vec::with_capacity(req.groups.len());
    for group in req.groups {
        let mut local = HashSet::with_capacity(group.len());
        let mut issue = Collision::Clear;
        for path in group {
            let key = PathBuf::from(norm_path_str(&path));
            if !key.starts_with(&root) || key.starts_with(&library) || key == root {
                issue = Collision::Invalid;
                break;
            }
            if reserved.contains(&key) || !local.insert(key) {
                issue = Collision::Duplicate;
                if req.overwrite {
                    break;
                }
            } else if matches!(issue, Collision::Clear) && path.symlink_metadata().is_ok() {
                issue = Collision::Existing;
            }
        }
        if !(matches!(issue, Collision::Invalid)
            || req.overwrite && matches!(issue, Collision::Duplicate))
        {
            reserved.extend(local);
        }
        issues.push(issue);
    }
    serde_json::to_string(&issues).map_err(|e| e.to_string())
}
