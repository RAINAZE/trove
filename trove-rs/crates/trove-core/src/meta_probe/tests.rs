//! Unit tests for `meta_probe` (preserving 100% of original assertions).

use super::exif_tiff::{
    parse_apple_makernote_content_id, TAG_COLOR_SPACE, TAG_DATETIME, TAG_DATETIME_ORIGINAL,
    TAG_EXIF_IFD, TAG_EXPOSURE_TIME, TAG_FNUMBER, TAG_FOCAL_LENGTH, TAG_ISO, TAG_LENS_MODEL,
    TAG_MAKE, TAG_MODEL, TAG_OFFSET_TIME_ORIGINAL, TAG_ORIENTATION, TAG_REI,
};
use super::isobmff::CANON_CR3_MOOV_UUID;
use super::*;
use chrono::{TimeZone, Utc};
use crate::record::{
    MEDIA_FLAG_ANIMATED, MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_HDR, MEDIA_FLAG_RAW,
    MEDIA_FLAG_WIDE_GAMUT,
};
use crate::test_support::adler32;
use trove_types::taxonomy::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};

    /// Build a synthetic Little-Endian TIFF block containing IFD0 + ExifIFD + GPSIFD.
    fn build_synthetic_tiff_le() -> Vec<u8> {
        let mut buf = Vec::new();
        // Header: "II", 42, IFD0 offset = 8
        buf.extend_from_slice(b"II");
        buf.extend_from_slice(&42u16.to_le_bytes());
        buf.extend_from_slice(&8u32.to_le_bytes());

        // Plan offsets:
        // IFD0 at 8: 6 entries => 2 + 6*12 + 4 = 78 bytes -> ends at 86
        let ifd0_off = 8usize;
        let ifd0_entries = 6u16;
        let exif_ifd_off = ifd0_off + 2 + (ifd0_entries as usize) * 12 + 4; // 86
        // ExifIFD: 9 entries => 2 + 9*12 + 4 = 114 bytes -> ends at 200
        let exif_entries = 9u16;
        let data_start = exif_ifd_off + 2 + (exif_entries as usize) * 12 + 4; // 200

        let mut extra_data = Vec::new();
        let alloc_bytes = |extra: &mut Vec<u8>, bytes: &[u8]| -> u32 {
            let off = (data_start + extra.len()) as u32;
            extra.extend_from_slice(bytes);
            if extra.len() % 2 == 1 {
                extra.push(0);
            }
            off
        };

        let make_b = b"Sony\0";
        let model_b = b"ILCE-7M4\0";
        let lens_b = b"FE 35mm F1.4 GM\0";
        let dt_b = b"2026:05:10 14:30:00\0";
        let tz_b = b"+08:00\0";

        let make_off = alloc_bytes(&mut extra_data, make_b);
        let model_off = alloc_bytes(&mut extra_data, model_b);
        let lens_off = alloc_bytes(&mut extra_data, lens_b);
        let dt_off = alloc_bytes(&mut extra_data, dt_b);
        let tz_off = alloc_bytes(&mut extra_data, tz_b);

        // ExposureTime: 1 / 250
        let mut exp_b = Vec::new();
        exp_b.extend_from_slice(&1u32.to_le_bytes());
        exp_b.extend_from_slice(&250u32.to_le_bytes());
        let exp_off = alloc_bytes(&mut extra_data, &exp_b);

        // FNumber: 14 / 10 = 1.4
        let mut fn_b = Vec::new();
        fn_b.extend_from_slice(&14u32.to_le_bytes());
        fn_b.extend_from_slice(&10u32.to_le_bytes());
        let fn_off = alloc_bytes(&mut extra_data, &fn_b);

        // FocalLength: 35 / 1 = 35.0
        let mut fl_b = Vec::new();
        fl_b.extend_from_slice(&35u32.to_le_bytes());
        fl_b.extend_from_slice(&1u32.to_le_bytes());
        let fl_off = alloc_bytes(&mut extra_data, &fl_b);

        let push_entry = |b: &mut Vec<u8>, tag: u16, typ: u16, cnt: u32, val_or_off: u32| {
            b.extend_from_slice(&tag.to_le_bytes());
            b.extend_from_slice(&typ.to_le_bytes());
            b.extend_from_slice(&cnt.to_le_bytes());
            b.extend_from_slice(&val_or_off.to_le_bytes());
        };

        // Write IFD0
        buf.extend_from_slice(&ifd0_entries.to_le_bytes());
        push_entry(&mut buf, TAG_MAKE, 2, make_b.len() as u32, make_off);
        push_entry(&mut buf, TAG_MODEL, 2, model_b.len() as u32, model_off);
        push_entry(&mut buf, TAG_ORIENTATION, 3, 1, 6); // Orientation = 6 (90 deg CW)
        push_entry(&mut buf, TAG_DATETIME, 2, dt_b.len() as u32, dt_off);
        push_entry(&mut buf, TAG_EXIF_IFD, 4, 1, exif_ifd_off as u32);
        push_entry(&mut buf, 0x0100, 4, 1, 4000); // ImageWidth
        buf.extend_from_slice(&0u32.to_le_bytes()); // next IFD = 0

        assert_eq!(buf.len(), exif_ifd_off);

        // Write ExifIFD
        buf.extend_from_slice(&exif_entries.to_le_bytes());
        push_entry(&mut buf, TAG_EXPOSURE_TIME, 5, 1, exp_off);
        push_entry(&mut buf, TAG_FNUMBER, 5, 1, fn_off);
        push_entry(&mut buf, TAG_ISO, 3, 1, 800);
        push_entry(&mut buf, TAG_DATETIME_ORIGINAL, 2, dt_b.len() as u32, dt_off);
        push_entry(&mut buf, TAG_OFFSET_TIME_ORIGINAL, 2, tz_b.len() as u32, tz_off);
        push_entry(&mut buf, TAG_FOCAL_LENGTH, 5, 1, fl_off);
        push_entry(&mut buf, TAG_COLOR_SPACE, 3, 1, 1); // sRGB
        push_entry(&mut buf, TAG_LENS_MODEL, 2, lens_b.len() as u32, lens_off);
        push_entry(&mut buf, TAG_REI, 4, 1, 800);
        buf.extend_from_slice(&0u32.to_le_bytes());

        assert_eq!(buf.len(), data_start);
        buf.extend_from_slice(&extra_data);
        buf
    }

    fn build_synthetic_jpeg(tiff: &[u8]) -> Vec<u8> {
        let mut jpg = vec![0xFF, 0xD8]; // SOI
        let mut app1 = Vec::new();
        app1.extend_from_slice(b"Exif\0\0");
        app1.extend_from_slice(tiff);
        let seg_len = (app1.len() + 2) as u16;
        jpg.extend_from_slice(&[0xFF, 0xE1]);
        jpg.extend_from_slice(&seg_len.to_be_bytes());
        jpg.extend_from_slice(&app1);
        jpg.extend_from_slice(&[0xFF, 0xD9]); // EOI
        jpg
    }

    fn build_png_chunk(ctype: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(12 + payload.len());
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(ctype);
        out.extend_from_slice(payload);
        out.extend_from_slice(&[0u8; 4]); // CRC placeholder (not validated by reader)
        out
    }

    fn build_synthetic_png(chunks: &[(&[u8; 4], &[u8])]) -> Vec<u8> {
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        // Minimal 13-byte IHDR
        let mut ihdr = [0u8; 13];
        ihdr[3] = 1; // w=1
        ihdr[7] = 1; // h=1
        ihdr[8] = 8; // bit depth
        ihdr[9] = 2; // RGB
        png.extend_from_slice(&build_png_chunk(b"IHDR", &ihdr));
        for (ctype, payload) in chunks {
            png.extend_from_slice(&build_png_chunk(ctype, payload));
        }
        png.extend_from_slice(&build_png_chunk(b"IEND", &[]));
        png
    }

    /// Encode bytes as a valid RFC 1950 zlib stream using uncompressed DEFLATE stored blocks.
    fn zlib_compress_stored(data: &[u8]) -> Vec<u8> {
        let mut out = vec![0x78, 0x01]; // CMF=0x78, FLG=0x01 (checksum % 31 == 0)
        let mut offset = 0usize;
        loop {
            let chunk_len = (data.len() - offset).min(65535);
            let is_last = offset + chunk_len >= data.len();
            out.push(if is_last { 0x01 } else { 0x00 }); // BFINAL | BTYPE=00
            let len_u16 = chunk_len as u16;
            let nlen_u16 = !len_u16;
            out.extend_from_slice(&len_u16.to_le_bytes());
            out.extend_from_slice(&nlen_u16.to_le_bytes());
            out.extend_from_slice(&data[offset..offset + chunk_len]);
            offset += chunk_len;
            if is_last {
                break;
            }
        }
        let checksum = adler32(data);
        out.extend_from_slice(&checksum.to_be_bytes());
        out
    }

    fn build_box(typ: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + body.len());
        out.extend_from_slice(&((8 + body.len()) as u32).to_be_bytes());
        out.extend_from_slice(typ);
        out.extend_from_slice(body);
        out
    }

    /// Build a minimal ISOBMFF HEIC container with `ftyp`, `meta` (`iinf` + `iloc` + `idat` containing Exif item).
    fn build_synthetic_heic(tiff: &[u8]) -> Vec<u8> {
        let ftyp = build_box(b"ftyp", b"heic\x00\x00\x00\x00mif1heic");

        // infe v2: version=2(1) flags(3) item_id=2(2) prot=0(2) item_type="Exif"(4) name="\0"
        let mut infe_body = vec![2, 0, 0, 0, 0, 2, 0, 0];
        infe_body.extend_from_slice(b"Exif\0");
        let infe = build_box(b"infe", &infe_body);

        // iinf v0: version=0(1) flags(3) entry_count=1(2) + infe
        let mut iinf_body = vec![0, 0, 0, 0, 0, 1];
        iinf_body.extend_from_slice(&infe);
        let iinf = build_box(b"iinf", &iinf_body);

        // Exif item payload inside idat: 4B BE offset=6 + "Exif\0\0" + tiff
        let mut exif_item = 6u32.to_be_bytes().to_vec();
        exif_item.extend_from_slice(b"Exif\0\0");
        exif_item.extend_from_slice(tiff);
        let idat = build_box(b"idat", &exif_item);

        // iloc v1: version=1(1) flags(3) off_sz=4|len_sz=4(1) base=0|idx=0(1) item_count=1(2)
        // item_id=2(2) construction_method=1(idat)(2) dref=0(2) extent_count=1(2) off=0(4) len(4)
        let mut iloc_body = vec![1, 0, 0, 0, 0x44, 0x00, 0, 1];
        iloc_body.extend_from_slice(&2u16.to_be_bytes());
        iloc_body.extend_from_slice(&1u16.to_be_bytes()); // construction_method = 1 (idat)
        iloc_body.extend_from_slice(&0u16.to_be_bytes()); // data_reference_index
        iloc_body.extend_from_slice(&1u16.to_be_bytes()); // extent_count
        iloc_body.extend_from_slice(&0u32.to_be_bytes()); // extent_offset inside idat
        iloc_body.extend_from_slice(&(exif_item.len() as u32).to_be_bytes());
        let iloc = build_box(b"iloc", &iloc_body);

        let mut meta_body = vec![0, 0, 0, 0]; // FullBox version+flags
        meta_body.extend_from_slice(&iinf);
        meta_body.extend_from_slice(&iloc);
        meta_body.extend_from_slice(&idat);
        let meta = build_box(b"meta", &meta_body);

        let mut file = ftyp;
        file.extend_from_slice(&meta);
        file
    }

    #[test]
    fn probe_exif_tiff_jpeg_heic_and_png() {
        let tiff = build_synthetic_tiff_le();
        let assert_exif = |exif: ExifMeta| {
            assert_eq!(exif.camera.as_deref(), Some("Sony ILCE-7M4"));
            assert_eq!(exif.lens.as_deref(), Some("FE 35mm F1.4 GM"));
            assert_eq!(exif.iso, Some(800.0));
            assert!((exif.aperture.unwrap() - 1.4).abs() < 1e-6);
            assert!((exif.focal_length.unwrap() - 35.0).abs() < 1e-6);
            assert!((exif.shutter_sec.unwrap() - 0.004).abs() < 1e-6);
            assert_eq!(exif.orientation, Some(6));
            assert_eq!(exif.color_space.as_deref(), Some("sRGB"));
            // 2026-05-10 14:30:00 +08:00 == 2026-05-10 06:30:00 UTC
            let expected_ms = Utc
                .with_ymd_and_hms(2026, 5, 10, 6, 30, 0)
                .unwrap()
                .timestamp_millis();
            assert_eq!(exif.taken_at_ms, Some(expected_ms));
        };

        // 1. Direct TIFF
        assert_exif(probe_exif_bytes(&tiff).expect("tiff exif"));
        // 2. JPEG APP1
        let jpg = build_synthetic_jpeg(&tiff);
        assert_exif(probe_exif_bytes(&jpg).expect("jpeg exif"));
        // 3. HEIC ISOBMFF Exif item
        let heic = build_synthetic_heic(&tiff);
        assert_exif(probe_exif_bytes(&heic).expect("heic exif"));
        // 4. PNG eXIf chunk
        let png = build_synthetic_png(&[(b"eXIf", &tiff)]);
        assert_exif(probe_exif_bytes(&png).expect("png eXIf"));

        // 5. File-based JPEG & HEIC round-trip
        let tmp = std::env::temp_dir().join(format!("trove_meta_probe_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&tmp);
        let jpg_path = tmp.join("sample.jpg");
        let heic_path = tmp.join("sample.heic");
        std::fs::write(&jpg_path, &jpg).unwrap();
        std::fs::write(&heic_path, &heic).unwrap();
        assert_exif(probe_exif_file(&jpg_path).expect("jpeg file exif"));
        assert_exif(probe_exif_file(&heic_path).expect("heic file exif"));
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn probe_png_a1111_text_and_ztxt_and_itxt() {
        let params = "masterpiece, cinematic portrait <lora:film_grain:0.7>\nNegative prompt: blurry, lowres\nSteps: 28, Sampler: DPM++ 2M, Schedule type: Karras, CFG scale: 6.5, Seed: 987654321, Size: 896x1152, Model hash: deadbeef, Model: juggernautXL_v9, Lora hashes: \"detail_tweaker: a1b2c3\"";

        // tEXt chunk
        let mut text_payload = b"parameters\0".to_vec();
        text_payload.extend_from_slice(params.as_bytes());
        let png_text = build_synthetic_png(&[(b"tEXt", &text_payload)]);
        let ai = probe_ai_bytes(&png_text).expect("a1111 tEXt");
        assert_eq!(ai.generator.as_deref(), Some("a1111"));
        assert!(ai.prompt.contains("cinematic portrait"));
        assert_eq!(ai.negative_prompt, "blurry, lowres");
        assert_eq!(ai.steps, Some(28));
        assert_eq!(ai.sampler.as_deref(), Some("DPM++ 2M"));
        assert_eq!(ai.scheduler.as_deref(), Some("Karras"));
        assert_eq!(ai.cfg_scale, Some(6.5));
        assert_eq!(ai.seed.as_deref(), Some("987654321"));
        assert_eq!(ai.model_name.as_deref(), Some("juggernautXL_v9"));
        assert_eq!(ai.model_hash.as_deref(), Some("deadbeef"));
        assert!(ai.loras.contains(&"detail_tweaker".to_string()));
        assert!(ai.loras.contains(&"film_grain".to_string()));

        // zTXt chunk (compressed with zlib)
        let mut ztxt_payload = b"parameters\0\x00".to_vec();
        ztxt_payload.extend_from_slice(&zlib_compress_stored(params.as_bytes()));
        let png_ztxt = build_synthetic_png(&[(b"zTXt", &ztxt_payload)]);
        let ai_z = probe_ai_bytes(&png_ztxt).expect("a1111 zTXt");
        assert_eq!(ai_z.model_name.as_deref(), Some("juggernautXL_v9"));
        assert_eq!(ai_z.steps, Some(28));

        // Compressed iTXt chunk (UTF-8 Chinese prompt)
        let cn_params = "水墨山水画，精致光影\nNegative prompt: 模糊\nSteps: 20, Sampler: Euler, CFG scale: 3.5, Seed: 42, Model: flux1-dev, Distilled CFG Scale: 3.5";
        let mut itxt_payload = b"parameters\0".to_vec();
        itxt_payload.push(1); // compression_flag = 1
        itxt_payload.push(0); // compression_method = 0 (zlib)
        itxt_payload.extend_from_slice(b"zh\0\0"); // lang \0 translated \0
        itxt_payload.extend_from_slice(&zlib_compress_stored(cn_params.as_bytes()));
        let png_itxt = build_synthetic_png(&[(b"iTXt", &itxt_payload)]);
        let ai_i = probe_ai_bytes(&png_itxt).expect("flux compressed iTXt");
        assert_eq!(ai_i.generator.as_deref(), Some("flux"));
        assert_eq!(ai_i.prompt, "水墨山水画，精致光影");
        assert_eq!(ai_i.negative_prompt, "模糊");
        assert_eq!(ai_i.steps, Some(20));
    }

    #[test]
    fn probe_png_comfyui_and_novelai() {
        let comfy_prompt = r#"{
            "3": {"class_type": "KSampler", "inputs": {"seed": 11223344, "steps": 30, "cfg": 7.0, "sampler_name": "euler_ancestral", "scheduler": "normal", "positive": ["6", 0], "negative": ["7", 0], "model": ["4", 0]}},
            "4": {"class_type": "CheckpointLoaderSimple", "inputs": {"ckpt_name": "dreamshaper_8.safetensors"}},
            "5": {"class_type": "LoraLoader", "inputs": {"lora_name": "add_detail.safetensors"}},
            "6": {"class_type": "CLIPTextEncode", "inputs": {"text": "neon cyberpunk alley, rain reflections"}},
            "7": {"class_type": "CLIPTextEncode", "inputs": {"text": "watermark, text"}}
        }"#;
        let comfy_wf = r#"{"last_node_id": 7, "nodes": []}"#;
        let mut p_chunk = b"prompt\0".to_vec();
        p_chunk.extend_from_slice(comfy_prompt.as_bytes());
        let mut w_chunk = b"workflow\0".to_vec();
        w_chunk.extend_from_slice(comfy_wf.as_bytes());
        let png_comfy = build_synthetic_png(&[(b"tEXt", &p_chunk), (b"tEXt", &w_chunk)]);

        let ai = probe_ai_bytes(&png_comfy).expect("comfyui png");
        assert_eq!(ai.generator.as_deref(), Some("comfyui"));
        assert_eq!(ai.prompt, "neon cyberpunk alley, rain reflections");
        assert_eq!(ai.negative_prompt, "watermark, text");
        assert_eq!(ai.model_name.as_deref(), Some("dreamshaper_8.safetensors"));
        assert_eq!(ai.sampler.as_deref(), Some("euler_ancestral"));
        assert_eq!(ai.scheduler.as_deref(), Some("normal"));
        assert_eq!(ai.seed.as_deref(), Some("11223344"));
        assert_eq!(ai.steps, Some(30));
        assert_eq!(ai.cfg_scale, Some(7.0));
        assert_eq!(ai.loras, vec!["add_detail.safetensors".to_string()]);
        assert_eq!(ai.workflow_json.as_deref(), Some(comfy_wf));

        // NovelAI
        let nai_comment = r#"{"prompt":"1girl, sunset beach","uc":"bad hands","steps":28,"sampler":"k_euler_ancestral","seed":555,"scale":5.5,"noise_schedule":"native"}"#;
        let sw = b"Software\0NovelAI";
        let src = b"Source\0NovelAI Diffusion V3";
        let mut cm = b"Comment\0".to_vec();
        cm.extend_from_slice(nai_comment.as_bytes());
        let png_nai = build_synthetic_png(&[(b"tEXt", sw), (b"tEXt", src), (b"tEXt", &cm)]);
        let nai = probe_ai_bytes(&png_nai).expect("novelai png");
        assert_eq!(nai.generator.as_deref(), Some("novelai"));
        assert_eq!(nai.prompt, "1girl, sunset beach");
        assert_eq!(nai.negative_prompt, "bad hands");
        assert_eq!(nai.model_name.as_deref(), Some("NovelAI Diffusion V3"));
        assert_eq!(nai.steps, Some(28));
        assert_eq!(nai.cfg_scale, Some(5.5));
        assert_eq!(nai.seed.as_deref(), Some("555"));
    }

    #[test]
    fn inflate_stored_fixed_and_dynamic_huffman_zlib_vectors() {
        // 1. Stored block (BTYPE=00)
        let sample = b"hello trove metadata probe 12345 hello trove metadata probe 12345";
        let stored = zlib_compress_stored(sample);
        let decoded = inflate_zlib(&stored, 4096).expect("stored inflate");
        assert_eq!(decoded, sample);

        // 2. Fixed Huffman DEFLATE block (BTYPE=01) decoding "AAAA" via LZ77 back-reference
        let fixed_a = {
            let mut bits: Vec<u8> = Vec::new();
            let push_lsb = |v: &mut Vec<u8>, val: u32, n: u8| {
                for i in 0..n {
                    v.push(((val >> i) & 1) as u8);
                }
            };
            let push_msb = |v: &mut Vec<u8>, val: u32, n: u8| {
                for i in (0..n).rev() {
                    v.push(((val >> i) & 1) as u8);
                }
            };
            push_lsb(&mut bits, 1, 1); // BFINAL=1
            push_lsb(&mut bits, 1, 2); // BTYPE=01 (fixed)
            push_msb(&mut bits, 0x30 + 65, 8); // 'A'
            push_msb(&mut bits, 1, 7); // length 3 (sym 257)
            push_msb(&mut bits, 0, 5); // dist 1 (sym 0)
            push_msb(&mut bits, 0, 7); // EOB (sym 256)

            let mut out = vec![0x78, 0x01];
            for chunk in bits.chunks(8) {
                let mut byte = 0u8;
                for (i, &b) in chunk.iter().enumerate() {
                    byte |= b << i;
                }
                out.push(byte);
            }
            out.extend_from_slice(&adler32(b"AAAA").to_be_bytes());
            out
        };
        let dec2 = inflate_zlib(&fixed_a, 1024).expect("fixed huffman inflate");
        assert_eq!(dec2, b"AAAA");

        // 3. Dynamic Huffman DEFLATE block (BTYPE=10) produced by Python standard zlib level 9
        let dyn_zlib: &[u8] = &[
            0x78, 0xda, 0x7d, 0x90, 0x41, 0x4e, 0xc4, 0x30, 0x0c, 0x45, 0xaf, 0xe2, 0xfd, 0x64,
            0x90, 0xe8, 0x80, 0x40, 0xd9, 0x82, 0x60, 0x01, 0x45, 0x48, 0x1c, 0xa0, 0x72, 0x13,
            0xb7, 0x63, 0x70, 0x93, 0xe0, 0xb8, 0x1d, 0xe6, 0xf6, 0x44, 0x62, 0xc3, 0x02, 0x21,
            0x6f, 0xac, 0xef, 0xf7, 0x6d, 0xeb, 0x2f, 0x58, 0x8d, 0xb4, 0x30, 0x05, 0x72, 0x30,
            0x52, 0x35, 0xf8, 0x5c, 0x51, 0xd8, 0xce, 0x0e, 0x02, 0x27, 0x5a, 0xd0, 0x38, 0x80,
            0xf0, 0x7c, 0x34, 0x4e, 0xb3, 0x83, 0x55, 0x4c, 0x11, 0x22, 0x19, 0xb2, 0x50, 0x04,
            0xd4, 0x70, 0x64, 0xa3, 0x60, 0xab, 0x36, 0xfb, 0x0b, 0xcd, 0x0d, 0xdf, 0x08, 0x8a,
            0xe6, 0xa5, 0x98, 0x87, 0x51, 0x56, 0xd5, 0xb6, 0x49, 0xf2, 0x49, 0xa9, 0x3a, 0x38,
            0x61, 0xbb, 0xb5, 0xa0, 0x7e, 0x38, 0x78, 0x2f, 0x34, 0x37, 0xbb, 0xf1, 0x84, 0xc1,
            0xda, 0xe8, 0xcd, 0xa8, 0x54, 0x0f, 0x87, 0xae, 0xb5, 0xb8, 0x14, 0x21, 0xf5, 0x70,
            0xff, 0xda, 0xef, 0x76, 0xd0, 0xf5, 0xf0, 0x84, 0xaa, 0xd8, 0xa0, 0xbb, 0x87, 0x47,
            0xa8, 0x01, 0x85, 0x3c, 0xdc, 0x5c, 0x5c, 0x37, 0x92, 0x28, 0x7a, 0xb8, 0xea, 0x7e,
            0xca, 0x41, 0x9f, 0x23, 0x89, 0x87, 0x49, 0xd6, 0xaf, 0xcb, 0x7d, 0xa4, 0x6d, 0x3f,
            0x95, 0x5b, 0x07, 0xcf, 0x59, 0xb1, 0x89, 0x2c, 0xcb, 0x30, 0x2b, 0x72, 0x1a, 0xb6,
            0x86, 0xfe, 0xfa, 0x1c, 0x65, 0xa8, 0x76, 0x16, 0x1a, 0xb6, 0x43, 0xd3, 0x63, 0x64,
            0xe3, 0x9c, 0x50, 0x20, 0x65, 0xa3, 0x0a, 0x38, 0xe6, 0xd5, 0xfe, 0xc8, 0x02, 0x30,
            0xc5, 0xff, 0xe2, 0xf8, 0x06, 0xdd, 0x67, 0x79, 0x23,
        ];
        let dec3 = inflate_zlib(dyn_zlib, 4096).expect("dynamic huffman inflate");
        let want3 = b"masterpiece, best quality, cinematic lighting, ultra detailed architecture, Negative prompt: blurry, lowres, watermark, jpeg artifacts, Steps: 32, Sampler: DPM++ 2M Karras, CFG scale: 7.5, Seed: 42424242, Model: flux1-dev-fp8, Lora: film_grain_v2, architectural_style_v3, additional notes about cinematic lighting and ultra detailed architecture";
        assert_eq!(dec3.as_slice(), want3.as_slice());

        // Also test dynamic Huffman zlib inside a real PNG zTXt chunk!
        let mut ztxt_dyn = b"parameters\0\x00".to_vec();
        ztxt_dyn.extend_from_slice(dyn_zlib);
        let png_dyn = build_synthetic_png(&[(b"zTXt", &ztxt_dyn)]);
        let ai_dyn = probe_ai_bytes(&png_dyn).expect("dynamic zTXt parse");
        assert_eq!(ai_dyn.steps, Some(32));
        assert_eq!(ai_dyn.seed.as_deref(), Some("42424242"));
        assert_eq!(ai_dyn.model_name.as_deref(), Some("flux1-dev-fp8"));
    }

    #[test]
    fn v080_universal_probe_rgthree_midjourney_drawthings_raw_hdr_anim_audio_font_3d() {
        // 1. ComfyUI Power Lora Loader (rgthree)
        let rgthree = r#"{
            "1": {"class_type": "Power Lora Loader (rgthree)", "inputs": {
                "lora_1": {"on": true, "lora": "style_anime.safetensors", "strength": 0.75},
                "lora_2": {"on": false, "lora": "disabled_lora.safetensors", "strength": 1.0},
                "lora_3": {"on": true, "lora": "lighting_fix.safetensors", "strength": 0.5}
            }},
            "2": {"class_type": "KSampler", "inputs": {"seed": 99, "steps": 24, "cfg": 6.0, "sampler_name": "euler", "positive": ["3", 0]}},
            "3": {"class_type": "CLIPTextEncode", "inputs": {"text": "floating temple"}}
        }"#;
        let ai_rg = parse_comfyui_prompt_json(rgthree, None).expect("rgthree comfy");
        assert_eq!(
            ai_rg.loras,
            vec!["style_anime.safetensors:0.75".to_string(), "lighting_fix.safetensors:0.5".to_string()]
        );

        // 2. Midjourney full flag parsing
        let mj = parse_midjourney_prompt("celestial library --v 6.1 --ar 16:9 --sref 998877 --cref https://ex/c.png --no text, watermark --seed 12345 Job ID: abc-123").unwrap();
        assert_eq!(mj.generator.as_deref(), Some("midjourney"));
        assert_eq!(mj.prompt, "celestial library");
        assert_eq!(mj.model_name.as_deref(), Some("Midjourney v6.1"));
        assert_eq!(mj.negative_prompt, "text, watermark");
        assert_eq!(mj.seed.as_deref(), Some("12345"));
        assert!(mj.loras.iter().any(|s| s == "sref:998877"));

        // 3. Draw Things + InvokeAI + SwarmUI via parse_ai_from_any_text
        let dt = parse_ai_from_any_text(r#"{"c":"alpine cabin","uc":"fog","model":"juggernaut","sampler":"DPM++ 2M","steps":25,"scale":5.0,"seed":777,"v2":{"loras":[{"file":"film.ckpt","weight":0.6}]}}"#).unwrap();
        assert_eq!(dt.generator.as_deref(), Some("draw_things"));
        assert_eq!(dt.prompt, "alpine cabin");
        assert_eq!(dt.loras, vec!["film.ckpt:0.6".to_string()]);

        let inv = parse_ai_from_any_text(r#"{"positive_prompt":"glass sphere","negative_prompt":"noise","model":{"name":"sdxl-base"},"scheduler":"euler","steps":20,"cfg_scale":7.0,"seed":88}"#).unwrap();
        assert_eq!(inv.generator.as_deref(), Some("invokeai"));
        assert_eq!(inv.model_name.as_deref(), Some("sdxl-base"));

        let sui = parse_ai_from_any_text(r#"{"sui_image_params":{"prompt":"neon fox","negativeprompt":"blur","model":"flux-dev","steps":18,"cfgscale":3.5,"seed":555,"loras":["glow"],"loraweights":[0.8]}}"#).unwrap();
        assert_eq!(sui.generator.as_deref(), Some("swarmui"));
        assert_eq!(sui.loras, vec!["glow:0.8".to_string()]);

        // 4. APNG acTL + cICP HDR PQ + Display P3 + C2PA caBX
        let actl = [0, 0, 0, 12, 0, 0, 0, 0]; // 12 frames
        let cicp = [12u8, 16u8, 0, 1]; // Display P3 primaries (12), PQ transfer (16)
        let png_hdr_anim = build_synthetic_png(&[(b"acTL", &actl), (b"cICP", &cicp), (b"caBX", b"c2pa")]);
        let pr_png = probe_bytes(&png_hdr_anim);
        assert_eq!(pr_png.frame_count, 12);
        assert_ne!(pr_png.media_flags & MEDIA_FLAG_ANIMATED, 0);
        assert_ne!(pr_png.media_flags & MEDIA_FLAG_HDR, 0);
        assert_ne!(pr_png.media_flags & MEDIA_FLAG_WIDE_GAMUT, 0);
        assert_eq!(pr_png.color_profile.as_deref(), Some("Display P3"));
        assert!(pr_png.has_c2pa);

        // 5. WebP ANIM + 3×ANMF + VP8X alpha
        let mut webp = b"RIFF\x00\x00\x00\x00WEBP".to_vec();
        webp.extend_from_slice(b"VP8X");
        webp.extend_from_slice(&10u32.to_le_bytes());
        webp.extend_from_slice(&[0x12, 0, 0, 0, 1, 0, 0, 1, 0, 0]);
        webp.extend_from_slice(b"ANIM");
        webp.extend_from_slice(&6u32.to_le_bytes());
        webp.extend_from_slice(&[0; 6]);
        for _ in 0..3 {
            webp.extend_from_slice(b"ANMF");
            webp.extend_from_slice(&4u32.to_le_bytes());
            webp.extend_from_slice(&[0; 4]);
        }
        let pr_webp = probe_bytes(&webp);
        assert_eq!(pr_webp.frame_count, 3);
        assert_ne!(pr_webp.media_flags & MEDIA_FLAG_ANIMATED, 0);
        assert_ne!(pr_webp.media_flags & MEDIA_FLAG_HAS_ALPHA, 0);

        // 6. Fuji RAF embedded JPEG EXIF + preview offset
        let tiff = build_synthetic_tiff_le();
        let jpg = build_synthetic_jpeg(&tiff);
        let mut raf = vec![0u8; 160];
        raf[0..16].copy_from_slice(b"FUJIFILMCCD-RAW ");
        let joff = raf.len() as u32;
        raf[84..88].copy_from_slice(&joff.to_be_bytes());
        raf[88..92].copy_from_slice(&(jpg.len() as u32).to_be_bytes());
        raf.extend_from_slice(&jpg);
        let pr_raf = probe_bytes(&raf);
        assert_ne!(pr_raf.media_flags & MEDIA_FLAG_RAW, 0);
        assert_eq!(pr_raf.raw_preview_offset, Some(160));
        assert_eq!(pr_raf.raw_preview_len, Some(jpg.len() as u64));
        assert_eq!(pr_raf.exif.as_ref().and_then(|e| e.camera.as_deref()), Some("Sony ILCE-7M4"));

        // 7. Olympus ORF ("IIRO")
        let mut orf = tiff.clone();
        orf[2..4].copy_from_slice(b"RO");
        let pr_orf = probe_bytes(&orf);
        assert_ne!(pr_orf.media_flags & MEDIA_FLAG_RAW, 0);
        assert_eq!(pr_orf.exif.as_ref().and_then(|e| e.camera.as_deref()), Some("Sony ILCE-7M4"));

        // 8. Canon CR3 ("crx " + moov -> Canon UUID -> CMT1 TIFF)
        let ftyp_cr3 = build_box(b"ftyp", b"crx \x00\x00\x00\x01crx isom");
        let mut uuid_body = CANON_CR3_MOOV_UUID.to_vec();
        uuid_body.extend_from_slice(&build_box(b"CMT1", &tiff));
        let moov_cr3 = build_box(b"moov", &build_box(b"uuid", &uuid_body));
        let mut cr3 = ftyp_cr3;
        cr3.extend_from_slice(&moov_cr3);
        let pr_cr3 = probe_bytes(&cr3);
        assert_ne!(pr_cr3.media_flags & MEDIA_FLAG_RAW, 0);
        assert_eq!(pr_cr3.exif.as_ref().and_then(|e| e.camera.as_deref()), Some("Sony ILCE-7M4"));

        // 9. GLB 3D probe
        let gltf_json = br#"{"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],"accessors":[{"count":36}],"materials":[{}],"animations":[{}]}"#;
        let mut glb = b"glTF".to_vec();
        glb.extend_from_slice(&2u32.to_le_bytes());
        glb.extend_from_slice(&((20 + gltf_json.len()) as u32).to_le_bytes());
        glb.extend_from_slice(&(gltf_json.len() as u32).to_le_bytes());
        glb.extend_from_slice(&0x4E4F_534Au32.to_le_bytes());
        glb.extend_from_slice(gltf_json);
        let pr_glb = probe_bytes(&glb);
        let m3d = pr_glb.model3d.expect("glb probe");
        assert_eq!(m3d.format, "glb");
        assert_eq!(m3d.meshes, 1);
        assert_eq!(m3d.triangles, 12);
        assert!(m3d.has_animations);

        // 10. WAV audio probe + waveform peaks
        let mut wav = b"RIFF\x00\x00\x00\x00WAVE".to_vec();
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
        wav.extend_from_slice(&1u16.to_le_bytes()); // mono
        wav.extend_from_slice(&44100u32.to_le_bytes()); // 44.1kHz
        wav.extend_from_slice(&88200u32.to_le_bytes()); // byte rate
        wav.extend_from_slice(&2u16.to_le_bytes()); // block align
        wav.extend_from_slice(&16u16.to_le_bytes()); // 16-bit
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&88200u32.to_le_bytes()); // 1.0 sec
        for i in 0..512i16 {
            wav.extend_from_slice(&(i.wrapping_mul(50)).to_le_bytes());
        }
        let pr_wav = probe_bytes(&wav);
        let au = pr_wav.audio.expect("wav probe");
        assert_eq!(au.codec, "wav");
        assert!((au.duration_sec.unwrap() - 1.0).abs() < 1e-6);
        assert_eq!(au.waveform_peaks.len(), 144);
    }

    /// Helper: build a valid stored-mode ZIP archive in memory for Procreate/Sketch/Krita tests.
    fn build_stored_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        for (name, data) in entries {
            let lfh_off = out.len() as u32;
            let crc = crc32fast::hash(data);
            let nb = name.as_bytes();
            // Local file header
            out.extend_from_slice(b"PK\x03\x04");
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes()); // stored
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(nb);
            out.extend_from_slice(data);
            // Central directory entry
            cd.extend_from_slice(b"PK\x01\x02");
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&lfh_off.to_le_bytes());
            cd.extend_from_slice(nb);
        }
        let cd_off = out.len() as u32;
        let cd_sz = cd.len() as u32;
        out.extend_from_slice(&cd);
        out.extend_from_slice(b"PK\x05\x06");
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&cd_sz.to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    /// Build a minimal valid `bplist00` NSKeyedArchiver archive for Procreate `Document.archive`.
    fn build_procreate_bplist(size_str: &str, layer_count: usize) -> Vec<u8> {
        let mut buf = b"bplist00".to_vec();
        let mut offsets: Vec<u16> = Vec::new();
        let mut push_obj = |b: &mut Vec<u8>, bytes: &[u8]| -> u8 {
            let idx = offsets.len() as u8;
            offsets.push(b.len() as u16);
            b.extend_from_slice(bytes);
            idx
        };
        let encode_ascii = |s: &str| -> Vec<u8> {
            let mut v = Vec::new();
            if s.len() < 15 {
                v.push(0x50 | (s.len() as u8));
            } else {
                v.push(0x5F);
                v.push(0x10);
                v.push(s.len() as u8);
            }
            v.extend_from_slice(s.as_bytes());
            v
        };
        // Pre-plan indices:
        // 0: top dict { "$top" -> 1, "$objects" -> 2 }
        // 1: $top dict { "root" -> UID(1) }
        // 2: $objects array [ "$null", root_dict, size_str, layers_dict ]
        let k_top = 3u8;
        let k_objs = 4u8;
        let k_root = 5u8;
        let v_uid1 = 6u8;
        let v_null = 7u8;
        let v_root_dict = 8u8;
        let v_size_str = 9u8;
        let v_layers_dict = 10u8;
        let k_size = 11u8;
        let k_layers = 12u8;
        let v_uid2 = 13u8;
        let v_uid3 = 14u8;
        let k_ns_objs = 15u8;
        let v_layers_arr = 16u8;

        // 0: top dict (2 entries)
        push_obj(&mut buf, &[0xD2, k_top, k_objs, 1, 2]);
        // 1: $top dict (1 entry)
        push_obj(&mut buf, &[0xD1, k_root, v_uid1]);
        // 2: $objects array (4 entries: 0=$null, 1=root_dict, 2=size_str, 3=layers_dict)
        push_obj(&mut buf, &[0xA4, v_null, v_root_dict, v_size_str, v_layers_dict]);
        // 3..6
        push_obj(&mut buf, &encode_ascii("$top"));
        push_obj(&mut buf, &encode_ascii("$objects"));
        push_obj(&mut buf, &encode_ascii("root"));
        push_obj(&mut buf, &[0x80, 1]); // UID(1)
        // 7: "$null"
        push_obj(&mut buf, &encode_ascii("$null"));
        // 8: root dict { "size" -> UID(2), "layers" -> UID(3) }
        push_obj(&mut buf, &[0xD2, k_size, k_layers, v_uid2, v_uid3]);
        // 9: size string
        push_obj(&mut buf, &encode_ascii(size_str));
        // 10: layers dict { "NS.objects" -> v_layers_arr }
        push_obj(&mut buf, &[0xD1, k_ns_objs, v_layers_arr]);
        // 11..15
        push_obj(&mut buf, &encode_ascii("size"));
        push_obj(&mut buf, &encode_ascii("layers"));
        push_obj(&mut buf, &[0x80, 2]); // UID(2)
        push_obj(&mut buf, &[0x80, 3]); // UID(3)
        push_obj(&mut buf, &encode_ascii("NS.objects"));
        // 16: layers array of `layer_count` null entries
        let mut larr = vec![0xA0 | (layer_count as u8)];
        for _ in 0..layer_count {
            larr.push(v_null);
        }
        push_obj(&mut buf, &larr);

        let offset_table_off = buf.len() as u64;
        for o in &offsets {
            buf.extend_from_slice(&o.to_be_bytes());
        }
        // 32-byte trailer
        buf.extend_from_slice(&[0u8; 6]);
        buf.push(2); // offset_int_size = 2
        buf.push(1); // object_ref_size = 1
        buf.extend_from_slice(&(offsets.len() as u64).to_be_bytes());
        buf.extend_from_slice(&0u64.to_be_bytes()); // top_object = 0
        buf.extend_from_slice(&offset_table_off.to_be_bytes());
        buf
    }

    /// Build a synthetic SFNT (TTF/OTF) or WOFF 1.0 font with `name`, `OS/2`, `cmap` (Fmt 4 & 12), and `fvar`.
    fn build_synthetic_font(
        family_en_16: &str,
        family_zh_16: Option<&str>,
        legacy_family_1: &str,
        subfamily: &str,
        license_13: &str,
        weight: u16,
        italic: bool,
        panose: [u8; 10],
        cmap_codepoints: &[u32],
        variable_wght: bool,
        as_woff1: bool,
    ) -> Vec<u8> {
        let utf16be = |s: &str| -> Vec<u8> {
            let mut b = Vec::new();
            for u in s.encode_utf16() {
                b.extend_from_slice(&u.to_be_bytes());
            }
            b
        };
        // 1. `name` table
        let mut records: Vec<(u16, u16, u16, u16, Vec<u8>)> = vec![
            (3, 1, 0x0409, 1, utf16be(legacy_family_1)),
            (3, 1, 0x0409, 2, utf16be(subfamily)),
            (3, 1, 0x0409, 16, utf16be(family_en_16)),
            (3, 1, 0x0409, 17, utf16be(subfamily)),
            (3, 1, 0x0409, 13, utf16be(license_13)),
        ];
        if let Some(zh) = family_zh_16 {
            records.push((3, 1, 0x0804, 16, utf16be(zh)));
        }
        let mut name_tbl = Vec::new();
        let str_off = (6 + records.len() * 12) as u16;
        name_tbl.extend_from_slice(&0u16.to_be_bytes());
        name_tbl.extend_from_slice(&(records.len() as u16).to_be_bytes());
        name_tbl.extend_from_slice(&str_off.to_be_bytes());
        let mut str_blob = Vec::new();
        for (pid, eid, lid, nid, bytes) in &records {
            let off = str_blob.len() as u16;
            str_blob.extend_from_slice(bytes);
            name_tbl.extend_from_slice(&pid.to_be_bytes());
            name_tbl.extend_from_slice(&eid.to_be_bytes());
            name_tbl.extend_from_slice(&lid.to_be_bytes());
            name_tbl.extend_from_slice(&nid.to_be_bytes());
            name_tbl.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
            name_tbl.extend_from_slice(&off.to_be_bytes());
        }
        name_tbl.extend_from_slice(&str_blob);

        // 2. `OS/2` table (68 bytes)
        let mut os2_tbl = vec![0u8; 68];
        os2_tbl[4..6].copy_from_slice(&weight.to_be_bytes());
        os2_tbl[32..42].copy_from_slice(&panose);
        let fs_sel: u16 = if italic { 0x0001 } else { 0x0040 };
        os2_tbl[62..64].copy_from_slice(&fs_sel.to_be_bytes());

        // 3. `cmap` table with Format 12 subtable mapping every requested codepoint to glyph_id >= 1
        let mut sorted_cps = cmap_codepoints.to_vec();
        sorted_cps.sort_unstable();
        sorted_cps.dedup();
        let mut fmt12 = Vec::new();
        fmt12.extend_from_slice(&12u16.to_be_bytes()); // format
        fmt12.extend_from_slice(&0u16.to_be_bytes()); // reserved
        let f12_len = (16 + sorted_cps.len() * 12) as u32;
        fmt12.extend_from_slice(&f12_len.to_be_bytes());
        fmt12.extend_from_slice(&0u32.to_be_bytes()); // language
        fmt12.extend_from_slice(&(sorted_cps.len() as u32).to_be_bytes());
        for (i, &cp) in sorted_cps.iter().enumerate() {
            fmt12.extend_from_slice(&cp.to_be_bytes());
            fmt12.extend_from_slice(&cp.to_be_bytes());
            fmt12.extend_from_slice(&((i as u32) + 1).to_be_bytes());
        }
        let mut cmap_tbl = Vec::new();
        cmap_tbl.extend_from_slice(&0u16.to_be_bytes()); // version
        cmap_tbl.extend_from_slice(&1u16.to_be_bytes()); // numTables
        cmap_tbl.extend_from_slice(&3u16.to_be_bytes()); // platformID=3
        cmap_tbl.extend_from_slice(&10u16.to_be_bytes()); // encodingID=10 (UCS-4)
        cmap_tbl.extend_from_slice(&12u32.to_be_bytes()); // subtable offset
        cmap_tbl.extend_from_slice(&fmt12);

        let mut tables: Vec<([u8; 4], Vec<u8>)> = vec![
            (*b"OS/2", os2_tbl),
            (*b"cmap", cmap_tbl),
            (*b"name", name_tbl),
        ];

        // 4. Optional `fvar` table with `wght` (100..400..900)
        if variable_wght {
            let mut fvar = Vec::new();
            fvar.extend_from_slice(&1u16.to_be_bytes()); // major
            fvar.extend_from_slice(&0u16.to_be_bytes()); // minor
            fvar.extend_from_slice(&16u16.to_be_bytes()); // axesArrayOffset
            fvar.extend_from_slice(&2u16.to_be_bytes()); // reserved
            fvar.extend_from_slice(&1u16.to_be_bytes()); // axisCount
            fvar.extend_from_slice(&20u16.to_be_bytes()); // axisSize
            fvar.extend_from_slice(&0u16.to_be_bytes()); // instanceCount
            fvar.extend_from_slice(&0u16.to_be_bytes()); // instanceSize
            fvar.extend_from_slice(b"wght");
            fvar.extend_from_slice(&((100i32) << 16).to_be_bytes());
            fvar.extend_from_slice(&((400i32) << 16).to_be_bytes());
            fvar.extend_from_slice(&((900i32) << 16).to_be_bytes());
            fvar.extend_from_slice(&0u16.to_be_bytes());
            fvar.extend_from_slice(&256u16.to_be_bytes());
            tables.push((*b"fvar", fvar));
        }

        if as_woff1 {
            use flate2::{write::ZlibEncoder, Compression};
            use std::io::Write;
            let mut woff = Vec::new();
            woff.extend_from_slice(b"wOFF");
            woff.extend_from_slice(&[0x00, 0x01, 0x00, 0x00]); // flavor TTF
            woff.extend_from_slice(&0u32.to_be_bytes()); // length placeholder
            woff.extend_from_slice(&(tables.len() as u16).to_be_bytes());
            woff.extend_from_slice(&0u16.to_be_bytes());
            woff.extend_from_slice(&0u32.to_be_bytes()); // totalSfntSize
            woff.extend_from_slice(&1u16.to_be_bytes()); // major
            woff.extend_from_slice(&0u16.to_be_bytes()); // minor
            woff.extend_from_slice(&[0u8; 20]); // meta + priv
            assert_eq!(woff.len(), 44);

            let mut data_off = 44 + tables.len() * 20;
            let mut blobs = Vec::new();
            for (tag, raw) in &tables {
                let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
                enc.write_all(raw).unwrap();
                let comp = enc.finish().unwrap();
                let use_raw = comp.len() >= raw.len();
                let payload = if use_raw { raw.clone() } else { comp };
                woff.extend_from_slice(tag);
                woff.extend_from_slice(&(data_off as u32).to_be_bytes());
                woff.extend_from_slice(&(payload.len() as u32).to_be_bytes());
                woff.extend_from_slice(&(raw.len() as u32).to_be_bytes());
                woff.extend_from_slice(&0u32.to_be_bytes());
                let pad = (4 - (payload.len() % 4)) % 4;
                data_off += payload.len() + pad;
                blobs.push((payload, pad));
            }
            for (payload, pad) in blobs {
                woff.extend_from_slice(&payload);
                woff.extend(std::iter::repeat_n(0u8, pad));
            }
            let total_len = woff.len() as u32;
            woff[8..12].copy_from_slice(&total_len.to_be_bytes());
            return woff;
        }

        // Standard SFNT TTF
        let mut sfnt = Vec::new();
        sfnt.extend_from_slice(&[0x00, 0x01, 0x00, 0x00]);
        sfnt.extend_from_slice(&(tables.len() as u16).to_be_bytes());
        sfnt.extend_from_slice(&[0u8; 6]);
        let mut cur_off = 12 + tables.len() * 16;
        for (tag, raw) in &tables {
            sfnt.extend_from_slice(tag);
            sfnt.extend_from_slice(&0u32.to_be_bytes());
            sfnt.extend_from_slice(&(cur_off as u32).to_be_bytes());
            sfnt.extend_from_slice(&(raw.len() as u32).to_be_bytes());
            cur_off += (raw.len() + 3) & !3;
        }
        for (_, raw) in &tables {
            sfnt.extend_from_slice(raw);
            let pad = (4 - (raw.len() % 4)) % 4;
            sfnt.extend(std::iter::repeat_n(0u8, pad));
        }
        sfnt
    }

    #[test]
    fn v3_phase0_json_four_way_content_sniffer() {
        // 1. Lottie JSON (7 required keys)
        let lottie = br#"{"v":"5.9.0","fr":60,"ip":0,"op":120,"w":512,"h":512,"layers":[{"ty":4}]}"#;
        let p_lot = probe_bytes_v3(lottie, "json");
        assert_eq!(p_lot.domain, AssetDomain::MotionVideo);
        assert_eq!(p_lot.subtype, AssetSubtype::InteractiveMotion);
        assert_eq!(p_lot.card_grammar, CardGrammar::VisualCanvas);
        assert_eq!((p_lot.width, p_lot.height), (Some(512), Some(512)));
        assert_eq!(p_lot.base.frame_count, 120);
        assert_ne!(p_lot.traits & trait_bits::INTERACTIVE_MOTION, 0);
        assert_ne!(p_lot.traits & trait_bits::SANDBOX_ACTIVE, 0);
        assert_eq!(p_lot.traits & trait_bits::CODE_SNIPPET, 0);

        // 2. ComfyUI UI Workflow Graph + API Prompt
        let comfy_ui = br#"{"last_node_id":5,"nodes":[{"id":1,"type":"KSampler"}],"links":[[1,1,0,2,0,"LATENT"]]}"#;
        let p_cui = probe_bytes_v3(comfy_ui, "json");
        assert_eq!(p_cui.domain, AssetDomain::CreativeAi);
        assert_eq!(p_cui.subtype, AssetSubtype::WorkflowGraph);
        assert_ne!(p_cui.traits & trait_bits::WORKFLOW_GRAPH, 0);
        assert_ne!(p_cui.traits & trait_bits::HAS_AI_META, 0);

        let comfy_api = br#"{"3":{"class_type":"KSampler","inputs":{"seed":42,"steps":20,"positive":["6",0]}},"6":{"class_type":"CLIPTextEncode","inputs":{"text":"alpine sunrise"}}}"#;
        let p_capi = probe_bytes_v3(comfy_api, "json");
        assert_eq!(p_capi.domain, AssetDomain::CreativeAi);
        assert_eq!(p_capi.subtype, AssetSubtype::WorkflowGraph);
        assert_eq!(p_capi.extracted_text.as_deref(), Some("alpine sunrise"));

        // 3. W3C Design Tokens (`$value` + `$type`)
        let tokens = br##"{"color":{"brand":{"primary":{"$value":"#2563eb","$type":"color"},"accent":{"$value":"#f97316","$type":"color"}}}}"##;
        let p_tok = probe_bytes_v3(tokens, "json");
        assert_eq!(p_tok.domain, AssetDomain::CreativeAi);
        assert_eq!(p_tok.subtype, AssetSubtype::DesignTokens);
        assert_eq!(p_tok.card_grammar, CardGrammar::SwatchAtom);
        assert_ne!(p_tok.traits & trait_bits::DESIGN_TOKENS, 0);
        assert_ne!(p_tok.traits & trait_bits::PALETTE_SWATCH, 0);

        // 4. Sprite Atlas (`frames` + `meta.image`, rejecting `../` traversal)
        let atlas = br#"{"frames":{"idle_0.png":{"frame":{"x":0,"y":0,"w":32,"h":32}},"idle_1.png":{"frame":{"x":32,"y":0,"w":32,"h":32}}},"meta":{"image":"hero_sheet.png","size":{"w":256,"h":128}}}"#;
        let p_sp = probe_bytes_v3(atlas, "json");
        assert_eq!(p_sp.domain, AssetDomain::Visual2d);
        assert_eq!(p_sp.subtype, AssetSubtype::SpriteAtlas);
        assert_ne!(p_sp.traits & trait_bits::SPRITE_SHEET, 0);
        assert_eq!((p_sp.width, p_sp.height), (Some(256), Some(128)));
        assert_eq!(
            p_sp.compound_hint.as_ref().unwrap().referenced_rel_paths,
            vec!["hero_sheet.png".to_string()]
        );

        let evil_atlas = br#"{"frames":{"a":{"x":0}},"meta":{"image":"../../etc/passwd"}}"#;
        let p_evil = probe_bytes_v3(evil_atlas, "json");
        assert_eq!(p_evil.domain, AssetDomain::TextCode);

        // 5. Fallback plain JSON
        let plain = br#"{"hello":"world","count":3}"#;
        let p_pl = probe_bytes_v3(plain, "json");
        assert_eq!(p_pl.domain, AssetDomain::TextCode);
        assert_eq!(p_pl.subtype, AssetSubtype::CodeSnippet);
        assert_eq!(p_pl.card_grammar, CardGrammar::CodeSnippet);
        assert_eq!(
            p_pl.domain_meta.as_ref().and_then(|d| d.code_lang.as_deref()),
            Some("json")
        );
    }

    #[test]
    fn v3_phase1_d1_psd_procreate_sketch_exr_aseprite_krita_clip() {
        // 1. PSD (`8BPS`, CMYK, 300 DPI, 8BIM 1036 JPEG preview, 3 artboards `8BIMartb`)
        let fake_jpg = [0xFFu8, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9];
        let mut res_blocks = Vec::new();
        // Resource 1005 (300 DPI)
        res_blocks.extend_from_slice(b"8BIM");
        res_blocks.extend_from_slice(&1005u16.to_be_bytes());
        res_blocks.extend_from_slice(&[0, 0]);
        res_blocks.extend_from_slice(&16u32.to_be_bytes());
        res_blocks.extend_from_slice(&(300u32 << 16).to_be_bytes());
        res_blocks.extend_from_slice(&1u16.to_be_bytes()); // px/inch
        res_blocks.extend_from_slice(&[0u8; 10]);
        // Resource 1036 (JPEG Thumbnail)
        let mut r1036 = vec![0u8; 28];
        r1036[0..4].copy_from_slice(&1u32.to_be_bytes()); // kJpegRGB
        r1036[20..24].copy_from_slice(&(fake_jpg.len() as u32).to_be_bytes());
        r1036.extend_from_slice(&fake_jpg);
        res_blocks.extend_from_slice(b"8BIM");
        res_blocks.extend_from_slice(&1036u16.to_be_bytes());
        res_blocks.extend_from_slice(&[0, 0]);
        res_blocks.extend_from_slice(&(r1036.len() as u32).to_be_bytes());
        let expected_jpg_off_in_res = res_blocks.len() + 28;
        res_blocks.extend_from_slice(&r1036);

        let mut lm = Vec::new();
        lm.extend_from_slice(&40u32.to_be_bytes()); // layer info len
        lm.extend_from_slice(&(-5i16).to_be_bytes()); // 5 layers
        lm.extend_from_slice(b"8BIMartb00008BIMartb00008BIMartd0000");

        let mut psd = Vec::new();
        psd.extend_from_slice(b"8BPS");
        psd.extend_from_slice(&1u16.to_be_bytes());
        psd.extend_from_slice(&[0u8; 6]);
        psd.extend_from_slice(&4u16.to_be_bytes()); // 4 channels
        psd.extend_from_slice(&2400u32.to_be_bytes()); // height
        psd.extend_from_slice(&3600u32.to_be_bytes()); // width
        psd.extend_from_slice(&8u16.to_be_bytes()); // depth
        psd.extend_from_slice(&4u16.to_be_bytes()); // CMYK
        psd.extend_from_slice(&0u32.to_be_bytes()); // color mode data len
        psd.extend_from_slice(&(res_blocks.len() as u32).to_be_bytes());
        let expected_jpg_off = (psd.len() + expected_jpg_off_in_res) as u64;
        psd.extend_from_slice(&res_blocks);
        psd.extend_from_slice(&(lm.len() as u32).to_be_bytes());
        psd.extend_from_slice(&lm);

        let p_psd = probe_bytes_v3(&psd, "psd");
        assert_eq!((p_psd.width, p_psd.height), (Some(3600), Some(2400)));
        assert_ne!(p_psd.traits & trait_bits::CMYK_PRINT, 0);
        assert_ne!(p_psd.traits & trait_bits::MULTI_ARTBOARD, 0);
        assert_eq!(p_psd.base.raw_preview_offset, Some(expected_jpg_off));
        assert_eq!(p_psd.base.raw_preview_len, Some(fake_jpg.len() as u64));
        assert_eq!(
            p_psd.domain_meta.as_ref().and_then(|d| d.page_count),
            Some(3)
        );
        assert!(matches!(
            p_psd.embedded_preview,
            Some(EmbeddedPreviewLoc::ByteRange { offset, length, .. })
                if offset == expected_jpg_off && length == fake_jpg.len() as u64
        ));

        // 2. Procreate (`.procreate` ZIP + bplist00 Document.archive + QuickLook/Thumbnail.png + video/)
        let min_png = build_synthetic_png(&[]);
        let bplist = build_procreate_bplist("{2048, 1536}", 4);
        let proc_zip = build_stored_zip(&[
            ("QuickLook/Thumbnail.png", &min_png),
            ("Document.archive", &bplist),
            ("video/segments/seg0.mp4", b"ftypmp42"),
        ]);
        let p_proc = probe_bytes_v3(&proc_zip, "procreate");
        assert_eq!(p_proc.domain, AssetDomain::Visual2d);
        assert_eq!(p_proc.subtype, AssetSubtype::IllustrationSource);
        assert_eq!((p_proc.width, p_proc.height), (Some(2048), Some(1536)));
        assert_ne!(p_proc.traits & trait_bits::HAS_TIMELAPSE, 0);
        assert!(matches!(
            p_proc.embedded_preview,
            Some(EmbeddedPreviewLoc::ZipEntry { ref entry, .. }) if entry == "QuickLook/Thumbnail.png"
        ));

        // 3. Sketch (`.sketch` ZIP + previews/preview.png + meta.json with 3 artboards & fonts)
        let sketch_meta = br#"{"pagesAndArtboards":{"p1":{"artboards":{"a1":{},"a2":{}}},"p2":{"artboards":{"a3":{}}}},"fonts":["Inter-Regular","PingFangSC-Medium"]}"#;
        let sketch_zip = build_stored_zip(&[
            ("previews/preview.png", &min_png),
            ("meta.json", sketch_meta),
        ]);
        let p_sk = probe_bytes_v3(&sketch_zip, "sketch");
        assert_eq!(p_sk.domain, AssetDomain::Visual2d);
        assert_eq!(p_sk.subtype, AssetSubtype::DesignSource);
        assert_ne!(p_sk.traits & trait_bits::MULTI_ARTBOARD, 0);
        assert_eq!(p_sk.domain_meta.as_ref().and_then(|d| d.page_count), Some(3));

        // 4. OpenEXR: Multilayer EXR vs Environment Map D4 HDRI
        let build_exr = |w: i32, h: i32, channels: &[&str], with_envmap: bool| -> Vec<u8> {
            let mut b = vec![0x76, 0x2F, 0x31, 0x01];
            b.extend_from_slice(&2u32.to_le_bytes()); // v2 single-part scanline
            // dataWindow
            b.extend_from_slice(b"dataWindow\0box2i\0");
            b.extend_from_slice(&16u32.to_le_bytes());
            b.extend_from_slice(&0i32.to_le_bytes());
            b.extend_from_slice(&0i32.to_le_bytes());
            b.extend_from_slice(&(w - 1).to_le_bytes());
            b.extend_from_slice(&(h - 1).to_le_bytes());
            // channels
            let mut ch = Vec::new();
            for c in channels {
                ch.extend_from_slice(c.as_bytes());
                ch.push(0);
                ch.extend_from_slice(&[0u8; 16]);
            }
            ch.push(0);
            b.extend_from_slice(b"channels\0chlist\0");
            b.extend_from_slice(&(ch.len() as u32).to_le_bytes());
            b.extend_from_slice(&ch);
            if with_envmap {
                b.extend_from_slice(b"envmap\0envmap\0");
                b.extend_from_slice(&1u32.to_le_bytes());
                b.push(0); // LATLONG
            }
            b.push(0); // end of header
            b
        };
        let exr_multi = build_exr(1920, 1080, &["R", "G", "B", "A", "diffuse.R", "diffuse.G"], false);
        let p_exr_m = probe_bytes_v3(&exr_multi, "exr");
        assert_eq!(p_exr_m.domain, AssetDomain::Visual2d);
        assert_eq!(p_exr_m.subtype, AssetSubtype::ExrMultilayer);
        assert_eq!((p_exr_m.width, p_exr_m.height), (Some(1920), Some(1080)));
        assert_ne!(p_exr_m.traits & trait_bits::MULTILAYER_EXR, 0);
        assert_ne!(p_exr_m.traits & trait_bits::HAS_ALPHA, 0);
        assert_eq!(p_exr_m.traits & trait_bits::HDRI_360, 0);

        let exr_hdri = build_exr(4096, 2048, &["R", "G", "B"], true);
        let p_exr_h = probe_bytes_v3(&exr_hdri, "exr");
        assert_eq!(p_exr_h.domain, AssetDomain::Spatial3d);
        assert_eq!(p_exr_h.subtype, AssetSubtype::HdriEnv);
        assert_ne!(p_exr_h.traits & trait_bits::HDRI_360, 0);
        assert_eq!(p_exr_h.traits & trait_bits::MULTILAYER_EXR, 0);

        // 5. Aseprite (`0xA5E0`) vs Adobe Swatch Exchange (`ASEF`)
        let mut aseprite = vec![0u8; 32];
        aseprite[4..6].copy_from_slice(&0xA5E0u16.to_le_bytes());
        aseprite[6..8].copy_from_slice(&8u16.to_le_bytes()); // 8 frames
        aseprite[8..10].copy_from_slice(&64u16.to_le_bytes()); // w
        aseprite[10..12].copy_from_slice(&48u16.to_le_bytes()); // h
        aseprite[12..14].copy_from_slice(&32u16.to_le_bytes()); // RGBA
        let p_asp = probe_bytes_v3(&aseprite, "ase");
        assert_eq!(p_asp.domain, AssetDomain::Visual2d);
        assert_eq!(p_asp.subtype, AssetSubtype::PixelArt);
        assert_eq!((p_asp.width, p_asp.height), (Some(64), Some(48)));
        assert_eq!(p_asp.base.frame_count, 8);
        assert_ne!(p_asp.traits & trait_bits::PIXEL_ART, 0);
        assert_ne!(p_asp.traits & trait_bits::ANIMATED, 0);

        let mut asef = b"ASEF".to_vec();
        asef.extend_from_slice(&[0, 1, 0, 0, 0, 0, 0, 5]);
        let p_asef = probe_bytes_v3(&asef, "ase");
        assert_eq!(p_asef.domain, AssetDomain::CreativeAi);
        assert_eq!(p_asef.subtype, AssetSubtype::PaletteSwatch);
        assert_eq!(p_asef.card_grammar, CardGrammar::SwatchAtom);
        assert_ne!(p_asef.traits & trait_bits::PALETTE_SWATCH, 0);

        // 6. Krita (`.kra`) & CSP (`.clip`)
        let kra_zip = build_stored_zip(&[
            ("mergedimage.png", &min_png),
            ("maindoc.xml", br#"<DOC><IMAGE width="1200" height="900" colorspacename="CMYKA"/></DOC>"#),
        ]);
        let p_kra = probe_bytes_v3(&kra_zip, "kra");
        assert_eq!((p_kra.width, p_kra.height), (Some(1200), Some(900)));
        assert_ne!(p_kra.traits & trait_bits::CMYK_PRINT, 0);

        let mut clip = b"CSFCHUNK\x00\x00\x00\x00PADDING!".to_vec();
        let clip_png_off = clip.len() as u64;
        clip.extend_from_slice(&min_png);
        let p_clip = probe_bytes_v3(&clip, "clip");
        assert_eq!(p_clip.base.raw_preview_offset, Some(clip_png_off));
        assert_eq!(p_clip.base.raw_preview_len, Some(min_png.len() as u64));
    }

    #[test]
    fn v3_phase1_d6_font_name16_zh_os2_cmap_cjk_license_woff1_woff2() {
        // 1. Variable TTF with NameID 16 EN + Chinese 0x0804, OFL-1.1, PANOSE sans, weight 700 italic,
        //    and cmap Format 12 mapping SC + TC + JP + KR glyphs!
        let all_cjk = [
            0x56FD, 0x4F53, 0x8BF4, // SC: 国体说
            0x570B, 0x9AD4, 0x8AAA, // TC: 國體說
            0x3042, 0x3044, 0x306E, // JP: あいの
            0xAC00, 0xB098, 0xD55C, // KR: 가나한
        ];
        let ttf = build_synthetic_font(
            "Source Han Sans",
            Some("思源黑体"),
            "Source Han Sans Bold",
            "Bold Italic",
            "This Font Software is licensed under the SIL Open Font License, Version 1.1.",
            700,
            true,
            [2, 11, 6, 3, 0, 0, 0, 0, 0, 0], // sans
            &all_cjk,
            true,
            false,
        );
        let pr = probe_bytes_v3(&ttf, "ttf");
        assert_eq!(pr.domain, AssetDomain::Typography);
        assert_eq!(pr.subtype, AssetSubtype::VariableFont);
        assert_eq!(pr.card_grammar, CardGrammar::FontSpecimen);
        assert_ne!(pr.traits & trait_bits::FONT_ACTIVATABLE, 0);
        assert_ne!(pr.traits & trait_bits::VARIABLE_FONT, 0);
        assert_ne!(pr.traits & trait_bits::FONT_CJK, 0);
        assert_ne!(pr.traits & trait_bits::FONT_COMMERCIAL_OK, 0);
        let dm = pr.domain_meta.as_ref().expect("font domain_meta");
        assert_eq!(dm.font_family.as_deref(), Some("Source Han Sans"));
        assert_eq!(dm.font_style_cls.as_deref(), Some("sans"));
        assert_eq!(dm.font_license.as_deref(), Some("OFL-1.1"));
        assert_eq!(dm.font_cjk_mask, 0x0F); // SC|TC|JP|KR
        assert!(dm.font_axes_json.as_deref().unwrap().contains("\"wght\""));
        let font = pr.base.font.as_ref().unwrap();
        assert_eq!(font.family_zh.as_deref(), Some("思源黑体"));
        assert_eq!(font.weight_class, Some(700));
        assert!(font.is_italic);
        let hint = pr.compound_hint.as_ref().unwrap();
        assert_eq!(hint.font_family.as_deref(), Some("Source Han Sans"));
        assert_eq!(hint.font_weight, Some(700));
        assert_eq!(hint.font_italic, Some(true));

        // 2. WOFF 1.0 (`wOFF`) with zlib-compressed tables, SC-only CJK, Personal-Only license,
        //    and FONT_ACTIVATABLE cleared!
        let woff1 = build_synthetic_font(
            "JetBrains Mono",
            None,
            "JetBrains Mono",
            "Regular",
            "For personal use only. Not for commercial use.",
            400,
            false,
            [2, 11, 5, 9, 0, 0, 0, 0, 0, 0], // bProportion=9 -> mono
            &[0x56FD, 0x4F53],               // SC only
            false,
            true,
        );
        let pw1 = probe_bytes_v3(&woff1, "woff");
        assert_eq!(pw1.domain, AssetDomain::Typography);
        assert_eq!(pw1.traits & trait_bits::FONT_ACTIVATABLE, 0, "WOFF1 must not be FONT_ACTIVATABLE");
        assert_eq!(pw1.traits & trait_bits::FONT_COMMERCIAL_OK, 0);
        assert_ne!(pw1.traits & trait_bits::FONT_CJK, 0);
        let dm1 = pw1.domain_meta.as_ref().unwrap();
        assert_eq!(dm1.font_family.as_deref(), Some("JetBrains Mono"));
        assert_eq!(dm1.font_style_cls.as_deref(), Some("mono"));
        assert_eq!(dm1.font_license.as_deref(), Some("Personal-Only"));
        assert_eq!(dm1.font_cjk_mask, 0x01); // SC only

        // 3. WOFF 2.0 (`wOF2`) header recognition
        let mut woff2 = vec![0u8; 48];
        woff2[0..4].copy_from_slice(b"wOF2");
        let pw2 = probe_bytes_v3(&woff2, "woff2");
        assert_eq!(pw2.domain, AssetDomain::Typography);
        assert_eq!(pw2.traits & trait_bits::FONT_ACTIVATABLE, 0);
        assert_eq!(pw2.base.font.as_ref().and_then(|f| f.format.as_deref()), Some("woff2"));
    }

    fn make_iso_box(fcc: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + payload.len());
        out.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
        out.extend_from_slice(fcc);
        out.extend_from_slice(payload);
        out
    }

    fn build_id3v24(frames: &[(&[u8; 4], Vec<u8>)]) -> Vec<u8> {
        let mut body = Vec::new();
        for (fid, fdata) in frames {
            body.extend_from_slice(*fid);
            let n = fdata.len() as u32;
            body.push(((n >> 21) & 0x7F) as u8);
            body.push(((n >> 14) & 0x7F) as u8);
            body.push(((n >> 7) & 0x7F) as u8);
            body.push((n & 0x7F) as u8);
            body.extend_from_slice(&[0u8, 0u8]);
            body.extend_from_slice(fdata);
        }
        let sz = body.len() as u32;
        let mut out = Vec::with_capacity(10 + body.len());
        out.extend_from_slice(b"ID3");
        out.push(4); // v2.4
        out.push(0);
        out.push(0);
        out.push(((sz >> 21) & 0x7F) as u8);
        out.push(((sz >> 14) & 0x7F) as u8);
        out.push(((sz >> 7) & 0x7F) as u8);
        out.push((sz & 0x7F) as u8);
        out.extend_from_slice(&body);
        out
    }

    #[test]
    fn phase2_audio_v3_wav_full_length_144_win_bwf_ixml_aiff_caf_m4a_flac_mp3_ucs_camelot() {
        let tmp = std::env::temp_dir().join(format!("trove_p2_audio_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        // 1. Long WAV (> 1 MiB, well past old 512 KiB truncation limit!):
        //    First 600 KiB = silence, last 600 KiB = full-scale wave + trailing bext/iXML/acid/smpl/LIST INFO.
        let wav_path = tmp.join("RAINHvy_Vendor_Storm.wav");
        {
            let pcm_half = 307_200usize; // 307,200 i16 samples = 614,400 bytes (~600 KiB)
            let data_bytes = (pcm_half * 2 * 2) as u32; // ~1.2 MiB PCM
            let mut wav = Vec::with_capacity(data_bytes as usize + 4096);
            wav.extend_from_slice(b"RIFF\x00\x00\x00\x00WAVE");
            // fmt
            wav.extend_from_slice(b"fmt ");
            wav.extend_from_slice(&16u32.to_le_bytes());
            wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
            wav.extend_from_slice(&1u16.to_le_bytes()); // mono
            wav.extend_from_slice(&48_000u32.to_le_bytes());
            wav.extend_from_slice(&96_000u32.to_le_bytes());
            wav.extend_from_slice(&2u16.to_le_bytes());
            wav.extend_from_slice(&16u16.to_le_bytes());
            // data (~1.2 MiB)
            wav.extend_from_slice(b"data");
            wav.extend_from_slice(&data_bytes.to_le_bytes());
            wav.resize(wav.len() + pcm_half * 2, 0u8); // silent first half
            for i in 0..pcm_half {
                let v: i16 = if (i & 1) == 0 { 30_000 } else { -30_000 };
                wav.extend_from_slice(&v.to_le_bytes());
            }
            // Trailing BWF v2 bext chunk AFTER 1.2 MiB data
            let mut bext = vec![0u8; 602];
            bext[..24].copy_from_slice(b"Big cinematic explosion\0");
            bext[346..348].copy_from_slice(&2u16.to_le_bytes()); // BWF version 2
            bext[412..414].copy_from_slice(&(-1420i16).to_le_bytes()); // -14.20 LUFS
            wav.extend_from_slice(b"bext");
            wav.extend_from_slice(&(bext.len() as u32).to_le_bytes());
            wav.extend_from_slice(&bext);
            // Trailing iXML chunk with UCS CatID `EXPLBoom` (must override filename `RAINHvy`) + BPM + Key
            let ixml = b"<BWFXML><UCS><CATID>EXPLBoom</CATID></UCS><BPM>128</BPM><KEY>A minor</KEY></BWFXML>";
            wav.extend_from_slice(b"iXML");
            wav.extend_from_slice(&(ixml.len() as u32).to_le_bytes());
            wav.extend_from_slice(ixml);
            if ixml.len() % 2 == 1 {
                wav.push(0);
            }
            // Trailing smpl chunk with 1 loop
            let mut smpl = vec![0u8; 36];
            smpl[28..32].copy_from_slice(&1u32.to_le_bytes());
            wav.extend_from_slice(b"smpl");
            wav.extend_from_slice(&(smpl.len() as u32).to_le_bytes());
            wav.extend_from_slice(&smpl);
            // Patch RIFF size
            let riff_sz = (wav.len() - 8) as u32;
            wav[4..8].copy_from_slice(&riff_sz.to_le_bytes());
            std::fs::write(&wav_path, &wav).unwrap();
        }
        let pw = probe_file_v3(&wav_path);
        let au = pw.base.audio.as_ref().expect("wav audio");
        assert_eq!(au.waveform_peaks.len(), 144);
        assert_eq!(au.waveform_peaks[5], 0, "first half must be silent");
        assert!(
            au.waveform_peaks[138] > 200,
            "tail beyond 512 KiB must be sampled (got {})",
            au.waveform_peaks[138]
        );
        assert!((au.duration_sec.unwrap() - 12.8).abs() < 0.01);
        let dm = pw.domain_meta.as_ref().expect("wav domain_meta");
        assert_eq!(dm.audio_bpm, Some(128.0));
        assert_eq!(dm.audio_key.as_deref(), Some("8A")); // A minor -> 8A
        assert_eq!(dm.audio_lufs, Some(-14.2)); // BWF v2 LoudnessValue
        assert_eq!(dm.audio_ucs_cat.as_deref(), Some("EXPLBoom")); // iXML beats filename
        assert_ne!(pw.traits & trait_bits::AUDIO_WAVEFORM, 0);
        assert_ne!(pw.traits & trait_bits::HAS_BPM_KEY, 0);
        assert_ne!(pw.traits & trait_bits::SEAMLESS_LOOP, 0);

        // 2. WAV without iXML -> filename UCS fallback (`RAINHvy_Vendor_Storm.wav`) + `acid` tempo/loop
        let mut wav2 = b"RIFF\x00\x00\x00\x00WAVE".to_vec();
        wav2.extend_from_slice(b"fmt ");
        wav2.extend_from_slice(&16u32.to_le_bytes());
        wav2.extend_from_slice(&1u16.to_le_bytes());
        wav2.extend_from_slice(&1u16.to_le_bytes());
        wav2.extend_from_slice(&44_100u32.to_le_bytes());
        wav2.extend_from_slice(&88_200u32.to_le_bytes());
        wav2.extend_from_slice(&2u16.to_le_bytes());
        wav2.extend_from_slice(&16u16.to_le_bytes());
        let mut acid = vec![0u8; 24];
        acid[0..4].copy_from_slice(&0u32.to_le_bytes()); // loop flag
        acid[20..24].copy_from_slice(&116.5f32.to_le_bytes());
        wav2.extend_from_slice(b"acid");
        wav2.extend_from_slice(&(acid.len() as u32).to_le_bytes());
        wav2.extend_from_slice(&acid);
        wav2.extend_from_slice(b"data");
        wav2.extend_from_slice(&1024u32.to_le_bytes());
        wav2.resize(wav2.len() + 1024, 0x20);
        let r2 = (wav2.len() - 8) as u32;
        wav2[4..8].copy_from_slice(&r2.to_le_bytes());
        let pw2 = probe_bytes_v3_with_name(&wav2, "wav", Some("RAINHvy_Vendor_Storm.wav"));
        let dm2 = pw2.domain_meta.as_ref().unwrap();
        assert_eq!(dm2.audio_bpm, Some(116.5));
        assert_eq!(dm2.audio_ucs_cat.as_deref(), Some("RAINHvy"));
        assert_ne!(pw2.traits & trait_bits::SEAMLESS_LOOP, 0);

        // 3. AIFF (`COMM` IEEE-80 48 kHz + `SSND` 144-window + `ID3 ` TBPM/TKEY)
        let mut aiff = b"FORM\x00\x00\x00\x00AIFF".to_vec();
        let mut comm = Vec::new();
        comm.extend_from_slice(&1u16.to_be_bytes()); // mono
        comm.extend_from_slice(&48_000u32.to_be_bytes()); // 1.0 sec
        comm.extend_from_slice(&16u16.to_be_bytes());
        // IEEE-80 for 48000.0: exp=16383+15=0x400E, mant=48000 << (63-15) = 0xBB80_0000_0000_0000
        comm.extend_from_slice(&[0x40, 0x0E, 0xBB, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
        aiff.extend_from_slice(b"COMM");
        aiff.extend_from_slice(&(comm.len() as u32).to_be_bytes());
        aiff.extend_from_slice(&comm);
        let mut ssnd = vec![0u8; 8];
        for i in 0..512i16 {
            ssnd.extend_from_slice(&(if i % 2 == 0 { 24_000i16 } else { -24_000i16 }).to_be_bytes());
        }
        aiff.extend_from_slice(b"SSND");
        aiff.extend_from_slice(&(ssnd.len() as u32).to_be_bytes());
        aiff.extend_from_slice(&ssnd);
        let id3_aiff = build_id3v24(&[
            (b"TBPM", b"\x03140".to_vec()),
            (b"TKEY", b"\x03F#m".to_vec()), // 11A
        ]);
        aiff.extend_from_slice(b"ID3 ");
        aiff.extend_from_slice(&(id3_aiff.len() as u32).to_be_bytes());
        aiff.extend_from_slice(&id3_aiff);
        if id3_aiff.len() % 2 == 1 {
            aiff.push(0);
        }
        let paiff = probe_bytes_v3(&aiff, "aiff");
        let au_aiff = paiff.base.audio.as_ref().expect("aiff");
        assert_eq!(au_aiff.sample_rate, Some(48_000));
        assert!((au_aiff.duration_sec.unwrap() - 1.0).abs() < 0.001);
        assert_eq!(au_aiff.waveform_peaks.len(), 144);
        assert!(au_aiff.waveform_peaks[72] > 150);
        let dm_aiff = paiff.domain_meta.as_ref().unwrap();
        assert_eq!(dm_aiff.audio_bpm, Some(140.0));
        assert_eq!(dm_aiff.audio_key.as_deref(), Some("11A"));

        // 4. CAF (`desc` lpcm 16-bit LE + `info` tempo/key/ucs + `data`)
        let mut caf = b"caff\x00\x01\x00\x00".to_vec();
        let mut desc = Vec::new();
        desc.extend_from_slice(&44_100.0f64.to_be_bytes());
        desc.extend_from_slice(b"lpcm");
        desc.extend_from_slice(&2u32.to_be_bytes()); // little-endian integer
        desc.extend_from_slice(&2u32.to_be_bytes()); // bytes/packet
        desc.extend_from_slice(&1u32.to_be_bytes()); // frames/packet
        desc.extend_from_slice(&1u32.to_be_bytes()); // channels
        desc.extend_from_slice(&16u32.to_be_bytes()); // bits
        caf.extend_from_slice(b"desc");
        caf.extend_from_slice(&(desc.len() as i64).to_be_bytes());
        caf.extend_from_slice(&desc);
        let mut cinfo = Vec::new();
        cinfo.extend_from_slice(&3u32.to_be_bytes());
        cinfo.extend_from_slice(b"tempo\0124\0");
        cinfo.extend_from_slice(b"key signature\0C major\0");
        cinfo.extend_from_slice(b"catid\0DSGNBram\0");
        caf.extend_from_slice(b"info");
        caf.extend_from_slice(&(cinfo.len() as i64).to_be_bytes());
        caf.extend_from_slice(&cinfo);
        let mut cdata = vec![0u8; 4]; // editCount
        for i in 0..512i16 {
            cdata.extend_from_slice(&(if i % 2 == 0 { 16_384i16 } else { -16_384i16 }).to_le_bytes());
        }
        caf.extend_from_slice(b"data");
        caf.extend_from_slice(&(cdata.len() as i64).to_be_bytes());
        caf.extend_from_slice(&cdata);
        let pcaf = probe_bytes_v3(&caf, "caf");
        let dm_caf = pcaf.domain_meta.as_ref().unwrap();
        assert_eq!(dm_caf.audio_bpm, Some(124.0));
        assert_eq!(dm_caf.audio_key.as_deref(), Some("8B")); // C major -> 8B
        assert_eq!(dm_caf.audio_ucs_cat.as_deref(), Some("DSGNBram"));
        assert_eq!(pcaf.base.audio.as_ref().unwrap().waveform_peaks.len(), 144);

        // 5. FLAC (`STREAMINFO` + `VORBIS_COMMENT`)
        let mut flac = b"fLaC".to_vec();
        // STREAMINFO (not last, len 34): sr=48000 (0x0BB80), ch=2, bps=24, total_samples=96000 (2.0s)
        flac.extend_from_slice(&[0x00, 0x00, 0x00, 34]);
        let mut si = [0u8; 34];
        let sr = 48_000u32;
        si[10] = (sr >> 12) as u8;
        si[11] = ((sr >> 4) & 0xFF) as u8;
        si[12] = (((sr & 0x0F) as u8) << 4) | ((2 - 1) << 1) | (((24 - 1) >> 4) as u8);
        si[13] = (((24 - 1) & 0x0F) as u8) << 4;
        si[14..18].copy_from_slice(&96_000u32.to_be_bytes());
        flac.extend_from_slice(&si);
        // VORBIS_COMMENT (last block = 0x84)
        let mut vc = Vec::new();
        vc.extend_from_slice(&4u32.to_le_bytes());
        vc.extend_from_slice(b"test");
        let comments = ["BPM=132", "INITIALKEY=Gm", "REPLAYGAIN_TRACK_GAIN=-4.0 dB", "CATID=MUSCDrum"];
        vc.extend_from_slice(&(comments.len() as u32).to_le_bytes());
        for c in comments {
            vc.extend_from_slice(&(c.len() as u32).to_le_bytes());
            vc.extend_from_slice(c.as_bytes());
        }
        let vcl = vc.len();
        flac.extend_from_slice(&[0x84, ((vcl >> 16) & 0xFF) as u8, ((vcl >> 8) & 0xFF) as u8, (vcl & 0xFF) as u8]);
        flac.extend_from_slice(&vc);
        let pflac = probe_bytes_v3(&flac, "flac");
        let dm_flac = pflac.domain_meta.as_ref().unwrap();
        assert_eq!(dm_flac.audio_bpm, Some(132.0));
        assert_eq!(dm_flac.audio_key.as_deref(), Some("6A")); // G minor -> 6A
        assert_eq!(dm_flac.audio_lufs, Some(-14.0)); // -18 - (-4) = -14.0
        assert_eq!(dm_flac.audio_ucs_cat.as_deref(), Some("MUSCDrum"));

        // 6. MP3 (ID3v2.4 TBPM + TKEY + TXXX + MPEG1 Layer 3 320kbps 44.1kHz stereo frame)
        let mut mp3 = build_id3v24(&[
            (b"TBPM", b"\x03126".to_vec()),
            (b"TKEY", b"\x03Dm".to_vec()), // 7A
            (b"TXXX", b"\x03LUFS\x00-13.5".to_vec()),
        ]);
        // MPEG1 Layer3 320kbps (idx 14=0xE), 44.1kHz (idx 0), stereo (mode 0)
        mp3.extend_from_slice(&[0xFF, 0xFB, 0xE0, 0x00]);
        mp3.resize(mp3.len() + 40_000, 0u8);
        let pmp3 = probe_bytes_v3(&mp3, "mp3");
        let dm_mp3 = pmp3.domain_meta.as_ref().unwrap();
        assert_eq!(dm_mp3.audio_bpm, Some(126.0));
        assert_eq!(dm_mp3.audio_key.as_deref(), Some("7A"));
        assert_eq!(dm_mp3.audio_lufs, Some(-13.5));
        assert_eq!(pmp3.base.audio.as_ref().unwrap().bitrate_kbps, Some(320));

        // 7. M4A (`ftyp M4A ` + `moov` with `mvhd`, `soun` `stsd mp4a`, `udta/meta/ilst` `tmpo` + `----`)
        let ftyp = make_iso_box(b"ftyp", b"M4A \x00\x00\x00\x00M4A isom");
        let mut mvhd_body = vec![0u8; 24];
        mvhd_body[12..16].copy_from_slice(&1000u32.to_be_bytes());
        mvhd_body[16..20].copy_from_slice(&4500u32.to_be_bytes()); // 4.5s
        let mvhd = make_iso_box(b"mvhd", &mvhd_body);
        let mut hdlr_body = vec![0u8; 16];
        hdlr_body[8..12].copy_from_slice(b"soun");
        let hdlr = make_iso_box(b"hdlr", &hdlr_body);
        // stsd: 8-byte fullbox/count + audio sample entry (`mp4a`, ch=2@16, bps=16@18, sr=48000<<16@24)
        let mut entry = vec![0u8; 36];
        entry[0..4].copy_from_slice(&36u32.to_be_bytes());
        entry[4..8].copy_from_slice(b"mp4a");
        entry[24..26].copy_from_slice(&2u16.to_be_bytes());
        entry[26..28].copy_from_slice(&16u16.to_be_bytes());
        entry[32..36].copy_from_slice(&(48_000u32 << 16).to_be_bytes());
        let mut stsd_body = vec![0u8; 8];
        stsd_body[4..8].copy_from_slice(&1u32.to_be_bytes());
        stsd_body.extend_from_slice(&entry);
        let stsd = make_iso_box(b"stsd", &stsd_body);
        let stbl = make_iso_box(b"stbl", &stsd);
        let minf = make_iso_box(b"minf", &stbl);
        let mut mdia_b = Vec::new();
        mdia_b.extend_from_slice(&hdlr);
        mdia_b.extend_from_slice(&minf);
        let mdia = make_iso_box(b"mdia", &mdia_b);
        let trak = make_iso_box(b"trak", &mdia);

        // ilst: tmpo=122 + ----(INITIALKEY=Em)
        let mut tmpo_data = vec![0u8; 8];
        tmpo_data[3] = 21; // signed integer
        tmpo_data.extend_from_slice(&122u16.to_be_bytes());
        let tmpo_atom = make_iso_box(b"tmpo", &make_iso_box(b"data", &tmpo_data));
        let mut free_body = Vec::new();
        let mut nm_b = vec![0u8; 4];
        nm_b.extend_from_slice(b"INITIALKEY");
        free_body.extend_from_slice(&make_iso_box(b"name", &nm_b));
        let mut dt_b = vec![0u8; 8];
        dt_b[3] = 1; // UTF-8
        dt_b.extend_from_slice(b"Em");
        free_body.extend_from_slice(&make_iso_box(b"data", &dt_b));
        let free_atom = make_iso_box(b"----", &free_body);
        let mut ilst_b = Vec::new();
        ilst_b.extend_from_slice(&tmpo_atom);
        ilst_b.extend_from_slice(&free_atom);
        let ilst = make_iso_box(b"ilst", &ilst_b);
        let mut meta_b = vec![0u8; 4]; // fullbox version/flags
        meta_b.extend_from_slice(&ilst);
        let meta = make_iso_box(b"meta", &meta_b);
        let udta = make_iso_box(b"udta", &meta);

        let mut moov_b = Vec::new();
        moov_b.extend_from_slice(&mvhd);
        moov_b.extend_from_slice(&trak);
        moov_b.extend_from_slice(&udta);
        let moov = make_iso_box(b"moov", &moov_b);
        let mut m4a = Vec::new();
        m4a.extend_from_slice(&ftyp);
        m4a.extend_from_slice(&moov);
        let pm4a = probe_bytes_v3(&m4a, "m4a");
        let au_m4a = pm4a.base.audio.as_ref().expect("m4a audio");
        assert_eq!(au_m4a.codec, "aac");
        assert_eq!(au_m4a.sample_rate, Some(48_000));
        assert!((au_m4a.duration_sec.unwrap() - 4.5).abs() < 0.01);
        let dm_m4a = pm4a.domain_meta.as_ref().unwrap();
        assert_eq!(dm_m4a.audio_bpm, Some(122.0));
        assert_eq!(dm_m4a.audio_key.as_deref(), Some("9A")); // E minor -> 9A

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn phase2_motion_v3_dotlottie_live_photo_uuid_prores4444_alpha_and_log() {
        // 1. dotLottie (`.lottie`) ZIP archive with manifest.json + animations/hero.json
        let manifest = br#"{"version":"1.0","author":"Trove","animations":[{"id":"hero"}]}"#;
        let anim_json = br#"{"v":"5.9.0","fr":60,"ip":0,"op":120,"w":800,"h":600,"layers":[{},{},{}]}"#;
        let dotlottie = build_stored_zip(&[
            ("manifest.json", manifest),
            ("animations/hero.json", anim_json),
        ]);
        let pl = probe_bytes_v3(&dotlottie, "lottie");
        assert_eq!(pl.domain, AssetDomain::MotionVideo);
        assert_eq!(pl.subtype, AssetSubtype::InteractiveMotion);
        assert_eq!(pl.width, Some(800));
        assert_eq!(pl.height, Some(600));
        assert_eq!(pl.base.frame_count, 120);
        assert_eq!(pl.duration_sec, Some(2.0));
        assert_ne!(pl.traits & trait_bits::INTERACTIVE_MOTION, 0);
        assert_ne!(pl.traits & trait_bits::SANDBOX_ACTIVE, 0);
        let ml = pl.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap();
        assert!(ml.contains("\"dotlottie\""));
        assert!(ml.contains("\"layers\":3"));

        // 2. Live Photo MOV (`com.apple.quicktime.content.identifier`) + ProRes 4444 (`ap4h`) + Apple Log
        let uuid = "12345678-ABCD-4321-EF00-998877665544";
        let ftyp = make_iso_box(b"ftyp", b"qt  \x00\x00\x00\x00qt  ");
        let mut mvhd_body = vec![0u8; 24];
        mvhd_body[12..16].copy_from_slice(&600u32.to_be_bytes());
        mvhd_body[16..20].copy_from_slice(&1800u32.to_be_bytes()); // 3.0s
        let mvhd = make_iso_box(b"mvhd", &mvhd_body);
        let mut hdlr_body = vec![0u8; 16];
        hdlr_body[8..12].copy_from_slice(b"vide");
        let hdlr = make_iso_box(b"hdlr", &hdlr_body);
        let mut ventry = vec![0u8; 90];
        ventry[0..4].copy_from_slice(&90u32.to_be_bytes());
        ventry[4..8].copy_from_slice(b"ap4h"); // ProRes 4444 (with alpha)
        ventry[82..84].copy_from_slice(&32u16.to_be_bytes()); // depth=32
        let mut stsd_b = vec![0u8; 8];
        stsd_b[4..8].copy_from_slice(&1u32.to_be_bytes());
        stsd_b.extend_from_slice(&ventry);
        let stbl = make_iso_box(b"stbl", &make_iso_box(b"stsd", &stsd_b));
        let minf = make_iso_box(b"minf", &stbl);
        let mut mdia_b = Vec::new();
        mdia_b.extend_from_slice(&hdlr);
        mdia_b.extend_from_slice(&minf);
        let trak = make_iso_box(b"trak", &make_iso_box(b"mdia", &mdia_b));

        // QuickTime mdta keys + ilst
        let mut keys_b = vec![0u8; 8];
        keys_b[4..8].copy_from_slice(&2u32.to_be_bytes());
        let k1 = b"com.apple.quicktime.content.identifier";
        keys_b.extend_from_slice(&((8 + k1.len()) as u32).to_be_bytes());
        keys_b.extend_from_slice(b"mdta");
        keys_b.extend_from_slice(k1);
        let k2 = b"com.apple.proapps.color.profile";
        keys_b.extend_from_slice(&((8 + k2.len()) as u32).to_be_bytes());
        keys_b.extend_from_slice(b"mdta");
        keys_b.extend_from_slice(k2);
        let keys_box = make_iso_box(b"keys", &keys_b);

        let mut d1 = vec![0u8; 8];
        d1[3] = 1;
        d1.extend_from_slice(uuid.as_bytes());
        let i1 = make_iso_box(&1u32.to_be_bytes(), &make_iso_box(b"data", &d1));
        let mut d2 = vec![0u8; 8];
        d2[3] = 1;
        d2.extend_from_slice(b"Apple Log");
        let i2 = make_iso_box(&2u32.to_be_bytes(), &make_iso_box(b"data", &d2));
        let mut ilst_b = Vec::new();
        ilst_b.extend_from_slice(&i1);
        ilst_b.extend_from_slice(&i2);
        let mut meta_b = Vec::new();
        meta_b.extend_from_slice(&keys_box);
        meta_b.extend_from_slice(&make_iso_box(b"ilst", &ilst_b));
        let meta = make_iso_box(b"meta", &meta_b);

        let mut moov_b = Vec::new();
        moov_b.extend_from_slice(&mvhd);
        moov_b.extend_from_slice(&trak);
        moov_b.extend_from_slice(&meta);
        let mut mov = Vec::new();
        mov.extend_from_slice(&ftyp);
        mov.extend_from_slice(&make_iso_box(b"moov", &moov_b));

        let pmov = probe_bytes_v3(&mov, "mov");
        assert_eq!(pmov.duration_sec, Some(3.0));
        assert_ne!(pmov.traits & trait_bits::HAS_ALPHA, 0, "ProRes 4444 ap4h must set HAS_ALPHA");
        assert_ne!(pmov.traits & trait_bits::LOG_COLOR_SPACE, 0, "Apple Log must set LOG_COLOR_SPACE");
        assert_eq!(
            pmov.compound_hint.as_ref().and_then(|h| h.live_photo_content_id.as_deref()),
            Some(uuid)
        );
        let mm = pmov.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap();
        assert!(mm.contains(uuid));
        assert!(mm.contains("Apple Log"));

        // 3. Apple EXIF MakerNote (`Apple iOS\0\0\x01MM` tag `0x0011` ContentIdentifier UUID)
        let mut mn = Vec::new();
        mn.extend_from_slice(b"Apple iOS\0\x00\x01MM"); // 14 bytes
        mn.extend_from_slice(&1u16.to_be_bytes()); // 1 IFD entry
        // Entry: tag 0x0011, type 2 (ASCII), count = uuid.len()+1, offset = 14 + 2 + 12 + 4 = 32
        mn.extend_from_slice(&0x0011u16.to_be_bytes());
        mn.extend_from_slice(&2u16.to_be_bytes());
        mn.extend_from_slice(&((uuid.len() + 1) as u32).to_be_bytes());
        mn.extend_from_slice(&32u32.to_be_bytes());
        mn.extend_from_slice(&0u32.to_be_bytes()); // next IFD
        mn.extend_from_slice(uuid.as_bytes());
        mn.push(0);
        assert_eq!(parse_apple_makernote_content_id(&mn).as_deref(), Some(uuid));
    }

    #[test]
    fn phase3_d4_d5_probes_gltf_obj_mtl_safetensors_lut_abr_brushset_palettes_comfyui() {
        // 1. `.gltf` exact dependency extraction + path traversal guard
        let gltf = br#"{
            "asset": {"version": "2.0"},
            "buffers": [{"uri": "scene.bin"}, {"uri": "../escape.bin"}],
            "images": [{"uri": "textures/albedo.png"}, {"uri": "data:image/png;base64,AA=="}],
            "materials": [{"name": "MatA"}, {"name": "MatB"}],
            "accessors": [{"count": 36}],
            "meshes": [{"primitives": [{"mode": 4, "indices": 0}]}],
            "animations": [{"name": "Walk"}]
        }"#;
        let p_gltf = probe_bytes_v3(gltf, "gltf");
        assert_eq!(p_gltf.domain, AssetDomain::Spatial3d);
        assert_eq!(p_gltf.subtype, AssetSubtype::MeshModel);
        assert_ne!(p_gltf.traits & trait_bits::RIGGED_3D, 0);
        let dm_g = p_gltf.domain_meta.as_ref().unwrap();
        assert_eq!(dm_g.mesh_triangles, Some(12));
        assert_eq!(dm_g.mesh_materials, Some(2));
        let refs_g = &p_gltf.compound_hint.as_ref().unwrap().referenced_rel_paths;
        assert_eq!(refs_g, &vec!["scene.bin".to_string(), "textures/albedo.png".to_string()]);

        // 2. `.obj` + `.mtl` exact transitive references
        let obj = b"mtllib hero.mtl\nusemtl Skin\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nf 1 2 3 4\n";
        let p_obj = probe_bytes_v3(obj, "obj");
        assert_eq!(p_obj.domain_meta.as_ref().unwrap().mesh_triangles, Some(2));
        assert_eq!(p_obj.domain_meta.as_ref().unwrap().mesh_materials, Some(1));
        assert_eq!(
            p_obj.compound_hint.as_ref().unwrap().referenced_rel_paths,
            vec!["hero.mtl".to_string()]
        );
        let mtl = b"newmtl Skin\nmap_Kd -bm 1.0 textures/skin_albedo.png\nmap_Bump textures/skin_normal.png\n";
        let p_mtl = probe_bytes_v3(mtl, "mtl");
        assert_eq!(
            p_mtl.compound_hint.as_ref().unwrap().referenced_rel_paths,
            vec![
                "textures/skin_albedo.png".to_string(),
                "textures/skin_normal.png".to_string()
            ]
        );

        // 3. `.safetensors` zero-weight header fingerprint + malicious >16 MiB header guard
        let st_header = br#"{"__metadata__":{"ss_base_model_version":"sdxl_base_v1-0","ss_tag_frequency":"{\"10_anime_girl\":100}","ss_network_dim":"32"},"lora_unet_down_blocks_0.lora_down.weight":{"dtype":"F16","shape":[32,640],"data_offsets":[0,40960]}}"#;
        let mut st_bytes = Vec::new();
        st_bytes.extend_from_slice(&(st_header.len() as u64).to_le_bytes());
        st_bytes.extend_from_slice(st_header);
        st_bytes.extend_from_slice(&vec![0xABu8; 40960]);
        let p_st = probe_bytes_v3(&st_bytes, "safetensors");
        assert_eq!(p_st.domain, AssetDomain::CreativeAi);
        assert_eq!(p_st.subtype, AssetSubtype::AigcModel);
        assert_ne!(p_st.traits & trait_bits::AIGC_MODEL, 0);
        let dm_st = p_st.domain_meta.as_ref().unwrap();
        assert_eq!(dm_st.aigc_arch.as_deref(), Some("SDXL"));
        assert!(dm_st.meta_json.as_deref().unwrap().contains("\"role\":\"lora\""));
        assert!(dm_st.meta_json.as_deref().unwrap().contains("\"rank\":32"));

        // Malicious safetensors claiming 20 MiB header -> rejected fail-closed
        let mut evil_st = Vec::new();
        evil_st.extend_from_slice(&(20u64 * 1024 * 1024).to_le_bytes());
        evil_st.extend_from_slice(b"{}");
        let p_evil_st = probe_bytes_v3(&evil_st, "safetensors");
        assert!(p_evil_st.domain_meta.as_ref().and_then(|d| d.aigc_arch.as_ref()).is_none());

        // 4. `.cube` 3D LUT valid (33) vs invalid out-of-range (128)
        let cube_ok = b"TITLE \"Kodak 2383\"\nLUT_3D_SIZE 33\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n0.0 0.0 0.0\n0.25 0.1 0.05\n0.5 0.5 0.5\n1.0 1.0 1.0\n";
        let p_cube = probe_bytes_v3(cube_ok, "cube");
        assert_eq!(p_cube.domain, AssetDomain::CreativeAi);
        assert_eq!(p_cube.subtype, AssetSubtype::Lut3d);
        assert_ne!(p_cube.traits & trait_bits::LUT_3D, 0);
        assert!(p_cube.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap().contains("\"lut3dSize\":33"));

        let cube_bad = b"TITLE \"Huge\"\nLUT_3D_SIZE 128\n0.0 0.0 0.0\n0.5 0.5 0.5\n0.8 0.8 0.8\n1.0 1.0 1.0\n";
        let p_cube_bad = probe_bytes_v3(cube_bad, "cube");
        assert!(p_cube_bad.domain_meta.as_ref().and_then(|d| d.meta_json.as_ref()).is_none());

        // 5. `.abr` v6.1 brush library + Procreate `.brushset` ZIP
        let mut abr = Vec::new();
        abr.extend_from_slice(&6u16.to_be_bytes());
        abr.extend_from_slice(&1u16.to_be_bytes());
        let mut tip = vec![0u8; 47 + 19 + 16];
        tip[47..51].copy_from_slice(&0i32.to_be_bytes()); // top
        tip[51..55].copy_from_slice(&0i32.to_be_bytes()); // left
        tip[55..59].copy_from_slice(&128i32.to_be_bytes()); // bottom
        tip[59..63].copy_from_slice(&128i32.to_be_bytes()); // right
        tip[63..65].copy_from_slice(&8u16.to_be_bytes()); // depth
        tip[65] = 0; // raw
        let rec_len = tip.len() as u32;
        let padded_len = (rec_len + 3) & !3;
        abr.extend_from_slice(b"8BIMsamp");
        abr.extend_from_slice(&(4 + padded_len).to_be_bytes());
        abr.extend_from_slice(&rec_len.to_be_bytes());
        abr.extend_from_slice(&tip);
        abr.resize(abr.len() + (padded_len - rec_len) as usize, 0);
        let p_abr = probe_bytes_v3(&abr, "abr");
        assert_eq!(p_abr.domain, AssetDomain::CreativeAi);
        assert_eq!(p_abr.subtype, AssetSubtype::BrushPack);
        assert_ne!(p_abr.traits & trait_bits::BRUSH_PACK, 0);
        let abr_meta = p_abr.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap();
        assert!(abr_meta.contains("\"brushCount\":1"));
        assert!(abr_meta.contains("\"width\":128"));

        let min_png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
        let bset_zip = build_stored_zip(&[
            ("BrushA/QuickLook/Thumbnail.png", min_png),
            ("BrushB/QuickLook/Thumbnail.png", min_png),
        ]);
        let p_bset = probe_bytes_v3(&bset_zip, "brushset");
        assert_eq!(p_bset.subtype, AssetSubtype::BrushPack);
        assert_ne!(p_bset.traits & trait_bits::BRUSH_PACK, 0);
        assert!(matches!(p_bset.embedded_preview, Some(EmbeddedPreviewLoc::ZipEntry { .. })));

        // 6. `.ase` RGB swatch + `.aco` v1 RGB swatch + `.swatches` Procreate ZIP
        let mut ase = b"ASEF".to_vec();
        ase.extend_from_slice(&[0, 1, 0, 0]);
        ase.extend_from_slice(&1u32.to_be_bytes()); // 1 block
        let mut blk = Vec::new();
        blk.extend_from_slice(&1u16.to_be_bytes()); // 1 UTF-16 char (NUL)
        blk.extend_from_slice(&[0, 0]);
        blk.extend_from_slice(b"RGB ");
        blk.extend_from_slice(&1.0f32.to_be_bytes());
        blk.extend_from_slice(&0.0f32.to_be_bytes());
        blk.extend_from_slice(&0.5f32.to_be_bytes());
        blk.extend_from_slice(&0u16.to_be_bytes()); // color type
        ase.extend_from_slice(&0x0001u16.to_be_bytes());
        ase.extend_from_slice(&(blk.len() as u32).to_be_bytes());
        ase.extend_from_slice(&blk);
        let p_ase = probe_bytes_v3(&ase, "ase");
        assert_eq!(p_ase.extracted_palettes.len(), 1);
        assert_eq!(p_ase.extracted_palettes[0].0, [255, 0, 128]);

        let mut aco = Vec::new();
        aco.extend_from_slice(&1u16.to_be_bytes()); // v1
        aco.extend_from_slice(&1u16.to_be_bytes()); // 1 color
        aco.extend_from_slice(&0u16.to_be_bytes()); // RGB space
        aco.extend_from_slice(&0u16.to_be_bytes());
        aco.extend_from_slice(&65535u16.to_be_bytes());
        aco.extend_from_slice(&32768u16.to_be_bytes());
        aco.extend_from_slice(&0u16.to_be_bytes());
        let p_aco = probe_bytes_v3(&aco, "aco");
        assert_eq!(p_aco.extracted_palettes.len(), 1);
        assert_eq!(p_aco.extracted_palettes[0].0[1], 255);

        let sw_zip = build_stored_zip(&[(
            "Swatches.json",
            br#"[{"name":"Warm","swatches":[{"hue":0.0,"saturation":1.0,"brightness":1.0,"colorSpace":0}]}]"#,
        )]);
        let p_sw = probe_bytes_v3(&sw_zip, "swatches");
        assert_eq!(p_sw.extracted_palettes.len(), 1);
        assert_eq!(p_sw.extracted_palettes[0].0, [255, 0, 0]);

        // 7. ComfyUI workflow topology summary
        let comfy = br#"{"nodes":[{"id":1,"type":"CheckpointLoaderSimple","widgets_values":["flux1-dev.safetensors"]},{"id":2,"type":"LoraLoader","widgets_values":["detail_v2.safetensors",0.8]},{"id":3,"type":"KSampler","widgets_values":[42,"fixed",20,7.0,"dpmpp_2m"]}],"links":[[1,1,0,3,0,"MODEL"]]}"#;
        let p_comfy = probe_bytes_v3(comfy, "json");
        let cm = p_comfy.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap();
        assert!(cm.contains("flux1-dev.safetensors"));
        assert!(cm.contains("detail_v2.safetensors"));
        assert!(cm.contains("dpmpp_2m"));
        assert!(cm.contains("\"linkCount\":1"));
    }

    #[test]
    fn phase4_d7_d8_probes_xxe_epub_cbz_ooxml_subtitles_code_generic_zip_and_apk_exclusion() {
        let min_png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";

        // 1. EPUB with XXE <!DOCTYPE> injection attempt -> safely stripped, cover & text extracted
        let epub_zip = build_stored_zip(&[
            ("mimetype", b"application/epub+zip"),
            (
                "META-INF/container.xml",
                br#"<?xml version="1.0"?><container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#,
            ),
            (
                "OEBPS/content.opf",
                br#"<?xml version="1.0"?><package><metadata><dc:title>Design Systems</dc:title><dc:creator>Ada</dc:creator></metadata><manifest><item id="cov" href="cover.png" media-type="image/png" properties="cover-image"/><item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="ch1"/></spine></package>"#,
            ),
            ("OEBPS/cover.png", min_png),
            (
                "OEBPS/ch1.xhtml",
                br#"<?xml version="1.0"?><!DOCTYPE html [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><html><body><h1>Chapter One</h1><p>Typography &xxe; matters.</p></body></html>"#,
            ),
        ]);
        let p_epub = probe_bytes_v3(&epub_zip, "epub");
        assert_eq!(p_epub.domain, AssetDomain::TextCode);
        assert_eq!(p_epub.subtype, AssetSubtype::EbookComic);
        assert_ne!(p_epub.traits & trait_bits::EBOOK_SPREAD, 0);
        assert_eq!(p_epub.domain_meta.as_ref().unwrap().page_count, Some(1));
        assert!(matches!(
            p_epub.embedded_preview,
            Some(EmbeddedPreviewLoc::ZipEntry { ref entry, .. }) if entry == "OEBPS/cover.png"
        ));
        let epub_txt = p_epub.extracted_text.as_deref().unwrap();
        assert!(epub_txt.contains("Chapter One") && epub_txt.contains("Typography"));
        assert!(!epub_txt.contains("/etc/passwd") && !epub_txt.contains("DOCTYPE"));

        // 2. CBZ >= 70% images with natural numeric sorting (page_2 before page_10)
        let cbz_zip = build_stored_zip(&[
            ("page_10.png", min_png),
            ("page_2.png", min_png),
            ("page_1.png", min_png),
            ("page_3.png", min_png),
            ("ComicInfo.xml", b"<ComicInfo/>"),
        ]);
        let p_cbz = probe_bytes_v3(&cbz_zip, "cbz");
        assert_eq!(p_cbz.subtype, AssetSubtype::EbookComic);
        assert_ne!(p_cbz.traits & trait_bits::EBOOK_SPREAD, 0);
        assert_eq!(p_cbz.domain_meta.as_ref().unwrap().page_count, Some(4));
        assert!(matches!(
            p_cbz.embedded_preview,
            Some(EmbeddedPreviewLoc::ZipEntry { ref entry, .. }) if entry == "page_1.png"
        ));

        // 3. DOCX with docProps/thumbnail.jpeg + XXE attempt
        let docx_zip = build_stored_zip(&[
            ("docProps/thumbnail.jpeg", b"\xFF\xD8\xFF\xE0\x00\x10JFIF"),
            ("docProps/app.xml", b"<Properties><Pages>7</Pages></Properties>"),
            (
                "word/document.xml",
                br#"<?xml version="1.0"?><!DOCTYPE w [<!ENTITY secret SYSTEM "file:///etc/hosts">]><w:document><w:body><w:p><w:r><w:t>Quarterly Roadmap</w:t></w:r></w:p></w:body></w:document>"#,
            ),
        ]);
        let p_docx = probe_bytes_v3(&docx_zip, "docx");
        assert_eq!(p_docx.subtype, AssetSubtype::DocumentPdf);
        assert_ne!(p_docx.traits & trait_bits::READABLE_TEXT, 0);
        assert_eq!(p_docx.domain_meta.as_ref().unwrap().page_count, Some(7));
        assert!(p_docx.extracted_text.as_deref().unwrap().contains("Quarterly Roadmap"));
        assert!(!p_docx.extracted_text.as_deref().unwrap().contains("/etc/hosts"));

        // 4. SRT & ASS timed subtitles -> text_segments populated
        let srt = b"1\n00:00:01,500 --> 00:00:04,250\nHello <i>world</i>!\n\n2\n00:00:05,000 --> 00:00:08,000\nSecond line.\n";
        let p_srt = probe_bytes_v3(srt, "srt");
        assert_eq!(p_srt.subtype, AssetSubtype::MarkdownNote);
        assert_ne!(p_srt.traits & trait_bits::TIMED_SUBTITLE, 0);
        assert_eq!(p_srt.text_source_kind.as_deref(), Some("subtitle"));
        assert_eq!(p_srt.text_segments.len(), 2);
        assert_eq!(p_srt.text_segments[0].ts_start_sec, Some(1.5));
        assert_eq!(p_srt.text_segments[0].ts_end_sec, Some(4.25));
        assert_eq!(p_srt.text_segments[0].text, "Hello world!");

        let ass = b"[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:10.50,0:00:13.00,Default,,0,0,0,,{\\b1}Line A\\NLine B\n";
        let p_ass = probe_bytes_v3(ass, "ass");
        assert_eq!(p_ass.text_segments.len(), 1);
        assert_eq!(p_ass.text_segments[0].ts_start_sec, Some(10.5));
        assert!(p_ass.text_segments[0].text.contains("Line A"));

        // 5. Shader `.metal` & prompt `.prompt`
        let p_metal = probe_bytes_v3(b"fragment float4 main_fs() { return float4(1.0); }", "metal");
        assert_eq!(p_metal.domain, AssetDomain::CreativeAi);
        assert_eq!(p_metal.subtype, AssetSubtype::ShaderCode);
        assert_ne!(p_metal.traits & trait_bits::SHADER_LIVE, 0);
        assert_eq!(p_metal.domain_meta.as_ref().unwrap().code_lang.as_deref(), Some("metal"));

        let p_prompt = probe_bytes_v3(b"Cinematic portrait of {{subject}} in {{lighting}}", "prompt");
        assert_eq!(p_prompt.subtype, AssetSubtype::PromptTemplate);
        assert_ne!(p_prompt.traits & trait_bits::PROMPT_TEMPLATE, 0);

        // 6. Generic `.zip` ArchiveProbeMeta + Android APK / iOS IPA exclusion
        let gen_zip = build_stored_zip(&[
            ("preview.png", min_png),
            ("src/main.rs", b"fn main() {}"),
            ("assets/logo.svg", b"<svg/>"),
        ]);
        let p_zip = probe_bytes_v3(&gen_zip, "zip");
        assert_eq!(p_zip.domain, AssetDomain::WebArchive);
        assert_eq!(p_zip.card_grammar, CardGrammar::ArchiveContainer);
        assert_ne!(p_zip.traits & trait_bits::ARCHIVE_INSPECTABLE, 0);
        assert_eq!(p_zip.text_source_kind.as_deref(), Some("archive_names"));
        assert!(p_zip.extracted_text.as_deref().unwrap().contains("src/main.rs"));
        assert!(matches!(
            p_zip.embedded_preview,
            Some(EmbeddedPreviewLoc::ZipEntry { ref entry, .. }) if entry == "preview.png"
        ));

        let apk_zip = build_stored_zip(&[
            ("AndroidManifest.xml", b"<manifest/>"),
            ("classes.dex", b"dex\n035\0"),
        ]);
        let p_apk = probe_bytes_v3(&apk_zip, "zip");
        assert_eq!(p_apk.traits & trait_bits::ARCHIVE_INSPECTABLE, 0);
        assert!(p_apk.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap().contains("\"isAppPackage\":true"));

        let ipa_zip = build_stored_zip(&[
            ("Payload/MyApp.app/Info.plist", b"bplist00"),
            ("Payload/MyApp.app/MyApp", b"\xCF\xFA\xED\xFE"),
        ]);
        let p_ipa = probe_bytes_v3(&ipa_zip, "zip");
        assert_eq!(p_ipa.traits & trait_bits::ARCHIVE_INSPECTABLE, 0);
    }

    #[test]
    fn wave1_meta_probe_silent_alpha_video_webp_comfyui_glb_mtlx_and_cjk_prompt() {
        // 1. Silent MKV with AlphaMode=1 clears HAS_AUDIO, sets HAS_ALPHA | VFX_OVERLAY, persists video meta_json
        fn ebml_elem(id: &[u8], body: &[u8]) -> Vec<u8> {
            let mut out = id.to_vec();
            let len = body.len();
            if len < 127 {
                out.push(0x80 | (len as u8));
            } else {
                out.push(0x40 | ((len >> 8) as u8));
                out.push((len & 0xFF) as u8);
            }
            out.extend_from_slice(body);
            out
        }
        let hdr = ebml_elem(&[0x1A, 0x45, 0xDF, 0xA3], &ebml_elem(&[0x42, 0x82], b"matroska"));
        let info = ebml_elem(
            &[0x15, 0x49, 0xA9, 0x66],
            &[
                ebml_elem(&[0x2A, 0xD7, 0xB1], &1_000_000u32.to_be_bytes()),
                ebml_elem(&[0x44, 0x89], &3_000.0f64.to_be_bytes()),
            ]
            .concat(),
        );
        let vid_body = [
            ebml_elem(&[0xB0], &1920u16.to_be_bytes()),
            ebml_elem(&[0xBA], &1080u16.to_be_bytes()),
            ebml_elem(&[0x53, 0xC0], &[1u8]), // AlphaMode=1
        ]
        .concat();
        let trk = ebml_elem(
            &[0xAE],
            &[
                ebml_elem(&[0x83], &[1u8]),
                ebml_elem(&[0x86], b"V_VP9"),
                ebml_elem(&[0x23, 0xE3, 0x83], &41_708_333u32.to_be_bytes()), // ~23.976 fps
                ebml_elem(&[0xE0], &vid_body),
            ]
            .concat(),
        );
        let mkv = [
            hdr,
            ebml_elem(
                &[0x18, 0x53, 0x80, 0x67],
                &[info, ebml_elem(&[0x16, 0x54, 0xAE, 0x6B], &trk)].concat(),
            ),
        ]
        .concat();
        let pv = probe_bytes_v3(&mkv, "mkv");
        assert_eq!(pv.traits & trait_bits::HAS_AUDIO, 0, "silent video must clear HAS_AUDIO");
        assert_ne!(pv.traits & trait_bits::HAS_ALPHA, 0);
        assert_ne!(pv.traits & trait_bits::VFX_OVERLAY, 0);
        let mj = pv.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap();
        let mv: serde_json::Value = serde_json::from_str(mj).unwrap();
        assert!((mv["fps"].as_f64().unwrap() - 23.98).abs() < 0.05);
        assert_eq!(mv["videoCodec"], serde_json::json!("vp9"));
        assert_eq!(mv["hasAudio"], serde_json::json!(false));
        assert_eq!(mv["hasAlpha"], serde_json::json!(true));

        // 2. Static WebP with ComfyUI `Prompt:` in EXIF TAG_IMAGE_DESCRIPTION (0x010E)
        let wf_desc = b"Prompt: {\"1\":{\"class_type\":\"CLIPTextEncode\",\"inputs\":{\"text\":\"cyberpunk samurai\"}},\"2\":{\"class_type\":\"KSampler\",\"inputs\":{\"positive\":[\"1\",0],\"seed\":987654321,\"steps\":25,\"cfg\":7.5,\"sampler_name\":\"euler\"}}}\0";
        // Minimal little-endian TIFF with 1 IFD0 entry: tag 0x010E (ASCII)
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II\x2A\x00");
        tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 offset
        tiff.extend_from_slice(&1u16.to_le_bytes()); // 1 entry
        tiff.extend_from_slice(&0x010Eu16.to_le_bytes()); // TAG_IMAGE_DESCRIPTION
        tiff.extend_from_slice(&2u16.to_le_bytes()); // ASCII
        tiff.extend_from_slice(&(wf_desc.len() as u32).to_le_bytes());
        tiff.extend_from_slice(&(8 + 2 + 12 + 4u32).to_le_bytes()); // value offset
        tiff.extend_from_slice(&0u32.to_le_bytes()); // next IFD
        tiff.extend_from_slice(wf_desc);
        let mut exif_chunk = b"EXIF".to_vec();
        exif_chunk.extend_from_slice(&(tiff.len() as u32).to_le_bytes());
        exif_chunk.extend_from_slice(&tiff);
        if tiff.len() % 2 == 1 {
            exif_chunk.push(0);
        }
        let mut webp = b"RIFF".to_vec();
        webp.extend_from_slice(&((4 + exif_chunk.len()) as u32).to_le_bytes());
        webp.extend_from_slice(b"WEBP");
        webp.extend_from_slice(&exif_chunk);
        let pw = probe_bytes_v3(&webp, "webp");
        assert_eq!(pw.domain, AssetDomain::Visual2d, "static webp must downgrade to Visual2d");
        assert_eq!(pw.traits & trait_bits::ANIMATED, 0, "static webp must clear ANIMATED");
        let ai = pw.base.ai.as_ref().expect("ComfyUI EXIF workflow must parse");
        assert_eq!(ai.generator.as_deref(), Some("comfyui"));
        assert!(ai.prompt.contains("cyberpunk samurai"));
        assert_eq!(ai.seed.as_deref(), Some("987654321"));

        // 3. Standalone GLB PBR slots mask
        let gltf_json = br#"{"asset":{"version":"2.0"},"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicRoughnessTexture":{"index":1}},"normalTexture":{"index":2},"emissiveTexture":{"index":3}}]}"#;
        let mut json_padded = gltf_json.to_vec();
        while json_padded.len() % 4 != 0 {
            json_padded.push(b' ');
        }
        let mut glb = Vec::new();
        glb.extend_from_slice(b"glTF");
        glb.extend_from_slice(&2u32.to_le_bytes());
        glb.extend_from_slice(&((12 + 8 + json_padded.len()) as u32).to_le_bytes());
        glb.extend_from_slice(&(json_padded.len() as u32).to_le_bytes());
        glb.extend_from_slice(b"JSON");
        glb.extend_from_slice(&json_padded);
        let p_glb = probe_bytes_v3(&glb, "glb");
        let glb_pbr = p_glb.domain_meta.as_ref().unwrap().pbr_slots_mask;
        assert_ne!(glb_pbr & (1 << 0), 0, "baseColor");
        assert_ne!(glb_pbr & (1 << 1), 0, "normal");
        assert_ne!(glb_pbr & (1 << 2), 0, "roughness");
        assert_ne!(glb_pbr & (1 << 3), 0, "metallic");
        assert_ne!(glb_pbr & (1 << 6), 0, "emissive");

        // 4. MaterialX `.mtlx` PBR slots & XXE immunity
        let mtlx = br#"<?xml version="1.0"?><materialx version="1.38"><image name="tex_bc" type="color3"><input name="file" type="filename" value="wood_albedo.png"/></image><image name="tex_n" type="vector3"><input name="file" type="filename" value="wood_normal.png"/></image><image name="tex_r" type="float"><input name="file" type="filename" value="wood_roughness.png"/></image></materialx>"#;
        let p_mtlx = probe_bytes_v3(mtlx, "mtlx");
        let mtlx_mask = p_mtlx.domain_meta.as_ref().unwrap().pbr_slots_mask;
        assert_ne!(mtlx_mask & (1 << 0), 0);
        assert_ne!(mtlx_mask & (1 << 1), 0);
        assert_ne!(mtlx_mask & (1 << 2), 0);

        // 5. Unicode/CJK `{{var:default}}` prompt template detection
        let p_cjk = probe_bytes_v3("海报主体：{{主题:赛博朋克}}，光影：{{光线:霓虹}}".as_bytes(), "md");
        assert_eq!(p_cjk.subtype, AssetSubtype::PromptTemplate);
        assert_ne!(p_cjk.traits & trait_bits::PROMPT_TEMPLATE, 0);
    }

    #[test]
    fn wave1a_meta_probe_ascii_stl_large_obj_usdz_cd_and_woff2() {
        // 1. ASCII STL triangle count
        let ascii_stl = b"solid prism\n\
            facet normal 0 0 1\n  outer loop\n    vertex 0 0 0\n    vertex 1 0 0\n    vertex 0 1 0\n  endloop\nendfacet\n\
            facet normal 0 0 -1\n  outer loop\n    vertex 0 0 1\n    vertex 0 1 1\n    vertex 1 0 1\n  endloop\nendfacet\n\
            facet normal 1 0 0\n  outer loop\n    vertex 1 0 0\n    vertex 1 0 1\n    vertex 1 1 0\n  endloop\nendfacet\n\
            endsolid prism\n";
        let p_stl = probe_bytes_v3(ascii_stl, "stl");
        let m_stl = p_stl.base.model3d.as_ref().expect("ASCII STL must parse");
        assert_eq!(m_stl.format, "stl");
        assert_eq!(m_stl.triangles, 3);
        assert_eq!(p_stl.domain_meta.as_ref().and_then(|d| d.mesh_triangles), Some(3));

        // 2. Large OBJ (> 4.5 MiB of vertices BEFORE face definitions!)
        let mut obj = String::with_capacity(5 * 1024 * 1024);
        obj.push_str("mtllib hero.mtl\no HeroMesh\nusemtl ArmorMat\n");
        // Each line is ~24 bytes -> 200,000 lines ≈ 4.8 MiB (> old 4 MiB cap)
        for i in 0..200_000u32 {
            obj.push_str(&format!("v {i}.000 1.234 5.678\n"));
        }
        obj.push_str("f 1 2 3\nf 1 2 3 4 # quad = 2 tris\n");
        assert!(obj.len() > 4 * 1024 * 1024);
        let p_obj = probe_bytes_v3(obj.as_bytes(), "obj");
        let m_obj = p_obj.base.model3d.as_ref().expect("large OBJ must parse");
        assert_eq!(m_obj.triangles, 3, "faces past 4 MiB must be counted");
        assert_eq!(p_obj.domain_meta.as_ref().and_then(|d| d.mesh_triangles), Some(3));
        assert_eq!(p_obj.domain_meta.as_ref().and_then(|d| d.mesh_materials), Some(1));
        let obj_meta: serde_json::Value = serde_json::from_str(
            p_obj.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap(),
        )
        .unwrap();
        assert_eq!(obj_meta["vertices"], serde_json::json!(200_000));

        // 3. USDZ Central Directory probe with >64 KiB first entry so prefix-only scan would miss trailing assets
        let big_dummy = vec![0x41u8; 80 * 1024];
        let usdz_bytes = build_stored_zip(&[
            ("scene.usdc", big_dummy.as_slice()),
            ("textures/wood_baseColor.png", b"\x89PNG\r\n\x1a\n".as_slice()),
            ("textures/wood_normal.png", b"\x89PNG\r\n\x1a\n".as_slice()),
            ("materials/wood.mtlx", b"<materialx/>".as_slice()),
            ("sub/extra.usda", b"#usda 1.0\n".as_slice()),
        ]);
        let p_usdz = probe_bytes_v3(&usdz_bytes, "usdz");
        let m_usdz = p_usdz.base.model3d.as_ref().expect("USDZ must parse");
        assert_eq!(m_usdz.format, "usdz");
        assert_eq!(m_usdz.meshes, 2, "must count both scene.usdc and trailing sub/extra.usda");
        assert_eq!(m_usdz.materials, 1);
        assert_ne!(m_usdz.pbr_slots_mask & (1 << 0), 0, "baseColor slot from CD");
        assert_ne!(m_usdz.pbr_slots_mask & (1 << 1), 0, "normal slot from CD");
        let usdz_meta: serde_json::Value = serde_json::from_str(
            p_usdz.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap(),
        )
        .unwrap();
        assert_eq!(usdz_meta["usdEntries"], serde_json::json!(2));
        assert_eq!(usdz_meta["textureCount"], serde_json::json!(2));
        assert_eq!(usdz_meta["entryCount"], serde_json::json!(5));

        // 4. WOFF2 Brotli decompression & table parsing on macOS (libcompression)
        #[cfg(target_os = "macos")]
        {
            // Minimal OpenType `name` table with Windows English (0x0409) Family "TroveWoff2"
            let fam_utf16: Vec<u8> = "TroveWoff2"
                .encode_utf16()
                .flat_map(|u| u.to_be_bytes())
                .collect();
            let mut name_tbl = Vec::new();
            name_tbl.extend_from_slice(&0u16.to_be_bytes()); // format
            name_tbl.extend_from_slice(&1u16.to_be_bytes()); // count
            name_tbl.extend_from_slice(&(6u16 + 12u16).to_be_bytes()); // stringOffset
            // NameRecord: pid=3, eid=1, lid=0x0409, nid=1, len, off=0
            name_tbl.extend_from_slice(&3u16.to_be_bytes());
            name_tbl.extend_from_slice(&1u16.to_be_bytes());
            name_tbl.extend_from_slice(&0x0409u16.to_be_bytes());
            name_tbl.extend_from_slice(&1u16.to_be_bytes());
            name_tbl.extend_from_slice(&(fam_utf16.len() as u16).to_be_bytes());
            name_tbl.extend_from_slice(&0u16.to_be_bytes());
            name_tbl.extend_from_slice(&fam_utf16);

            // Minimal `OS/2` table (64 bytes): weight=700, italic bit set in fsSelection
            let mut os2_tbl = vec![0u8; 64];
            os2_tbl[4..6].copy_from_slice(&700u16.to_be_bytes());
            os2_tbl[62..64].copy_from_slice(&0x0001u16.to_be_bytes());

            // Minimal `fvar` table: 1 axis `wght` (100..900, default 400)
            let mut fvar_tbl = Vec::new();
            fvar_tbl.extend_from_slice(&[0, 1, 0, 0]); // major/minor
            fvar_tbl.extend_from_slice(&16u16.to_be_bytes()); // axesArrayOffset
            fvar_tbl.extend_from_slice(&2u16.to_be_bytes()); // reserved
            fvar_tbl.extend_from_slice(&1u16.to_be_bytes()); // axisCount
            fvar_tbl.extend_from_slice(&20u16.to_be_bytes()); // axisSize
            fvar_tbl.extend_from_slice(&0u16.to_be_bytes()); // instanceCount
            fvar_tbl.extend_from_slice(&0u16.to_be_bytes()); // instanceSize
            fvar_tbl.extend_from_slice(b"wght");
            fvar_tbl.extend_from_slice(&(100i32 << 16).to_be_bytes());
            fvar_tbl.extend_from_slice(&(400i32 << 16).to_be_bytes());
            fvar_tbl.extend_from_slice(&(900i32 << 16).to_be_bytes());
            fvar_tbl.extend_from_slice(&0u32.to_be_bytes()); // flags + nameID

            let mut raw_stream = Vec::new();
            raw_stream.extend_from_slice(&name_tbl);
            raw_stream.extend_from_slice(&os2_tbl);
            raw_stream.extend_from_slice(&fvar_tbl);

            let compressed = super::font::test_compress_brotli(&raw_stream)
                .expect("macOS libcompression Brotli encode");

            fn push_u128(out: &mut Vec<u8>, v: u32) {
                if v < 128 {
                    out.push(v as u8);
                } else {
                    out.push(((v >> 7) as u8) | 0x80);
                    out.push((v & 0x7F) as u8);
                }
            }

            let mut dir = Vec::new();
            // known tag indices: name=5, OS/2=6, fvar=47 (transform version 0 = null transform)
            dir.push(5u8);
            push_u128(&mut dir, name_tbl.len() as u32);
            dir.push(6u8);
            push_u128(&mut dir, os2_tbl.len() as u32);
            dir.push(47u8);
            push_u128(&mut dir, fvar_tbl.len() as u32);

            let total_len = 48 + dir.len() + compressed.len();
            let mut woff2 = vec![0u8; 48];
            woff2[0..4].copy_from_slice(b"wOF2");
            woff2[4..8].copy_from_slice(&[0x00, 0x01, 0x00, 0x00]); // TrueType flavor
            woff2[8..12].copy_from_slice(&(total_len as u32).to_be_bytes());
            woff2[12..14].copy_from_slice(&3u16.to_be_bytes()); // numTables = 3
            woff2[16..20].copy_from_slice(&(raw_stream.len() as u32).to_be_bytes());
            woff2[20..24].copy_from_slice(&(compressed.len() as u32).to_be_bytes());
            woff2.extend_from_slice(&dir);
            woff2.extend_from_slice(&compressed);

            let pw2 = probe_bytes_v3(&woff2, "woff2");
            let font = pw2.base.font.as_ref().expect("WOFF2 must parse tables");
            assert_eq!(font.format.as_deref(), Some("woff2"));
            assert_eq!(font.family.as_deref(), Some("TroveWoff2"));
            assert_eq!(font.weight_class, Some(700));
            assert!(font.is_italic);
            assert!(font.is_variable);
            assert_eq!(font.axes, vec!["wght".to_string()]);
        }
    }

    #[test]
    fn regression_cjk_utf8_boundaries_and_non_finite_subtitle_ts() {
        // 1. doc_text XML entity scan with CJK straddling byte offset i + 16
        let cjk_xml = "<p>R&D研发部门的日常工作记录与产品设计&amp;测试</p>";
        let stripped = super::doc_text::strip_xml_dtd_and_extract_text(cjk_xml, 1024);
        assert!(stripped.contains("R&D研发部门"));
        assert!(stripped.contains("产品设计&测试"));

        // 2. Non-finite subtitle timestamps rejected cleanly
        let bad_srt = "1\n00:00:NaN --> 00:00:inf\nHello\n\n2\n00:00:01,000 --> 00:00:05,000\nWorld\n";
        let probed_srt = probe_bytes_v3(bad_srt.as_bytes(), "srt");
        assert_eq!(probed_srt.text_segments.len(), 1);
        assert_eq!(probed_srt.text_segments[0].ts_start_sec, Some(1.0));
        assert_eq!(probed_srt.text_segments[0].ts_end_sec, Some(5.0));

        // 3. Non-ASCII / lossy-UTF8 EXIF datetime & timezone offset must not panic
        assert_eq!(
            super::exif_tiff::parse_exif_datetime_ms("2024年01月02日 12:34:56", None),
            None
        );
        assert_eq!(
            super::exif_tiff::parse_exif_datetime_ms("\u{FFFD}2024:01:02 12:34:56", None),
            None
        );
        assert!(
            super::exif_tiff::parse_exif_datetime_ms("2024:01:02 12:34:56", Some("+08时00分"))
                .is_some()
        );

        // 4. Non-ASCII UCS category label must not panic
        assert_eq!(super::audio::ucs_v82_category_label("中文音效"), None);
        assert_eq!(super::audio::ucs_v82_category_label("🔥"), None);
        assert!(super::audio::ucs_v82_category_label("DOORWood").is_some());
    }

    // --- Helper builders for synthetic C2PA JUMBF / CBOR / COSE_Sign1 / DER X.509 ---

    fn cbor_enc_hdr(major: u8, n: u64, out: &mut Vec<u8>) {
        let m = major << 5;
        if n <= 23 {
            out.push(m | (n as u8));
        } else if n <= 0xFF {
            out.push(m | 24);
            out.push(n as u8);
        } else if n <= 0xFFFF {
            out.push(m | 25);
            out.extend_from_slice(&(n as u16).to_be_bytes());
        } else {
            out.push(m | 26);
            out.extend_from_slice(&(n as u32).to_be_bytes());
        }
    }

    fn cbor_enc_text(s: &str, out: &mut Vec<u8>) {
        cbor_enc_hdr(3, s.len() as u64, out);
        out.extend_from_slice(s.as_bytes());
    }

    fn cbor_enc_bytes(b: &[u8], out: &mut Vec<u8>) {
        cbor_enc_hdr(2, b.len() as u64, out);
        out.extend_from_slice(b);
    }

    fn cbor_enc_neg(v: i64, out: &mut Vec<u8>) {
        assert!(v < 0);
        cbor_enc_hdr(1, (-1 - v) as u64, out);
    }

    fn der_tlv(tag: u8, content: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        let len = content.len();
        if len < 0x80 {
            out.push(len as u8);
        } else if len <= 0xFF {
            out.push(0x81);
            out.push(len as u8);
        } else {
            out.push(0x82);
            out.extend_from_slice(&(len as u16).to_be_bytes());
        }
        out.extend_from_slice(content);
        out
    }

    fn der_name(org: &str, cn: &str) -> Vec<u8> {
        let mut rdns = Vec::new();
        // O (2.5.4.10)
        let mut atv_o = der_tlv(0x06, &[0x55, 0x04, 0x0A]);
        atv_o.extend_from_slice(&der_tlv(0x0C, org.as_bytes()));
        rdns.extend_from_slice(&der_tlv(0x31, &der_tlv(0x30, &atv_o)));
        // CN (2.5.4.3)
        let mut atv_cn = der_tlv(0x06, &[0x55, 0x04, 0x03]);
        atv_cn.extend_from_slice(&der_tlv(0x0C, cn.as_bytes()));
        rdns.extend_from_slice(&der_tlv(0x31, &der_tlv(0x30, &atv_cn)));
        der_tlv(0x30, &rdns)
    }

    fn make_synthetic_x509(
        issuer_o: &str,
        issuer_cn: &str,
        subj_o: &str,
        subj_cn: &str,
        not_before_utc: &[u8],
        not_after_utc: &[u8],
    ) -> Vec<u8> {
        let mut tbs_body = Vec::new();
        tbs_body.extend_from_slice(&der_tlv(0xA0, &der_tlv(0x02, &[2]))); // v3
        tbs_body.extend_from_slice(&der_tlv(0x02, &[0x01, 0x02, 0x03])); // serial
        tbs_body.extend_from_slice(&der_tlv(0x30, &der_tlv(0x06, &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))); // sigAlg
        tbs_body.extend_from_slice(&der_name(issuer_o, issuer_cn));
        let mut val_body = der_tlv(0x17, not_before_utc);
        val_body.extend_from_slice(&der_tlv(0x17, not_after_utc));
        tbs_body.extend_from_slice(&der_tlv(0x30, &val_body));
        tbs_body.extend_from_slice(&der_name(subj_o, subj_cn));
        tbs_body.extend_from_slice(&der_tlv(0x30, &der_tlv(0x03, &[0x00, 0x04, 0xAA, 0xBB]))); // SPKI
        let tbs = der_tlv(0x30, &tbs_body);

        let mut cert_body = tbs;
        cert_body.extend_from_slice(&der_tlv(0x30, &der_tlv(0x06, &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])));
        cert_body.extend_from_slice(&der_tlv(0x03, &[0x00, 0xDE, 0xAD, 0xBE, 0xEF]));
        der_tlv(0x30, &cert_body)
    }

    fn make_jumbf_box(typ: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let total = (8 + body.len()) as u32;
        let mut out = Vec::with_capacity(total as usize);
        out.extend_from_slice(&total.to_be_bytes());
        out.extend_from_slice(typ);
        out.extend_from_slice(body);
        out
    }

    fn make_jumd_box(uuid: [u8; 16], label: &str) -> Vec<u8> {
        let mut body = Vec::new();
        body.extend_from_slice(&uuid);
        body.push(0x03); // Requestable + Label present
        body.extend_from_slice(label.as_bytes());
        body.push(0);
        make_jumbf_box(b"jumd", &body)
    }

    fn build_synthetic_c2pa_jumbf(
        claim_gen_name: &str,
        claim_gen_ver: &str,
        action_name: &str,
        source_uri: &str,
        certs: &[Vec<u8>],
        signed_gen_time: Option<&[u8]>,
    ) -> Vec<u8> {
        const UUID_MANIFEST: [u8; 16] = [
            0x63, 0x32, 0x6d, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_CLAIM: [u8; 16] = [
            0x63, 0x32, 0x63, 0x6c, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_SIG: [u8; 16] = [
            0x63, 0x32, 0x63, 0x73, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_CBOR: [u8; 16] = [
            0x63, 0x62, 0x6f, 0x72, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];

        // 1. c2pa.actions CBOR
        let mut act_cbor = Vec::new();
        cbor_enc_hdr(5, 1, &mut act_cbor);
        cbor_enc_text("actions", &mut act_cbor);
        cbor_enc_hdr(4, 1, &mut act_cbor);
        cbor_enc_hdr(5, 2, &mut act_cbor);
        cbor_enc_text("action", &mut act_cbor);
        cbor_enc_text(action_name, &mut act_cbor);
        cbor_enc_text("digitalSourceType", &mut act_cbor);
        cbor_enc_text(source_uri, &mut act_cbor);

        let mut act_super = make_jumd_box(UUID_CBOR, "c2pa.actions");
        act_super.extend_from_slice(&make_jumbf_box(b"cbor", &act_cbor));
        let act_box = make_jumbf_box(b"jumb", &act_super);

        // 2. c2pa.claim CBOR
        let mut claim_cbor = Vec::new();
        cbor_enc_hdr(5, 1, &mut claim_cbor);
        cbor_enc_text("claim_generator_info", &mut claim_cbor);
        cbor_enc_hdr(4, 1, &mut claim_cbor);
        cbor_enc_hdr(5, 2, &mut claim_cbor);
        cbor_enc_text("name", &mut claim_cbor);
        cbor_enc_text(claim_gen_name, &mut claim_cbor);
        cbor_enc_text("version", &mut claim_cbor);
        cbor_enc_text(claim_gen_ver, &mut claim_cbor);

        let mut claim_super = make_jumd_box(UUID_CLAIM, "c2pa.claim");
        claim_super.extend_from_slice(&make_jumbf_box(b"cbor", &claim_cbor));
        let claim_box = make_jumbf_box(b"jumb", &claim_super);

        // 3. c2pa.signature COSE_Sign1 (Tag 18)
        let mut prot = Vec::new();
        cbor_enc_hdr(5, 2, &mut prot);
        cbor_enc_hdr(0, 1, &mut prot); // alg
        cbor_enc_neg(-7, &mut prot); // ES256
        cbor_enc_hdr(0, 33, &mut prot); // x5chain
        cbor_enc_hdr(4, certs.len() as u64, &mut prot);
        for c in certs {
            cbor_enc_bytes(c, &mut prot);
        }

        let mut unprot = Vec::new();
        if let Some(gt) = signed_gen_time {
            cbor_enc_hdr(5, 1, &mut unprot);
            cbor_enc_text("sigTst", &mut unprot);
            cbor_enc_hdr(5, 1, &mut unprot);
            cbor_enc_text("tstTokens", &mut unprot);
            cbor_enc_hdr(4, 1, &mut unprot);
            cbor_enc_hdr(5, 1, &mut unprot);
            cbor_enc_text("val", &mut unprot);
            let tst_der = der_tlv(0x30, &der_tlv(0x18, gt));
            cbor_enc_bytes(&tst_der, &mut unprot);
        } else {
            cbor_enc_hdr(5, 0, &mut unprot);
        }

        let mut cose = Vec::new();
        cbor_enc_hdr(6, 18, &mut cose); // Tag 18 COSE_Sign1
        cbor_enc_hdr(4, 4, &mut cose);
        cbor_enc_bytes(&prot, &mut cose);
        cose.extend_from_slice(&unprot);
        cose.push(0xF6); // null payload
        cbor_enc_bytes(&[0x42u8; 64], &mut cose);

        let mut sig_super = make_jumd_box(UUID_SIG, "c2pa.signature");
        sig_super.extend_from_slice(&make_jumbf_box(b"cbor", &cose));
        let sig_box = make_jumbf_box(b"jumb", &sig_super);

        // Wrap inside manifest (`c2ma`) inside manifest store (`c2pa`)
        let mut manifest_body = make_jumd_box(UUID_MANIFEST, "urn:uuid:test-manifest-1");
        manifest_body.extend_from_slice(&act_box);
        manifest_body.extend_from_slice(&claim_box);
        manifest_body.extend_from_slice(&sig_box);
        let manifest_box = make_jumbf_box(b"jumb", &manifest_body);

        let mut store_body = make_jumd_box([0x63, 0x32, 0x70, 0x61, 0, 0x11, 0, 0x10, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71], "c2pa");
        store_body.extend_from_slice(&manifest_box);
        make_jumbf_box(b"jumb", &store_body)
    }

    #[test]
    fn wave2_c2pa_jumbf_cbor_x509_jpeg_png_webp_mp4_and_fuzz_safety() {
        let root_ca = make_synthetic_x509(
            "Leica Root CA",
            "Leica Root",
            "Leica Root CA",
            "Leica Root",
            b"240101000000Z",
            b"350101000000Z",
        );
        let leaf = make_synthetic_x509(
            "Leica Root CA",
            "Leica Root",
            "Leica Camera AG",
            "M11-P Signer",
            b"250101000000Z",
            b"300101000000Z",
        );
        let jumbf_cam = build_synthetic_c2pa_jumbf(
            "Leica M11-P",
            "2.1",
            "c2pa.created",
            "http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture",
            &[leaf.clone(), root_ca.clone()],
            Some(b"20260501102030Z"),
        );

        // 1. JPEG split across 2 APP11 JPEG XT packets (En=1, Z=1 and Z=2)
        let split_at = (jumbf_cam.len() / 2).max(16);
        let mut pkt1 = Vec::new();
        pkt1.extend_from_slice(b"JP");
        pkt1.extend_from_slice(&1u16.to_be_bytes());
        pkt1.extend_from_slice(&1u32.to_be_bytes());
        pkt1.extend_from_slice(&jumbf_cam[..split_at]);

        let mut pkt2 = Vec::new();
        pkt2.extend_from_slice(b"JP");
        pkt2.extend_from_slice(&1u16.to_be_bytes());
        pkt2.extend_from_slice(&2u32.to_be_bytes());
        pkt2.extend_from_slice(&jumbf_cam[..8]); // repeated LBox/TBox per ISO 19566-5 Annex B
        pkt2.extend_from_slice(&jumbf_cam[split_at..]);

        let mut jpg = vec![0xFF, 0xD8];
        for pkt in [&pkt1, &pkt2] {
            jpg.extend_from_slice(&[0xFF, 0xEB]);
            jpg.extend_from_slice(&((pkt.len() + 2) as u16).to_be_bytes());
            jpg.extend_from_slice(pkt);
        }
        jpg.extend_from_slice(&[0xFF, 0xD9]);

        let p_jpg = probe_bytes_v3_with_name(&jpg, "jpg", Some("leica.jpg"));
        assert!(p_jpg.base.has_c2pa);
        assert_ne!(p_jpg.traits & trait_bits::HAS_C2PA, 0);
        let c2pa = p_jpg.base.c2pa.as_ref().expect("parsed C2PA metadata");
        assert_eq!(c2pa.issuer.as_deref(), Some("Leica Camera AG"));
        assert_eq!(c2pa.digital_source_type, "camera");
        assert_eq!(c2pa.claim_generator.as_deref(), Some("Leica M11-P 2.1"));
        assert_eq!(c2pa.actions, vec!["c2pa.created"]);
        assert_eq!(c2pa.signed_at.as_deref(), Some("2026-05-01T10:20:30Z"));
        // P0-02: offline structural parse without Hard Binding / trusted-root crypto MUST NOT claim verified_chain=true!
        assert!(!c2pa.verified_chain);
        assert_eq!(c2pa.trust_status, "unverified");
        assert!(c2pa.cose_summary.as_ref().is_some_and(|cs| cs.chain_structurally_valid));
        // Verify written into asset_domain_meta.meta_json["c2pa"]
        let dm_json: serde_json::Value = serde_json::from_str(
            p_jpg.domain_meta.as_ref().unwrap().meta_json.as_deref().unwrap(),
        )
        .unwrap();
        assert_eq!(dm_json["c2pa"]["hasC2pa"], serde_json::json!(true));
        assert_eq!(dm_json["c2pa"]["digitalSourceType"], serde_json::json!("camera"));
        assert_eq!(dm_json["c2pa"]["issuer"], serde_json::json!("Leica Camera AG"));
        assert_eq!(dm_json["c2pa"]["verifiedChain"], serde_json::json!(false));
        assert_eq!(dm_json["c2pa"]["trustStatus"], serde_json::json!("unverified"));

        // 2. PNG `caBX` with trainedAlgorithmicMedia + single unchained cert => ai_generated, verifiedChain=false
        let ai_leaf = make_synthetic_x509(
            "OpenAI Root",
            "OpenAI CA",
            "OpenAI",
            "ChatGPT Image Signer",
            b"250101000000Z",
            b"300101000000Z",
        );
        let jumbf_ai = build_synthetic_c2pa_jumbf(
            "OpenAI DALL-E",
            "3",
            "c2pa.created",
            "http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia",
            &[ai_leaf],
            Some(b"20260602080000Z"),
        );
        let png = build_synthetic_png(&[(b"caBX", &jumbf_ai)]);
        let p_png = probe_bytes_v3(&png, "png");
        let c_ai = p_png.base.c2pa.as_ref().unwrap();
        assert_eq!(c_ai.digital_source_type, "ai_generated");
        assert_eq!(c_ai.issuer.as_deref(), Some("OpenAI"));
        assert!(!c_ai.verified_chain, "single unchained cert must not claim verifiedChain=true");
        assert_eq!(c_ai.trust_status, "unverified");
        assert_eq!(
            p_png.base.ai.as_ref().and_then(|a| a.generator.as_deref()),
            Some("OpenAI DALL-E 3")
        );

        // 3. WebP `C2PA` chunk with `c2pa.edited` action => digitalSourceType="edited"
        let jumbf_edit = build_synthetic_c2pa_jumbf(
            "Adobe Photoshop",
            "26.0",
            "c2pa.edited",
            "http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture",
            &[leaf, root_ca],
            None,
        );
        let mut webp = Vec::new();
        let riff_payload_len = 4 + 8 + jumbf_edit.len() + (jumbf_edit.len() & 1);
        webp.extend_from_slice(b"RIFF");
        webp.extend_from_slice(&(riff_payload_len as u32).to_be_bytes()); // note: WebP uses LE!
        // Fix LE length
        let le_len = (riff_payload_len as u32).to_le_bytes();
        webp[4..8].copy_from_slice(&le_len);
        webp.extend_from_slice(b"WEBP");
        webp.extend_from_slice(b"C2PA");
        webp.extend_from_slice(&(jumbf_edit.len() as u32).to_le_bytes());
        webp.extend_from_slice(&jumbf_edit);
        if (jumbf_edit.len() & 1) == 1 {
            webp.push(0);
        }
        let p_webp = probe_bytes_v3(&webp, "webp");
        let c_ed = p_webp.base.c2pa.as_ref().unwrap();
        assert_eq!(c_ed.digital_source_type, "edited");
        assert_eq!(c_ed.claim_generator.as_deref(), Some("Adobe Photoshop 26.0"));
        assert!(!c_ed.verified_chain);
        assert_eq!(c_ed.trust_status, "unverified");

        // 4. MP4 top-level `uuid(C2PA_JUMBF_UUID)` box
        let mut mp4 = Vec::new();
        mp4.extend_from_slice(&make_jumbf_box(b"ftyp", b"isom\0\0\x02\0isommp41"));
        let mut uuid_body = Vec::new();
        uuid_body.extend_from_slice(&super::isobmff::C2PA_JUMBF_UUID);
        uuid_body.extend_from_slice(&[0, 0, 0, 0]); // FullBox version/flags
        uuid_body.extend_from_slice(&jumbf_cam);
        mp4.extend_from_slice(&make_jumbf_box(b"uuid", &uuid_body));
        let p_mp4 = probe_bytes_v3(&mp4, "mp4");
        let c_mp4 = p_mp4.base.c2pa.as_ref().unwrap();
        assert_eq!(c_mp4.issuer.as_deref(), Some("Leica Camera AG"));
        assert_eq!(c_mp4.digital_source_type, "camera");
        assert!(!c_mp4.verified_chain);
        assert_eq!(c_mp4.trust_status, "unverified");

        // 5. Malformed / overflow / deeply nested JUMBF & CBOR inputs must never panic
        assert!(super::parse_c2pa_jumbf(&[]).is_none());
        assert!(super::parse_c2pa_jumbf(&[0xFF, 0xFF, 0xFF, 0xFF, b'j', b'u', b'm', b'b']).is_some());
        let mut deep_cbor = vec![0x9F; 128]; // 128 nested indefinite arrays
        deep_cbor.extend_from_slice(&[0xFF; 128]);
        let bad_box = make_jumbf_box(b"jumb", &make_jumbf_box(b"cbor", &deep_cbor));
        let parsed_bad = super::parse_c2pa_jumbf(&bad_box).unwrap();
        assert_eq!(parsed_bad.digital_source_type, "unknown");
        assert!(!parsed_bad.verified_chain);
        assert_eq!(parsed_bad.trust_status, "unverified");
    }

    #[test]
    fn p0_02_c2pa_hard_binding_tampered_shell_self_signed_bmff_and_ingredients() {
        use sha2::{Digest, Sha256};

        const UUID_STORE: [u8; 16] = [
            0x63, 0x32, 0x70, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_MANIFEST: [u8; 16] = [
            0x63, 0x32, 0x6d, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_CLAIM: [u8; 16] = [
            0x63, 0x32, 0x63, 0x6c, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_SIG: [u8; 16] = [
            0x63, 0x32, 0x63, 0x73, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];
        const UUID_CBOR: [u8; 16] = [
            0x63, 0x62, 0x6f, 0x72, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
        ];

        let build_manifest_with_assertions = |manifest_label: &str,
                                              claim_gen: &str,
                                              extra_assertion_boxes: &[Vec<u8>],
                                              certs: &[Vec<u8>],
                                              sig_len: usize|
         -> Vec<u8> {
            let mut claim_cbor = Vec::new();
            cbor_enc_hdr(5, 1, &mut claim_cbor);
            cbor_enc_text("claim_generator", &mut claim_cbor);
            cbor_enc_text(claim_gen, &mut claim_cbor);
            let mut claim_super = make_jumd_box(UUID_CLAIM, "c2pa.claim");
            claim_super.extend_from_slice(&make_jumbf_box(b"cbor", &claim_cbor));
            let claim_box = make_jumbf_box(b"jumb", &claim_super);

            let mut prot = Vec::new();
            cbor_enc_hdr(5, 2, &mut prot);
            cbor_enc_hdr(0, 1, &mut prot);
            cbor_enc_neg(-7, &mut prot); // ES256
            cbor_enc_hdr(0, 33, &mut prot);
            cbor_enc_hdr(4, certs.len() as u64, &mut prot);
            for c in certs {
                cbor_enc_bytes(c, &mut prot);
            }
            let mut cose = Vec::new();
            cbor_enc_hdr(6, 18, &mut cose);
            cbor_enc_hdr(4, 4, &mut cose);
            cbor_enc_bytes(&prot, &mut cose);
            cbor_enc_hdr(5, 0, &mut cose);
            cose.push(0xF6);
            cbor_enc_bytes(&vec![0x55u8; sig_len], &mut cose);
            let mut sig_super = make_jumd_box(UUID_SIG, "c2pa.signature");
            sig_super.extend_from_slice(&make_jumbf_box(b"cbor", &cose));
            let sig_box = make_jumbf_box(b"jumb", &sig_super);

            let mut mbody = make_jumd_box(UUID_MANIFEST, manifest_label);
            for ab in extra_assertion_boxes {
                mbody.extend_from_slice(ab);
            }
            mbody.extend_from_slice(&claim_box);
            mbody.extend_from_slice(&sig_box);
            make_jumbf_box(b"jumb", &mbody)
        };

        let self_signed = make_synthetic_x509(
            "Indie Studio CA",
            "Indie Studio",
            "Indie Studio CA",
            "Indie Studio",
            b"240101000000Z",
            b"350101000000Z",
        );

        // --- A. PNG with c2pa.hash.data Hard Binding + Ingredient lineage + prior manifest ---
        // Build PNG skeleton where `caBX` chunk sits between IHDR and IDAT; compute exact SHA-256 of non-caBX bytes!
        let parent_manifest = build_manifest_with_assertions(
            "urn:uuid:parent-capture-1",
            "Leica M11-P 2.0",
            &[],
            &[self_signed.clone()],
            64,
        );

        // Ingredient CBOR referencing `parent-capture-1`
        let mut ing_cbor = Vec::new();
        cbor_enc_hdr(5, 5, &mut ing_cbor);
        cbor_enc_text("dc:title", &mut ing_cbor);
        cbor_enc_text("raw_capture.dng", &mut ing_cbor);
        cbor_enc_text("dc:format", &mut ing_cbor);
        cbor_enc_text("image/x-adobe-dng", &mut ing_cbor);
        cbor_enc_text("relationship", &mut ing_cbor);
        cbor_enc_text("parentOf", &mut ing_cbor);
        cbor_enc_text("instanceID", &mut ing_cbor);
        cbor_enc_text("xmp:iid:parent-001", &mut ing_cbor);
        cbor_enc_text("c2pa_manifest", &mut ing_cbor);
        cbor_enc_hdr(5, 1, &mut ing_cbor);
        cbor_enc_text("url", &mut ing_cbor);
        cbor_enc_text("self#jumbf=/c2pa/urn:uuid:parent-capture-1", &mut ing_cbor);
        let mut ing_super = make_jumd_box(UUID_CBOR, "c2pa.ingredient.v2");
        ing_super.extend_from_slice(&make_jumbf_box(b"cbor", &ing_cbor));
        let ing_box = make_jumbf_box(b"jumb", &ing_super);

        // Helper to build data hash box with fixed-length 32-byte hash and (start, length) exclusion
        let make_data_hash_box = |excl_start: u64, excl_len: u64, digest: &[u8; 32]| -> Vec<u8> {
            let mut dh = Vec::new();
            cbor_enc_hdr(5, 3, &mut dh);
            cbor_enc_text("alg", &mut dh);
            cbor_enc_text("sha256", &mut dh);
            cbor_enc_text("exclusions", &mut dh);
            cbor_enc_hdr(4, 1, &mut dh);
            cbor_enc_hdr(5, 2, &mut dh);
            cbor_enc_text("start", &mut dh);
            cbor_enc_hdr(0, excl_start, &mut dh);
            cbor_enc_text("length", &mut dh);
            cbor_enc_hdr(0, excl_len, &mut dh);
            cbor_enc_text("hash", &mut dh);
            cbor_enc_bytes(digest, &mut dh);
            let mut sup = make_jumd_box(UUID_CBOR, "c2pa.hash.data");
            sup.extend_from_slice(&make_jumbf_box(b"cbor", &dh));
            make_jumbf_box(b"jumb", &sup)
        };

        // Pass 1: measure PNG prefix + caBX chunk span using placeholder digest
        let idat_payload = b"REAL_ORIGINAL_PIXEL_DATA_1234567890_ABCDEF";
        let build_png_with_hash = |excl_start: u64, excl_len: u64, digest: &[u8; 32], pixels: &[u8]| -> (Vec<u8>, Vec<u8>, u64, u64) {
            let dh_box = make_data_hash_box(excl_start, excl_len, digest);
            let active_manifest = build_manifest_with_assertions(
                "urn:uuid:active-edit-2",
                "Trove Editor 1.0",
                &[ing_box.clone(), dh_box],
                &[self_signed.clone()],
                64,
            );
            let mut store_body = make_jumd_box(UUID_STORE, "c2pa");
            store_body.extend_from_slice(&parent_manifest);
            store_body.extend_from_slice(&active_manifest);
            let jumbf = make_jumbf_box(b"jumb", &store_body);

            let png = build_synthetic_png(&[(b"caBX", &jumbf), (b"IDAT", pixels)]);
            // Locate exact caBX chunk start (8-byte PNG sig + 25-byte IHDR chunk = 33)
            let cabx_start = 33u64;
            let cabx_total_len = (12 + jumbf.len()) as u64;
            (png, jumbf, cabx_start, cabx_total_len)
        };

        let (_png_draft, _, cabx_start, cabx_len) = build_png_with_hash(33, 1024, &[0u8; 32], idat_payload);
        // Re-measure with exact length (since CBOR uint encoding of excl_len is now fixed)
        let (png_sized, _, cabx_start2, cabx_len2) = build_png_with_hash(cabx_start, cabx_len, &[0u8; 32], idat_payload);
        assert_eq!(cabx_start, cabx_start2);
        let mut h = Sha256::new();
        h.update(&png_sized[..cabx_start2 as usize]);
        h.update(&png_sized[(cabx_start2 + cabx_len2) as usize..]);
        let exact_digest: [u8; 32] = h.finalize().into();

        let (valid_png, valid_jumbf, _, _) = build_png_with_hash(cabx_start2, cabx_len2, &exact_digest, idat_payload);
        let probed_valid = probe_bytes_v3(&valid_png, "png");
        let c_valid = probed_valid.base.c2pa.as_ref().expect("valid PNG C2PA");
        assert_eq!(c_valid.hard_binding_status.as_deref(), Some("matched"));
        assert_eq!(
            c_valid.trust_status, "valid_untrusted_root",
            "self-signed chain with intact Hard Binding MUST be valid_untrusted_root"
        );
        assert!(
            !c_valid.verified_chain,
            "self-signed / unanchored chain MUST NEVER claim verified_chain=true"
        );
        assert!(c_valid.cose_summary.as_ref().unwrap().root_is_self_signed);
        assert!(c_valid.cose_summary.as_ref().unwrap().sig_structure_sha256.is_some());
        // Ingredient lineage extracted and linked to parent manifest!
        assert_eq!(c_valid.ingredients.len(), 1);
        assert_eq!(c_valid.ingredients[0].title.as_deref(), Some("raw_capture.dng"));
        assert_eq!(c_valid.ingredients[0].relationship, "parentOf");
        assert_eq!(
            c_valid.ingredients[0].claim_generator.as_deref(),
            Some("Leica M11-P 2.0")
        );

        // --- B. Flip 1 byte in pixel payload => MUST detect `tampered`! ---
        let mut tampered_png = valid_png.clone();
        let pixel_pos = tampered_png.windows(4).position(|w| w == b"REAL").unwrap();
        tampered_png[pixel_pos] ^= 0x01;
        let c_tamp = probe_bytes_v3(&tampered_png, "png").base.c2pa.unwrap();
        assert_eq!(c_tamp.hard_binding_status.as_deref(), Some("mismatch"));
        assert_eq!(c_tamp.trust_status, "tampered");
        assert!(!c_tamp.verified_chain);

        // --- C. Transplant valid C2PA shell onto a completely different PNG => MUST detect `tampered`! ---
        let fake_png = build_synthetic_png(&[(b"caBX", &valid_jumbf), (b"IDAT", b"DEEPFAKE_AI_PIXELS_TRANSPLANTED")]);
        let c_trans = probe_bytes_v3(&fake_png, "png").base.c2pa.unwrap();
        assert_eq!(c_trans.hard_binding_status.as_deref(), Some("mismatch"));
        assert_eq!(c_trans.trust_status, "tampered");
        assert!(!c_trans.verified_chain);

        // --- D. Truncated 32-byte signature for ES256 (old fake threshold!) => MUST detect `tampered`! ---
        let bad_sig_manifest = build_manifest_with_assertions(
            "urn:uuid:short-sig",
            "Forged Tool",
            &[],
            &[self_signed.clone()],
            32, // invalid for ES256 (needs 64)
        );
        let mut bad_store = make_jumd_box(UUID_STORE, "c2pa");
        bad_store.extend_from_slice(&bad_sig_manifest);
        let bad_sig_jumbf = make_jumbf_box(b"jumb", &bad_store);
        let c_bad_sig = super::parse_c2pa_jumbf(&bad_sig_jumbf).unwrap();
        assert_eq!(c_bad_sig.trust_status, "tampered");
        assert!(!c_bad_sig.verified_chain);

        // --- E. BMFF v2 Hard Binding on MP4 (`ftyp` + `uuid(C2PA)` + `mdat`) ---
        let ftyp_box = make_jumbf_box(b"ftyp", b"isom\0\0\x02\0isommp41");
        let mdat_box = make_jumbf_box(b"mdat", b"VIDEO_FRAME_PAYLOAD_BYTES_001122334455");
        let make_bmff_v2_mp4 = |digest: &[u8; 32], mdat: &[u8]| -> Vec<u8> {
            let mut bmff_cbor = Vec::new();
            cbor_enc_hdr(5, 3, &mut bmff_cbor);
            cbor_enc_text("alg", &mut bmff_cbor);
            cbor_enc_text("sha256", &mut bmff_cbor);
            cbor_enc_text("exclusions", &mut bmff_cbor);
            cbor_enc_hdr(4, 1, &mut bmff_cbor);
            cbor_enc_hdr(5, 2, &mut bmff_cbor);
            cbor_enc_text("xpath", &mut bmff_cbor);
            cbor_enc_text("/uuid", &mut bmff_cbor);
            cbor_enc_text("data", &mut bmff_cbor);
            cbor_enc_hdr(4, 1, &mut bmff_cbor);
            cbor_enc_hdr(5, 2, &mut bmff_cbor);
            cbor_enc_text("offset", &mut bmff_cbor);
            cbor_enc_hdr(0, 8, &mut bmff_cbor);
            cbor_enc_text("value", &mut bmff_cbor);
            cbor_enc_bytes(&super::isobmff::C2PA_JUMBF_UUID, &mut bmff_cbor);
            cbor_enc_text("hash", &mut bmff_cbor);
            cbor_enc_bytes(digest, &mut bmff_cbor);

            let mut bh_sup = make_jumd_box(UUID_CBOR, "c2pa.hash.bmff.v2");
            bh_sup.extend_from_slice(&make_jumbf_box(b"cbor", &bmff_cbor));
            let bh_box = make_jumbf_box(b"jumb", &bh_sup);

            let manifest = build_manifest_with_assertions(
                "urn:uuid:mp4-v2",
                "Sony FX3",
                &[bh_box],
                &[self_signed.clone()],
                64,
            );
            let mut sb = make_jumd_box(UUID_STORE, "c2pa");
            sb.extend_from_slice(&manifest);
            let jumbf = make_jumbf_box(b"jumb", &sb);

            let mut uuid_body = Vec::new();
            uuid_body.extend_from_slice(&super::isobmff::C2PA_JUMBF_UUID);
            uuid_body.extend_from_slice(&[0, 0, 0, 0]);
            uuid_body.extend_from_slice(&jumbf);
            let uuid_box = make_jumbf_box(b"uuid", &uuid_body);

            let mut mp4 = Vec::new();
            mp4.extend_from_slice(&ftyp_box);
            mp4.extend_from_slice(&uuid_box);
            mp4.extend_from_slice(mdat);
            mp4
        };
        let draft_mp4 = make_bmff_v2_mp4(&[0u8; 32], &mdat_box);
        let mdat_off = (draft_mp4.len() - mdat_box.len()) as u64;
        let mut mh = Sha256::new();
        mh.update(&0u64.to_be_bytes());
        mh.update(&ftyp_box);
        mh.update(&mdat_off.to_be_bytes());
        mh.update(&mdat_box);
        let mp4_digest: [u8; 32] = mh.finalize().into();

        let valid_mp4 = make_bmff_v2_mp4(&mp4_digest, &mdat_box);
        let c_mp4_ok = probe_bytes_v3(&valid_mp4, "mp4").base.c2pa.unwrap();
        assert_eq!(c_mp4_ok.hard_binding_status.as_deref(), Some("matched"));
        assert_eq!(c_mp4_ok.trust_status, "valid_untrusted_root");
        assert!(!c_mp4_ok.verified_chain);

        let mut tampered_mp4 = valid_mp4.clone();
        *tampered_mp4.last_mut().unwrap() ^= 0xFF;
        let c_mp4_bad = probe_bytes_v3(&tampered_mp4, "mp4").base.c2pa.unwrap();
        assert_eq!(c_mp4_bad.hard_binding_status.as_deref(), Some("mismatch"));
        assert_eq!(c_mp4_bad.trust_status, "tampered");
        assert!(!c_mp4_bad.verified_chain);

        // --- F. Upper-layer cryptographic verifier hook (`Security`/`CryptoKit` boundary) ---
        struct MockVerifier(super::C2paCryptoOutcome);
        impl super::C2paCryptoVerifier for MockVerifier {
            fn verify_cose_and_chain(
                &self,
                material: &super::C2paVerificationMaterial,
            ) -> super::C2paCryptoOutcome {
                assert_eq!(material.alg_name, "ES256");
                assert!(!material.sig_structure_tbs.is_empty());
                assert_eq!(material.cert_chain_der.len(), 1);
                self.0
            }
        }
        let mat = super::extract_c2pa_verification_material(&valid_jumbf).expect("material");
        let mut upgraded = c_valid.clone();
        super::finalize_c2pa_trust_with_verifier(
            &mut upgraded,
            &mat,
            &MockVerifier(super::C2paCryptoOutcome::VerifiedTrustedRoot),
        );
        assert_eq!(upgraded.trust_status, "verified");
        assert!(upgraded.verified_chain);

        // Tampered manifest can NEVER be upgraded even if crypto verifier says trusted root!
        let mut still_tampered = c_tamp.clone();
        super::finalize_c2pa_trust_with_verifier(
            &mut still_tampered,
            &mat,
            &MockVerifier(super::C2paCryptoOutcome::VerifiedTrustedRoot),
        );
        assert_eq!(still_tampered.trust_status, "tampered");
        assert!(!still_tampered.verified_chain);

        // Invalid signature downgrades intact manifest to `tampered`
        let mut downgraded = c_valid.clone();
        super::finalize_c2pa_trust_with_verifier(
            &mut downgraded,
            &mat,
            &MockVerifier(super::C2paCryptoOutcome::InvalidSignature),
        );
        assert_eq!(downgraded.trust_status, "tampered");
        assert!(!downgraded.verified_chain);
    }

    #[test]
    fn v101_webp_static_vs_animated_gif_mpeg_ts_and_modern_video_codecs() {
        use trove_types::{classify_ext_v3, trait_bits, AssetDomain, AssetSubtype};

        // 1. Default taxonomy for `.webp` must be static Visual2d (NOT MotionVideo + ANIMATED)
        let webp_cls = classify_ext_v3("webp");
        assert_eq!(webp_cls.domain, AssetDomain::Visual2d);
        assert_eq!(webp_cls.subtype, AssetSubtype::RasterImage);
        assert_eq!(webp_cls.default_traits & trait_bits::ANIMATED, 0);

        // 2. VP8X with ANIM flag set but 0 ANMF frames must NOT falsely flag as animated
        let mut fake_anim_webp = b"RIFF\x16\x00\x00\x00WEBP".to_vec();
        fake_anim_webp.extend_from_slice(b"VP8X");
        fake_anim_webp.extend_from_slice(&10u32.to_le_bytes());
        fake_anim_webp.extend_from_slice(&[0x12, 0, 0, 0, 9, 0, 0, 9, 0, 0]);
        let p_fake = probe_bytes_v3(&fake_anim_webp, "webp");
        assert_eq!(p_fake.domain, AssetDomain::Visual2d);
        assert_eq!(p_fake.traits & trait_bits::ANIMATED, 0);

        // 3. True multi-frame animated WebP (2+ ANMF) upgrades cleanly to MotionVideo + ANIMATED
        let mut anim_webp = b"RIFF\x00\x00\x00\x00WEBP".to_vec();
        anim_webp.extend_from_slice(b"VP8X");
        anim_webp.extend_from_slice(&10u32.to_le_bytes());
        anim_webp.extend_from_slice(&[0x12, 0, 0, 0, 9, 0, 0, 9, 0, 0]);
        anim_webp.extend_from_slice(b"ANIM");
        anim_webp.extend_from_slice(&6u32.to_le_bytes());
        anim_webp.extend_from_slice(&[0; 6]);
        for _ in 0..2 {
            anim_webp.extend_from_slice(b"ANMF");
            anim_webp.extend_from_slice(&4u32.to_le_bytes());
            anim_webp.extend_from_slice(&[0; 4]);
        }
        let riff_len = (anim_webp.len() - 8) as u32;
        anim_webp[4..8].copy_from_slice(&riff_len.to_le_bytes());
        let p_anim = probe_bytes_v3(&anim_webp, "webp");
        assert_eq!(p_anim.domain, AssetDomain::MotionVideo);
        assert_eq!(p_anim.subtype, AssetSubtype::AnimatedImage);
        assert_ne!(p_anim.traits & trait_bits::ANIMATED, 0);

        // 4. Single-frame static GIF demotes to Visual2d and clears ANIMATED
        let static_gif: Vec<u8> = vec![
            b'G', b'I', b'F', b'8', b'9', b'a',
            1, 0, 1, 0, 0x00, 0, 0, // 1x1 logical screen, no GCT
            0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, // single Image Descriptor
            2, 2, 0x44, 0x01, 0, // LZW block + terminator
            0x3B, // trailer
        ];
        let p_gif = probe_bytes_v3(&static_gif, "gif");
        assert_eq!(p_gif.domain, AssetDomain::Visual2d);
        assert_eq!(p_gif.traits & trait_bits::ANIMATED, 0);

        // 5. `.ts` distinguishes TypeScript code from MPEG-TS transport streams (0x47 @ 0,188,376)
        let ts_code = b"export const answer: number = 42;\n";
        let p_ts_code = probe_bytes_v3(ts_code, "ts");
        assert_eq!(p_ts_code.domain, AssetDomain::TextCode);
        assert_ne!(p_ts_code.traits & trait_bits::CODE_SNIPPET, 0);

        let mut mpeg_ts = vec![0u8; 188 * 3];
        mpeg_ts[0] = 0x47;
        mpeg_ts[188] = 0x47;
        mpeg_ts[376] = 0x47;
        let p_mpeg_ts = probe_bytes_v3(&mpeg_ts, "ts");
        assert_eq!(p_mpeg_ts.domain, AssetDomain::MotionVideo);
        assert_eq!(p_mpeg_ts.subtype, AssetSubtype::VideoClip);
        assert_eq!(p_mpeg_ts.traits & trait_bits::CODE_SNIPPET, 0);

        // 6. ISOBMFF hvcC 10-bit & av1C 10/12-bit off-by-one bit-depth regression tests + Dolby Vision & nclc
        fn make_box(typ: &[u8; 4], body: &[u8]) -> Vec<u8> {
            let mut out = Vec::with_capacity(8 + body.len());
            out.extend_from_slice(&((8 + body.len()) as u32).to_be_bytes());
            out.extend_from_slice(typ);
            out.extend_from_slice(body);
            out
        }
        // Build minimal stsd with av01 + av1C (10-bit: byte 2 = 0x4C) + colr nclc (Rec.2020 + PQ)
        let mut av1c = vec![0x81, 0x08, 0x4C, 0x00]; // version=1, profile=0/level=8, high_bitdepth=1(10-bit)
        let av1c_box = make_box(b"av1C", &av1c);
        let colr_nclc = make_box(b"colr", &[b'n', b'c', b'l', b'c', 0, 9, 0, 16, 0, 9]);
        let mut entry = vec![0u8; 78];
        entry.extend_from_slice(&av1c_box);
        entry.extend_from_slice(&colr_nclc);
        let sample_box = make_box(b"dav1", &entry);
        let mut stsd_body = vec![0u8; 8];
        stsd_body[4..8].copy_from_slice(&1u32.to_be_bytes());
        stsd_body.extend_from_slice(&sample_box);
        let stsd = make_box(b"stsd", &stsd_body);
        let stbl = make_box(b"stbl", &stsd);
        let minf = make_box(b"minf", &stbl);
        let mdia = make_box(b"mdia", &minf);
        let trak = make_box(b"trak", &mdia);
        let moov = make_box(b"moov", &trak);
        let ftyp = make_box(b"ftyp", b"isom\x00\x00\x02\x00isomav01");
        let mut mp4_av1 = ftyp.clone();
        mp4_av1.extend_from_slice(&moov);
        let p_av1 = probe_bytes_v3(&mp4_av1, "mp4");
        assert_eq!(p_av1.base.video_codec.as_deref(), Some("av1_dv"));
        assert_eq!(p_av1.base.video_meta.as_ref().and_then(|v| v.bit_depth), Some(10));
        assert_eq!(p_av1.base.color_profile.as_deref(), Some("Rec.2020"));
        assert_ne!(p_av1.base.media_flags & MEDIA_FLAG_HDR, 0);

        // Verify 12-bit AV1 (`0x6C`: high_bitdepth + twelve_bit)
        av1c[2] = 0x6C;
        let av1c_12 = make_box(b"av1C", &av1c);
        let mut e12 = vec![0u8; 78];
        e12.extend_from_slice(&av1c_12);
        let mut stsd12 = vec![0u8; 8];
        stsd12[4..8].copy_from_slice(&1u32.to_be_bytes());
        stsd12.extend_from_slice(&make_box(b"av01", &e12));
        let mut mp4_av1_12 = ftyp.clone();
        mp4_av1_12.extend_from_slice(&make_box(b"moov", &make_box(b"trak", &make_box(b"mdia", &make_box(b"minf", &make_box(b"stbl", &make_box(b"stsd", &stsd12)))))));
        let p_av1_12 = probe_bytes_v3(&mp4_av1_12, "mp4");
        assert_eq!(p_av1_12.base.video_meta.as_ref().and_then(|v| v.bit_depth), Some(12));

        // Verify hvcC 10-bit (byte 16=chromaFormat=1, byte 17=bitDepthLumaMinus8=2 -> 10-bit)
        let mut hvcc_payload = vec![0u8; 23];
        hvcc_payload[0] = 1; // configurationVersion
        hvcc_payload[16] = 0xFC | 1; // chromaFormat = 4:2:0 (1 -> would wrongly read 9 if off-by-one!)
        hvcc_payload[17] = 0xF8 | 2; // bitDepthLumaMinus8 = 2 -> 10-bit
        let mut eh = vec![0u8; 78];
        eh.extend_from_slice(&make_box(b"hvcC", &hvcc_payload));
        let mut stsd_h = vec![0u8; 8];
        stsd_h[4..8].copy_from_slice(&1u32.to_be_bytes());
        stsd_h.extend_from_slice(&make_box(b"dvh1", &eh));
        let mut mp4_hevc = ftyp;
        mp4_hevc.extend_from_slice(&make_box(b"moov", &make_box(b"trak", &make_box(b"mdia", &make_box(b"minf", &make_box(b"stbl", &make_box(b"stsd", &stsd_h)))))));
        let p_hevc = probe_bytes_v3(&mp4_hevc, "mp4");
        assert_eq!(p_hevc.base.video_codec.as_deref(), Some("hevc_dv"));
        assert_eq!(p_hevc.base.video_meta.as_ref().and_then(|v| v.bit_depth), Some(10));
        assert_eq!(p_hevc.base.video_meta.as_ref().and_then(|v| v.hdr_transfer.as_deref()), Some("Dolby Vision"));

        // 7. IVF elementary container (`DKIF` + `AV01`)
        let mut ivf = vec![0u8; 32];
        ivf[0..4].copy_from_slice(b"DKIF");
        ivf[8..12].copy_from_slice(b"AV01");
        ivf[12..14].copy_from_slice(&1920u16.to_le_bytes());
        ivf[14..16].copy_from_slice(&1080u16.to_le_bytes());
        ivf[16..20].copy_from_slice(&60u32.to_le_bytes());
        ivf[20..24].copy_from_slice(&1u32.to_le_bytes());
        ivf[24..28].copy_from_slice(&120u32.to_le_bytes());
        let p_ivf = probe_bytes_v3(&ivf, "ivf");
        assert_eq!(p_ivf.width, Some(1920));
        assert_eq!(p_ivf.height, Some(1080));
        assert_eq!(p_ivf.base.video_codec.as_deref(), Some("av1"));
        assert_eq!(p_ivf.base.video_meta.as_ref().and_then(|v| v.fps), Some(60.0));
    }
