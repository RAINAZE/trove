//! APFS copy-on-write (`clonefile(2)`) zero-disk-space project projection (`trove mount`).
//!
//! Creates a read-safe working projection directory from a Trove folder, query, or asset ID list
//! plus a `.trove-mount-manifest.json` SHA-256 verification manifest:
//! - Source library is strictly untouched (0 bytes modified).
//! - Refuses destinations overlapping with or inside the source library.
//! - Strictly isolates Private Vault / `NO_MCP` assets (zero leak).
//! - Detects iCloud `SF_DATALESS` evicted files cleanly without triggering accidental downloads.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use trove_core::platform::{path_is_inside, same_path, stable_library_key_in};
use trove_core::query::QueryParams;
use trove_core::record::ItemRecord;
use trove_core::Library;
use trove_store::{is_cloud_evicted_path, now_ms};

use crate::clone_fs::{place_entry, CopyOutcome, FileCopyMode};

pub const MOUNT_MANIFEST_FILENAME: &str = ".trove-mount-manifest.json";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MountMode {
    #[default]
    CloneFile,
    Hardlink,
    Symlink,
    Copy,
}

impl MountMode {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "clonefile" | "clone" | "apfs" => Ok(Self::CloneFile),
            "hardlink" | "hard" => Ok(Self::Hardlink),
            "symlink" | "sym" => Ok(Self::Symlink),
            "copy" => Ok(Self::Copy),
            other => Err(format!(
                "invalid mount mode '{other}' (expected clonefile | hardlink | symlink | copy)"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::CloneFile => "clonefile",
            Self::Hardlink => "hardlink",
            Self::Symlink => "symlink",
            Self::Copy => "copy",
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct MountOptions {
    /// Folder ID, folder name, `"all"` / `"*"`, or search query (when `ids` is empty).
    pub selector: String,
    pub tag: Option<String>,
    pub ext: Option<String>,
    pub explicit_ids: Vec<String>,
    pub mode: MountMode,
    pub preserve_folders: bool,
    pub verify_sha256: bool,
    pub fail_on_dataless: bool,
    pub dry_run: bool,
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MountedEntry {
    pub asset_id: String,
    pub name: String,
    pub ext: String,
    pub canonical_uri: String,
    pub relative_path: String,
    pub sha256: Option<String>,
    pub size_bytes: u64,
    pub strategy: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MountManifest {
    pub schema_version: u32,
    pub library_id: String,
    pub library_name: String,
    pub source_library_path: String,
    pub selector: String,
    pub mode: String,
    pub mounted_at_ms: i64,
    pub entry_count: usize,
    pub total_bytes: u64,
    pub entries: Vec<MountedEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MountReport {
    pub schema_version: u32,
    pub ok: bool,
    pub dry_run: bool,
    pub library_id: String,
    pub library_name: String,
    pub dest_dir: String,
    pub manifest_path: String,
    pub mode: String,
    pub total_matched: usize,
    pub mounted_count: usize,
    pub cloned_count: usize,
    pub hardlinked_count: usize,
    pub symlinked_count: usize,
    pub copied_count: usize,
    pub dataless_count: usize,
    pub dataless_ids: Vec<String>,
    pub skipped_count: usize,
    pub total_bytes: u64,
    pub entries: Vec<MountedEntry>,
}

#[derive(Debug)]
pub enum MountError {
    InvalidArgs(String),
    Conflict(String),
    PrivacyDenied(String),
    Dataless(Vec<String>),
    Io(String),
}

impl std::fmt::Display for MountError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidArgs(m) => write!(f, "{m}"),
            Self::Conflict(m) => write!(f, "{m}"),
            Self::PrivacyDenied(m) => write!(f, "{m}"),
            Self::Dataless(ids) => write!(
                f,
                "{} asset(s) are cloud-evicted (SF_DATALESS) and must be downloaded locally before mounting: {}",
                ids.len(),
                ids.iter().take(10).cloned().collect::<Vec<_>>().join(", ")
            ),
            Self::Io(m) => write!(f, "{m}"),
        }
    }
}

fn sanitize_filename_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if matches!(ch, '/' | '\\' | ':' | '\0' | '\n' | '\r' | '\t') {
            out.push('_');
        } else {
            out.push(ch);
        }
    }
    let trimmed = out.trim().trim_matches('.');
    if trimmed.is_empty() {
        "untitled".to_string()
    } else {
        trimmed.chars().take(180).collect()
    }
}

fn sha256_file_hex(path: &Path) -> Result<String, String> {
    let mut f = File::open(path).map_err(|e| format!("open {} for sha256: {e}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    loop {
        let n = f
            .read(&mut buf)
            .map_err(|e| format!("read {} for sha256: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

fn lookup_catalog_sha256_map(lib: &Library) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let Some(ref mtx) = lib.store else {
        return out;
    };
    let Ok(guard) = mtx.lock() else {
        return out;
    };
    let Ok(mut stmt) = guard.conn().prepare(
        "SELECT id, LOWER(hex(content_sha256)) FROM assets WHERE content_sha256 IS NOT NULL AND length(content_sha256) > 0",
    ) else {
        return out;
    };
    if let Ok(mut rows) = stmt.query([]) {
        while let Ok(Some(r)) = rows.next() {
            if let (Ok(id), Ok(sha)) = (r.get::<_, String>(0), r.get::<_, String>(1)) {
                if !sha.trim().is_empty() {
                    out.insert(id, sha);
                }
            }
        }
    }
    out
}

fn resolve_folder_rel_path(lib: &Library, rec: &ItemRecord) -> PathBuf {
    let Some(target_fid) = rec
        .folders
        .iter()
        .find(|f| !lib.is_folder_in_vault(f) && lib.folder_nodes.contains_key(f.as_str()))
    else {
        return PathBuf::new();
    };
    let mut stack: Vec<(usize, String)> = Vec::new();
    for f in &lib.flat_folders {
        while stack.last().is_some_and(|(d, _)| *d >= f.depth) {
            stack.pop();
        }
        stack.push((f.depth, sanitize_filename_component(&f.name)));
        if &f.id == target_fid {
            let mut rel = PathBuf::new();
            for (_, seg) in &stack {
                rel.push(seg);
            }
            return rel;
        }
    }
    PathBuf::new()
}

/// Project a privacy-safe subset of `lib` into `dest_dir` using APFS `clonefile(2)` (or
/// hardlink/symlink/copy) and emit `.trove-mount-manifest.json` with SHA-256 verification.
pub fn mount_library_projection(
    lib: &Library,
    state_dir: &Path,
    dest_dir: &Path,
    opts: &MountOptions,
) -> Result<MountReport, MountError> {
    if dest_dir.as_os_str().is_empty() {
        return Err(MountError::InvalidArgs(
            "destination mount directory cannot be empty".into(),
        ));
    }
    if same_path(&lib.path, dest_dir)
        || path_is_inside(dest_dir, &lib.path)
        || path_is_inside(&lib.path, dest_dir)
    {
        return Err(MountError::Conflict(
            "destination mount directory cannot overlap with or reside inside the source library"
                .into(),
        ));
    }
    if dest_dir.exists() {
        if !dest_dir.is_dir() {
            return Err(MountError::Conflict(format!(
                "destination path exists and is not a directory: {}",
                dest_dir.display()
            )));
        }
        let non_empty = fs::read_dir(dest_dir)
            .map_err(|e| MountError::Io(format!("read destination dir: {e}")))?
            .next()
            .is_some();
        if non_empty && !opts.dry_run {
            return Err(MountError::Conflict(format!(
                "destination directory is not empty: {}",
                dest_dir.display()
            )));
        }
    }

    let library_id = lib
        .library_id
        .clone()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| stable_library_key_in(state_dir, &lib.path));

    // Resolve matching privacy-safe records
    let mut selected: Vec<&ItemRecord> = Vec::new();
    if !opts.explicit_ids.is_empty() {
        let mut seen = HashSet::new();
        for raw_id in &opts.explicit_ids {
            let id = raw_id.trim();
            if id.is_empty() || !seen.insert(id.to_string()) {
                continue;
            }
            if let Some(&idx) = lib.id_to_idx.get(id) {
                let rec = &lib.records[idx];
                if lib.is_item_in_vault(rec) || lib.is_rec_mcp_hidden(rec) {
                    return Err(MountError::PrivacyDenied(format!(
                        "asset '{id}' is isolated by privacy-safe Private Vault policy"
                    )));
                }
                if !rec.is_deleted {
                    selected.push(rec);
                }
            }
        }
    } else {
        let sel = opts.selector.trim();
        let mut folder_filter: Option<String> = None;
        let mut text_query: Option<String> = None;

        if sel.is_empty() || sel == "*" || sel.eq_ignore_ascii_case("all") {
            // Mount all visible active assets
        } else if let Some(q_rest) = sel.strip_prefix("q:").or_else(|| sel.strip_prefix("query:")) {
            let trimmed = q_rest.trim();
            if !trimmed.is_empty() {
                text_query = Some(trimmed.to_string());
            }
        } else if lib.folder_nodes.contains_key(sel) {
            if lib.is_folder_in_vault(sel) {
                return Err(MountError::PrivacyDenied(format!(
                    "folder '{sel}' is isolated by privacy-safe Private Vault policy"
                )));
            }
            folder_filter = Some(sel.to_string());
        } else {
            let sel_low = sel.to_lowercase();
            let matched_folder = lib.flat_folders.iter().find(|f| {
                !lib.is_folder_in_vault(&f.id) && f.name.to_lowercase() == sel_low
            });
            if let Some(f) = matched_folder {
                folder_filter = Some(f.id.clone());
            } else if lib
                .flat_folders
                .iter()
                .any(|f| lib.is_folder_in_vault(&f.id) && f.name.to_lowercase() == sel_low)
            {
                return Err(MountError::PrivacyDenied(format!(
                    "folder '{sel}' is isolated by privacy-safe Private Vault policy"
                )));
            } else {
                // Treat selector as a full-text / filename / tag query
                text_query = Some(sel.to_string());
            }
        }

        let qp = QueryParams {
            folder: folder_filter.as_deref(),
            tag: opts.tag.as_deref(),
            ext: opts.ext.as_deref(),
            q: text_query.as_deref(),
            sort: "btime_desc",
            offset: 0,
            limit: None,
            include_deleted: false,
            mcp_context: true,
            ..Default::default()
        };
        let (rows, _) = lib.query(&qp);
        for rec in rows {
            if !rec.is_deleted && !lib.is_item_in_vault(rec) && !lib.is_rec_mcp_hidden(rec) {
                selected.push(rec);
            }
        }
    }

    if let Some(lim) = opts.limit {
        selected.truncate(lim);
    }

    let total_matched = selected.len();
    let sha_map = lookup_catalog_sha256_map(lib);
    let mut dataless_ids: Vec<String> = Vec::new();
    let mut skipped_count: usize = 0;

    // Pre-scan dataless before touching disk
    let mut ready: Vec<(&ItemRecord, PathBuf)> = Vec::with_capacity(selected.len());
    for rec in selected {
        let Some(ref orig) = rec.original else {
            skipped_count += 1;
            continue;
        };
        if is_cloud_evicted_path(orig) {
            dataless_ids.push(rec.id.clone());
            continue;
        }
        if !orig.exists() {
            skipped_count += 1;
            continue;
        }
        ready.push((rec, orig.clone()));
    }

    if !dataless_ids.is_empty() && (opts.fail_on_dataless || ready.is_empty()) {
        return Err(MountError::Dataless(dataless_ids));
    }

    if !opts.dry_run {
        fs::create_dir_all(dest_dir)
            .map_err(|e| MountError::Io(format!("create mount destination dir: {e}")))?;
    }

    let mut used_rel_paths: HashSet<String> = HashSet::with_capacity(ready.len());
    let mut entries: Vec<MountedEntry> = Vec::with_capacity(ready.len());
    let mut cloned_count = 0usize;
    let mut hardlinked_count = 0usize;
    let mut symlinked_count = 0usize;
    let mut copied_count = 0usize;
    let mut total_bytes = 0u64;

    for (rec, src_path) in ready {
        let base_stem = sanitize_filename_component(&rec.name);
        let ext_clean = rec.ext.trim().trim_start_matches('.').to_ascii_lowercase();
        let sub_dir = if opts.preserve_folders {
            resolve_folder_rel_path(lib, rec)
        } else {
            PathBuf::new()
        };

        // Ensure unique filename inside destination without colliding
        let mut candidate_name = if ext_clean.is_empty() {
            base_stem.clone()
        } else {
            format!("{base_stem}.{ext_clean}")
        };
        let mut rel_path = sub_dir.join(&candidate_name);
        let mut rel_key = rel_path.to_string_lossy().to_ascii_lowercase();
        if !used_rel_paths.insert(rel_key.clone()) {
            let short_id: String = rec.id.chars().take(8).collect();
            candidate_name = if ext_clean.is_empty() {
                format!("{base_stem}_{short_id}")
            } else {
                format!("{base_stem}_{short_id}.{ext_clean}")
            };
            rel_path = sub_dir.join(&candidate_name);
            rel_key = rel_path.to_string_lossy().to_ascii_lowercase();
            let mut n = 2usize;
            while !used_rel_paths.insert(rel_key.clone()) {
                candidate_name = if ext_clean.is_empty() {
                    format!("{base_stem}_{short_id}_{n}")
                } else {
                    format!("{base_stem}_{short_id}_{n}.{ext_clean}")
                };
                rel_path = sub_dir.join(&candidate_name);
                rel_key = rel_path.to_string_lossy().to_ascii_lowercase();
                n += 1;
            }
        }

        let dst_path = dest_dir.join(&rel_path);
        let size_bytes = fs::symlink_metadata(&src_path)
            .map(|m| m.len())
            .unwrap_or_else(|_| rec.size.unwrap_or(0).max(0) as u64);

        let sha256 = if opts.verify_sha256 {
            Some(sha256_file_hex(&src_path).map_err(MountError::Io)?)
        } else if let Some(existing) = sha_map.get(&rec.id) {
            Some(existing.clone())
        } else if !opts.dry_run {
            sha256_file_hex(&src_path).ok()
        } else {
            None
        };

        let strategy = if opts.dry_run {
            format!("dry_run:{}", opts.mode.as_str())
        } else {
            if let Some(parent) = dst_path.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| MountError::Io(format!("create subdir {}: {e}", parent.display())))?;
            }
            match opts.mode {
                MountMode::Symlink => {
                    #[cfg(unix)]
                    {
                        std::os::unix::fs::symlink(&src_path, &dst_path).map_err(|e| {
                            MountError::Io(format!("symlink {} -> {}: {e}", dst_path.display(), src_path.display()))
                        })?;
                    }
                    #[cfg(not(unix))]
                    {
                        fs::copy(&src_path, &dst_path).map_err(|e| {
                            MountError::Io(format!("copy {}: {e}", src_path.display()))
                        })?;
                    }
                    symlinked_count += 1;
                    "symlink".to_string()
                }
                MountMode::CloneFile | MountMode::Hardlink | MountMode::Copy => {
                    let fmode = match opts.mode {
                        MountMode::CloneFile => FileCopyMode::CloneFile,
                        MountMode::Hardlink => FileCopyMode::HardLink,
                        MountMode::Copy => FileCopyMode::Copy,
                        MountMode::Symlink => unreachable!(),
                    };
                    match place_entry(&src_path, &dst_path, fmode)
                        .map_err(|e| MountError::Io(format!("mount {} -> {}: {e}", src_path.display(), dst_path.display())))?
                    {
                        CopyOutcome::Cloned => {
                            cloned_count += 1;
                            "clonefile".to_string()
                        }
                        CopyOutcome::HardLinked => {
                            hardlinked_count += 1;
                            "hardlink".to_string()
                        }
                        CopyOutcome::Copied => {
                            copied_count += 1;
                            "copy".to_string()
                        }
                    }
                }
            }
        };

        total_bytes = total_bytes.saturating_add(size_bytes);
        let canonical_uri = match sha256.as_deref().filter(|s| !s.is_empty()) {
            Some(sha) => {
                let prefix: String = sha.chars().take(16).collect();
                format!("trove://a/{library_id}/{}?sha256={prefix}", rec.id)
            }
            None => format!("trove://a/{library_id}/{}", rec.id),
        };
        entries.push(MountedEntry {
            asset_id: rec.id.clone(),
            name: rec.name.clone(),
            ext: rec.ext.to_string(),
            canonical_uri,
            relative_path: rel_path.to_string_lossy().into_owned(),
            sha256,
            size_bytes,
            strategy,
        });
    }

    let manifest_path = dest_dir.join(MOUNT_MANIFEST_FILENAME);
    if !opts.dry_run {
        let manifest = MountManifest {
            schema_version: 1,
            library_id: library_id.clone(),
            library_name: lib.name.clone(),
            source_library_path: lib.path.to_string_lossy().into_owned(),
            selector: opts.selector.clone(),
            mode: opts.mode.as_str().to_string(),
            mounted_at_ms: now_ms(),
            entry_count: entries.len(),
            total_bytes,
            entries: entries.clone(),
        };
        let bytes = serde_json::to_vec_pretty(&manifest)
            .map_err(|e| MountError::Io(format!("encode mount manifest: {e}")))?;
        fs::write(&manifest_path, &bytes)
            .map_err(|e| MountError::Io(format!("write mount manifest: {e}")))?;
    }

    Ok(MountReport {
        schema_version: 1,
        ok: true,
        dry_run: opts.dry_run,
        library_id,
        library_name: lib.name.clone(),
        dest_dir: dest_dir.to_string_lossy().into_owned(),
        manifest_path: manifest_path.to_string_lossy().into_owned(),
        mode: opts.mode.as_str().to_string(),
        total_matched,
        mounted_count: entries.len(),
        cloned_count,
        hardlinked_count,
        symlinked_count,
        copied_count,
        dataless_count: dataless_ids.len(),
        dataless_ids,
        skipped_count,
        total_bytes,
        entries,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_store::{FolderCreate, Store};

    #[test]
    fn mount_apfs_clonefile_projection_manifest_vault_isolation_and_zero_source_mutation() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!("trove_mount_test_{}_{nanos}", std::process::id()));
        let state_dir = base.join("state");
        let lib_dir = base.join("Proj.trovelib");
        fs::create_dir_all(&state_dir).unwrap();

        let mut st = Store::create_managed(&lib_dir, "Proj").unwrap();
        st.create_folders_batch(
            &[
                FolderCreate {
                    id: "F_HERO".into(),
                    parent_id: None,
                    name: "HeroShots".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 0,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
                FolderCreate {
                    id: "F_VAULT".into(),
                    parent_id: None,
                    name: "SecretVault".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 1,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
            ],
            "seed-folders",
        )
        .unwrap();
        st.workflow_mutate_with_result_json(
            "vault_folders.set",
            r#"{"folderIds":["F_VAULT"]}"#,
        )
        .unwrap();
        drop(st);

        let src_pub = base.join("HeroDoc.txt");
        let src_sec = base.join("SecretDoc.txt");
        fs::write(&src_pub, b"public hero payload").unwrap();
        fs::write(&src_sec, b"secret vault payload").unwrap();

        let r_pub = crate::cli::run_cli(&[
            "import".into(),
            lib_dir.to_string_lossy().into_owned(),
            src_pub.to_string_lossy().into_owned(),
            "--folder".into(),
            "F_HERO".into(),
            "--json".into(),
        ]);
        assert_eq!(r_pub.exit_code, 0, "{} {}", r_pub.stdout, r_pub.stderr);
        let pub_rep: serde_json::Value = serde_json::from_str(&r_pub.stdout).unwrap();
        let r_sec = crate::cli::run_cli(&[
            "import".into(),
            lib_dir.to_string_lossy().into_owned(),
            src_sec.to_string_lossy().into_owned(),
            "--folder".into(),
            "F_VAULT".into(),
            "--json".into(),
        ]);
        assert_eq!(r_sec.exit_code, 0, "{} {}", r_sec.stdout, r_sec.stderr);
        let sec_rep: serde_json::Value = serde_json::from_str(&r_sec.stdout).unwrap();
        let pub_id = pub_rep["ids"][0].as_str().unwrap().to_string();
        let sec_id = sec_rep["ids"][0].as_str().unwrap().to_string();

        let lib = Library::open_auto(&lib_dir, Some(&state_dir), None).unwrap();
        let orig_pub = lib.records[lib.id_to_idx[&pub_id]].original.clone().unwrap();
        let src_mtime_before = fs::metadata(&orig_pub).unwrap().modified().unwrap();

        // 1. Refuse destination inside source library
        let bad_dst = lib_dir.join("mounted_inside");
        let err = mount_library_projection(
            &lib,
            &state_dir,
            &bad_dst,
            &MountOptions {
                selector: "all".into(),
                ..Default::default()
            },
        )
        .unwrap_err();
        assert!(matches!(err, MountError::Conflict(_)));

        // 2. Refuse mounting Private Vault folder directly
        let vault_dst = base.join("vault_mount");
        let verr = mount_library_projection(
            &lib,
            &state_dir,
            &vault_dst,
            &MountOptions {
                selector: "F_VAULT".into(),
                ..Default::default()
            },
        )
        .unwrap_err();
        assert!(matches!(verr, MountError::PrivacyDenied(_)));

        // 3. Mount "all" -> only public asset projected, manifest written with SHA-256 + canonicalUri, source untouched
        let ok_dst = base.join("hero_projection");
        let rep = mount_library_projection(
            &lib,
            &state_dir,
            &ok_dst,
            &MountOptions {
                selector: "all".into(),
                mode: MountMode::CloneFile,
                preserve_folders: true,
                verify_sha256: true,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(rep.mounted_count, 1);
        assert_eq!(rep.entries[0].asset_id, pub_id);
        assert!(rep.entries[0].canonical_uri.starts_with("trove://a/"));
        assert!(rep.entries[0].sha256.as_ref().unwrap().len() == 64);
        assert!(ok_dst.join("HeroShots/HeroDoc.txt").is_file());
        assert!(ok_dst.join(MOUNT_MANIFEST_FILENAME).is_file());
        let manifest_raw = fs::read_to_string(ok_dst.join(MOUNT_MANIFEST_FILENAME)).unwrap();
        assert!(!manifest_raw.contains(&sec_id));
        assert_eq!(
            fs::metadata(&orig_pub).unwrap().modified().unwrap(),
            src_mtime_before,
            "source library file must remain untouched"
        );

        let _ = fs::remove_dir_all(&base);
    }
}
