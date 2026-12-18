use super::*;

/// Compute staging directory path `<dst>.migrating`.
pub fn staging_path_for(dst: &Path) -> PathBuf {
    let mut os = dst.as_os_str().to_os_string();
    os.push(".migrating");
    PathBuf::from(os)
}

/// Compute checkpoint file path inside `<dst>.migrating/.migration_checkpoint.json`.
pub fn checkpoint_path_for(dst: &Path) -> PathBuf {
    staging_path_for(dst).join(CHECKPOINT_FILENAME)
}

pub(super) fn load_checkpoint(staging_dir: &Path) -> Option<MigrationCheckpoint> {
    let p = staging_dir.join(CHECKPOINT_FILENAME);
    let data = fs::read(&p).ok()?;
    serde_json::from_slice(&data).ok()
}

pub(super) fn save_checkpoint_atomic(staging_dir: &Path, cp: &MigrationCheckpoint) -> std::io::Result<()> {
    let dst = staging_dir.join(CHECKPOINT_FILENAME);
    let tmp = staging_dir.join(format!("{CHECKPOINT_FILENAME}.tmp"));
    let bytes = serde_json::to_vec_pretty(cp)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    fs::write(&tmp, &bytes)?;
    fs::rename(&tmp, &dst)?;
    Ok(())
}

pub(super) fn remove_checkpoint_files(staging_dir: &Path) {
    let _ = fs::remove_file(staging_dir.join(CHECKPOINT_FILENAME));
    let _ = fs::remove_file(staging_dir.join(format!("{CHECKPOINT_FILENAME}.tmp")));
}

pub(crate) struct StagingGuard {
    path: Option<PathBuf>,
}

impl StagingGuard {
    pub(crate) fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    pub(crate) fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for StagingGuard {
    fn drop(&mut self) {
        if let Some(ref p) = self.path {
            let _ = fs::remove_dir_all(p);
        }
    }
}

pub(super) fn validate_paths_fast_opts(src: &Path, dst: &Path, resume: bool) -> MigrateResult<()> {
    if !src.is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "source directory does not exist: {}",
            src.display()
        )));
    }
    if !src.join("metadata.json").is_file() && !src.join("images").is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "not a valid Eagle .library (missing metadata.json and images/): {}",
            src.display()
        )));
    }
    if dst.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination path cannot be empty".into(),
        ));
    }
    if dst.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists: {}",
            dst.display()
        )));
    }
    let staging = staging_path_for(dst);
    if staging.exists() {
        if !resume {
            return Err(MigrationError::InvalidDestination(format!(
                "staging directory already exists: {} (pass --resume to continue from checkpoint)",
                staging.display()
            )));
        }
        if !staging.is_dir() {
            return Err(MigrationError::InvalidDestination(format!(
                "staging path is not a directory: {}",
                staging.display()
            )));
        }
        if let Some(cp) = load_checkpoint(&staging) {
            if !same_path(Path::new(&cp.src_path), src) {
                return Err(MigrationError::InvalidDestination(format!(
                    "existing migration checkpoint belongs to '{}' instead of '{}'",
                    cp.src_path,
                    src.display()
                )));
            }
        }
    }
    if same_path(src, dst) || path_is_inside(dst, src) || path_is_inside(src, dst) {
        return Err(MigrationError::InvalidDestination(
            "destination cannot overlap with source Eagle .library".into(),
        ));
    }
    Ok(())
}
