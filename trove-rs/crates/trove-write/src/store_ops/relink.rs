use serde_json::{json, Value};
use std::fs;
use std::path::Path;
use trove_core::platform::path_is_inside;
use trove_core::Library;
use trove_store::{managed_media_rel_path, StoreMode};
use crate::atomic::{WResult, WriteError};
use crate::files::copy_entry_fast;
use super::{map_store_err, with_locked_writable_store};

pub fn missing_relink_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    new_path: &str,
    force: bool,
) -> WResult<Value> {
    let id = iid.trim();
    let p = new_path.trim();
    if id.is_empty() {
        return Err(WriteError::BadRequest("missing.relink：条目 id 不能为空".into()));
    }
    if p.is_empty() {
        return Err(WriteError::BadRequest("missing.relink：新文件路径不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        if store.mode() == StoreMode::Managed {
            let cand = Path::new(p);
            if cand.is_absolute() {
                let media_root = fs::canonicalize(store.root_dir().join("media"))
                    .unwrap_or_else(|_| store.root_dir().join("media"));
                let cand_canon = fs::canonicalize(cand).map_err(|_| {
                    WriteError::BadRequest(format!("重定位目标文件不存在：{p}"))
                })?;
                if !path_is_inside(&cand_canon, &media_root) {
                    if !cand_canon.is_file() {
                        return Err(WriteError::BadRequest(format!(
                            "重定位目标不是普通文件：{}",
                            cand_canon.display()
                        )));
                    }
                    let rows = store
                        .load_assets_by_ids(&[id.to_string()])
                        .map_err(map_store_err)?;
                    let Some(row) = rows.into_iter().next() else {
                        return Err(WriteError::BadRequest(format!("条目不存在：{id}")));
                    };
                    let target_ext = cand_canon
                        .extension()
                        .and_then(|s| s.to_str())
                        .map(trove_types::norm_ext)
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| row.ext.clone());
                    let base_name = if row.name.trim().is_empty() {
                        cand_canon
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .filter(|s| !s.is_empty())
                            .unwrap_or(id)
                            .to_string()
                    } else {
                        row.name.clone()
                    };
                    let mut chosen_rel = managed_media_rel_path(id, &base_name, &target_ext);
                    let mut dst_abs = media_root.join(&chosen_rel);
                    if dst_abs.exists() {
                        for n in 1usize..=999 {
                            let alt_rel = managed_media_rel_path(
                                id,
                                &format!("{base_name}_relink_{n}"),
                                &target_ext,
                            );
                            let alt_abs = media_root.join(&alt_rel);
                            if !alt_abs.exists() {
                                chosen_rel = alt_rel;
                                dst_abs = alt_abs;
                                break;
                            }
                        }
                    }
                    if !path_is_inside(&dst_abs, &media_root) {
                        return Err(WriteError::BadRequest(
                            "missing.relink：目标路径越出托管库 media 目录".into(),
                        ));
                    }
                    if let Some(parent) = dst_abs.parent() {
                        fs::create_dir_all(parent).map_err(|e| WriteError::Io(e.to_string()))?;
                    }
                    copy_entry_fast(&cand_canon, &dst_abs)?;
                    let relink_cas = trove_store::compute_cas_hashes_streaming(&dst_abs)
                        .ok()
                        .flatten();
                    match store.relink_missing_asset(
                        id,
                        &chosen_rel,
                        &format!("重定位缺失文件 {id}"),
                    ) {
                        Ok(rep) => {
                            if let Some((ref pref, ref sha)) = relink_cas {
                                let _ = store.update_asset_cas_hashes(
                                    id,
                                    Some(pref.as_slice()),
                                    Some(sha.as_slice()),
                                );
                            }
                            return Ok(json!({
                                "id": id,
                                "path": dst_abs.to_string_lossy().into_owned(),
                                "sourcePath": p,
                                "relPath": chosen_rel,
                                "copied": true,
                                "updated": rep.touched_asset_ids.len(),
                                "ids": rep.touched_asset_ids,
                                "touchedAssetIds": rep.touched_asset_ids,
                                "journal": Value::Null,
                                "history": rep.history,
                            }));
                        }
                        Err(e) => {
                            let _ = fs::remove_file(&dst_abs);
                            return Err(map_store_err(e));
                        }
                    }
                }
            }
        }
        let rep = store
            .relink_missing_asset(id, p, &format!("重定位缺失文件 {id}"))
            .map_err(map_store_err)?;
        if let Ok(rows) = store.load_assets_by_ids(&[id.to_string()]) {
            if let Some(row) = rows.first() {
                if let Ok(abs) = store.resolve_asset_abs_path(&row.root_id, &row.rel_path) {
                    if let Ok(Some((pref, sha))) = trove_store::compute_cas_hashes_streaming(&abs) {
                        let _ = store.update_asset_cas_hashes(
                            id,
                            Some(pref.as_slice()),
                            Some(sha.as_slice()),
                        );
                    }
                }
            }
        }
        Ok(json!({
            "id": id,
            "path": p,
            "copied": false,
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "touchedAssetIds": rep.touched_asset_ids,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}
