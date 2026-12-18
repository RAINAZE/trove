use super::*;
use std::time::{SystemTime, UNIX_EPOCH};

fn temp_dir(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let d = std::env::temp_dir().join(format!(
        "trove_export_{name}_{}_{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&d).unwrap();
    d
}

fn build_test_bmp(w: u32, h: u32) -> Vec<u8> {
    let row_stride = ((w as usize * 3) + 3) & !3;
    let px_bytes = row_stride * h as usize;
    let file_size = 54 + px_bytes;
    let mut out = Vec::with_capacity(file_size);
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(file_size as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&54u32.to_le_bytes());
    out.extend_from_slice(&40u32.to_le_bytes());
    out.extend_from_slice(&(w as i32).to_le_bytes());
    out.extend_from_slice(&(h as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&24u16.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&(px_bytes as u32).to_le_bytes());
    out.extend_from_slice(&[0u8; 16]);
    let mut row = vec![0u8; row_stride];
    for y in 0..h as usize {
        for x in 0..w as usize {
            row[x * 3] = ((x * 255) / (w as usize).max(1)) as u8;
            row[x * 3 + 1] = ((y * 255) / (h as usize).max(1)) as u8;
            row[x * 3 + 2] = 180;
        }
        out.extend_from_slice(&row);
    }
    out
}

#[test]
fn export_transcode_jpeg_png_webp_heic_resize_headers_and_preserve_folders() {
    let base = temp_dir("transcode");
    let lib_dir = base.join("ExportStudio.trovelib");
    let out_dir = base.join("out");
    fs::create_dir_all(&out_dir).unwrap();

    let src_bmp = base.join("landscape_240x120.bmp");
    fs::write(&src_bmp, build_test_bmp(240, 120)).unwrap();

    let _store = trove_store::Store::create_managed(&lib_dir, "ExportStudio").unwrap();
    let f_parent = crate::run_action(
        "folder.create",
        &lib_dir,
        Some(json!({"name": "Campaign"}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let f_parent_id = f_parent["result"]["id"].as_str().unwrap().to_string();
    let f_child = crate::run_action(
        "folder.create",
        &lib_dir,
        Some(json!({"name": "Social", "parent_id": f_parent_id}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let f_child_id = f_child["result"]["id"].as_str().unwrap().to_string();

    let imp = crate::run_action(
        "import.files",
        &lib_dir,
        Some(
            json!({
                "paths": [src_bmp.to_string_lossy()],
                "folder_id": f_child_id
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    let iid = imp["ids"][0].as_str().unwrap().to_string();
    let loaded = Library::open(&lib_dir, None).unwrap();

    // 1. JPEG resize to max_size=64 + quality=85 -> verify SOI 0xFFD8 + exact 64x32 dims!
    let r_jpg = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&iid],
                "format": "jpeg",
                "max_size": 64,
                "quality": 85,
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(r_jpg["exported"], json!(1), "{r_jpg}");
    let jpg_path = PathBuf::from(r_jpg["files"][0].as_str().unwrap());
    assert_eq!(jpg_path.extension().and_then(|s| s.to_str()), Some("jpg"));
    let jpg_bytes = fs::read(&jpg_path).unwrap();
    assert!(jpg_bytes.starts_with(&[0xFF, 0xD8, 0xFF]), "invalid JPEG magic");
    assert_eq!(image_dims_stdlib(&jpg_path), (64, 32));
    assert_eq!(r_jpg["items"][0]["dst_w"], json!(64));
    assert_eq!(r_jpg["items"][0]["dst_h"], json!(32));

    // 2. PNG resize to max_size=80 -> verify PNG magic + exact 80x40 dims!
    let r_png = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&iid],
                "format": "png",
                "max_size": 80,
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(r_png["exported"], json!(1), "{r_png}");
    let png_path = PathBuf::from(r_png["files"][0].as_str().unwrap());
    let png_bytes = fs::read(&png_path).unwrap();
    assert!(png_bytes.starts_with(b"\x89PNG\r\n\x1a\n"), "invalid PNG magic");
    assert_eq!(image_dims_stdlib(&png_path), (80, 40));

    // 3. WebP resize to max_size=64 -> verify RIFF..WEBPVP8L magic + exact 64x32 + decodable by ImageIO/dhash!
    let r_webp = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&iid],
                "format": "webp",
                "max_size": 64,
                "quality": 85,
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(r_webp["exported"], json!(1), "{r_webp}");
    let webp_path = PathBuf::from(r_webp["files"][0].as_str().unwrap());
    let webp_bytes = fs::read(&webp_path).unwrap();
    assert!(
        webp_bytes.len() > 20 && &webp_bytes[0..4] == b"RIFF" && &webp_bytes[8..12] == b"WEBP",
        "invalid WebP RIFF magic"
    );
    assert_eq!(image_dims_stdlib(&webp_path), (64, 32));
    // Round-trip decode our generated WebP through macOS ImageIO (`dhash_file`)!
    assert!(
        trove_core::phash::dhash_file(&webp_path).is_some(),
        "generated WebP must decode cleanly through ImageIO"
    );

    // 4. HEIC resize to max_size=64 with preserve_folders=true -> verify ISOBMFF ftyp + Campaign/Social subdir!
    let r_heic = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&iid],
                "format": "heic",
                "max_size": 64,
                "quality": 85,
                "preserve_folders": true,
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(r_heic["exported"], json!(1), "{r_heic}");
    let heic_path = PathBuf::from(r_heic["files"][0].as_str().unwrap());
    let out_canon = fs::canonicalize(&out_dir).unwrap();
    assert!(
        heic_path.starts_with(out_canon.join("Campaign").join("Social")),
        "expected preserved folder hierarchy: {heic_path:?}"
    );
    let heic_bytes = fs::read(&heic_path).unwrap();
    assert!(heic_bytes.len() > 12 && &heic_bytes[4..8] == b"ftyp", "invalid HEIC ftyp magic");
    assert_eq!(image_dims_stdlib(&heic_path), (64, 32));

    // 5. Out-dir inside library is refused
    let bad = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": lib_dir.join("media").to_string_lossy(),
                "ids": [&iid],
                "format": "png",
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    );
    assert!(bad.is_err());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn v080_vp8l_real_compression_and_export_v2_options() {
    let base = temp_dir("vp8l_v2");
    // 1. Test real VP8L compression on 128x128 RGBA image (UI panels + gradient + transparency)
    let w = 128u32;
    let h = 128u32;
    let mut rgba = vec![0u8; (w * h * 4) as usize];
    for y in 0..h as usize {
        for x in 0..w as usize {
            let off = (y * w as usize + x) * 4;
            if y < 64 {
                // Solid + striped UI card area -> strong LZ77 & color-cache compression
                let stripe = if (x / 16) % 2 == 0 { 40 } else { 220 };
                rgba[off] = stripe;
                rgba[off + 1] = stripe.wrapping_add(10);
                rgba[off + 2] = stripe.wrapping_add(20);
                rgba[off + 3] = 255;
            } else {
                // Smooth gradient with alpha -> strong Subtract-Green + Huffman compression
                rgba[off] = ((x * 2) & 0xFF) as u8;
                rgba[off + 1] = ((x * 2 + 4) & 0xFF) as u8;
                rgba[off + 2] = ((y * 2) & 0xFF) as u8;
                rgba[off + 3] = if x < 16 { 128 } else { 255 };
            }
        }
    }
    let raw_size = rgba.len(); // 65,536 bytes
    let encoded = encode_webp_lossless_rgba(&rgba, w, h).expect("vp8l encode");
    // Top half (UI stripes) compresses >100x via LZ77; bottom half (2D gradient) compresses 2x via Subtract-Green+Huffman.
    assert!(
        encoded.len() < raw_size / 3,
        "VP8L must genuinely compress mixed image (got {} bytes vs {} raw)",
        encoded.len(),
        raw_size
    );
    // Pure UI/striped RGBA graphic compresses >40x via hash-chain LZ77 + Color Cache.
    let mut ui_rgba = vec![0u8; raw_size];
    for y in 0..h as usize {
        for x in 0..w as usize {
            let off = (y * w as usize + x) * 4;
            let stripe = if ((x / 16) + (y / 32)) % 2 == 0 { 40 } else { 220 };
            ui_rgba[off] = stripe;
            ui_rgba[off + 1] = stripe.wrapping_add(10);
            ui_rgba[off + 2] = stripe.wrapping_add(20);
            ui_rgba[off + 3] = 255;
        }
    }
    let ui_encoded = encode_webp_lossless_rgba(&ui_rgba, w, h).expect("vp8l encode ui");
    assert!(
        ui_encoded.len() < raw_size / 40,
        "VP8L LZ77+ColorCache must compress UI graphics >40x (got {} bytes vs {} raw)",
        ui_encoded.len(),
        raw_size
    );
    let webp_file = base.join("compressed.webp");
    fs::write(&webp_file, &encoded).unwrap();
    assert_eq!(image_dims_stdlib(&webp_file), (w, h));
    // Verify Apple ImageIO decodes our compressed VP8L bitstream cleanly AND matches dHash!
    let h_expected = trove_core::phash::dhash_from_rgba(&rgba, w as usize, h as usize, false).unwrap();
    let h_decoded = trove_core::phash::dhash_file(&webp_file).expect("ImageIO must decode compressed VP8L");
    assert!(
        trove_core::phash::hamming(h_expected, h_decoded) <= 2,
        "ImageIO decoded VP8L mismatch: expected={h_expected:016x}, decoded={h_decoded:016x}"
    );

    // 2. Verify color_profile defaults to "preserve" and preserves lossless byte copy for format="original"
    assert_eq!(normalize_color_profile("").unwrap(), "preserve");
    assert_eq!(normalize_color_profile("preserve").unwrap(), "preserve");
    assert_eq!(normalize_color_profile("srgb").unwrap(), "srgb");
    assert_eq!(normalize_color_profile("display_p3").unwrap(), "p3");

    let lib_dir = base.join("ColorProfDefault.trovelib");
    let out_dir = base.join("out_cp");
    fs::create_dir_all(&out_dir).unwrap();
    let src_bmp = base.join("orig_cp.bmp");
    let raw_bmp = build_test_bmp(32, 24);
    fs::write(&src_bmp, &raw_bmp).unwrap();
    let _store = trove_store::Store::create_managed(&lib_dir, "ColorProfDefault").unwrap();
    let imp = crate::run_action(
        "import.files",
        &lib_dir,
        Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let iid = imp["ids"][0].as_str().unwrap().to_string();
    let loaded = Library::open(&lib_dir, None).unwrap();
    let r_orig = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&iid],
                "format": "original",
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(r_orig["exported"], json!(1), "{r_orig}");
    assert_eq!(r_orig["items"][0]["mode"], json!("original"));
    let copied_bytes = fs::read(r_orig["files"][0].as_str().unwrap()).unwrap();
    assert_eq!(copied_bytes, raw_bmp, "default color_profile=preserve must byte-copy original");

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn export_preflight_and_execute_report_and_skip_cloud_evicted_items() {
    let base = temp_dir("icloud_export");
    let lib_dir = base.join("CloudExp.trovelib");
    let out_dir = base.join("out");
    fs::create_dir_all(&out_dir).unwrap();

    let src_bmp = base.join("cloud_asset.bmp");
    let raw_bmp = build_test_bmp(16, 16);
    fs::write(&src_bmp, &raw_bmp).unwrap();
    let _store = trove_store::Store::create_managed(&lib_dir, "CloudExp").unwrap();
    let imp = crate::run_action(
        "import.files",
        &lib_dir,
        Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let iid = imp["ids"][0].as_str().unwrap().to_string();

    // Evict the managed media file into a legacy `.icloud` placeholder
    let loaded = Library::open(&lib_dir, None).unwrap();
    let orig_path = loaded.records[loaded.id_to_idx[&iid]].original.clone().unwrap();
    let ph_path = trove_core::platform::icloud_placeholder_path_for(&orig_path).unwrap();
    fs::remove_file(&orig_path).unwrap();
    fs::write(&ph_path, b"bplist").unwrap();

    let (dl_items, dl_bytes) = preflight_export_dataless(&loaded, &[iid.clone()], false);
    assert_eq!(dl_items.len(), 1);
    assert_eq!(dl_items[0]["id"], json!(iid));
    assert!(dl_bytes > 0);

    let res = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&iid],
                "format": "original",
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(res["exported"], json!(0));
    assert_eq!(res["skipped"], json!(1));
    assert_eq!(res["datalessItems"].as_array().unwrap().len(), 1);
    assert_eq!(res["datalessBytes"].as_u64().unwrap(), dl_bytes);

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn wave1a_virtual_domain_override_export_template_preview_and_webp_warning() {
    let base = temp_dir("wave1a_export");
    let lib_dir = base.join("Wave1A.trovelib");
    let out_dir = base.join("out");
    fs::create_dir_all(&out_dir).unwrap();

    let _store = trove_store::Store::create_managed(&lib_dir, "Wave1A").unwrap();

    // 1. Catalog default for keep_original_format_on_resize must be `true`
    let exp_action = crate::actions::list_actions()
        .into_iter()
        .find(|a| a["name"] == "export.transform")
        .expect("export.transform in catalog");
    assert_eq!(
        exp_action["params"]["keep_original_format_on_resize"]["default"],
        json!(true)
    );

    // 2. virtual.create honors explicit `domain` override & rejects unknown domain strings
    let created = crate::run_action(
        "virtual.create",
        &lib_dir,
        Some(
            json!({
                "payload_kind": "markdown_note",
                "name": "Shader Notes",
                "domain": "creative_ai",
                "body_text": "# Hello Shader"
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    let vid = created["id"].as_str().unwrap().to_string();

    let bad_dom = crate::run_action(
        "virtual.create",
        &lib_dir,
        Some(
            json!({
                "payload_kind": "markdown_note",
                "name": "Bad",
                "domain": "not_a_domain",
                "body_text": "x"
            })
            .as_object()
            .unwrap(),
        ),
        false,
    );
    assert!(bad_dom.is_err(), "invalid domain string must fail");

    let loaded = Library::open(&lib_dir, None).unwrap();
    let vrec = &loaded.records[loaded.id_to_idx[&vid]];
    assert_eq!(vrec.effective_domain(), trove_types::AssetDomain::CreativeAi);

    // 3. preview_export_transform & execute_export_transform on virtual asset honor filename_template
    let preview = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&vid],
                "filename_template": "doc_{seq}_{name}"
            })
            .as_object()
            .unwrap(),
        ),
        true,
    )
    .unwrap();
    let preview_lines = preview["would_change"].as_array().unwrap();
    assert!(
        preview_lines
            .iter()
            .any(|l| l.as_str().unwrap_or("").contains("doc_001_Shader Notes.md")),
        "preview must show materialized filename instead of skipping: {preview_lines:?}"
    );

    let exp_v = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": [&vid],
                "filename_template": "doc_{seq}_{name}",
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(exp_v["exported"], json!(1), "{exp_v}");
    let exported_vpath = PathBuf::from(exp_v["files"][0].as_str().unwrap());
    assert_eq!(
        exported_vpath.file_name().and_then(|s| s.to_str()),
        Some("doc_001_Shader Notes.md")
    );

    // 4. macOS WebP lossless VP8L fallback emits clear `warnings` string without breaking existing fields
    #[cfg(target_os = "macos")]
    {
        let src_bmp = base.join("sample.bmp");
        fs::write(&src_bmp, build_test_bmp(32, 32)).unwrap();
        let imp = crate::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let img_id = imp["ids"][0].as_str().unwrap().to_string();
        let loaded2 = Library::open(&lib_dir, None).unwrap();
        let r_webp = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded2),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&img_id],
                    "format": "webp",
                    "quality": 80,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_webp["exported"], json!(1));
        let warns = r_webp["warnings"].as_array().expect("warnings array");
        assert!(
            warns
                .iter()
                .any(|w| w.as_str().unwrap_or("").contains("VP8L")),
            "expected lossless VP8L fallback warning: {r_webp}"
        );
    }

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn wave2_export_2_0_high_bit_heic10_avif_animated_gif_apng_and_cas_import() {
    let base = temp_dir("wave2_export20");
    let lib_dir = base.join("Wave2Export.trovelib");
    let out_dir = base.join("out");
    let inbox = base.join("inbox");
    fs::create_dir_all(&out_dir).unwrap();
    fs::create_dir_all(&inbox).unwrap();

    let _store = trove_store::Store::create_managed(&lib_dir, "Wave2Export").unwrap();
    drop(_store);

    // 1. Format normalization covers Wave 2 formats (`heic10`, `avif`, `heics`)
    assert_eq!(normalize_format("heic10").unwrap(), "heic10");
    assert_eq!(normalize_format("heic-10bit").unwrap(), "heic10");
    assert_eq!(normalize_format("avif").unwrap(), "avif");
    assert_eq!(normalize_format("heics").unwrap(), "heics");

    // 2. Import image via `import.files` -> verify CAS hashes + sourceContext + sourceStem persisted
    let src_bmp = inbox.join("master_grade.bmp");
    let bmp_bytes = build_test_bmp(64, 32);
    fs::write(&src_bmp, &bmp_bytes).unwrap();

    let imp = crate::run_action(
        "import.files",
        &lib_dir,
        Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let img_id = imp["ids"][0].as_str().unwrap().to_string();

    {
        let st = trove_store::Store::open_managed(&lib_dir).unwrap();
        let hashes = st.load_asset_cas_hashes(0).unwrap();
        let cas = hashes
            .get(&img_id)
            .expect("import.files must populate CAS hashes");
        assert_eq!(
            cas.sha256.as_deref(),
            Some(trove_store::sha256_bytes(&bmp_bytes).as_slice())
        );
        assert!(cas.prefix_sha1.as_ref().is_some_and(|p| p.len() == 20));

        let extra: Option<String> = st
            .conn()
            .query_row(
                "SELECT extra_json FROM assets WHERE id = ?1",
                [&img_id],
                |r| r.get(0),
            )
            .unwrap();
        let (ctx, stem) = trove_store::parse_source_context_from_extra(extra.as_deref());
        assert!(ctx.is_some(), "import.files must persist sourceContext: {extra:?}");
        assert_eq!(stem.as_deref(), Some("master_grade"));
    }

    // 3. `library.health_check` action with `verify_sha256: true` verifies CAS integrity
    let loaded = Library::open(&lib_dir, None).unwrap();
    let hc = crate::run_action_with_lib(
        "library.health_check",
        &lib_dir,
        Some(&loaded),
        Some(json!({"verify_sha256": true}).as_object().unwrap()),
        false,
    )
    .unwrap();
    assert_eq!(hc["ok"], json!(true), "{hc}");
    assert_eq!(hc["bitRot"]["checked"], json!(1), "{hc}");
    assert_eq!(hc["bitRot"]["corrupted"], json!([]), "{hc}");

    #[cfg(target_os = "macos")]
    {
        // 4. Export 2.0 `heic10` & `avif` + 16-bit-capable `png` resize
        let r_heic10 = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&img_id],
                    "format": "heic10",
                    "max_size": 32,
                    "quality": 90,
                    "color_profile": "p3",
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_heic10["exported"], json!(1), "{r_heic10}");
        let h10_path = PathBuf::from(r_heic10["files"][0].as_str().unwrap());
        assert_eq!(h10_path.extension().and_then(|s| s.to_str()), Some("heic"));
        let (fc, w, h, _bpc) = macos_imageio_export::test_inspect_image(&h10_path)
            .expect("heic10 must decode cleanly via ImageIO");
        assert_eq!((fc, w, h), (1, 32, 16));

        let r_avif = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&img_id],
                    "format": "avif",
                    "max_size": 32,
                    "quality": 85,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        if macos_imageio_export::test_supports_destination_uti("public.avif\0") {
            assert_eq!(r_avif["exported"], json!(1), "{r_avif}");
            let avif_path = PathBuf::from(r_avif["files"][0].as_str().unwrap());
            assert_eq!(avif_path.extension().and_then(|s| s.to_str()), Some("avif"));
            let (afc, aw, ah, _) = macos_imageio_export::test_inspect_image(&avif_path)
                .expect("avif must decode cleanly via ImageIO");
            assert_eq!((afc, aw, ah), (1, 32, 16));
        } else {
            // Virtualized macOS CI runners or older hosts without a `public.avif` ImageIO
            // destination encoder must still report a structured per-item failure.
            assert_eq!(r_avif["exported"], json!(0), "{r_avif}");
            assert_eq!(r_avif["failed"], json!(1), "{r_avif}");
            let err_msg = r_avif["errors"][0]["error"].as_str().unwrap_or_default();
            assert!(
                err_msg.contains("public.avif"),
                "expected unsupported public.avif error, got: {r_avif}"
            );
        }

        // 5. Multi-frame animated GIF resize (original + APNG) preserves ALL 3 frames!
        let f1 = inbox.join("f1.bmp");
        let f2 = inbox.join("f2.bmp");
        let f3 = inbox.join("f3.bmp");
        fs::write(&f1, build_test_bmp(48, 24)).unwrap();
        fs::write(&f2, build_test_bmp(48, 24)).unwrap();
        fs::write(&f3, build_test_bmp(48, 24)).unwrap();
        let anim_gif = inbox.join("spinner.gif");
        macos_imageio_export::test_write_animated_gif(&anim_gif, &[&f1, &f2, &f3]).unwrap();
        assert_eq!(
            macos_imageio_export::test_inspect_image(&anim_gif).map(|t| t.0),
            Some(3),
            "fixture GIF must have 3 frames"
        );

        let imp_gif = crate::run_action(
            "import.files",
            &lib_dir,
            Some(json!({"paths": [anim_gif.to_string_lossy()]}).as_object().unwrap()),
            false,
        )
        .unwrap();
        let gif_id = imp_gif["ids"][0].as_str().unwrap().to_string();
        let loaded2 = Library::open(&lib_dir, None).unwrap();

        // Resize keeping original GIF format -> must preserve all 3 frames & scale to 24x12
        let r_gif = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded2),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&gif_id],
                    "format": "original",
                    "max_size": 24,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_gif["exported"], json!(1), "{r_gif}");
        let out_gif = PathBuf::from(r_gif["files"][0].as_str().unwrap());
        let (g_frames, gw, gh, _) = macos_imageio_export::test_inspect_image(&out_gif)
            .expect("resized animated GIF must decode");
        assert_eq!(g_frames, 3, "animated GIF export must preserve all 3 frames");
        assert_eq!((gw, gh), (24, 12));

        // Transcode animated GIF -> animated PNG (APNG) -> must preserve all 3 frames!
        let r_apng = crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&loaded2),
            Some(
                json!({
                    "out_dir": out_dir.to_string_lossy(),
                    "ids": [&gif_id],
                    "format": "png",
                    "max_size": 24,
                    "force": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r_apng["exported"], json!(1), "{r_apng}");
        let out_apng = PathBuf::from(r_apng["files"][0].as_str().unwrap());
        let (p_frames, pw, ph, _) = macos_imageio_export::test_inspect_image(&out_apng)
            .expect("APNG export must decode");
        assert_eq!(p_frames, 3, "APNG export must preserve all 3 frames");
        assert_eq!((pw, ph), (24, 12));
    }

    let _ = fs::remove_dir_all(&base);
}

#[cfg(target_os = "macos")]
#[test]
fn macos_imageio_weak_symbol_lookup_handles_present_and_missing_symbols() {
    let present = macos_imageio_export::lookup_cfstring_symbol(c"kCGImagePropertyPixelWidth");
    assert!(
        present.is_some(),
        "existing ImageIO symbol kCGImagePropertyPixelWidth must resolve via dlsym"
    );
    let missing =
        macos_imageio_export::lookup_cfstring_symbol(c"kCGImage_TroveNonExistentWeakSymbol");
    assert!(
        missing.is_none(),
        "nonexistent ImageIO symbol must resolve cleanly to None"
    );
}

#[test]
fn v100_w3c_dtcg_tokens_export_palettes_typography_p3_vault_isolation_and_roundtrip() {
    let base = temp_dir("dtcg_tokens");
    let lib_dir = base.join("DesignSystem.trovelib");
    let out_dir = base.join("out");
    fs::create_dir_all(&out_dir).unwrap();

    assert_eq!(normalize_format("dtcg").unwrap(), "dtcg");
    assert_eq!(normalize_format("tokens").unwrap(), "dtcg");
    assert_eq!(normalize_format("tokens.json").unwrap(), "dtcg");
    assert_eq!(normalize_format("design-tokens").unwrap(), "dtcg");

    // Key sanitization enforces W3C DTCG Section 5.1 (no leading `$`, no `.`, `{`, `}`)
    assert_eq!(sanitize_dtcg_key("$brand.primary {2026}", "fallback"), "brand-primary-2026");

    let _store = trove_store::Store::create_managed(&lib_dir, "BrandSystem").unwrap();
    drop(_store);

    // 1. Bitmap asset with dominant palette
    let src_bmp = base.join("poster_hero.bmp");
    fs::write(&src_bmp, build_test_bmp(32, 32)).unwrap();
    let imp_bmp = crate::run_action(
        "import.files",
        &lib_dir,
        Some(json!({"paths": [src_bmp.to_string_lossy()]}).as_object().unwrap()),
        false,
    )
    .unwrap();
    let bmp_id = imp_bmp["ids"][0].as_str().unwrap().to_string();

    // 2. Virtual palette (with tricky DTCG-forbidden punctuation in swatch names), gradient & easing curve
    let pal = crate::run_action(
        "virtual.create",
        &lib_dir,
        Some(
            json!({
                "payload_kind": "palette",
                "name": "Brand.Colors {Core}",
                "body_json": {
                    "swatches": [
                        {"name": "$brand.primary", "hex": "#E63946", "ratio": 0.45},
                        {"name": "Surface {Dark}", "hex": "#1D3557", "ratio": 0.55}
                    ]
                }
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    let pal_id = pal["id"].as_str().unwrap().to_string();

    let grad = crate::run_action(
        "virtual.create",
        &lib_dir,
        Some(
            json!({
                "payload_kind": "gradient",
                "name": "Sunset Glow",
                "body_json": {
                    "stops": [
                        {"color": "#FF6B6B", "position": 0.0},
                        {"color": "#4ECDC4", "position": 1.0}
                    ]
                }
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    let grad_id = grad["id"].as_str().unwrap().to_string();

    let ease = crate::run_action(
        "virtual.create",
        &lib_dir,
        Some(
            json!({
                "payload_kind": "easing_curve",
                "name": "Spring Out",
                "body_json": {"points": [0.22, 1.0, 0.36, 1.0]}
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    let ease_id = ease["id"].as_str().unwrap().to_string();

    // 3. Typography/Font asset + Private Vault NO_MCP secret palette
    let font_id = "FONT000000001".to_string();
    let secret_pal = crate::run_action(
        "virtual.create",
        &lib_dir,
        Some(
            json!({
                "payload_kind": "palette",
                "name": "Vault Secret Palette",
                "body_json": {"colors": ["#FF00FF"]}
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    let secret_id = secret_pal["id"].as_str().unwrap().to_string();

    {
        let st = trove_store::Store::open_managed(&lib_dir).unwrap();
        let now = crate::atomic::now_ms();
        st.conn()
            .execute(
                "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, domain, representation, btime_ms, mtime_ms)
                     VALUES (?1, 'managed', 'media/fo/Inter-SemiBold.woff2', 'Inter SemiBold', 'woff2', 42000, ?2, 0, ?3, ?3)",
                (
                    &font_id,
                    trove_types::AssetDomain::Typography as u8 as i64,
                    now,
                ),
            )
            .unwrap();
        st.conn()
            .execute(
                "INSERT INTO asset_domain_meta (asset_id, font_family, font_subfamily, font_style_cls, font_license, font_axes_json, updated_at_ms)
                     VALUES (?1, 'Inter', 'SemiBold', 'sans-serif', 'OFL-1.1', ?2, ?3)",
                (
                    &font_id,
                    r#"[{"tag":"wght","min":100,"max":900}]"#,
                    now,
                ),
            )
            .unwrap();
        // Mark secret palette as NO_MCP (`ai_privacy = 2`)
        st.conn()
            .execute(
                "UPDATE assets SET ai_privacy = 2 WHERE id = ?1",
                [&secret_id],
            )
            .unwrap();
    }

    let loaded = Library::open(&lib_dir, None).unwrap();
    let all_ids = vec![
        bmp_id.clone(),
        pal_id.clone(),
        grad_id.clone(),
        ease_id.clone(),
        font_id.clone(),
        secret_id.clone(),
    ];

    // 4. Dry-run preview via `export.transform` format="dtcg"
    let preview = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": &all_ids,
                "format": "dtcg",
                "filename_template": "brand-system"
            })
            .as_object()
            .unwrap(),
        ),
        true,
    )
    .unwrap();
    let plines = preview["would_change"].as_array().unwrap();
    assert!(
        plines.iter().any(|l| l.as_str().unwrap_or("").contains("brand-system.tokens.json")),
        "preview must show .tokens.json target: {plines:?}"
    );

    // 5. Real export via `export.transform` format="dtcg" (Hex mode)
    let res = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&loaded),
        Some(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": &all_ids,
                "format": "dtcg",
                "filename_template": "brand-system",
                "force": true
            })
            .as_object()
            .unwrap(),
        ),
        false,
    )
    .unwrap();
    assert_eq!(res["exported"], json!(1), "{res}");
    let tok_path = PathBuf::from(res["files"][0].as_str().unwrap());
    assert!(
        tok_path.file_name().unwrap().to_str().unwrap().ends_with(".tokens.json"),
        "expected .tokens.json file: {tok_path:?}"
    );
    let raw_json = fs::read_to_string(&tok_path).unwrap();
    let doc: Value = serde_json::from_str(&raw_json).unwrap();
    let summary = parse_dtcg_tokens_summary(&doc).expect("exported DTCG JSON must validate");
    assert!(summary.color_tokens >= 3, "expected >=3 color tokens: {summary:?}");
    assert!(summary.color_hexes.iter().any(|h| h == "#E63946"));
    assert!(summary.color_hexes.iter().any(|h| h == "#1D3557"));
    assert_eq!(summary.font_family_tokens, 1);
    assert_eq!(summary.font_weight_tokens, 1);
    assert_eq!(summary.typography_tokens, 1);
    assert!(summary.font_families.iter().any(|f| f == "Inter"));
    assert_eq!(summary.gradient_tokens, 1);
    assert_eq!(summary.cubic_bezier_tokens, 1);

    // Verify typography composite fields match W3C DTCG spec
    let style_tok = &doc["typography"]["style"]["inter-semibold"];
    assert_eq!(style_tok["$type"], json!("typography"));
    assert_eq!(style_tok["$value"]["fontFamily"], json!(["Inter", "sans-serif"]));
    assert_eq!(style_tok["$value"]["fontWeight"], json!(600));
    assert_eq!(style_tok["$value"]["fontSize"]["unit"], json!("px"));
    assert_eq!(
        style_tok["$extensions"]["com.trove"]["license"],
        json!("OFL-1.1")
    );

    // Verify Display P3 + OKLCH extensions exist on color tokens
    let primary_tok = &doc["color"]["brand-colors-core"]["brand-primary"];
    assert_eq!(primary_tok["$type"], json!("color"));
    assert_eq!(primary_tok["$value"], json!("#E63946"));
    assert_eq!(
        primary_tok["$extensions"]["com.trove"]["displayP3"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    assert_eq!(
        primary_tok["$extensions"]["com.trove"]["oklch"]
            .as_array()
            .unwrap()
            .len(),
        3
    );

    // 6. Verify `DtcgColorFormat::ColorObject` + `color_profile: "p3"` + `mcp_context: true` Vault isolation!
    let p3_opts = DtcgExportOptions {
        out_dir: out_dir.clone(),
        ids: all_ids.clone(),
        filename: Some("brand-system".into()),
        include_palettes: true,
        include_typography: true,
        include_virtual_tokens: true,
        color_format: DtcgColorFormat::ColorObject,
        color_profile: "p3".into(),
        force: true,
    };
    let p3_res = execute_export_dtcg(&lib_dir, Some(&loaded), &p3_opts, true).unwrap();
    assert_eq!(p3_res["skipped"], json!(1), "NO_MCP vault item must be skipped");
    let p3_path = PathBuf::from(p3_res["files"][0].as_str().unwrap());
    // Must NOT overwrite existing `brand-system.tokens.json`!
    assert_ne!(p3_path, tok_path);
    assert!(tok_path.is_file() && p3_path.is_file());
    let p3_raw = fs::read_to_string(&p3_path).unwrap();
    assert!(
        !p3_raw.contains("#FF00FF") && !p3_raw.contains("Vault Secret"),
        "NO_MCP secret palette must NEVER leak into DTCG export"
    );
    let p3_doc: Value = serde_json::from_str(&p3_raw).unwrap();
    let p3_val = &p3_doc["color"]["brand-colors-core"]["brand-primary"]["$value"];
    assert_eq!(p3_val["colorSpace"], json!("display-p3"));
    assert_eq!(p3_val["hex"], json!("#E63946"));
    let p3_sum = parse_dtcg_tokens_summary(&p3_doc).unwrap();
    assert!(p3_sum.color_hexes.iter().any(|h| h == "#E63946"));

    // 7. Out-dir inside library MUST be refused
    let bad_opts = DtcgExportOptions {
        out_dir: lib_dir.join("media"),
        ..p3_opts
    };
    assert!(execute_export_dtcg(&lib_dir, Some(&loaded), &bad_opts, false).is_err());

    let _ = fs::remove_dir_all(&base);
}

#[test]
fn sparse_export_plan_matches_written_names_and_rejects_stale_requests() {
    let base = temp_dir("sparse_plan");
    let lib_dir = base.join("Plan.trovelib");
    let out_dir = base.join("out");
    fs::create_dir_all(&out_dir).unwrap();
    let _store = trove_store::Store::create_managed(&lib_dir, "Plan").unwrap();
    let paths = [base.join("first.bmp"), base.join("second.bmp")];
    for (i, path) in paths.iter().enumerate() {
        fs::write(path, build_test_bmp(2 + i as u32, 2)).unwrap();
    }
    let imported = crate::run_action(
        "import.files",
        &lib_dir,
        json!({"paths": paths}).as_object(),
        false,
    )
    .unwrap();
    let ids = imported["ids"].as_array().unwrap();
    let mut lib = Library::open(&lib_dir, None).unwrap();
    let a = ids[0].as_str().unwrap();
    let b = ids[1].as_str().unwrap();
    let index = lib.id_to_idx[a];
    let item = &mut lib.records[index];
    item.width = Some(33.98);
    item.height = Some(22.98);
    item.btime = Some(86_400_000);
    item.folders = vec!["vault".into()];
    item.exif = Some(Box::new(
        serde_json::from_value(json!({"camera":"A/B:C"})).unwrap(),
    ));
    let template = "{seq}_{date}_{camera}_{w}x{h}";
    let mut query = json!({
        "entries":[{"id": b, "sequence": 2}, {"id": a, "sequence": 103}],
        "template":template, "hidden":[], "format":"original",
        "preserveFolders":false, "revision":lib.rev
    });
    let plan: Value =
        serde_json::from_str(&export_plan_json(&lib, &query.to_string()).unwrap()).unwrap();
    assert_eq!(
        plan["rows"][a]["filenames"],
        json!(["103_19700102_A_B_C_33x22.bmp"])
    );
    assert!(plan["rows"][b]["stem"]
        .as_str()
        .unwrap()
        .starts_with("002_"));
    let mut params = json!({
        "out_dir":out_dir, "ids":[b,a], "format":"original", "filename_template":template,
        "sequence":[2,103], "force":true
    });
    let result = crate::run_action_with_lib(
        "export.transform",
        &lib_dir,
        Some(&lib),
        params.as_object(),
        false,
    )
    .unwrap();
    for id in [b, a] {
        let filename = plan["rows"][id]["filenames"][0].as_str().unwrap();
        assert!(out_dir.join(filename).is_file(), "{result}");
    }
    for invalid in [json!([1]), json!([0, 2]), json!([1, -2])] {
        params["sequence"] = invalid;
        assert!(crate::run_action_with_lib(
            "export.transform",
            &lib_dir,
            Some(&lib),
            params.as_object(),
            false
        )
        .is_err());
    }
    assert_eq!(fs::read_dir(&out_dir).unwrap().count(), 2);
    query["sampleLimit"] = json!(1);
    let sample: Value =
        serde_json::from_str(&export_plan_json(&lib, &query.to_string()).unwrap()).unwrap();
    assert_eq!(sample["rows"].as_object().unwrap().len(), 1);
    assert!(sample["rows"].get(b).is_some());
    assert_eq!(sample["formats"]["bmp"], 2);
    assert!(sample["bytes"].as_i64().unwrap() > 0);
    query["hidden"] = json!(["vault"]);
    let filtered: Value =
        serde_json::from_str(&export_plan_json(&lib, &query.to_string()).unwrap()).unwrap();
    assert_eq!(filtered["locked"], json!([a]));
    assert_eq!(filtered["formats"]["bmp"], 1);
    assert!(filtered["rows"].get(a).is_none());
    query["revision"] = json!(lib.rev + 1);
    assert_eq!(
        export_plan_json(&lib, &query.to_string()).unwrap_err(),
        "selection_changed"
    );
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn export_conflicts_uses_normalized_paths_and_reserves_whole_groups() {
    let base = temp_dir("group_conflicts");
    let root = base.join("out");
    fs::create_dir_all(&root).unwrap();
    let lib_dir = base.join("Plan.trovelib");
    let _store = trove_store::Store::create_managed(&lib_dir, "Plan").unwrap();
    let lib = Library::open(&lib_dir, None).unwrap();
    let existing = root.join("existing.bmp");
    let colliding = root.join("é.png");
    let free = root.join("later.xmp");
    fs::write(&existing, b"original").unwrap();
    let request = json!({
        "root": root, "overwrite":true,
        "groups": [
            [existing],
            [colliding],
            [free, root.join("e\u{301}.png")],
            [free],
            [root.join("x"), root.join("x")],
            [base.join("escaped.png")]
        ]
    });
    let issues: Value =
        serde_json::from_str(&export_conflicts_json(&lib, &request.to_string()).unwrap()).unwrap();
    assert_eq!(
        issues,
        json!([
            "existing",
            "clear",
            "duplicate",
            "clear",
            "duplicate",
            "invalid"
        ])
    );
    assert_eq!(fs::read(&existing).unwrap(), b"original");
    assert_eq!(fs::read_dir(&root).unwrap().count(), 1);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn delivery_compare_keeps_sparse_numbers_and_distinguishes_unavailable_assets() {
    let mut request = json!({
        "op":"compare",
        "previous":[
            {"id":"a","sequence":3,"signature":"old"},
            {"id":"b","sequence":1,"signature":"same"},
            {"id":"gone","sequence":2,"signature":"old"}
        ],
        "current":[
            {"id":"a","signature":"new"}, {"id":"c","signature":"third"},
            {"id":"b","signature":"same"}, {"id":"locked"}
        ]
    });
    let result: Value = serde_json::from_str(&customer_delivery_json(&request.to_string()).unwrap()).unwrap();
    assert_eq!(result[0]["state"], "modified");
    assert_eq!(result[0]["sequence"], 3);
    assert_eq!(result[1]["state"], "added");
    assert_eq!(result[1]["sequence"], 4);
    assert_eq!(result[2]["state"], "unchanged");
    assert_eq!(result[2]["sequence"], 1);
    assert_eq!(result[3]["state"], "unavailable");
    assert_eq!(result[4]["state"], "removed");
    assert_eq!(result[4]["sequence"], 2);
    request["current"][2]["id"] = json!("a");
    assert!(customer_delivery_json(&request.to_string()).is_err());
}

#[test]
fn delivery_failures_keep_numbers_without_exposing_unavailable_reasons() {
    let mut request = json!({
        "op":"compare",
        "previous":[{"id":"a","sequence":1,"signature":"unchanged"}],
        "failures":[
            {"id":"b","sequence":2,"reason":"missing"},
            {"id":"hidden","sequence":3,"reason":"cloud"},
            {"id":"gone","sequence":6,"reason":"output"}
        ],
        "current":[
            {"id":"new","signature":"added"}, {"id":"b","signature":"back"},
            {"id":"a","signature":"unchanged"}, {"id":"hidden"}
        ]
    });
    let compare = |q: &Value| customer_delivery_json(&q.to_string());
    let result: Value = serde_json::from_str(&compare(&request).unwrap()).unwrap();
    assert_eq!(result[0]["sequence"], 7);
    assert_eq!(result[1]["state"], "failed");
    assert_eq!(result[1]["sequence"], 2);
    assert_eq!(result[1]["reason"], "missing");
    assert_eq!(result[2]["state"], "unchanged");
    assert_eq!(result[3]["state"], "unavailable");
    assert!(result[3].get("reason").is_none());
    assert_eq!(result[4]["state"], "removed");
    assert_eq!(result[4]["sequence"], 6);
    assert!(result[4].get("reason").is_none());
    request["failures"][0]["sequence"] = json!(1);
    assert!(compare(&request).is_err());
    request["failures"][0]["sequence"] = json!(2);
    request["failures"][0]["id"] = json!("a");
    assert!(compare(&request).is_err());
    request["failures"][0]["id"] = json!("b");
    request["failures"][0]["reason"] = json!("/private/diagnostic");
    assert!(compare(&request).is_err());
}

#[test]
fn customer_review_only_accepts_sent_positions_and_preserves_local_conflicts() {
    let package = "abcdabcd-1234-1234-1234-123456789012";
    let mut page = json!({"op":"page","package":package,"count":3});
    let html: String = serde_json::from_str(&customer_delivery_json(&page.to_string()).unwrap()).unwrap();
    assert!(html.contains(package));
    assert!(!html.contains("https://"));
    assert!(!html.contains("__COUNT__"));
    page["package"] = json!("</script>");
    assert!(customer_delivery_json(&page.to_string()).is_err());
    let file = json!({
        "schema":"trove-review-1", "package":package, "choices":[
            {"number":3,"mark":2,"note":""},
            {"number":1,"mark":1,"note":" hello "},
            {"number":2,"mark":0,"note":"only a note"}
        ]
    });
    let response = |raw: &Value| customer_delivery_json(&json!({
        "op":"response","package":package,"raw":raw.to_string(),
        "sent":[{"id":"a","signature":"1"},{"id":"b","signature":"2"},{"id":"c","signature":"3"}],
        "current":[{"id":"a","signature":"1","mark":2},{"id":"b","signature":"2","mark":1}]
    }).to_string());
    let result: Value = serde_json::from_str(&response(&file).unwrap()).unwrap();
    assert_eq!(result[0]["state"], "conflict");
    assert_eq!(result[0]["note"], "hello");
    assert_eq!(result[1]["state"], "ready");
    assert_eq!(result[1]["mark"], 0);
    assert_eq!(result[2]["state"], "unavailable");
    for invalid in [
        json!({"number":1,"mark":0,"note":""}),
        json!({"number":0,"mark":1,"note":""}),
        json!({"number":4,"mark":1,"note":""}),
        json!({"number":3,"mark":7,"note":""}),
        json!({"number":3,"mark":1,"note":"","id":"other"}),
        json!({"number":3,"mark":1,"note":"a".repeat(1001)})
    ] {
        let mut bad = file.clone();
        bad["choices"][0] = invalid;
        assert!(response(&bad).is_err());
    }
    let mut different = file.clone();
    different["package"] = json!("different");
    assert!(response(&different).is_err());
}

#[test]
fn photography_supplement_changes_eight_and_appends_five_without_renumbering() {
    let prior = (1..=120)
        .map(|n| json!({"id":format!("a{n}"), "sequence":n, "signature":"original"}))
        .collect::<Vec<_>>();
    let current = (1..=125)
        .map(|n| json!({
            "id":format!("a{n}"),
            "signature": if n <= 8 { "changed" } else { "original" }
        }))
        .collect::<Vec<_>>();
    let request = json!({"op":"compare","previous":prior,"current":current});
    let result: Value = serde_json::from_str(&customer_delivery_json(&request.to_string()).unwrap()).unwrap();
    let rows = result.as_array().unwrap();
    let changed = rows.iter()
        .filter(|row| matches!(row["state"].as_str(), Some("added" | "modified")))
        .map(|row| row["sequence"].as_u64().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(changed, (1..=8).chain(121..=125).collect::<Vec<_>>());
    assert_eq!(rows.iter().filter(|row| row["state"] == "unchanged").count(), 112);
}
