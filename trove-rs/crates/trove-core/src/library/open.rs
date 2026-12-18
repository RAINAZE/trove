//! Library opening (`open`, `open_managed_v1`, `open_inplace`, `open_auto`), sync-state toggles,
//! and lock-free two-phase In-Place file probing & reconciliation.

use std::fs;
use std::path::{Path, PathBuf};
use trove_store::read::{AssetAiMetaRow, AssetExifRow};
use trove_store::{
    is_cloud_synced_path, probe_library, reconcile_prepare_lockfree, scan_sync_conflict_files,
    InPlaceFileProbe, InPlaceOpenOptions, LibraryKind, ReconcileBatchPlan, ReconcileReport, Store,
    XmpMode,
};

use super::{detect_library_mode, Library, LibraryMode};
use crate::asset::probe_asset_for_import;
use crate::meta_probe::probe_file_v3;
use crate::platform::state_dir_default;

#[derive(Debug)]
pub enum ReconcileError {
    BeforeCommit(String),
    Refresh(trove_store::StoreError),
}

impl std::fmt::Display for ReconcileError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::BeforeCommit(msg) => f.write_str(msg),
            Self::Refresh(err) => f.write_str(&super::committed_refresh_message(err)),
        }
    }
}

impl std::error::Error for ReconcileError {}

impl From<String> for ReconcileError {
    fn from(message: String) -> Self {
        Self::BeforeCommit(message)
    }
}

impl Library {
    pub fn open(path: &Path, index_cache_dir: Option<&Path>) -> Result<Self, String> {
        let abs = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        if !abs.is_dir() {
            return Err(format!("library directory does not exist: {}", abs.display()));
        }
        if abs.join("manifest.json").is_file() && abs.join("catalog.sqlite").is_file() {
            return Self::open_managed_v1(&abs);
        }
        let mut lib = Self::empty_shell(abs, LibraryMode::EagleLegacy, index_cache_dir);
        lib.conflict_files = scan_sync_conflict_files(&lib.path);
        lib.has_sync_conflict = !lib.conflict_files.is_empty();
        lib.is_cloud_synced_path = is_cloud_synced_path(&lib.path);
        lib.load_meta();
        lib.load_items();
        lib.reindex();
        Ok(lib)
    }

    /// Returns `true` when the library is online and free of cloud-sync conflict locks.
    #[inline]
    pub fn is_writable_state(&self) -> bool {
        !self.is_offline_readonly && !self.has_sync_conflict
    }

    /// Toggle Sync-Safe Mode (`DELETE` rollback journal vs `WAL`) on `.trovelib` / `InPlace` libraries.
    pub fn set_sync_safe_mode(&mut self, enabled: bool) -> Result<(), String> {
        let Some(ref mtx) = self.store else {
            return Err("Sync-Safe 模式仅适用于 .trovelib / 原位 SQLite 库".into());
        };
        let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .set_sync_safe_mode(enabled)
            .map_err(|e| format!("set_sync_safe_mode failed: {e}"))?;
        self.sync_safe_mode = guard.is_sync_safe_mode();
        self.rev += 1;
        Ok(())
    }

    /// Update XMP Sidecar sync mode (`Off` / `Read` / `ReadWrite`) on SQLite-backed libraries.
    pub fn set_xmp_mode(&mut self, mode: XmpMode) -> Result<(), String> {
        let Some(ref mtx) = self.store else {
            return Err("XMP Sidecar 模式仅适用于原位 / .trovelib SQLite 库".into());
        };
        let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .set_xmp_mode(mode)
            .map_err(|e| format!("set_xmp_mode failed: {e}"))?;
        self.xmp_mode = guard.xmp_mode();
        self.rev += 1;
        Ok(())
    }

    /// Rescan library & catalog directories for cloud-sync conflict files and refresh sync flags.
    pub fn refresh_sync_state(&mut self) {
        let mut dirs: Vec<&Path> = Vec::with_capacity(2);
        let cat_parent = self.catalog_path.as_deref().and_then(Path::parent);
        if self.mode == LibraryMode::InPlace {
            // In-Place iron law: ONLY scan the out-of-library `STATE_DIR/inplace/<id>/` catalog dir,
            // never the user's mounted original directory (`self.path`).
            if let Some(cp) = cat_parent {
                dirs.push(cp);
            }
        } else {
            dirs.push(self.path.as_path());
            if let Some(cp) = cat_parent {
                if cp != self.path.as_path() {
                    dirs.push(cp);
                }
            }
        }
        let mut found = Vec::new();
        for d in dirs {
            found.extend(scan_sync_conflict_files(d));
        }
        found.sort();
        found.dedup();
        self.has_sync_conflict = !found.is_empty();
        self.conflict_files = found;
        self.is_cloud_synced_path = is_cloud_synced_path(&self.path);
        if let Some(ref mtx) = self.store {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            self.sync_safe_mode = guard.is_sync_safe_mode();
            self.xmp_mode = guard.xmp_mode();
        }
    }

    /// Explicitly create and populate the on-demand FTS5 trigram index (`fts_assets`).
    /// Returns `Ok(true)` if newly built, `Ok(false)` if already active or unsupported.
    pub fn ensure_fts_index(&mut self) -> Result<bool, String> {
        let Some(ref mtx) = self.store else {
            return Ok(false);
        };
        let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .ensure_fts_index()
            .map_err(|e| format!("ensure_fts_index failed: {e}"))
    }

    /// Open a native `.trovelib` v1 package directly from `trove-store` (zero directory scanning / `lstat`).
    pub fn open_managed_v1(abs: &Path) -> Result<Self, String> {
        let store = Store::open_managed(abs).map_err(|e| format!("open .trovelib failed: {e}"))?;
        Self::from_open_store(abs.to_path_buf(), LibraryMode::ManagedV1, None, false, store)
    }

    /// Rich pure-Rust media/EXIF/AI file probe passed into `Store::reconcile_paths_with_probe`.
    pub fn build_inplace_file_probe(
        path: &Path,
        ext_lower: &str,
        is_package: bool,
    ) -> InPlaceFileProbe {
        let mime = match ext_lower {
            "png" => Some("image/png"),
            "jpg" | "jpeg" => Some("image/jpeg"),
            "webp" => Some("image/webp"),
            "gif" => Some("image/gif"),
            "bmp" => Some("image/bmp"),
            "tif" | "tiff" => Some("image/tiff"),
            "heic" | "heif" => Some("image/heic"),
            "avif" => Some("image/avif"),
            "svg" => Some("image/svg+xml"),
            "pdf" => Some("application/pdf"),
            "mp4" | "m4v" => Some("video/mp4"),
            "mov" => Some("video/quicktime"),
            "webm" => Some("video/webm"),
            "psd" => Some("image/vnd.adobe.photoshop"),
            _ => None,
        }
        .map(str::to_string);

        if is_package {
            return InPlaceFileProbe {
                mime,
                ..Default::default()
            };
        }

        let ((mut w, mut h), palettes, video) = probe_asset_for_import(path, ext_lower);
        let mut dominant_rgb = palettes
            .first()
            .and_then(|p| p.get("color"))
            .and_then(trove_types::value_to_rgb)
            .map(|rgb| ((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64));
        let mut palettes_json = if palettes.is_empty() {
            None
        } else {
            serde_json::to_string(&palettes).ok()
        };

        let v3 = probe_file_v3(path);
        if palettes_json.is_none() && !v3.extracted_palettes.is_empty() {
            let synth: Vec<serde_json::Value> = v3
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
                if let Some((rgb, _)) = v3.extracted_palettes.first() {
                    dominant_rgb =
                        Some(((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64));
                }
            }
            palettes_json = serde_json::to_string(&synth).ok();
        }
        if w == 0 || h == 0 {
            if let (Some(vw), Some(vh)) = (v3.width, v3.height) {
                if vw > 0 && vh > 0 {
                    w = vw;
                    h = vh;
                }
            }
        }
        let meta_p = v3.base;
        let mut exif = meta_p.exif.map(|e| AssetExifRow {
            asset_id: String::new(),
            camera: e.camera,
            lens: e.lens,
            iso: e.iso,
            aperture: e.aperture,
            focal_length: e.focal_length,
            shutter_sec: e.shutter_sec,
            taken_at_ms: e.taken_at_ms,
            orientation: e.orientation.map(|v| v as i64),
            color_space: e.color_space,
            gps_lat: e.gps_lat,
            gps_lon: e.gps_lon,
            raw_exif_json: None,
        });
        let ai_meta = meta_p.ai.map(|a| AssetAiMetaRow {
            asset_id: String::new(),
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

        let mut media_flags = meta_p.media_flags;
        let mut v3_traits = v3.traits;
        let mut color_profile = meta_p.color_profile;
        let mut domain_meta = v3.domain_meta;
        if let Some(ref v) = video {
            if v.is_hdr {
                media_flags |= crate::record::MEDIA_FLAG_HDR;
                v3_traits |= trove_types::trait_bits::HDR;
            }
            if v.has_alpha {
                media_flags |= crate::record::MEDIA_FLAG_HAS_ALPHA;
                v3_traits |= trove_types::trait_bits::HAS_ALPHA | trove_types::trait_bits::VFX_OVERLAY;
            }
            if let Some(ha) = v.has_audio {
                if ha {
                    v3_traits |= trove_types::trait_bits::HAS_AUDIO;
                } else {
                    v3_traits &= !trove_types::trait_bits::HAS_AUDIO;
                }
            }
            if v.gps_lat.is_some() && v.gps_lon.is_some() {
                media_flags |= crate::record::MEDIA_FLAG_HAS_GPS;
                v3_traits |= trove_types::trait_bits::HAS_GPS;
                let ex = exif.get_or_insert_with(|| AssetExifRow {
                    asset_id: String::new(),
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
                if ex.gps_lat.is_none() {
                    ex.gps_lat = v.gps_lat;
                    ex.gps_lon = v.gps_lon;
                }
                if ex.camera.is_none() {
                    ex.camera = v.camera_make_model.clone();
                }
            }
            if color_profile.is_none() {
                if let Some(ref cp) = v.color_profile {
                    color_profile = Some(cp.clone());
                    if matches!(cp.as_str(), "Display P3" | "Rec.2020" | "Adobe RGB") {
                        media_flags |= crate::record::MEDIA_FLAG_WIDE_GAMUT;
                        v3_traits |= trove_types::trait_bits::WIDE_GAMUT;
                    }
                }
            }
            // Ensure video probe fields are merged into domain_meta.meta_json if not already present
            let mut extra = serde_json::Map::new();
            if let Some(fps) = v.fps {
                extra.insert("fps".to_string(), serde_json::json!(fps));
            }
            if v.is_vfr {
                extra.insert("isVfr".to_string(), serde_json::json!(true));
            }
            if let Some(ref c) = v.codec {
                extra.insert("videoCodec".to_string(), serde_json::json!(c));
            }
            if let Some(br) = v.bitrate_kbps {
                extra.insert("bitrateKbps".to_string(), serde_json::json!(br));
            }
            if let Some(bd) = v.bit_depth {
                extra.insert("bitDepth".to_string(), serde_json::json!(bd));
            }
            if let Some(ha) = v.has_audio {
                extra.insert("hasAudio".to_string(), serde_json::json!(ha));
            }
            if let Some(ref ac) = v.audio_codec {
                extra.insert("audioCodec".to_string(), serde_json::json!(ac));
            }
            if let Some(ch) = v.audio_channels {
                extra.insert("audioChannels".to_string(), serde_json::json!(ch));
            }
            if let Some(sr) = v.audio_sample_rate {
                extra.insert("audioSampleRate".to_string(), serde_json::json!(sr));
            }
            if v.rotation_deg != 0 {
                extra.insert("rotationDeg".to_string(), serde_json::json!(v.rotation_deg));
            }
            if let Some(ref ht) = v.hdr_transfer {
                extra.insert("hdrTransfer".to_string(), serde_json::json!(ht));
            }
            if let Some(ref lp) = v.log_profile {
                extra.insert("logProfile".to_string(), serde_json::json!(lp));
                v3_traits |= trove_types::trait_bits::LOG_COLOR_SPACE;
            }
            if let Some(ref tc) = v.start_timecode {
                extra.insert("startTimecode".to_string(), serde_json::json!(tc));
            }
            if v.has_alpha {
                extra.insert("hasAlpha".to_string(), serde_json::json!(true));
            }
            if !extra.is_empty() {
                let dm = domain_meta.get_or_insert_with(trove_store::AssetDomainMetaRow::default);
                dm.meta_json = crate::meta_probe::merge_meta_json_fields(dm.meta_json.take(), extra);
            }
        }
        let duration_sec = video
            .and_then(|v| v.duration)
            .or(v3.duration_sec)
            .or_else(|| meta_p.audio.as_ref().and_then(|a| a.duration_sec));
        let audio_waveform = meta_p.audio.as_ref().and_then(|au| {
            if au.waveform_peaks.is_empty() {
                None
            } else {
                Some(trove_store::AudioWaveformPayload {
                    peaks: au.waveform_peaks.clone(),
                    sample_rate: au.sample_rate.map(|v| v as i64),
                    bitrate_kbps: au.bitrate_kbps.map(|v| v as i64),
                    bpm: au.bpm,
                })
            }
        });

        InPlaceFileProbe {
            width: if w > 0 { Some(w as f64) } else { None },
            height: if h > 0 { Some(h as f64) } else { None },
            duration_sec,
            dominant_rgb,
            palettes_json,
            mime,
            exif,
            ai_meta,
            media_flags,
            frame_count: meta_p.frame_count.max(1),
            raw_preview_offset: meta_p.raw_preview_offset.map(|v| v as i64),
            raw_preview_len: meta_p.raw_preview_len.map(|v| v as i64),
            color_profile,
            v3_domain: v3.domain as u8,
            v3_subtype: v3.subtype as u8,
            v3_card_grammar: v3.card_grammar as u8,
            v3_traits,
            domain_meta,
            extracted_text: v3.extracted_text,
            text_source_kind: v3.text_source_kind,
            text_segments: v3.text_segments,
            compound_hint: v3.compound_hint,
            audio_waveform,
        }
    }

    /// Open (or mount for the first time) an In-Place library backed by an out-of-library
    /// catalog under `state_dir/inplace/<library_id>/catalog.sqlite`.
    ///
    /// - Offline / unmounted volumes open in read-only preview mode (`is_offline_readonly = true`)
    ///   without clearing or marking any catalog records missing.
    /// - Never writes any private files into `root_dir`.
    pub fn open_inplace(
        root_dir: &Path,
        state_dir: &Path,
        opts: &InPlaceOpenOptions,
    ) -> Result<Self, String> {
        let mut open_opts = opts.clone();
        // Suppress Store's built-in header-only initial scan so we run our full EXIF/AI probe instead.
        open_opts.initial_scan = Some(false);
        let mut store = Store::open_inplace_in_state_dir(root_dir, state_dir, &open_opts)
            .map_err(|e| format!("open in-place library failed: {e}"))?;
        let is_offline = store.is_offline();
        if !is_offline && !store.has_sync_conflict() {
            let need_scan = match opts.initial_scan {
                Some(true) => true,
                Some(false) => false,
                None => {
                    let count: i64 = store
                        .conn()
                        .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
                        .unwrap_or(0);
                    count == 0
                }
            };
            if need_scan {
                store
                    .reconcile_paths_with_probe(&[], true, Self::build_inplace_file_probe)
                    .map_err(|e| format!("initial in-place scan failed: {e}"))?;
            }
        }
        let abs = if is_offline {
            store.root_dir().to_path_buf()
        } else {
            fs::canonicalize(store.root_dir()).unwrap_or_else(|_| store.root_dir().to_path_buf())
        };
        Self::from_open_store(
            abs,
            LibraryMode::InPlace,
            Some(state_dir.to_path_buf()),
            is_offline,
            store,
        )
    }

    /// Auto-detect and open Eagle `.library`, native `.trovelib`, or a registered `InPlace` folder.
    pub fn open_auto(
        path: &Path,
        state_dir: Option<&Path>,
        index_cache_dir: Option<&Path>,
    ) -> Result<Self, String> {
        if let Some(mode) = detect_library_mode(path) {
            return match mode {
                LibraryMode::ManagedV1 => {
                    let abs = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
                    Self::open_managed_v1(&abs)
                }
                LibraryMode::EagleLegacy | LibraryMode::InPlace => Self::open(path, index_cache_dir),
            };
        }
        let sdir = state_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| state_dir_default(None));
        let probed = probe_library(path, Some(&sdir));
        if probed.library_kind == LibraryKind::InPlace {
            let opts = InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id: probed.library_id,
                ..Default::default()
            };
            return Self::open_inplace(path, &sdir, &opts);
        }
        Self::open(path, index_cache_dir)
    }

    /// Extract read-only parameters needed to run Phase 1 of two-phase lock-free In-Place reconcile
    /// completely outside `RwLock<Library>` and `Store` mutex.
    pub fn inplace_reconcile_prep_info(&self) -> Result<(PathBuf, PathBuf, String), String> {
        if self.mode != LibraryMode::InPlace {
            return Err("reconcile_inplace 仅适用于原位模式（InPlace）库".into());
        }
        let db_path = self
            .catalog_path
            .clone()
            .ok_or_else(|| "in-place catalog_path missing".to_string())?;
        Ok((db_path, self.path.clone(), self.name.clone()))
    }

    /// Phase 1 (lock-free): walk mounted roots, probe EXIF/AI/media & XMP using a short-lived RO snapshot.
    pub fn prepare_reconcile_inplace_lockfree(
        db_path: &Path,
        root_dir: &Path,
        lib_name: &str,
        changed_paths: &[String],
        full_scan: bool,
    ) -> Result<ReconcileBatchPlan, String> {
        reconcile_prepare_lockfree(
            db_path,
            root_dir,
            lib_name,
            changed_paths,
            full_scan,
            Self::build_inplace_file_probe,
        )
        .map_err(|e| format!("reconcile prepare failed: {e}"))
    }

    /// Phase 2 (brief write lock): commit a pre-probed `ReconcileBatchPlan` to SQLite & memory projection.
    pub fn commit_reconcile_inplace_plan(
        &mut self,
        plan: ReconcileBatchPlan,
    ) -> Result<ReconcileReport, ReconcileError> {
        if self.mode != LibraryMode::InPlace {
            return Err(ReconcileError::BeforeCommit("reconcile_inplace 仅适用于原位模式（InPlace）库".into()));
        }
        let (report, refreshed_roots) = {
            let Some(ref mtx) = self.store else {
                return Err(ReconcileError::BeforeCommit("in-place store handle missing".into()));
            };
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let rep = guard
                .reconcile_commit_plan(plan)
                .map_err(|e| format!("reconcile commit failed: {e}"))?;
            let roots = guard.in_place_roots().map_err(ReconcileError::Refresh)?;
            (rep, roots)
        };

        let roots = refreshed_roots.into_iter()
            .map(|r| (r.root_id, PathBuf::from(r.abs_path)))
            .collect();
        let old_roots = std::mem::replace(&mut self.in_place_roots, roots);
        if !report.touched_ids.is_empty() || report.folders_changed {
            if let Err(e) = self.sync_from_store_delta(&report.touched_ids, report.folders_changed, None) {
                self.in_place_roots = old_roots;
                return Err(ReconcileError::Refresh(e));
            }
        }
        self.is_offline_readonly = report.offline;
        Ok(report)
    }

    /// Run deterministic In-Place reconciliation against the mounted user directory using the
    /// full pure-Rust EXIF/AI/palette probe and incrementally sync memory projection in O(K).
    pub fn reconcile_inplace(
        &mut self,
        changed_paths: &[String],
        full_scan: bool,
    ) -> Result<ReconcileReport, String> {
        let (db_path, root_dir, lib_name) = self.inplace_reconcile_prep_info()?;
        let plan = Self::prepare_reconcile_inplace_lockfree(
            &db_path,
            &root_dir,
            &lib_name,
            changed_paths,
            full_scan,
        )?;
        self.commit_reconcile_inplace_plan(plan).map_err(|e| e.to_string())
    }
}
