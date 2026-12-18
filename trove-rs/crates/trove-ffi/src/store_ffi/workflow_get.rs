//! SQLite v7 workflow read & cloud sync introspection (`trove_lib_workflow_get_json`).

use serde_json::json;
use std::os::raw::c_char;

use crate::{
    cstr_opt, extended_sync_info_for_lib, ffi_guard_else, into_c_string, json_err_str,
    resolve_ffi_state_dir, TroveLib,
};

/// Read structured v7 workflow metadata sections directly from SQLite (`all`, `triage`, `stacks`,
/// `tag_synonyms`, `tag_parents`, `shadow_tags`, `exclusive_folder_groups`, `folder_blueprints`,
/// `auto_triage_rules`, `moodboards`, `people`, `ocr`), plus zero-slot cloud sync introspection
/// sections (`sync_status`, `sync_dataless_stats`).
#[no_mangle]
pub extern "C" fn trove_lib_workflow_get_json(
    lib: *const TroveLib,
    section_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_workflow_get_json"),
        || {
            let section = cstr_opt(section_utf8).unwrap_or("all");
            let section_low = section.trim().to_ascii_lowercase();
            if section_low == "taxonomy" {
                let data = trove_types::taxonomy_manifest_json();
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }
            if section_low == "conditions_schema" {
                let raw = trove_core::trove_conditions::conditions_schema_bundle_json();
                return into_c_string(format!(r#"{{"status":"success","data":{raw}}}"#));
            }
            if lib.is_null() {
                return json_err_str("null library");
            }
            let handle = unsafe { &*lib };

            if section_low == "layout_v4_sections" {
                // Retired in C-ABI v1: callers read grouped sections directly from
                // `trove_layout_compute_v4_ex` (zero `thread_local!` concurrency hazard).
                return into_c_string(
                    json!({"status": "success", "data": {"sections": []}}).to_string(),
                );
            }

            let l = handle.read_lib();

            if let Some(raw) = section.strip_prefix("workspace_records:") {
                let root = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                let key = trove_mcp::sandbox::resolve_sandbox_library_id(&l, &root);
                return match trove_store::work_records::records(&root, &key, raw, false) {
                    Ok(data) => crate::json_ok_str(data),
                    Err(e) => json_err_str(&e),
                };
            }
            if let Some(raw) = section.strip_prefix("ordered_delta:") {
                return match trove_store::work_records::ordered_delta(raw) {
                    Ok(data) => crate::json_ok_str(data),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("organize_rules:") {
                return match l.plan_rules_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("filing_suggestions:") {
                return match l.filing_suggestions_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("board_colors:") {
                return match l.board_colors_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("duplicate_advice:") {
                return match l.duplicate_advice_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("people_insights:") {
                return match l.people_insights_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("customer_delivery:") {
                return match trove_write::export::customer_delivery_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("export_plan:") {
                return match trove_write::export::export_plan_json(&l, raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("export_conflicts:") {
                return match trove_write::export::export_conflicts_json(&l, raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if let Some(raw) = section.strip_prefix("selection:") {
                return match l.selection_page_json(raw) {
                    Ok(data) => into_c_string(format!(r#"{{"status":"success","data":{data}}}"#)),
                    Err(e) => json_err_str(&e),
                };
            }

            if section_low == "agent_proposals"
                || section_low.starts_with("agent_proposals:")
                || section_low == "agent_leases"
                || section_low == "ocap_status"
            {
                let state_dir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref());
                let lib_id = trove_mcp::sandbox::resolve_sandbox_library_id(&l, &state_dir);
                let sandbox_file = state_dir
                    .join("agent-sandbox")
                    .join(format!("{lib_id}.sqlite"));
                let ks = trove_mcp::ocap::CapKeyStore::load_or_create(&state_dir);
                let write_mode_str = ks
                    .as_ref()
                    .map(|k| k.default_write_mode.as_str())
                    .unwrap_or("propose_only");

                if section_low == "ocap_status" {
                    let revoked_count = ks.as_ref().map(|k| k.revoked_count()).unwrap_or(0);
                    let data = json!({
                        "libraryId": lib_id,
                        "defaultWriteMode": write_mode_str,
                        "writeMode": write_mode_str,
                        "revokedCount": revoked_count,
                        "sandboxExists": sandbox_file.is_file(),
                    });
                    return into_c_string(json!({"status": "success", "data": data}).to_string());
                }

                if section_low == "agent_leases" {
                    let leases = if sandbox_file.is_file() {
                        match trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id)
                            .and_then(|sb| sb.list_active_leases())
                        {
                            Ok(rows) => rows,
                            Err(e) => return json_err_str(&e),
                        }
                    } else {
                        Vec::new()
                    };
                    let data = json!({
                        "libraryId": lib_id,
                        "count": leases.len(),
                        "leases": leases,
                    });
                    return into_c_string(json!({"status": "success", "data": data}).to_string());
                }

                // `agent_proposals` / `agent_proposals:pending|all|approved|rejected|cancelled|<id>`
                let suffix = section
                    .trim()
                    .split_once(':')
                    .map(|(_, rest)| rest.trim())
                    .unwrap_or("");
                let suffix_low = suffix.to_ascii_lowercase();
                if !suffix.is_empty()
                    && !matches!(
                        suffix_low.as_str(),
                        "all" | "pending" | "approved" | "rejected" | "cancelled"
                    )
                {
                    let prop = if sandbox_file.is_file() {
                        match trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id)
                            .and_then(|sb| sb.get_proposal(suffix))
                        {
                            Ok(p) => p,
                            Err(e) => return json_err_str(&e),
                        }
                    } else {
                        None
                    };
                    let data = json!({
                        "libraryId": lib_id,
                        "writeMode": write_mode_str,
                        "proposal": prop,
                    });
                    return into_c_string(json!({"status": "success", "data": data}).to_string());
                }

                let status_filter = match suffix_low.as_str() {
                    "" | "all" => None,
                    "pending" => Some("pending"),
                    "approved" => Some("approved"),
                    "rejected" => Some("rejected"),
                    "cancelled" => Some("cancelled"),
                    _ => None,
                };
                let (proposals, pending_count, leases) = if sandbox_file.is_file() {
                    match trove_mcp::sandbox::AgentSandbox::open(&state_dir, &lib_id) {
                        Ok(sb) => {
                            let props = match sb.list_proposals(status_filter, 200) {
                                Ok(v) => v,
                                Err(e) => return json_err_str(&e),
                            };
                            let pending_cnt = sb.pending_count().unwrap_or(0);
                            let active_leases = sb.list_active_leases().unwrap_or_default();
                            (props, pending_cnt, active_leases)
                        }
                        Err(e) => return json_err_str(&e),
                    }
                } else {
                    (Vec::new(), 0usize, Vec::new())
                };
                let mut data = json!({
                    "libraryId": lib_id,
                    "pendingCount": pending_count,
                    "writeMode": write_mode_str,
                    "proposals": proposals,
                    "leases": leases,
                });
                for (idx, proposal) in proposals.iter().enumerate() {
                    let splittable: Vec<_> = proposal.ops.iter()
                        .filter(|op| proposal.can_split(op)).map(|op| &op.op_id).collect();
                    data["proposals"][idx]["splittableOpIds"] = json!(splittable);
                }
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }

            if section_low == "sync_status" {
                let info = extended_sync_info_for_lib(&l);
                let data = json!({
                    "isCloudPath": info.is_cloud_path,
                    "cloudProvider": info.cloud_provider,
                    "syncSafeMode": info.sync_safe_mode,
                    "storeSuspended": info.store_suspended,
                    "hasSyncConflict": info.has_sync_conflict,
                    "conflictFiles": info.conflict_files,
                    "dataVersion": info.data_version,
                    "lastWriterDevice": info.last_writer_device,
                    "lastWriterHost": info.last_writer_host,
                    "lastWriterTsMs": info.last_writer_ts_ms,
                    "isCatalogDataless": info.is_catalog_dataless,
                });
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }

            if section_low == "storage_mount_status" {
                let (net_profile, network_mount_readonly, store_offline, stored_vol_uuid) =
                    if let Some(ref mtx) = l.store {
                        let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                        let stored_vu = if guard.mode() == trove_store::StoreMode::InPlace {
                            guard
                                .in_place_roots()
                                .ok()
                                .and_then(|roots| roots.into_iter().next())
                                .and_then(|r| r.volume_uuid)
                        } else {
                            None
                        };
                        (
                            guard.net_profile(),
                            guard.is_network_mount_readonly(),
                            guard.is_offline(),
                            stored_vu,
                        )
                    } else {
                        (trove_store::NetProfile::Auto, false, false, None)
                    };

                let is_offline = l.is_offline_readonly || store_offline || !l.path.exists();
                let mount_info = if l.path.exists() {
                    trove_store::volume_mount_info(&l.path)
                } else {
                    None
                };
                let cloud_provider = trove_store::cloud_provider_for_path(&l.path);
                let volume_identity = mount_info
                    .as_ref()
                    .and_then(trove_store::network_volume_identity)
                    .or(stored_vol_uuid)
                    .or_else(|| {
                        if l.path.exists() {
                            trove_store::volume_uuid_for_path(&l.path)
                        } else {
                            None
                        }
                    });
                let stored_is_netvol = volume_identity
                    .as_deref()
                    .is_some_and(|v| v.starts_with("netvol:"));
                let os_is_network = mount_info.as_ref().is_some_and(|m| m.is_network);

                let is_network_mount = match l.mode {
                    trove_core::LibraryMode::ManagedV1 => {
                        os_is_network
                            || net_profile == trove_store::NetProfile::On
                            || network_mount_readonly
                    }
                    trove_core::LibraryMode::InPlace | trove_core::LibraryMode::EagleLegacy => {
                        match net_profile {
                            trove_store::NetProfile::On => true,
                            trove_store::NetProfile::Off => false,
                            trove_store::NetProfile::Auto => os_is_network || stored_is_netvol,
                        }
                    }
                };

                let mount_kind = if is_offline {
                    "offline"
                } else if is_network_mount {
                    "network"
                } else if cloud_provider.is_some() {
                    "cloud_sync"
                } else {
                    "local"
                };

                let fs_type = mount_info
                    .as_ref()
                    .map(|m| m.fs_type.clone())
                    .filter(|s| !s.is_empty());
                let mount_point = mount_info
                    .as_ref()
                    .map(|m| m.mount_point.to_string_lossy().into_owned())
                    .filter(|s| !s.is_empty());
                // Sanitized server/share display string (NEVER exposes credentials).
                let server_display = mount_info
                    .as_ref()
                    .filter(|m| m.is_network && !m.mount_from_sanitized.is_empty())
                    .map(|m| trove_store::sanitize_mount_from(&m.mount_from_sanitized))
                    .filter(|s| !s.is_empty());

                let polling_fallback =
                    l.mode == trove_core::LibraryMode::InPlace && is_network_mount;
                let poll_interval_secs: u64 = if polling_fallback { 45 } else { 0 };

                let data = json!({
                    "mountKind": mount_kind,
                    "isNetworkMount": is_network_mount,
                    "fsType": fs_type,
                    "volumeIdentity": volume_identity,
                    "mountPoint": mount_point,
                    "serverDisplay": server_display,
                    "networkMountReadonly": network_mount_readonly,
                    "netProfile": net_profile.as_str(),
                    "pollingFallback": polling_fallback,
                    "pollIntervalSecs": poll_interval_secs,
                });
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }

            if section_low == "sync_dataless_stats" {
                const MAX_EVICTED_IDS: usize = 5000;
                if let Some(ref mtx) = l.store {
                    let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.is_apple_photos_source() {
                        match guard.apple_photos_cloud_stats(MAX_EVICTED_IDS) {
                            Ok(st) => {
                                let data = json!({
                                    "evictedCount": st.evicted_count,
                                    "evictedBytes": st.evicted_bytes,
                                    "localCount": st.local_count,
                                    "localBytes": st.local_bytes,
                                    "evictedItemIds": st.evicted_item_ids,
                                    "adjustedItemIds": st.adjusted_item_ids,
                                    "truncated": st.truncated,
                                });
                                return into_c_string(
                                    json!({"status": "success", "data": data}).to_string(),
                                );
                            }
                            Err(e) => return json_err_str(&e.to_string()),
                        }
                    }
                }
                let mut evicted_count: usize = 0;
                let mut evicted_bytes: u64 = 0;
                let mut local_count: usize = 0;
                let mut local_bytes: u64 = 0;
                let mut evicted_item_ids: Vec<String> = Vec::new();
                let mut truncated = false;

                for rec in &l.records {
                    if rec.is_deleted {
                        continue;
                    }
                    let Some(ref orig) = rec.original else {
                        continue;
                    };
                    if trove_store::is_cloud_evicted_path(orig) {
                        evicted_count += 1;
                        let sz = rec
                            .size
                            .map(|s| s.max(0) as u64)
                            .filter(|&b| b > 0)
                            .unwrap_or_else(|| {
                                std::fs::symlink_metadata(orig).map(|m| m.len()).unwrap_or(0)
                            });
                        evicted_bytes = evicted_bytes.saturating_add(sz);
                        if evicted_item_ids.len() < MAX_EVICTED_IDS {
                            evicted_item_ids.push(rec.id.clone());
                        } else {
                            truncated = true;
                        }
                    } else {
                        local_count += 1;
                        let sz = rec.size.map(|s| s.max(0) as u64).unwrap_or(0);
                        local_bytes = local_bytes.saturating_add(sz);
                    }
                }
                let data = json!({
                    "evictedCount": evicted_count,
                    "evictedBytes": evicted_bytes,
                    "localCount": local_count,
                    "localBytes": local_bytes,
                    "evictedItemIds": evicted_item_ids,
                    "truncated": truncated,
                });
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }

            let Some(ref mtx) = l.store else {
                if matches!(section_low.as_str(), "font_families" | "fontfamilies") {
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "fontFamilies": [],
                                "totalFamilies": 0,
                                "totalFontAssets": 0,
                                "activatedAssetIds": [],
                                "activatedCount": 0,
                            }
                        })
                        .to_string(),
                    );
                }
                if matches!(section_low.as_str(), "font_activated" | "fontactivated") {
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "fontActivated": {},
                                "activatedAssetIds": [],
                            }
                        })
                        .to_string(),
                    );
                }
                return json_err_str("workflow_get 仅支持原生 .trovelib / 原位库");
            };
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(rev_res) = guard.revisions_workflow_get_json(section) {
                return match rev_res {
                    Ok(data) => {
                        into_c_string(json!({"status": "success", "data": data}).to_string())
                    }
                    Err(e) => json_err_str(&e.to_string()),
                };
            }
            if let Some(graph_res) = guard.graph_workflow_get_json(section) {
                return match graph_res {
                    Ok(data) => {
                        into_c_string(json!({"status": "success", "data": data}).to_string())
                    }
                    Err(e) => json_err_str(&e.to_string()),
                };
            }
            match guard.workflow_get_json(section) {
                Ok(data) => into_c_string(json!({"status": "success", "data": data}).to_string()),
                Err(e) => json_err_str(&e.to_string()),
            }
        },
    )
}
