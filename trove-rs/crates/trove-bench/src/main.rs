//! Rust core + write benchmark runner supporting Eagle `.library` (aligned with
//! `tools/bench_trove.py`), native `.trovelib` (`--format trovelib`), and In-Place
//! zero-pollution folder mode (`--format inplace`).

use serde_json::json;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;
use trove_core::dup::find_duplicates;
use trove_core::group::{group_counts, group_items};
use trove_core::{detect_library_mode, Library, LibraryMode, QueryParams};
use trove_store::{
    managed_media_rel_path, AssetAiMetaRow, AssetExifRow, AssetOcrRow, AssetRow, AssetUpsert,
    FolderCreate, InPlaceOpenOptions, Store,
};
use trove_write::files::rename_batch;
use trove_write::store_ops::{redo_managed, undo_managed, update_items_from_spec_managed};
use trove_write::undo;

fn median(mut xs: Vec<f64>) -> f64 {
    xs.sort_by(|a, b| a.total_cmp(b));
    let n = xs.len();
    if n == 0 {
        0.0
    } else if n % 2 == 1 {
        xs[n / 2]
    } else {
        (xs[n / 2 - 1] + xs[n / 2]) * 0.5
    }
}

fn percentile(mut xs: Vec<f64>, p: f64) -> f64 {
    if xs.is_empty() {
        return 0.0;
    }
    xs.sort_by(|a, b| a.total_cmp(b));
    let idx = ((xs.len() - 1) as f64 * p).round() as usize;
    xs[idx.min(xs.len() - 1)]
}

fn round3(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

#[derive(Debug, Clone, Copy, Default)]
struct MemStats {
    /// Current physical memory footprint in MiB (`phys_footprint` on macOS, `ru_maxrss` fallback).
    phys_footprint_mb: f64,
    /// Peak physical memory footprint in MiB (`ledger_phys_footprint_peak` on macOS).
    phys_footprint_peak_mb: f64,
    /// Current resident set size in MiB (`resident_size` on macOS).
    resident_mb: f64,
    /// Process high-water mark from `getrusage(RUSAGE_SELF)` in MiB.
    ru_maxrss_mb: f64,
}

#[cfg(target_os = "macos")]
fn sample_mem_stats() -> MemStats {
    const TASK_VM_INFO: u32 = 22;
    const KERN_SUCCESS: i32 = 0;

    #[repr(C)]
    #[derive(Default)]
    struct TaskVmInfo {
        virtual_size: u64,
        region_count: i32,
        page_size: i32,
        resident_size: u64,
        resident_size_peak: u64,
        device: u64,
        device_peak: u64,
        internal: u64,
        internal_peak: u64,
        external: u64,
        external_peak: u64,
        reusable: u64,
        reusable_peak: u64,
        purgeable_volatile_pmap: u64,
        purgeable_volatile_resident: u64,
        purgeable_volatile_virtual: u64,
        compressed: u64,
        compressed_peak: u64,
        compressed_lifetime: u64,
        phys_footprint: u64,
        min_address: u64,
        max_address: u64,
        ledger_phys_footprint_peak: i64,
        _rest: [i64; 32],
    }

    extern "C" {
        fn mach_task_self() -> u32;
        fn task_info(
            target_task: u32,
            flavor: u32,
            task_info_out: *mut i32,
            task_info_out_cnt: *mut u32,
        ) -> i32;
    }

    let mut stats = MemStats::default();
    unsafe {
        let mut info = TaskVmInfo::default();
        let mut count = (std::mem::size_of::<TaskVmInfo>() / std::mem::size_of::<i32>()) as u32;
        let kr = task_info(
            mach_task_self(),
            TASK_VM_INFO,
            (&mut info as *mut TaskVmInfo).cast::<i32>(),
            &mut count,
        );
        if kr == KERN_SUCCESS {
            stats.phys_footprint_mb = info.phys_footprint as f64 / (1024.0 * 1024.0);
            stats.phys_footprint_peak_mb =
                (info.ledger_phys_footprint_peak.max(0) as f64) / (1024.0 * 1024.0);
            stats.resident_mb = info.resident_size as f64 / (1024.0 * 1024.0);
        }
        let mut ru: libc::rusage = std::mem::zeroed();
        if libc::getrusage(libc::RUSAGE_SELF, &mut ru) == 0 {
            // macOS `ru_maxrss` is in bytes.
            stats.ru_maxrss_mb = ru.ru_maxrss as f64 / (1024.0 * 1024.0);
        }
    }
    stats
}

#[cfg(all(unix, not(target_os = "macos")))]
fn sample_mem_stats() -> MemStats {
    let mut stats = MemStats::default();
    unsafe {
        let mut ru: libc::rusage = std::mem::zeroed();
        if libc::getrusage(libc::RUSAGE_SELF, &mut ru) == 0 {
            let mb = ru.ru_maxrss as f64 / 1024.0;
            stats.ru_maxrss_mb = mb;
            stats.phys_footprint_mb = mb;
            stats.phys_footprint_peak_mb = mb;
            stats.resident_mb = mb;
        }
    }
    stats
}

#[cfg(not(unix))]
fn sample_mem_stats() -> MemStats {
    MemStats::default()
}

fn generate_synthetic_trovelib(path: &Path, count: usize, realistic: bool) {
    let _ = fs::remove_dir_all(path);
    let mut store = Store::create_managed(path, "Bench20K").expect("create synthetic .trovelib");

    let folders: Vec<FolderCreate> = (0..24usize)
        .map(|i| FolderCreate {
            id: format!("FLD{i:04}"),
            parent_id: if i >= 8 {
                Some(format!("FLD{:04}", i % 8))
            } else {
                None
            },
            name: format!("Collection_{i:02}"),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "virtual".into(),
            fs_rel_dir: None,
            sort_order: i as i64,
            order_by: "GLOBAL".into(),
            sort_increase: true,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        })
        .collect();
    store
        .create_folders_batch(&folders, "seed folders")
        .expect("seed folders");

    let exts = ["png", "jpg", "webp", "svg", "mp4", "psd"];
    let base_ts: i64 = 1_700_000_000_000;
    let palettes_samples = [
        r#"[{"color":[220,50,60],"ratio":45.0},{"color":[40,120,210],"ratio":35.0}]"#,
        r#"[{"color":[40,170,90],"ratio":50.0},{"color":[240,200,60],"ratio":25.0}]"#,
        r#"[{"color":[60,90,220],"ratio":60.0},{"color":[230,230,240],"ratio":20.0}]"#,
        r#"[{"color":[180,80,200],"ratio":40.0},{"color":[30,30,35],"ratio":30.0}]"#,
    ];
    let dom_rgbs = [
        (220i64 << 16) | (50 << 8) | 60,
        (40i64 << 16) | (170 << 8) | 90,
        (60i64 << 16) | (90 << 8) | 220,
        (180i64 << 16) | (80 << 8) | 200,
    ];

    let _ = store.set_wal_autocheckpoint(0);

    // Seed in chunks of 5000 for fast setup (supports 20k / 100k / 500k cleanly)
    let mut chunk = Vec::with_capacity(5000);
    for i in 0..count {
        let id = format!("TRV{i:010}");
        let ext = exts[i % exts.len()];
        let name = if i % 5 == 0 {
            format!("landscape_shot_{i:05}")
        } else {
            format!("design_asset_{i:05}")
        };
        let rel_path = managed_media_rel_path(&id, &name, ext);
        let w = 1280.0 + ((i % 8) * 320) as f64;
        let h = 720.0 + ((i % 6) * 240) as f64;
        let ts = base_ts + (i as i64) * 60_000;
        let star = (i % 6) as i64;
        let p_idx = i % palettes_samples.len();

        let row = AssetRow {
            id: id.clone(),
            root_id: "managed".into(),
            rel_path,
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name,
            ext: ext.into(),
            mime: None,
            width: Some(w),
            height: Some(h),
            size_bytes: 50_000 + ((i % 500) as i64) * 1024,
            duration_sec: if ext == "mp4" { Some(12.5) } else { None },
            btime_ms: ts,
            mtime_ms: ts,
            file_mtime_ns: ts * 1_000_000,
            star,
            triage: 0,
            is_deleted: i % 100 == 99,
            deleted_at_ms: if i % 100 == 99 { Some(ts + 1000) } else { None },
            is_missing: false,
            url: if i % 4 == 0 {
                format!("https://example.com/item/{i}")
            } else {
                String::new()
            },
            annotation: if i % 7 == 0 {
                format!("note landscape hero {i}")
            } else {
                String::new()
            },
            dominant_rgb: Some(dom_rgbs[p_idx]),
            palettes_json: Some(palettes_samples[p_idx].to_string()),
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        };
        let tags = vec![
            format!("tag{:02}", i % 20),
            format!("tag{:02}", (i + 3) % 20),
        ];
        let fids = if i % 12 == 0 {
            Vec::new()
        } else {
            vec![format!("FLD{:04}", i % 24)]
        };
        let (exif, ai_meta, ocr) = if realistic {
            let ex = if i % 2 == 0 {
                let cams = ["Sony ILCE-7RM5", "Canon EOS R5", "Fujifilm X-T5", "Leica Q3"];
                let lenses = ["FE 35mm F1.4 GM", "RF 50mm F1.2L", "XF 23mm F1.4", "Summilux 28mm"];
                Some(AssetExifRow {
                    asset_id: id.clone(),
                    camera: Some(cams[i % cams.len()].to_string()),
                    lens: Some(lenses[i % lenses.len()].to_string()),
                    iso: Some((100 * (1i64 << (i % 6))) as f64),
                    aperture: Some(1.4 + (i % 5) as f64 * 0.7),
                    focal_length: Some(24.0 + (i % 6) as f64 * 15.0),
                    shutter_sec: Some(1.0 / (60.0 * (1 + (i % 8)) as f64)),
                    taken_at_ms: Some(ts),
                    orientation: Some(1),
                    color_space: Some(if i % 3 == 0 { "Display P3" } else { "sRGB" }.into()),
                    gps_lat: None,
                    gps_lon: None,
                    raw_exif_json: None,
                })
            } else {
                None
            };
            let ai = if i % 3 == 0 {
                Some(AssetAiMetaRow {
                    asset_id: id.clone(),
                    generator: Some(if i % 6 == 0 { "comfyui" } else { "midjourney" }.into()),
                    prompt: format!(
                        "cinematic portrait of cybernetic wanderer in neon rain landscape {i}, ultra detailed"
                    ),
                    negative_prompt: "blurry, lowres, watermark".into(),
                    model_name: Some("flux1-dev.safetensors".into()),
                    model_hash: Some("a1b2c3d4".into()),
                    sampler: Some("euler".into()),
                    scheduler: Some("normal".into()),
                    seed: Some(format!("{}", 100_000 + i)),
                    steps: Some(28),
                    cfg_scale: Some(7.0),
                    loras_json: Some(r#"["film_grain:0.65","neon_rim:0.45"]"#.into()),
                    workflow_json: None,
                    raw_params_text: None,
                })
            } else {
                None
            };
            let oc = if i % 4 == 0 {
                Some(AssetOcrRow {
                    asset_id: id.clone(),
                    text: format!("Trove realistic OCR snippet invoice receipt poster {i}"),
                    lang: Some("en".into()),
                    updated_at_ms: ts,
                    empty_stamp: None,
                })
            } else {
                None
            };
            (ex, ai, oc)
        } else {
            (None, None, None)
        };
        chunk.push(AssetUpsert {
            asset: row,
            folder_ids: fids,
            tags,
            shadow_tags: Vec::new(),
            exif,
            ai_meta,
            ocr,
            person_ids: Vec::new(),
        });
        if chunk.len() == 5000 || i + 1 == count {
            store
                .upsert_assets_batch_without_undo(&chunk)
                .expect("seed chunk");
            chunk.clear();
        }
    }
    if realistic {
        let _ = store.ensure_fts_index();
    }
    let _ = store.checkpoint(true);
    let _ = store.set_wal_autocheckpoint(1000);
    store.shrink_memory();
}

fn run_trovelib_bench(lib_path: &Path, realistic: bool) {
    // 1. Cold load (3 rounds, direct SQLite streaming projection, dropping previous Library first!)
    let mut cold_times = Vec::new();
    let mut lib_opt: Option<Library> = None;
    for _ in 0..3 {
        // Always drop previous Library before opening next so two Libraries never coexist in RAM!
        drop(lib_opt.take());
        let t0 = Instant::now();
        let l = Library::open(lib_path, None).expect("open .trovelib");
        std::hint::black_box(l.records.len());
        cold_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        lib_opt = Some(l);
    }
    let mut lib = lib_opt.unwrap();
    let mem_after_open = sample_mem_stats();

    // 2. Query DSL benchmarks (15 rounds)
    let mut q_default = Vec::new();
    let mut q_text = Vec::new();
    let mut q_filter = Vec::new();
    let cond = json!([{
        "match": "AND",
        "rules": [
            {"property": "rating", "method": "contain", "value": "3"},
            {"property": "type", "method": "equal", "value": "image"}
        ]
    }]);

    let _ = lib.query_ex(&QueryParams {
        sort: "btime_desc",
        limit: Some(120),
        need_bytes: true,
        ..Default::default()
    });
    for _ in 0..15 {
        let t0 = Instant::now();
        let res0 = lib.query_ex(&QueryParams {
            sort: "btime_desc",
            limit: Some(120),
            need_bytes: true,
            ..Default::default()
        });
        std::hint::black_box(res0.1);
        q_default.push(t0.elapsed().as_secs_f64() * 1000.0);

        let t1 = Instant::now();
        let res1 = lib.query_ex(&QueryParams {
            q: Some("tag:tag02 landscape"),
            sort: "btime_desc",
            limit: Some(120),
            need_bytes: true,
            ..Default::default()
        });
        std::hint::black_box(res1.1);
        q_text.push(t1.elapsed().as_secs_f64() * 1000.0);

        let t2 = Instant::now();
        let res2 = lib.query_ex(&QueryParams {
            conditions: Some(&cond),
            limit: Some(120),
            need_bytes: true,
            ..Default::default()
        });
        std::hint::black_box(res2.1);
        q_filter.push(t2.elapsed().as_secs_f64() * 1000.0);
    }

    let mut q_realistic_ai = Vec::new();
    let mut q_realistic_ocr = Vec::new();
    if realistic {
        for _ in 0..10 {
            let t_ai = Instant::now();
            let r_ai = lib.query_ex(&QueryParams {
                q: Some("lora:film_grain iso>=800"),
                limit: Some(120),
                need_bytes: false,
                ..Default::default()
            });
            std::hint::black_box(r_ai.1);
            q_realistic_ai.push(t_ai.elapsed().as_secs_f64() * 1000.0);

            let t_ocr = Instant::now();
            let r_ocr = lib.query_ex(&QueryParams {
                q: Some("invoice"),
                limit: Some(120),
                need_bytes: false,
                ..Default::default()
            });
            std::hint::black_box(r_ocr.1);
            q_realistic_ocr.push(t_ocr.elapsed().as_secs_f64() * 1000.0);
        }
    }
    let mem_after_search = sample_mem_stats();

    // 3. 500-item batch write + Undo + Redo (3 rounds, SQLite commit + in-memory delta sync)
    let ids_500: Vec<String> = lib
        .records
        .iter()
        .filter(|r| !r.is_deleted)
        .take(500)
        .map(|r| r.id.clone())
        .collect();
    assert!(!ids_500.is_empty(), "write benchmark requires at least one live asset");
    let mut batch500_times = Vec::new();
    let mut store500_times = Vec::new();
    let mut sync500_times = Vec::new();
    let mut undo500_times = Vec::new();
    let mut redo500_times = Vec::new();

    for round in 0..3usize {
        let star_val = if round % 2 == 0 { 5 } else { 4 };
        let spec_val = json!({"star": star_val, "addTags": [format!("bench_r{round}")]});
        let spec = spec_val.as_object().unwrap();

        let t_w = Instant::now();
        let (rep_opt, _) =
            update_items_from_spec_managed(lib_path, Some(&lib), &ids_500, spec, None, false)
                .expect("batch update 500");
        let t_sync = Instant::now();
        // A no-op must never undo the previous edit in an existing benchmark library.
        let Some(rep) = rep_opt else { continue };
        let applied = lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history))
            .expect("refresh committed update");
        let end = Instant::now();
        batch500_times.push((end - t_w).as_secs_f64() * 1000.0);
        store500_times.push((t_sync - t_w).as_secs_f64() * 1000.0);
        sync500_times.push((end - t_sync).as_secs_f64() * 1000.0);
        assert_eq!(applied, rep.touched_asset_ids.len());
        assert!(ids_500.iter().all(|id| lib.records[lib.id_to_idx[id]].star == Some(star_val)));

        let t_u = Instant::now();
        let (u_res, _) = undo_managed(lib_path, Some(&lib), false).expect("undo 500");
        lib.sync_from_store_delta(&u_res.touched_asset_ids, false, Some(u_res.history))
            .expect("refresh committed undo");
        undo500_times.push(t_u.elapsed().as_secs_f64() * 1000.0);

        let t_r = Instant::now();
        let (r_res, _) = redo_managed(lib_path, Some(&lib), false).expect("redo 500");
        lib.sync_from_store_delta(&r_res.touched_asset_ids, false, Some(r_res.history))
            .expect("refresh committed redo");
        redo500_times.push(t_r.elapsed().as_secs_f64() * 1000.0);
    }

    // 4. 1-item write + Undo + Redo (5 rounds)
    let ids_1: Vec<String> = ids_500.iter().take(1).cloned().collect();
    let mut batch1_times = Vec::new();
    let mut store1_times = Vec::new();
    let mut sync1_times = Vec::new();
    let mut undo1_times = Vec::new();
    let mut redo1_times = Vec::new();
    for round in 0..5usize {
        let star_val = ((round % 5) + 1) as i64;
        let spec_val = json!({"star": star_val});
        let spec = spec_val.as_object().unwrap();

        let t_w = Instant::now();
        let (rep_opt, _) =
            update_items_from_spec_managed(lib_path, Some(&lib), &ids_1, spec, None, false)
                .expect("update 1");
        let t_sync = Instant::now();
        // A no-op must never undo the previous edit in an existing benchmark library.
        let Some(rep) = rep_opt else { continue };
        let applied = lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history))
            .expect("refresh committed update");
        let end = Instant::now();
        batch1_times.push((end - t_w).as_secs_f64() * 1000.0);
        store1_times.push((t_sync - t_w).as_secs_f64() * 1000.0);
        sync1_times.push((end - t_sync).as_secs_f64() * 1000.0);
        assert_eq!(applied, rep.touched_asset_ids.len());
        assert!(ids_1.iter().all(|id| lib.records[lib.id_to_idx[id]].star == Some(star_val)));

        let t_u = Instant::now();
        let (u_res, _) = undo_managed(lib_path, Some(&lib), false).expect("undo 1");
        lib.sync_from_store_delta(&u_res.touched_asset_ids, false, Some(u_res.history))
            .expect("refresh committed undo");
        undo1_times.push(t_u.elapsed().as_secs_f64() * 1000.0);

        let t_r = Instant::now();
        let (r_res, _) = redo_managed(lib_path, Some(&lib), false).expect("redo 1");
        lib.sync_from_store_delta(&r_res.touched_asset_ids, false, Some(r_res.history))
            .expect("refresh committed redo");
        redo1_times.push(t_r.elapsed().as_secs_f64() * 1000.0);
    }

    // 5. Group counts & group_items(date)
    let alive_refs: Vec<&trove_core::ItemRecord> =
        lib.records.iter().filter(|r| !r.is_deleted).collect();
    let mut gc_times = Vec::new();
    let mut gd_times = Vec::new();
    for _ in 0..5 {
        let t0 = Instant::now();
        let _ = group_counts(&alive_refs, "date", &lib.folder_names).unwrap();
        let _ = group_counts(&alive_refs, "tag", &lib.folder_names).unwrap();
        let _ = group_counts(&alive_refs, "folder", &lib.folder_names).unwrap();
        gc_times.push(t0.elapsed().as_secs_f64() * 1000.0);

        let t1 = Instant::now();
        let _ = group_items(&alive_refs, "date", &lib.folder_names).unwrap();
        gd_times.push(t1.elapsed().as_secs_f64() * 1000.0);
    }

    // 6. Dup scan
    let mut dup_times = Vec::new();
    for _ in 0..3 {
        let t0 = Instant::now();
        let res = find_duplicates(&lib, 1024, None);
        std::hint::black_box(res.groups.len());
        dup_times.push(t0.elapsed().as_secs_f64() * 1000.0);
    }

    let mem_after_bench = sample_mem_stats();
    let cold_ms = round3(median(cold_times));
    let batch500_ms = round3(median(batch500_times));
    let rss_mb = round3(mem_after_open.phys_footprint_mb);
    let n_items = lib.records.len();

    let (cold_target_ms, rss_target_mb, batch500_target_ms) = if n_items <= 25_000 {
        (45.0, 35.0, 8.0)
    } else if n_items <= 150_000 {
        (180.0, 130.0, 12.0)
    } else {
        (850.0, 480.0, 20.0)
    };
    let targets_met = cold_ms <= cold_target_ms
        && rss_mb <= rss_target_mb
        && round3(mem_after_bench.phys_footprint_peak_mb) <= rss_target_mb
        && batch500_ms <= batch500_target_ms;

    let fts_enabled = lib.store.as_ref().is_some_and(|mtx| {
        mtx.lock().map(|s| s.has_fts_index()).unwrap_or(false)
    });
    let out = json!({
        "format": "trovelib",
        "realistic": realistic,
        "fts_enabled": fts_enabled,
        "items": n_items,
        "item_record_bytes": std::mem::size_of::<trove_core::ItemRecord>(),
        "cold_load_ms": cold_ms,
        "rss_mb": rss_mb,
        "rss_after_search_mb": round3(mem_after_search.phys_footprint_mb),
        "rss_search_delta_mb": round3((mem_after_search.phys_footprint_mb - mem_after_open.phys_footprint_mb).max(0.0)),
        "rss_after_bench_mb": round3(mem_after_bench.phys_footprint_mb),
        "rss_peak_mb": round3(mem_after_bench.phys_footprint_peak_mb),
        "resident_mb": round3(mem_after_open.resident_mb),
        "ru_maxrss_mb": round3(mem_after_bench.ru_maxrss_mb),
        "query_default_ms": round3(median(q_default)),
        "query_text_ms": round3(median(q_text)),
        "query_filter_ms": round3(median(q_filter)),
        "query_realistic_ai_ms": if realistic { json!(round3(median(q_realistic_ai))) } else { serde_json::Value::Null },
        "query_realistic_ocr_ms": if realistic { json!(round3(median(q_realistic_ocr))) } else { serde_json::Value::Null },
        "batch_update_500_items": ids_500.len(),
        "batch_update_500_ms": batch500_ms,
        "batch_update_500_store_ms": round3(median(store500_times)),
        "batch_update_500_sync_ms": round3(median(sync500_times)),
        "undo_500_ms": round3(median(undo500_times)),
        "redo_500_ms": round3(median(redo500_times)),
        "batch_update_1_ms": round3(median(batch1_times)),
        "batch_update_1_store_ms": round3(median(store1_times)),
        "batch_update_1_sync_ms": round3(median(sync1_times)),
        "undo_1_ms": round3(median(undo1_times)),
        "redo_1_ms": round3(median(redo1_times)),
        "group_counts_ms": round3(median(gc_times)),
        "group_date_ms": round3(median(gd_times)),
        "dup_scan_ms": round3(median(dup_times)),
        "cold_target_ms": cold_target_ms,
        "rss_target_mb": rss_target_mb,
        "batch500_target_ms": batch500_target_ms,
        "targets_met": targets_met,
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap());
}

fn run_eagle_bench(lib_path: &Path, cache_dir: Option<PathBuf>) {
    let cdir = cache_dir.unwrap_or_else(|| lib_path.parent().unwrap().join("rcache_bench"));
    let _ = fs::remove_dir_all(&cdir);
    let _ = fs::create_dir_all(&cdir);

    // 1. Cold & Warm load matching tools/bench_trove.py (index_cache_dir=None on cold rounds)
    let mut cold_times = Vec::new();
    for _ in 0..3 {
        let t0 = Instant::now();
        let l = Library::open(lib_path, None).unwrap();
        std::hint::black_box(l.records.len());
        cold_times.push(t0.elapsed().as_secs_f64() * 1000.0);
    }
    let mut l_seed = Library::open(lib_path, Some(&cdir)).unwrap();
    assert!(l_seed.write_index_cache(), "failed writing index cache");
    drop(l_seed);

    let mut warm_times = Vec::new();
    let mut lib_opt: Option<Library> = None;
    for _ in 0..3 {
        drop(lib_opt.take());
        let t0 = Instant::now();
        let l = Library::open(lib_path, Some(&cdir)).unwrap();
        let dt = t0.elapsed().as_secs_f64() * 1000.0;
        assert!(l.cache_hit, "expected warm cache hit");
        warm_times.push(dt);
        lib_opt = Some(l);
    }
    let mut lib = lib_opt.unwrap();

    // 2. apply_meta O(1) incremental benchmark (50 samples)
    let sample_ids: Vec<String> = lib.records.iter().take(50).map(|r| r.id.clone()).collect();
    let mut apply_times = Vec::with_capacity(sample_ids.len());
    for iid in &sample_ids {
        let t0 = Instant::now();
        lib.apply_meta(iid, true);
        apply_times.push(t0.elapsed().as_secs_f64() * 1000.0);
    }

    // 3. Query DSL benchmarks (15 rounds, matching bench_trove.py)
    let mut q_default = Vec::new();
    let mut q_text = Vec::new();
    let mut q_filter = Vec::new();
    let cond = json!([{
        "match": "AND",
        "rules": [
            {"property": "rating", "method": "contain", "value": 3},
            {"property": "type", "method": "equal", "value": "image"}
        ]
    }]);

    let _ = lib.query_ex(&QueryParams {
        sort: "btime_desc",
        limit: Some(120),
        need_bytes: true,
        ..Default::default()
    });
    for _ in 0..15 {
        let t0 = Instant::now();
        let res0 = lib.query_ex(&QueryParams {
            sort: "btime_desc",
            limit: Some(120),
            need_bytes: true,
            ..Default::default()
        });
        std::hint::black_box(res0.1);
        q_default.push(t0.elapsed().as_secs_f64() * 1000.0);

        let t1 = Instant::now();
        let res1 = lib.query_ex(&QueryParams {
            q: Some("tag:tag02 landscape"),
            sort: "btime_desc",
            limit: Some(120),
            need_bytes: true,
            ..Default::default()
        });
        std::hint::black_box(res1.1);
        q_text.push(t1.elapsed().as_secs_f64() * 1000.0);

        let t2 = Instant::now();
        let res2 = lib.query_ex(&QueryParams {
            conditions: Some(&cond),
            limit: Some(120),
            need_bytes: true,
            ..Default::default()
        });
        std::hint::black_box(res2.1);
        q_filter.push(t2.elapsed().as_secs_f64() * 1000.0);
    }

    // 4. Group counts (date, tag, folder) & group_items(date)
    let alive_refs: Vec<&trove_core::ItemRecord> =
        lib.records.iter().filter(|r| !r.is_deleted).collect();
    let mut gc_times = Vec::new();
    let mut gd_times = Vec::new();
    for _ in 0..5 {
        let t0 = Instant::now();
        let _ = group_counts(&alive_refs, "date", &lib.folder_names).unwrap();
        let _ = group_counts(&alive_refs, "tag", &lib.folder_names).unwrap();
        let _ = group_counts(&alive_refs, "folder", &lib.folder_names).unwrap();
        gc_times.push(t0.elapsed().as_secs_f64() * 1000.0);

        let t1 = Instant::now();
        let _ = group_items(&alive_refs, "date", &lib.folder_names).unwrap();
        gd_times.push(t1.elapsed().as_secs_f64() * 1000.0);
    }

    // 5. Dup scan (min_size=1024)
    let mut dup_times = Vec::new();
    for _ in 0..3 {
        let t0 = Instant::now();
        let res = find_duplicates(&lib, 1024, None);
        std::hint::black_box(res.groups.len());
        dup_times.push(t0.elapsed().as_secs_f64() * 1000.0);
    }

    // 6. Rename batch + undo
    let jdir = lib_path.parent().unwrap().join("rbench_journal");
    let _ = fs::remove_dir_all(&jdir);
    let pairs: Vec<(String, String)> = lib
        .records
        .iter()
        .take(50)
        .enumerate()
        .map(|(idx, r)| (r.id.clone(), format!("rbench_{idx:03}")))
        .collect();
    let t_rn = Instant::now();
    let rb = rename_batch(lib_path, &pairs, Some(&jdir), true).unwrap();
    let rename_ms = t_rn.elapsed().as_secs_f64() * 1000.0;
    let jp = PathBuf::from(rb["journal"].as_str().unwrap());
    let _ = undo(lib_path, Some(&jp), Some(&jdir), true).unwrap();
    let _ = fs::remove_dir_all(&jdir);
    let _ = fs::remove_dir_all(&cdir);

    let out = json!({
        "items": lib.records.len(),
        "cold_load_ms": round3(median(cold_times)),
        "warm_load_ms": round3(median(warm_times)),
        "apply_meta_p50_ms": round3(percentile(apply_times.clone(), 0.5)),
        "apply_meta_p95_ms": round3(percentile(apply_times, 0.95)),
        "query_default_ms": round3(median(q_default)),
        "query_text_ms": round3(median(q_text)),
        "query_filter_ms": round3(median(q_filter)),
        "group_counts_ms": round3(median(gc_times)),
        "group_date_ms": round3(median(gd_times)),
        "dup_scan_ms": round3(median(dup_times)),
        "rename_batch_ms": round3(rename_ms),
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap());
}

fn make_synthetic_png(w: u32, h: u32, salt: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(64);
    out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    out.extend_from_slice(&13u32.to_be_bytes());
    out.extend_from_slice(b"IHDR");
    out.extend_from_slice(&w.to_be_bytes());
    out.extend_from_slice(&h.to_be_bytes());
    out.extend_from_slice(&[8, 2, 0, 0, 0]);
    out.extend_from_slice(&[0, 0, 0, 0]);
    out.extend_from_slice(b"TRVB");
    out.extend_from_slice(&salt.to_le_bytes());
    out
}

fn generate_synthetic_inplace_dir(root: &Path, count: usize) {
    let _ = fs::remove_dir_all(root);
    let num_dirs = 20usize;
    for d in 0..num_dirs {
        fs::create_dir_all(root.join(format!("dir_{d:02}"))).expect("create inplace subdir");
    }
    // Ignored directory that must never be indexed
    fs::create_dir_all(root.join(".git/objects")).expect("create .git");
    fs::write(
        root.join(".git/objects/ignored.png"),
        make_synthetic_png(64, 64, u64::MAX),
    )
    .expect("write ignored file");

    for i in 0..count {
        let dir = format!("dir_{:02}", i % num_dirs);
        let w = 1280 + ((i % 8) as u32) * 160;
        let h = 720 + ((i % 6) as u32) * 120;
        let p = root.join(&dir).join(format!("asset_{i:05}.png"));
        fs::write(&p, make_synthetic_png(w, h, i as u64)).expect("write synthetic png");
    }
}

fn has_private_trove_files(root: &Path) -> bool {
    let mut stack = vec![root.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(rd) = fs::read_dir(&d) else { continue };
        for entry in rd.flatten() {
            let nm = entry.file_name().to_string_lossy().into_owned();
            let low = nm.to_ascii_lowercase();
            if low.starts_with(".trove")
                || low.ends_with(".sqlite")
                || low.ends_with(".sqlite-wal")
                || low.ends_with(".sqlite-shm")
            {
                return true;
            }
            if entry.file_type().is_ok_and(|t| t.is_dir()) && nm != ".git" {
                stack.push(entry.path());
            }
        }
    }
    false
}

fn run_inplace_bench(root_dir: &Path, mutate_bench: bool) {
    let state_dir = std::env::temp_dir().join(format!(
        "trove_bench_inplace_state_{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&state_dir);
    fs::create_dir_all(&state_dir).expect("create bench state_dir");

    let opts = InPlaceOpenOptions {
        name: Some("BenchInPlace".into()),
        ignore_globs: None,
        xmp_mode: None,
        initial_scan: Some(false),
        library_id: None,
    };

    // 1. Initial full scan
    let t_init = Instant::now();
    let mut store =
        Store::open_inplace_in_state_dir(root_dir, &state_dir, &opts).expect("open inplace");
    let init_rep = store
        .reconcile_paths(&[], true)
        .expect("initial full scan");
    let initial_full_scan_ms = t_init.elapsed().as_secs_f64() * 1000.0;
    let total_items = init_rep.added;

    // 2. Cold load projection (3 rounds)
    drop(store);
    let mut cold_times = Vec::new();
    let mut store_opt = None;
    let mut folder_count = 0usize;
    for _ in 0..3 {
        let t0 = Instant::now();
        let s =
            Store::open_inplace_in_state_dir(root_dir, &state_dir, &opts).expect("reopen inplace");
        let proj = s.load_projection().expect("load projection");
        std::hint::black_box(proj.assets.len());
        folder_count = proj.folders.len();
        cold_times.push(t0.elapsed().as_secs_f64() * 1000.0);
        store_opt = Some(s);
    }
    let mut store = store_opt.unwrap();

    // 3. No-op full scan
    let t_noop = Instant::now();
    let noop_rep = store
        .reconcile_paths(&[], true)
        .expect("noop full scan");
    let reconcile_noop_full_scan_ms = t_noop.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(noop_rep.added, 0);
    assert_eq!(noop_rep.missing, 0);

    // 4. 50-file incremental reconcile (3 rounds: 20 L1 renames/moves + 15 edits + 10 adds + 5 deletes)
    let mut reconcile_50_times = Vec::new();
    let mut reconcile_50_rename_times = Vec::new();
    let mut l1_ids_preserved = true;

    if mutate_bench && total_items >= 200 {
        let proj = store.load_projection().expect("proj for bench");
        let mut rel_to_id: HashMap<String, String> = proj
            .assets
            .iter()
            .map(|a| (a.rel_path.clone(), a.id.clone()))
            .collect();

        // 4a. 50-file mixed incremental reconcile (3 rounds)
        for round in 0..3usize {
            let base_idx = round * 60;
            let mut changed_paths: Vec<String> = Vec::with_capacity(80);
            let mut expected_moved_ids: Vec<(String, String)> = Vec::new();

            // 20 L1 renames/moves across subdirs
            for k in 0..20usize {
                let idx = base_idx + k;
                let old_rel = format!("dir_{:02}/asset_{idx:05}.png", idx % 20);
                let new_rel = format!("dir_{:02}/moved_r{round}_{idx:05}.png", (idx + 1) % 20);
                if let Some(orig_id) = rel_to_id.get(&old_rel).cloned() {
                    fs::rename(root_dir.join(&old_rel), root_dir.join(&new_rel))
                        .expect("rename bench file");
                    changed_paths.push(old_rel);
                    changed_paths.push(new_rel.clone());
                    expected_moved_ids.push((new_rel, orig_id));
                }
            }
            // 15 in-place content edits
            for k in 20..35usize {
                let idx = base_idx + k;
                let rel = format!("dir_{:02}/asset_{idx:05}.png", idx % 20);
                let p = root_dir.join(&rel);
                if p.is_file() {
                    fs::write(&p, make_synthetic_png(1600, 900, 100_000 + (round * 100 + k) as u64))
                        .expect("edit bench file");
                    changed_paths.push(rel);
                }
            }
            // 10 newly added files
            for k in 0..10usize {
                let rel = format!("dir_{:02}/fresh_r{round}_{k:02}.png", k % 20);
                fs::write(
                    root_dir.join(&rel),
                    make_synthetic_png(1024, 768, 200_000 + (round * 100 + k) as u64),
                )
                .expect("add bench file");
                changed_paths.push(rel);
            }
            // 5 deletions (L3 missing)
            for k in 35..40usize {
                let idx = base_idx + k;
                let rel = format!("dir_{:02}/asset_{idx:05}.png", idx % 20);
                let p = root_dir.join(&rel);
                if p.is_file() {
                    fs::remove_file(&p).expect("delete bench file");
                    changed_paths.push(rel);
                }
            }

            let t_rec = Instant::now();
            let rep = store
                .reconcile_paths(&changed_paths, false)
                .expect("reconcile 50 mixed");
            reconcile_50_times.push(t_rec.elapsed().as_secs_f64() * 1000.0);

            assert_eq!(rep.moved, 20, "expected 20 L1 moves, got {rep:?}");
            assert_eq!(rep.added, 10, "expected 10 adds, got {rep:?}");
            assert_eq!(rep.missing, 5, "expected 5 missing, got {rep:?}");

            // Verify every moved file retained its original asset_id
            let after_rows = store
                .load_assets_by_ids(&expected_moved_ids.iter().map(|(_, id)| id.clone()).collect::<Vec<_>>())
                .expect("verify moved ids");
            let id_to_rel: HashMap<&str, &str> = after_rows
                .iter()
                .map(|r| (r.id.as_str(), r.rel_path.as_str()))
                .collect();
            for (new_rel, orig_id) in &expected_moved_ids {
                if id_to_rel.get(orig_id.as_str()).copied() != Some(new_rel.as_str()) {
                    l1_ids_preserved = false;
                }
                rel_to_id.insert(new_rel.clone(), orig_id.clone());
            }
        }

        // 4b. 50-file pure L1 rename/move incremental reconcile (3 rounds)
        for round in 0..3usize {
            let base_idx = 200 + round * 50;
            if base_idx + 50 > total_items {
                break;
            }
            let mut changed_paths = Vec::with_capacity(100);
            for k in 0..50usize {
                let idx = base_idx + k;
                let old_rel = format!("dir_{:02}/asset_{idx:05}.png", idx % 20);
                let new_rel = format!("dir_{:02}/renamed50_r{round}_{idx:05}.png", (idx + 3) % 20);
                fs::rename(root_dir.join(&old_rel), root_dir.join(&new_rel))
                    .expect("rename50 bench file");
                changed_paths.push(old_rel);
                changed_paths.push(new_rel);
            }
            let t_rn = Instant::now();
            let rep = store
                .reconcile_paths(&changed_paths, false)
                .expect("reconcile 50 renames");
            reconcile_50_rename_times.push(t_rn.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(rep.moved, 50, "expected 50 L1 renames, got {rep:?}");
        }
    }

    let zero_root_pollution = !has_private_trove_files(root_dir);
    assert!(
        zero_root_pollution,
        "In-Place root directory MUST contain zero private .trove*/sqlite files!"
    );

    let rec50_ms = round3(median(reconcile_50_times));
    let rec50_rename_ms = round3(median(reconcile_50_rename_times));
    let mem = sample_mem_stats();

    let out = json!({
        "format": "inplace",
        "items": total_items,
        "item_record_bytes": std::mem::size_of::<trove_core::ItemRecord>(),
        "folders": folder_count,
        "rss_mb": round3(mem.phys_footprint_mb),
        "ru_maxrss_mb": round3(mem.ru_maxrss_mb),
        "initial_full_scan_ms": round3(initial_full_scan_ms),
        "cold_load_ms": round3(median(cold_times)),
        "reconcile_noop_full_scan_ms": round3(reconcile_noop_full_scan_ms),
        "reconcile_50_files_ms": rec50_ms,
        "reconcile_50_rename_only_ms": rec50_rename_ms,
        "reconcile_50_target_ms": 10.0,
        "reconcile_50_within_target": !mutate_bench || rec50_ms <= 10.0,
        "l1_ids_preserved": l1_ids_preserved,
        "zero_root_pollution": zero_root_pollution,
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap());

    drop(store);
    let _ = fs::remove_dir_all(&state_dir);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut lib_path = None;
    let mut cache_dir = None;
    let mut format = None::<String>;
    let mut items_count = 20_000usize;
    let mut realistic = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--lib" if i + 1 < args.len() => {
                lib_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--cache" if i + 1 < args.len() => {
                cache_dir = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--format" if i + 1 < args.len() => {
                format = Some(args[i + 1].to_ascii_lowercase());
                i += 2;
            }
            "--items" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<usize>() {
                    items_count = n.max(1);
                }
                i += 2;
            }
            "--realistic" => {
                realistic = true;
                i += 1;
            }
            _ => i += 1,
        }
    }

    match format.as_deref() {
        Some("inplace") => {
            if let Some(lp) = lib_path {
                run_inplace_bench(&lp, false);
            } else {
                let tmp = std::env::temp_dir()
                    .join(format!("trove_bench_inplace_{}", std::process::id()));
                generate_synthetic_inplace_dir(&tmp, items_count);
                run_inplace_bench(&tmp, true);
                let _ = fs::remove_dir_all(&tmp);
            }
            return;
        }
        Some("trovelib") => {
            if let Some(lp) = lib_path {
                run_trovelib_bench(&lp, realistic);
            } else {
                let tmp = std::env::temp_dir()
                    .join(format!("trove_bench_managed_{}.trovelib", std::process::id()));
                generate_synthetic_trovelib(&tmp, items_count, realistic);
                run_trovelib_bench(&tmp, realistic);
                let _ = fs::remove_dir_all(&tmp);
            }
            return;
        }
        Some("eagle") => {}
        Some(other) => {
            eprintln!("unknown --format {other:?}; expected eagle|trovelib|inplace");
            std::process::exit(2);
        }
        None => {
            if lib_path
                .as_deref()
                .is_some_and(|p| detect_library_mode(p) == Some(LibraryMode::ManagedV1))
            {
                run_trovelib_bench(lib_path.as_deref().unwrap(), realistic);
                return;
            }
        }
    }

    let Some(lib_path) = lib_path else {
        eprintln!(
            "usage: trove-bench --lib <path.library|path.trovelib|dir> [--cache <cache_dir>] [--format eagle|trovelib|inplace] [--items N]"
        );
        std::process::exit(2);
    };
    run_eagle_bench(&lib_path, cache_dir);
}
