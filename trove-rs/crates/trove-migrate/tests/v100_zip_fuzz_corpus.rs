//! Trove v1.0.0 Stage 4: Deterministic ZIP / ZIP64 / `.trovepack` / `.eaglepack` Security Fuzz Corpus.
//!
//! Covers:
//! 1. Zip-slip (`..`, absolute, Windows drive prefix, backslash traversal, NUL bytes) fail-closed rejection
//! 2. Symlink escape rejection for both Unix (`host_os == 3`) and macOS Darwin (`host_os == 19`)
//! 3. Truncated / overflowing ZIP64 headers, EOCD OOM allocation bomb, DEFLATE decompression bombs, CRC/method/encryption checks
//! 4. 300+ deterministic mutation fuzz cases across real `.trovepack` / `.eaglepack` / ZIP64 archives

use crc32fast::Hasher as Crc32Hasher;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use trove_core::zip_probe::ZipArchiveIndex;
use trove_migrate::{
    import_eaglepack_to_trovelib, inspect_eaglepack, inspect_trovepack, is_eaglepack_file,
    is_trovepack_file, pack_trovelib_to_trovepack, unpack_trovepack_to_trovelib, MigrationOptions,
    TrovePackOptions, TroveUnpackOptions,
};
use trove_store::{AssetRow, AssetUpsert, Store};

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn new(tag: &str) -> Self {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_s4_zip_{tag}_{}_{}",
            std::process::id(),
            seq
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp test dir");
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct DetRng(u64);

impl DetRng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn next_usize(&mut self, bound: usize) -> usize {
        if bound == 0 {
            0
        } else {
            (self.next_u64() as usize) % bound
        }
    }

    fn mutate(&mut self, seed: &[u8]) -> Vec<u8> {
        let mut out = seed.to_vec();
        let ops = 1 + self.next_usize(5);
        for _ in 0..ops {
            match self.next_usize(6) {
                0 if !out.is_empty() => {
                    let i = self.next_usize(out.len());
                    out[i] ^= 1u8 << self.next_usize(8);
                }
                1 if !out.is_empty() => {
                    let i = self.next_usize(out.len());
                    out[i] = (self.next_u64() & 0xFF) as u8;
                }
                2 if out.len() > 2 => {
                    let cut = self.next_usize(out.len());
                    out.truncate(cut);
                }
                3 if out.len() >= 4 => {
                    let pos = self.next_usize(out.len() - 3);
                    let vals: [u32; 5] = [0, 1, 0xFFFF, 0x7FFF_FFFF, 0xFFFF_FFFF];
                    let v = vals[self.next_usize(vals.len())].to_le_bytes();
                    out[pos..pos + 4].copy_from_slice(&v);
                }
                4 if out.len() >= 8 => {
                    let pos = self.next_usize(out.len() - 7);
                    out[pos..pos + 8].copy_from_slice(&u64::MAX.to_le_bytes());
                }
                _ => {
                    let n = 1 + self.next_usize(16);
                    for _ in 0..n {
                        out.push((self.next_u64() & 0xFF) as u8);
                    }
                }
            }
        }
        out
    }
}

struct ZipSpec<'a> {
    name: &'a [u8],
    data: &'a [u8],
    host_os: u8,
    unix_mode: u16,
    method: u16,
    flags: u16,
    override_crc: Option<u32>,
    override_uncomp: Option<u32>,
    override_local_off: Option<u32>,
    extra_cd: &'a [u8],
}

impl<'a> ZipSpec<'a> {
    fn stored(name: &'a [u8], data: &'a [u8]) -> Self {
        Self {
            name,
            data,
            host_os: 3,
            unix_mode: 0o100_644,
            method: 0,
            flags: 0,
            override_crc: None,
            override_uncomp: None,
            override_local_off: None,
            extra_cd: &[],
        }
    }
}

fn crc32_of(data: &[u8]) -> u32 {
    let mut h = Crc32Hasher::new();
    h.update(data);
    h.finalize()
}

fn deflate_raw(data: &[u8]) -> Vec<u8> {
    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
    enc.write_all(data).unwrap();
    enc.finish().unwrap()
}

fn build_zip_bytes(specs: &[ZipSpec<'_>]) -> Vec<u8> {
    let mut local = Vec::new();
    let mut cd = Vec::new();

    for spec in specs {
        let local_off = spec.override_local_off.unwrap_or(local.len() as u32);
        let payload = if spec.method == 8 {
            deflate_raw(spec.data)
        } else {
            spec.data.to_vec()
        };
        let crc = spec.override_crc.unwrap_or_else(|| crc32_of(spec.data));
        let uncomp = spec.override_uncomp.unwrap_or(spec.data.len() as u32);
        let comp = payload.len() as u32;

        // Local File Header (30 bytes)
        local.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
        local.extend_from_slice(&20u16.to_le_bytes());
        local.extend_from_slice(&spec.flags.to_le_bytes());
        local.extend_from_slice(&spec.method.to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(&crc.to_le_bytes());
        local.extend_from_slice(&comp.to_le_bytes());
        local.extend_from_slice(&uncomp.to_le_bytes());
        local.extend_from_slice(&(spec.name.len() as u16).to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(spec.name);
        local.extend_from_slice(&payload);

        // Central Directory Header (46 bytes)
        let ver_made_by = (u16::from(spec.host_os) << 8) | 20u16;
        let ext_attr = u32::from(spec.unix_mode) << 16;
        cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
        cd.extend_from_slice(&ver_made_by.to_le_bytes());
        cd.extend_from_slice(&20u16.to_le_bytes());
        cd.extend_from_slice(&spec.flags.to_le_bytes());
        cd.extend_from_slice(&spec.method.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&crc.to_le_bytes());
        cd.extend_from_slice(&comp.to_le_bytes());
        cd.extend_from_slice(&uncomp.to_le_bytes());
        cd.extend_from_slice(&(spec.name.len() as u16).to_le_bytes());
        cd.extend_from_slice(&(spec.extra_cd.len() as u16).to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&ext_attr.to_le_bytes());
        cd.extend_from_slice(&local_off.to_le_bytes());
        cd.extend_from_slice(spec.name);
        cd.extend_from_slice(spec.extra_cd);
    }

    let cd_off = local.len() as u32;
    let cd_len = cd.len() as u32;
    let count = specs.len() as u16;

    let mut out = local;
    out.extend_from_slice(&cd);
    // EOCD (22 bytes)
    out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&cd_len.to_le_bytes());
    out.extend_from_slice(&cd_off.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

fn build_valid_eaglepack_bytes() -> Vec<u8> {
    let pack_json = br#"{"images":[{"id":"EP00000000001","name":"Shot 16:9","ext":"png","size":8,"btime":1700000000000,"mtime":1700000000000,"tags":["ui"],"folders":[]}]}"#;
    let item_meta = br#"{"id":"EP00000000001","name":"Shot 16:9","ext":"png","size":8,"btime":1700000000000,"mtime":1700000000000,"tags":["ui"],"folders":[]}"#;
    build_zip_bytes(&[
        ZipSpec::stored(b"pack.json", pack_json),
        ZipSpec::stored(b"images/EP00000000001.info/metadata.json", item_meta),
        ZipSpec::stored(b"images/EP00000000001.info/Shot 16:9.png", b"\x89PNG\r\n\x1a\n"),
    ])
}

fn build_valid_trovepack_bytes(tmp: &Path) -> Vec<u8> {
    let src_lib = tmp.join("seed_src.trovelib");
    let mut store = Store::create_managed(&src_lib, "SeedPackLib").expect("create managed");
    let rel = "01/TP000000001__Shot 16:9.png";
    let abs = src_lib.join("media").join(rel);
    fs::create_dir_all(abs.parent().unwrap()).unwrap();
    fs::write(&abs, b"\x89PNG\r\n\x1a\nFAKEPNG").unwrap();
    store
        .upsert_assets_batch(
            &[AssetUpsert {
                asset: AssetRow {
                    id: "TP000000001".to_string(),
                    root_id: "managed".to_string(),
                    rel_path: rel.to_string(),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: "Shot 16:9".to_string(),
                    ext: "png".to_string(),
                    mime: Some("image/png".to_string()),
                    width: Some(64.0),
                    height: Some(64.0),
                    size_bytes: 15,
                    duration_sec: None,
                    btime_ms: 1_700_000_000_000,
                    mtime_ms: 1_700_000_000_000,
                    file_mtime_ns: 0,
                    star: 4,
                    triage: 0,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: String::new(),
                    annotation: String::new(),
                    dominant_rgb: None,
                    palettes_json: None,
                    thumb_rel_path: None,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                },
                folder_ids: Vec::new(),
                tags: vec!["pack".to_string()],
                shadow_tags: Vec::new(),
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: Vec::new(),
            }],
            "seed",
        )
        .expect("upsert");
    drop(store);

    let pack_path = tmp.join("seed.trovepack");
    pack_trovelib_to_trovepack(&src_lib, &pack_path, TrovePackOptions::default())
        .expect("pack trovepack");
    fs::read(&pack_path).expect("read trovepack")
}

#[test]
fn zip_slip_vectors_fail_closed_in_eaglepack_and_trovepack() {
    let tmp = TempDirGuard::new("zip_slip");
    let sandbox = tmp.path().join("sandbox");
    fs::create_dir_all(&sandbox).unwrap();

    let malicious_paths: &[&[u8]] = &[
        b"../escaped_root.txt",
        b"../../escaped_two.txt",
        b"images/../../escaped_mid.png",
        b"media/01/../../../escaped_deep.png",
        b"/etc/passwd",
        b"\\Windows\\System32\\evil.dll",
        b"images\\..\\..\\backslash_escape.png",
        b"C:drive_escape.png",
        b"D:/drive_slash_escape.png",
        b"images/foo\x00bar.png",
        b"pack.json\x00.png",
    ];

    for (idx, bad_path) in malicious_paths.iter().enumerate() {
        let ep_bytes = build_zip_bytes(&[
            ZipSpec::stored(b"pack.json", br#"{"images":[]}"#),
            ZipSpec::stored(bad_path, b"PWNED"),
        ]);
        let ep_file = tmp.path().join(format!("slip_{idx}.eaglepack"));
        fs::write(&ep_file, &ep_bytes).unwrap();

        let dst_ep = sandbox.join(format!("out_ep_{idx}.trovelib"));
        assert!(
            inspect_eaglepack(&ep_file).is_err(),
            "inspect_eaglepack must reject zip-slip path {:?}",
            String::from_utf8_lossy(bad_path)
        );
        assert!(
            import_eaglepack_to_trovelib(&ep_file, &dst_ep, MigrationOptions::default()).is_err(),
            "import_eaglepack_to_trovelib must reject zip-slip path {:?}",
            String::from_utf8_lossy(bad_path)
        );

        let tp_bytes = build_zip_bytes(&[
            ZipSpec::stored(b"trovepack.json", br#"{"format":"trovepack","version":1}"#),
            ZipSpec::stored(bad_path, b"PWNED"),
        ]);
        let tp_file = tmp.path().join(format!("slip_{idx}.trovepack"));
        fs::write(&tp_file, &tp_bytes).unwrap();

        let dst_tp = sandbox.join(format!("out_tp_{idx}.trovelib"));
        assert!(
            inspect_trovepack(&tp_file).is_err(),
            "inspect_trovepack must reject zip-slip path {:?}",
            String::from_utf8_lossy(bad_path)
        );
        assert!(
            unpack_trovepack_to_trovelib(&tp_file, &dst_tp, TroveUnpackOptions::default()).is_err(),
            "unpack_trovepack_to_trovelib must reject zip-slip path {:?}",
            String::from_utf8_lossy(bad_path)
        );

        // Verify ZERO escaped files exist anywhere in `tmp` or `sandbox`
        assert!(!tmp.path().join("escaped_root.txt").exists());
        assert!(!sandbox.join("escaped_root.txt").exists());
        assert!(!dst_ep.exists());
        assert!(!dst_tp.exists());
    }

    // Legal macOS colon filename (`Shot 16:9.png`) MUST be accepted in valid packs!
    let valid_ep = tmp.path().join("legal_colon.eaglepack");
    fs::write(&valid_ep, build_valid_eaglepack_bytes()).unwrap();
    let rep = inspect_eaglepack(&valid_ep).expect("valid eaglepack with macOS colon filename");
    assert_eq!(rep.total_items, 1);
}

#[test]
fn symlink_escape_vectors_fail_closed_for_unix_and_darwin_host_os() {
    let tmp = TempDirGuard::new("symlink_escape");

    // Test both Unix (host_os = 3) and macOS Darwin (host_os = 19) symlink external attributes
    for host_os in [3u8, 19u8] {
        let mut sym_entry = ZipSpec::stored(b"images/sym_escape.png", b"/etc/passwd");
        sym_entry.host_os = host_os;
        sym_entry.unix_mode = 0o120_777;

        let mut sym_dir = ZipSpec::stored(b"media/evil_dir", b"../../outside");
        sym_dir.host_os = host_os;
        sym_dir.unix_mode = 0o120_777;

        let ep_bytes = build_zip_bytes(&[
            ZipSpec::stored(b"pack.json", br#"{"images":[]}"#),
            sym_entry,
        ]);
        let ep_file = tmp.path().join(format!("sym_os{host_os}.eaglepack"));
        fs::write(&ep_file, &ep_bytes).unwrap();
        assert!(
            inspect_eaglepack(&ep_file).is_err(),
            "inspect_eaglepack must reject symlink (host_os={host_os})"
        );
        let dst_ep = tmp.path().join(format!("dst_ep_{host_os}.trovelib"));
        assert!(
            import_eaglepack_to_trovelib(&ep_file, &dst_ep, MigrationOptions::default()).is_err(),
            "import_eaglepack_to_trovelib must reject symlink (host_os={host_os})"
        );
        assert!(!dst_ep.exists());

        let tp_bytes = build_zip_bytes(&[
            ZipSpec::stored(b"trovepack.json", br#"{"format":"trovepack","version":1}"#),
            sym_dir,
            ZipSpec::stored(b"media/evil_dir/pwned.txt", b"ESCAPED"),
        ]);
        let tp_file = tmp.path().join(format!("sym_os{host_os}.trovepack"));
        fs::write(&tp_file, &tp_bytes).unwrap();
        assert!(
            inspect_trovepack(&tp_file).is_err(),
            "inspect_trovepack must reject symlink-dir chain (host_os={host_os})"
        );
        let dst_tp = tmp.path().join(format!("dst_tp_{host_os}.trovelib"));
        assert!(
            unpack_trovepack_to_trovelib(&tp_file, &dst_tp, TroveUnpackOptions::default()).is_err(),
            "unpack_trovepack_to_trovelib must reject symlink-dir chain (host_os={host_os})"
        );
        assert!(!dst_tp.exists());
    }
}

#[test]
fn malformed_truncated_zip64_decompression_bomb_and_oom_cap() {
    let tmp = TempDirGuard::new("zip64_bombs");

    // 1. Crafted 22-byte EOCD declaring 0xFFFF (65,535) entries with cd_size=0 (OOM / pre-alloc test)
    let mut fake_eocd = Vec::new();
    fake_eocd.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
    fake_eocd.extend_from_slice(&0u16.to_le_bytes());
    fake_eocd.extend_from_slice(&0u16.to_le_bytes());
    fake_eocd.extend_from_slice(&0xFFFFu16.to_le_bytes());
    fake_eocd.extend_from_slice(&0xFFFFu16.to_le_bytes());
    fake_eocd.extend_from_slice(&0u32.to_le_bytes());
    fake_eocd.extend_from_slice(&0u32.to_le_bytes());
    fake_eocd.extend_from_slice(&0u16.to_le_bytes());
    let p1 = tmp.path().join("fake_65k.eaglepack");
    fs::write(&p1, &fake_eocd).unwrap();
    assert!(inspect_eaglepack(&p1).is_err());
    assert!(inspect_trovepack(&p1).is_err());

    // 2. ZIP64 EOCD declaring total_entries = 500_000 with cd_size = 0 (tests Vec::with_capacity cap fix!)
    let mut z64_oom = Vec::new();
    z64_oom.extend_from_slice(&0x0606_4B50u32.to_le_bytes()); // ZIP64 EOCD sig
    z64_oom.extend_from_slice(&44u64.to_le_bytes());
    z64_oom.extend_from_slice(&45u16.to_le_bytes());
    z64_oom.extend_from_slice(&45u16.to_le_bytes());
    z64_oom.extend_from_slice(&0u32.to_le_bytes());
    z64_oom.extend_from_slice(&0u32.to_le_bytes());
    z64_oom.extend_from_slice(&500_000u64.to_le_bytes()); // entries on disk
    z64_oom.extend_from_slice(&500_000u64.to_le_bytes()); // total entries
    z64_oom.extend_from_slice(&0u64.to_le_bytes()); // cd_size = 0!
    z64_oom.extend_from_slice(&0u64.to_le_bytes()); // cd_offset = 0
    // ZIP64 EOCD Locator (20 bytes)
    z64_oom.extend_from_slice(&0x0706_4B50u32.to_le_bytes());
    z64_oom.extend_from_slice(&0u32.to_le_bytes());
    z64_oom.extend_from_slice(&0u64.to_le_bytes()); // z64_off = 0
    z64_oom.extend_from_slice(&1u32.to_le_bytes());
    // EOCD (22 bytes)
    z64_oom.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
    z64_oom.extend_from_slice(&0u16.to_le_bytes());
    z64_oom.extend_from_slice(&0u16.to_le_bytes());
    z64_oom.extend_from_slice(&0xFFFFu16.to_le_bytes());
    z64_oom.extend_from_slice(&0xFFFFu16.to_le_bytes());
    z64_oom.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
    z64_oom.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
    z64_oom.extend_from_slice(&0u16.to_le_bytes());
    let p2 = tmp.path().join("z64_oom.trovepack");
    fs::write(&p2, &z64_oom).unwrap();
    assert!(inspect_trovepack(&p2).is_err());
    assert!(inspect_eaglepack(&p2).is_err());

    // 3. ZIP64 EOCD with u64::MAX cd_offset / cd_size / total_entries
    let mut z64_max = z64_oom.clone();
    z64_max[32..40].copy_from_slice(&u64::MAX.to_le_bytes());
    z64_max[40..48].copy_from_slice(&u64::MAX.to_le_bytes());
    z64_max[48..56].copy_from_slice(&u64::MAX.to_le_bytes());
    let p3 = tmp.path().join("z64_max.eaglepack");
    fs::write(&p3, &z64_max).unwrap();
    assert!(inspect_eaglepack(&p3).is_err());
    assert!(ZipArchiveIndex::from_bytes(&z64_max).is_err());

    // 4. Encrypted entry (general-purpose bit 0 set) rejected fail-closed
    let mut enc_spec = ZipSpec::stored(b"pack.json", br#"{"images":[]}"#);
    enc_spec.flags = 0x0001;
    let p4 = tmp.path().join("encrypted.eaglepack");
    fs::write(&p4, build_zip_bytes(&[enc_spec])).unwrap();
    assert!(inspect_eaglepack(&p4).is_err());

    // 5. Unsupported compression method (LZMA = 14) rejected fail-closed on extraction
    let mut lzma_spec = ZipSpec::stored(b"pack.json", br#"{"images":[]}"#);
    lzma_spec.method = 14;
    let p5 = tmp.path().join("lzma.eaglepack");
    fs::write(&p5, build_zip_bytes(&[lzma_spec])).unwrap();
    let dst5 = tmp.path().join("dst5.trovelib");
    assert!(
        import_eaglepack_to_trovelib(&p5, &dst5, MigrationOptions::default()).is_err(),
        "unsupported LZMA method must fail closed on import"
    );
    assert!(!dst5.exists());

    // 6. DEFLATE decompression bomb: compressed stream expands to 64 KiB, but header lies uncompressed_size = 16
    let bomb_plain = vec![b'A'; 65_536];
    let mut bomb_spec = ZipSpec::stored(b"pack.json", &bomb_plain);
    bomb_spec.method = 8;
    bomb_spec.override_uncomp = Some(16);
    let p6 = tmp.path().join("deflate_bomb.eaglepack");
    fs::write(&p6, build_zip_bytes(&[bomb_spec])).unwrap();
    let dst6 = tmp.path().join("dst6.trovelib");
    let err6 = import_eaglepack_to_trovelib(&p6, &dst6, MigrationOptions::default())
        .expect_err("deflate bomb must fail closed on import");
    assert!(
        err6.to_string().contains("bomb")
            || err6.to_string().contains("overflow")
            || err6.to_string().contains("mismatch"),
        "unexpected bomb err: {err6}"
    );
    assert!(!dst6.exists());

    // 7. CRC-32 mismatch rejected fail-closed on extraction
    let mut bad_crc = ZipSpec::stored(b"pack.json", br#"{"images":[]}"#);
    bad_crc.override_crc = Some(0xDEAD_BEEF);
    let p7 = tmp.path().join("bad_crc.eaglepack");
    fs::write(&p7, build_zip_bytes(&[bad_crc])).unwrap();
    let dst7 = tmp.path().join("dst7.trovelib");
    assert!(
        import_eaglepack_to_trovelib(&p7, &dst7, MigrationOptions::default()).is_err(),
        "CRC-32 mismatch must fail closed on import"
    );
    assert!(!dst7.exists());

    // 8. Truncated ZIP64 extra field (header claims 0xFFFF_FFFF, extra field cut short)
    let mut trunc_z64_extra = ZipSpec::stored(b"pack.json", br#"{"images":[]}"#);
    trunc_z64_extra.override_uncomp = Some(0xFFFF_FFFF);
    trunc_z64_extra.extra_cd = &[0x01, 0x00, 0x10, 0x00, 0x01, 0x02]; // truncated extra block
    let p8 = tmp.path().join("trunc_z64_extra.eaglepack");
    fs::write(&p8, build_zip_bytes(&[trunc_z64_extra])).unwrap();
    let dst8 = tmp.path().join("dst8.trovelib");
    assert!(
        import_eaglepack_to_trovelib(&p8, &dst8, MigrationOptions::default()).is_err(),
        "truncated ZIP64 extra field must fail closed on import"
    );
    assert!(!dst8.exists());

    // 9. Local file header offset out of bounds
    let mut bad_off = ZipSpec::stored(b"pack.json", br#"{"images":[]}"#);
    bad_off.override_local_off = Some(0xFFFF_FFF0);
    let p9 = tmp.path().join("bad_lfh_off.eaglepack");
    fs::write(&p9, build_zip_bytes(&[bad_off])).unwrap();
    let dst9 = tmp.path().join("dst9.trovelib");
    assert!(
        import_eaglepack_to_trovelib(&p9, &dst9, MigrationOptions::default()).is_err(),
        "out-of-bounds LFH offset must fail closed on import"
    );
    assert!(!dst9.exists());
}

#[test]
fn deterministic_zip_mutation_fuzz_corpus_300_cases() {
    let tmp = TempDirGuard::new("zip_mut_fuzz");
    let valid_tp = build_valid_trovepack_bytes(tmp.path());
    let valid_ep = build_valid_eaglepack_bytes();

    // Load disk seeds under trove-rs/fuzz/corpus/fuzz_zip
    let corpus_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fuzz/corpus/fuzz_zip");
    let mut seeds: Vec<Vec<u8>> = vec![valid_tp, valid_ep, Vec::new(), b"PK\x03\x04".to_vec()];
    if let Ok(rd) = fs::read_dir(&corpus_dir) {
        let mut paths: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
        paths.sort();
        for p in paths {
            if p.is_file() {
                if let Ok(b) = fs::read(&p) {
                    seeds.push(b);
                }
            }
        }
    }
    assert!(seeds.len() >= 8, "expected disk + generated ZIP seeds");

    let mut rng = DetRng::new(0x21F0_2026_0007);
    let mut executed = 0usize;
    let work_file = tmp.path().join("fuzz_candidate.pack");
    let out_dir = tmp.path().join("unpack_sandbox");
    fs::create_dir_all(&out_dir).unwrap();

    for (s_idx, seed) in seeds.iter().enumerate() {
        for iter in 0..32 {
            let data = if iter == 0 {
                seed.clone()
            } else {
                rng.mutate(seed)
            };
            fs::write(&work_file, &data).unwrap();

            // Exercise BOTH pure-memory `zip_probe` and file-backed `zip_io` (`eaglepack` + `trovepack`)
            let _ = ZipArchiveIndex::from_bytes(&data);
            let _ = is_eaglepack_file(&work_file);
            let _ = is_trovepack_file(&work_file);
            let _ = inspect_eaglepack(&work_file);
            let _ = inspect_trovepack(&work_file);

            // Periodically also run full unpack/import attempts (dry_run=false) on mutated archives
            if iter % 8 == 0 {
                let dst_tp = out_dir.join(format!("tp_{s_idx}_{iter}.trovelib"));
                let _ = unpack_trovepack_to_trovelib(
                    &work_file,
                    &dst_tp,
                    TroveUnpackOptions::default(),
                );
                let _ = fs::remove_dir_all(&dst_tp);

                let dst_ep = out_dir.join(format!("ep_{s_idx}_{iter}.trovelib"));
                let _ = import_eaglepack_to_trovelib(
                    &work_file,
                    &dst_ep,
                    MigrationOptions::default(),
                );
                let _ = fs::remove_dir_all(&dst_ep);
            }
            executed += 1;
        }
    }
    assert!(executed >= 300, "expected >= 300 ZIP fuzz cases, ran {executed}");
}
