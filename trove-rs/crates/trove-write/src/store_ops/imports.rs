use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::asset::clean_name;
use trove_core::platform::{is_junk_name, path_is_inside};
use trove_core::Library;
use trove_store::{managed_media_rel_path, AssetUpsert, Store, StoreMode};
use crate::atomic::{new_id, now_ms, WResult, WriteError};
use crate::files::copy_entry_fast;
use crate::guard::rel_in_root;
use super::{map_store_err, with_locked_writable_store, ProbedV2MediaExt, build_managed_asset_upsert_from_v3};

fn collect_existing_asset_ids(
    store: &Store,
    loaded_lib: Option<&Library>,
) -> WResult<HashSet<String>> {
    if let Some(l) = loaded_lib {
        return Ok(l.id_to_idx.keys().cloned().collect());
    }
    store.catalog_asset_ids().map_err(map_store_err)
}

fn should_probe_v3_on_import(ext: &str) -> bool {
    let e = trove_types::norm_ext(ext);
    trove_core::nfo_probe::is_nfo_eligible_video_ext(&e)
        || matches!(
            e.as_str(),
            "webp"
                | "gif"
                | "apng"
                | "png"
                | "avif"
                | "heics"
                | "exr"
                | "hdr"
                | "ts"
                | "m2ts"
                | "mts"
                | "ogv"
                | "qt"
                | "ivf"
                | "ttf"
                | "otf"
                | "ttc"
                | "otc"
                | "woff"
                | "woff2"
                | "gltf"
                | "glb"
                | "obj"
                | "mtl"
                | "mtlx"
                | "usd"
                | "usda"
                | "usdc"
                | "usdz"
                | "fbx"
                | "json"
                | "plist"
                | "mp3"
                | "wav"
                | "flac"
                | "aiff"
                | "aif"
                | "aifc"
                | "m4a"
                | "m4b"
                | "m4r"
                | "ogg"
                | "oga"
                | "opus"
        )
}

fn probe_v3_and_collect_enrichment(
    iid: &str,
    src: &Path,
    dst: &Path,
    ext: &str,
    v3_enrichments: &mut Vec<trove_store::compound_reconcile::V3ProbeEnrichment>,
) -> Option<trove_core::meta_probe::MediaMetaProbeV3> {
    if !should_probe_v3_on_import(ext) {
        return None;
    }
    let orig_fname = src.file_name().and_then(|s| s.to_str());
    let mut v3 = trove_core::meta_probe::probe_file_v3_with_name(dst, orig_fname);
    if trove_core::nfo_probe::is_nfo_eligible_video_ext(ext) {
        trove_core::meta_probe::attach_nfo_from_source_path(src, &mut v3);
    }
    let cls = trove_types::classify_ext_v3(&trove_types::norm_ext(ext));
    let taxonomy_changed = v3.domain != cls.domain
        || v3.subtype != cls.subtype
        || v3.card_grammar != cls.card_grammar
        || v3.traits != cls.default_traits
        || v3.base.frame_count > 1;
    if taxonomy_changed
        || v3.domain_meta.is_some()
        || v3.extracted_text.is_some()
        || !v3.text_segments.is_empty()
    {
        let mut dm = v3.domain_meta.clone();
        if let Some(ref mut row) = dm {
            row.asset_id = iid.to_string();
        }
        v3_enrichments.push(trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: iid.to_string(),
            domain: v3.domain as u8,
            subtype: v3.subtype as u8,
            card_grammar: v3.card_grammar as u8,
            traits: v3.traits,
            frame_count: v3.base.frame_count.max(1),
            width: v3.width.map(|w| w as f64),
            height: v3.height.map(|h| h as f64),
            duration_sec: v3.duration_sec,
            raw_preview_offset: v3.base.raw_preview_offset.map(|v| v as i64),
            raw_preview_len: v3.base.raw_preview_len.map(|v| v as i64),
            color_profile: v3.base.color_profile.clone(),
            domain_meta: dm,
            audio_waveform: None,
            extracted_text: v3.extracted_text.clone(),
            text_source_kind: v3.text_source_kind.clone(),
            text_segments: v3.text_segments.clone(),
        });
    }
    Some(v3)
}

fn apply_post_import_v2_v3(
    store: &mut Store,
    root_id: &str,
    v2_exts: &[ProbedV2MediaExt],
    v3_enrichments: &[trove_store::compound_reconcile::V3ProbeEnrichment],
) {
    let mut c2pa_enrichments: Vec<trove_store::compound_reconcile::V3ProbeEnrichment> = Vec::new();
    for ext_row in v2_exts {
        let _ = store.set_asset_v2_media_ext(
            &ext_row.asset_id,
            ext_row.media_flags,
            ext_row.frame_count,
            ext_row.raw_preview_offset,
            ext_row.raw_preview_len,
            ext_row.color_profile.as_deref(),
        );
        if let Some(ref cj) = ext_row.c2pa_meta_json {
            let ext_l = trove_types::norm_ext(&ext_row.ext);
            let cls = trove_types::classify_ext_v3(&ext_l);
            let is_anim = ext_row.frame_count > 1
                || (ext_row.media_flags & trove_core::record::MEDIA_FLAG_ANIMATED) != 0;
            let (dom, sub, mut tr) = if is_anim && matches!(ext_l.as_str(), "webp" | "png" | "avif" | "heics") {
                (
                    trove_types::AssetDomain::MotionVideo,
                    trove_types::AssetSubtype::AnimatedImage,
                    cls.default_traits | trove_types::trait_bits::ANIMATED,
                )
            } else if !is_anim && matches!(ext_l.as_str(), "gif" | "apng") {
                (
                    trove_types::AssetDomain::Visual2d,
                    trove_types::AssetSubtype::RasterImage,
                    cls.default_traits & !trove_types::trait_bits::ANIMATED,
                )
            } else {
                (cls.domain, cls.subtype, cls.default_traits)
            };
            tr |= (ext_row.media_flags as u64) | trove_types::trait_bits::HAS_C2PA;
            c2pa_enrichments.push(trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: ext_row.asset_id.clone(),
                domain: dom as u8,
                subtype: sub as u8,
                card_grammar: cls.card_grammar as u8,
                traits: tr,
                frame_count: ext_row.frame_count.max(1),
                width: None,
                height: None,
                duration_sec: None,
                raw_preview_offset: ext_row.raw_preview_offset,
                raw_preview_len: ext_row.raw_preview_len,
                color_profile: ext_row.color_profile.clone(),
                domain_meta: Some(trove_store::AssetDomainMetaRow {
                    asset_id: ext_row.asset_id.clone(),
                    meta_json: Some(cj.clone()),
                    ..Default::default()
                }),
                audio_waveform: None,
                extracted_text: None,
                text_source_kind: None,
                text_segments: Vec::new(),
            });
        }
    }
    if !v3_enrichments.is_empty() {
        let _ = store.apply_v3_import_enrichments(root_id, v3_enrichments, &[]);
    }
    if !c2pa_enrichments.is_empty() {
        let _ = store.apply_v3_import_enrichments(root_id, &c2pa_enrichments, &[]);
    }
}

#[allow(clippy::too_many_arguments)]
pub fn import_files_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    paths: &[String],
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    force: bool,
    move_src: bool,
    overrides: Option<&HashMap<String, Value>>,
) -> WResult<Value> {
    let clean_tags: Vec<String> = tags
        .unwrap_or(&[])
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();
    let folders_vec: Vec<String> = folder_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| vec![s.to_string()])
        .unwrap_or_default();

    with_locked_writable_store(lib, loaded_lib, force, |store, lib| {
        let is_inplace = store.mode() == StoreMode::InPlace;
        let mut target_fs_rel_dir: Option<String> = None;
        if let Some(fid) = folders_vec.first() {
            let meta = store.load_meta_snapshot().map_err(map_store_err)?;
            let Some(folder_row) = meta.folders.iter().find(|f| f.id == *fid) else {
                return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
            };
            if is_inplace && folder_row.source == "fs" {
                target_fs_rel_dir = folder_row.fs_rel_dir.clone();
            }
        }
        let primary_root_id = if is_inplace {
            store.primary_root_id().map_err(map_store_err)?
        } else {
            "managed".to_string()
        };
        let mut used = collect_existing_asset_ids(store, loaded_lib)?;

        let t = now_ms();
        let media_root = lib.join("media");
        let inplace_target_dir = match target_fs_rel_dir.as_deref().filter(|s| !s.is_empty()) {
            Some(rel) => lib.join(rel.trim_start_matches('/')),
            None => lib.to_path_buf(),
        };
        let mut upserts: Vec<AssetUpsert> = Vec::new();
        let mut v2_exts: Vec<ProbedV2MediaExt> = Vec::new();
        let mut v3_enrichments: Vec<trove_store::compound_reconcile::V3ProbeEnrichment> = Vec::new();
        let mut imported_ids: Vec<String> = Vec::new();
        let mut skipped: Vec<Value> = Vec::new();
        let mut notes: Vec<String> = Vec::new();
        let mut copied_paths: Vec<PathBuf> = Vec::new();
        let mut pending_move_removals: Vec<(PathBuf, PathBuf)> = Vec::new();

        for raw_src in paths {
            let src = PathBuf::from(raw_src);
            if !src.is_file() {
                skipped.push(json!({"path": raw_src, "reason": "文件不存在或不是文件"}));
                continue;
            }
            if is_inplace && path_is_inside(&src, lib) {
                skipped.push(json!({"path": raw_src, "reason": "源文件已在原位挂载目录内，请直接触发对账"}));
                continue;
            }
            let iid = new_id(&used);
            used.insert(iid.clone());
            let ext = src
                .extension()
                .and_then(|s| s.to_str())
                .map(str::to_lowercase)
                .unwrap_or_default();
            let name = src
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&iid)
                .to_string();
            let (rel_path, dst) = if is_inplace {
                let safe_stem = clean_name(&name).unwrap_or_else(|_| iid.clone());
                let disk_ext = src
                    .extension()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(ext.as_str());
                let mut cand = if disk_ext.is_empty() {
                    safe_stem.clone()
                } else {
                    format!("{safe_stem}.{disk_ext}")
                };
                let mut idx_n = 0usize;
                let picked = loop {
                    let p = inplace_target_dir.join(&cand);
                    if !path_is_inside(&p, lib) {
                        break None;
                    }
                    if !p.exists() {
                        break Some(p);
                    }
                    idx_n += 1;
                    if idx_n > 200 {
                        break None;
                    }
                    cand = if disk_ext.is_empty() {
                        format!("{safe_stem}-{idx_n}")
                    } else {
                        format!("{safe_stem}-{idx_n}.{disk_ext}")
                    };
                };
                let Some(p) = picked else {
                    skipped.push(json!({"path": raw_src, "reason": "无法生成安全的原位目标文件名"}));
                    continue;
                };
                let rp = rel_in_root(&p, lib).map_err(|e| WriteError::BadRequest(e.to_string()))?;
                (rp, p)
            } else {
                let rp = managed_media_rel_path(&iid, &name, &ext);
                let p = media_root.join(&rp);
                (rp, p)
            };
            if let Some(parent) = dst.parent() {
                if let Err(e) = fs::create_dir_all(parent) {
                    skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                    continue;
                }
            }
            if let Err(e) = copy_entry_fast(&src, &dst) {
                skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                continue;
            }
            copied_paths.push(dst.clone());
            let size = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
            let ov = overrides.and_then(|m| m.get(raw_src)).and_then(|v| v.as_object());
            let v3_opt =
                probe_v3_and_collect_enrichment(&iid, &src, &dst, &ext, &mut v3_enrichments);
            let (mut up, v2_ext) = build_managed_asset_upsert_from_v3(
                &iid,
                &dst,
                &rel_path,
                &name,
                &ext,
                size,
                false,
                &clean_tags,
                &folders_vec,
                t,
                ov,
                v3_opt.as_ref(),
            );
            up.asset.root_id = primary_root_id.clone();
            if !is_inplace {
                let src_ctx = src
                    .parent()
                    .map(trove_store::managed_source_context_for_dir);
                up.asset.extra_json = trove_store::merge_source_context_into_extra_json(
                    up.asset.extra_json.as_deref(),
                    src_ctx.as_deref(),
                    Some(&name),
                );
            }
            upserts.push(up);
            if let Some(ext_row) = v2_ext {
                v2_exts.push(ext_row);
            }
            imported_ids.push(iid);
            if move_src && !path_is_inside(&src, lib) {
                pending_move_removals.push((src.clone(), dst.clone()));
                notes.push(format!(
                    "{} 已移入（原文件从原位置移走）",
                    src.file_name().unwrap_or_default().to_string_lossy()
                ));
            }
        }

        if upserts.is_empty() {
            return Ok(json!({
                "imported": 0,
                "ids": [],
                "skipped": skipped,
                "journal": Value::Null,
                "folder": folder_id,
                "notes": notes,
            }));
        }

        let label = format!("导入 {} 个素材", upserts.len());
        let history = if pending_move_removals.is_empty() {
            let rep = match store.upsert_assets_batch(&upserts, &label) {
                Ok(r) => r,
                Err(e) => {
                    for p in copied_paths {
                        let _ = fs::remove_file(p);
                    }
                    return Err(map_store_err(e));
                }
            };
            apply_post_import_v2_v3(store, &primary_root_id, &v2_exts, &v3_enrichments);
            rep.history
        } else {
            let (mut asset_undo, mut asset_redo, touched_assets) =
                match store.upsert_assets_batch_without_undo(&upserts) {
                    Ok(r) => r,
                    Err(e) => {
                        for p in copied_paths {
                            let _ = fs::remove_file(p);
                        }
                        return Err(map_store_err(e));
                    }
                };
            apply_post_import_v2_v3(store, &primary_root_id, &v2_exts, &v3_enrichments);
            asset_undo.reverse();
            for (src, dst) in pending_move_removals {
                match fs::remove_file(&src) {
                    Ok(()) => {
                        let src_s = src.to_string_lossy().into_owned();
                        let dst_s = dst.to_string_lossy().into_owned();
                        asset_undo.push(trove_store::UndoOp::FsMove {
                            from_path: dst_s.clone(),
                            to_path: src_s.clone(),
                        });
                        asset_redo.push(trove_store::UndoOp::FsMove {
                            from_path: src_s,
                            to_path: dst_s,
                        });
                    }
                    Err(e) => {
                        notes.push(format!(
                            "移除源文件失败（已保留副本）：{} ({e})",
                            src.display()
                        ));
                    }
                }
            }
            let rep = store
                .commit_custom_undo_entry(
                    "import.files",
                    &label,
                    &asset_undo,
                    &asset_redo,
                    touched_assets,
                    Vec::new(),
                )
                .map_err(map_store_err)?;
            rep.history
        };

        Ok(json!({
            "imported": imported_ids.len(),
            "ids": imported_ids,
            "skipped": skipped,
            "journal": Value::Null,
            "folder": folder_id,
            "notes": notes,
            "history": history,
        }))
    })
}

#[allow(clippy::too_many_arguments)]
pub fn import_tree_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    root: &Path,
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    force: bool,
    move_src: bool,
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    if !root.is_dir() {
        return Err(WriteError::BadRequest(format!("不是目录：{}", root.display())));
    }
    if path_is_inside(root, &lib_canon) || path_is_inside(&lib_canon, root) {
        return Err(WriteError::BadRequest(format!(
            "不能导入当前库自身或其祖先/子目录：{}",
            root.display()
        )));
    }

    let clean_tags: Vec<String> = tags
        .unwrap_or(&[])
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    with_locked_writable_store(&lib_canon, loaded_lib, force, |store, lib| {
        if store.mode() == StoreMode::InPlace {
            return Err(WriteError::Refused(
                "原位模式不支持 import.tree 托管复制：请直接将文件夹放入挂载目录并触发对账（reconcile）".into(),
            ));
        }
        let mut buckets: BTreeMap<Vec<String>, Vec<String>> = BTreeMap::new();
        fn walk_src(
            base: &Path,
            lib: &Path,
            rel: Vec<String>,
            out: &mut BTreeMap<Vec<String>, Vec<String>>,
        ) {
            let mut dirs = Vec::new();
            let mut files = Vec::new();
            if let Ok(rd) = fs::read_dir(base) {
                for e in rd.flatten() {
                    let nm = e.file_name().to_string_lossy().into_owned();
                    if is_junk_name(&nm) {
                        continue;
                    }
                    let p = e.path();
                    if path_is_inside(&p, lib) {
                        continue;
                    }
                    let Ok(ft) = e.file_type() else { continue };
                    if ft.is_dir() {
                        dirs.push((nm, p));
                    } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                        files.push(p.to_string_lossy().into_owned());
                    }
                }
            }
            dirs.sort_by(|a, b| a.0.cmp(&b.0));
            files.sort();
            out.insert(rel.clone(), files);
            for (nm, p) in dirs {
                let mut next = rel.clone();
                next.push(nm);
                walk_src(&p, lib, next, out);
            }
        }
        walk_src(root, lib, Vec::new(), &mut buckets);

        let mut rels: Vec<Vec<String>> = buckets.keys().cloned().collect();
        rels.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));

        let root_name = root
            .file_name()
            .and_then(|s| s.to_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("import")
            .to_string();
        let prefixed_rels: Vec<Vec<String>> = rels
            .iter()
            .map(|rel| {
                let mut v = Vec::with_capacity(rel.len() + 1);
                v.push(root_name.clone());
                v.extend(rel.iter().cloned());
                v
            })
            .collect();

        // Ensure folders WITHOUT writing an undo entry yet so folders + items share ONE undo step.
        let (made_prefixed, created_rows, created_summary) = store
            .ensure_folder_paths(folder_id, &prefixed_rels, false, "导入目录树")
            .map_err(map_store_err)?;

        let mut used = collect_existing_asset_ids(store, loaded_lib)?;

        let t = now_ms();
        let media_root = lib.join("media");
        let mut upserts: Vec<AssetUpsert> = Vec::new();
        let mut v2_exts: Vec<ProbedV2MediaExt> = Vec::new();
        let mut v3_enrichments: Vec<trove_store::compound_reconcile::V3ProbeEnrichment> = Vec::new();
        let mut imported_ids: Vec<String> = Vec::new();
        let mut skipped: Vec<Value> = Vec::new();
        let mut notes: Vec<String> = Vec::new();
        let mut pending_move_removals: Vec<PathBuf> = Vec::new();

        for (rel, pref) in rels.iter().zip(prefixed_rels.iter()) {
            let Some(files) = buckets.get(rel).filter(|f| !f.is_empty()) else {
                continue;
            };
            let folders_vec: Vec<String> = made_prefixed.get(pref).cloned().into_iter().collect();
            for raw_src in files {
                let src = PathBuf::from(raw_src);
                if !src.is_file() {
                    skipped.push(json!({"path": raw_src, "reason": "文件不存在或不是文件"}));
                    continue;
                }
                let iid = new_id(&used);
                used.insert(iid.clone());
                let ext = src
                    .extension()
                    .and_then(|s| s.to_str())
                    .map(str::to_lowercase)
                    .unwrap_or_default();
                let name = src
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&iid)
                    .to_string();
                let rel_path = managed_media_rel_path(&iid, &name, &ext);
                let dst = media_root.join(&rel_path);
                if let Some(parent) = dst.parent() {
                    if let Err(e) = fs::create_dir_all(parent) {
                        skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                        continue;
                    }
                }
                if let Err(e) = copy_entry_fast(&src, &dst) {
                    skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                    continue;
                }
                let size = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
                let v3_opt = probe_v3_and_collect_enrichment(
                    &iid,
                    &src,
                    &dst,
                    &ext,
                    &mut v3_enrichments,
                );
                let (mut up, v2_ext) = build_managed_asset_upsert_from_v3(
                    &iid,
                    &dst,
                    &rel_path,
                    &name,
                    &ext,
                    size,
                    false,
                    &clean_tags,
                    &folders_vec,
                    t,
                    None,
                    v3_opt.as_ref(),
                );
                let src_ctx = src
                    .parent()
                    .map(trove_store::managed_source_context_for_dir);
                up.asset.extra_json = trove_store::merge_source_context_into_extra_json(
                    up.asset.extra_json.as_deref(),
                    src_ctx.as_deref(),
                    Some(&name),
                );
                upserts.push(up);
                if let Some(ext_row) = v2_ext {
                    v2_exts.push(ext_row);
                }
                imported_ids.push(iid);
                if move_src && !path_is_inside(&src, lib) {
                    pending_move_removals.push(src);
                }
            }
        }

        let (asset_undo, asset_redo, touched_assets) = if !upserts.is_empty() {
            let res = store
                .upsert_assets_batch_without_undo(&upserts)
                .map_err(map_store_err)?;
            apply_post_import_v2_v3(store, "managed", &v2_exts, &v3_enrichments);
            res
        } else {
            (Vec::new(), Vec::new(), Vec::new())
        };

        let mut history_val = Value::Null;
        if !touched_assets.is_empty() || !created_rows.is_empty() {
            let mut undo_ops = asset_undo;
            undo_ops.reverse();
            for fr in created_rows.iter().rev() {
                undo_ops.push(trove_store::UndoOp::DeleteFolder {
                    folder_id: fr.id.clone(),
                });
            }
            let mut redo_ops: Vec<trove_store::UndoOp> = created_rows
                .iter()
                .map(|fr| trove_store::UndoOp::UpsertFolder { folder: fr.clone() })
                .collect();
            redo_ops.extend(asset_redo);
            let touched_folders: Vec<String> = created_rows.iter().map(|f| f.id.clone()).collect();
            let rep = store
                .commit_custom_undo_entry(
                    "import.tree",
                    &format!("导入目录树《{root_name}》({})", imported_ids.len()),
                    &undo_ops,
                    &redo_ops,
                    touched_assets,
                    touched_folders,
                )
                .map_err(map_store_err)?;
            history_val = json!(rep.history);
        }

        for src in pending_move_removals {
            if let Err(e) = fs::remove_file(&src) {
                notes.push(format!(
                    "移除源文件失败（已保留副本）：{} ({e})",
                    src.display()
                ));
            }
        }

        Ok(json!({
            "imported": imported_ids.len(),
            "ids": imported_ids,
            "skipped": skipped,
            "folders": created_summary,
            "dirs": rels.len(),
            "tree": true,
            "folder": folder_id,
            "journal": Value::Null,
            "notes": notes,
            "history": history_val,
        }))
    })
}
