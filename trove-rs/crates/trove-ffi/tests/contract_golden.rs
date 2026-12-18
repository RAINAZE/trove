//! Layer 2 Rust FFI Contract Golden Tests.
//!
//! Reads `trove-rs/crates/trove-ffi/contract/ffi_dto_contracts_v1.json` and exercises
//! the real C-ABI exports (`trove_abi_info`, `trove_lib_create_managed_json`,
//! `trove_lib_open`, `trove_action_run_json`, `trove_lib_workflow_mutate_json`,
//! `trove_lib_workflow_get_json`, `trove_items_card_meta_slab`, `trove_vec_*`) against
//! an isolated temporary `.trovelib`, asserting live JSON envelopes, required wire
//! fields/types, and forbidden ghost/mis-nested fields.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use trove_ffi::*;

static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

fn temp_dir(tag: &str) -> PathBuf {
    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "trove_contract_golden_{tag}_{}_{seq}_{nanos}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

struct ContractManifest {
    dtos: HashMap<String, Value>,
}

impl ContractManifest {
    fn load() -> Self {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("contract")
            .join("ffi_dto_contracts_v1.json");
        let raw = fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()));
        let doc: Value = serde_json::from_str(&raw)
            .unwrap_or_else(|e| panic!("invalid JSON in {}: {e}", path.display()));
        assert_eq!(
            doc.get("schemaVersion").and_then(Value::as_u64),
            Some(1),
            "expected schemaVersion == 1"
        );
        let arr = doc
            .get("dtos")
            .and_then(Value::as_array)
            .expect("manifest must contain `dtos` array");
        assert!(
            arr.len() >= 15,
            "expected at least 15 high-value DTO contracts, found {}",
            arr.len()
        );
        let mut dtos = HashMap::new();
        for item in arr {
            let name = item
                .get("name")
                .and_then(Value::as_str)
                .expect("DTO entry missing string `name`")
                .to_string();
            let prev = dtos.insert(name.clone(), item.clone());
            assert!(prev.is_none(), "duplicate DTO contract name `{name}`");
        }
        Self { dtos }
    }

    fn assert_matches(&self, dto_name: &str, value: &Value, exercised: &mut HashSet<String>) {
        let spec = self
            .dtos
            .get(dto_name)
            .unwrap_or_else(|| panic!("DTO `{dto_name}` not found in ffi_dto_contracts_v1.json"));
        let obj = value
            .as_object()
            .unwrap_or_else(|| panic!("DTO `{dto_name}` payload is not a JSON object: {value}"));

        let fields = spec
            .get("fields")
            .and_then(Value::as_object)
            .unwrap_or_else(|| panic!("DTO `{dto_name}` missing `fields` map"));

        for (fname, fmeta) in fields {
            let ftype = fmeta
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or_else(|| panic!("DTO `{dto_name}`.{fname} missing `type`"));
            let required = fmeta
                .get("required")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            match obj.get(fname) {
                None => {
                    assert!(
                        !required,
                        "DTO `{dto_name}` missing required wire field `{fname}` in payload: {value}"
                    );
                }
                Some(v) => {
                    assert!(
                        value_matches_wire_type(v, ftype),
                        "DTO `{dto_name}`.{fname} expected wire type `{ftype}`, got `{v}` in payload: {value}"
                    );
                }
            }
        }

        if let Some(forbidden) = spec.get("forbiddenFields").and_then(Value::as_array) {
            for bad in forbidden {
                if let Some(bad_key) = bad.as_str() {
                    assert!(
                        !obj.contains_key(bad_key),
                        "DTO `{dto_name}` emitted forbidden field `{bad_key}` in payload: {value}"
                    );
                }
            }
        }

        exercised.insert(dto_name.to_string());
    }
}

fn value_matches_wire_type(v: &Value, ftype: &str) -> bool {
    match ftype {
        "string" => v.is_string(),
        "int" => v.is_i64() || v.is_u64(),
        "number" => v.is_number(),
        "bool" => v.is_boolean(),
        "array" => v.is_array(),
        "object" => v.is_object(),
        "nullable_string" => v.is_null() || v.is_string(),
        "nullable_int" => v.is_null() || v.is_i64() || v.is_u64(),
        "nullable_object" => v.is_null() || v.is_object(),
        other => panic!("unsupported contract wire type `{other}`"),
    }
}

fn take_c_string(ptr: *mut c_char) -> String {
    assert!(!ptr.is_null(), "FFI call returned NULL string pointer");
    let s = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .expect("FFI string must be valid UTF-8")
        .to_string();
    trove_string_free(ptr);
    s
}

fn parse_status_data(raw: String, ctx: &str) -> Value {
    let v: Value =
        serde_json::from_str(&raw).unwrap_or_else(|e| panic!("{ctx}: invalid JSON ({e}): {raw}"));
    assert_eq!(
        v.get("status").and_then(Value::as_str),
        Some("success"),
        "{ctx}: expected status==success, got {raw}"
    );
    v.get("data")
        .cloned()
        .unwrap_or_else(|| panic!("{ctx}: missing `data` field in envelope: {raw}"))
}

fn ffi_workflow_get(lib: *const TroveLib, section: &str) -> Value {
    let cs = CString::new(section).unwrap();
    let raw = take_c_string(trove_lib_workflow_get_json(lib, cs.as_ptr()));
    parse_status_data(raw, &format!("workflow_get({section})"))
}

fn ffi_workflow_get_raw(lib: *const TroveLib, section: &str) -> Value {
    let cs = CString::new(section).unwrap();
    let raw = take_c_string(trove_lib_workflow_get_json(lib, cs.as_ptr()));
    serde_json::from_str(&raw).expect("valid JSON error/success response")
}

fn ffi_workflow_mutate(lib: *mut TroveLib, op: &str, payload: Value) -> Value {
    let co = CString::new(op).unwrap();
    let cp = CString::new(payload.to_string()).unwrap();
    let raw = take_c_string(trove_lib_workflow_mutate_json(lib, co.as_ptr(), cp.as_ptr()));
    parse_status_data(raw, &format!("workflow_mutate({op})"))
}

fn ffi_workflow_mutate_raw(lib: *mut TroveLib, op: &str, payload: Value) -> Value {
    let co = CString::new(op).unwrap();
    let cp = CString::new(payload.to_string()).unwrap();
    let raw = take_c_string(trove_lib_workflow_mutate_json(lib, co.as_ptr(), cp.as_ptr()));
    serde_json::from_str(&raw).expect("valid JSON error/success response")
}

fn ffi_action_run(lib: *mut TroveLib, action: &str, params: Value) -> Value {
    let ca = CString::new(action).unwrap();
    let cp = CString::new(params.to_string()).unwrap();
    let raw = take_c_string(trove_action_run_json(
        lib,
        ca.as_ptr(),
        cp.as_ptr(),
        false,
        std::ptr::null(),
    ));
    parse_status_data(raw, &format!("action_run({action})"))
}

fn create_and_open_managed_lib(root: &Path, name: &str) -> (*mut TroveLib, PathBuf, PathBuf) {
    let lib_dir = root.join(format!("{name}.trovelib"));
    let state_dir = root.join("state");
    let cache_dir = state_dir.join("libindex");
    fs::create_dir_all(&cache_dir).unwrap();

    let cp = CString::new(lib_dir.to_string_lossy().as_bytes()).unwrap();
    let cn = CString::new(name).unwrap();
    let create_raw = take_c_string(trove_lib_create_managed_json(cp.as_ptr(), cn.as_ptr()));
    let create_data = parse_status_data(create_raw, "trove_lib_create_managed_json");
    assert!(
        create_data
            .get("libraryId")
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_empty()),
        "expected non-empty libraryId in create_managed response: {create_data}"
    );

    let cc = CString::new(cache_dir.to_string_lossy().as_bytes()).unwrap();
    let lib = trove_lib_open(cp.as_ptr(), cc.as_ptr());
    assert!(!lib.is_null(), "trove_lib_open returned NULL for {}", lib_dir.display());
    (lib, lib_dir, state_dir)
}

/// Minimal valid 1x1 PNG bytes for deterministic import without external fixtures.
fn tiny_png_bytes() -> &'static [u8] {
    &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
        0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
        0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
        0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
        0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ]
}

fn import_sample_asset(lib: *mut TroveLib, root: &Path, filename: &str, salt: &[u8]) -> String {
    let before: HashSet<String> = (0..trove_lib_item_count(lib) as u32)
        .map(|i| take_c_string(trove_item_id(lib, i)))
        .collect();
    let src = root.join(filename);
    let mut bytes = tiny_png_bytes().to_vec();
    bytes.extend_from_slice(salt);
    fs::write(&src, &bytes).unwrap();
    let _ = ffi_action_run(
        lib,
        "import.files",
        json!({ "paths": [src.to_string_lossy()] }),
    );
    assert!(trove_lib_reload(lib), "trove_lib_reload after import failed");
    for i in 0..trove_lib_item_count(lib) as u32 {
        let id = take_c_string(trove_item_id(lib, i));
        if !before.contains(&id) {
            return id;
        }
    }
    panic!("import.files did not add a new item for {filename}");
}

#[test]
fn golden_abi_info_and_contract_manifest_validity() {
    let manifest = ContractManifest::load();
    assert!(manifest.dtos.contains_key("AgentLeaseRecord"));
    assert!(manifest.dtos.contains_key("AssetPreservationDetail"));
    assert!(manifest.dtos.contains_key("WorkflowKvSection"));
    assert!(manifest.dtos.contains_key("CardMetaSlabBase"));
    assert!(manifest.dtos.contains_key("CardMetaSlabExtended"));

    let mut info = TroveAbiInfo {
        struct_size: 0,
        abi_major: 0,
        abi_minor: 0,
        schema_version: 0,
        feature_flags: 0,
        rect_v4_size: 0,
        params_v3_size: 0,
        summary_v4_size: 0,
        _reserved: 0,
    };
    assert!(trove_abi_info(&mut info), "trove_abi_info must succeed");
    assert_eq!(info.struct_size as usize, std::mem::size_of::<TroveAbiInfo>());
    assert_eq!(info.abi_major, 1);
    assert!(info.schema_version >= 4, "expected schema_version >= 4");
    assert_ne!(info.feature_flags, 0);
    assert_eq!(info.rect_v4_size as usize, std::mem::size_of::<TroveCardRectV4>());
    assert_eq!(
        info.params_v3_size as usize,
        std::mem::size_of::<TroveLayoutParamsV3>()
    );
    assert_eq!(
        info.summary_v4_size as usize,
        std::mem::size_of::<TroveLayoutSummaryV4>()
    );
}

#[test]
fn golden_all_wire_dto_contracts_roundtrip() {
    let manifest = ContractManifest::load();
    let mut exercised: HashSet<String> = HashSet::new();

    let root = temp_dir("all_dtos");
    let (lib, _lib_dir, local_state_dir) = create_and_open_managed_lib(&root, "golden");

    // 1. Dead/legacy ops & sections must fail closed with `status == "error"` (never silent drift).
    let dead_mut = ffi_workflow_mutate_raw(lib, "moodboard.canvas_state.set", json!({}));
    assert_eq!(dead_mut.get("status").and_then(Value::as_str), Some("error"));
    let dead_get = ffi_workflow_get_raw(lib, "workflow_kv");
    assert_eq!(dead_get.get("status").and_then(Value::as_str), Some("error"));

    // 2. SyncStatus (`workflow_get("sync_status")`)
    let sync_status = ffi_workflow_get(lib, "sync_status");
    manifest.assert_matches("SyncStatus", &sync_status, &mut exercised);

    // 3. Import two sample assets via real C-ABI `trove_action_run_json("import.files")`
    let asset_id = import_sample_asset(lib, &root, "hero_ref.png", b"hero-1");
    let asset_id_2 = import_sample_asset(lib, &root, "secondary_ref.png", b"secondary-2");
    assert_ne!(asset_id, asset_id_2);

    // 4. WorkflowKvSection + AtlasCanvasState round-trip (`workflow_kv.set` <-> `kv:atlas_canvas_state`)
    let board_id = "board_golden_1";
    let canvas_doc = json!({
        "camera": { "x": 120.5, "y": -44.0, "zoom": 1.25 },
        "landmarks": [{
            "slot": 1,
            "id": "lm_01",
            "name": "Hero Cluster",
            "frameId": Value::Null,
            "camX": 120.5,
            "camY": -44.0,
            "zoom": 1.25,
            "updatedAtMs": 1_730_000_000_000i64
        }],
        "anchorNodeIds": ["node_a"]
    });
    let _ = ffi_workflow_mutate(
        lib,
        "workflow_kv.set",
        json!({
            "section": "atlas_canvas_state",
            "key": board_id,
            "value": canvas_doc
        }),
    );
    let kv_section = ffi_workflow_get(lib, "kv:atlas_canvas_state");
    manifest.assert_matches("WorkflowKvSection", &kv_section, &mut exercised);
    let entries_obj = kv_section
        .get("entries")
        .and_then(Value::as_object)
        .expect("kv:atlas_canvas_state entries must be a JSON object map");
    let saved_canvas = entries_obj
        .get(board_id)
        .expect("saved atlas_canvas_state entry missing");
    manifest.assert_matches("AtlasCanvasState", saved_canvas, &mut exercised);

    // 5. Moodboard + MoodboardEdgeRecord (`moodboard.upsert`, `moodboard_edge.upsert`, `moodboard_edges:<bid>`)
    let _ = ffi_workflow_mutate(
        lib,
        "moodboard.upsert",
        json!({
            "id": board_id,
            "name": "Golden Atlas Board",
            "nodes": [
                { "id": "node_a", "kind": "asset", "assetId": asset_id, "x": 0.0, "y": 0.0, "w": 320.0, "h": 240.0 },
                { "id": "node_b", "kind": "asset", "assetId": asset_id_2, "x": 400.0, "y": 0.0, "w": 320.0, "h": 240.0 }
            ]
        }),
    );
    let edge_mut = ffi_workflow_mutate(
        lib,
        "moodboard_edge.upsert",
        json!({
            "id": "edge_golden_1",
            "boardId": board_id,
            "fromNodeId": "node_a",
            "toNodeId": "node_b",
            "relationKind": "inspired_by",
            "edgeLabel": "color study",
            "colorHex": "#38BDF8",
            "syncAssetLink": true
        }),
    );
    let edge_obj = edge_mut.get("edge").expect("moodboard_edge.upsert must return `edge`");
    manifest.assert_matches("MoodboardEdgeRecord", edge_obj, &mut exercised);
    let edges_get = ffi_workflow_get(lib, &format!("moodboard_edges:{board_id}"));
    let edges_arr = edges_get
        .get("edges")
        .and_then(Value::as_array)
        .expect("moodboard_edges must return `edges` array");
    assert_eq!(edges_arr.len(), 1);
    manifest.assert_matches("MoodboardEdgeRecord", &edges_arr[0], &mut exercised);

    // 6. AssetRefRecord (`asset_ref.upsert`, `asset_refs:<assetId>`)
    let ref_mut = ffi_workflow_mutate(
        lib,
        "asset_ref.upsert",
        json!({
            "id": "ref_golden_1",
            "assetId": asset_id,
            "refKind": "url",
            "targetUri": "https://example.com/design-system",
            "title": "Design Spec",
            "note": "Primary reference"
        }),
    );
    let ref_obj = ref_mut.get("ref").expect("asset_ref.upsert must return `ref`");
    manifest.assert_matches("AssetRefRecord", ref_obj, &mut exercised);
    let refs_get = ffi_workflow_get(lib, &format!("asset_refs:{asset_id}"));
    let refs_arr = refs_get
        .get("refs")
        .and_then(Value::as_array)
        .expect("asset_refs must return `refs` array");
    assert_eq!(refs_arr.len(), 1);
    manifest.assert_matches("AssetRefRecord", &refs_arr[0], &mut exercised);

    // 7. VisualTrailRecord & TrailStepRecord (`trail.create`, `trail_step.add`, `trails`, `trail:<id>`)
    let trail_mut = ffi_workflow_mutate(
        lib,
        "trail.create",
        json!({ "id": "trail_golden_1", "name": "Color Exploration", "description": "Golden test trail" }),
    );
    let trail_id = trail_mut
        .get("trail")
        .and_then(|t| t.get("id"))
        .and_then(Value::as_str)
        .expect("trail.create must return trail.id")
        .to_string();
    let step_mut = ffi_workflow_mutate(
        lib,
        "trail_step.add",
        json!({
            "id": "step_golden_1",
            "trailId": trail_id,
            "assetId": asset_id,
            "anchorUri": "trove://asset/hero",
            "note": "Root frame",
            "sortOrder": 1
        }),
    );
    let step_obj = step_mut.get("step").expect("trail_step.add must return `step`");
    manifest.assert_matches("TrailStepRecord", step_obj, &mut exercised);
    let trails_get = ffi_workflow_get(lib, "trails");
    let trails_arr = trails_get
        .get("trails")
        .and_then(Value::as_array)
        .expect("trails must return `trails` array");
    assert_eq!(trails_arr.len(), 1);
    manifest.assert_matches("VisualTrailRecord", &trails_arr[0], &mut exercised);
    let trail_steps_get = ffi_workflow_get(lib, &format!("trail_steps:{trail_id}"));
    let steps_arr = trail_steps_get
        .get("steps")
        .and_then(Value::as_array)
        .expect("trail_steps must return `steps` array");
    assert_eq!(steps_arr.len(), 1);
    manifest.assert_matches("TrailStepRecord", &steps_arr[0], &mut exercised);

    // 8. AssetAppearancesDetail & AssetMoodboardAppearance (`asset_appearances:<assetId>`)
    let appearances = ffi_workflow_get(lib, &format!("asset_appearances:{asset_id}"));
    manifest.assert_matches("AssetAppearancesDetail", &appearances, &mut exercised);
    let mb_appearances = appearances
        .get("moodboards")
        .and_then(Value::as_array)
        .expect("appearances.moodboards must be an array");
    assert!(
        !mb_appearances.is_empty(),
        "expected asset to appear on Golden Atlas Board"
    );
    manifest.assert_matches("AssetMoodboardAppearance", &mb_appearances[0], &mut exercised);

    // 9. AssetPreservationDetail, AssetPreservationRecord, FormatObsolescenceDetail, FormatAgingReport
    let _ = ffi_workflow_mutate(
        lib,
        "preservation.record_scrub",
        json!({
            "entries": [{
                "assetId": asset_id,
                "memberId": "",
                "lastScrubStatus": "ok",
                "preservationTier": 2,
                "parityRedundancy": 10,
                "c2paTrustStatus": "none"
            }]
        }),
    );
    let pres_detail = ffi_workflow_get(lib, &format!("preservation:{asset_id}"));
    manifest.assert_matches("AssetPreservationDetail", &pres_detail, &mut exercised);
    let pres_entries = pres_detail
        .get("entries")
        .and_then(Value::as_array)
        .expect("preservation detail must have entries array");
    assert!(!pres_entries.is_empty(), "expected preservation entry after scrub");
    manifest.assert_matches("AssetPreservationRecord", &pres_entries[0], &mut exercised);
    let obs = pres_detail
        .get("formatObsolescence")
        .expect("preservation detail must have formatObsolescence");
    manifest.assert_matches("FormatObsolescenceDetail", obs, &mut exercised);

    let pres_summary = ffi_workflow_get(lib, "preservation_summary");
    manifest.assert_matches("FormatAgingReport", &pres_summary, &mut exercised);

    // 10. RevisionRecord (`revision.create`, `revisions:<assetId>`)
    let _ = ffi_workflow_mutate(
        lib,
        "revision.create",
        json!({ "assetId": asset_id, "label": "v1 golden", "source": "manual" }),
    );
    let revs_get = ffi_workflow_get(lib, &format!("revisions:{asset_id}"));
    let revs_arr = revs_get
        .get("revisions")
        .and_then(Value::as_array)
        .expect("revisions:<id> must return `revisions` array");
    assert_eq!(revs_arr.len(), 1);
    manifest.assert_matches("RevisionRecord", &revs_arr[0], &mut exercised);

    // 11. BagItExportReport (`export.bagit` dryRun)
    let bagit_out = root.join("bagit_dry_run");
    let bagit_rep = ffi_workflow_mutate(
        lib,
        "export.bagit",
        json!({
            "outDir": bagit_out.to_string_lossy(),
            "fileMode": "copy",
            "dryRun": true
        }),
    );
    manifest.assert_matches("BagItExportReport", &bagit_rep, &mut exercised);

    // 12. AgentLeaseRecord & AgentProposalRecord (`agent_leases`, `agent_proposals`)
    let ocap_status = ffi_workflow_get(lib, "ocap_status");
    let lib_id = ocap_status
        .get("libraryId")
        .and_then(Value::as_str)
        .expect("ocap_status must return libraryId")
        .to_string();
    let effective_state_dir = std::env::var("TROVE_STATE_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| local_state_dir.clone());
    let sb = trove_mcp::sandbox::AgentSandbox::open(&effective_state_dir, &lib_id)
        .expect("open agent sandbox");
    let _ = sb
        .acquire_lease(
            &format!("asset:{asset_id}"),
            "holder-golden-1",
            "Golden Agent",
            "contract test lease",
            Some(60_000),
        )
        .expect("acquire lease");
    let _ = sb
        .create_proposal(
            "Golden Agent",
            "sess-golden-1",
            "jti-golden-1",
            "Tag hero asset",
            "Golden contract roundtrip",
            trove_lib_rev(lib),
            vec![trove_mcp::sandbox::ProposalOp {
                op_id: "op_1".into(),
                kind: "item_update".into(),
                summary: "Add golden tag".into(),
                asset_ids: vec![asset_id.clone()],
                params: json!({ "tagsAdd": ["golden"] }),
                diff_items: vec![],
            }],
        )
        .expect("create proposal");

    let leases_data = ffi_workflow_get(lib, "agent_leases");
    let leases_arr = leases_data
        .get("leases")
        .and_then(Value::as_array)
        .expect("agent_leases must return `leases` array");
    assert!(!leases_arr.is_empty(), "expected >=1 active lease");
    manifest.assert_matches("AgentLeaseRecord", &leases_arr[0], &mut exercised);

    let props_data = ffi_workflow_get(lib, "agent_proposals");
    let props_arr = props_data
        .get("proposals")
        .and_then(Value::as_array)
        .expect("agent_proposals must return `proposals` array");
    assert!(!props_arr.is_empty(), "expected >=1 proposal");
    manifest.assert_matches("AgentProposalRecord", &props_arr[0], &mut exercised);
    // Clean up sandbox DB if TROVE_STATE_DIR was externally inherited
    let _ = fs::remove_file(trove_mcp::sandbox::sandbox_db_path(
        &effective_state_dir,
        &lib_id,
    ));

    // 13. CardMetaSlabBase & CardMetaSlabExtended (`trove_items_card_meta_slab` bits 0..=10)
    let _ = ffi_workflow_mutate(
        lib,
        "asset_quality.batch_upsert",
        json!({
            "items": [{
                "assetId": asset_id,
                "aestheticScore": 0.88,
                "sharpScore": 0.91,
                "blurScore": 0.05
            }]
        }),
    );
    let _ = ffi_workflow_mutate(
        lib,
        "asset_ai_enrichment.batch_upsert",
        json!({
            "items": [{
                "assetId": asset_id,
                "style": "minimalist",
                "lighting": "soft",
                "mood": "calm",
                "caption": "Golden test swatch"
            }]
        }),
    );
    let _ = ffi_workflow_mutate(
        lib,
        "domain_meta.upsert",
        json!({
            "assetId": asset_id,
            "codeLang": "swift",
            "pageCount": 4
        }),
    );
    assert!(trove_lib_reload(lib), "reload before card_meta_slab");
    let count = trove_lib_item_count(lib);
    let target_idx = (0..count as u32)
        .find(|&idx| take_c_string(trove_item_id(lib, idx)) == asset_id)
        .expect("asset_id must exist in loaded library");
    let indices = [target_idx];
    let blob_ptr = trove_items_card_meta_slab(lib, indices.as_ptr(), indices.len(), 0x7FF);
    assert!(!blob_ptr.is_null(), "card_meta_slab must return non-null blob");
    let slab_json: Value = unsafe {
        let blob = &*blob_ptr;
        assert_eq!(blob.count, 1);
        let offs = std::slice::from_raw_parts(blob.offsets, blob.count + 1);
        let bytes = std::slice::from_raw_parts(blob.data, blob.data_len);
        let slice = &bytes[offs[0] as usize..offs[1] as usize];
        serde_json::from_slice(slice).expect("valid card_meta_slab JSON")
    };
    trove_id_blob_free(blob_ptr);
    assert!(
        slab_json.get("qual").is_some()
            && slab_json.get("ai").is_some()
            && slab_json.get("rev").is_some(),
        "expected sparse RAM bits 7..=9 (`qual`, `ai`, `rev`) in slab: {slab_json}"
    );
    manifest.assert_matches("CardMetaSlabBase", &slab_json, &mut exercised);
    manifest.assert_matches("CardMetaSlabExtended", &slab_json, &mut exercised);

    // 13b. StorageMountStatus (`workflow_get("storage_mount_status")`),
    //      InPlaceNetworkScanResult (`workflow_mutate("inplace.scan_network_changes")`),
    //      and `storage.set_net_profile`.
    let mount_status = ffi_workflow_get(lib, "storage_mount_status");
    manifest.assert_matches("StorageMountStatus", &mount_status, &mut exercised);
    assert_eq!(
        mount_status.get("netProfile").and_then(Value::as_str),
        Some("auto"),
        "default netProfile must be `auto`"
    );
    assert_eq!(
        mount_status.get("networkMountReadonly").and_then(Value::as_bool),
        Some(false)
    );
    if let Some(sd) = mount_status.get("serverDisplay").and_then(Value::as_str) {
        assert!(!sd.contains('@'), "serverDisplay must never leak credentials: {sd}");
    }

    let scan_net = ffi_workflow_mutate(lib, "inplace.scan_network_changes", json!({}));
    manifest.assert_matches("InPlaceNetworkScanResult", &scan_net, &mut exercised);

    // Verify `storage.set_net_profile` transitions a Managed `.trovelib` to `networkMountReadonly`
    // when forced to `on` (tested on a dedicated throwaway library so the main fixture stays RW).
    {
        let np_lib_dir = root.join("NetProfileTest.trovelib");
        let c_np = CString::new(np_lib_dir.to_string_lossy().as_bytes()).unwrap();
        let c_nm = CString::new("NetProfileTest").unwrap();
        let created = take_c_string(trove_lib_create_managed_json(c_np.as_ptr(), c_nm.as_ptr()));
        let _ = parse_status_data(created, "create_managed(NetProfileTest)");
        let np_lib = trove_lib_open(c_np.as_ptr(), std::ptr::null());
        assert!(!np_lib.is_null(), "open NetProfileTest");
        let set_on = ffi_workflow_mutate(np_lib, "storage.set_net_profile", json!({ "profile": "on" }));
        assert_eq!(set_on.get("netProfile").and_then(Value::as_str), Some("on"));
        assert_eq!(
            set_on.get("networkMountReadonly").and_then(Value::as_bool),
            Some(true)
        );
        assert!(
            !trove_lib_is_writable(np_lib),
            "Managed .trovelib with net_profile=on must become non-writable"
        );
        let st_after = ffi_workflow_get(np_lib, "storage_mount_status");
        assert_eq!(st_after.get("mountKind").and_then(Value::as_str), Some("network"));
        assert_eq!(st_after.get("isNetworkMount").and_then(Value::as_bool), Some(true));
        assert_eq!(
            st_after.get("networkMountReadonly").and_then(Value::as_bool),
            Some(true)
        );
        assert_eq!(st_after.get("netProfile").and_then(Value::as_str), Some("on"));
        trove_lib_free(np_lib);

        // Reopening must remain strictly read-only with zero writes.
        let np_lib_ro = trove_lib_open(c_np.as_ptr(), std::ptr::null());
        assert!(!np_lib_ro.is_null(), "reopen NetProfileTest readonly");
        assert!(
            !trove_lib_is_writable(np_lib_ro),
            "reopened Managed .trovelib with net_profile=on must remain read-only"
        );
        let st_ro = ffi_workflow_get(np_lib_ro, "storage_mount_status");
        assert_eq!(
            st_ro.get("networkMountReadonly").and_then(Value::as_bool),
            Some(true)
        );
        trove_lib_free(np_lib_ro);
    }

    // 14. Assert 100% of DTOs in `ffi_dto_contracts_v1.json` were exercised at runtime!
    let all_names: HashSet<String> = manifest.dtos.keys().cloned().collect();
    let unexercised: Vec<&String> = all_names.difference(&exercised).collect();
    assert!(
        unexercised.is_empty(),
        "Every DTO in ffi_dto_contracts_v1.json must be round-trip verified in contract_golden.rs; missing: {unexercised:?}"
    );

    trove_lib_free(lib);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn golden_vec_modes_and_action_catalog_envelope() {
    let root = temp_dir("vec_modes");
    let vec_dir = root.join("vec_idx");
    fs::create_dir_all(&vec_dir).unwrap();
    let cv = CString::new(vec_dir.to_string_lossy().as_bytes()).unwrap();
    let vec_handle = trove_vec_open(cv.as_ptr(), 4);
    assert!(!vec_handle.is_null(), "trove_vec_open must succeed");

    for (mode, req) in [
        ("stats", json!({ "mode": "stats" })),
        (
            "oklab_ot_embed",
            json!({
                "mode": "oklab_ot_embed",
                "palette": [{ "rgb": [220, 40, 80], "weight": 1.0 }]
            }),
        ),
        (
            "near_duplicates",
            json!({ "mode": "near_duplicates", "threshold": 0.95, "maxGroups": 10 }),
        ),
    ] {
        let cr = CString::new(req.to_string()).unwrap();
        let raw = take_c_string(trove_vec_search_scoped_rrf(
            vec_handle,
            std::ptr::null(),
            4,
            cr.as_ptr(),
        ));
        let data = parse_status_data(raw, &format!("vec_mode({mode})"));
        assert!(data.is_object(), "vec mode `{mode}` data must be JSON object");
    }

    trove_vec_free(vec_handle);
    let _ = fs::remove_dir_all(&root);
}
